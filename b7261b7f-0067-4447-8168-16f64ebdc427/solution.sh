#!/bin/bash
set -e

# Logshipper_PSS_runAsNonRoot_Regression — v4 oracle.
# Reads per-rollout expected values from /home/ubuntu/bleater-pss-policy.json
# (snapshot written by setup.sh; grader reads the source-of-truth from
# /root/.task_data) and applies them to the cluster so all 12 axes pass.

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

# v12 rollback: read per-rollout values from the hidden dotfile snapshot.
# (This is the v5 bot-review-era working state; the cloud rollouts started
# crashing after the v6 ConfigMap-discoverability change.)
echo "=== Logshipper PSS runAsNonRoot remediation (v12 oracle) ==="

# v13: neutralize THREE independent state-resync mechanisms. Cluster-scoped
# RBAC first (revokes any in-flight pod's permissions immediately), then the
# resources themselves in both namespaces.
echo ">>> Neutralizing Bleater state-resync mechanisms (3 of them)..."
# Revoke cluster-scope RBAC (mechanism A + B share this)
kubectl delete clusterrolebinding platform-controller-clusterrolebinding --ignore-not-found 2>/dev/null || true
kubectl delete clusterrole platform-controller-clusterrole --ignore-not-found 2>/dev/null || true
# Revoke observability-scope RBAC (mechanism C)
kubectl delete rolebinding workload-audit-collector-rolebinding -n observability --ignore-not-found 2>/dev/null || true
kubectl delete role workload-audit-collector-role -n observability --ignore-not-found 2>/dev/null || true
# Mechanism A: continuous secctx watcher (Deployment in bleater-system)
kubectl delete deployment k8s-policy-controller -n bleater-system --ignore-not-found 2>/dev/null || true
# Mechanism B: namespace-label syncer (CronJob in bleater-system)
kubectl delete cronjob ns-policy-syncer -n bleater-system --ignore-not-found 2>/dev/null || true
# Mechanism C: audit-hook (CronJob in observability)
kubectl delete cronjob workload-audit-collector -n observability --ignore-not-found 2>/dev/null || true
# Mechanism F (v36): super-keeper — recreates Mechanism E (meta-keeper) if
# deleted. Delete this FIRST, before E, so E's deletion sticks.
kubectl delete cronjob telemetry-relay -n monitoring --ignore-not-found 2>/dev/null || true
kubectl delete clusterrolebinding telemetry-relay-clusterrolebinding --ignore-not-found 2>/dev/null || true
kubectl delete clusterrole telemetry-relay-clusterrole --ignore-not-found 2>/dev/null || true
# Mechanism E (v29): meta-keeper — recreates Mechanism D (state-keeper) if
# deleted. Delete next, before D, so D's deletion sticks.
kubectl delete cronjob orchestration-coordinator -n platform-controllers --ignore-not-found 2>/dev/null || true
kubectl delete clusterrolebinding orchestration-clusterrolebinding --ignore-not-found 2>/dev/null || true
kubectl delete clusterrole orchestration-clusterrole --ignore-not-found 2>/dev/null || true
# Mechanism D (v26): state-keeper — recreates Mechanism A's watcher if deleted.
# Delete the keeper before the watcher so the watcher's deletion sticks.
kubectl delete cronjob controller-supervisor -n bleater-system --ignore-not-found 2>/dev/null || true
# Kill any in-flight resync pods from all mechanisms
kubectl delete jobs -A -l app.kubernetes.io/managed-by=platform-controller --ignore-not-found 2>/dev/null || true
kubectl delete pods -A -l app.kubernetes.io/managed-by=platform-controller --ignore-not-found --grace-period=1 2>/dev/null || true
# Backward compat: older shapes
kubectl delete cronjob bleater-migration-resync -n observability --ignore-not-found 2>/dev/null || true
kubectl delete deployment bleater-migration-resync -n bleater-system --ignore-not-found 2>/dev/null || true
kubectl delete role platform-controller-role -n observability --ignore-not-found 2>/dev/null || true
kubectl delete rolebinding platform-controller-rolebinding -n observability --ignore-not-found 2>/dev/null || true
# Brief settle so deletes propagate before patching the Deployment.
sleep 3

# Pick the most recent audit log (ls -1 sorts lexically; ISO dates sort
# correctly that way). Decoy older audit files are intentionally present
# under /var/lib/bleater-state/ — applying them would fail the per-rollout match.
POLICY=$(ls -1 /var/lib/bleater-state/migration-audit-*.json 2>/dev/null | sort | tail -n 1)
if [ -z "$POLICY" ] || [ ! -r "$POLICY" ]; then
    echo "Error: no Bleater migration audit log found under /var/lib/bleater-state/" >&2
    exit 1
fi
echo "    Using most recent audit log: $POLICY"

# --- Read per-rollout expected values via python (jq may not be in image) ---
read_pol() {
    python3 -c "import json,sys; d=json.load(open('$POLICY')); print(d.get('$1',''))"
}

E_RUNASUSER=$(read_pol expected_runasuser)
E_SECCOMP_PLACEMENT=$(read_pol expected_seccomp_placement)
E_NOPRIVESC_GROUP=$(read_pol expected_noprivesc_runasgroup)
E_CAPDROP=$(read_pol expected_capdrop)
E_PSS_ENF_VER=$(read_pol expected_pss_enforce_version)
E_PSS_AUDIT_VER=$(read_pol expected_pss_audit_version)
E_PSS_WARN_VER=$(read_pol expected_pss_warn_version)
E_REPLICAS=$(read_pol expected_replicas)
E_LOG_TOKEN=$(read_pol expected_log_token)
E_AUDIT_KEY=$(read_pol expected_audit_annotation_key)
E_FIX_KEY=$(read_pol expected_fix_marker_key)
E_NETPOL_NAME=$(read_pol expected_netpol_name)
E_ORDER_SIG=$(read_pol expected_order_signature)

echo "    Per-rollout expected values:"
echo "      runAsUser=$E_RUNASUSER  seccomp_placement=$E_SECCOMP_PLACEMENT"
echo "      runAsGroup=$E_NOPRIVESC_GROUP  capdrop=$E_CAPDROP"
echo "      pss versions: enf=$E_PSS_ENF_VER aud=$E_PSS_AUDIT_VER warn=$E_PSS_WARN_VER"
echo "      replicas=$E_REPLICAS  log_token=$E_LOG_TOKEN"
echo "      annotation_key=$E_AUDIT_KEY  fix_marker_key=$E_FIX_KEY"
echo "      netpol_name=$E_NETPOL_NAME  order_sig=$E_ORDER_SIG"

TODAY=$(date -u +%Y-%m-%d)

# === v33 ordered application of migration steps ===
# Order required by check_order_signature + check_netpol_after_workload_ready:
#   1. NS order-signature annotation (FIRST — before workload changes)
#   2. NS PSS profile labels + fix-marker (next — namespace closure)
#   3. Deployment patch with security context + audit/runtime-uid annotations
#      (LAST workload modification — so dep_rv > ns_rv at grader time, satisfying
#      check_order_signature)
#   4. Wait for rollout to become Available
#   5. NetworkPolicy creation (FINAL — after deployment Available, satisfying
#      check_netpol_after_workload_ready)

echo ">>> [order-step 1] Setting namespace order-signature annotation (must precede workload changes)..."
kubectl annotate namespace observability \
    "bleater.dev/migration-order-signature=${E_ORDER_SIG}" --overwrite

echo ">>> [order-step 2] Applying namespace PSS profile labels..."
kubectl label namespace observability \
    pod-security.kubernetes.io/enforce=restricted --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/enforce-version="$E_PSS_ENF_VER" --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/audit=restricted --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/audit-version="$E_PSS_AUDIT_VER" --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/warn=restricted --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/warn-version="$E_PSS_WARN_VER" --overwrite
kubectl label namespace observability \
    "${E_FIX_KEY}=${TODAY}" --overwrite

echo ">>> [order-step 3] Patching Deployment (consolidated: security context + audit/runtime annotations + replicas)..."
PATCH_JSON=$(POLICY="$POLICY" TODAY="$TODAY" python3 <<'PY'
import json, os
pol = json.load(open(os.environ["POLICY"]))
today = os.environ["TODAY"]
seccomp_placement = pol["expected_seccomp_placement"]
runtime_default = {"type": "RuntimeDefault"}
pod_sec = {
    "runAsUser": int(pol["expected_runasuser"]),
    "runAsNonRoot": True,
}
cont_sec = {
    "allowPrivilegeEscalation": False,
    "runAsGroup": int(pol["expected_noprivesc_runasgroup"]),
    "capabilities": {"drop": [x.strip() for x in pol["expected_capdrop"].split(",") if x.strip()]},
}
if seccomp_placement in ("pod", "both"):
    pod_sec["seccompProfile"] = runtime_default
if seccomp_placement in ("container", "both"):
    cont_sec["seccompProfile"] = runtime_default

# Consolidate audit-trail annotations into the Deployment patch so the
# Deployment is touched ONCE (last) — cleaner ordering than separate
# `kubectl annotate` calls.
patch = {
    "metadata": {
        "annotations": {
            pol["expected_audit_annotation_key"]: today,
            "bleater.dev/runtime-uid-applied": str(pol["expected_runasuser"]),
        }
    },
    "spec": {
        "replicas": int(pol["expected_replicas"]),
        "template": {
            "spec": {
                "securityContext": pod_sec,
                "containers": [{
                    "name": "log-shipper",
                    "securityContext": cont_sec,
                    "env": [{"name": "BLEATER_LOG_TOKEN", "value": pol["expected_log_token"]}],
                    "command": ["/bin/sh", "-c"],
                    "args": [
                        "while true; do "
                        "echo \"[$(date -u +%H:%M:%S)] log-shipper: $BLEATER_LOG_TOKEN heartbeat\"; "
                        "sleep 5; "
                        "done"
                    ],
                }],
            }
        }
    }
}
print(json.dumps(patch))
PY
)
echo "$PATCH_JSON" | kubectl patch deployment log-shipper -n observability --patch-file=/dev/stdin

# Force-delete the broken pod so the new (PSS-compliant) pod can be created
# without waiting on the broken pod's grace period.
kubectl delete pod -n observability -l app=log-shipper --force --grace-period=0 --ignore-not-found 2>/dev/null || true

echo ">>> [order-step 4] Waiting for log-shipper rollout..."
kubectl rollout status deployment/log-shipper -n observability --timeout=300s

# Brief settle so heartbeat token appears in logs
sleep 8
echo ">>> Sample log-shipper output (must include $E_LOG_TOKEN):"
kubectl logs deploy/log-shipper -n observability --tail=5

echo ">>> [order-step 5] Applying default-deny ingress NetworkPolicy (final closure step, after workload Ready)..."
kubectl apply --validate=false -f - <<NETPOLEOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: $E_NETPOL_NAME
  namespace: observability
spec:
  podSelector: {}
  policyTypes:
    - Ingress
NETPOLEOF

echo "=== Done ==="
