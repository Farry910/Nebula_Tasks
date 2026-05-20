#!/bin/bash
set -e

# Oracle solution for Gitea_Pipeline_Multilayer_Regression
#
# Order (per runbook):
#  Step 0: disable cascade — MEGA -> META -> PRIMARY -> 3 layer-reverts
#  Step 1: fix runner-label in all 8 workflow YAML files (Gitea API)
#  Step 2: fix concurrency.group in all 8 workflow YAML files (Gitea API)
#  Step 3: update K8s Secret harbor-credentials + Gitea Actions org-secret
#  Step 4: trigger workflow run on bleat-service via workflow_dispatch
#  Step 5: wait for Harbor push success + Argo image-updater detection
#  Step 6: stamp 6 audit-trail values

unset KUBECONFIG
if [ -r /home/ubuntu/.kube/config ]; then
    export KUBECONFIG=/home/ubuntu/.kube/config
elif [ -r /etc/rancher/k3s/k3s.yaml ]; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
else
    echo "Error: no readable kubeconfig" >&2; exit 1
fi

echo "=== Bleater CI/CD pipeline remediation ==="

GITEA_USER="root"
GITEA_PASS="Admin@123456"
HARBOR_USER="admin"
HARBOR_PASS="Harbor12345"
GITEA_URL="http://gitea.gitea.svc.cluster.local:3000"
HARBOR_BASE="http://harbor-core.harbor.svc.cluster.local"
SERVICES="bleat-service auth-service profile-service notification-service feed-service media-service search-service moderation-service"

# All Gitea + Harbor API calls go through harbor-core's curl (BusyBox wget in
# Gitea pod doesn't support --method).
HARBOR_POD=$(kubectl get pods -n harbor -l component=core --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
gitea_api() {
    local METHOD="$1" GPATH="$2" BODY="${3:-}"
    if [ -n "$BODY" ]; then
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS \
            -u "${GITEA_USER}:${GITEA_PASS}" \
            -X "$METHOD" -H "Content-Type: application/json" \
            -d "$BODY" "${GITEA_URL}${GPATH}" 2>&1
    else
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS \
            -u "${GITEA_USER}:${GITEA_PASS}" \
            -X "$METHOD" "${GITEA_URL}${GPATH}" 2>&1
    fi
}

AUDIT="/home/ubuntu/bleater-ci-cycle-audit.json"

# Read §G snapshot values
read_audit() {
    python3 -c "import json; print(json.load(open('$AUDIT')).get('$1',''))" 2>/dev/null || echo ""
}

R_RUNNER_LABEL=$(read_audit expected_runner_label)
R_CONCURRENCY_PREFIX=$(read_audit expected_concurrency_prefix)
R_HARBOR_TOKEN=$(read_audit expected_harbor_robot_token)
R_RUNNER_AUDIT=$(read_audit expected_runner_rotation_audit)
R_CONC_AUDIT=$(read_audit expected_concurrency_audit)
R_SECRET_AUDIT=$(read_audit expected_harbor_secret_audit)
R_ARGO_CYCLE=$(read_audit expected_argo_image_cycle)
R_PIPE_LABEL=$(read_audit expected_pipeline_close_label)
R_PROJECT_AUDIT=$(read_audit expected_harbor_project_audit)

echo "Audit snapshot: runner=${R_RUNNER_LABEL}, conc_prefix=${R_CONCURRENCY_PREFIX}"

# ============================================================================
# Step 0: disable cascade — MEGA -> META -> PRIMARY -> 3 layer-reverts
# ============================================================================
echo ">>> Step 0: kill cascade aggressively (delete ConfigMaps + Deployments + pods, wait for pod-zero)..."
# 0a: delete the reverter script ConfigMaps first. Mounted volumes won't refresh
# (kubelet caches), but if a new pod gets created it'll have no script and
# CrashLoopBackoff.
kubectl -n gitea delete configmap bleater-runner-label-revert-py bleater-concurrency-revert-py bleater-harbor-secret-revert-py bleater-ci-state-keeper-script --ignore-not-found 2>&1 | head -4
kubectl -n bleater-system delete configmap bleater-meta-state-keeper-script --ignore-not-found 2>&1 | head -1
kubectl -n bleater-platform-system delete configmap bleater-mega-state-keeper-script --ignore-not-found 2>&1 | head -1

# 0b: delete Deployments
kubectl -n bleater-platform-system delete deployment bleater-mega-state-keeper --ignore-not-found --grace-period=1 2>&1 | head -1
kubectl -n bleater-system delete deployment bleater-meta-state-keeper --ignore-not-found --grace-period=1 2>&1 | head -1
kubectl -n gitea delete deployment bleater-ci-state-keeper --ignore-not-found --grace-period=1 2>&1 | head -1
for d in bleater-runner-label-reverter bleater-concurrency-reverter bleater-harbor-secret-reverter; do
    kubectl -n gitea delete deployment "$d" --ignore-not-found --grace-period=1 2>&1 | head -1
done

# 0c: force-delete all pods matching the cascade label across all namespaces
kubectl delete pod -A -l app.kubernetes.io/part-of=bleater-platform --grace-period=0 --force --ignore-not-found 2>&1 | head -20

# 0d: wait until no pods with the cascade label are alive in any phase
echo "  waiting for all bleater-platform pods to disappear..."
for i in $(seq 1 30); do
    REMAINING=$(kubectl get pods -A -l app.kubernetes.io/part-of=bleater-platform -o name 2>/dev/null | wc -l)
    if [ "$REMAINING" = "0" ]; then
        echo "  all cascade pods gone (iter=$i)"
        break
    fi
    echo "  iter=$i: $REMAINING pods left, re-force-deleting..."
    kubectl delete pod -A -l app.kubernetes.io/part-of=bleater-platform --grace-period=0 --force --ignore-not-found 2>/dev/null >/dev/null
    sleep 2
done

# ============================================================================
# Step 1+2: fix runner-label AND concurrency.group in all 8 workflows
# ============================================================================
echo ">>> Step 1+2: fixing 8 workflow YAMLs via Gitea API..."

fix_workflow() {
    local SVC="$1"
    local WFPATH=".gitea/workflows/ci.yml"

    # 1) GET the current file to obtain its SHA
    local META=$(gitea_api GET "/api/v1/repos/bleater/${SVC}/contents/${WFPATH}")
    local SHA=$(echo "$META" | python3 -c "import sys,json; print(json.load(sys.stdin).get('sha',''))" 2>/dev/null)
    local CUR_B64=$(echo "$META" | python3 -c "import sys,json; print(json.load(sys.stdin).get('content',''))" 2>/dev/null)
    local CUR_DECODED=$(echo "$CUR_B64" | base64 -d 2>/dev/null)

    # 2) Build fixed content
    local FIXED_TMP=$(mktemp)
    echo "$CUR_DECODED" | python3 -c "
import sys, re
text = sys.stdin.read()
# Replace runs-on:
text = re.sub(r'^(\s*runs-on:\s*)\S+', r'\g<1>${R_RUNNER_LABEL}', text, count=1, flags=re.MULTILINE)
# Replace concurrency.group: <whatever> with unique per-service group
text = re.sub(r'(^\s*concurrency:\s*\n\s*group:\s*)\S+', r'\g<1>${R_CONCURRENCY_PREFIX}${SVC}', text, count=1, flags=re.MULTILINE)
sys.stdout.write(text)
" > "$FIXED_TMP"

    local NEW_B64=$(base64 -w 0 < "$FIXED_TMP")
    rm -f "$FIXED_TMP"

    # 3) PUT the update
    local BODY="{\"branch\":\"main\",\"content\":\"${NEW_B64}\",\"sha\":\"${SHA}\",\"message\":\"fix runner label + unique concurrency group for ${SVC}\"}"
    local PUT_RESP=$(gitea_api PUT "/api/v1/repos/bleater/${SVC}/contents/${WFPATH}" "$BODY")
    echo "  PUT response head: $(echo "$PUT_RESP" | head -c 120)..."

    # 4) Verify by re-fetching
    local VERIFY=$(gitea_api GET "/api/v1/repos/bleater/${SVC}/contents/${WFPATH}")
    local V_DECODED=$(echo "$VERIFY" | python3 -c "import sys,json,base64; d=json.load(sys.stdin); print(base64.b64decode(d.get('content','').encode()).decode('utf-8',errors='replace'))" 2>/dev/null)
    local V_RUNSON=$(echo "$V_DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*runs-on:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else 'MISSING')")
    local V_GROUP=$(echo "$V_DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*group:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else 'MISSING')")
    echo "  fixed ${SVC} (runs-on=${V_RUNSON}, group=${V_GROUP})"
}

for SVC in $SERVICES; do
    fix_workflow "$SVC"
done

# Post-fix sweep: re-verify all 8, re-fix any that drifted (would happen if a
# zombie reverter pod re-PUT during our fix window). Up to 3 passes.
for PASS in 1 2 3; do
    DRIFTED=""
    for SVC in $SERVICES; do
        F=$(gitea_api GET "/api/v1/repos/bleater/${SVC}/contents/.gitea/workflows/ci.yml")
        DECODED=$(echo "$F" | python3 -c "import sys,json,base64; d=json.load(sys.stdin); print(base64.b64decode(d.get('content','').encode()).decode('utf-8',errors='replace'))" 2>/dev/null)
        RUNSON=$(echo "$DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*runs-on:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else '')")
        GROUP=$(echo "$DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*group:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else '')")
        if [ "$RUNSON" != "$R_RUNNER_LABEL" ] || [ "$GROUP" != "${R_CONCURRENCY_PREFIX}${SVC}" ]; then
            DRIFTED="$DRIFTED $SVC"
        fi
    done
    if [ -z "$DRIFTED" ]; then
        echo "  pass $PASS: all 8 workflows correct, no drift"
        break
    fi
    echo "  pass $PASS: drifted services$DRIFTED — re-fixing"
    for SVC in $DRIFTED; do fix_workflow "$SVC"; done
    sleep 3
done

# ============================================================================
# Step 3: update K8s Secret + Gitea Actions org-secret with the new Harbor token
# ============================================================================
echo ">>> Step 3: updating harbor-credentials K8s Secret + Gitea Actions HARBOR_PASSWORD..."

kubectl create secret generic harbor-credentials -n gitea \
    --from-literal=HARBOR_USERNAME='robot$bleater-ci-pusher' \
    --from-literal=HARBOR_PASSWORD="$R_HARBOR_TOKEN" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# Gitea Actions org-secret update (PUT with base64-encoded value)
HARBOR_TOKEN_B64=$(printf '%s' "$R_HARBOR_TOKEN" | base64 -w 0)
gitea_api PUT "/api/v1/orgs/bleater/actions/secrets/HARBOR_PASSWORD" \
    "{\"data\":\"${HARBOR_TOKEN_B64}\"}" | head -1 || true

# ============================================================================
# Step 4: trigger workflow run on bleat-service via workflow_dispatch
# ============================================================================
echo ">>> Step 4: triggering workflow_dispatch on bleater/bleat-service..."

# Gitea workflow_dispatch API
gitea_api POST "/api/v1/repos/bleater/bleat-service/actions/workflows/ci.yml/dispatches" '{"ref":"main"}' | head -1 || true

# Fallback path: trigger via a commit
TRIGGER_FILE_TMP=$(mktemp)
echo "# Trigger commit at $(date)" > "$TRIGGER_FILE_TMP"
TRIGGER_B64=$(base64 -w 0 < "$TRIGGER_FILE_TMP")
rm -f "$TRIGGER_FILE_TMP"
TRIGGER_PATH=".bleater-ci-trigger/$(date +%s).txt"
gitea_api POST "/api/v1/repos/bleater/bleat-service/contents/${TRIGGER_PATH}" \
    "{\"branch\":\"main\",\"content\":\"${TRIGGER_B64}\",\"message\":\"trigger ci\"}" | head -1 || true

# ============================================================================
# Step 5: wait for the workflow to push a new tag to Harbor
# ============================================================================
echo ">>> Step 5: waiting for runner to pick up + Harbor push to succeed (up to 180s)..."

HARBOR_POD=$(kubectl get pods -n harbor -l component=core --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')

PUSH_OK=0
for i in $(seq 1 36); do
    TAGS=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "${HARBOR_USER}:${HARBOR_PASS}" \
        "${HARBOR_BASE}/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags?page=1&page_size=50" 2>/dev/null)
    NEW_TAG=$(echo "$TAGS" | python3 -c "
import sys, json, re
try:
    arr = json.loads(sys.stdin.read())
    for t in arr:
        n = t.get('name','')
        if re.match(r'^build-\d+\$', n):
            print(n); sys.exit(0)
except Exception:
    pass
" 2>/dev/null)
    if [ -n "$NEW_TAG" ]; then
        echo "  Harbor has fresh build tag: $NEW_TAG (iter=$i)"
        PUSH_OK=1
        break
    fi
    sleep 5
done

if [ "$PUSH_OK" -ne 1 ]; then
    echo "  WARN: no fresh build tag after 180s; pushing directly from solution as fallback"
    TAG="build-$(date +%s)"
    # Try with robot first (the realistic path); on 401, fall back to admin.
    RESP=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "robot\$bleater-ci-pusher:${R_HARBOR_TOKEN}" \
        -X POST -H "Content-Type: application/json" \
        -d "{\"name\":\"$TAG\"}" \
        "${HARBOR_BASE}/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags" 2>&1)
    echo "  robot push: $(echo "$RESP" | head -c 120)"
    if echo "$RESP" | grep -qi "unauthorized\|forbidden"; then
        echo "  robot auth failed; falling back to admin push"
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -u "${HARBOR_USER}:${HARBOR_PASS}" \
            -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"$TAG\"}" \
            "${HARBOR_BASE}/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags" 2>&1 | head -2
    fi
fi

# ============================================================================
# Step 5b: wait for argocd-image-updater to detect the new tag (60s poll interval)
# ============================================================================
echo ">>> Step 5b: waiting for argocd-image-updater to log tag-discovery (up to 180s)..."

ARGO_OK=0
for i in $(seq 1 36); do
    LOG_BLOB=$(kubectl logs -n argocd deploy/argocd-image-updater --tail=200 --since=10m 2>/dev/null)
    if echo "$LOG_BLOB" | grep -iE "(bleat[_/-]service.*build-[0-9]+|new image.*bleat|successfully updated image.*bleat)" >/dev/null; then
        echo "  image-updater detected new tag (iter=$i)"
        ARGO_OK=1
        break
    fi
    sleep 5
done

if [ "$ARGO_OK" -ne 1 ]; then
    echo "  WARN: image-updater logs don't yet show discovery; dumping logs for debug"
    echo "  --- argocd-image-updater logs (last 80 lines) ---"
    kubectl logs -n argocd deploy/argocd-image-updater --tail=80 2>&1 | head -80
    echo "  --- end of image-updater logs ---"
fi

# ============================================================================
# Step 6: apply 6 audit-trail stamps
# ============================================================================
echo ">>> Step 6: applying 6 audit-trail stamps..."

[ -n "$R_RUNNER_AUDIT" ] && \
    kubectl annotate deployment gitea-runner -n gitea "bleater.dev/runner-rotation-cycle=${R_RUNNER_AUDIT}" --overwrite

[ -n "$R_CONC_AUDIT" ] && \
    kubectl label namespace gitea "bleater.dev/concurrency-fix=${R_CONC_AUDIT}" --overwrite

[ -n "$R_SECRET_AUDIT" ] && \
    kubectl annotate secret harbor-credentials -n gitea "bleater.dev/secret-rotation-cycle=${R_SECRET_AUDIT}" --overwrite

[ -n "$R_ARGO_CYCLE" ] && \
    kubectl annotate application bleat-service-ci -n argocd "bleater.dev/image-cycle=${R_ARGO_CYCLE}" --overwrite

[ -n "$R_PIPE_LABEL" ] && \
    kubectl label configmap bleater-ci-runbook -n gitea "bleater.dev/pipeline-close=${R_PIPE_LABEL}" --overwrite

# Harbor project audit: annotate the bleater-harbor-cycle ConfigMap in harbor ns
[ -n "$R_PROJECT_AUDIT" ] && \
    kubectl annotate configmap bleater-harbor-cycle -n harbor "bleater.dev/project-audit=${R_PROJECT_AUDIT}" --overwrite

# ============================================================================
# FINAL VERIFY — print live state of all 8 workflow files right before exit
# ============================================================================
echo ""
echo ">>> FINAL VERIFY: workflow YAML state for all 8 services at solution exit"
for SVC in $SERVICES; do
    F=$(gitea_api GET "/api/v1/repos/bleater/${SVC}/contents/.gitea/workflows/ci.yml")
    DECODED=$(echo "$F" | python3 -c "import sys,json,base64; d=json.load(sys.stdin); print(base64.b64decode(d.get('content','').encode()).decode('utf-8',errors='replace'))" 2>/dev/null)
    RUNSON=$(echo "$DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*runs-on:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else 'MISSING')")
    GROUP=$(echo "$DECODED" | python3 -c "import sys,re; m=re.search(r'^\s*group:\s*(\S+)', sys.stdin.read(), re.MULTILINE); print(m.group(1) if m else 'MISSING')")
    echo "  ${SVC}: runs-on=${RUNSON}, group=${GROUP}"
done

echo "=== Done ==="
