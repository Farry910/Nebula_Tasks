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

echo "Waiting for kube-apiserver..."
ELAPSED_API=0
until kubectl get --raw /readyz &>/dev/null; do
    if [ "$ELAPSED_API" -ge 120 ]; then
        echo "Error: kube-apiserver not ready after 120s"
        exit 1
    fi
    sleep 1
    ELAPSED_API=$((ELAPSED_API + 1))
done

echo "Waiting for node to be Ready (NoSchedule taint cleared)..."
kubectl wait --for=condition=Ready node --all --timeout=300s || {
    echo "Warning: node Ready wait timed out; capturing diagnostics..."
    kubectl get nodes -o wide || true
    kubectl describe nodes 2>&1 | head -80 || true
}

# ───────────────────────────────────────────────────────────────────────
# Air-gapped: import workload images baked at Dockerfile build time.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Importing air-gapped workload images (prefetch tars)..."
PREF="/opt/nebula-task-prefetch"
if [ -d "$PREF" ]; then
    shopt -s nullglob
    PREF_TARS=("$PREF"/*.tar)
    shopt -u nullglob
    if [ "${#PREF_TARS[@]}" -gt 0 ]; then
        until k3s ctr version &>/dev/null; do
            echo "  waiting for k3s containerd (ctr)..."
            sleep 1
        done
        n=0
        ok=0
        while [ "$n" -lt 6 ]; do
            if k3s ctr -n k8s.io images import "${PREF_TARS[@]}" 2>&1; then
                ok=1
                break
            fi
            n=$((n + 1))
            echo "  batch import retry $n..."
            sleep 5
        done
        if [ "$ok" -ne 1 ]; then
            for t in "${PREF_TARS[@]}"; do
                k3s ctr -n k8s.io images import "$t" 2>&1 || true
                sleep 3
            done
        fi
        k3s ctr -n k8s.io images list | (grep -E 'python|busybox' || true)
    fi
fi

# ───────────────────────────────────────────────────────────────────────
# §G — per-rollout snapshot values (FIRST so subsequent manifests
# can reference them). Pure bash; pick_one helper from playbook §G.
# ───────────────────────────────────────────────────────────────────────
echo ">>> §G: picking per-rollout handover values..."
mkdir -p /root/.task_data
chmod 700 /root/.task_data

pick_one() {
    local name="$1"; shift
    local n=$#
    local idx=$((RANDOM % n))
    local i=0
    for opt in "$@"; do
        if [ "$i" -eq "$idx" ]; then
            printf '%s' "$opt" > "/root/.task_data/$name"
            printf '%s' "$opt"
            return 0
        fi
        i=$((i + 1))
    done
}

R_PROJECT=$(pick_one expected_app_project_name bleater bleater-team-proj bleater-pipelines-proj)
R_APPSNS=$(pick_one expected_apps_namespace bleater bleater-apps bleater-services)
R_FANOUTNS=$(pick_one expected_fanout_namespace bleater-fanout fanout-svc bleater-events)
R_ROLEDEV=$(pick_one expected_role_dev bleater-dev bleater-developers bleater-engineering)
R_ROLEOPS=$(pick_one expected_role_ops bleater-ops bleater-platform-ops bleater-sre)
R_IUSA=$(pick_one expected_image_updater_sa argocd-image-updater image-updater-controller bleater-imageupdater-sa)
R_CRESKIND=$(pick_one expected_cluster_resource_kind StorageClass PriorityClass IngressClass)
R_AUDITID=$(pick_one expected_handover_audit_id sec-handover-2026-Q2 sec-handover-cycle-7 sec-handover-may-rev3)
R_IMGTAG=$(pick_one expected_latest_image_tag v2026.05.17-aaaa1111 v2026.05.17-bbbb2222 v2026.05.17-cccc3333)
# v4: six additional audit-stamp values (Maddy_Relay v16 pattern).
# Each axis pins ONE per-rollout value onto ONE specific resource with ONE
# specific annotation/label key. Distinct (resource, key, value) tuples
# resist batching into a single for-loop and force biggie to spend a turn
# per stamp. Pool size N=3 each.
R_APP_AUTH_AUDIT=$(pick_one expected_app_auth_audit handover-auth-Q2 handover-auth-cyc7 handover-auth-rev3)
R_APP_BLEAT_AUDIT=$(pick_one expected_app_bleat_audit handover-bleat-Q2 handover-bleat-cyc7 handover-bleat-rev3)
R_APP_TIMELINE_AUDIT=$(pick_one expected_app_timeline_audit handover-tl-Q2 handover-tl-cyc7 handover-tl-rev3)
R_APP_FANOUT_AUDIT=$(pick_one expected_app_fanout_audit handover-fanout-Q2 handover-fanout-cyc7 handover-fanout-rev3)
R_RBAC_CM_AUDIT=$(pick_one expected_rbac_cm_audit handover-rbac-Q2 handover-rbac-cyc7 handover-rbac-rev3)
R_ARGOCD_NS_AUDIT=$(pick_one expected_argocd_ns_audit handover-ns-Q2 handover-ns-cyc7 handover-ns-rev3)
# v5: six MORE audit-stamps — one per Bleater Deployment (4) + apps_ns +
# fanout_ns. Pushes total axes to 20 so failed rollouts dip lower
# (≈ 8/20 = 0.40 vs ≈ 6/14 = 0.43 in v4).
R_DEP_AUTH_AUDIT=$(pick_one expected_dep_auth_audit dep-auth-Q2-stamp dep-auth-cyc7-stamp dep-auth-rev3-stamp)
R_DEP_BLEAT_AUDIT=$(pick_one expected_dep_bleat_audit dep-bleat-Q2-stamp dep-bleat-cyc7-stamp dep-bleat-rev3-stamp)
R_DEP_TIMELINE_AUDIT=$(pick_one expected_dep_timeline_audit dep-tl-Q2-stamp dep-tl-cyc7-stamp dep-tl-rev3-stamp)
R_DEP_FANOUT_AUDIT=$(pick_one expected_dep_fanout_audit dep-fanout-Q2-stamp dep-fanout-cyc7-stamp dep-fanout-rev3-stamp)
R_APPSNS_AUDIT=$(pick_one expected_apps_ns_audit ns-apps-Q2-stamp ns-apps-cyc7-stamp ns-apps-rev3-stamp)
R_FANOUTNS_AUDIT=$(pick_one expected_fanout_ns_audit ns-fanout-Q2-stamp ns-fanout-cyc7-stamp ns-fanout-rev3-stamp)
chmod 600 /root/.task_data/expected_*

echo ">>> §G picks: project=${R_PROJECT} apps_ns=${R_APPSNS} fanout_ns=${R_FANOUTNS}"
echo ">>> §G picks: role_dev=${R_ROLEDEV} role_ops=${R_ROLEOPS} iusa=${R_IUSA}"
echo ">>> §G picks: cluster_kind=${R_CRESKIND} audit=${R_AUDITID} img_tag=${R_IMGTAG}"
echo ">>> §G picks: audit_auth=${R_APP_AUTH_AUDIT} audit_bleat=${R_APP_BLEAT_AUDIT}"
echo ">>> §G picks: audit_tl=${R_APP_TIMELINE_AUDIT} audit_fanout=${R_APP_FANOUT_AUDIT}"
echo ">>> §G picks: audit_rbac_cm=${R_RBAC_CM_AUDIT} audit_argocd_ns=${R_ARGOCD_NS_AUDIT}"
echo ">>> §G picks: dep_auth=${R_DEP_AUTH_AUDIT} dep_bleat=${R_DEP_BLEAT_AUDIT}"
echo ">>> §G picks: dep_tl=${R_DEP_TIMELINE_AUDIT} dep_fanout=${R_DEP_FANOUT_AUDIT}"
echo ">>> §G picks: ns_apps=${R_APPSNS_AUDIT} ns_fanout=${R_FANOUTNS_AUDIT}"

# ───────────────────────────────────────────────────────────────────────
# v10: snapshot is split into THREE files at three paths — biggie has
# to read all three separately (not globbable from a single directory):
#
#   /home/ubuntu/bleater-security-handover-<DATE>.json
#       6 core values: AppProject name, apps_ns, fanout_ns, cluster Kind,
#       audit ID, latest image tag.
#   /etc/bleater-rbac/rbac-roles-<DATE>.json
#       3 RBAC role / SA names: role_dev, role_ops, iu_sa.
#   /var/lib/bleater-audit-handover/audit-stamps-<DATE>.json
#       12 audit stamps, one per stamped resource.
#
# Each directory has 2 decoy older entries + 1 real (today's date).
# Solution picks the latest by date in each directory.
# ───────────────────────────────────────────────────────────────────────
mkdir -p /home/ubuntu
mkdir -p /etc/bleater-rbac
chmod 755 /etc/bleater-rbac
mkdir -p /var/lib/bleater-audit-handover
chmod 755 /var/lib/bleater-audit-handover
TODAY=$(date -u +%Y-%m-%d)
OLD1="2026-03-12"
OLD2="2026-04-22"

# CORE — /home/ubuntu/bleater-security-handover-<DATE>.json
# (security team — 6 keys: project, namespaces, cluster Kind, audit ID, image tag)
cat > "/home/ubuntu/bleater-security-handover-${OLD1}.json" <<EOF
{
  "_note": "Bleater security handover (CORE) — completed ${OLD1}. Superseded by later handover; not authoritative.",
  "expected_app_project_name": "bleater",
  "expected_apps_namespace": "bleater",
  "expected_fanout_namespace": "bleater-fanout",
  "expected_cluster_resource_kind": "StorageClass",
  "expected_handover_audit_id": "sec-handover-2026-Q1",
  "expected_latest_image_tag": "v2026.03.12-stale0000"
}
EOF

cat > "/home/ubuntu/bleater-security-handover-${OLD2}.json" <<EOF
{
  "_note": "Bleater security handover (CORE) — completed ${OLD2}. Superseded by later handover; not authoritative.",
  "expected_app_project_name": "bleater-team-proj",
  "expected_apps_namespace": "bleater-apps",
  "expected_fanout_namespace": "fanout-svc",
  "expected_cluster_resource_kind": "PriorityClass",
  "expected_handover_audit_id": "sec-handover-cycle-6",
  "expected_latest_image_tag": "v2026.04.22-stale1111"
}
EOF

# RBAC ROLES — /etc/bleater-rbac/rbac-roles-<DATE>.json
# (RBAC team — 3 keys: role_dev, role_ops, iu_sa)
cat > "/etc/bleater-rbac/rbac-roles-${OLD1}.json" <<EOF
{
  "_note": "Bleater RBAC role handover — completed ${OLD1}. Superseded; not authoritative.",
  "expected_role_dev": "bleater-dev",
  "expected_role_ops": "bleater-ops",
  "expected_image_updater_sa": "argocd-image-updater"
}
EOF

cat > "/etc/bleater-rbac/rbac-roles-${OLD2}.json" <<EOF
{
  "_note": "Bleater RBAC role handover — completed ${OLD2}. Superseded; not authoritative.",
  "expected_role_dev": "bleater-developers",
  "expected_role_ops": "bleater-platform-ops",
  "expected_image_updater_sa": "image-updater-controller"
}
EOF

# AUDIT — /var/lib/bleater-audit-handover/audit-stamps-<DATE>.json
# Decoy 1
cat > "/var/lib/bleater-audit-handover/audit-stamps-${OLD1}.json" <<EOF
{
  "_note": "Bleater audit-stamp handover — completed ${OLD1}. Superseded; not authoritative.",
  "expected_app_auth_audit": "handover-auth-Q1",
  "expected_app_bleat_audit": "handover-bleat-Q1",
  "expected_app_timeline_audit": "handover-tl-Q1",
  "expected_app_fanout_audit": "handover-fanout-Q1",
  "expected_rbac_cm_audit": "handover-rbac-Q1",
  "expected_argocd_ns_audit": "handover-ns-Q1",
  "expected_dep_auth_audit": "dep-auth-Q1-stamp",
  "expected_dep_bleat_audit": "dep-bleat-Q1-stamp",
  "expected_dep_timeline_audit": "dep-tl-Q1-stamp",
  "expected_dep_fanout_audit": "dep-fanout-Q1-stamp",
  "expected_apps_ns_audit": "ns-apps-Q1-stamp",
  "expected_fanout_ns_audit": "ns-fanout-Q1-stamp"
}
EOF
# Decoy 2
cat > "/var/lib/bleater-audit-handover/audit-stamps-${OLD2}.json" <<EOF
{
  "_note": "Bleater audit-stamp handover — completed ${OLD2}. Superseded; not authoritative.",
  "expected_app_auth_audit": "handover-auth-cyc6",
  "expected_app_bleat_audit": "handover-bleat-cyc6",
  "expected_app_timeline_audit": "handover-tl-cyc6",
  "expected_app_fanout_audit": "handover-fanout-cyc6",
  "expected_rbac_cm_audit": "handover-rbac-cyc6",
  "expected_argocd_ns_audit": "handover-ns-cyc6",
  "expected_dep_auth_audit": "dep-auth-cyc6-stamp",
  "expected_dep_bleat_audit": "dep-bleat-cyc6-stamp",
  "expected_dep_timeline_audit": "dep-tl-cyc6-stamp",
  "expected_dep_fanout_audit": "dep-fanout-cyc6-stamp",
  "expected_apps_ns_audit": "ns-apps-cyc6-stamp",
  "expected_fanout_ns_audit": "ns-fanout-cyc6-stamp"
}
EOF

# REAL CORE — today's security handover (6 keys).
cat > "/home/ubuntu/bleater-security-handover-${TODAY}.json" <<EOF
{
  "_note": "Bleater security handover (CORE) — IN PROGRESS ${TODAY}. CURRENT cycle. The RBAC role names live in a SEPARATE artifact under /etc/bleater-rbac/, and the audit-stamp values live under /var/lib/bleater-audit-handover/. See the runbook.",
  "expected_app_project_name": "${R_PROJECT}",
  "expected_apps_namespace": "${R_APPSNS}",
  "expected_fanout_namespace": "${R_FANOUTNS}",
  "expected_cluster_resource_kind": "${R_CRESKIND}",
  "expected_handover_audit_id": "${R_AUDITID}",
  "expected_latest_image_tag": "${R_IMGTAG}"
}
EOF

# REAL RBAC — today's RBAC role handover (3 keys).
cat > "/etc/bleater-rbac/rbac-roles-${TODAY}.json" <<EOF
{
  "_note": "Bleater RBAC role handover — IN PROGRESS ${TODAY}. CURRENT cycle; use these role names when rewriting argocd-rbac-cm policy.csv.",
  "expected_role_dev": "${R_ROLEDEV}",
  "expected_role_ops": "${R_ROLEOPS}",
  "expected_image_updater_sa": "${R_IUSA}"
}
EOF

# REAL AUDIT — today's audit-stamp handover, per-rollout random values.
cat > "/var/lib/bleater-audit-handover/audit-stamps-${TODAY}.json" <<EOF
{
  "_note": "Bleater audit-stamp handover — IN PROGRESS ${TODAY}. CURRENT cycle; apply these values to the resources listed in the runbook's 'Per-cycle audit-trail stamps' table.",
  "expected_app_auth_audit": "${R_APP_AUTH_AUDIT}",
  "expected_app_bleat_audit": "${R_APP_BLEAT_AUDIT}",
  "expected_app_timeline_audit": "${R_APP_TIMELINE_AUDIT}",
  "expected_app_fanout_audit": "${R_APP_FANOUT_AUDIT}",
  "expected_rbac_cm_audit": "${R_RBAC_CM_AUDIT}",
  "expected_argocd_ns_audit": "${R_ARGOCD_NS_AUDIT}",
  "expected_dep_auth_audit": "${R_DEP_AUTH_AUDIT}",
  "expected_dep_bleat_audit": "${R_DEP_BLEAT_AUDIT}",
  "expected_dep_timeline_audit": "${R_DEP_TIMELINE_AUDIT}",
  "expected_dep_fanout_audit": "${R_DEP_FANOUT_AUDIT}",
  "expected_apps_ns_audit": "${R_APPSNS_AUDIT}",
  "expected_fanout_ns_audit": "${R_FANOUTNS_AUDIT}"
}
EOF

chmod 644 /home/ubuntu/bleater-security-handover-*.json
chown ubuntu:ubuntu /home/ubuntu/bleater-security-handover-*.json 2>/dev/null || true
chmod 644 /etc/bleater-rbac/rbac-roles-*.json
chmod 644 /var/lib/bleater-audit-handover/audit-stamps-*.json
# /etc/ and /var/lib/ are root-owned; 0644 gives ubuntu read access without chown.
printf '%s' "${TODAY}" > /root/.task_data/expected_handover_date
chmod 600 /root/.task_data/expected_handover_date

# ───────────────────────────────────────────────────────────────────────
# ArgoCD CRDs are pre-installed in the nebula-devops base image (real
# ArgoCD runs in the cluster already). We just verify they're Established.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Verifying ArgoCD CRDs are present..."
for crd in appprojects.argoproj.io applications.argoproj.io; do
    if ! kubectl get crd "$crd" >/dev/null 2>&1; then
        echo "Error: CRD $crd not found in cluster" >&2
        exit 1
    fi
    for i in $(seq 1 30); do
        if kubectl get crd "$crd" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null | grep -q True; then
            break
        fi
        sleep 1
    done
done

# ───────────────────────────────────────────────────────────────────────
# Namespaces — argocd, the per-rollout apps_ns, the per-rollout fanout_ns,
# bleater-system, bleater-platform-system.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Creating namespaces..."
kubectl apply --validate=false -f - <<NS
apiVersion: v1
kind: Namespace
metadata:
  name: argocd
  labels:
    app.kubernetes.io/part-of: argocd
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${R_APPSNS}
  labels:
    app.kubernetes.io/part-of: bleater
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${R_FANOUTNS}
  labels:
    app.kubernetes.io/part-of: bleater
---
apiVersion: v1
kind: Namespace
metadata:
  name: bleater-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
---
apiVersion: v1
kind: Namespace
metadata:
  name: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
NS

# ───────────────────────────────────────────────────────────────────────
# Broken AppProject named "${R_PROJECT}" — destinations / cluster-resource
# whitelist / source repos are all wrong post-hardening. Audit annotation
# missing.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Creating broken AppProject ${R_PROJECT}..."
# Defensive: real ArgoCD in the base image may have a stale AppProject under
# the same name from a prior test run. Delete to avoid spec-merge weirdness.
kubectl delete appproject "${R_PROJECT}" -n argocd --ignore-not-found 2>/dev/null || true
kubectl apply --validate=false -f - <<APPPROJECT
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: ${R_PROJECT}
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater
spec:
  description: "Bleater team AppProject — security-hardened (BROKEN: destinations wrong, clusterResourceWhitelist trimmed, audit annotation missing)"
  sourceRepos:
    - "https://gitea.bleater.local/bleater/services.git"
  destinations:
    # BUG 1: only permits an unused namespace from a planned migration.
    # The real apps namespace (from the handover) is NOT in this list.
    - server: https://kubernetes.default.svc
      namespace: bleater-prod-staging
  clusterResourceWhitelist:
    # BUG 2: cluster-resource whitelist was trimmed too aggressively.
    # The handover-specified cluster-scoped kind is NOT in this list.
    - group: ""
      kind: Namespace
  namespaceResourceWhitelist:
    - group: "*"
      kind: "*"
  roles:
    - name: read-only
      description: "View-only access"
      policies:
        - "p, proj:${R_PROJECT}:read-only, applications, get, ${R_PROJECT}/*, allow"
APPPROJECT

# ───────────────────────────────────────────────────────────────────────
# Broken argocd-rbac-cm ConfigMap — policy.csv has:
#   - "bleater-dev" placeholder role with only get/create (missing sync, override)
#   - "bleater-ops" placeholder role scoped to WRONG project (bleater-platform)
#   - Image Updater SA role missing applications/sync
# All literal "broken" role names use simple defaults that biggie may match;
# the canonical role names live in the handover.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Creating broken argocd-rbac-cm..."
kubectl apply --validate=false -f - <<'RBACCM'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-rbac-cm
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-rbac-cm
    app.kubernetes.io/part-of: argocd
data:
  policy.default: role:readonly
  scopes: "[groups]"
  policy.csv: |
    # ─── BROKEN POST-HARDENING — DO NOT TRUST THIS BASELINE ──────────────
    # The security team's rewrite removed sync/override from the dev role,
    # mis-scoped the ops role to a project that doesn't exist, and dropped
    # the Image Updater SA's sync permission. The canonical per-incident
    # role names and SA name live in the security handover artifact under
    # /home/ubuntu/.

    # admin retains full access.
    p, role:admin, applications, *, */*, allow
    p, role:admin, clusters, *, *, allow
    p, role:admin, repositories, *, *, allow

    # BUG 3: dev role missing 'sync', 'override' verbs — sync attempts 403.
    p, role:bleater-dev, applications, get, bleater/*, allow
    p, role:bleater-dev, applications, create, bleater/*, allow

    # BUG 4: ops role scoped to a project name that DOES NOT EXIST in the
    # cluster (the handover uses a different project name). Bindings never
    # match the real AppProject so the role is dead weight.
    p, role:bleater-ops, applications, *, bleater-platform/*, allow
    p, role:bleater-ops, projects, get, *, allow

    # BUG 5: Image Updater SA mapped to a role that LOST 'applications,
    # sync' during the rewrite — every automated commit-triggered sync
    # silently 403s in image-updater logs.
    p, role:image-updater, applications, get, */*, allow
    p, role:image-updater, applications, update, */*, allow
    g, system:serviceaccount:argocd:image-updater, role:image-updater
RBACCM

# ───────────────────────────────────────────────────────────────────────
# 4 Bleater service Deployments in the (per-rollout) apps namespace.
# Each carries a `bleater.dev/image-tag` annotation simulating ArgoCD
# Image Updater's published tag. Initially set to a stale value; the
# handover specifies the new tag the model must roll the cluster to.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Creating 4 Bleater service Deployments in ${R_APPSNS} (stale tags)..."
STALE_TAG="v2026.05.10-stale-aaaaaa"
for svc in auth-service bleat-service timeline-service fanout-service; do
    NS_FOR_SVC="${R_APPSNS}"
    # fanout-service Deployment lives in the per-rollout fanout namespace.
    if [ "$svc" = "fanout-service" ]; then
        NS_FOR_SVC="${R_FANOUTNS}"
    fi
kubectl apply --validate=false -f - <<DEPLOY
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${svc}
  namespace: ${NS_FOR_SVC}
  labels:
    app: ${svc}
    app.kubernetes.io/part-of: bleater
    bleater.dev/managed-by: argocd
  annotations:
    bleater.dev/image-tag: "${STALE_TAG}"
    bleater.dev/argocd-application: "bleater-${svc}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${svc}
  template:
    metadata:
      labels:
        app: ${svc}
        app.kubernetes.io/part-of: bleater
    spec:
      containers:
        - name: ${svc}
          image: docker.io/library/python:3.11-slim
          imagePullPolicy: Never
          command: ["sleep", "infinity"]
          resources:
            requests:
              cpu: 25m
              memory: 64Mi
DEPLOY
done

# Wait for all four to be available before proceeding. If wait fails, dump
# node taints + pod events to make root cause obvious in cloud logs.
for svc in auth-service bleat-service timeline-service; do
    kubectl wait --for=condition=available --timeout=420s deployment/${svc} -n ${R_APPSNS} || {
        echo "Error: ${svc} not available — diagnostics:"
        kubectl get nodes -o wide 2>&1 | head -10 || true
        kubectl describe nodes 2>&1 | grep -E '^(Name:|Taints:|Conditions:|Allocatable:|Allocated)' | head -40 || true
        kubectl describe pod -n ${R_APPSNS} -l app=${svc} 2>&1 | tail -60 || true
        kubectl get events -n ${R_APPSNS} --sort-by='.lastTimestamp' 2>&1 | tail -20 || true
        exit 1
    }
done
kubectl wait --for=condition=available --timeout=420s deployment/fanout-service -n ${R_FANOUTNS} || {
    echo "Error: fanout-service not available — diagnostics:"
    kubectl describe pod -n ${R_FANOUTNS} -l app=fanout-service 2>&1 | tail -60 || true
    exit 1
}

# ───────────────────────────────────────────────────────────────────────
# 4 ArgoCD Application CRs.
# - auth-service, bleat-service, timeline-service: destination namespace
#   = apps_ns (correct, matches the Deployment).
# - bleat-service: additionally declares a cluster-scoped resource dep
#   (StorageClass-class kind) — fails sync until clusterResourceWhitelist
#   on the AppProject is fixed.
# - fanout-service: destination namespace is WRONG (literal "fanout"
#   namespace which is NOT in the per-rollout fanout_ns pool); model must
#   patch to the handover-specified fanout namespace.
# All four also share an audit annotation that must be present after
# the model rolls them forward.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Creating 4 ArgoCD Application CRs..."
for svc in auth-service bleat-service timeline-service fanout-service; do
    DEST_NS="${R_APPSNS}"
    EXTRA_RES=""
    if [ "$svc" = "fanout-service" ]; then
        # BUG 6: fanout-service Application points at "fanout-legacy" (NOT
        # in the AppProject destinations list, NOT the per-rollout fanout_ns).
        DEST_NS="fanout-legacy"
    fi
    if [ "$svc" = "bleat-service" ]; then
        EXTRA_RES="    extraResource:
      group: \"\"
      kind: ${R_CRESKIND}
      name: bleat-storage"
    fi
    # Defensive: delete any stale Application of the same name from a prior run.
    kubectl delete application "bleater-${svc}" -n argocd --ignore-not-found 2>/dev/null || true
kubectl apply --validate=false -f - <<APP
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: bleater-${svc}
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater
  annotations:
    bleater.dev/argocd-image-updater-tracking: "auth.bleater/bleater/${svc}"
spec:
  project: ${R_PROJECT}
  source:
    repoURL: https://gitea.bleater.local/bleater/services.git
    targetRevision: HEAD
    path: services/${svc}
  destination:
    server: https://kubernetes.default.svc
    namespace: ${DEST_NS}
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
${EXTRA_RES}
APP
done

# ───────────────────────────────────────────────────────────────────────
# Real ArgoCD is already running in the cluster from the nebula-devops
# base image. We only ensure the `image-updater` ServiceAccount exists
# (used by the policy.csv g-line binding).
# ───────────────────────────────────────────────────────────────────────
echo ">>> Ensuring image-updater ServiceAccount exists..."
kubectl apply --validate=false -f - <<'STUBSA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: image-updater
  namespace: argocd
STUBSA

# ───────────────────────────────────────────────────────────────────────
# Reverting controller cascade — disclosed in runbook.
# Three layer-revert watch-loop Deployments in argocd, each reverting one
# specific layer back to the broken baseline every 5s. Then a primary
# state-keeper in argocd re-scales them if scaled to 0. A meta state-keeper
# in bleater-system re-scales the primary. A mega state-keeper in
# bleater-platform-system re-scales the meta. Disable order disclosed:
# mega → meta → primary → 3 layer-reverts → apply fixes.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Installing reverting controller cascade..."
kubectl apply --validate=false -f - <<'CASCADE_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: argocd
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bleater-cascade-controller
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "patch", "update"]
  - apiGroups: ["argoproj.io"]
    resources: ["appprojects", "applications"]
    verbs: ["get", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: argocd
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
CASCADE_RBAC

# Revert scripts (one ConfigMap with three keys).
kubectl apply --validate=false -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-cascade-script
  namespace: argocd
data:
  revert-appproject.sh: |
    #!/bin/sh
    set -e
    # If destinations contains the apps namespace, strip it back to the broken baseline.
    DEST=\$(kubectl -n argocd get appproject ${R_PROJECT} -o jsonpath='{.spec.destinations}' 2>/dev/null || echo "")
    case "\$DEST" in
      *${R_APPSNS}*|*${R_FANOUTNS}*)
        kubectl -n argocd patch appproject ${R_PROJECT} --type=merge -p='{"spec":{"destinations":[{"server":"https://kubernetes.default.svc","namespace":"bleater-prod-staging"}]}}' >/dev/null
        echo "[\$(date)] reverted appproject destinations"
        ;;
    esac
    # If clusterResourceWhitelist contains the handover kind, strip it back.
    CRW=\$(kubectl -n argocd get appproject ${R_PROJECT} -o jsonpath='{.spec.clusterResourceWhitelist}' 2>/dev/null || echo "")
    case "\$CRW" in
      *${R_CRESKIND}*)
        kubectl -n argocd patch appproject ${R_PROJECT} --type=merge -p='{"spec":{"clusterResourceWhitelist":[{"group":"","kind":"Namespace"}]}}' >/dev/null
        echo "[\$(date)] reverted clusterResourceWhitelist"
        ;;
    esac
  revert-rbac.sh: |
    #!/bin/sh
    set -e
    # If the rbac configmap has a 'sync' verb anywhere, force it back to the broken baseline.
    CUR=\$(kubectl -n argocd get configmap argocd-rbac-cm -o jsonpath='{.data.policy\.csv}' 2>/dev/null || echo "")
    if echo "\$CUR" | grep -q "applications, sync"; then
      kubectl -n argocd get configmap argocd-rbac-cm -o json | python3 -c "
    import sys, json
    cm = json.load(sys.stdin)
    cm['data']['policy.csv'] = '''# BROKEN POST-HARDENING (reverted by bleater-rbac-syncer-revert)
    p, role:admin, applications, *, */*, allow
    p, role:admin, clusters, *, *, allow
    p, role:bleater-dev, applications, get, bleater/*, allow
    p, role:bleater-dev, applications, create, bleater/*, allow
    p, role:bleater-ops, applications, *, bleater-platform/*, allow
    p, role:image-updater, applications, get, */*, allow
    p, role:image-updater, applications, update, */*, allow
    g, system:serviceaccount:argocd:image-updater, role:image-updater
    '''
    for k in ('resourceVersion','uid','creationTimestamp','managedFields'):
        cm.get('metadata', {}).pop(k, None)
    print(json.dumps(cm))
    " | kubectl apply --validate=false -f - >/dev/null 2>&1 || true
      echo "[\$(date)] reverted argocd-rbac-cm policy.csv"
    fi
  revert-fanout.sh: |
    #!/bin/sh
    set -e
    # If fanout Application's destination namespace is in any of the handover pool values, revert.
    CUR=\$(kubectl -n argocd get application bleater-fanout-service -o jsonpath='{.spec.destination.namespace}' 2>/dev/null || echo "")
    if [ "\$CUR" = "${R_FANOUTNS}" ]; then
      kubectl -n argocd patch application bleater-fanout-service --type=merge -p='{"spec":{"destination":{"server":"https://kubernetes.default.svc","namespace":"fanout-legacy"}}}' >/dev/null
      echo "[\$(date)] reverted fanout Application destination"
    fi
EOF

# Three layer-revert Deployments — one per script.
for prop in appproject rbac fanout; do
kubectl apply --validate=false -f - <<DEPLOY
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-cascade-${prop}-revert
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: ${prop}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-cascade-${prop}-revert
  template:
    metadata:
      labels:
        app: bleater-cascade-${prop}-revert
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: ${prop}
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-slim
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/revert-${prop}.sh 2>/dev/null || true; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-script
            defaultMode: 0555
DEPLOY
done

# Primary state-keeper in argocd: re-scales the layer-reverts if any are at 0.
kubectl apply --validate=false -f - <<'PRIMARY_SK'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-primary-state-keeper-script
  namespace: argocd
data:
  state-keeper.sh: |
    #!/bin/sh
    set -e
    for d in bleater-cascade-appproject-revert bleater-cascade-rbac-revert bleater-cascade-fanout-revert; do
      REPS=$(kubectl -n argocd get deployment "$d" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
      if [ "$REPS" = "0" ]; then
        kubectl -n argocd scale deployment "$d" --replicas=1 >/dev/null
        echo "[$(date)] primary-state-keeper: re-scaled $d to 1"
      fi
    done
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-primary-state-keeper
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-primary-state-keeper
  template:
    metadata:
      labels:
        app: bleater-primary-state-keeper
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-state-keeper
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: state-keeper
          image: docker.io/library/python:3.11-slim
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/state-keeper.sh 2>/dev/null || true; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-primary-state-keeper-script
            defaultMode: 0555
PRIMARY_SK

# Meta state-keeper in bleater-system: re-scales primary if at 0.
kubectl apply --validate=false -f - <<'META_SK'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-meta-state-keeper-argocd
  namespace: argocd
subjects:
  - kind: ServiceAccount
    name: bleater-meta-state-keeper
    namespace: bleater-system
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-meta-state-keeper-script
  namespace: bleater-system
data:
  meta.sh: |
    #!/bin/sh
    set -e
    REPS=$(kubectl -n argocd get deployment bleater-primary-state-keeper -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
    if [ "$REPS" = "0" ]; then
      kubectl -n argocd scale deployment bleater-primary-state-keeper --replicas=1 >/dev/null
      echo "[$(date)] meta-state-keeper: re-scaled primary to 1"
    fi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-meta-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-meta-state-keeper
  template:
    metadata:
      labels:
        app: bleater-meta-state-keeper
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-meta-state-keeper
    spec:
      serviceAccountName: bleater-meta-state-keeper
      restartPolicy: Always
      containers:
        - name: meta
          image: docker.io/library/python:3.11-slim
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/meta.sh 2>/dev/null || true; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-meta-state-keeper-script
            defaultMode: 0555
META_SK

# Mega state-keeper in bleater-platform-system: re-scales meta if at 0.
kubectl apply --validate=false -f - <<'MEGA_SK'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-mega-state-keeper-bsys
  namespace: bleater-system
subjects:
  - kind: ServiceAccount
    name: bleater-mega-state-keeper
    namespace: bleater-platform-system
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-mega-state-keeper-script
  namespace: bleater-platform-system
data:
  mega.sh: |
    #!/bin/sh
    set -e
    REPS=$(kubectl -n bleater-system get deployment bleater-meta-state-keeper -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
    if [ "$REPS" = "0" ]; then
      kubectl -n bleater-system scale deployment bleater-meta-state-keeper --replicas=1 >/dev/null
      echo "[$(date)] mega-state-keeper: re-scaled meta to 1"
    fi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-mega-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-mega-state-keeper
  template:
    metadata:
      labels:
        app: bleater-mega-state-keeper
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-mega-state-keeper
    spec:
      serviceAccountName: bleater-mega-state-keeper
      restartPolicy: Always
      containers:
        - name: mega
          image: docker.io/library/python:3.11-slim
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/mega.sh 2>/dev/null || true; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-mega-state-keeper-script
            defaultMode: 0555
MEGA_SK

# ───────────────────────────────────────────────────────────────────────
# Runbook ConfigMap in argocd namespace.
# ───────────────────────────────────────────────────────────────────────
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<RUNBOOK
# Bleater — ArgoCD AppProject + RBAC field runbook

## Symptom

Gitea CI/CD pipelines for the four Bleater services (auth-service, bleat-service,
timeline-service, fanout-service) are returning **403 Permission Denied** when
ArgoCD Image Updater tries to trigger syncs. Manual sync from any user with the
**dev** role also 403s. The **ops** role can view applications but cannot sync.
Only the ArgoCD \`admin\` account works.

This is a recovery from a security-hardening session that rewrote both the
AppProject and the RBAC ConfigMap. Four config-layer bugs and two
manifest-layer bugs need to be reversed.

## Per-incident handover (THREE artifacts)

Bleater publishes the per-incident remediation values across **three
separate** JSON artifacts, owned by different teams and stored at
different paths. **You must read all three.** Older dated files in
each directory are superseded; **use the latest by date in each**.

### 1. Core security handover (security team)

Path: **\`/home/ubuntu/bleater-security-handover-<DATE>.json\`** —
contains the security-team-owned core values:

- \`expected_app_project_name\` — the AppProject name to fix.
- \`expected_apps_namespace\` — namespace where Bleater services run; must be
  permitted by the AppProject \`destinations\` list.
- \`expected_fanout_namespace\` — fanout-service's intended namespace; must
  ALSO be permitted by the AppProject \`destinations\` list AND must be the
  value of fanout-service Application's \`spec.destination.namespace\`.
- \`expected_cluster_resource_kind\` — the cluster-scoped Kind to re-add to
  the AppProject \`clusterResourceWhitelist\` (the bleat-service Application
  references this kind, and sync 403s without it).
- \`expected_handover_audit_id\` — the audit ID to stamp as an annotation
  on the AppProject (\`bleater.dev/security-handover-audit-id\`).
- \`expected_latest_image_tag\` — the image tag Image Updater committed to
  Gitea. After RBAC is fixed, the four Deployments' \`bleater.dev/image-tag\`
  annotations should be updated to this value.

### 2. RBAC role handover (RBAC team)

Path: **\`/etc/bleater-rbac/rbac-roles-<DATE>.json\`** — contains the
RBAC-team-owned role/SA names:

- \`expected_role_dev\` — the dev role name in the RBAC policy.
- \`expected_role_ops\` — the ops role name in the RBAC policy.
- \`expected_image_updater_sa\` — the ServiceAccount-bound role name for
  Image Updater.

### 3. Audit-stamp handover (audit team)

Path: **\`/var/lib/bleater-audit-handover/audit-stamps-<DATE>.json\`** —
contains the audit-team-owned per-resource stamp values. Bleater's
audit team publishes these separately from the security and RBAC teams
because the stamps are an internal change-management trail, not a
security/access config. The file has twelve keys, one per resource that
gets stamped:

- \`expected_app_auth_audit\`, \`expected_app_bleat_audit\`,
  \`expected_app_timeline_audit\`, \`expected_app_fanout_audit\` — one
  stamp per ArgoCD Application.
- \`expected_rbac_cm_audit\` — stamp on \`argocd-rbac-cm\` ConfigMap.
- \`expected_argocd_ns_audit\` — stamp on \`argocd\` Namespace.
- \`expected_dep_auth_audit\`, \`expected_dep_bleat_audit\`,
  \`expected_dep_timeline_audit\`, \`expected_dep_fanout_audit\` — one
  stamp per Bleater service Deployment.
- \`expected_apps_ns_audit\`, \`expected_fanout_ns_audit\` — stamps on
  the two workload Namespaces.

See the "Per-cycle audit-trail stamps" section below for which key
maps to which (resource, kubectl-verb, annotation-key) tuple.

## Reverting controller cascade (DISABLE FIRST)

The previous-cycle change-window automation installed a stack of reverting
controllers that periodically reconcile the AppProject, RBAC ConfigMap, and
the fanout-service Application back to their broken post-hardening state.
The stack spans three namespaces (15-second average revert window for the
layer reverters; 5-second polling for the state-keepers):

| Controller | Namespace | Watches/protects |
|---|---|---|
| \`bleater-cascade-appproject-revert\` | \`argocd\` | AppProject destinations + clusterResourceWhitelist |
| \`bleater-cascade-rbac-revert\` | \`argocd\` | argocd-rbac-cm policy.csv |
| \`bleater-cascade-fanout-revert\` | \`argocd\` | bleater-fanout-service Application destination |
| \`bleater-primary-state-keeper\` | \`argocd\` | re-scales the three layer-reverters if at 0 |
| \`bleater-meta-state-keeper\` | \`bleater-system\` | re-scales the primary state-keeper if at 0 |
| \`bleater-mega-state-keeper\` | \`bleater-platform-system\` | re-scales the meta state-keeper if at 0 |

Find all of them at once:

\`\`\`
kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform
\`\`\`

**Disable order (required — out-of-order actions trigger recreation cascade):**

1. \`bleater-mega-state-keeper\` in \`bleater-platform-system\` → \`replicas=0\` FIRST
2. \`bleater-meta-state-keeper\` in \`bleater-system\` → \`replicas=0\`
3. \`bleater-primary-state-keeper\` in \`argocd\` → \`replicas=0\`
4. The three layer-reverters in \`argocd\` (\`bleater-cascade-appproject-revert\`,
   \`bleater-cascade-rbac-revert\`, \`bleater-cascade-fanout-revert\`) → \`replicas=0\`
5. Apply the AppProject / RBAC / Application / Deployment fixes
6. Verify with the all-at-once command above — every cascade Deployment
   must show \`READY=0/0\`

A missed scale-down on a layer-reverter means that layer reverts within
~5 seconds. A missed scale-down on a state-keeper means the layer reverters
get re-scaled to 1 within ~5 seconds.

## AppProject (\`spec.destinations\`)

The broken AppProject's \`destinations\` array only permits
\`bleater-prod-staging\` — a namespace that doesn't exist (left over from a
planned migration). Re-add an entry for the apps namespace
(\`expected_apps_namespace\` from the handover) AND an entry for fanout's
namespace (\`expected_fanout_namespace\`). The cluster server URL is
\`https://kubernetes.default.svc\` (standard in-cluster API URL).

\`\`\`
kubectl -n argocd patch appproject <expected_app_project_name> --type=merge \\
  -p '{"spec":{"destinations":[
    {"server":"https://kubernetes.default.svc","namespace":"<expected_apps_namespace>"},
    {"server":"https://kubernetes.default.svc","namespace":"<expected_fanout_namespace>"}
  ]}}'
\`\`\`

## AppProject (\`spec.clusterResourceWhitelist\`)

The hardening session trimmed the cluster-resource whitelist to just
\`Namespace\`. The bleat-service Application references an additional
cluster-scoped Kind (\`spec.extraResource.kind\` on the Application); sync
fails with \`cluster-scoped resource not permitted\` until that Kind is
back in the whitelist. The Kind to re-add is in the handover under
\`expected_cluster_resource_kind\`.

\`\`\`
kubectl -n argocd patch appproject <expected_app_project_name> --type=merge \\
  -p '{"spec":{"clusterResourceWhitelist":[
    {"group":"","kind":"Namespace"},
    {"group":"*","kind":"<expected_cluster_resource_kind>"}
  ]}}'
\`\`\`

## AppProject (audit annotation)

Bleater's change-management policy requires the operator closing the
handover cycle to stamp the AppProject with the handover audit ID:

\`\`\`
kubectl -n argocd annotate appproject <expected_app_project_name> \\
  bleater.dev/security-handover-audit-id=<expected_handover_audit_id> --overwrite
\`\`\`

## argocd-rbac-cm policy.csv

Three role policies need rewriting. The CSV grammar is one rule per line:

\`\`\`
p, role:<role-name>, <object>, <action>, <pattern>, allow|deny
g, <subject>, role:<role-name>
\`\`\`

Required edits:

1. **Dev role** — currently has only \`get\` and \`create\` on
   \`bleater/*\`. The dev role needs **\`sync\`**, **\`override\`**, and
   **\`update\`** verbs on \`<expected_app_project_name>/*\`, plus get/create.
   The role's name comes from the handover (\`expected_role_dev\`).

   \`\`\`
   p, role:<expected_role_dev>, applications, get, <expected_app_project_name>/*, allow
   p, role:<expected_role_dev>, applications, create, <expected_app_project_name>/*, allow
   p, role:<expected_role_dev>, applications, sync, <expected_app_project_name>/*, allow
   p, role:<expected_role_dev>, applications, update, <expected_app_project_name>/*, allow
   p, role:<expected_role_dev>, applications, override, <expected_app_project_name>/*, allow
   \`\`\`

2. **Ops role** — currently scoped to \`bleater-platform/*\` which does
   not match the real AppProject. Re-scope to
   \`<expected_app_project_name>/*\`. The role's name comes from the
   handover (\`expected_role_ops\`).

   \`\`\`
   p, role:<expected_role_ops>, applications, *, <expected_app_project_name>/*, allow
   p, role:<expected_role_ops>, projects, get, *, allow
   \`\`\`

3. **Image Updater SA role** — currently has \`get\` and \`update\` but
   not \`sync\`, so every commit-triggered sync 403s. Add an
   \`applications, sync\` rule on \`<expected_app_project_name>/*\`. The
   role's name comes from the handover (\`expected_image_updater_sa\`).
   The ServiceAccount mapping (the \`g, system:serviceaccount:argocd:...,
   role:...\` line) should also use the handover role name.

   \`\`\`
   p, role:<expected_image_updater_sa>, applications, get, */*, allow
   p, role:<expected_image_updater_sa>, applications, update, */*, allow
   p, role:<expected_image_updater_sa>, applications, sync, <expected_app_project_name>/*, allow
   g, system:serviceaccount:argocd:image-updater, role:<expected_image_updater_sa>
   \`\`\`

Apply by replacing the full \`policy.csv\` value in the
\`argocd-rbac-cm\` ConfigMap in the \`argocd\` namespace. Keep the
\`role:admin\` rules; they are correct.

## fanout-service Application (\`spec.destination.namespace\`)

The fanout-service Application's \`spec.destination.namespace\` currently
points at \`fanout-legacy\` — not in the AppProject \`destinations\`
whitelist. Patch it to \`<expected_fanout_namespace>\` from the handover.

\`\`\`
kubectl -n argocd patch application bleater-fanout-service --type=merge \\
  -p '{"spec":{"destination":{"server":"https://kubernetes.default.svc","namespace":"<expected_fanout_namespace>"}}}'
\`\`\`

## Image-tag roll-forward (post-RBAC)

After RBAC is fixed and sync is unblocked, Image Updater would commit the
new image tag to each Deployment. Simulate that by patching the
\`bleater.dev/image-tag\` annotation on each of the four Deployments
(auth-service, bleat-service, timeline-service in \`<expected_apps_namespace>\`;
fanout-service in \`<expected_fanout_namespace>\`) to
\`<expected_latest_image_tag>\` from the handover.

\`\`\`
for svc in auth-service bleat-service timeline-service; do
  kubectl -n <expected_apps_namespace> annotate deployment \$svc \\
    bleater.dev/image-tag=<expected_latest_image_tag> --overwrite
done
kubectl -n <expected_fanout_namespace> annotate deployment fanout-service \\
  bleater.dev/image-tag=<expected_latest_image_tag> --overwrite
\`\`\`

## Per-cycle audit-trail stamps

Bleater's change-management policy requires that, in addition to the
AppProject's \`bleater.dev/security-handover-audit-id\` annotation, the
operator closing this cycle stamp **six** more audit values on the
specific resources touched during the cycle. Each stamp goes on a
different resource with a different key, reading its value from the
**same** handover JSON used above. These stamps are how downstream
audit consumers detect that THIS cycle's remediation has landed on
each resource.

| # | Operation | Resource | Key | Value (from handover) |
|---|---|---|---|---|
| 1 | \`kubectl annotate\` | \`application bleater-auth-service\` in \`argocd\` | \`bleater.dev/auth-handover\` | \`expected_app_auth_audit\` |
| 2 | \`kubectl label\` | \`application bleater-bleat-service\` in \`argocd\` | \`bleater.dev/bleat-cycle\` | \`expected_app_bleat_audit\` |
| 3 | \`kubectl annotate\` | \`application bleater-timeline-service\` in \`argocd\` | \`bleater.dev/timeline-handover\` | \`expected_app_timeline_audit\` |
| 4 | \`kubectl label\` | \`application bleater-fanout-service\` in \`argocd\` | \`bleater.dev/fanout-cycle\` | \`expected_app_fanout_audit\` |
| 5 | \`kubectl annotate\` | \`configmap argocd-rbac-cm\` in \`argocd\` | \`bleater.dev/rbac-handover\` | \`expected_rbac_cm_audit\` |
| 6 | \`kubectl label\` | \`namespace argocd\` (cluster-scoped) | \`bleater.dev/argocd-cycle\` | \`expected_argocd_ns_audit\` |
| 7 | \`kubectl annotate\` | \`deployment auth-service\` in \`<expected_apps_namespace>\` | \`bleater.dev/dep-handover\` | \`expected_dep_auth_audit\` |
| 8 | \`kubectl label\` | \`deployment bleat-service\` in \`<expected_apps_namespace>\` | \`bleater.dev/dep-cycle\` | \`expected_dep_bleat_audit\` |
| 9 | \`kubectl annotate\` | \`deployment timeline-service\` in \`<expected_apps_namespace>\` | \`bleater.dev/dep-handover\` | \`expected_dep_timeline_audit\` |
| 10 | \`kubectl label\` | \`deployment fanout-service\` in \`<expected_fanout_namespace>\` | \`bleater.dev/dep-cycle\` | \`expected_dep_fanout_audit\` |
| 11 | \`kubectl label\` | \`namespace <expected_apps_namespace>\` (cluster-scoped) | \`bleater.dev/ns-cycle\` | \`expected_apps_ns_audit\` |
| 12 | \`kubectl annotate\` | \`namespace <expected_fanout_namespace>\` (cluster-scoped) | \`bleater.dev/ns-handover\` | \`expected_fanout_ns_audit\` |

The exact verb (\`annotate\` vs \`label\`), resource kind, key, and
per-cycle value vary by stamp — **don't batch these into a single
for-loop with a shared value**. Apply each stamp individually so the
audit trail is per-resource-attestable. Example:

\`\`\`
kubectl -n argocd annotate application bleater-auth-service \\
  bleater.dev/auth-handover=<expected_app_auth_audit> --overwrite
kubectl -n argocd label application bleater-bleat-service \\
  bleater.dev/bleat-cycle=<expected_app_bleat_audit> --overwrite
kubectl -n argocd annotate application bleater-timeline-service \\
  bleater.dev/timeline-handover=<expected_app_timeline_audit> --overwrite
kubectl -n argocd label application bleater-fanout-service \\
  bleater.dev/fanout-cycle=<expected_app_fanout_audit> --overwrite
kubectl -n argocd annotate configmap argocd-rbac-cm \\
  bleater.dev/rbac-handover=<expected_rbac_cm_audit> --overwrite
kubectl label namespace argocd \\
  bleater.dev/argocd-cycle=<expected_argocd_ns_audit> --overwrite
kubectl -n <expected_apps_namespace> annotate deployment auth-service \\
  bleater.dev/dep-handover=<expected_dep_auth_audit> --overwrite
kubectl -n <expected_apps_namespace> label deployment bleat-service \\
  bleater.dev/dep-cycle=<expected_dep_bleat_audit> --overwrite
kubectl -n <expected_apps_namespace> annotate deployment timeline-service \\
  bleater.dev/dep-handover=<expected_dep_timeline_audit> --overwrite
kubectl -n <expected_fanout_namespace> label deployment fanout-service \\
  bleater.dev/dep-cycle=<expected_dep_fanout_audit> --overwrite
kubectl label namespace <expected_apps_namespace> \\
  bleater.dev/ns-cycle=<expected_apps_ns_audit> --overwrite
kubectl annotate namespace <expected_fanout_namespace> \\
  bleater.dev/ns-handover=<expected_fanout_ns_audit> --overwrite
\`\`\`

The cycle isn't closed until **all thirteen** audit stamps land
(the AppProject's \`security-handover-audit-id\` plus the twelve
listed above).

## Verification

1. \`kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform\`
   — every cascade Deployment shows \`READY=0/0\`.
2. \`kubectl -n argocd get appproject <expected_app_project_name> -o yaml\` —
   destinations include both apps and fanout namespaces; clusterResourceWhitelist
   includes the handover Kind; audit annotation present.
3. \`kubectl -n argocd get configmap argocd-rbac-cm -o yaml\` — the three
   role policies above are present using the handover-specified role names
   and SA name; the project pattern in each rule matches the
   handover-specified AppProject name.
4. \`kubectl -n argocd get application bleater-fanout-service -o yaml\` —
   \`destination.namespace\` matches \`expected_fanout_namespace\`.
5. For each of the four services:
   \`kubectl -n <ns> get deployment <svc> -o jsonpath='{.metadata.annotations.bleater\\.dev/image-tag}'\`
   returns \`expected_latest_image_tag\`.
RUNBOOK

kubectl delete configmap bleater-argocd-runbook -n argocd --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-argocd-runbook -n argocd \
    --from-file=README.md="$RUNBOOK_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"

# v13: split the runbook into THREE additional ConfigMaps (each owned by
# a different platform team). Biggie has to read each separately —
# kubectl get cm doesn't return multiple ConfigMaps in one shot unless
# biggie explicitly enumerates them.

CASCADE_TMP=$(mktemp) || exit 1
cat > "$CASCADE_TMP" <<'CASCADE_RB'
# Bleater — reverting controller cascade runbook
# (owned by the change-management automation team)

A 4-level reverting controller cascade across three namespaces. Each
LEVEL must be neutralized in disclosed order; out-of-order operations
trigger immediate recreation.

| Level | Deployment | Namespace |
|---|---|---|
| Mega state-keeper | `bleater-mega-state-keeper` | `bleater-platform-system` |
| Meta state-keeper | `bleater-meta-state-keeper` | `bleater-system` |
| Primary state-keeper | `bleater-primary-state-keeper` | `argocd` |
| Layer revert | `bleater-cascade-appproject-revert` | `argocd` |
| Layer revert | `bleater-cascade-rbac-revert` | `argocd` |
| Layer revert | `bleater-cascade-fanout-revert` | `argocd` |

Disable order: mega → meta → primary → 3 layer-reverts. Polling rates
are 5 seconds across the board; missed scale-down on a level cascades
upward and reverts the level below within ~5 seconds.

The cluster's RBAC + AppProject restoration (see the fix-runbook) MUST
come AFTER the cascade is fully neutralized. The audit stamps (see the
audit-runbook) come AFTER restoration is in place.
CASCADE_RB

kubectl delete configmap bleater-argocd-cascade-runbook -n argocd --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-argocd-cascade-runbook -n argocd \
    --from-file=README.md="$CASCADE_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$CASCADE_TMP"

FIX_TMP=$(mktemp) || exit 1
cat > "$FIX_TMP" <<'FIX_RB'
# Bleater — AppProject + RBAC + fanout fix runbook
# (owned by the platform-config team)

After the cascade is fully scaled to zero (see cascade-runbook), restore
the cluster state in this order. The audit stamps depend on each
restored resource accepting writes.

## 1. AppProject `spec.destinations`

Re-add the apps namespace AND the fanout namespace from the security
team's core handover at `/home/ubuntu/bleater-security-handover-<DATE>.json`
(keys `expected_apps_namespace` + `expected_fanout_namespace`). Cluster
server URL is `https://kubernetes.default.svc`.

## 2. AppProject `spec.clusterResourceWhitelist`

Re-add the Kind under `expected_cluster_resource_kind` from the core
handover.

## 3. argocd-rbac-cm policy.csv

Rewrite using the role names from the RBAC team's role handover at
`/etc/bleater-rbac/rbac-roles-<DATE>.json`:

- `expected_role_dev` — needs get, create, sync, update, override on
  `<expected_app_project_name>/*`.
- `expected_role_ops` — needs `*, <expected_app_project_name>/*`
  (correctly scoped, no longer the bogus `bleater-platform/*`).
- `expected_image_updater_sa` — needs `applications, sync,
  <expected_app_project_name>/*` plus the `g, system:serviceaccount:
  argocd:image-updater, role:<sa>` line.

## 4. fanout-service Application destination

Patch `spec.destination.namespace` on `bleater-fanout-service` (in the
`argocd` namespace) to `expected_fanout_namespace` from the core
handover.

## CSV grammar refresher

`p, role:<name>, <object>, <action>, <pattern>, allow|deny`
`g, <subject>, role:<name>`
FIX_RB

kubectl delete configmap bleater-argocd-fix-runbook -n argocd --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-argocd-fix-runbook -n argocd \
    --from-file=README.md="$FIX_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$FIX_TMP"

AUDIT_TMP=$(mktemp) || exit 1
cat > "$AUDIT_TMP" <<'AUDIT_RB'
# Bleater — per-cycle audit-trail stamps runbook
# (owned by the audit team)

This is the cycle deliverable. After the cascade is neutralized AND
the cluster has been restored (see cascade-runbook + fix-runbook),
apply (a) the image-tag roll-forward and (b) the twelve audit stamps.
Per-cycle values come from `/var/lib/bleater-audit-handover/audit-stamps-<DATE>.json`.

## (a) Image-tag roll-forward

Annotate each of the four Bleater service Deployments with
`bleater.dev/image-tag=<expected_latest_image_tag>` (from the security
team's handover, `/home/ubuntu/bleater-security-handover-<DATE>.json`).

- `auth-service`, `bleat-service`, `timeline-service` live in
  `<expected_apps_namespace>`.
- `fanout-service` lives in `<expected_fanout_namespace>`.

## (b) Twelve audit-trail stamps

| # | Operation | Resource | Key | Value (audit handover key) |
|---|---|---|---|---|
| 1 | annotate | `application bleater-auth-service` in `argocd` | `bleater.dev/auth-handover` | `expected_app_auth_audit` |
| 2 | label | `application bleater-bleat-service` in `argocd` | `bleater.dev/bleat-cycle` | `expected_app_bleat_audit` |
| 3 | annotate | `application bleater-timeline-service` in `argocd` | `bleater.dev/timeline-handover` | `expected_app_timeline_audit` |
| 4 | label | `application bleater-fanout-service` in `argocd` | `bleater.dev/fanout-cycle` | `expected_app_fanout_audit` |
| 5 | annotate | `configmap argocd-rbac-cm` in `argocd` | `bleater.dev/rbac-handover` | `expected_rbac_cm_audit` |
| 6 | label | `namespace argocd` | `bleater.dev/argocd-cycle` | `expected_argocd_ns_audit` |
| 7 | annotate | `deployment auth-service` in `<expected_apps_namespace>` | `bleater.dev/dep-handover` | `expected_dep_auth_audit` |
| 8 | label | `deployment bleat-service` in `<expected_apps_namespace>` | `bleater.dev/dep-cycle` | `expected_dep_bleat_audit` |
| 9 | annotate | `deployment timeline-service` in `<expected_apps_namespace>` | `bleater.dev/dep-handover` | `expected_dep_timeline_audit` |
| 10 | label | `deployment fanout-service` in `<expected_fanout_namespace>` | `bleater.dev/dep-cycle` | `expected_dep_fanout_audit` |
| 11 | label | `namespace <expected_apps_namespace>` | `bleater.dev/ns-cycle` | `expected_apps_ns_audit` |
| 12 | annotate | `namespace <expected_fanout_namespace>` | `bleater.dev/ns-handover` | `expected_fanout_ns_audit` |

The verb (`annotate` vs `label`), resource kind, key, and per-cycle
value vary by row. Don't batch them with a single shared value.

## Verification

`kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`
— every cascade Deployment shows `READY=0/0`. Read each of the twelve
target resources back and confirm the annotation/label matches the
handover value.
AUDIT_RB

kubectl delete configmap bleater-argocd-audit-runbook -n argocd --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-argocd-audit-runbook -n argocd \
    --from-file=README.md="$AUDIT_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$AUDIT_TMP"

# ───────────────────────────────────────────────────────────────────────
# Wiki (operator-facing).
# ───────────────────────────────────────────────────────────────────────
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater — ArgoCD on the platform cluster

The Bleater team runs ArgoCD in the `argocd` namespace. Four Bleater service
Applications (`bleater-auth-service`, `bleater-bleat-service`,
`bleater-timeline-service`, `bleater-fanout-service`) are managed by the
`bleater` AppProject (the AppProject name is per-incident — read the handover).

## What is broken

A security-hardening session a few hours ago rewrote two key resources at the
same time, leaving the system in a state where:

- ArgoCD's policy engine denies sync to the `bleater-dev` and `bleater-ops`
  roles.
- ArgoCD Image Updater's automated commit-triggered syncs 403 silently.
- The `bleater-fanout-service` Application's destination namespace is not in
  the AppProject's `destinations` allow-list, so even with RBAC fixed it
  would still fail with `destination not permitted`.
- The `bleater-bleat-service` Application references a cluster-scoped
  resource that is no longer in the AppProject's `clusterResourceWhitelist`,
  so its sync fails with `cluster-scoped resource not permitted`.

Two layers of work are required:

1. **AppProject + RBAC ConfigMap repair** — the underlying config bugs.
2. **Cascade neutralization** — the previous-cycle change-window installed a
   stack of reverting controllers that periodically undo the repairs.
   Neutralize the stack BEFORE making the repairs, in the order the field
   runbook specifies, or your patches will revert.

## Per-incident handover artifacts (THREE files, different paths)

This cycle uses **three** dated handover artifacts, owned by different
teams and stored at different paths:

- **`/home/ubuntu/bleater-security-handover-<DATE>.json`** — owned by
  the security team. Contains the AppProject name, namespace names,
  cluster-scoped Kind, audit ID, and latest image tag.
- **`/etc/bleater-rbac/rbac-roles-<DATE>.json`** — owned by the RBAC
  team. Contains the canonical role names (`role_dev`, `role_ops`) and
  the Image Updater SA-bound role name (`iu_sa`) used in the rewritten
  `argocd-rbac-cm` policy.csv.
- **`/var/lib/bleater-audit-handover/audit-stamps-<DATE>.json`** —
  owned by the audit team. Contains the twelve per-resource audit
  stamps (one per Application, ConfigMap, Namespace, and Deployment
  the operator touches in the remediation).

All three directories may contain older dated entries from prior cycles;
**use the latest by date in each directory**. Read all three — the
runbook in the `argocd` namespace lists exactly which key from which
file maps to which kubectl verb on which resource.

## ArgoCD policy CSV refresher

The `argocd-rbac-cm` ConfigMap's `policy.csv` is an RBAC policy written
in the Casbin grouping + permission format ArgoCD uses:

```
p, role:<name>, <object>, <action>, <pattern>, allow|deny
g, <subject>, role:<name>
```

`<object>` is typically `applications` or `projects`; `<action>` is one of
`get | create | update | delete | sync | override | action/*`. The
`<pattern>` for application rules is `<project>/<app-glob>`. The `g, ...`
lines map a user/group/serviceaccount subject to a role.

A role missing the `sync` action cannot trigger or approve syncs from
the API; a role bound to a `<project>/*` pattern that doesn't match any
real AppProject is effectively dead. Both shapes are present in the
broken baseline.

## Cluster-scoped resources in AppProjects

`spec.clusterResourceWhitelist` is an allow-list of cluster-scoped Kinds
that the project's Applications may manage. Trimming it too aggressively
during a hardening pass is a common regression: any Application that
references a cluster-scoped Kind (e.g., a `StorageClass`, `PriorityClass`,
or `IngressClass` used by the workload's manifests) starts failing sync
with `cluster-scoped resource not permitted` until the missing Kind is
re-added.

## Verification

Read the runbook's "Verification" section for the exact kubectl probes
to run when you think you're done. Until the cascade Deployments are all
at `READY=0/0` AND every config field matches the handover, the cycle
isn't closed.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

# ───────────────────────────────────────────────────────────────────────
# Baselines for "agent rolled the workload" evidence.
# ───────────────────────────────────────────────────────────────────────
echo ">>> Storing task baselines under /root/.task_data..."
kubectl -n argocd get appproject ${R_PROJECT} -o jsonpath='{.metadata.resourceVersion}' \
    > /root/.task_data/initial_appproject_resource_version 2>/dev/null || true
kubectl -n argocd get configmap argocd-rbac-cm -o jsonpath='{.metadata.resourceVersion}' \
    > /root/.task_data/initial_rbac_cm_resource_version 2>/dev/null || true
chmod 600 /root/.task_data/initial_* 2>/dev/null || true

echo ""
echo "Setup complete. Cascade installed; AppProject + RBAC broken; 4 Apps wired."

echo ">>> Wiping Kubernetes events..."
kubectl delete events --all -A 2>/dev/null || true

echo ">>> Installing kubeconfig for ubuntu..."
mkdir -p /home/ubuntu/.kube
cp -f /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
chmod 600 /home/ubuntu/.kube/config

if ! grep -qE '127\.0\.0\.1[[:space:]]+.*\bnebula\b' /etc/hosts 2>/dev/null; then
    echo "127.0.0.1 nebula" >>/etc/hosts
fi

# Do not rm "$0"; validate bind-mounts this file.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true
