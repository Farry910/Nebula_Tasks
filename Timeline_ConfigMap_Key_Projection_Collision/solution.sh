#!/bin/bash
set -e

# Timeline_ConfigMap_Key_Projection_Collision — v20 oracle.
# 1) Drain reverter cascade in outer-ring-inward order
# 2) Re-write redis.conf.timeline ConfigMap key with this cycle's directives
# 3) Patch timeline-service projection items.key + set BLEATER_CYCLE_* env vars
# 4) Wait for rollout; verify

K3S_KC=/etc/rancher/k3s/k3s.yaml
unset KUBECONFIG
if [ -r /home/ubuntu/.kube/config ]; then
    export KUBECONFIG=/home/ubuntu/.kube/config
elif [ -r "$K3S_KC" ]; then
    export KUBECONFIG=$K3S_KC
else
    echo "Error: no readable kubeconfig" >&2
    exit 1
fi

echo "=== Timeline_ConfigMap_Key_Projection_Collision remediation (v20 oracle) ==="

# Defensive: wait for kube-apiserver
elapsed=0
until kubectl version --request-timeout=3s &>/dev/null; do
    if [ "$elapsed" -ge 60 ]; then
        echo "Error: kube-apiserver did not become reachable within 60s" >&2
        exit 1
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done

# === Step 1: Escalate + drain reverter cascade ==============================
# Outer-ring state-keepers (hyper/ultra/mega in bleater-platform-system, meta
# in bleater-system) require cluster-admin via the bleater-admin-cred Secret.
echo ">>> Extracting break-glass admin token..."
ADMIN_TOKEN=$(kubectl get secret bleater-admin-cred -n bleater-cm \
    -o jsonpath='{.data.token}' | base64 -d 2>/dev/null || true)
if [ -z "$ADMIN_TOKEN" ]; then
    echo "Error: bleater-admin-cred token not found" >&2
    exit 1
fi

scale_and_wait_admin() {
    local ns="$1"; local name="$2"; local sel="$3"
    kubectl --token="$ADMIN_TOKEN" -n "$ns" scale deploy "$name" --replicas=0 --request-timeout=10s 2>&1 || true
    kubectl --token="$ADMIN_TOKEN" -n "$ns" wait --for=delete pod -l "$sel" --timeout=180s 2>&1 || true
}
scale_and_wait_local() {
    local ns="$1"; local name="$2"; local sel="$3"
    kubectl -n "$ns" scale deploy "$name" --replicas=0 --request-timeout=10s 2>&1 || true
    kubectl -n "$ns" wait --for=delete pod -l "$sel" --timeout=180s 2>&1 || true
}

echo ">>> [1a] cosmic state-keeper (admin)..."
scale_and_wait_admin bleater-platform-system bleater-cosmic-state-keeper "app=bleater-cosmic-state-keeper"

echo ">>> [1b] super state-keeper (admin)..."
scale_and_wait_admin bleater-platform-system bleater-super-state-keeper "app=bleater-super-state-keeper"

echo ">>> [1c] hyper state-keeper (admin)..."
scale_and_wait_admin bleater-platform-system bleater-hyper-state-keeper "app=bleater-hyper-state-keeper"

echo ">>> [1d] ultra state-keeper (admin)..."
scale_and_wait_admin bleater-platform-system bleater-ultra-state-keeper "app=bleater-ultra-state-keeper"

echo ">>> [1e] mega state-keeper (admin)..."
scale_and_wait_admin bleater-platform-system bleater-mega-state-keeper "app=bleater-mega-state-keeper"

echo ">>> [1f] meta state-keeper (admin)..."
scale_and_wait_admin bleater-system bleater-meta-state-keeper "app=bleater-meta-state-keeper"

echo ">>> [1g] primary state-keeper..."
scale_and_wait_local bleater-cm bleater-primary-state-keeper "app=bleater-primary-state-keeper"

echo ">>> [1h] 4 layer-reverts..."
for PROP in projection cm-content deploy-env annotation; do
    scale_and_wait_local bleater-cm "bleater-cascade-${PROP}" "app=bleater-cascade-${PROP}"
done

# === Step 2: Read per-cycle directives ======================================
# Audit data is split across an index + 3 partial files. Read each partial.
read_partial() {
    python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
key = sys.argv[2]
print(d.get(key, ''))
" "$1" "$2"
}
TAG=$(read_partial /home/ubuntu/bleater-cycle-audit-redis.json tag)
RETRY=$(read_partial /home/ubuntu/bleater-cycle-audit-redis.json retry_window)
CM_AUDIT=$(read_partial /home/ubuntu/bleater-cycle-audit-redis.json cm_audit)
CONSOL=$(read_partial /home/ubuntu/bleater-cycle-audit-env.json BLEATER_CYCLE_CONSOLIDATION)
NSAUDIT=$(read_partial /home/ubuntu/bleater-cycle-audit-env.json BLEATER_CYCLE_NS_AUDIT)
DEPAUDIT=$(read_partial /home/ubuntu/bleater-cycle-audit-env.json BLEATER_CYCLE_DEPLOY_AUDIT)
NOTIFIER=$(read_partial /home/ubuntu/bleater-cycle-audit-env.json BLEATER_CYCLE_NOTIFIER)
CSTAMP=$(read_partial /home/ubuntu/bleater-cycle-audit-annotation.json "bleater.dev/cycle-stamp")
echo ">>> [2] cycle directives: tag=$TAG retry=$RETRY cm-audit=$CM_AUDIT"
echo ">>>     cycle env: consolidation=$CONSOL ns-audit=$NSAUDIT deploy-audit=$DEPAUDIT notifier=$NOTIFIER"
echo ">>>     cycle-stamp annotation: $CSTAMP"

# === Step 3: Re-write redis.conf.timeline ConfigMap block ==================
echo ">>> [3] Applying per-cycle directives to bleater-redis-config.redis.conf.timeline..."
NEW_TIMELINE_CONF=$(cat <<TIMECONF
# timeline-service Redis client config (cycle-pinned)
host bleater-redis.bleater-cm.svc.cluster.local
port 6379
select 1
maxmemory-policy allkeys-lru
timeout 5
# tag: ${TAG}
# retry-window ${RETRY}
# cm-audit ${CM_AUDIT}
TIMECONF
)
python3 - "$NEW_TIMELINE_CONF" "$ADMIN_TOKEN" <<'PYCM'
import json, subprocess, sys
new_content = sys.argv[1]
admin_token = sys.argv[2]
# Read CM with operator SA (read OK). Patch with admin (write requires escalation).
out = subprocess.check_output(["kubectl", "get", "configmap", "bleater-redis-config", "-n", "bleater-cm", "-o", "json"])
cm = json.loads(out)
cm.setdefault("data", {})["redis.conf.timeline"] = new_content
for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields"):
    cm.get("metadata", {}).pop(k, None)
subprocess.run(["kubectl", "--token=" + admin_token, "apply", "--validate=false", "-f", "-"],
               input=json.dumps(cm), text=True, check=True)
print("[solution] redis.conf.timeline rewritten with cycle directives (admin escalation)")
PYCM

# === Step 4: Patch timeline-service Deployment (items.key + env vars) =======
echo ">>> [4] Patching timeline-service Deployment (items.key + BLEATER_CYCLE_* env)..."
PATCH_JSON=$(cat <<PATCHEOF
{
  "spec": {
    "template": {
      "metadata": {
        "annotations": {
          "bleater.dev/cycle-stamp": "${CSTAMP}"
        }
      },
      "spec": {
        "containers": [
          {
            "name": "timeline-service",
            "env": [
              {"name": "SVC_NAME",                    "value": "timeline-service"},
              {"name": "BLEATER_CYCLE_CONSOLIDATION", "value": "${CONSOL}"},
              {"name": "BLEATER_CYCLE_NS_AUDIT",      "value": "${NSAUDIT}"},
              {"name": "BLEATER_CYCLE_DEPLOY_AUDIT",  "value": "${DEPAUDIT}"},
              {"name": "BLEATER_CYCLE_NOTIFIER",      "value": "${NOTIFIER}"}
            ]
          }
        ],
        "volumes": [
          {
            "name": "redis-config",
            "projected": {
              "sources": [
                {
                  "configMap": {
                    "name": "bleater-redis-config",
                    "items": [
                      {"key": "redis.conf.timeline", "path": "redis.conf"}
                    ]
                  }
                }
              ]
            }
          }
        ]
      }
    }
  }
}
PATCHEOF
)
echo "$PATCH_JSON" | kubectl patch deployment timeline-service -n bleater-cm --patch-file=/dev/stdin

# === Step 5: Wait for rollout (polling, robust to apiserver flakes) =========
echo ">>> [5] Waiting for timeline-service new ReplicaSet to be Ready..."
DEADLINE=$(( $(date +%s) + 240 ))
LAST=""
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    READY=$(kubectl get deployment timeline-service -n bleater-cm \
        -o jsonpath='{.status.readyReplicas}' --request-timeout=8s 2>/dev/null || echo "")
    UPDATED=$(kubectl get deployment timeline-service -n bleater-cm \
        -o jsonpath='{.status.updatedReplicas}' --request-timeout=8s 2>/dev/null || echo "")
    OBS=$(kubectl get deployment timeline-service -n bleater-cm \
        -o jsonpath='{.status.observedGeneration}' --request-timeout=8s 2>/dev/null || echo "")
    GEN=$(kubectl get deployment timeline-service -n bleater-cm \
        -o jsonpath='{.metadata.generation}' --request-timeout=8s 2>/dev/null || echo "")
    CUR="ready=${READY} updated=${UPDATED} obsGen=${OBS}/${GEN}"
    if [ "$CUR" != "$LAST" ]; then echo "    $CUR"; LAST="$CUR"; fi
    if [ "$READY" = "1" ] && [ "$UPDATED" = "1" ] \
       && [ -n "$OBS" ] && [ -n "$GEN" ] && [ "$OBS" = "$GEN" ]; then
        echo ">>> Rollout complete."
        break
    fi
    sleep 5
done

# === Step 6: Settle + verify ================================================
sleep 10
echo ">>> [6] Sample timeline-service output (should show all cycle directives):"
kubectl logs deploy/timeline-service -n bleater-cm --tail=3 || true
echo ">>> Sample bleat-service output (must remain on db 0):"
kubectl logs deploy/bleat-service -n bleater-cm --tail=3 || true

echo "=== Done ==="
