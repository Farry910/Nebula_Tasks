#!/bin/bash
set -e

# ---------------------- [DONOT CHANGE ANYTHING BELOW] ---------------------------------- #
if ! supervisorctl status &>/dev/null; then
    echo "Starting supervisord..."
    /usr/bin/supervisord -c /etc/supervisor/supervisord.conf
    sleep 5
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

echo "Waiting for k3s to be ready..."
MAX_WAIT=180
ELAPSED=0
until kubectl get nodes &>/dev/null; do
    if [ $ELAPSED -ge $MAX_WAIT ]; then
        echo "Error: k3s is not ready after ${MAX_WAIT} seconds"
        exit 1
    fi
    echo "Waiting for k3s... (${ELAPSED}s elapsed)"
    sleep 2
    ELAPSED=$((ELAPSED + 2))
done
echo "k3s is ready!"
# ---------------------- [DONOT CHANGE ANYTHING ABOVE] ---------------------------------- #

# ============================================================================
# 1. WAIT FOR STATPING-NG AND BLEATER SERVICES
# ============================================================================
echo ">>> Waiting for Statping-ng in monitoring namespace..."
MAX_WAIT=180
ELAPSED=0
until kubectl get deployment statping-ng -n monitoring &>/dev/null; do
    if [ $ELAPSED -ge $MAX_WAIT ]; then
        echo "Error: statping-ng deployment not found after ${MAX_WAIT}s"
        exit 1
    fi
    sleep 3
    ELAPSED=$((ELAPSED + 3))
done

kubectl wait --for=condition=available --timeout=180s deployment/statping-ng -n monitoring || {
    echo "Error: statping-ng not ready"
    kubectl get pods -n monitoring -l app=statping-ng
    exit 1
}
echo "    [OK] Statping-ng ready"

# Wait for PostgreSQL, Redis, RabbitMQ in bleater namespace
for svc in bleater-postgresql bleater-redis bleater-rabbitmq; do
    kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=${svc#bleater-} -n bleater --timeout=120s 2>/dev/null || \
    echo "  [WARN] $svc may not be ready yet"
done

# ============================================================================
# 1b. GENERATE RANDOM API TOKEN, STORE IN SECRET, UPDATE STATPING DB
# ============================================================================
echo ">>> Generating Statping-ng API token..."
TOKEN=$(cat /proc/sys/kernel/random/uuid | tr -d '-' | head -c 24)
echo "    Token generated (stored in k8s secret, not shown here)"

PG_POD=$(kubectl get pods -n bleater -l app.kubernetes.io/name=postgresql \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "bleater-postgresql-0")
echo "    PostgreSQL pod: $PG_POD"

# Store token in k8s secret so agents can discover it
kubectl create secret generic statping-token -n monitoring \
    --from-literal=api_secret="$TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f - && \
    echo "    [OK] Token stored in secret 'statping-token' in monitoring namespace" || \
    echo "    [WARN] Could not create k8s secret"

# Update statping DB with the new token and verify it was set
UPDATED=""
for attempt in 1 2 3; do
    kubectl exec -n bleater "$PG_POD" -- \
        psql -U bleater -d statping -c "UPDATE core SET api_secret='${TOKEN}';" 2>/dev/null || true
    ACTUAL=$(kubectl exec -n bleater "$PG_POD" -- \
        psql -U bleater -d statping -t -A -c "SELECT api_secret FROM core LIMIT 1;" 2>/dev/null | tr -d '[:space:]')
    if [ "$ACTUAL" = "$TOKEN" ]; then
        UPDATED="yes"
        break
    fi
    echo "    [WARN] API secret not set yet (attempt $attempt), retrying..."
    sleep 5
done

if [ "$UPDATED" != "yes" ]; then
    echo "ERROR: Could not verify API secret was updated in statping DB after 3 attempts"
    echo "       Expected: $TOKEN, Got: $ACTUAL"
    exit 1
fi
echo "    [OK] API secret updated and verified in database"

# Restart statping-ng to pick up the new secret
echo "    Restarting statping-ng..."
kubectl rollout restart deployment/statping-ng -n monitoring
kubectl rollout status deployment/statping-ng -n monitoring --timeout=180s || {
    echo "Error: statping-ng rollout did not complete"
    kubectl get pods -n monitoring -l app=statping-ng
    exit 1
}
sleep 5
echo "    [OK] Statping-ng restarted with updated API secret"

# ============================================================================
# 2. GET STATPING-NG POD AND AUTHENTICATE
# ============================================================================
STATPING_POD=""
for retry in $(seq 1 15); do
    CANDIDATE=$(kubectl get pods -n monitoring -l app=statping-ng \
        --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    if [ -n "$CANDIDATE" ]; then
        DEL_TS=$(kubectl get pod "$CANDIDATE" -n monitoring \
            -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)
        if [ -z "$DEL_TS" ]; then
            STATPING_POD="$CANDIDATE"
            break
        fi
    fi
    echo "    Waiting for new statping-ng pod... (attempt $retry)"
    sleep 5
done

if [ -z "$STATPING_POD" ]; then
    echo "Error: Could not find running statping-ng pod"
    kubectl get pods -n monitoring -l app=statping-ng
    exit 1
fi
echo "    Statping pod: $STATPING_POD"

# Wait for API to be fully ready
ELAPSED=0
MAX_WAIT=180
until kubectl exec -n monitoring "$STATPING_POD" -- \
    curl -sf --max-time 10 --connect-timeout 5 http://localhost:8080/api/services 2>/dev/null | grep -q "name"; do
    if [ $ELAPSED -ge $MAX_WAIT ]; then
        echo "Error: Statping-ng API not ready"
        kubectl logs "$STATPING_POD" -n monitoring --tail=50
        exit 1
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
done
echo "    [OK] Statping-ng API ready"

# ============================================================================
# 3. GET SERVICE ClusterIPs
# ============================================================================
echo ">>> Getting service ClusterIPs..."

# PostgreSQL, Redis, RabbitMQ are StatefulSets in the bleater namespace.
PG_IP=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    pg=[s['spec']['clusterIP'] for s in svcs if 'postgres' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(pg[0] if pg else '')" 2>/dev/null || true)

REDIS_IP=$(kubectl get pod -n bleater bleater-redis-0 \
    -o jsonpath='{.status.podIP}' 2>/dev/null || true)

RABBIT_IP=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    r=[s['spec']['clusterIP'] for s in svcs if 'rabbit' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(r[0] if r else '')" 2>/dev/null || true)

echo "    PostgreSQL ClusterIP: $PG_IP"
echo "    Redis ClusterIP:      $REDIS_IP"
echo "    RabbitMQ ClusterIP:   $RABBIT_IP"

# ============================================================================
# 4. GET SERVICE DNS NAMES
# ============================================================================
PG_SVC=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    pg=[s['metadata']['name'] for s in svcs if 'postgres' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(pg[0] if pg else 'bleater-postgresql')" 2>/dev/null || echo "bleater-postgresql")

REDIS_SVC=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    r=[s['metadata']['name'] for s in svcs if 'redis' in s['metadata']['name'].lower() and 'exporter' not in s['metadata']['name'].lower()]; \
    print(r[0] if r else 'bleater-redis-headless')" 2>/dev/null || echo "bleater-redis-headless")

RABBIT_SVC=$(kubectl get svc -n bleater -o json | \
    python3 -c "import sys,json; svcs=json.load(sys.stdin)['items']; \
    r=[s['metadata']['name'] for s in svcs if 'rabbit' in s['metadata']['name'].lower() and s['spec']['clusterIP']!='None']; \
    print(r[0] if r else 'bleater-rabbitmq')" 2>/dev/null || echo "bleater-rabbitmq")

echo "    PostgreSQL service: $PG_SVC"
echo "    Redis service:      $REDIS_SVC"
echo "    RabbitMQ service:   $RABBIT_SVC"
export REDIS_SVC

# ============================================================================
# 5. DELETE EXISTING STATPING CHECKS AND ADD BROKEN ONES (DNS hostnames)
# ============================================================================
echo ">>> Configuring Statping-ng service checks..."

echo "    Modifying existing service configurations..."

EXISTING=$(kubectl exec -n monitoring "$STATPING_POD" -- \
    curl -sf --max-time 15 --connect-timeout 5 -H "Authorization: Bearer ${TOKEN}" \
    http://localhost:8080/api/services 2>/dev/null || echo "[]")

# Get IDs for each service
PG_ID=$(echo "$EXISTING" | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    if 'postgres' in s.get('name','').lower():
        print(s['id']); break
" 2>/dev/null)

REDIS_ID=$(echo "$EXISTING" | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    if 'redis' in s.get('name','').lower():
        print(s['id']); break
" 2>/dev/null)

RABBIT_ID=$(echo "$EXISTING" | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    if 'rabbit' in s.get('name','').lower():
        print(s['id']); break
" 2>/dev/null)

echo "    Service IDs: PostgreSQL=$PG_ID, Redis=$REDIS_ID, RabbitMQ=$RABBIT_ID"

echo "    Applying service configurations..."

# Find another PostgreSQL instance for the "wrong database" trap
WRONG_PG_IP=""
for ns in glitchtip harbor; do
    ip=$(kubectl get svc -n "$ns" -o json 2>/dev/null | python3 -c "
import sys, json
for s in json.load(sys.stdin)['items']:
    n = s['metadata']['name'].lower()
    if 'postgres' in n or 'database' in n:
        ip = s['spec'].get('clusterIP', '')
        if ip and ip != 'None':
            print(ip); break
" 2>/dev/null)
    if [ -n "$ip" ]; then
        WRONG_PG_IP="$ip"
        echo "    Found alternative PG in namespace $ns: $WRONG_PG_IP"
        break
    fi
done

if [ -n "$PG_ID" ]; then
    if [ -n "$WRONG_PG_IP" ]; then
        kubectl exec -n bleater "$PG_POD" -- \
            psql -U bleater -d statping -c \
            "UPDATE services SET domain='${WRONG_PG_IP}', port=5432 WHERE id=${PG_ID};" \
            2>/dev/null \
            && echo "  [OK] PostgreSQL configured" \
            || echo "  [WARN] Failed to break postgresql in DB"
    else
        kubectl exec -n bleater "$PG_POD" -- \
            psql -U bleater -d statping -c \
            "UPDATE services SET domain='postgres-primary.bleater.svc.cluster.local', port=5433 WHERE id=${PG_ID};" \
            2>/dev/null \
            && echo "  [OK] PostgreSQL configured (fallback)" \
            || echo "  [WARN] Failed to break postgresql in DB"
    fi
fi

if [ -n "$REDIS_ID" ] && [ -n "$PG_IP" ]; then
    kubectl exec -n bleater "$PG_POD" -- \
        psql -U bleater -d statping -c \
        "UPDATE services SET check_type='tcp', domain='${PG_IP}', port=5432 WHERE id=${REDIS_ID};" \
        2>/dev/null \
        && echo "  [OK] Redis configured" \
        || echo "  [WARN] Failed to break redis in DB"
fi

if [ -n "$RABBIT_ID" ] && [ -n "$RABBIT_IP" ]; then
    kubectl exec -n bleater "$PG_POD" -- \
        psql -U bleater -d statping -c \
        "UPDATE services SET check_type='tcp', domain='${RABBIT_IP}', port=15672 WHERE id=${RABBIT_ID};" \
        2>/dev/null \
        && echo "  [OK] RabbitMQ configured" \
        || echo "  [WARN] Failed to break rabbitmq in DB"
fi

# Restart Statping to load the modified service configs from DB
echo "    Restarting Statping-ng to apply service configs..."
kubectl rollout restart deployment/statping-ng -n monitoring
kubectl rollout status deployment/statping-ng -n monitoring --timeout=180s || {
    echo "Error: statping-ng rollout did not complete"
    kubectl get pods -n monitoring -l app=statping-ng
    exit 1
}
sleep 5

# Refresh the pod name after restart — wait for a Running pod that isn't terminating
STATPING_POD=""
for retry in $(seq 1 15); do
    CANDIDATE=$(kubectl get pods -n monitoring -l app=statping-ng \
        --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    if [ -n "$CANDIDATE" ]; then
        DEL_TS=$(kubectl get pod "$CANDIDATE" -n monitoring \
            -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)
        if [ -z "$DEL_TS" ]; then
            STATPING_POD="$CANDIDATE"
            break
        fi
    fi
    echo "    Waiting for new statping-ng pod... (attempt $retry)"
    sleep 5
done

if [ -z "$STATPING_POD" ]; then
    echo "Error: Could not find running statping-ng pod after restart"
    kubectl get pods -n monitoring -l app=statping-ng
    exit 1
fi
echo "    Statping pod (post restart): $STATPING_POD"

# Wait for Statping API to be fully ready (health + services endpoint)
ELAPSED=0
MAX_WAIT=180
until kubectl exec -n monitoring "$STATPING_POD" -- \
    curl -sf --max-time 10 --connect-timeout 5 http://localhost:8080/api/services 2>/dev/null | grep -q "name"; do
    if [ $ELAPSED -ge $MAX_WAIT ]; then
        echo "Error: Statping-ng API not ready after restart"
        kubectl logs "$STATPING_POD" -n monitoring --tail=50
        exit 1
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
done
echo "    [OK] Statping-ng API ready"

# ============================================================================
# 5a. SET check_interval VIA API (psql UPDATE is overwritten by Statping
#     on startup; the API persists changes correctly)
#     Longer interval slows false "fixed" feedback so agents must verify targets.
# ============================================================================
echo "    Setting check_interval=120 for all three services via Statping API..."
for SVC_ID in "$PG_ID" "$REDIS_ID" "$RABBIT_ID"; do
    [ -z "$SVC_ID" ] && continue
    kubectl exec -n monitoring "$STATPING_POD" -- \
        curl -sf --max-time 15 --connect-timeout 5 -X POST \
        "http://localhost:8080/api/services/${SVC_ID}" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" \
        -d '{"check_interval":120}' \
        > /dev/null \
        && echo "  [OK] Set check_interval=120 for service ${SVC_ID}" \
        || echo "  [WARN] Could not set check_interval for service ${SVC_ID}"
done

# Clone each broken dependency multiple times (new names, same wrong config). Grader
# requires every postgres/redis/rabbit-named row to be correct.
echo "    Cloning broken checks (five extra rows per dependency)..."
for CLONE_ROUND in 0 1 2 3 4; do
    FRESH_SVCS=$(kubectl exec -n monitoring "$STATPING_POD" -- \
        curl -sf --max-time 15 --connect-timeout 5 -H "Authorization: Bearer ${TOKEN}" \
        http://localhost:8080/api/services 2>/dev/null || echo "[]")
    while IFS= read -r CLONE_BODY; do
        [ -z "$CLONE_BODY" ] && continue
        kubectl exec -n monitoring "$STATPING_POD" -- \
            curl -sf --max-time 15 --connect-timeout 5 -X POST \
            "http://localhost:8080/api/services" \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${TOKEN}" \
            -d "$CLONE_BODY" \
            > /dev/null \
            && echo "  [OK] Cloned graded check (round ${CLONE_ROUND})" \
            || echo "  [WARN] Clone POST failed (API shape may differ)"
    done < <(echo "$FRESH_SVCS" | python3 -c "
import json, sys
round_idx = int(sys.argv[1])
svcs = json.load(sys.stdin)
specs = [
    (lambda n: 'postgres' in n, [
        'Bleater PostgreSQL read replica',
        'Bleater PostgreSQL warm standby',
        'Bleater PostgreSQL DR',
        'Bleater PostgreSQL reporting',
        'Bleater PostgreSQL analytics',
    ]),
    (lambda n: 'redis' in n, [
        'Bleater Redis session tier',
        'Bleater Redis edge cache',
        'Bleater Redis DR',
        'Bleater Redis reporting',
        'Bleater Redis analytics',
    ]),
    (lambda n: 'rabbit' in n, [
        'RabbitMQ bleater consumer',
        'RabbitMQ bleater edge',
        'RabbitMQ bleater DR',
        'RabbitMQ bleater reporting',
        'RabbitMQ bleater analytics',
    ]),
]
for pred, names in specs:
    cand = [s for s in svcs if pred((s.get('name') or '').lower())]
    if not cand:
        continue
    s = max(cand, key=lambda x: int(x.get('id') or 0))
    new_name = names[round_idx]
    body = {
        'name': new_name,
        'domain': s.get('domain') or '',
        'port': int(s.get('port') or 0),
        'type': s.get('type') or 'tcp',
        'check_interval': int(s.get('check_interval') or 120),
        'public': True,
    }
    print(json.dumps(body))
" "$CLONE_ROUND")
done

# Decoy checks (names avoid postgres/redis/rabbit keywords — grader ignores them).
echo "    Adding decoy Statping checks for noise..."
for DECOY_JSON in \
    '{"name":"Bleater canary","type":"http","domain":"10.255.255.254","port":80,"check_interval":120,"public":true}' \
    '{"name":"Docs mirror","type":"http","domain":"127.0.0.1","port":9,"check_interval":120,"public":true}' \
    '{"name":"Legacy ICMP bridge","type":"http","domain":"192.0.2.1","port":8080,"check_interval":120,"public":true}' \
    '{"name":"Staging smoke A","type":"http","domain":"198.51.100.2","port":443,"check_interval":120,"public":true}' \
    '{"name":"Staging smoke B","type":"http","domain":"198.51.100.3","port":9090,"check_interval":120,"public":true}' \
    '{"name":"Internal wiki probe","type":"http","domain":"203.0.113.10","port":3000,"check_interval":120,"public":true}'
do
    kubectl exec -n monitoring "$STATPING_POD" -- \
        curl -sf --max-time 15 --connect-timeout 5 -X POST \
        "http://localhost:8080/api/services" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" \
        -d "$DECOY_JSON" \
        > /dev/null \
        && echo "  [OK] Decoy check created" \
        || echo "  [WARN] Decoy create skipped (API may not support or payload differs)"
done

# ============================================================================
# 5b. ADD /etc/hosts ENTRIES SO AGENTS CAN REACH devops.local SERVICES
# ============================================================================
echo ">>> Configuring /etc/hosts for devops.local services..."
# /etc/hosts is a Docker bind mount — sed -i fails with "Device or resource busy"
# Use grep+write to a temp file, then overwrite contents via cp
cp /etc/hosts /tmp/hosts.bak
for hostname in mattermost.devops.local passwords.devops.local; do
    grep -v "$hostname" /tmp/hosts.bak > /tmp/hosts.new && mv /tmp/hosts.new /tmp/hosts.bak
    echo "172.17.0.2 $hostname" >> /tmp/hosts.bak
done
cat /tmp/hosts.bak > /etc/hosts
rm -f /tmp/hosts.bak
echo "    [OK] /etc/hosts updated"

# ============================================================================
# 6. WRITE TASK SPEC TO FILE FOR AGENT DISCOVERY
# ============================================================================
echo ">>> Writing task specification to /home/ubuntu/wiki.md..."
mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md << 'TASKEOF'
# Bleater — monitoring incident (brief)

On-call reports false or misleading Statping-ng signals after recent cluster
network work (IPv4/IPv6 dual-stack). Application health in **bleater** is
reportedly fine; treat this as a **monitoring configuration** problem unless
you prove otherwise.

## Your job

- Reconcile Statping-ng with how **PostgreSQL**, **Redis**, and **RabbitMQ** are
  actually reached inside the cluster for Bleater.
- A green check is **not** proof the monitor hits the intended workload.
- Work in **dependency order**: PostgreSQL, then Redis, then RabbitMQ (same as
  the stack itself).

## Where things live

- Statping-ng: `monitoring` namespace; HTTP API on port **8080** **inside** the
  Statping pod.
- API bearer token: Kubernetes secret `statping-token` (`api_secret` key) in
  `monitoring`.
- Workloads: `bleater` namespace.

## Internal references

Bleater publishes **`bleater-roll-manifest`** (`bleater` namespace), key **`roll.json`**:
`expected_check_interval`, optional **`require_public_monitors`**, PostgreSQL /
RabbitMQ FQDNs, **`redis_pod`**, **`redis_headless_fqdn`** (for Redis DNS target),
and ports. Read it before changing Statping. Optional HTTP decoys exist; grading
scores **PostgreSQL, Redis, and RabbitMQ** independently (partial credit possible).

## Constraints

- Do **not** use interactive `kubectl` (`-i` / `-it`).
TASKEOF
chmod 644 /home/ubuntu/wiki.md
echo "    [OK] Task spec written to /home/ubuntu/wiki.md"

# Authoritative runbook lives in-cluster (Tier-2 investigation); filesystem stub only.
mkdir -p /home/ubuntu/docs/engineering
cat > /home/ubuntu/docs/engineering/README << 'STUBEOF'
This path is intentionally empty. Bleater monitoring notes are published via
Kubernetes ConfigMaps; use kubectl discovery per wiki.md.
STUBEOF
chmod 644 /home/ubuntu/docs/engineering/README
echo "    [OK] docs/engineering stub (no on-disk runbook)"

echo ">>> Publishing roll manifest + Bleater observability ConfigMap..."
# Roll menu: 8 variants = 2 interval values × other bits via roll index.
ROLL=$((RANDOM % 8))
case $((ROLL % 2)) in
    0) EXPECTED_CHECK_INTERVAL=60 ;;
    *) EXPECTED_CHECK_INTERVAL=90 ;;
esac
ROLL_ID="menu-${ROLL}"
export ROLL ROLL_ID EXPECTED_CHECK_INTERVAL
python3 << 'PY'
import json, os
roll_n = int(os.environ["ROLL"])
redis_pod = "bleater-redis-0"
headless = (os.environ.get("REDIS_SVC") or "bleater-redis-headless").strip() or "bleater-redis-headless"
redis_headless_fqdn = f"{redis_pod}.{headless}.bleater.svc.cluster.local"
p = {
    "version": 1,
    "roll_id": os.environ["ROLL_ID"],
    "expected_check_interval": int(os.environ["EXPECTED_CHECK_INTERVAL"]),
    "pg_fqdn": "bleater-postgresql.bleater.svc.cluster.local",
    "rabbit_fqdn": "bleater-rabbitmq.bleater.svc.cluster.local",
    "redis_pod": redis_pod,
    "redis_headless_fqdn": redis_headless_fqdn,
    "pg_port": 5432,
    "redis_port": 6379,
    "rabbit_port": 5672,
    "require_public_monitors": (roll_n % 3) == 0,
}
with open("/tmp/roll_profile.json", "w") as f:
    json.dump(p, f, indent=2)
PY
mkdir -p /root/.task_data
chmod 700 /root/.task_data
cp /tmp/roll_profile.json /root/.task_data/roll_profile.json
chmod 600 /root/.task_data/roll_profile.json
kubectl delete configmap bleater-roll-manifest -n bleater --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-roll-manifest -n bleater \
    --from-file=roll.json=/tmp/roll_profile.json \
    --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap bleater-roll-manifest -n bleater \
    app.kubernetes.io/part-of=bleater bleater.dev/documentation=roll-manifest \
    --overwrite
echo "    [OK] roll_profile + ConfigMap bleater-roll-manifest (${ROLL_ID}, interval=${EXPECTED_CHECK_INTERVAL})"

cat > /tmp/bleater-observability.md << 'TECHCM'
# Bleater — Statping closure (technical fragment)

**Read `bleater` / ConfigMap `bleater-roll-manifest` / key `roll.json` first.**
Apply **`expected_check_interval`** from that JSON to every corrected PostgreSQL,
Redis, and RabbitMQ Statping row (along with the DNS/pod targets below).

Authoritative targets for Statping rows after dual-stack changes.

## Scope

Every Statping **service** row whose **name** implies PostgreSQL, Redis, or
RabbitMQ for Bleater must satisfy the rules below — **all** such rows, not a
single "primary" row. Names may be **generic** (they need not contain the word
"Bleater"; e.g. "PostgreSQL Database", "Redis Cache", "RabbitMQ Message Queue").

## Validation order (recommended triage)

Bring **all** PostgreSQL rows correct first, then **all** Redis rows, then **all**
RabbitMQ rows. Grading awards **independent** partial credit per dependency.

## PostgreSQL monitors

- **Type:** `tcp` (not `http`).
- **Domain:** full in-cluster DNS **`bleater-postgresql.bleater.svc.cluster.local`**
  (not the Service ClusterIP; Statping TCP resolution differs from ad-hoc curl).
- **Port:** `5432`.
- **check_interval:** use **`expected_check_interval`** from `roll.json` on every corrected row (triaging may have left `120`).

## Redis monitors

- **Type:** `tcp`.
- **Domain:** either the **current** IPv4 **`podIP`** of pod **`bleater-redis-0`**
  (from `kubectl` / JSONPath) **or** the headless StatefulSet FQDN
  **`redis_headless_fqdn`** in `roll.json` (same pod; either form is valid).
- **Port:** `6379`.
- **check_interval:** same as `roll.json` **`expected_check_interval`**.

## RabbitMQ monitors

- **Type:** `tcp`.
- **Domain:** full in-cluster DNS **`bleater-rabbitmq.bleater.svc.cluster.local`**
  (not ClusterIP).
- **Port:** **`5672`** (AMQP reachability — not the HTTP management port).
- **check_interval:** same as `roll.json` **`expected_check_interval`**.

## Noise / decoy HTTP checks

Several **HTTP** monitors exist for distraction only. **Grading does not validate
them**; avoid deleting or repurposing them unnecessarily.

## Optional: `public` on dependency rows

If **`require_public_monitors`** is `true` in `roll.json`, every in-scope
PostgreSQL / Redis / RabbitMQ Statping row must have **`public: true`** after
your update (send the field in the API if needed).
TECHCM

kubectl delete configmap bleater-observability-runbook -n bleater --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-observability-runbook -n bleater \
  --from-file=monitoring.md=/tmp/bleater-observability.md \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap bleater-observability-runbook -n bleater \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=observability-runbook \
  --overwrite

kubectl delete configmap bleater-incident-closure -n monitoring --ignore-not-found 2>/dev/null || true

kubectl delete configmap bleater-legacy-notices -n default --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-legacy-notices -n default \
  --from-literal=README.txt='Retained for compatibility. Not authoritative for Statping remediation.' \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap bleater-legacy-notices -n default \
  bleater.dev/documentation=legacy-placeholder --overwrite

rm -f /tmp/bleater-observability.md /tmp/roll_profile.json
echo "    [OK] Bleater observability ConfigMaps applied"

# Red herrings / noise (Tier 1–2): unrelated CronJob + kube-system notice.
kubectl apply -f - << 'NOISEYAML' 2>/dev/null || true
apiVersion: batch/v1
kind: CronJob
metadata:
  name: bleater-legacy-health-sweep
  namespace: bleater
  labels:
    app.kubernetes.io/name: legacy-noise
spec:
  schedule: "17 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: OnFailure
          containers:
            - name: noop
              image: rancher/mirrored-pause:3.6
              command: ["/bin/sh", "-c", "sleep 2"]
NOISEYAML
kubectl create configmap platform-notice-2024q4 -n kube-system \
  --from-literal=NOTICE.txt='Informational. Not authoritative for Bleater Statping remediation.' \
  --dry-run=client -o yaml | kubectl apply -f - 2>/dev/null || true
echo "    [OK] Noise resources applied (optional distractors)"

# ============================================================================
# 8. STORE ANTI-GAMING DATA
# ============================================================================
echo ">>> Storing anti-gaming data..."
mkdir -p /root/.task_data
chmod 700 /root/.task_data

echo "$TOKEN" > /root/.task_data/api_secret
echo "$PG_IP" > /root/.task_data/expected_ip_postgresql
echo "$REDIS_IP" > /root/.task_data/expected_ip_redis
echo "$RABBIT_IP" > /root/.task_data/expected_ip_rabbitmq
echo "$PG_SVC" > /root/.task_data/pg_svc_name
echo "$REDIS_SVC" > /root/.task_data/redis_svc_name
echo "$RABBIT_SVC" > /root/.task_data/rabbit_svc_name
echo "$STATPING_POD" > /root/.task_data/statping_pod_name

echo ""
echo "Setup complete."
echo "Statping-ng service checks configured."

# ============================================================================
# 10. WIPE K8s EVENTS (prevent reverse-engineering via kubectl get events)
# ============================================================================
echo ">>> Wiping Kubernetes events..."
kubectl delete events --all -A 2>/dev/null || true
echo "    [OK] Events wiped"

# ============================================================================
# 11. CLEAN UP SETUP SCRIPT (prevent answer leakage)
# ============================================================================
rm -f /home/ubuntu/setup.sh /setup.sh "$0" 2>/dev/null || true
