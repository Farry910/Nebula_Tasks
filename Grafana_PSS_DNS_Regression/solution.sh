#!/bin/bash
set -e

# Grafana_PSS_DNS_Regression — single-bug fix:
#   Grafana Deployment ships with `dnsPolicy: None` + incomplete `dnsConfig`
#   (only `nameservers`; missing `searches` + `options.ndots`). The pod's
#   `/etc/resolv.conf` lacks the cluster's standard search-domain list, so
#   short-form Service hostnames (`prometheus.observability.svc`,
#   `loki.observability.svc`) return NXDOMAIN. Grafana datasource health
#   checks fail; dashboards show "No data".
#
# Fix path (this oracle uses option (a) — revert to dnsPolicy: ClusterFirst,
# drop the custom dnsConfig). Option (b) — complete the dnsConfig with the
# missing fields — is equally valid and the grader accepts both.

# Setup script (root) copies k3s.yaml into /home/ubuntu/.kube/config; prefer
# that location.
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

echo "=== Grafana PSS-migration DNS remediation (oracle) ==="

# Patch the Grafana Deployment: revert dnsPolicy to ClusterFirst and drop the
# now-incomplete custom dnsConfig block. The pod template change auto-rolls
# the deployment.
echo ">>> Reverting Grafana dnsPolicy to ClusterFirst + dropping dnsConfig..."
kubectl patch deployment grafana -n observability --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"},
  {"op":"remove","path":"/spec/template/spec/dnsConfig"}
]'

echo ">>> Waiting for Grafana rollout (Deployment patch triggered it)..."
# Belt-and-braces in case the patch alone didn't bump the pod template hash.
kubectl rollout restart deployment/grafana -n observability
kubectl rollout status deployment/grafana -n observability --timeout=300s

# Pick up the new pod name.
GRAFANA_POD=$(kubectl get pods -n observability -l app=grafana \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}')
echo "    new Grafana pod: $GRAFANA_POD"

# Verify in-pod DNS resolution from the new pod.
echo ">>> Verifying DNS resolution from inside the new Grafana pod..."
kubectl exec -n observability "$GRAFANA_POD" -- getent hosts prometheus.observability.svc
kubectl exec -n observability "$GRAFANA_POD" -- getent hosts loki.observability.svc

# Pull admin credentials and probe Grafana's datasource health-check API.
ADMIN_PASS=$(kubectl get secret grafana-admin -n observability \
    -o jsonpath='{.data.admin_password}' | base64 -d)

echo ">>> Probing Grafana datasource health endpoints..."
# Three consecutive probes proves stability (not a one-off flake).
for i in 1 2 3; do
    P_STATUS=$(kubectl exec -n observability "$GRAFANA_POD" -- \
        curl -sf -u "admin:${ADMIN_PASS}" \
        http://localhost:3000/api/datasources/uid/prometheus-uid/health 2>/dev/null \
        | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "FAIL")
    L_STATUS=$(kubectl exec -n observability "$GRAFANA_POD" -- \
        curl -sf -u "admin:${ADMIN_PASS}" \
        http://localhost:3000/api/datasources/uid/loki-uid/health 2>/dev/null \
        | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "FAIL")
    echo "    probe $i/3: prometheus=${P_STATUS}, loki=${L_STATUS}"
    if [ "$P_STATUS" != "OK" ] || [ "$L_STATUS" != "OK" ]; then
        echo "Error: datasource health check did not return OK on probe $i" >&2
        kubectl logs -n observability "$GRAFANA_POD" --tail=80 || true
        exit 1
    fi
    [ "$i" -lt 3 ] && sleep 5
done

# Brief settle window before the grader runs (matches the Maddy lesson —
# repeated rapid datasource probes can race Grafana's internal cache warmup).
sleep 5

# --- Post-fix audit / namespace hardening (per runbook) ---
# The technical fix above restores datasource health. Bleater's PSS-migration
# closure also requires an audit trail: namespace PSS enforce label, Deployment
# fix-tracking annotation, and namespace fix-marker label.
TODAY=$(date -u +%Y-%m-%d)

echo ">>> Applying PSS namespace enforce label..."
kubectl label namespace observability \
    pod-security.kubernetes.io/enforce=restricted --overwrite

echo ">>> Applying Grafana Deployment fix-tracking annotation..."
kubectl annotate deployment grafana -n observability \
    "bleater.dev/pss-dns-fix-applied=${TODAY}" --overwrite

echo ">>> Applying namespace fix-marker label..."
kubectl label namespace observability \
    "bleater.dev/pss-dns-fix-applied=${TODAY}" --overwrite

# --- Full PSS triple (audit/warn modes alongside enforce) ---
echo ">>> Applying full PSS triple (audit + warn modes)..."
kubectl label namespace observability \
    pod-security.kubernetes.io/audit=restricted --overwrite
kubectl label namespace observability \
    pod-security.kubernetes.io/warn=restricted --overwrite

# --- Default-deny ingress NetworkPolicy (standard hardening) ---
echo ">>> Applying default-deny ingress NetworkPolicy..."
kubectl apply --validate=false -f - <<'NETPOLYAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: observability
spec:
  podSelector: {}
  policyTypes:
    - Ingress
NETPOLYAML

echo "=== Done ==="
