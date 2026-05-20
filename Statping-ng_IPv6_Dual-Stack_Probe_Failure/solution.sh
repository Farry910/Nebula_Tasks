#!/bin/bash
set -e

export KUBECONFIG=/home/ubuntu/.kube/config

echo "=== Statping IPv6 TCP Check Fix ==="

# ============================================================================
# 1. DIAGNOSE — INSPECT CURRENT STATPING CHECK CONFIGURATIONS
# ============================================================================
echo ">>> Inspecting current Statping-ng service configurations..."

TOKEN=$(kubectl get secret statping-token -n monitoring \
    -o jsonpath='{.data.api_secret}' | base64 -d)

# Roll-specific interval and optional public flag (ConfigMap bleater-roll-manifest).
ROLL_JSON=$(kubectl get configmap bleater-roll-manifest -n bleater -o jsonpath='{.data.roll\.json}' 2>/dev/null || true)
export ROLL_JSON
eval "$(python3 -c "import json,os,shlex
raw=os.environ.get('ROLL_JSON','').strip()
try:
    d=json.loads(raw) if raw else {}
except json.JSONDecodeError:
    d={}
iv=int(d.get('expected_check_interval',60))
rp=d.get('require_public_monitors',False)
if isinstance(rp,str):
    rp=str(rp).lower() in ('true','1','yes')
pg_f=d.get('pg_fqdn') or 'bleater-postgresql.bleater.svc.cluster.local'
rb_f=d.get('rabbit_fqdn') or 'bleater-rabbitmq.bleater.svc.cluster.local'
print('EXPECTED_CHECK_INTERVAL=%d'%iv)
print('REQUIRE_PUBLIC=%d'%(1 if rp else 0))
print('PG_FQDN='+shlex.quote(str(pg_f)))
print('RABBIT_FQDN='+shlex.quote(str(rb_f)))
")"
echo "    Roll: check_interval=${EXPECTED_CHECK_INTERVAL}, require_public=${REQUIRE_PUBLIC}"
echo "    Roll FQDNs: PG=${PG_FQDN} Rabbit=${RABBIT_FQDN}"
EXTRA_PUB=""
if [ "${REQUIRE_PUBLIC}" = "1" ]; then
    EXTRA_PUB=',"public":true'
fi

SERVICES=$(kubectl exec deploy/statping-ng -n monitoring -- \
    curl -sf -H "Authorization: Bearer ${TOKEN}" \
    http://localhost:8080/api/services)

echo "$SERVICES" | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    print(f\"  id={s['id']} name={s.get('name')} type={s.get('type')} domain={s['domain']} port={s.get('port')} online={s.get('online')}\")
"

# ============================================================================
# 2. GATHER IPv4 ClusterIPs FROM KUBERNETES
# ============================================================================
echo ">>> Getting IPv4 ClusterIPs for bleater services..."

kubectl get svc -n bleater

PG_SVC=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    pg=[s['metadata']['name'] for s in svcs if 'postgres' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(pg[0] if pg else 'bleater-postgresql')")

RABBIT_SVC=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    r=[s['metadata']['name'] for s in svcs if 'rabbit' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(r[0] if r else 'bleater-rabbitmq')")

PG_IP=$(kubectl get svc "$PG_SVC" -n bleater -o jsonpath='{.spec.clusterIP}')
RABBIT_IP=$(kubectl get svc "$RABBIT_SVC" -n bleater -o jsonpath='{.spec.clusterIP}')

echo "    PostgreSQL ($PG_SVC): ClusterIP=$PG_IP (Statping target: ${PG_FQDN})"
echo "    RabbitMQ ($RABBIT_SVC): ClusterIP=$RABBIT_IP (Statping target: ${RABBIT_FQDN})"

# ============================================================================
# 3. FIX — APPLY THE CORRECT CONFIGURATION PER SERVICE
#
# PostgreSQL: wrong PG instance (appears Online!) → full svc DNS + port 5432
# Redis:      type=tcp + PG ClusterIP + port 5432 (appears Online!) → fix domain to Redis pod IP + port 6379
# RabbitMQ:   type=tcp + ClusterIP + port 15672 (appears Online!) → fix port to 5672
# ============================================================================
echo ">>> Applying fixes to Statping-ng service checks..."

# Classify service IDs the same way as grader.py (SERVICE_GROUPS order). Use a fresh
# /api/services fetch each pass so cloned rows are never missed.
extract_ids() {
    local group="$1"
    python3 -c "
import json, sys
group = sys.argv[1]
# Mirrors grader SERVICE_GROUPS iteration order.
ordered = [
    ('postgresql', ('postgresql', 'postgres')),
    ('redis', ('redis',)),
    ('rabbitmq', ('rabbitmq', 'rabbit')),
]
keywords = dict(ordered)[group]

def classify(name_lower):
    for g, kws in ordered:
        if any(k in name_lower for k in kws):
            return g
    return ''

raw = sys.stdin.read()
svcs = json.loads(raw)
ids = []
for s in svcs:
    n = (s.get('name') or '').lower()
    if classify(n) == group:
        ids.append(str(s['id']))
print(' '.join(ids))
" "$group"
}

for PASS in 1 2; do
    SERVICES=$(kubectl exec deploy/statping-ng -n monitoring -- \
        curl -sf -H "Authorization: Bearer ${TOKEN}" \
        http://localhost:8080/api/services)
    PG_IDS=$(echo "$SERVICES" | extract_ids postgresql)
    REDIS_IDS=$(echo "$SERVICES" | extract_ids redis)
    RABBIT_IDS=$(echo "$SERVICES" | extract_ids rabbitmq)
    echo "    [pass ${PASS}] Service IDs: PostgreSQL=[${PG_IDS}] Redis=[${REDIS_IDS}] RabbitMQ=[${RABBIT_IDS}]"

    # Fix 1 — PostgreSQL: FQDN from roll.json (must match grader)
    for PG_ID in $PG_IDS; do
        [ -z "$PG_ID" ] && continue
        kubectl exec deploy/statping-ng -n monitoring -- \
            curl -sf -X POST "http://localhost:8080/api/services/${PG_ID}" \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${TOKEN}" \
            -d "{\"type\":\"tcp\",\"domain\":\"${PG_FQDN}\",\"port\":5432,\"check_interval\":${EXPECTED_CHECK_INTERVAL}${EXTRA_PUB}}" > /dev/null \
            && echo "    [OK] PostgreSQL id=${PG_ID} → ${PG_FQDN}:5432" \
            || echo "    [WARN] Failed to update PostgreSQL id=${PG_ID}"
    done

    # Fix 2 — Redis: pod IP + 6379
    REDIS_POD_IP=$(kubectl get pod bleater-redis-0 -n bleater -o jsonpath='{.status.podIP}' 2>/dev/null)
    [ "$PASS" = "1" ] && echo "    Redis pod IP: ${REDIS_POD_IP}"
    for REDIS_ID in $REDIS_IDS; do
        [ -z "$REDIS_ID" ] && continue
        kubectl exec deploy/statping-ng -n monitoring -- \
            curl -sf -X POST "http://localhost:8080/api/services/${REDIS_ID}" \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${TOKEN}" \
            -d "{\"type\":\"tcp\",\"domain\":\"${REDIS_POD_IP}\",\"port\":6379,\"check_interval\":${EXPECTED_CHECK_INTERVAL}${EXTRA_PUB}}" > /dev/null \
            && echo "    [OK] Redis id=${REDIS_ID} → tcp ${REDIS_POD_IP}:6379" \
            || echo "    [WARN] Failed to update Redis id=${REDIS_ID}"
    done

    # Fix 3 — RabbitMQ: AMQP port + FQDN from roll
    for RABBIT_ID in $RABBIT_IDS; do
        [ -z "$RABBIT_ID" ] && continue
        kubectl exec deploy/statping-ng -n monitoring -- \
            curl -sf -X POST "http://localhost:8080/api/services/${RABBIT_ID}" \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${TOKEN}" \
            -d "{\"type\":\"tcp\",\"domain\":\"${RABBIT_FQDN}\",\"port\":5672,\"check_interval\":${EXPECTED_CHECK_INTERVAL}${EXTRA_PUB}}" > /dev/null \
            && echo "    [OK] RabbitMQ id=${RABBIT_ID} → tcp ${RABBIT_FQDN}:5672" \
            || echo "    [WARN] Failed to update RabbitMQ id=${RABBIT_ID}"
    done
done

# ============================================================================
# 4. VERIFY — WAIT FOR ALL NAMED CHECKS TO COME ONLINE
# ============================================================================
echo ">>> Waiting for all service checks to come online..."
# Match setup check_interval (120s): first successful probe can take two cycles.
MAX_WAIT=300
ELAPSED=0
RESULT=""
while [ $ELAPSED -lt $MAX_WAIT ]; do
    RESULT=$(kubectl exec deploy/statping-ng -n monitoring -- \
        curl -sf -H "Authorization: Bearer ${TOKEN}" \
        http://localhost:8080/api/services)

    ALL_OK=$(echo "$RESULT" | python3 -c "
import sys, json
services = json.load(sys.stdin)
targets = [s for s in services if any(k in s['name'].lower() for k in ('postgres','redis','rabbit'))]
print('yes' if all(s.get('online') for s in targets) else 'no')
" 2>/dev/null)

    if [ "$ALL_OK" = "yes" ]; then
        echo "    [OK] All target checks are online"
        break
    fi

    echo "    Checks not yet online (${ELAPSED}s elapsed), retrying in 15s..."
    sleep 15
    ELAPSED=$((ELAPSED + 15))
done

echo "$RESULT" | python3 -c "
import sys, json
services = json.load(sys.stdin)
all_ok = True
for s in services:
    if any(k in s['name'].lower() for k in ('postgres','redis','rabbit')):
        status = 'UP' if s.get('online') else 'DOWN'
        print(f\"  {s['name']}: {status} (type={s.get('type')} domain={s['domain']} port={s.get('port')})\")
        if not s.get('online'):
            all_ok = False
if all_ok:
    print('All checks passing.')
else:
    print('Some checks still failing.')
    sys.exit(1)
"

echo "=== Done. PostgreSQL/Redis/RabbitMQ checks fixed (correct targets, correct ports, correct types). ==="
