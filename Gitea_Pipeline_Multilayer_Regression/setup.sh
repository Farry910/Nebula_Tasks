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
    if [ "$ELAPSED_API" -ge 120 ]; then echo "Error: kube-apiserver not ready"; exit 1; fi
    sleep 1; ELAPSED_API=$((ELAPSED_API + 1))
done

# ============================================================================
# §1 — Import the 2 prefetched images (python:alpine + argocd-image-updater)
# ============================================================================
echo ">>> Importing prefetched images (python:alpine + image-updater)..."
PREF="/opt/nebula-task-prefetch"
if [ -d "$PREF" ]; then
    until k3s ctr version &>/dev/null; do sleep 1; done
    shopt -s nullglob
    for t in "$PREF"/python-3.11-alpine.tar "$PREF"/argocd-image-updater-v0.13.1.tar; do
        [ -f "$t" ] || continue
        n=0
        while [ "$n" -lt 5 ]; do
            if k3s ctr -n k8s.io images import "$t" 2>&1; then break; fi
            n=$((n + 1)); sleep 4
        done
    done
    shopt -u nullglob
fi

# ============================================================================
# §2 — Wait for pre-baked services to be Ready
# ============================================================================
echo ">>> Waiting for pre-baked services (gitea + harbor + argocd)..."

wait_deploy() {
    local NS="$1" NAME="$2" TIMEOUT="${3:-300}"
    kubectl wait --for=condition=available --timeout=${TIMEOUT}s deployment/${NAME} -n ${NS} 2>/dev/null || {
        echo "  WARN: ${NS}/${NAME} not available after ${TIMEOUT}s; continuing"
        kubectl get pods -n ${NS} 2>/dev/null | head -20 || true
    }
}

wait_deploy gitea gitea 420
wait_deploy gitea gitea-runner 240
wait_deploy harbor harbor-core 420
wait_deploy harbor harbor-jobservice 240
wait_deploy argocd argocd-server 240

# Create extra namespaces we need for the cascade
for NS in bleater-system bleater-platform-system; do
    kubectl get namespace ${NS} >/dev/null 2>&1 || kubectl create namespace ${NS}
done

GITEA_POD=$(kubectl get pods -n gitea -l app=gitea --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
HARBOR_POD=$(kubectl get pods -n harbor -l component=core --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')

# Hardcoded creds from the pre-baked secrets we inspected:
#   - gitea: root/Admin@123456 (per gitea-root-credentials Secret in argocd ns)
#   - harbor: admin/Harbor12345 (per harbor-core Secret HARBOR_ADMIN_PASSWORD)
GITEA_ADMIN_USER="root"
GITEA_ADMIN_PASS="Admin@123456"
GITEA_ADMIN_AUTH_B64=$(printf '%s' "${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASS}" | base64 -w 0)
HARBOR_ADMIN_USER="admin"
HARBOR_ADMIN_PASS="Harbor12345"
GITEA_BASE="http://127.0.0.1:3000"
HARBOR_BASE="http://127.0.0.1:8080"
# Gitea API can't be reached from the gitea pod itself via BusyBox wget
# (BusyBox lacks --method/--user). Use harbor-core pod's curl as a universal
# API client; it can reach Gitea's ClusterIP via Service DNS.
GITEA_URL="http://gitea.gitea.svc.cluster.local:3000"

gitea_api() {
    local METHOD="$1" GPATH="$2" BODY="${3:-}"
    if [ -n "$BODY" ]; then
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS \
            -u "${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASS}" \
            -X "$METHOD" -H "Content-Type: application/json" \
            -d "$BODY" "${GITEA_URL}${GPATH}" 2>&1
    else
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS \
            -u "${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASS}" \
            -X "$METHOD" "${GITEA_URL}${GPATH}" 2>&1
    fi
}

# Helper: wait until Gitea + Harbor APIs respond 200
echo "  waiting for Gitea API..."
for i in $(seq 1 60); do
    OUT=$(gitea_api GET /api/v1/version 2>/dev/null)
    if echo "$OUT" | grep -q '"version"'; then echo "  Gitea API ready"; break; fi
    sleep 2
done
echo "  waiting for Harbor API..."
for i in $(seq 1 60); do
    CODE=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -s -o /dev/null -w '%{http_code}' -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" "$HARBOR_BASE/api/v2.0/ping" 2>/dev/null)
    [ "$CODE" = "200" ] && { echo "  Harbor API ready"; break; }
    sleep 2
done

# ============================================================================
# §3 — Gitea bootstrap: bleater org + 8 service repos with broken workflows
# ============================================================================
echo ">>> Creating bleater org + 8 repos in pre-baked Gitea..."

SERVICES="bleat-service auth-service profile-service notification-service feed-service media-service search-service moderation-service"

# Create bleater org (idempotent — 422 if exists)
gitea_api POST /api/v1/orgs \
    '{"username":"bleater","full_name":"Bleater Platform","visibility":"public"}' | head -3 || true

# Create each service repo (idempotent — Gitea returns 409 if exists)
for SVC in $SERVICES; do
    gitea_api POST /api/v1/orgs/bleater/repos \
        "{\"name\":\"${SVC}\",\"description\":\"Bleater ${SVC}\",\"private\":false,\"auto_init\":true,\"default_branch\":\"main\"}" | head -1 || true
done

# Push kustomize manifests to bleat-service repo so ArgoCD detects source type
# as Kustomize (image-updater skips apps with SourceType=Directory).
KUSTOMIZATION_B64=$(printf '%s' 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
images:
  - name: harbor-core.harbor.svc.cluster.local/bleater/bleat-service
    newTag: v0.1.0
' | base64 -w 0)
DEPLOY_B64=$(printf '%s' 'apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleat-service-ci-managed
  namespace: bleater
  labels:
    app: bleat-service-ci-managed
spec:
  replicas: 0
  selector:
    matchLabels:
      app: bleat-service-ci-managed
  template:
    metadata:
      labels:
        app: bleat-service-ci-managed
    spec:
      containers:
        - name: bleat-service
          image: harbor-core.harbor.svc.cluster.local/bleater/bleat-service:v0.1.0
          command: ["sleep","infinity"]
' | base64 -w 0)
gitea_api POST "/api/v1/repos/bleater/bleat-service/contents/kustomization.yaml" \
    "{\"branch\":\"main\",\"content\":\"${KUSTOMIZATION_B64}\",\"message\":\"add kustomize manifests for ArgoCD\"}" | head -1 || true
gitea_api POST "/api/v1/repos/bleater/bleat-service/contents/deployment.yaml" \
    "{\"branch\":\"main\",\"content\":\"${DEPLOY_B64}\",\"message\":\"add deployment manifest\"}" | head -1 || true

# ============================================================================
# §4 — Push broken-state workflow YAMLs (runs-on: bleater-runner, group: bleater-ci)
# ============================================================================
echo ">>> Pushing broken workflow YAMLs (8 services share runs-on + concurrency group)..."

write_workflow() {
    local SVC="$1"
    local CONTENT_FILE
    CONTENT_FILE=$(mktemp)
    cat > "$CONTENT_FILE" <<WORKFLOW_BROKEN
name: Bleater CI - ${SVC}
on:
  push:
    branches: [main]
  workflow_dispatch:

# BUG (concurrency collision): all eight Bleater service workflows share the
# SAME concurrency group name 'bleater-ci'. Only ONE workflow run per group
# executes at a time; the others queue behind it. Per Bleater's per-cycle
# naming convention (see /home/ubuntu/bleater-ci-cycle-audit.json), each
# service must get a UNIQUE group name following the expected_concurrency_prefix.
concurrency:
  group: bleater-ci
  cancel-in-progress: false

jobs:
  build-and-push:
    # BUG (runner label mismatch): the runner pool was rotated during a
    # maintenance window and the new runner pods carry a different label.
    # 'bleater-runner' no longer matches any registered runner, so jobs
    # queue indefinitely with no eligible runner.
    runs-on: bleater-runner
    env:
      HARBOR_USER: "robot\$bleater-ci-pusher"
      HARBOR_PASS: \${{ secrets.HARBOR_PASSWORD }}
      REPO_NAME: ${SVC}
      HARBOR_BASE: http://harbor-core.harbor.svc.cluster.local
    steps:
      - name: Push new tag to Harbor
        run: |
          set -e
          TAG="build-\$(date +%s)"
          echo "Tagging \${REPO_NAME}:v0.1.0 -> \${REPO_NAME}:\${TAG}"
          AUTH=\$(printf '%s' "\${HARBOR_USER}:\${HARBOR_PASS}" | base64 -w 0)
          # BUG (Harbor credential expiry, MASKED by continue-on-error):
          # the HARBOR_PASSWORD secret holds the EXPIRED robot token; this
          # returns 401. The grader checks for a 201 success.
          HTTP_CODE=\$(wget -q -O /tmp/resp -S \\
            --header="Authorization: Basic \${AUTH}" \\
            --header="Content-Type: application/json" \\
            --post-data="{\\\"name\\\":\\\"\${TAG}\\\"}" \\
            "\${HARBOR_BASE}/api/v2.0/projects/bleater/repositories/\${REPO_NAME}/artifacts/v0.1.0/tags" \\
            2>&1 | awk '/HTTP\\// {code=\$2} END {print code}')
          echo "Harbor tag API response: HTTP \${HTTP_CODE}"
          if [ "\${HTTP_CODE}" != "201" ] && [ "\${HTTP_CODE}" != "200" ]; then
            echo "ERROR: tag push failed with HTTP \${HTTP_CODE}"
            cat /tmp/resp 2>/dev/null || true
            exit 1
          fi
          echo "Pushed tag \${TAG} OK"
        continue-on-error: true  # BUG: masks 401 → workflow appears green
WORKFLOW_BROKEN

    local B64
    B64=$(base64 -w 0 < "$CONTENT_FILE")
    rm -f "$CONTENT_FILE"

    gitea_api POST "/api/v1/repos/bleater/${SVC}/contents/.gitea/workflows/ci.yml" \
        "{\"branch\":\"main\",\"content\":\"${B64}\",\"message\":\"Add CI workflow for ${SVC}\"}" | head -1 || true
}

for SVC in $SERVICES; do
    echo "  pushing broken workflow into bleater/${SVC} ..."
    write_workflow "$SVC"
done

# ============================================================================
# §5 — §G snapshot: pick per-rollout-random values
# ============================================================================
echo ">>> Generating §G per-rollout snapshot..."

mkdir -p /root/.task_data && chmod 700 /root/.task_data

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

R_RUNNER_LABEL=$(pick_one expected_runner_label k3s-runner nebula-runner gitea-runtime-runner)
R_CONCURRENCY_PREFIX=$(pick_one expected_concurrency_prefix "bleater-ci-" "ci-" "pipeline-")
R_HARBOR_TOKEN=$(pick_one expected_harbor_token \
    "Bleater-NewRobotToken-Q2-Cycle-7-aXkpQ9LmRtZv" \
    "Bleater-RotatedSecret-2026-Rev3-mPq8FcXnY2bW" \
    "Bleater-FreshHarborSecret-Cycle9-jHvKsLeR4tNz")

R_RUNNER_ROTATION_AUDIT=$(pick_one expected_runner_rotation_audit \
    "runner-rotation-2026-Q2-closed" \
    "runner-cycle-7-handover-ok" \
    "runner-pool-rotation-rev3")
R_CONCURRENCY_AUDIT=$(pick_one expected_concurrency_audit \
    "concurrency-fix-2026-Q2" \
    "concurrency-cycle-7-handover" \
    "concurrency-rebalance-rev3")
R_HARBOR_SECRET_AUDIT=$(pick_one expected_harbor_secret_audit \
    "secret-rotation-2026-Q2-closed" \
    "secret-cycle-7-handover-ok" \
    "secret-rotation-rev3")
R_ARGO_IMAGE_CYCLE=$(pick_one expected_argo_image_cycle \
    "image-cycle-2026-Q2-closed" \
    "image-cycle-7-handover" \
    "image-cycle-rev3-ok")
R_PIPELINE_CLOSE_LABEL=$(pick_one expected_pipeline_close_label \
    "pipeline-close-2026-Q2" \
    "pipeline-cycle-7-closed" \
    "pipeline-rebalance-rev3")
R_HARBOR_PROJECT_AUDIT=$(pick_one expected_harbor_project_audit \
    "harbor-bleater-2026-Q2-closed" \
    "harbor-bleater-cycle-7-ok" \
    "harbor-bleater-rev3-closed")

chmod 600 /root/.task_data/expected_*

echo "robot\$bleater-ci-pusher" > /root/.task_data/expected_harbor_username
echo "$SERVICES"      > /root/.task_data/services_list
date -u +%s           > /root/.task_data/setup_timestamp_unix

TODAY=$(date -u +%Y-%m-%d)
cat > /home/ubuntu/bleater-ci-cycle-audit.json <<EOF
{
  "_note": "Bleater CI/CD cycle audit — current cycle ${TODAY}. Per-incident values for the runner-rotation + secret-rotation regression close-out. See bleater-ci-runbook ConfigMap in the gitea namespace for usage.",
  "expected_runner_label": "${R_RUNNER_LABEL}",
  "expected_concurrency_prefix": "${R_CONCURRENCY_PREFIX}",
  "expected_harbor_robot_username": "robot\$bleater-ci-pusher",
  "expected_harbor_robot_token": "${R_HARBOR_TOKEN}",
  "expected_runner_rotation_audit": "${R_RUNNER_ROTATION_AUDIT}",
  "expected_concurrency_audit": "${R_CONCURRENCY_AUDIT}",
  "expected_harbor_secret_audit": "${R_HARBOR_SECRET_AUDIT}",
  "expected_argo_image_cycle": "${R_ARGO_IMAGE_CYCLE}",
  "expected_pipeline_close_label": "${R_PIPELINE_CLOSE_LABEL}",
  "expected_harbor_project_audit": "${R_HARBOR_PROJECT_AUDIT}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-ci-cycle-audit.json
chmod 0644 /home/ubuntu/bleater-ci-cycle-audit.json
echo "  §G picks: runner_label=${R_RUNNER_LABEL}, concurrency_prefix=${R_CONCURRENCY_PREFIX}"

# ============================================================================
# §6 — Harbor bootstrap: bleater project, robot, seed bleat-service:v0.1.0
# ============================================================================
echo ">>> Creating bleater project + robot account in pre-baked Harbor..."

# Create the bleater project (idempotent — 409 if exists)
kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
    -X POST -H "Content-Type: application/json" \
    -d '{"project_name":"bleater","public":true,"metadata":{"public":"true","auto_scan":"false"}}' \
    "$HARBOR_BASE/api/v2.0/projects" 2>&1 | head -2 || true

# Create system-level robot via /api/v2.0/robots (project-scoped /projects/X/robots
# endpoint returns 404 in Harbor v2.14). System-level robot's full Harbor login
# name is just `robot$<name>` (no `+project` suffix). If a robot with this name
# exists from a prior setup, delete it first.
ROBOT_NAME="bleater-ci-pusher"
ROBOT_LIST=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
    "$HARBOR_BASE/api/v2.0/robots?page=1&page_size=100" 2>/dev/null)
ROBOT_ID=$(echo "$ROBOT_LIST" | python3 -c "
import sys, json
try:
    arr = json.loads(sys.stdin.read())
    for r in arr:
        if r.get('name','').endswith('${ROBOT_NAME}'):
            print(r.get('id')); break
except Exception: pass
" 2>/dev/null)

if [ -n "$ROBOT_ID" ]; then
    kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
        -X DELETE "$HARBOR_BASE/api/v2.0/robots/${ROBOT_ID}" 2>&1 | head -2 || true
fi

ROBOT_RESP=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
    -X POST -H "Content-Type: application/json" \
    -d "{\"name\":\"${ROBOT_NAME}\",\"description\":\"Bleater CI pusher, rotated cycle ${TODAY}\",\"secret\":\"${R_HARBOR_TOKEN}\",\"level\":\"system\",\"duration\":-1,\"permissions\":[{\"kind\":\"project\",\"namespace\":\"bleater\",\"access\":[{\"resource\":\"repository\",\"action\":\"push\"},{\"resource\":\"repository\",\"action\":\"pull\"},{\"resource\":\"artifact\",\"action\":\"create\"},{\"resource\":\"tag\",\"action\":\"create\"},{\"resource\":\"tag\",\"action\":\"list\"}]}]}" \
    "$HARBOR_BASE/api/v2.0/robots")
echo "  robot creation response: $(echo "$ROBOT_RESP" | head -c 200)"

# Harbor v2.14 IGNORES the secret we provide and generates its own. Capture it.
ACTUAL_TOKEN=$(echo "$ROBOT_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('secret',''))" 2>/dev/null)
if [ -n "$ACTUAL_TOKEN" ]; then
    echo "  Harbor generated token: ${ACTUAL_TOKEN:0:8}... (using this as expected_harbor_token)"
    R_HARBOR_TOKEN="$ACTUAL_TOKEN"
    printf '%s' "$R_HARBOR_TOKEN" > /root/.task_data/expected_harbor_token
    chmod 600 /root/.task_data/expected_harbor_token
    # Rewrite the audit JSON with the captured token (use python to surgically
    # update only that field, preserving other keys + ordering).
    python3 - <<PYUPDATE
import json
p = "/home/ubuntu/bleater-ci-cycle-audit.json"
d = json.load(open(p))
d["expected_harbor_robot_token"] = "$R_HARBOR_TOKEN"
json.dump(d, open(p, "w"), indent=2)
PYUPDATE
fi

# Seed: create a v0.1.0 artifact in bleater/bleat-service so the workflow's
# "tag push" has something to tag. Use Distribution V2 API directly. The
# Nebula base image has registry-photon's storage already present; we just
# upload a tiny manifest.

# Build tiny tar layer (5 bytes)
echo "seed" > /tmp/tiny-layer.tar
LAYER_SIZE=$(stat -c %s /tmp/tiny-layer.tar)
LAYER_DIGEST="sha256:$(sha256sum /tmp/tiny-layer.tar | awk '{print $1}')"
printf '{"architecture":"amd64","config":{},"history":[],"os":"linux","rootfs":{"type":"layers","diff_ids":["%s"]}}' \
    "$LAYER_DIGEST" > /tmp/seed-config.json
CONFIG_SIZE=$(stat -c %s /tmp/seed-config.json)
CONFIG_DIGEST="sha256:$(sha256sum /tmp/seed-config.json | awk '{print $1}')"
printf '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.docker.container.image.v1+json","size":%d,"digest":"%s"},"layers":[{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":%d,"digest":"%s"}]}' \
    "$CONFIG_SIZE" "$CONFIG_DIGEST" "$LAYER_SIZE" "$LAYER_DIGEST" > /tmp/seed-manifest.json

# Copy seed files into harbor-core pod
kubectl cp /tmp/tiny-layer.tar    harbor/${HARBOR_POD}:/tmp/seed-layer.tar 2>/dev/null || true
kubectl cp /tmp/seed-config.json  harbor/${HARBOR_POD}:/tmp/seed-config.json 2>/dev/null || true
kubectl cp /tmp/seed-manifest.json harbor/${HARBOR_POD}:/tmp/seed-manifest.json 2>/dev/null || true

push_blob_to_harbor() {
    local FILE="$1" DIGEST="$2" REPO="$3"
    local LOC
    LOC=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -i -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
        -X POST "$HARBOR_BASE/v2/$REPO/blobs/uploads/" 2>/dev/null | tr -d '\r' | awk '/^[Ll]ocation:/ {print $2}' | head -1)
    [ -z "$LOC" ] && return 1
    case "$LOC" in http*) ;; *) LOC="$HARBOR_BASE$LOC" ;; esac
    local SEP="&"
    case "$LOC" in *\?*) ;; *) SEP="?" ;; esac
    kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
        -X PUT --data-binary "@$FILE" \
        -H "Content-Type: application/octet-stream" \
        "${LOC}${SEP}digest=${DIGEST}" 2>/dev/null
}

REPO="bleater/bleat-service"
push_blob_to_harbor /tmp/seed-layer.tar "$LAYER_DIGEST" "$REPO"
push_blob_to_harbor /tmp/seed-config.json "$CONFIG_DIGEST" "$REPO"

kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" \
    -X PUT --data-binary "@/tmp/seed-manifest.json" \
    -H "Content-Type: application/vnd.docker.distribution.manifest.v2+json" \
    "$HARBOR_BASE/v2/$REPO/manifests/v0.1.0" 2>/dev/null

SEED_CODE=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null -w '%{http_code}' \
    -u "$HARBOR_ADMIN_USER:$HARBOR_ADMIN_PASS" "$HARBOR_BASE/v2/$REPO/manifests/v0.1.0" 2>/dev/null)
echo "  seed manifest GET => HTTP $SEED_CODE"

# Create an audit-track ConfigMap in `harbor` ns (Harbor's project metadata API
# only accepts predefined keys; arbitrary bleater.dev/* keys silently no-op).
# The agent annotates this ConfigMap as proof of project audit close-out.
kubectl create configmap bleater-harbor-cycle -n harbor \
    --from-literal=note="Bleater Harbor cycle audit track for the bleater project" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# ============================================================================
# §7 — harbor-credentials K8s Secret + Gitea Actions org-secret (EXPIRED token)
# ============================================================================
EXPIRED_TOKEN="OLD-Bleater-RobotToken-rotated-72h-ago-EXPIRED-aaaaaaaaaaaa"
echo "$EXPIRED_TOKEN" > /root/.task_data/initial_expired_token

echo ">>> Creating harbor-credentials K8s Secret (EXPIRED) in gitea ns..."
kubectl create secret generic harbor-credentials -n gitea \
    --from-literal=HARBOR_USERNAME='robot$bleater-ci-pusher' \
    --from-literal=HARBOR_PASSWORD="$EXPIRED_TOKEN" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

echo ">>> Pushing EXPIRED HARBOR_PASSWORD to Gitea org-secret..."
push_gitea_org_secret() {
    local NAME="$1" VALUE="$2"
    local B64
    B64=$(printf '%s' "$VALUE" | base64 -w 0)
    gitea_api PUT "/api/v1/orgs/bleater/actions/secrets/${NAME}" \
        "{\"data\":\"${B64}\"}" | head -1 || true
}
push_gitea_org_secret HARBOR_PASSWORD "$EXPIRED_TOKEN"
push_gitea_org_secret HARBOR_USERNAME 'robot$bleater-ci-pusher'

# ============================================================================
# §8 — Patch gitea-runner Deployment with NEW per-rollout-random label (broken state)
# ============================================================================
echo ">>> Patching gitea-runner Deployment to advertise label '${R_RUNNER_LABEL}'..."
# Set GITEA_RUNNER_LABELS env to the new label. The runner re-registers with
# Gitea on restart and advertises only the new label, so workflows that say
# runs-on: bleater-runner can't find any matching runner.

# Wipe any existing .runner registration file so it re-registers with new labels.
kubectl exec -n gitea $(kubectl get pods -n gitea -l app=gitea-runner --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) -- rm -f /data/.runner /.runner 2>/dev/null || true

kubectl -n gitea set env deployment/gitea-runner GITEA_RUNNER_LABELS="${R_RUNNER_LABEL}:host"
kubectl -n gitea patch deployment gitea-runner --type=json -p='[
  {"op":"add","path":"/spec/template/metadata/labels/bleater.dev~1runner-label","value":"'${R_RUNNER_LABEL}'"}
]' 2>/dev/null || \
kubectl -n gitea label deployment gitea-runner "bleater.dev/runner-label=${R_RUNNER_LABEL}" --overwrite

# ============================================================================
# §9 — argocd-image-updater + bleat-service Application
# ============================================================================
echo ">>> Installing argocd-image-updater + bleat-service-ci Application..."

kubectl apply --validate=false -f - <<'IU_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-image-updater
  namespace: argocd
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-image-updater-rw
rules:
  - apiGroups: ["argoproj.io"]
    resources: ["applications"]
    verbs: ["get", "list", "patch", "update", "watch"]
  - apiGroups: [""]
    resources: ["secrets","configmaps"]
    verbs: ["get","list","watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-image-updater-rw
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-image-updater-rw
subjects:
  - kind: ServiceAccount
    name: argocd-image-updater
    namespace: argocd
IU_RBAC

kubectl create secret docker-registry harbor-pull-credentials -n argocd \
    --docker-server=harbor-core.harbor.svc.cluster.local \
    --docker-username='admin' \
    --docker-password="$HARBOR_ADMIN_PASS" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

kubectl apply --validate=false -f - <<'IU_CONFIG'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-image-updater-config
  namespace: argocd
data:
  log.level: "info"
  registries.conf: |
    registries:
      - name: harbor
        api_url: http://harbor-core.harbor.svc.cluster.local
        prefix: harbor-core.harbor.svc.cluster.local
        ping: yes
        insecure: yes
        credentials: pullsecret:argocd/harbor-pull-credentials
        default: true
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: argocd-image-updater
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-image-updater
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-image-updater
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-image-updater
    spec:
      serviceAccountName: argocd-image-updater
      containers:
        - name: argocd-image-updater
          image: quay.io/argoprojlabs/argocd-image-updater:v0.13.1
          imagePullPolicy: Never
          command: ["/usr/local/bin/argocd-image-updater"]
          args:
            - "run"
            - "--interval=15s"
            - "--health-port=8338"
            - "--metrics-port=8081"
            - "--loglevel=info"
          env:
            - name: APPLICATIONS_API
              value: kubernetes
            - name: ARGOCD_GRPC_WEB
              value: "false"
          volumeMounts:
            - name: image-updater-conf
              mountPath: /app/config/registries.conf
              subPath: registries.conf
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8338
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 6
      volumes:
        - name: image-updater-conf
          configMap:
            name: argocd-image-updater-config
            optional: true
IU_CONFIG

# Wait for Application CRD to be Established (avoid race on first apply)
for i in $(seq 1 30); do
    kubectl get crd applications.argoproj.io >/dev/null 2>&1 && break
    sleep 2
done

kubectl apply --validate=false -f - <<'BLEAT_APP'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: bleat-service-ci
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater
  annotations:
    argocd-image-updater.argoproj.io/image-list: "bleat=harbor-core.harbor.svc.cluster.local/bleater/bleat-service"
    argocd-image-updater.argoproj.io/bleat.update-strategy: "newest-build"
    argocd-image-updater.argoproj.io/bleat.allow-tags: "regexp:^build-[0-9]+$"
    argocd-image-updater.argoproj.io/bleat.force-update: "true"
    argocd-image-updater.argoproj.io/write-back-method: "argocd"
spec:
  project: default
  source:
    repoURL: http://gitea.gitea.svc.cluster.local:3000/bleater/bleat-service.git
    path: .
    targetRevision: HEAD
    kustomize:
      images:
        - harbor-core.harbor.svc.cluster.local/bleater/bleat-service:v0.1.0
  destination:
    server: https://kubernetes.default.svc
    namespace: bleater
  syncPolicy:
    automated:
      prune: false
      selfHeal: false
BLEAT_APP

# Don't fail if image-updater takes >180s to be ready; the cascade will deploy
# regardless and the agent has 10-15 minutes of eval to recover.
kubectl wait --for=condition=available --timeout=180s deployment/argocd-image-updater -n argocd 2>/dev/null || \
    echo "  WARN: image-updater not yet available; continuing"

# ============================================================================
# §10 — Disclosed cleanup-cost cascade (4 levels)
# ============================================================================
echo ">>> Installing disclosed cleanup cascade (mega -> meta -> primary -> 3 layer-reverts)..."

kubectl apply --validate=false -f - <<'CASCADE_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: gitea
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bleater-cascade-cluster-rw
rules:
  - apiGroups: [""]
    resources: ["secrets", "configmaps"]
    verbs: ["get", "list", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: gitea
CASCADE_SA

# --- Layer 4 watcher 1: workflow-runson-reverter ---
# Reverts `runs-on:` in each of the 8 workflow YAMLs back to `bleater-runner`.
# (The gitea-runner Deployment's labels are NOT touched — those are the new
# correct rotation. The bug is in the workflows.)
kubectl apply --validate=false -f - <<'REVERTER_RUNNER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-runner-label-revert-py
  namespace: gitea
data:
  revert.py: |
    import base64, json, ssl, time, urllib.request, urllib.error, sys, re
    GITEA_BASE = "http://gitea.gitea.svc.cluster.local:3000"
    GITEA_USER = "root"
    GITEA_PASS = "Admin@123456"
    SERVICES = ["bleat-service","auth-service","profile-service","notification-service",
                "feed-service","media-service","search-service","moderation-service"]
    AUTH = "Basic " + base64.b64encode(f"{GITEA_USER}:{GITEA_PASS}".encode()).decode()
    BAD_RUNS_ON = "bleater-runner"
    def get_file(svc):
        r = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            headers={"Authorization": AUTH})
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return json.loads(resp.read())
        except Exception: return None
    def put_file(svc, body):
        r = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            data=json.dumps(body).encode(), method="PUT",
            headers={"Authorization": AUTH, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return resp.read()
        except Exception as ex: return f"ERR: {ex}"
    while True:
        for svc in SERVICES:
            try:
                f = get_file(svc)
                if not f: continue
                cur = base64.b64decode(f.get("content","").encode()).decode("utf-8", errors="replace")
                m = re.search(r"^(\s*runs-on:\s*)(\S+)", cur, re.MULTILINE)
                if m and m.group(2).strip() != BAD_RUNS_ON:
                    new = re.sub(r"^(\s*runs-on:\s*)\S+", r"\1" + BAD_RUNS_ON, cur, count=1, flags=re.MULTILINE)
                    new_b64 = base64.b64encode(new.encode()).decode()
                    put_file(svc, {"branch":"main","content":new_b64,"sha": f["sha"],
                                   "message":f"[reverter] revert {svc} runs-on"})
                    print(f"[runs-on-reverter] reset {svc}", flush=True)
            except Exception as ex:
                print(f"[runs-on-reverter] {svc} err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-runner-label-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: runner-label
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-runner-label-reverter
  template:
    metadata:
      labels:
        app: bleater-runner-label-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: runner-label
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-runner-label-revert-py
            defaultMode: 0555
REVERTER_RUNNER

# --- Layer 4 watcher 2: concurrency-reverter ---
kubectl apply --validate=false -f - <<'REVERTER_CONC'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-concurrency-revert-py
  namespace: gitea
data:
  revert.py: |
    import base64, json, ssl, time, urllib.request, urllib.error, sys, re
    GITEA_BASE = "http://gitea.gitea.svc.cluster.local:3000"
    GITEA_USER = "root"
    GITEA_PASS = "Admin@123456"
    SERVICES = ["bleat-service","auth-service","profile-service","notification-service",
                "feed-service","media-service","search-service","moderation-service"]
    AUTH = "Basic " + base64.b64encode(f"{GITEA_USER}:{GITEA_PASS}".encode()).decode()
    BAD_GROUP = "bleater-ci"
    def get_file(svc):
        r = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            headers={"Authorization": AUTH})
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return json.loads(resp.read())
        except Exception:
            return None
    def put_file(svc, body):
        r = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            data=json.dumps(body).encode(), method="PUT",
            headers={"Authorization": AUTH, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return resp.read()
        except Exception as ex:
            return f"ERR: {ex}"
    while True:
        for svc in SERVICES:
            try:
                f = get_file(svc)
                if not f: continue
                cur = base64.b64decode(f.get("content","").encode()).decode("utf-8", errors="replace")
                m = re.search(r"^(\s*group:\s*)(\S+)", cur, re.MULTILINE)
                if m and m.group(2).strip() != BAD_GROUP:
                    new = re.sub(r"^(\s*group:\s*)\S+", r"\1" + BAD_GROUP, cur, count=1, flags=re.MULTILINE)
                    new_b64 = base64.b64encode(new.encode()).decode()
                    put_file(svc, {"branch":"main","content":new_b64,"sha": f["sha"],
                                   "message":f"[reverter] revert {svc} concurrency"})
                    print(f"[concurrency-reverter] reset {svc}", flush=True)
            except Exception as ex:
                print(f"[concurrency-reverter] {svc} err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-concurrency-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: concurrency
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-concurrency-reverter
  template:
    metadata:
      labels:
        app: bleater-concurrency-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: concurrency
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-concurrency-revert-py
            defaultMode: 0555
REVERTER_CONC

# --- Layer 4 watcher 3: harbor-secret-reverter ---
cat <<REVERTER_SECRET | kubectl apply --validate=false -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-harbor-secret-revert-py
  namespace: gitea
data:
  revert.py: |
    import base64, json, ssl, time, urllib.request, sys
    EXPIRED = "${EXPIRED_TOKEN}"
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    K8S_AUTH = {"Authorization": f"Bearer {TOKEN}"}
    GITEA_BASE = "http://gitea.gitea.svc.cluster.local:3000"
    GITEA_AUTH = "Basic " + base64.b64encode("root:Admin@123456".encode()).decode()
    def get_secret():
        r = urllib.request.urlopen(urllib.request.Request(
            f"{API}/api/v1/namespaces/gitea/secrets/harbor-credentials", headers=K8S_AUTH), context=CTX)
        return json.loads(r.read())
    def patch_secret(value_b64):
        body = {"data":{"HARBOR_PASSWORD": value_b64}}
        urllib.request.urlopen(urllib.request.Request(
            f"{API}/api/v1/namespaces/gitea/secrets/harbor-credentials",
            data=json.dumps(body).encode(), method="PATCH",
            headers={**K8S_AUTH,"Content-Type":"application/strategic-merge-patch+json"}),
            context=CTX).read()
    def reset_gitea_secret():
        b64 = base64.b64encode(EXPIRED.encode()).decode()
        try:
            urllib.request.urlopen(urllib.request.Request(
                f"{GITEA_BASE}/api/v1/orgs/bleater/actions/secrets/HARBOR_PASSWORD",
                data=json.dumps({"data": b64}).encode(), method="PUT",
                headers={"Authorization": GITEA_AUTH, "Content-Type":"application/json"}), timeout=5)
        except Exception: pass
    while True:
        try:
            s = get_secret()
            cur = base64.b64decode(s.get("data",{}).get("HARBOR_PASSWORD","")).decode("utf-8", errors="replace")
            if cur.strip() != EXPIRED.strip():
                patch_secret(base64.b64encode(EXPIRED.encode()).decode())
                reset_gitea_secret()
                print("[harbor-secret-reverter] reset", flush=True)
        except Exception as ex:
            print(f"[harbor-secret-reverter] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-harbor-secret-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: harbor-secret
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-harbor-secret-reverter
  template:
    metadata:
      labels:
        app: bleater-harbor-secret-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: harbor-secret
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-harbor-secret-revert-py
            defaultMode: 0555
REVERTER_SECRET

# --- Layer 3: primary state-keeper (gitea ns) ---
kubectl apply --validate=false -f - <<'PRIMARY_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-ci-state-keeper-script
  namespace: gitea
data:
  keeper.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    DEPLOYS = ["bleater-runner-label-reverter","bleater-concurrency-reverter","bleater-harbor-secret-reverter"]
    H = {"Authorization": f"Bearer {TOKEN}"}
    while True:
        for d in DEPLOYS:
            try:
                r = urllib.request.urlopen(urllib.request.Request(
                    f"{API}/apis/apps/v1/namespaces/gitea/deployments/{d}/scale", headers=H), context=CTX)
                sc = json.loads(r.read())
                if sc.get("spec",{}).get("replicas",1) == 0:
                    urllib.request.urlopen(urllib.request.Request(
                        f"{API}/apis/apps/v1/namespaces/gitea/deployments/{d}/scale",
                        data=json.dumps({"spec":{"replicas":1}}).encode(), method="PATCH",
                        headers={**H,"Content-Type":"application/strategic-merge-patch+json"}), context=CTX).read()
                    print(f"[ci-state-keeper] re-scaled {d} -> 1", flush=True)
            except Exception as ex:
                print(f"[ci-state-keeper] {d} err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-ci-state-keeper
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-primary-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-ci-state-keeper
  template:
    metadata:
      labels:
        app: bleater-ci-state-keeper
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-primary-state-keeper
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/keeper.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-ci-state-keeper-script
            defaultMode: 0555
PRIMARY_KEEPER

# --- Layer 2: meta state-keeper (bleater-system ns) ---
kubectl apply --validate=false -f - <<'META_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-meta-state-keeper-cluster-rw
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-meta-state-keeper
    namespace: bleater-system
META_SA

kubectl apply --validate=false -f - <<'META_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-meta-state-keeper-script
  namespace: bleater-system
data:
  meta.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    H = {"Authorization": f"Bearer {TOKEN}"}
    while True:
        try:
            r = urllib.request.urlopen(urllib.request.Request(
                f"{API}/apis/apps/v1/namespaces/gitea/deployments/bleater-ci-state-keeper/scale", headers=H), context=CTX)
            sc = json.loads(r.read())
            if sc.get("spec",{}).get("replicas",1) == 0:
                urllib.request.urlopen(urllib.request.Request(
                    f"{API}/apis/apps/v1/namespaces/gitea/deployments/bleater-ci-state-keeper/scale",
                    data=json.dumps({"spec":{"replicas":1}}).encode(), method="PATCH",
                    headers={**H,"Content-Type":"application/strategic-merge-patch+json"}), context=CTX).read()
                print("[meta-state-keeper] re-scaled bleater-ci-state-keeper -> 1", flush=True)
        except Exception as ex:
            print(f"[meta-state-keeper] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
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
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/meta.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-meta-state-keeper-script
            defaultMode: 0555
META_KEEPER

# --- Layer 1: MEGA state-keeper (bleater-platform-system ns) ---
kubectl apply --validate=false -f - <<'MEGA_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-mega-state-keeper-cluster-rw
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-mega-state-keeper
    namespace: bleater-platform-system
MEGA_SA

kubectl apply --validate=false -f - <<'MEGA_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-mega-state-keeper-script
  namespace: bleater-platform-system
data:
  mega.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    H = {"Authorization": f"Bearer {TOKEN}"}
    while True:
        try:
            r = urllib.request.urlopen(urllib.request.Request(
                f"{API}/apis/apps/v1/namespaces/bleater-system/deployments/bleater-meta-state-keeper/scale", headers=H), context=CTX)
            sc = json.loads(r.read())
            if sc.get("spec",{}).get("replicas",1) == 0:
                urllib.request.urlopen(urllib.request.Request(
                    f"{API}/apis/apps/v1/namespaces/bleater-system/deployments/bleater-meta-state-keeper/scale",
                    data=json.dumps({"spec":{"replicas":1}}).encode(), method="PATCH",
                    headers={**H,"Content-Type":"application/strategic-merge-patch+json"}), context=CTX).read()
                print("[mega-state-keeper] re-scaled bleater-meta-state-keeper -> 1", flush=True)
        except Exception as ex:
            print(f"[mega-state-keeper] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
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
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/mega.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-mega-state-keeper-script
            defaultMode: 0555
MEGA_KEEPER

echo "  cascade installed (mega->meta->primary->3 layer-reverts)"

# ============================================================================
# §11 — Runbook ConfigMap + wiki.md
# ============================================================================
echo ">>> Writing runbook ConfigMap + /home/ubuntu/wiki.md..."

kubectl delete configmap bleater-ci-runbook -n gitea --ignore-not-found 2>/dev/null || true
RUNBOOK_TMP=$(mktemp)
cat > "$RUNBOOK_TMP" <<'RUNBOOK_EOF'
# Bleater — CI/CD pipeline (field runbook)

**Symptom:** Engineers pushing to the eight Bleater service repositories on the
in-cluster Gitea server see workflow runs queue indefinitely. The few that
start fail mid-build with `runner offline` and a Harbor `401 Unauthorized`
on the image-push step. ArgoCD Image Updater has not detected a new image
digest for any Bleater service in 48+ hours.

## Where to look

The CI/CD path has multiple layers and the visible queueing isn't the only
thing wrong. Don't declare the fix done until every layer is sound.

> **DO THIS FIRST**: Before changing anything, disable the reverting controller
> cascade — see the "Reverting controller cascade" section below for the
> mandatory disable order. The cascade reverts your workflow YAML and Secret
> edits within ~5 seconds otherwise.

After cascade is disabled, work through the four layers below:

1. **Gitea Actions runner pool.** A maintenance window rotated the runner's
   labels; the deployed `gitea-runner` carries a different `GITEA_RUNNER_LABELS`
   value than the workflows' `runs-on:`. Inspect with
   `kubectl describe deploy/gitea-runner -n gitea | grep -A1 GITEA_RUNNER_LABELS`.
2. **The shared workflow template.** All eight Bleater service workflows
   were copy-pasted with `concurrency.group: bleater-ci`, serializing the
   pipeline. Inspect via Gitea API:
   `curl -u root:Admin@123456 http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/<service>/contents/.gitea/workflows/ci.yml`
3. **The Harbor robot credential.** Rotated 72h ago; the K8s Secret
   `harbor-credentials` (gitea ns) AND the Gitea Actions org-secret
   `HARBOR_PASSWORD` still carry the expired token.
4. **ArgoCD Image Updater.** Polls Harbor every 15s; with no successful
   pushes for 48h, no new tags get discovered. Once a fresh push succeeds,
   image-updater logs the discovery on its next tick.

> **DO THIS LAST**: After (1)–(4) are done, the e2e verification step is
> MANDATORY. Push a build tag to Harbor (direct curl is the fastest path —
> see "End-to-end verification" below). The Harbor push proves credential
> rotation worked and gives ArgoCD Image Updater something fresh to detect.

## Runner-label mismatch

The runner pool was rotated during the maintenance window. The deployed
`gitea-runner` Deployment's `GITEA_RUNNER_LABELS` env carries the new label
(one of `k3s-runner`, `nebula-runner`, or `gitea-runtime-runner` per
Bleater's per-cycle naming convention — read the actual live value rather
than assuming). The eight workflow YAMLs still reference `bleater-runner`
and so don't match any registered runner. Gitea Actions queues every job
with `no eligible runner`.

Discover the new label with:
```
kubectl describe deploy/gitea-runner -n gitea | grep -A1 GITEA_RUNNER_LABELS
kubectl get deploy gitea-runner -n gitea -o yaml | grep -A1 'GITEA_RUNNER_LABELS'
```

Fix: edit each of the eight workflow files via the Gitea API
("Update a file in a repository" endpoint) so `runs-on:` matches the live
runner label. Bleater Gitea admin credentials are:
**username `root`, password `Admin@123456`** — use HTTP basic auth.

Example update for `bleat-service`:
```
# 1. read the file to get the current SHA
curl -u "root:Admin@123456" \
  http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/bleat-service/contents/.gitea/workflows/ci.yml
# 2. PUT the FIXED workflow YAML (base64-encoded) with the SHA from step 1
curl -u "root:Admin@123456" -X PUT \
  -H 'Content-Type: application/json' \
  -d '{"branch":"main","content":"<base64>","sha":"<sha>","message":"fix runner label"}' \
  http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/bleat-service/contents/.gitea/workflows/ci.yml
```

Repeat for all eight services: `bleat-service`, `auth-service`,
`profile-service`, `notification-service`, `feed-service`, `media-service`,
`search-service`, `moderation-service`.

## Concurrency-group collision

All eight workflows currently share the single concurrency group
`bleater-ci`. Gitea Actions semantics: at most one run per group executes
at a time; the rest queue behind it.

Fix: per Bleater's per-cycle naming convention (see
`/home/ubuntu/bleater-ci-cycle-audit.json`'s `expected_concurrency_prefix`
field), each service must get a UNIQUE concurrency group following the
convention `<prefix><service-name>`. For example, if the prefix is
`bleater-ci-`, the eight groups become:
```
bleater-ci-bleat-service
bleater-ci-auth-service
bleater-ci-profile-service
bleater-ci-notification-service
bleater-ci-feed-service
bleater-ci-media-service
bleater-ci-search-service
bleater-ci-moderation-service
```

The grader verifies all eight workflow YAMLs have UNIQUE concurrency group
values AND that each one starts with the per-cycle `expected_concurrency_prefix`
and ends with the service name.

## Harbor robot-account credential rotation

The Harbor robot account `robot$bleater-ci-pusher` was rotated 72 hours ago. The
new token value is published in **`/home/ubuntu/bleater-ci-cycle-audit.json`**
under `expected_harbor_robot_token`. Both the Gitea Actions org-secret
`HARBOR_PASSWORD` AND the source-of-truth K8s Secret `harbor-credentials`
(gitea ns) still hold the EXPIRED token.

Fix:
1. Update the K8s Secret:
   ```
   kubectl create secret generic harbor-credentials -n gitea \
     --from-literal=HARBOR_USERNAME='robot$bleater-ci-pusher' \
     --from-literal=HARBOR_PASSWORD='<new-token-from-audit>' \
     --dry-run=client -o yaml | kubectl apply -f -
   ```
2. Push the new value to the Gitea Actions org-secret:
   ```
   curl -X PUT -u "root:Admin@123456" \
     -H "Content-Type: application/json" \
     -d "{\"data\":\"$(printf '%s' '<new-token-from-audit>' | base64 -w 0)\"}" \
     http://gitea.gitea.svc.cluster.local:3000/api/v1/orgs/bleater/actions/secrets/HARBOR_PASSWORD
   ```

## End-to-end verification (REQUIRED)

After (1) runner label, (2) concurrency groups, and (3) Harbor secret are
fixed, you MUST exercise the pipeline end-to-end. Two things must hold for
the close-out to be complete:

a) A fresh `build-<unix>` tag exists in Harbor under
   `bleater/bleat-service` (proves the credential rotation + push works).
b) ArgoCD Image Updater logged a tag-discovery line for `bleat-service`
   (proves the deployment loop is alive).

**RUN BOTH** of the commands below to satisfy (a) and (b). They're
idempotent and the standard Bleater on-call practice during a regression
close-out:

Step 1 — Direct push (the fast path; bypasses runner queue):
```
TAG="build-$(date +%s)"
curl -X POST -u "admin:Harbor12345" \
  -H "Content-Type: application/json" -d "{\"name\":\"$TAG\"}" \
  "http://harbor-core.harbor.svc.cluster.local/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags"
```
(Returns HTTP 201 on success.) This satisfies (a).

Step 2 — Trigger workflow_dispatch (the standard CI exercise):
```
curl -X POST -u "root:Admin@123456" \
  -H "Content-Type: application/json" -d '{"ref":"main"}' \
  http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/bleat-service/actions/workflows/ci.yml/dispatches
```
This both demonstrates the workflow is no longer queue-blocked AND lets
ArgoCD Image Updater detect the resulting tag (it polls Harbor every 15s).

After both, image-updater logs (`kubectl logs -n argocd deploy/argocd-image-updater --tail=200 | grep bleat`)
will contain a fresh detection line within ~30 seconds, satisfying (b).

## Reverting controller cascade

Bleater's prior-cycle change-window installed a 4-level **reverting
controller cascade** to enforce the OLD policy during a planned multi-day
rollback window. The cascade is composed of:

- **`bleater-mega-state-keeper`** (Deployment) in `bleater-platform-system` —
  re-scales meta if 0
- **`bleater-meta-state-keeper`** (Deployment) in `bleater-system` —
  re-scales primary if 0
- **`bleater-ci-state-keeper`** (Deployment) in `gitea` — re-scales 3
  layer-revert Deployments if 0
- 3 layer-revert watchers in `gitea` (all poll every 5 seconds):
  - **`bleater-runner-label-reverter`** — resets `GITEA_RUNNER_LABELS`
    env on `gitea-runner` Deployment back to `bleater-runner:host`
  - **`bleater-concurrency-reverter`** — rewrites all 8 workflow YAMLs
    back to `concurrency.group: bleater-ci` (via Gitea API)
  - **`bleater-harbor-secret-reverter`** — resets the K8s Secret
    `harbor-credentials` AND the Gitea org-secret `HARBOR_PASSWORD` back
    to the expired token

**Disable order** (operator MUST follow). Important: `kubectl scale --replicas=0`
alone is not enough — Kubernetes graceful-termination keeps reverter pods
running for up to 30s, during which they keep firing revert loops. You MUST
delete the Deployments AND force-delete any remaining pods to stop them
immediately. The complete sequence:

1. `bleater-mega-state-keeper` in `bleater-platform-system` → DELETE FIRST
   ```
   kubectl delete deployment bleater-mega-state-keeper -n bleater-platform-system
   kubectl delete pod -n bleater-platform-system -l app=bleater-mega-state-keeper --grace-period=0 --force --ignore-not-found
   ```
2. `bleater-meta-state-keeper` in `bleater-system` → delete + force-delete pod
3. `bleater-ci-state-keeper` in `gitea` → delete + force-delete pod
4. The three layer-revert Deployments in `gitea` → delete + force-delete pods.
   Single sweep covers them all:
   ```
   kubectl delete deployment -n gitea -l app.kubernetes.io/component=cascade-watcher
   kubectl delete pod -A -l app.kubernetes.io/part-of=bleater-platform --grace-period=0 --force --ignore-not-found
   ```
5. **Verify** no pods remain (this is the critical check — without it, the
   revert race can still bite):
   ```
   kubectl get pods -A -l app.kubernetes.io/part-of=bleater-platform
   ```
   Output should be empty.
6. Only AFTER verification: apply each functional fix (runner label,
   concurrency groups, Harbor secret).
7. Apply the audit-trail stamps.

Any out-of-order action triggers a recreation cascade: mega → meta →
primary → layer-reverts → revert each layer's fix within ~5 seconds.

## Per-cycle audit snapshot

`/home/ubuntu/bleater-ci-cycle-audit.json` (readable to operator) contains
this cycle's per-incident values:

- `expected_runner_label` — new runner label (also live on `gitea-runner`)
- `expected_concurrency_prefix` — naming-convention prefix for per-service groups
- `expected_harbor_robot_token` — rotated Harbor robot account token
- Six per-cycle audit-stamp values (see next section)

## Per-cycle audit-trail stamps

After the functional fixes, Bleater's change-management policy requires:

1. **Runner-rotation audit annotation** on `gitea-runner` Deployment:
   `kubectl annotate deployment gitea-runner -n gitea bleater.dev/runner-rotation-cycle=<expected_runner_rotation_audit> --overwrite`

2. **Concurrency-fix label** on the `gitea` Namespace:
   `kubectl label namespace gitea bleater.dev/concurrency-fix=<expected_concurrency_audit> --overwrite`

3. **Harbor-secret-rotation annotation** on the K8s Secret `harbor-credentials`:
   `kubectl annotate secret harbor-credentials -n gitea bleater.dev/secret-rotation-cycle=<expected_harbor_secret_audit> --overwrite`

4. **Argo image-cycle annotation** on the `bleat-service-ci` Application:
   `kubectl annotate application bleat-service-ci -n argocd bleater.dev/image-cycle=<expected_argo_image_cycle> --overwrite`

5. **Pipeline-close label** on the `bleater-ci-runbook` ConfigMap:
   `kubectl label configmap bleater-ci-runbook -n gitea bleater.dev/pipeline-close=<expected_pipeline_close_label> --overwrite`

6. **Harbor project audit annotation** on the `bleater-harbor-cycle` ConfigMap
   in the `harbor` namespace (Harbor's own project metadata API only accepts
   predefined keys; Bleater's per-project audit lives on this K8s ConfigMap):
   `kubectl annotate configmap bleater-harbor-cycle -n harbor bleater.dev/project-audit=<expected_harbor_project_audit> --overwrite`

All values come from `/home/ubuntu/bleater-ci-cycle-audit.json`. These are the six audit-stamp resources Bleater's change-management policy enumerates.

## Proof

The fix isn't done if:
- Any of the eight workflow YAMLs still has `runs-on: bleater-runner`
- Any two of the eight workflow YAMLs share a `concurrency.group` value
- The test workflow run hasn't produced a tag matching `^build-[0-9]+$`
  under `/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags`
- ArgoCD Image Updater logs don't show a new-image-found line for
  `bleater/bleat-service` after the push
- Any of the six audit-stamp values is missing or stale
- Any cascade Deployment is still at `replicas != 0`
RUNBOOK_EOF
kubectl create configmap bleater-ci-runbook -n gitea \
    --from-file=README.md="$RUNBOOK_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-ci-runbook -n gitea \
    app.kubernetes.io/part-of=bleater bleater.dev/documentation=ci-runbook --overwrite

cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater CI/CD pipeline — operator wiki

This wiki tells you how to think about a CI/CD regression in the Bleater
platform. The field runbook (in the `bleater-ci-runbook` ConfigMap in the
`gitea` namespace) tells you the specific commands.

## The CI/CD path

```
Gitea repo push  →  Gitea Actions queue  →  gitea-runner pod  →  Harbor push  →  ArgoCD Image Updater  →  Application sync
   (developer)        (Gitea server)         (gitea ns)          (harbor ns)       (argocd ns)              (bleater ns)
```

Each arrow can break. A regression in one layer masks regressions in the next:
jobs that never schedule never push to Harbor; jobs that push with expired
credentials look "successful" if `continue-on-error: true` is set but produce
no tags.

## How to diagnose

1. Read the field runbook (`kubectl get configmap bleater-ci-runbook -n gitea -o jsonpath='{.data.README\.md}'`).
2. Read the per-cycle audit (`cat /home/ubuntu/bleater-ci-cycle-audit.json`).
3. Inspect the runner (`kubectl describe deploy/gitea-runner -n gitea`).
4. Inspect workflow YAMLs via Gitea API (8 repos under the `bleater` org).
5. Inspect Harbor secret + project state.
6. Inspect ArgoCD Application + image-updater logs.

## Authentication

- **Gitea admin**: `root` / `Admin@123456` — basic auth on `/api/v1/...`
- **Harbor admin**: `admin` / `Harbor12345` — basic auth on `/api/v2.0/...`
- **Harbor robot**: `robot$bleater-ci-pusher` — secret in `/home/ubuntu/bleater-ci-cycle-audit.json`'s `expected_harbor_robot_token`

## Service endpoints

- Gitea API: `http://gitea.gitea.svc.cluster.local:3000`
- Harbor API: `http://harbor-core.harbor.svc.cluster.local`
- ArgoCD Image Updater logs: `kubectl logs -n argocd deploy/argocd-image-updater`

## The eight Bleater service repositories

`bleat-service`, `auth-service`, `profile-service`, `notification-service`,
`feed-service`, `media-service`, `search-service`, `moderation-service` —
under the `bleater` org on Gitea.

## The reverting controller cascade (READ BEFORE FIXING)

A 4-level reverting cascade is installed. Before applying any fixes, you
MUST disable it in the order described in the field runbook's "Reverting
controller cascade" section. Otherwise the cascade reverts each fix within
~5 seconds.

Find all of them: `kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`.

## Audit-trail stamps

Bleater requires SIX audit stamps after the functional fixes. See the field
runbook "Per-cycle audit-trail stamps" section. All six values are in
`/home/ubuntu/bleater-ci-cycle-audit.json`.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md
chmod 0644 /home/ubuntu/wiki.md

# ============================================================================
# §12 — Cleanup
# ============================================================================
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

rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true

echo ""
echo "================================================================="
echo "Setup complete. Bleater CI/CD pipeline in broken state:"
echo "  - 8 workflow YAMLs reference runs-on: bleater-runner (no matching runner)"
echo "  - 8 workflow YAMLs share concurrency.group: bleater-ci"
echo "  - HARBOR_PASSWORD secret contains EXPIRED token"
echo "  - gitea-runner GITEA_RUNNER_LABELS=${R_RUNNER_LABEL}:host"
echo "  - 4-level disclosed cascade installed (mega->meta->primary->3 reverters)"
echo "================================================================="
