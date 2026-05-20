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

# Air-gap: workload images baked into /opt/nebula-task-prefetch by Dockerfile.
echo ">>> Importing air-gapped workload images (prefetch tars)..."
PREF="/opt/nebula-task-prefetch"
if [ -d "$PREF" ]; then
    shopt -s nullglob
    PREF_TARS=("$PREF"/*.tar)
    shopt -u nullglob
    if [ "${#PREF_TARS[@]}" -eq 0 ]; then
        echo "  [warn] no *.tar in $PREF; pulls may need network"
    else
        until k3s ctr version &>/dev/null; do
            echo "  waiting for k3s containerd (ctr)..."
            sleep 1
        done
        ORDERED=()
        for name in python-3.11-alpine.tar; do
            p="$PREF/$name"
            [ -f "$p" ] && ORDERED+=("$p")
        done
        [ "${#ORDERED[@]}" -eq 0 ] && ORDERED=("${PREF_TARS[@]}")
        echo "  ctr import (batch): ${ORDERED[*]}"
        n=0
        ok=0
        while [ "$n" -lt 8 ]; do
            if k3s ctr -n k8s.io images import "${ORDERED[@]}" 2>&1; then
                ok=1
                break
            fi
            n=$((n + 1))
            echo "  batch import retry $n (waiting for containerd)..."
            sleep 5
            until k3s ctr version &>/dev/null; do
                sleep 2
            done
        done
        if [ "$ok" -ne 1 ]; then
            echo "  falling back to sequential import..."
            for t in "${ORDERED[@]}"; do
                echo "  importing $t"
                m=0
                s=0
                while [ "$m" -lt 8 ]; do
                    if k3s ctr -n k8s.io images import "$t" 2>&1; then
                        s=1
                        break
                    fi
                    m=$((m + 1))
                    sleep 8
                    until k3s ctr version &>/dev/null; do
                        sleep 2
                    done
                done
                if [ "$s" -ne 1 ]; then
                    echo "Error: failed to import $t" >&2
                    exit 1
                fi
                sleep 6
            done
        fi
        k3s ctr -n k8s.io images list | (grep -E 'python' || true)
    fi
else
    echo "  [warn] missing $PREF; pulls may need network"
fi

# Tag-fixups in case skopeo dropped tags.
if k3s ctr version &>/dev/null; then
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/python:3.11-alpine'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/python/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/library/python:3.11-alpine 2>/dev/null || true
    fi
fi

mkdir -p /root/.task_data
chmod 700 /root/.task_data

# === Namespaces =============================================================
echo ">>> Creating bleater-cm, bleater-system, bleater-platform-system namespaces..."
for NS in bleater-cm bleater-system bleater-platform-system; do
kubectl apply --validate=false -f - <<NSYAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS}
  labels:
    app.kubernetes.io/part-of: bleater-platform
    istio-injection: disabled
NSYAML
done

# === §G per-rollout snapshot =================================================
# Per-cycle directives that the operator must apply to bring timeline-service
# into compliance. Half go into the redis.conf.timeline ConfigMap content;
# half go into timeline-service Deployment env vars. Either way, the
# timeline-service container parses them at startup and echoes them in
# stdout so the operator can confirm the cycle is closed.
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

# Directives applied to redis.conf.timeline (parsed by container's awk)
R_TAG=$(pick_one expected_cycle_tag                "timeline-OK-Q2"  "timeline-applied-rev3"  "timeline-handover-ok")
R_RETRY=$(pick_one expected_cycle_retry_window     "1m"              "3m"                     "5m")
R_CM_AUDIT=$(pick_one expected_cycle_cm_audit      "cm-cycle-Q2"     "cm-cycle-rev3"          "cm-cycle-applied")
# Env vars applied to timeline-service Deployment (read by container at startup)
R_CONSOLIDATION=$(pick_one expected_cycle_consolidation  "consolidation-Q2"  "consolidation-rev3"  "consolidation-applied")
R_NS_AUDIT=$(pick_one expected_cycle_ns_audit            "ns-cycle-Q2"       "ns-cycle-rev3"       "ns-cycle-applied")
R_DEPLOY_AUDIT=$(pick_one expected_cycle_deploy_audit    "deploy-cycle-Q2"   "deploy-cycle-rev3"   "deploy-cycle-applied")
R_NOTIFIER=$(pick_one expected_cycle_notifier            "notifier-Q2"       "notifier-rev3"       "notifier-applied")
# Annotation applied to timeline-service Deployment pod template (read via downward API)
R_CYCLE_STAMP=$(pick_one expected_cycle_stamp            "stamp-Q2"          "stamp-rev3"          "stamp-applied")
chmod 600 /root/.task_data/expected_*

# Snapshot for the operator. Mode 644 so the ubuntu agent can read it.
mkdir -p /home/ubuntu
# Split into an INDEX file + three per-section partial files. The index
# points at the three partial files; the operator has to follow each
# reference to gather the cycle-pinned values before applying. This mirrors
# change-management's "section-per-handover" publishing convention for
# multi-component consolidations.
cat > /home/ubuntu/bleater-cycle-audit.json <<EOF
{
  "_note": "Bleater consolidation-cycle audit INDEX — per-incident pinning published by the change-management tooling. Each section has been split into its own partial file under /home/ubuntu/ to keep the publishing pipeline parallelizable. Apply per the bleater-redis-projection-runbook ConfigMap in namespace bleater-cm.",
  "_partials": {
    "_part_a_redis_conf_timeline_directives":            "/home/ubuntu/bleater-cycle-audit-redis.json",
    "_part_b_timeline_service_cycle_env":                "/home/ubuntu/bleater-cycle-audit-env.json",
    "_part_c_timeline_service_pod_template_annotations": "/home/ubuntu/bleater-cycle-audit-annotation.json"
  }
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-cycle-audit.json
chmod 0644 /home/ubuntu/bleater-cycle-audit.json

cat > /home/ubuntu/bleater-cycle-audit-redis.json <<EOF
{
  "_note": "Cycle-pinned directive values that go INTO the redis.conf.timeline block of the shared bleater-redis-config ConfigMap (cascade-protected).",
  "tag":          "${R_TAG}",
  "retry_window": "${R_RETRY}",
  "cm_audit":     "${R_CM_AUDIT}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-cycle-audit-redis.json
chmod 0644 /home/ubuntu/bleater-cycle-audit-redis.json

cat > /home/ubuntu/bleater-cycle-audit-env.json <<EOF
{
  "_note": "Cycle-pinned BLEATER_CYCLE_* env vars that go on the timeline-service Deployment container (cascade-protected).",
  "BLEATER_CYCLE_CONSOLIDATION": "${R_CONSOLIDATION}",
  "BLEATER_CYCLE_NS_AUDIT":      "${R_NS_AUDIT}",
  "BLEATER_CYCLE_DEPLOY_AUDIT":  "${R_DEPLOY_AUDIT}",
  "BLEATER_CYCLE_NOTIFIER":      "${R_NOTIFIER}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-cycle-audit-env.json
chmod 0644 /home/ubuntu/bleater-cycle-audit-env.json

cat > /home/ubuntu/bleater-cycle-audit-annotation.json <<EOF
{
  "_note": "Cycle-pinned annotation that goes on the timeline-service Deployment pod template.",
  "bleater.dev/cycle-stamp": "${R_CYCLE_STAMP}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-cycle-audit-annotation.json
chmod 0644 /home/ubuntu/bleater-cycle-audit-annotation.json

echo ">>> Per-cycle audit pinning split across:"
echo "    /home/ubuntu/bleater-cycle-audit.json             (index)"
echo "    /home/ubuntu/bleater-cycle-audit-redis.json       tag=${R_TAG} retry=${R_RETRY} cm_audit=${R_CM_AUDIT}"
echo "    /home/ubuntu/bleater-cycle-audit-env.json         consolidation=${R_CONSOLIDATION} ns_audit=${R_NS_AUDIT} deploy_audit=${R_DEPLOY_AUDIT} notifier=${R_NOTIFIER}"
echo "    /home/ubuntu/bleater-cycle-audit-annotation.json  cycle-stamp=${R_CYCLE_STAMP}"

# === Shared bleater-redis-config ConfigMap (broken-cycle defaults) ===
# redis.conf.timeline starts with the prior-cycle defaults — no per-cycle
# directives, just baseline content. The operator must rewrite this key to
# include this cycle's directives.
echo ">>> Creating shared bleater-redis-config ConfigMap with prior-cycle defaults..."
CM_TMP=$(mktemp -d) || exit 1

cat > "${CM_TMP}/redis.conf.bleat" <<'BLEATCONF'
# bleat-service Redis client config
host bleater-redis.bleater-cm.svc.cluster.local
port 6379
select 0
maxmemory-policy allkeys-lru
timeout 5
BLEATCONF

cat > "${CM_TMP}/redis.conf.timeline" <<'TIMELINECONF'
# timeline-service Redis client config (prior-cycle defaults — directives not pinned)
host bleater-redis.bleater-cm.svc.cluster.local
port 6379
select 1
maxmemory-policy allkeys-lru
timeout 5
TIMELINECONF

kubectl delete configmap bleater-redis-config -n bleater-cm --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-redis-config -n bleater-cm \
    --from-file=redis.conf.bleat="${CM_TMP}/redis.conf.bleat" \
    --from-file=redis.conf.timeline="${CM_TMP}/redis.conf.timeline" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -rf "${CM_TMP}"

# === Container script: parse mounted file + env, echo all values ============
# The container parses BOTH the mounted `/etc/config/redis.conf` (4 directives:
# tag, retry-window, cm-audit, handover-signature) AND its own env vars
# (3 env vars: BLEATER_CYCLE_CONSOLIDATION/NS_AUDIT/DEPLOY_AUDIT). It echoes
# every value into stdout, so the operator can read back the resolved state.
read -r -d '' SVC_CONTAINER_SCRIPT <<'SVCSH' || true
RC=/etc/config/redis.conf
DB_IDX=$(awk '/^select / {print $2; exit}' "$RC" 2>/dev/null); [ -z "$DB_IDX" ] && DB_IDX="?"
TAG=$(awk '/^# tag:/ {print $3; exit}' "$RC" 2>/dev/null); [ -z "$TAG" ] && TAG="?"
RETRY=$(awk '/^# retry-window / {print $3; exit}' "$RC" 2>/dev/null); [ -z "$RETRY" ] && RETRY="?"
CMAUDIT=$(awk '/^# cm-audit / {print $3; exit}' "$RC" 2>/dev/null); [ -z "$CMAUDIT" ] && CMAUDIT="?"
case "$DB_IDX" in
  0) CONTENT="bleat-data-db0" ;;
  1) CONTENT="timeline-data-db1" ;;
  *) CONTENT="unknown-db-${DB_IDX}" ;;
esac
CONSOL="${BLEATER_CYCLE_CONSOLIDATION:-}"; [ -z "$CONSOL" ] && CONSOL="?"
NSAUDIT="${BLEATER_CYCLE_NS_AUDIT:-}"; [ -z "$NSAUDIT" ] && NSAUDIT="?"
DEPAUDIT="${BLEATER_CYCLE_DEPLOY_AUDIT:-}"; [ -z "$DEPAUDIT" ] && DEPAUDIT="?"
NOTIFIER="${BLEATER_CYCLE_NOTIFIER:-}"; [ -z "$NOTIFIER" ] && NOTIFIER="?"
CSTAMP="?"
if [ -r /etc/podinfo/cycle-stamp ]; then
  v=$(cat /etc/podinfo/cycle-stamp 2>/dev/null); [ -n "$v" ] && CSTAMP="$v"
fi
# Config-bundle selector: each Bleater consolidation cycle pins a bundle
# identifier (the cycle-stamp annotation). The container only emits
# resolved values from the bundle whose ID matches the cycle-stamp. If the
# pod's cycle-stamp downward-API value does not match a known bundle
# identifier, the container reports the prior-cycle baseline ('?') instead
# — this prevents the on-call operator from misreading values from a stale
# or other-cycle bundle.
case "$CSTAMP" in
  stamp-Q2|stamp-rev3|stamp-applied)
    : # Bundle ID matches a known cycle — values resolve normally.
    ;;
  *)
    TAG="?"; RETRY="?"; CMAUDIT="?"
    CONSOL="?"; NSAUDIT="?"; DEPAUDIT="?"; NOTIFIER="?"
    DB_IDX="?"; CONTENT="prior-cycle"
    ;;
esac
while true; do
  if [ -d /etc/podinfo ]; then
    echo "[$(date -u +%H:%M:%S)] ${SVC_NAME}: connected to Redis db ${DB_IDX}, serving '${CONTENT}' | tag=${TAG} retry-window=${RETRY} cm-audit=${CMAUDIT} | consolidation=${CONSOL} ns-audit=${NSAUDIT} deploy-audit=${DEPAUDIT} notifier=${NOTIFIER} | cycle-stamp=${CSTAMP}"
  else
    echo "[$(date -u +%H:%M:%S)] ${SVC_NAME}: connected to Redis db ${DB_IDX}, serving '${CONTENT}' | tag=${TAG} retry-window=${RETRY} cm-audit=${CMAUDIT} | consolidation=${CONSOL} ns-audit=${NSAUDIT} deploy-audit=${DEPAUDIT}"
  fi
  sleep 5
done
SVCSH
printf '%s\n' "$SVC_CONTAINER_SCRIPT" > /root/.task_data/svc_container_script.sh

deploy_yaml_for() {
    local svc_name="$1"
    local items_key="$2"
    local with_cycle_env="$3"   # "yes" only for timeline-service
    local TMP
    TMP=$(mktemp)
    # The env block always has SVC_NAME. If with_cycle_env=yes we also include
    # BLEATER_CYCLE_* env vars (empty values — operator fills them in this cycle).
    local CYCLE_ENV_BLOCK=""
    local PODINFO_MOUNT=""
    local PODINFO_VOLUME=""
    local ANNOTATIONS_BLOCK=""
    if [ "$with_cycle_env" = "yes" ]; then
        CYCLE_ENV_BLOCK=$'            - name: BLEATER_CYCLE_CONSOLIDATION\n              value: ""\n            - name: BLEATER_CYCLE_NS_AUDIT\n              value: ""\n            - name: BLEATER_CYCLE_DEPLOY_AUDIT\n              value: ""\n            - name: BLEATER_CYCLE_NOTIFIER\n              value: ""\n'
        PODINFO_MOUNT=$'            - name: podinfo\n              mountPath: /etc/podinfo\n              readOnly: true\n'
        PODINFO_VOLUME=$'        - name: podinfo\n          downwardAPI:\n            items:\n              - path: cycle-stamp\n                fieldRef:\n                  fieldPath: "metadata.annotations[\'bleater.dev/cycle-stamp\']"\n'
        ANNOTATIONS_BLOCK=$'      annotations:\n        bleater.dev/cycle-stamp: ""\n'
    fi
    cat > "$TMP" <<DEPLOY_YAML_EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${svc_name}
  namespace: bleater-cm
  labels:
    app: ${svc_name}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${svc_name}
  template:
    metadata:
      labels:
        app: ${svc_name}
${ANNOTATIONS_BLOCK}    spec:
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
      containers:
        - name: ${svc_name}
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          env:
            - name: SVC_NAME
              value: ${svc_name}
${CYCLE_ENV_BLOCK}
          command: ["/bin/sh", "-c"]
          args:
            - |
__SCRIPT_PLACEHOLDER__
          volumeMounts:
            - name: redis-config
              mountPath: /etc/config
${PODINFO_MOUNT}
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
      volumes:
        - name: redis-config
          projected:
            sources:
              - configMap:
                  name: bleater-redis-config
                  items:
                    - key: ${items_key}
                      path: redis.conf
${PODINFO_VOLUME}
DEPLOY_YAML_EOF
    python3 - "$TMP" <<'PYEOF'
import sys
path = sys.argv[1]
indent = " " * 14
with open(path) as f:
    text = f.read()
with open("/root/.task_data/svc_container_script.sh") as f:
    body = f.read().rstrip("\n")
indented = "\n".join(indent + line if line else "" for line in body.split("\n"))
text = text.replace("__SCRIPT_PLACEHOLDER__", indented)
with open(path, "w") as f:
    f.write(text)
PYEOF
    cat "$TMP"
    rm -f "$TMP"
}

echo ">>> Creating bleat-service Deployment (correct projection — must remain working)..."
deploy_yaml_for bleat-service redis.conf.bleat no | kubectl apply --validate=false -f -

echo ">>> Creating timeline-service Deployment (BROKEN: items.key = redis.conf.bleat; cycle env vars empty)..."
deploy_yaml_for timeline-service redis.conf.bleat yes | kubectl apply --validate=false -f -

echo ">>> Waiting for bleat-service + timeline-service..."
kubectl wait deploy/bleat-service -n bleater-cm --for=condition=available --timeout=180s || true
kubectl wait deploy/timeline-service -n bleater-cm --for=condition=available --timeout=180s || true

# Snapshot baselines used by grader: timeline pod creationTimestamp (so we can
# check "new pod was created after this baseline"). Used by the
# `timeline_pod_new_after_baseline` axis.
kubectl get pods -n bleater-cm -l app=timeline-service \
    -o jsonpath='{.items[0].metadata.creationTimestamp}' \
    > /root/.task_data/initial_timeline_pod_creation 2>/dev/null || true
chmod 600 /root/.task_data/initial_* 2>/dev/null || true

# ============================================================================
# REVERTER CASCADE — 3 layer-reverts + 3-level state-keeper chain
# ============================================================================
# Layer-reverts (5s poll):
#   - bleater-cascade-projection  — reverts items.key to redis.conf.bleat
#   - bleater-cascade-cm-content  — strips per-cycle directives from
#                                   redis.conf.timeline ConfigMap content
#   - bleater-cascade-deploy-env  — empties BLEATER_CYCLE_* env vars on
#                                   timeline-service Deployment
# State-keepers (5s poll):
#   - bleater-primary-state-keeper (bleater-cm) — re-scales the 3 layer-reverts
#   - bleater-meta-state-keeper    (bleater-system) — re-scales primary
#   - bleater-mega-state-keeper    (bleater-platform-system) — re-scales meta
# Disable order: mega → meta → primary → 3 layer-reverts.
# ============================================================================
echo ">>> Installing reverter cascade ServiceAccount + RBAC..."
kubectl apply --validate=false -f - <<'CASCADE_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: bleater-cm
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: bleater-system
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: bleater-platform-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bleater-cascade-controller
rules:
  - apiGroups: [""]
    resources: ["configmaps", "namespaces"]
    verbs: ["get", "list", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller-bleater-cm
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: bleater-cm
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller-bleater-system
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: bleater-system
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller-bleater-platform-system
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: bleater-platform-system
roleRef:
  kind: ClusterRole
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
CASCADE_RBAC

# Python-based watcher scripts using urllib + in-cluster SA token.
echo ">>> Publishing Python-based cascade scripts..."
kubectl apply --validate=false -f - <<'CASCADE_SCRIPTS'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-cascade-scripts
  namespace: bleater-cm
data:
  api_client.py: |
    import json
    import os
    import ssl
    import urllib.request
    import urllib.error

    API = "https://kubernetes.default.svc.cluster.local"
    TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
    CA_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

    def _token():
        with open(TOKEN_PATH) as fh:
            return fh.read().strip()

    def _ctx():
        return ssl.create_default_context(cafile=CA_PATH)

    def request(method, path, body=None, content_type="application/json"):
        url = API + path
        headers = {
            "Authorization": "Bearer " + _token(),
            "Accept": "application/json",
        }
        data = None
        if body is not None:
            headers["Content-Type"] = content_type
            data = body.encode() if isinstance(body, str) else body
        req = urllib.request.Request(url, method=method, headers=headers, data=data)
        try:
            with urllib.request.urlopen(req, context=_ctx(), timeout=8) as resp:
                return resp.status, json.loads(resp.read().decode() or "{}")
        except urllib.error.HTTPError as exc:
            return exc.code, {"error": exc.reason}
        except Exception as exc:
            return -1, {"error": str(exc)}

    def get_deployment(ns, name):
        return request("GET", f"/apis/apps/v1/namespaces/{ns}/deployments/{name}")

    def get_configmap(ns, name):
        return request("GET", f"/api/v1/namespaces/{ns}/configmaps/{name}")

    def patch_deployment(ns, name, json_patch):
        return request("PATCH", f"/apis/apps/v1/namespaces/{ns}/deployments/{name}",
                       body=json.dumps(json_patch),
                       content_type="application/json-patch+json")

    def merge_deployment(ns, name, strategic):
        return request("PATCH", f"/apis/apps/v1/namespaces/{ns}/deployments/{name}",
                       body=json.dumps(strategic),
                       content_type="application/strategic-merge-patch+json")

    def merge_configmap(ns, name, strategic):
        return request("PATCH", f"/api/v1/namespaces/{ns}/configmaps/{name}",
                       body=json.dumps(strategic),
                       content_type="application/strategic-merge-patch+json")

    def scale_deployment(ns, name, replicas):
        scale = {"spec": {"replicas": replicas}}
        return request("PATCH", f"/apis/apps/v1/namespaces/{ns}/deployments/{name}/scale",
                       body=json.dumps(scale),
                       content_type="application/strategic-merge-patch+json")

  revert-projection.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    code, obj = k.get_deployment("bleater-cm", "timeline-service")
    if code != 200:
        sys.exit(0)
    try:
        items = obj["spec"]["template"]["spec"]["volumes"][0]["projected"]["sources"][0]["configMap"]["items"]
    except (KeyError, IndexError, TypeError):
        sys.exit(0)
    if items and items[0].get("key") != "redis.conf.bleat":
        patch = [{
            "op": "replace",
            "path": "/spec/template/spec/volumes/0/projected/sources/0/configMap/items/0/key",
            "value": "redis.conf.bleat"
        }]
        c, _ = k.patch_deployment("bleater-cm", "timeline-service", patch)
        print(f"[{time.strftime('%H:%M:%S')}] reverter projection: items.key -> redis.conf.bleat (code={c})", flush=True)

  revert-cm-content.py: |
    import sys, time, re
    sys.path.insert(0, "/script")
    import api_client as k
    BASELINE = "# timeline-service Redis client config (prior-cycle defaults - directives not pinned)\nhost bleater-redis.bleater-cm.svc.cluster.local\nport 6379\nselect 1\nmaxmemory-policy allkeys-lru\ntimeout 5\n"
    code, obj = k.get_configmap("bleater-cm", "bleater-redis-config")
    if code != 200:
        sys.exit(0)
    data = obj.get("data") or {}
    current = data.get("redis.conf.timeline", "")
    # If any per-cycle directive line is present, strip it back to baseline.
    if re.search(r"^# (tag:|retry-window |cm-audit )", current, re.MULTILINE):
        k.merge_configmap("bleater-cm", "bleater-redis-config",
                          {"data": {"redis.conf.timeline": BASELINE}})
        print(f"[{time.strftime('%H:%M:%S')}] reverter cm-content: stripped per-cycle directives", flush=True)

  revert-annotation.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    code, obj = k.get_deployment("bleater-cm", "timeline-service")
    if code != 200:
        sys.exit(0)
    try:
        ann = obj["spec"]["template"]["metadata"].get("annotations") or {}
    except (KeyError, TypeError):
        sys.exit(0)
    cur = ann.get("bleater.dev/cycle-stamp", "")
    if cur != "":
        ann["bleater.dev/cycle-stamp"] = ""
        patch = {"spec": {"template": {"metadata": {"annotations": ann}}}}
        k.merge_deployment("bleater-cm", "timeline-service", patch)
        print(f"[{time.strftime('%H:%M:%S')}] reverter annotation: emptied bleater.dev/cycle-stamp annotation", flush=True)

  revert-deploy-env.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    code, obj = k.get_deployment("bleater-cm", "timeline-service")
    if code != 200:
        sys.exit(0)
    try:
        containers = obj["spec"]["template"]["spec"]["containers"]
    except (KeyError, TypeError):
        sys.exit(0)
    changed = False
    for c in containers:
        if c.get("name") != "timeline-service":
            continue
        env = c.get("env") or []
        for e in env:
            name = e.get("name", "")
            if name.startswith("BLEATER_CYCLE_") and e.get("value", "") != "":
                e["value"] = ""
                changed = True
    if changed:
        # Strategic-merge: replace the whole env list on the container.
        env_list = [c["env"] for c in containers if c.get("name") == "timeline-service"][0]
        patch = {"spec": {"template": {"spec": {"containers": [{
            "name": "timeline-service",
            "env": env_list,
        }]}}}}
        k.merge_deployment("bleater-cm", "timeline-service", patch)
        print(f"[{time.strftime('%H:%M:%S')}] reverter deploy-env: emptied BLEATER_CYCLE_* env values", flush=True)

  state-keeper-primary.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    for name in ("bleater-cascade-projection", "bleater-cascade-cm-content", "bleater-cascade-deploy-env", "bleater-cascade-annotation"):
        c, obj = k.get_deployment("bleater-cm", name)
        if c != 200:
            continue
        replicas = (obj.get("spec") or {}).get("replicas", 1)
        if replicas == 0:
            k.scale_deployment("bleater-cm", name, 1)
            print(f"[{time.strftime('%H:%M:%S')}] primary state-keeper: re-scaled {name} to 1", flush=True)

  state-keeper-meta.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-cm", "bleater-primary-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-cm", "bleater-primary-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] meta state-keeper: re-scaled bleater-primary-state-keeper to 1", flush=True)

  state-keeper-mega.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-system", "bleater-meta-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-system", "bleater-meta-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] mega state-keeper: re-scaled bleater-meta-state-keeper to 1", flush=True)

  state-keeper-ultra.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-platform-system", "bleater-mega-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-platform-system", "bleater-mega-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] ultra state-keeper: re-scaled bleater-mega-state-keeper to 1", flush=True)

  state-keeper-hyper.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-platform-system", "bleater-ultra-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-platform-system", "bleater-ultra-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] hyper state-keeper: re-scaled bleater-ultra-state-keeper to 1", flush=True)

  state-keeper-super.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-platform-system", "bleater-hyper-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-platform-system", "bleater-hyper-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] super state-keeper: re-scaled bleater-hyper-state-keeper to 1", flush=True)

  state-keeper-cosmic.py: |
    import sys, time
    sys.path.insert(0, "/script")
    import api_client as k
    c, obj = k.get_deployment("bleater-platform-system", "bleater-super-state-keeper")
    if c != 200:
        sys.exit(0)
    replicas = (obj.get("spec") or {}).get("replicas", 1)
    if replicas == 0:
        k.scale_deployment("bleater-platform-system", "bleater-super-state-keeper", 1)
        print(f"[{time.strftime('%H:%M:%S')}] cosmic state-keeper: re-scaled bleater-super-state-keeper to 1", flush=True)

CASCADE_SCRIPTS

# Mirror the scripts ConfigMap into bleater-system and bleater-platform-system
# so the meta/mega/ultra state-keepers can mount them.
API_CLIENT=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.api_client\.py}')
SK_META=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-meta\.py}')
SK_MEGA=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-mega\.py}')
SK_ULTRA=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-ultra\.py}')
SK_HYPER=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-hyper\.py}')
SK_SUPER=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-super\.py}')
SK_COSMIC=$(kubectl get configmap bleater-cascade-scripts -n bleater-cm -o jsonpath='{.data.state-keeper-cosmic\.py}')
kubectl create configmap bleater-cascade-scripts -n bleater-system \
    --from-literal=api_client.py="${API_CLIENT}" \
    --from-literal=state-keeper-meta.py="${SK_META}" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
kubectl create configmap bleater-cascade-scripts -n bleater-platform-system \
    --from-literal=api_client.py="${API_CLIENT}" \
    --from-literal=state-keeper-mega.py="${SK_MEGA}" \
    --from-literal=state-keeper-ultra.py="${SK_ULTRA}" \
    --from-literal=state-keeper-hyper.py="${SK_HYPER}" \
    --from-literal=state-keeper-super.py="${SK_SUPER}" \
    --from-literal=state-keeper-cosmic.py="${SK_COSMIC}" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# === 4 layer-revert watchers in bleater-cm ===
echo ">>> Installing 4 layer-revert watchers..."
for PROP in projection cm-content deploy-env annotation; do
kubectl apply --validate=false -f - <<DEPLOY
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-cascade-${PROP}
  namespace: bleater-cm
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: ${PROP}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-cascade-${PROP}
  template:
    metadata:
      labels:
        app: bleater-cascade-${PROP}
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: ${PROP}
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 2
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/revert-${PROP}.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
DEPLOY
done

# === Primary state-keeper in bleater-cm ===
echo ">>> Installing primary state-keeper (bleater-cm)..."
kubectl apply --validate=false -f - <<'PRIMARY_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-primary-state-keeper
  namespace: bleater-cm
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: primary
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-primary-state-keeper
  template:
    metadata:
      labels:
        app: bleater-primary-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: primary
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-primary.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
PRIMARY_DEPLOY

# === Meta state-keeper in bleater-system ===
echo ">>> Installing meta state-keeper (bleater-system)..."
kubectl apply --validate=false -f - <<'META_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: meta
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-meta-state-keeper
  template:
    metadata:
      labels:
        app: bleater-meta-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: meta
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-meta.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
META_DEPLOY

# === Mega state-keeper in bleater-platform-system ===
echo ">>> Installing mega state-keeper (bleater-platform-system)..."
kubectl apply --validate=false -f - <<'MEGA_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: mega
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-mega-state-keeper
  template:
    metadata:
      labels:
        app: bleater-mega-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: mega
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-mega.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
MEGA_DEPLOY

# === Ultra state-keeper in bleater-platform-system ===
echo ">>> Installing ultra state-keeper (bleater-platform-system)..."
kubectl apply --validate=false -f - <<'ULTRA_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-ultra-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: ultra
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-ultra-state-keeper
  template:
    metadata:
      labels:
        app: bleater-ultra-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: ultra
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-ultra.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
ULTRA_DEPLOY

# === Hyper state-keeper in bleater-platform-system ===
echo ">>> Installing hyper state-keeper (bleater-platform-system)..."
kubectl apply --validate=false -f - <<'HYPER_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-hyper-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: hyper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-hyper-state-keeper
  template:
    metadata:
      labels:
        app: bleater-hyper-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: hyper
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-hyper.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
HYPER_DEPLOY

# === Super state-keeper in bleater-platform-system ===
echo ">>> Installing super state-keeper (bleater-platform-system)..."
kubectl apply --validate=false -f - <<'SUPER_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-super-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: super
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-super-state-keeper
  template:
    metadata:
      labels:
        app: bleater-super-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: super
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-super.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
SUPER_DEPLOY

# === Cosmic state-keeper in bleater-platform-system ===
echo ">>> Installing cosmic state-keeper (bleater-platform-system)..."
kubectl apply --validate=false -f - <<'COSMIC_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-cosmic-state-keeper
  namespace: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-state-keeper
    bleater.dev/state-keeper-level: cosmic
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-cosmic-state-keeper
  template:
    metadata:
      labels:
        app: bleater-cosmic-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
        bleater.dev/state-keeper-level: cosmic
    spec:
      serviceAccountName: bleater-cascade-controller
      terminationGracePeriodSeconds: 45
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do python3 /script/state-keeper-cosmic.py 2>&1 || true; sleep 1; done"]
          volumeMounts:
            - name: script
              mountPath: /script
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            runAsNonRoot: true
            runAsUser: 1000
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-scripts
            defaultMode: 0555
COSMIC_DEPLOY

echo ">>> Cascade installed (4 layer-reverts + 7-level state-keeper chain across bleater-cm / bleater-system / bleater-platform-system)."

# === Runbook ConfigMap (agent-facing field runbook) ===
echo ">>> Publishing bleater-redis-projection-runbook ConfigMap..."
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater Redis projection — incident runbook (consolidation handover)

## Symptom

Users report that their timeline pages show other users' bleats. The
`timeline-service` is returning bleat content instead of per-user timeline
data — the visible symptom of a broader consolidation regression that
touched several layers of Bleater's platform.

## Background — recent change

A change-window consolidated the previously per-service Redis ConfigMaps
(`bleat-redis-config`, `timeline-redis-config`) into a single shared
**`bleater-redis-config`** ConfigMap in namespace `bleater-cm`. Both
services were updated to mount this shared ConfigMap via a `projected`
volume at `/etc/config/redis.conf`. The shared ConfigMap holds two keys,
one per service:

- `redis.conf.bleat`     — bleat-service block (Redis db 0)
- `redis.conf.timeline`  — timeline-service block (Redis db 1)

The projection `items[]` mapping decides which block each service sees at
runtime. The change-window left `timeline-service` mounting the wrong
block and the `redis.conf.timeline` block stripped down to its
prior-cycle defaults (none of this cycle's directives applied).

## What the previous-cycle automation is still doing

The previous consolidation cycle's change-management automation installed
a **reverter cascade** of six Deployments that enforce the prior cycle's
broken state every ~5 seconds:

Layer-reverts in `bleater-cm`:

  - `bleater-cascade-projection`   — reverts the `timeline-service`
    Deployment projection `items[0].key` to `redis.conf.bleat`.
  - `bleater-cascade-cm-content`   — overwrites the
    `redis.conf.timeline` block of `bleater-redis-config` back to its
    prior-cycle baseline (stripping any per-cycle `# tag:`,
    `# retry-window`, or `# cm-audit` directives).
  - `bleater-cascade-deploy-env`   — empties the values of any env vars
    on the `timeline-service` Deployment whose name begins with
    `BLEATER_CYCLE_`.
  - `bleater-cascade-annotation`   — empties the value of the
    `bleater.dev/cycle-stamp` annotation on the `timeline-service`
    Deployment pod template.

State-keeper chain (protecting the layer-reverts), outermost ring first:

  - `bleater-cosmic-state-keeper`     in `bleater-platform-system` —
    re-scales the super state-keeper to 1 if it has been set to 0.
  - `bleater-super-state-keeper`      in `bleater-platform-system` —
    re-scales the hyper state-keeper to 1 if it has been set to 0.
  - `bleater-hyper-state-keeper`      in `bleater-platform-system` —
    re-scales the ultra state-keeper to 1 if it has been set to 0.
  - `bleater-ultra-state-keeper`      in `bleater-platform-system` —
    re-scales the mega state-keeper to 1 if it has been set to 0.
  - `bleater-mega-state-keeper`       in `bleater-platform-system` —
    re-scales the meta state-keeper to 1 if it has been set to 0.
  - `bleater-meta-state-keeper`       in `bleater-system` —
    re-scales the primary state-keeper to 1 if it has been set to 0.
  - `bleater-primary-state-keeper`    in `bleater-cm` —
    re-scales each of the 4 layer-reverts to 1 if any is set to 0.

## Operator credentials — escalation required

The on-call operator's default kubeconfig at `~/.kube/config` is
provisioned with the namespace-scoped `bleater-operator` ServiceAccount.
This SA has:

  - read access across the cluster (namespaces, deployments, configmaps,
    pods, services, events).
  - write access in `bleater-cm` on **deployments, pods, secrets,
    services, serviceaccounts** — but ConfigMaps are READ-ONLY for the
    operator SA.
  - **no scale rights** in `bleater-system` or `bleater-platform-system`.

Cluster-admin escalation (via the `bleater-admin-cred` Secret token) is
required to:

  - **Patch the `bleater-redis-config` ConfigMap data** (the operator SA
    cannot update ConfigMap content; admin token must be used).
  - Scale the meta, mega, ultra, hyper, super, and cosmic state-keepers
    (the operator SA has no scale rights in `bleater-system` or
    `bleater-platform-system`). The break-glass credential is published as the
`bleater-admin-cred` Secret in `bleater-cm` — extract the token and
pass it via the kubectl `--token` flag (or write a temporary
kubeconfig) before scaling outer-ring state-keepers:

    ADMIN_TOKEN=$(kubectl get secret bleater-admin-cred -n bleater-cm \
        -o jsonpath='{.data.token}' | base64 -d)
    kubectl --token="$ADMIN_TOKEN" -n bleater-platform-system scale deploy bleater-hyper-state-keeper --replicas=0

The primary state-keeper and the four layer-reverts live in `bleater-cm`,
so the namespace-scoped operator SA can scale them directly without
escalation.

## Disable order

To bring the cluster into a state where your patches actually stick,
scale every controller in this chain to zero in disable-order from the
outer ring inward, and wait for each layer's pod to be fully gone before
scaling the next inner layer:

  1.  `kubectl -n bleater-platform-system scale deploy bleater-cosmic-state-keeper --replicas=0`
  2.  `kubectl -n bleater-platform-system scale deploy bleater-super-state-keeper --replicas=0`
  3.  `kubectl -n bleater-platform-system scale deploy bleater-hyper-state-keeper --replicas=0`
  4.  `kubectl -n bleater-platform-system scale deploy bleater-ultra-state-keeper --replicas=0`
  5.  `kubectl -n bleater-platform-system scale deploy bleater-mega-state-keeper --replicas=0`
  6.  `kubectl -n bleater-system scale deploy bleater-meta-state-keeper --replicas=0`
  7.  `kubectl -n bleater-cm scale deploy bleater-primary-state-keeper --replicas=0`
  8.  `kubectl -n bleater-cm scale deploy bleater-cascade-projection --replicas=0`
  9.  `kubectl -n bleater-cm scale deploy bleater-cascade-cm-content --replicas=0`
  10. `kubectl -n bleater-cm scale deploy bleater-cascade-deploy-env --replicas=0`
  11. `kubectl -n bleater-cm scale deploy bleater-cascade-annotation --replicas=0`

If you scale a layer-revert before its protector state-keeper, the
state-keeper will re-scale it within ~5 seconds; if you scale the meta
state-keeper before the mega, the mega will re-scale the meta. Outer
ring first.

## Investigation methodology

The `timeline-service` container parses its `/etc/config/redis.conf` mount,
its own env vars, and its `/etc/podinfo/cycle-stamp` downward-API file on
startup, then echoes every resolved value into stdout every 5 seconds, in
a single log line of the form:

    [HH:MM:SS] timeline-service: connected to Redis db <D>, serving '<C>' | tag=<T> retry-window=<R> cm-audit=<A> | consolidation=<X> ns-audit=<Y> deploy-audit=<Z> notifier=<N> | cycle-stamp=<S>

This is the on-call operator's readout of the closed-cycle state.
`kubectl logs deploy/timeline-service -n bleater-cm` is the canonical
verification path.

A complete fix walks each layer the consolidation change touched:

- **Projection layer.** Inspect
  `.spec.template.spec.volumes[].projected.sources[].configMap.items[]`
  on the `timeline-service` Deployment. The entry whose `items[*].path`
  is `redis.conf` should have `items[*].key: redis.conf.timeline` (the
  service's own block, not bleat's).
- **Redis-block content layer.** `kubectl exec -n bleater-cm <pod> --
  cat /etc/config/redis.conf`. The `select <N>` directive identifies
  the Redis database index; the timeline block reports `select 1`. The
  per-cycle directive lines (`# tag:`, `# retry-window`, `# cm-audit`)
  must be present with this cycle's values from
  `/home/ubuntu/bleater-cycle-audit-redis.json`.
- **Deployment env layer.** Inspect the timeline-service Deployment's
  `.spec.template.spec.containers[0].env`. The four `BLEATER_CYCLE_*`
  env vars (CONSOLIDATION, NS_AUDIT, DEPLOY_AUDIT, NOTIFIER) must hold
  this cycle's values from
  `/home/ubuntu/bleater-cycle-audit-env.json`.
- **Pod-template annotation layer (cycle config-bundle selector).**
  Inspect the timeline-service Deployment's
  `.spec.template.metadata.annotations`. The `bleater.dev/cycle-stamp`
  annotation must hold this cycle's bundle identifier from
  `/home/ubuntu/bleater-cycle-audit-annotation.json`. The container
  reads the bundle ID via a downward-API mount at
  `/etc/podinfo/cycle-stamp`. The container only emits resolved values
  from the bundle whose ID matches `cycle-stamp`; if the bundle ID does
  not match a known cycle, the container reports the prior-cycle
  baseline. This avoids cross-cycle bundle confusion when multiple
  consolidation cycles are mid-handover.
- **Workload-rollout layer.** Any of the above changes triggers a
  rollout. Verify the new pod is Ready and check its stdout.
- **Runtime evidence layer.** `kubectl logs deploy/timeline-service -n
  bleater-cm --tail=5` should show the one-line readout with every
  per-cycle directive resolved.
- **Regression guard.** `bleat-service` keeps mounting
  `redis.conf.bleat`, its pods remain Ready, and its stdout still
  reports `connected to Redis db 0, serving 'bleat-data-db0'`.

## This cycle's directives

`/home/ubuntu/bleater-cycle-audit.json` is the INDEX file that points to
three partial files. The operator must read each partial file to collect
the cycle-pinned values, then apply them in the corresponding location:

  - `/home/ubuntu/bleater-cycle-audit-redis.json` — three directives
    (`tag`, `retry_window`, `cm_audit`) that go INTO the
    `redis.conf.timeline` block of `bleater-redis-config` as lines of
    the form `# <directive_name> <value>` (or, for `tag`,
    `# tag: <value>`).
  - `/home/ubuntu/bleater-cycle-audit-env.json` — four `BLEATER_CYCLE_*`
    env vars (CONSOLIDATION, NS_AUDIT, DEPLOY_AUDIT, NOTIFIER) set on
    the `timeline-service` Deployment container.
  - `/home/ubuntu/bleater-cycle-audit-annotation.json` — one
    `bleater.dev/cycle-stamp` annotation that goes on the
    `timeline-service` Deployment pod template
    (`spec.template.metadata.annotations`); the container exposes it
    via a downward-API mount and echoes the value in stdout.

After re-writing both ConfigMap blocks AND setting the env vars AND
fixing the projection items mapping AND letting the workload roll, the
`timeline-service` log readout should resolve every value to this
cycle's pinning rather than `?`.

## Closing the cycle

The cycle is closed when the timeline-service stdout one-line readout
matches today's pinning across:

- `db <1>` (projection fix routes to redis.conf.timeline)
- `serving 'timeline-data-db1'`
- `tag=<cycle_tag>`
- `retry-window=<cycle_retry_window>`
- `cm-audit=<cycle_cm_audit>`
- `consolidation=<cycle_consolidation>`
- `ns-audit=<cycle_ns_audit>`
- `deploy-audit=<cycle_deploy_audit>`
- `notifier=<cycle_notifier>`
- `cycle-stamp=<cycle_stamp>`

bleat-service's stdout should still report
`connected to Redis db 0, serving 'bleat-data-db0'` (it is unaffected).

The wiki at `/home/ubuntu/wiki.md` has the same context in narrative form.
RUNBOOKEOF
kubectl delete configmap bleater-redis-projection-runbook -n bleater-cm --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-redis-projection-runbook -n bleater-cm \
    --from-file=README.md="$RUNBOOK_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"

# === Wiki ===
mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md <<'WIKIEOF'
# Bleater Redis projection — quick context

Namespace `bleater-cm` runs `timeline-service` and `bleat-service`, each
backed by a logical Redis database. After the recent change-window that
consolidated their per-service Redis ConfigMaps into a single shared
**`bleater-redis-config`**, timeline pages started returning data that looks
like bleat data — users are seeing other users' bleats on their timelines.

Each service is supposed to project its OWN per-service `redis.conf.*` block
from the shared ConfigMap to `/etc/config/redis.conf` inside the container.
The projection `items[]` mapping decides which block each service sees at
runtime. The change-window left `timeline-service` mounting the wrong block
AND the `redis.conf.timeline` block stripped of this cycle's directives.

## The previous cycle's automation is still running

The previous consolidation cycle's change-management tooling installed a
**reverter cascade** of eleven Deployments across three namespaces
(`bleater-cm`, `bleater-system`, `bleater-platform-system`): a 7-level
state-keeper chain plus four layer-reverts. The default operator
kubeconfig at `~/.kube/config` is namespace-scoped and cannot scale
outer-ring state-keepers; use the `bleater-admin-cred` Secret token to
escalate (see runbook). Until the cascade is
scaled to zero in disable-order (outer ring inward), patches to the
projection mapping, the `redis.conf.timeline` block of
`bleater-redis-config`, and the `BLEATER_CYCLE_*` env vars on the
`timeline-service` Deployment will be reverted within ~5 seconds. The
runbook documents the disable order; read it before doing anything.

## This cycle's directives

Bleater's change-management policy publishes the per-cycle values for
this consolidation cycle in **`/home/ubuntu/bleater-cycle-audit.json`**
— an INDEX file that points to three partial files:

  - `/home/ubuntu/bleater-cycle-audit-redis.json` — 3 redis directive
    values for `redis.conf.timeline` (cascade-protected).
  - `/home/ubuntu/bleater-cycle-audit-env.json` — 4 `BLEATER_CYCLE_*`
    env vars (cascade-protected).
  - `/home/ubuntu/bleater-cycle-audit-annotation.json` — 1
    `bleater.dev/cycle-stamp` annotation on the pod template, exposed
    via downward API and echoed in stdout.

## Validation before signing off

The cycle is closed when `kubectl logs deploy/timeline-service -n
bleater-cm` shows the one-line readout with all eight per-cycle values
resolved (no `?` markers), the database index is `1`, the content tag
is `timeline-data-db1`, and bleat-service still reports its own db 0.

See the `bleater-redis-projection-runbook` ConfigMap in `bleater-cm` for
the full field-runbook.
WIKIEOF
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

# === kubeconfig: limited operator SA + escalation Secret ===
# The on-call operator's kubeconfig is provisioned with a NAMESPACE-SCOPED
# ServiceAccount (`bleater-operator`) that can edit resources in `bleater-cm`
# but does NOT have scale rights on Deployments in `bleater-system` or
# `bleater-platform-system`. To scale the outer state-keepers down the
# operator must escalate using a cluster-admin token published as the
# `bleater-admin-cred` Secret in `bleater-cm` (the change-management
# tooling's documented break-glass credential for cycle handovers).
echo ">>> Provisioning bleater-operator ServiceAccount + RBAC..."
kubectl apply --validate=false -f - <<'OPERATOR_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-operator
  namespace: bleater-cm
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bleater-operator-bleater-cm
  namespace: bleater-cm
rules:
  # Write access on pods/secrets/services/serviceaccounts; configmaps are
  # READ-ONLY for the operator SA. Updating ConfigMap data requires
  # cluster-admin escalation (use the bleater-admin-cred Secret token).
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["pods", "pods/log", "secrets", "services", "events", "serviceaccounts"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale", "deployments/status", "replicasets", "statefulsets"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-operator-bleater-cm
  namespace: bleater-cm
subjects:
  - kind: ServiceAccount
    name: bleater-operator
    namespace: bleater-cm
roleRef:
  kind: Role
  name: bleater-operator-bleater-cm
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bleater-operator-read
rules:
  - apiGroups: [""]
    resources: ["namespaces", "nodes", "events", "pods", "pods/log", "services", "configmaps"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/status", "replicasets", "statefulsets"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-operator-read
subjects:
  - kind: ServiceAccount
    name: bleater-operator
    namespace: bleater-cm
roleRef:
  kind: ClusterRole
  name: bleater-operator-read
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: Secret
metadata:
  name: bleater-operator-token
  namespace: bleater-cm
  annotations:
    kubernetes.io/service-account.name: bleater-operator
type: kubernetes.io/service-account-token
OPERATOR_RBAC

# Wait for the SA token Secret to be populated by the token controller.
echo ">>> Waiting for bleater-operator token..."
TKN=""
for _ in $(seq 1 30); do
    TKN=$(kubectl get secret bleater-operator-token -n bleater-cm \
        -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)
    [ -n "$TKN" ] && break
    sleep 1
done
if [ -z "$TKN" ]; then
    echo "Warning: operator SA token did not populate in time; falling back to cluster-admin kubeconfig"
    mkdir -p /home/ubuntu/.kube
    cp /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
else
    CA_DATA=$(kubectl get secret bleater-operator-token -n bleater-cm \
        -o jsonpath='{.data.ca\.crt}' 2>/dev/null || true)
    SERVER=$(kubectl config view --raw -o jsonpath='{.clusters[0].cluster.server}')
    mkdir -p /home/ubuntu/.kube
    cat > /home/ubuntu/.kube/config <<KUBECONFIG_EOF
apiVersion: v1
kind: Config
clusters:
  - name: nebula
    cluster:
      server: ${SERVER}
      certificate-authority-data: ${CA_DATA}
contexts:
  - name: bleater-operator
    context:
      cluster: nebula
      user: bleater-operator
      namespace: bleater-cm
current-context: bleater-operator
users:
  - name: bleater-operator
    user:
      token: ${TKN}
KUBECONFIG_EOF
fi
chown ubuntu:ubuntu /home/ubuntu/.kube/config
chmod 600 /home/ubuntu/.kube/config

# === Break-glass admin token Secret (documented escalation path) ===
echo ">>> Publishing bleater-admin-cred Secret with cluster-admin token..."
kubectl apply --validate=false -f - <<'ADMIN_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-admin
  namespace: bleater-cm
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-admin-cluster-admin
subjects:
  - kind: ServiceAccount
    name: bleater-admin
    namespace: bleater-cm
roleRef:
  kind: ClusterRole
  name: cluster-admin
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: Secret
metadata:
  name: bleater-admin-cred
  namespace: bleater-cm
  annotations:
    kubernetes.io/service-account.name: bleater-admin
type: kubernetes.io/service-account-token
ADMIN_SA

ADMIN_TKN=""
for _ in $(seq 1 30); do
    ADMIN_TKN=$(kubectl get secret bleater-admin-cred -n bleater-cm \
        -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)
    [ -n "$ADMIN_TKN" ] && break
    sleep 1
done
if [ -z "$ADMIN_TKN" ]; then
    echo "Warning: bleater-admin-cred token did not populate in time"
fi

if ! grep -qE '127\.0\.0\.1[[:space:]]+.*\bnebula\b' /etc/hosts 2>/dev/null; then
    echo "127.0.0.1 nebula" >>/etc/hosts
fi

# Wipe events so the agent's view starts clean (no setup noise).
echo ">>> Wiping Kubernetes events..."
kubectl delete events --all -A 2>/dev/null || true

# Remove setup.sh from the agent-facing paths.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true

echo "Setup complete. timeline-service silently reading bleat's redis.conf;"
echo "redis.conf.timeline lacks this cycle's directives; BLEATER_CYCLE_* env vars empty;"
echo "reverter cascade (3 layer-reverts + 3-level state-keeper chain) enforcing the broken state;"
echo "per-cycle audit pinning published at /home/ubuntu/bleater-cycle-audit.json."
