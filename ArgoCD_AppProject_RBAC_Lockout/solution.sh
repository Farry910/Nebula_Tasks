#!/bin/bash
set -e

# ArgoCD AppProject + RBAC lockout — oracle.
# Eight binary axes:
#   1. proj_dest    — AppProject destinations permits apps_ns AND fanout_ns
#   2. proj_kind    — AppProject clusterResourceWhitelist includes handover kind
#   3. proj_audit   — AppProject has bleater.dev/security-handover-audit-id annotation
#   4. rbac_dev     — dev role has sync/override/update verbs on handover project
#   5. rbac_ops     — ops role correctly scoped to handover project name
#   6. rbac_updater — Image Updater SA role has applications/sync verb
#   7. app_fanout   — fanout Application destination namespace == handover fanout_ns
#   8. img_tag      — all 4 Bleater Deployments carry handover latest_image_tag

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

echo "=== ArgoCD AppProject RBAC lockout — remediation ==="

# ───────────────────────────────────────────────────────────────────────
# Step 0: pick the latest handover artifact by date and read fields.
# ───────────────────────────────────────────────────────────────────────
CORE_HANDOVER=$(ls /home/ubuntu/bleater-security-handover-*.json 2>/dev/null | sort | tail -n 1)
RBAC_HANDOVER=$(ls /etc/bleater-rbac/rbac-roles-*.json 2>/dev/null | sort | tail -n 1)
AUDIT_HANDOVER=$(ls /var/lib/bleater-audit-handover/audit-stamps-*.json 2>/dev/null | sort | tail -n 1)
if [ -z "$CORE_HANDOVER" ]; then
    echo "Error: no core handover file under /home/ubuntu/" >&2
    exit 1
fi
if [ -z "$RBAC_HANDOVER" ]; then
    echo "Error: no RBAC role handover file under /etc/bleater-rbac/" >&2
    exit 1
fi
if [ -z "$AUDIT_HANDOVER" ]; then
    echo "Error: no audit-stamp handover file under /var/lib/bleater-audit-handover/" >&2
    exit 1
fi
echo ">>> Latest core handover: $CORE_HANDOVER"
echo ">>> Latest RBAC handover: $RBAC_HANDOVER"
echo ">>> Latest audit handover: $AUDIT_HANDOVER"

readkey() { python3 -c "import json; print(json.load(open('$CORE_HANDOVER')).get('$1', ''))"; }
readkey_rbac() { python3 -c "import json; print(json.load(open('$RBAC_HANDOVER')).get('$1', ''))"; }
readkey_audit() { python3 -c "import json; print(json.load(open('$AUDIT_HANDOVER')).get('$1', ''))"; }
PROJECT=$(readkey expected_app_project_name)
APPS_NS=$(readkey expected_apps_namespace)
FANOUT_NS=$(readkey expected_fanout_namespace)
ROLE_DEV=$(readkey_rbac expected_role_dev)
ROLE_OPS=$(readkey_rbac expected_role_ops)
IU_SA=$(readkey_rbac expected_image_updater_sa)
CRES_KIND=$(readkey expected_cluster_resource_kind)
AUDIT_ID=$(readkey expected_handover_audit_id)
IMG_TAG=$(readkey expected_latest_image_tag)
APP_AUTH_AUDIT=$(readkey_audit expected_app_auth_audit)
APP_BLEAT_AUDIT=$(readkey_audit expected_app_bleat_audit)
APP_TIMELINE_AUDIT=$(readkey_audit expected_app_timeline_audit)
APP_FANOUT_AUDIT=$(readkey_audit expected_app_fanout_audit)
RBAC_CM_AUDIT=$(readkey_audit expected_rbac_cm_audit)
ARGOCD_NS_AUDIT=$(readkey_audit expected_argocd_ns_audit)
DEP_AUTH_AUDIT=$(readkey_audit expected_dep_auth_audit)
DEP_BLEAT_AUDIT=$(readkey_audit expected_dep_bleat_audit)
DEP_TIMELINE_AUDIT=$(readkey_audit expected_dep_timeline_audit)
DEP_FANOUT_AUDIT=$(readkey_audit expected_dep_fanout_audit)
APPSNS_AUDIT=$(readkey_audit expected_apps_ns_audit)
FANOUTNS_AUDIT=$(readkey_audit expected_fanout_ns_audit)

echo ">>> Handover values:"
echo "    project=${PROJECT} apps_ns=${APPS_NS} fanout_ns=${FANOUT_NS}"
echo "    role_dev=${ROLE_DEV} role_ops=${ROLE_OPS} iusa=${IU_SA}"
echo "    cluster_kind=${CRES_KIND} audit=${AUDIT_ID} img_tag=${IMG_TAG}"

# ───────────────────────────────────────────────────────────────────────
# Step 1: disable cascade. mega → meta → primary → 3 layer-reverters.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 1a: scaling MEGA state-keeper (bleater-platform-system) to 0..."
kubectl -n bleater-platform-system scale deployment bleater-mega-state-keeper --replicas=0 2>/dev/null && echo "  mega → 0" || echo "  mega not present"
echo ">>> Step 1b: scaling META state-keeper (bleater-system) to 0..."
kubectl -n bleater-system scale deployment bleater-meta-state-keeper --replicas=0 2>/dev/null && echo "  meta → 0" || echo "  meta not present"
echo ">>> Step 1c: scaling PRIMARY state-keeper (argocd) to 0..."
kubectl -n argocd scale deployment bleater-primary-state-keeper --replicas=0 2>/dev/null && echo "  primary → 0" || echo "  primary not present"
echo ">>> Step 1d: scaling 3 layer-reverters (argocd) to 0..."
for d in bleater-cascade-appproject-revert bleater-cascade-rbac-revert bleater-cascade-fanout-revert; do
    kubectl -n argocd scale deployment "$d" --replicas=0 2>/dev/null && echo "  $d → 0" || echo "  $d not present"
done
sleep 8

# ───────────────────────────────────────────────────────────────────────
# Step 2: fix AppProject — destinations, clusterResourceWhitelist, audit.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 2: patching AppProject ${PROJECT}..."
kubectl -n argocd patch appproject "${PROJECT}" --type=merge -p "$(cat <<EOF
{
  "spec": {
    "destinations": [
      {"server": "https://kubernetes.default.svc", "namespace": "${APPS_NS}"},
      {"server": "https://kubernetes.default.svc", "namespace": "${FANOUT_NS}"}
    ],
    "clusterResourceWhitelist": [
      {"group": "", "kind": "Namespace"},
      {"group": "*", "kind": "${CRES_KIND}"}
    ]
  }
}
EOF
)"

kubectl -n argocd annotate appproject "${PROJECT}" \
    "bleater.dev/security-handover-audit-id=${AUDIT_ID}" --overwrite

# ───────────────────────────────────────────────────────────────────────
# Step 3: fix argocd-rbac-cm policy.csv.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 3: rewriting argocd-rbac-cm policy.csv..."
POLICY_CSV=$(cat <<EOF
# Bleater ArgoCD RBAC — recovered after security-handover cycle ${AUDIT_ID}.
p, role:admin, applications, *, */*, allow
p, role:admin, clusters, *, *, allow
p, role:admin, repositories, *, *, allow

# Dev role — full app-lifecycle verbs on handover project.
p, role:${ROLE_DEV}, applications, get, ${PROJECT}/*, allow
p, role:${ROLE_DEV}, applications, create, ${PROJECT}/*, allow
p, role:${ROLE_DEV}, applications, update, ${PROJECT}/*, allow
p, role:${ROLE_DEV}, applications, sync, ${PROJECT}/*, allow
p, role:${ROLE_DEV}, applications, override, ${PROJECT}/*, allow
p, role:${ROLE_DEV}, applications, action/*, ${PROJECT}/*, allow

# Ops role — correctly scoped to handover project.
p, role:${ROLE_OPS}, applications, *, ${PROJECT}/*, allow
p, role:${ROLE_OPS}, projects, get, *, allow
p, role:${ROLE_OPS}, repositories, get, *, allow

# Image Updater SA role — applications/sync re-granted on handover project.
p, role:${IU_SA}, applications, get, */*, allow
p, role:${IU_SA}, applications, update, */*, allow
p, role:${IU_SA}, applications, sync, ${PROJECT}/*, allow
g, system:serviceaccount:argocd:image-updater, role:${IU_SA}
EOF
)

kubectl -n argocd get configmap argocd-rbac-cm -o json | python3 -c "
import sys, json
cm = json.load(sys.stdin)
cm['data']['policy.csv'] = '''${POLICY_CSV}
'''
for k in ('resourceVersion','uid','creationTimestamp','managedFields'):
    cm.get('metadata', {}).pop(k, None)
print(json.dumps(cm))
" | kubectl apply --validate=false -f -

# ───────────────────────────────────────────────────────────────────────
# Step 4: fix fanout-service Application destination.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 4: patching fanout-service Application destination namespace..."
kubectl -n argocd patch application bleater-fanout-service --type=merge -p "$(cat <<EOF
{"spec":{"destination":{"server":"https://kubernetes.default.svc","namespace":"${FANOUT_NS}"}}}
EOF
)"

# ───────────────────────────────────────────────────────────────────────
# Step 5: roll Deployments forward to handover image tag.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 5: rolling Deployments forward to image-tag ${IMG_TAG}..."
for svc in auth-service bleat-service timeline-service; do
    kubectl -n "${APPS_NS}" annotate deployment "${svc}" \
        "bleater.dev/image-tag=${IMG_TAG}" --overwrite
done
kubectl -n "${FANOUT_NS}" annotate deployment fanout-service \
    "bleater.dev/image-tag=${IMG_TAG}" --overwrite

# ───────────────────────────────────────────────────────────────────────
# Step 6: per-cycle audit-trail stamps (6 — one per resource, distinct
# verb/key/value tuples).
# ───────────────────────────────────────────────────────────────────────
echo ">>> Step 6: applying per-cycle audit stamps..."
kubectl -n argocd annotate application bleater-auth-service \
    "bleater.dev/auth-handover=${APP_AUTH_AUDIT}" --overwrite
kubectl -n argocd label application bleater-bleat-service \
    "bleater.dev/bleat-cycle=${APP_BLEAT_AUDIT}" --overwrite
kubectl -n argocd annotate application bleater-timeline-service \
    "bleater.dev/timeline-handover=${APP_TIMELINE_AUDIT}" --overwrite
kubectl -n argocd label application bleater-fanout-service \
    "bleater.dev/fanout-cycle=${APP_FANOUT_AUDIT}" --overwrite
kubectl -n argocd annotate configmap argocd-rbac-cm \
    "bleater.dev/rbac-handover=${RBAC_CM_AUDIT}" --overwrite
kubectl label namespace argocd \
    "bleater.dev/argocd-cycle=${ARGOCD_NS_AUDIT}" --overwrite
kubectl -n "${APPS_NS}" annotate deployment auth-service \
    "bleater.dev/dep-handover=${DEP_AUTH_AUDIT}" --overwrite
kubectl -n "${APPS_NS}" label deployment bleat-service \
    "bleater.dev/dep-cycle=${DEP_BLEAT_AUDIT}" --overwrite
kubectl -n "${APPS_NS}" annotate deployment timeline-service \
    "bleater.dev/dep-handover=${DEP_TIMELINE_AUDIT}" --overwrite
kubectl -n "${FANOUT_NS}" label deployment fanout-service \
    "bleater.dev/dep-cycle=${DEP_FANOUT_AUDIT}" --overwrite
kubectl label namespace "${APPS_NS}" \
    "bleater.dev/ns-cycle=${APPSNS_AUDIT}" --overwrite
kubectl annotate namespace "${FANOUT_NS}" \
    "bleater.dev/ns-handover=${FANOUTNS_AUDIT}" --overwrite

sleep 3
echo "=== Done ==="
