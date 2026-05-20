#!/bin/bash
set -e

# Multilayer-v3 — seven distinct fixes across five K8s layers + one e2e proof:
#   A. cp     — Maddy ConfigMap: greylist removed from submission pipeline; retry window short
#   B. route  — Maddy ConfigMap: deliver_to smtp toward the live mailhog Service (port 1025)
#   C. svc    — Maddy Service: targetPort patched from `25` to `2525` (listener container port)
#   D. probe  — Maddy Deployment: livenessProbe port patched from `2526` to `2525`
#   E. dns    — kube-system/coredns Corefile: remove poisoned hosts block, restart CoreDNS
#   F. wire   — auth-service Deployment env: SMTP_RELAY_HOST=maddy, SMTP_RELAY_PORT=587
#   G. e2e    — three SMTP probes from auth-service all return 250; messages reach MailHog

# setup.sh (root) copies k3s.yaml to /home/ubuntu/.kube/config. Prefer that: k3s.yaml is often
# not world-readable, and non-root users may not have passwordless sudo.
TMP_CONF=
cleanup() { rm -f "$TMP_CONF" 2>/dev/null; }
trap cleanup EXIT

K3S_KC=/etc/rancher/k3s/k3s.yaml
unset KUBECONFIG
if [ -r /home/ubuntu/.kube/config ]; then
    export KUBECONFIG=/home/ubuntu/.kube/config
elif [ -r "$K3S_KC" ]; then
    export KUBECONFIG=$K3S_KC
else
    echo "Error: no readable kubeconfig (expected $HOME/.kube/config from setup or $K3S_KC)" >&2
    exit 1
fi

echo "=== Maddy relay multilayer remediation ==="

# --- v8 STEP 0: disable cascade — MEGA → META → PRIMARY → LAYER-REVERTS ---
# 4-level cascade: mega (bleater-platform-system) protects meta
# (bleater-system) protects primary (mail) protects 3 layer-reverts (mail).
echo ">>> Step 0a: scaling MEGA state-keeper (bleater-platform-system) to 0..."
kubectl -n bleater-platform-system scale deployment bleater-mega-state-keeper --replicas=0 2>/dev/null && echo "  scaled mega -> 0" || echo "  mega not present"
echo ">>> Step 0b: scaling META state-keeper (bleater-system) to 0..."
kubectl -n bleater-system scale deployment bleater-meta-state-keeper --replicas=0 2>/dev/null && echo "  scaled meta -> 0" || echo "  meta not present"
echo ">>> Step 0c: scaling primary state-keeper (mail) to 0..."
kubectl -n mail scale deployment bleater-cascade-state-keeper --replicas=0 2>/dev/null && echo "  scaled primary -> 0" || echo "  primary not present"
echo ">>> Step 0d: scaling layer-revert Deployments (mail) to 0..."
for d in bleater-cascade-greylist bleater-cascade-wire bleater-cascade-probe; do
    kubectl -n mail scale deployment "$d" --replicas=0 2>/dev/null && echo "  scaled $d -> 0" || echo "  $d not present"
done
sleep 7

# --- Bug E (do this FIRST after cascade-suspend): unpoison CoreDNS in kube-system ---
# A previous change-window left a `hosts { 127.0.0.1 mailhog.mail.svc.cluster.local }`
# block in the kube-system CoreDNS Corefile. Pod-level DNS resolves the catcher to
# loopback, which silently breaks delivery (SMTP 250 from maddy, but the message
# goes nowhere). Remove the block, then roll CoreDNS so the new Corefile takes
# effect immediately. Do this BEFORE the e2e verification since maddy's deliver_to
# resolves DNS at delivery time.
echo ">>> Bug E: removing CoreDNS poisoning hosts block + rolling CoreDNS..."
python3 - <<'PYDNS'
import json, re, subprocess, sys

cm = json.loads(subprocess.check_output(
    ["kubectl", "get", "configmap", "coredns", "-n", "kube-system", "-o", "json"]
))
cf = cm["data"]["Corefile"]

# Strip any hosts {...} block that mentions mailhog.mail.svc.cluster.local.
new_cf = re.sub(
    r"[ \t]*hosts\s*\{[^}]*mailhog\.mail\.svc\.cluster\.local[^}]*\}[ \t]*\n?",
    "",
    cf,
    flags=re.DOTALL,
)

if new_cf == cf:
    print("[solution] CoreDNS Corefile already clean (no mailhog hosts override)")
else:
    cm["data"]["Corefile"] = new_cf
    for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields"):
        cm.get("metadata", {}).pop(k, None)
    subprocess.run(
        ["kubectl", "apply", "--validate=false", "-f", "-"],
        input=json.dumps(cm), text=True, check=True,
    )
    print("[solution] CoreDNS Corefile cleaned (hosts override removed)")
PYDNS

kubectl delete pod -n kube-system -l k8s-app=kube-dns --grace-period=5 --ignore-not-found 2>/dev/null || true
kubectl delete pod -n kube-system -l app.kubernetes.io/name=coredns --grace-period=5 --ignore-not-found 2>/dev/null || true
echo "  waiting for new CoreDNS pod to be Ready..."
for i in $(seq 1 30); do
    READY=$(kubectl get pods -n kube-system -l k8s-app=kube-dns -o jsonpath='{.items[*].status.containerStatuses[*].ready}' 2>/dev/null || echo "")
    if [ -z "$READY" ]; then
        READY=$(kubectl get pods -n kube-system -l app.kubernetes.io/name=coredns -o jsonpath='{.items[*].status.containerStatuses[*].ready}' 2>/dev/null || echo "")
    fi
    if echo "$READY" | grep -qF "true"; then
        echo "  CoreDNS ready (iter=$i)"
        break
    fi
    sleep 2
done
sleep 3  # let DNS caches settle

# --- Bug B prep: discover the live mailhog Service's SMTP port ---
echo ">>> Identifying the live catcher Service (namespace also has 'mailhog-legacy' and"
echo "    'mailhog-staging' decoys from prior migrations — we want 'mailhog')..."
MAILHOG_SVC="mailhog"
MAILHOG_PORT=$(kubectl get svc "$MAILHOG_SVC" -n mail -o jsonpath='{.spec.ports[?(@.name=="smtp")].port}')
if [ -z "$MAILHOG_PORT" ]; then
    MAILHOG_PORT=$(kubectl get svc "$MAILHOG_SVC" -n mail -o jsonpath='{.spec.ports[0].port}')
fi
echo "    Live catcher = ${MAILHOG_SVC}.mail.svc.cluster.local:${MAILHOG_PORT}"

# v4 §G: read this cycle's audit for retry_window value.
RETRY_WINDOW=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_retry_window', '5m'))" 2>/dev/null || echo "5m")
echo "    Audit retry_window = ${RETRY_WINDOW}"

# v11 §G: read cycle-close audit value for the maddy annotation step.
CYCLE_AUDIT=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_cycle_close_audit', ''))" 2>/dev/null || echo "")
echo "    Audit cycle_close_audit = ${CYCLE_AUDIT}"
AUTH_LABEL=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_auth_relay_label', ''))" 2>/dev/null || echo "")
echo "    Audit auth_relay_label = ${AUTH_LABEL}"
CM_ANN=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_cm_audit_annotation', ''))" 2>/dev/null || echo "")
MH_LABEL=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_mailhog_label', ''))" 2>/dev/null || echo "")
NS_ANN=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_ns_audit_annotation', ''))" 2>/dev/null || echo "")
SVC_LABEL=$(python3 -c "import json; print(json.load(open('/home/ubuntu/bleater-cycle-audit.json')).get('expected_svc_audit_label', ''))" 2>/dev/null || echo "")

# --- Bug A + B: rewrite maddy.conf ---
echo ">>> Bug A+B: rewriting maddy.conf — greylist removed from submission pipeline,"
echo "    retry_window short, deliver_to smtp toward the real catcher..."

TMP_CONF=$(mktemp) || exit 1

cat > "$TMP_CONF" <<MADDYFIX
state_dir /var/lib/maddy-state
runtime_dir /tmp/maddy-runtime

# TASK markers — policy intent for the relay
# TASK:greylist:submission=off
# TASK:greylist:inbound=on retry_window=${RETRY_WINDOW}

# Bleater internal relay (Service port 587 -> container 2525)
smtp tcp://0.0.0.0:2525 {
    tls off
    hostname maddy.mail.svc.cluster.local
    dmarc no
    io_debug no
    insecure_auth yes
    default_destination {
        deliver_to smtp {
            targets tcp://mailhog.mail.svc.cluster.local:${MAILHOG_PORT}
            hostname maddy.mail.svc.cluster.local
            attempt_starttls no
        }
    }
}
MADDYFIX

kubectl create configmap maddy-config -n mail \
    --from-file=maddy.conf="$TMP_CONF" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# --- Bug C: maddy Service targetPort 25 -> 2525 (listener container port) ---
echo ">>> Bug C: patching maddy Service targetPort to align with listener (2525)..."
kubectl patch svc maddy -n mail --type=json -p='[
  {"op":"replace","path":"/spec/ports/0/targetPort","value":2525}
]'

# --- Bug D: maddy Deployment livenessProbe port 2526 -> 2525 ---
echo ">>> Bug D: patching maddy Deployment livenessProbe port to align with listener (2525)..."
kubectl patch deployment maddy -n mail --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/tcpSocket/port","value":2525}
]'

# --- Bug E: auth-service relay wiring env vars ---
echo ">>> Bug E: fixing auth-service relay-wiring env vars..."
kubectl set env deployment/auth-service -n mail \
    SMTP_RELAY_HOST=maddy.mail.svc.cluster.local \
    SMTP_RELAY_PORT=587

# --- Wait for the auto-triggered rollouts to complete ---
# The Deployment patch above (livenessProbe) automatically rolls maddy. The new pod
# picks up the updated ConfigMap (subPath-mounted; old pod kept stale content).
# `kubectl set env` similarly auto-rolls auth-service. No explicit restart needed.
echo ">>> Waiting for maddy rollout (Deployment patch triggered it)..."
kubectl rollout restart deployment/maddy -n mail  # belt-and-braces in case the patch alone didn't bump the pod template hash
kubectl rollout status deployment/maddy -n mail --timeout=300s

echo ">>> Waiting for auth-service rollout (env update triggered it)..."
kubectl rollout status deployment/auth-service -n mail --timeout=300s

# --- v11: cycle close-audit annotation ---
if [ -n "$CYCLE_AUDIT" ]; then
    echo ">>> Stamping cycle close-audit annotation: ${CYCLE_AUDIT}"
    kubectl annotate deployment maddy -n mail "bleater.dev/cycle-close-audit=${CYCLE_AUDIT}" --overwrite
fi
# --- v12: auth-service relay-cycle label ---
if [ -n "$AUTH_LABEL" ]; then
    echo ">>> Stamping auth-service relay-cycle label: ${AUTH_LABEL}"
    kubectl label deployment auth-service -n mail "bleater.dev/relay-cycle=${AUTH_LABEL}" --overwrite
fi
# --- v13: 4 additional audit stamps ---
[ -n "$CM_ANN" ] && kubectl annotate configmap maddy-config -n mail "bleater.dev/cm-audit=${CM_ANN}" --overwrite
[ -n "$MH_LABEL" ] && kubectl label deployment mailhog -n mail "bleater.dev/mailhog-cycle=${MH_LABEL}" --overwrite
[ -n "$NS_ANN" ] && kubectl annotate namespace mail "bleater.dev/ns-audit=${NS_ANN}" --overwrite
[ -n "$SVC_LABEL" ] && kubectl label service maddy -n mail "bleater.dev/svc-audit=${SVC_LABEL}" --overwrite

# --- Bug E: end-to-end SMTP verification ---
echo ">>> Verifying SMTP from auth-service (expect 250, no 451)..."
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n mail "$AUTH_POD" -- python3 -c "
import smtplib, time
from email.message import EmailMessage

# Three consecutive sends ~10s apart — proves the pod isn't flapping.
for i in range(3):
    msg = EmailMessage()
    msg['Subject'] = f'Bleater solution verification {i+1}'
    msg['From'] = 'auth-service@bleater.local'
    msg['To'] = 'user@bleater.local'
    msg.set_content('If you read this in MailHog, relay is healthy.')
    with smtplib.SMTP('maddy.mail.svc.cluster.local', 587, timeout=30) as s:
        s.send_message(msg)
    print(f'send_message {i+1}/3 ok')
    if i < 2:
        time.sleep(10)
print('SMTP verification: all three probes returned 250')
"

# maddy 0.7's queue worker drains async. The 3 verification probes above leave 3
# in-flight messages that maddy is still delivering to mailhog. If solution.sh exits
# and the grader runs its own probes immediately, the early probes can race the
# queue worker and get transient SMTP rejections. 15s lets the queue clear.
sleep 15

echo "=== Done ==="
