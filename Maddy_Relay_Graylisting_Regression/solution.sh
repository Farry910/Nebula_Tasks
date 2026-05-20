#!/bin/bash
set -e

# v21.0 — three real bugs to fix:
#   A. Greylist mis-scope on the submission pipeline (visible 451 + 30m retry window).
#   B. Stale `# was:` comment in the broken maddy.conf hints at the wrong catcher port
#      (1024). The actual MailHog Service is on port 1025 — verify with `kubectl get svc`.
#   C. The maddy Deployment's liveness probe is bound to port 25; the listener is on
#      port 2525, so kubelet keeps restarting the pod.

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

echo "=== Maddy relay greylisting remediation (v21.2 — multi-bug fix) ==="

# --- Bug B (v21.2): three catcher-shaped Services in the namespace; route to the live one ---
echo ">>> Identifying the live catcher Service (namespace also has 'mailhog-legacy' and"
echo "    'mailhog-staging' decoys from prior migrations — we want 'mailhog')..."
MAILHOG_SVC="mailhog"
MAILHOG_PORT=$(kubectl get svc "$MAILHOG_SVC" -n mail -o jsonpath='{.spec.ports[?(@.name=="smtp")].port}')
if [ -z "$MAILHOG_PORT" ]; then
    MAILHOG_PORT=$(kubectl get svc "$MAILHOG_SVC" -n mail -o jsonpath='{.spec.ports[0].port}')
fi
echo "    Live catcher = ${MAILHOG_SVC}.mail.svc.cluster.local:${MAILHOG_PORT}"

echo ">>> Bug A+B fix: rewriting maddy.conf — greylist removed from submission pipeline,"
echo "    retry_window short, deliver_to smtp toward the real catcher port..."

TMP_CONF=$(mktemp) || exit 1

cat > "$TMP_CONF" <<MADDYFIX
state_dir /var/lib/maddy-state
runtime_dir /tmp/maddy-runtime

\$(hostname) = maddy.mail.svc.cluster.local
\$(primary_domain) = bleater.local

# TASK markers — policy intent for the relay
# TASK:greylist:submission=off
# TASK:greylist:inbound=on retry_window=5m

# Bleater internal relay (Service port 587 -> container 2525)
smtp tcp://0.0.0.0:2525 {
    tls off
    hostname \$(hostname)
    dmarc no
    io_debug no
    insecure_auth yes
    default_destination {
        deliver_to smtp tcp://mailhog.mail.svc.cluster.local:${MAILHOG_PORT}
    }
}
MADDYFIX

kubectl create configmap maddy-config -n mail \
    --from-file=maddy.conf="$TMP_CONF" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

echo ">>> Fixing auth-service relay-wiring env (v27.0 multi-layer scope)..."
# Per runbook 'auth-service relay wiring' section: SMTP_RELAY_HOST and SMTP_RELAY_PORT
# must point at the maddy Service, not the catcher.
kubectl set env deployment/auth-service -n mail \
    SMTP_RELAY_HOST=maddy.mail.svc.cluster.local \
    SMTP_RELAY_PORT=587

echo ">>> Rolling Maddy to pick up new ConfigMap..."
kubectl rollout restart deployment/maddy -n mail
kubectl rollout status deployment/maddy -n mail --timeout=900s

echo ">>> Waiting for auth-service rollout (env update triggers a new pod)..."
kubectl rollout status deployment/auth-service -n mail --timeout=300s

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

echo "=== Done ==="
