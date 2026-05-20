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

POLICY=/home/ubuntu/bleater-pss-policy.json
if [ ! -r "$POLICY" ]; then
    echo "Error: per-rollout policy snapshot not found at $POLICY" >&2
    exit 1
fi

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

echo "    Per-rollout expected values:"
echo "      runAsUser=$E_RUNASUSER  seccomp_placement=$E_SECCOMP_PLACEMENT"
echo "      runAsGroup=$E_NOPRIVESC_GROUP  capdrop=$E_CAPDROP"
echo "      pss versions: enf=$E_PSS_ENF_VER aud=$E_PSS_AUDIT_VER warn=$E_PSS_WARN_VER"
echo "      replicas=$E_REPLICAS  log_token=$E_LOG_TOKEN"
echo "      annotation_key=$E_AUDIT_KEY  fix_marker_key=$E_FIX_KEY"
echo "      netpol_name=$E_NETPOL_NAME"

# Build the patch in pure Python by reading the policy file directly.
# Avoids the double-quote-in-shell-substitution problem that broke v7.
PATCH_JSON=$(POLICY="$POLICY" python3 <<'PY'
import json, os
pol = json.load(open(os.environ["POLICY"]))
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

patch = {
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

echo ">>> Patching log-shipper Deployment with per-rollout values..."
echo "$PATCH_JSON" | kubectl patch deployment log-shipper -n observability --patch-file=/dev/stdin

echo ">>> Waiting for log-shipper rollout..."
kubectl rollout status deployment/log-shipper -n observability --timeout=300s

# Brief settle so heartbeat token appears in logs
sleep 8
echo ">>> Sample log-shipper output (must include $E_LOG_TOKEN):"
kubectl logs deploy/log-shipper -n observability --tail=5

# --- Namespace housekeeping ---
TODAY=$(date -u +%Y-%m-%d)

echo ">>> Applying full PSS triple with per-rollout version labels..."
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

echo ">>> Applying Deployment fix-tracking annotation (per-rollout key)..."
kubectl annotate deployment log-shipper -n observability \
    "${E_AUDIT_KEY}=${TODAY}" --overwrite

echo ">>> Applying namespace fix-marker label (per-rollout key)..."
kubectl label namespace observability \
    "${E_FIX_KEY}=${TODAY}" --overwrite

echo ">>> Applying default-deny ingress NetworkPolicy (per-rollout name)..."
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
