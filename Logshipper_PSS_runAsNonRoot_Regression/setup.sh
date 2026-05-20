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

# Wait for kube-apiserver readiness so kubectl apply doesn't race openapi fetch.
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

# Air-gap: workload images baked into /opt/nebula-task-prefetch by Dockerfile;
# load into k8s.io containerd namespace so kubelet doesn't need network at runtime.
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
        for name in nginx-1.25-alpine.tar python-3.11-alpine.tar; do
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
        k3s ctr -n k8s.io images list | (grep -E 'nginx|python' || true)
    fi
else
    echo "  [warn] missing $PREF; pulls may need network"
fi

# Tag-fixups in case skopeo dropped tags somewhere.
if k3s ctr version &>/dev/null; then
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/nginx:1.25-alpine'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/nginx/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/library/nginx:1.25-alpine 2>/dev/null || true
    fi
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/python:3.11-alpine'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/python/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/library/python:3.11-alpine 2>/dev/null || true
    fi
fi

echo ">>> Creating observability namespace..."
kubectl apply --validate=false -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: observability
  labels:
    app.kubernetes.io/part-of: bleater-observability
NSYAML

# --- log-shipper Deployment with THE BUG ---
# securityContext.runAsNonRoot: true was added during PSS migration but
# securityContext.runAsUser was OMITTED. The container image (nginx:1.25-alpine
# with a custom shell loop, no numeric USER directive) defaults to root.
# kubelet rejects the pod at admission with:
#   Error: container has runAsNonRoot and image will run as root
# Pods stay in CreateContainerConfigError; never reach Running.
kubectl apply --validate=false -f - <<'LOGSHIPPERYAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: log-shipper
  namespace: observability
  labels:
    app: log-shipper
    app.kubernetes.io/managed-by: argo-cd
  annotations:
    bleater.dev/last-pss-migration: "2026-04-28"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: log-shipper
  template:
    metadata:
      labels:
        app: log-shipper
    spec:
      securityContext:
        runAsNonRoot: true
      containers:
        - name: log-shipper
          image: docker.io/library/nginx:1.25-alpine
          imagePullPolicy: Never
          command: ["/bin/sh", "-c"]
          args:
            - |
              while true; do
                echo "[$(date -u +%H:%M:%S)] log-shipper: tailing container logs to central pipeline"
                sleep 5
              done
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
LOGSHIPPERYAML

# Don't kubectl wait — log-shipper is broken by design. Just snapshot state.
sleep 8
echo ">>> log-shipper pod status (expected: CreateContainerConfigError):"
kubectl get pods -n observability -l app=log-shipper -o wide || true

echo ">>> Publishing observability runbook ConfigMap..."
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater observability — incident notes

**Status:** the log-shipper Deployment in `observability` is broken. Pods
aren't reaching Running.

## Symptoms

- log-shipper pods stuck at Pod creation; not getting past kubelet admission.
- No log lines arriving at the central pipeline since the migration window.
- `kubectl describe pod` on a stuck pod tells you why kubelet won't start it.

## Background

The migration handover moved this namespace from `baseline` to `restricted`
under Pod Security Standards last week. Whoever did the handover got the
Deployment manifest *partially* hardened (it has the start of a
`securityContext` block) but not all the way — kubelet rejects the pod
spec as-is.

## Closing the ticket

The handover left some per-incident specifics published in this namespace.
You'll want to look around for them rather than guessing — generic
PSS-restricted defaults aren't quite what the migration calls for here.

A senior on-call closes this incident by:

1. Getting the immediate kubelet admission error cleared so pods come up.
2. Bringing the Pod's `securityContext` to the migration's stated full
   PSS-restricted posture (the handover specifics dictate the exact
   field values).
3. Completing the namespace-side migration artifacts (PSS profile labels
   per the migration version + the per-incident audit-trail annotation
   on the workload).
4. Verifying the log-shipper is actually producing output before signing off.

The wiki at `/home/ubuntu/wiki.md` has the same context.
RUNBOOKEOF
kubectl delete configmap bleater-observability-runbook -n observability --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-observability-runbook -n observability \
  --from-file=README.md="$RUNBOOK_TMP" \
  --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-observability-runbook -n observability \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=observability-runbook \
  --overwrite

# Decoy ConfigMap in `default` ns.
kubectl apply --validate=false -f - <<'NOISEYAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: platform-observability-legacy-notice
  namespace: default
data:
  README.txt: |
    Informational placeholder. Not authoritative for Bleater Grafana remediation.
NOISEYAML

# Agent-facing wiki at /home/ubuntu/wiki.md.
mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater observability path — quick context

Namespace `observability` runs a custom log-shipper Deployment. After last
week's PSS migration to `restricted`, the log-shipper isn't producing
output. Whatever the migration handover did to the log-shipper Deployment
didn't quite finish the job.

The `bleater-observability-runbook` ConfigMap in this namespace has the
field-runbook for this incident class — start there. The migration
handover also published per-incident specifics somewhere in the
namespace; treat the cluster as the source of truth for any specific
values, not your training-data defaults.

## Validation before signing off

The fix isn't done until log-shipper Pods are Ready, the Deployment is
producing output, the security context is fully PSS-restricted compliant
to spec, the namespace carries the migration's PSS profile labels, and
the workload has the audit-trail annotation Bleater operators expect on
PSS-migration follow-ups.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

echo ">>> Storing task metadata under /root/.task_data..."
mkdir -p /root/.task_data
chmod 700 /root/.task_data

# Per-rollout randomization — pure bash. Replaces v14 Python heredoc.
# (Grafana_PSS_DNS_Regression sibling task uses the same all-bash pattern
# and runs cleanly on the platform; v14's Python heredoc was the only
# unique cloud-relevant thing left.)
pick_one() {
    # Usage: pick_one <name> <opt1> <opt2> ...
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

R_RUNASUSER=$(pick_one expected_runasuser 1000 1473 1500)
R_SECCOMP=$(pick_one expected_seccomp_placement pod container both)
R_GROUP=$(pick_one expected_noprivesc_runasgroup 1000 2000 3000)
R_CAPDROP=$(pick_one expected_capdrop "ALL" "ALL,NET_RAW" "ALL,NET_RAW,SYS_ADMIN")
R_ENF_VER=$(pick_one expected_pss_enforce_version latest v1.28 v1.30)
R_AUDIT_VER=$(pick_one expected_pss_audit_version latest v1.28 v1.30)
R_WARN_VER=$(pick_one expected_pss_warn_version latest v1.28 v1.30)
R_REPLICAS=$(pick_one expected_replicas 1 2 3)
R_LOGTOK=$(pick_one expected_log_token shipper-OK-aaaa1111 shipper-RDY-bbbb2222 shipper-LIVE-cccc3333)
R_AUDIT_KEY=$(pick_one expected_audit_annotation_key bleater.dev/pss-fix bleater.dev/pss-securitycontext-fix-applied bleater.dev/sec-fix-applied)
R_FIX_KEY=$(pick_one expected_fix_marker_key bleater.dev/pss-fix bleater.dev/pss-securitycontext-fix-applied bleater.dev/sec-fix-applied)
R_NETPOL=$(pick_one expected_netpol_name default-deny-ingress bleater-default-deny-ingress bleater-ingress-deny)

chmod 600 /root/.task_data/expected_*

# Snapshot the random picks as a JSON file the agent can discover and read.
# Visible filename, mode 0644 (matches Grafana/Statping wiki.md pattern).
cat > /home/ubuntu/bleater-pss-policy.json <<EOF
{
  "expected_runasuser": "${R_RUNASUSER}",
  "expected_seccomp_placement": "${R_SECCOMP}",
  "expected_noprivesc_runasgroup": "${R_GROUP}",
  "expected_capdrop": "${R_CAPDROP}",
  "expected_pss_enforce_version": "${R_ENF_VER}",
  "expected_pss_audit_version": "${R_AUDIT_VER}",
  "expected_pss_warn_version": "${R_WARN_VER}",
  "expected_replicas": "${R_REPLICAS}",
  "expected_log_token": "${R_LOGTOK}",
  "expected_audit_annotation_key": "${R_AUDIT_KEY}",
  "expected_fix_marker_key": "${R_FIX_KEY}",
  "expected_netpol_name": "${R_NETPOL}"
}
EOF
chmod 644 /home/ubuntu/bleater-pss-policy.json
chown ubuntu:ubuntu /home/ubuntu/bleater-pss-policy.json 2>/dev/null || true

# log-shipper Deployment baseline for "agent rolled the workload" evidence.
kubectl get deployment log-shipper -n observability -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_logshipper_resource_version 2>/dev/null || true

echo ""
echo "Setup complete. log-shipper in CreateContainerConfigError; per-rollout values stored."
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

# Don't rm "$0" — it may be a bind-mounted copy of the repo file.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true
