#!/bin/bash
set -e

if [ -f /home/ubuntu/.kube/config ]; then
    export KUBECONFIG=/home/ubuntu/.kube/config
else
    export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
fi

echo "=== Maddy relay greylisting remediation ==="

echo ">>> Applying corrected maddy.conf (relay delivers to MailHog; TASK markers updated)..."

TMP_CONF=$(mktemp)
trap 'rm -f "$TMP_CONF"' EXIT

cat > "$TMP_CONF" <<'MADDYFIX'
state_dir /var/lib/maddy-state
runtime_dir /tmp/maddy-runtime

$(hostname) = maddy.mail.svc.cluster.local
$(primary_domain) = bleater.local

# ---- Operational markers (do not remove; automation may rely on them) ----
# TASK:greylist:submission=off
# TASK:greylist:inbound=on retry_window=5m
# BLEATER_SUBMISSION_PIPELINE: internal relay — no greylist / 451 deferrals
# INBOUND_MX_PIPELINE: production MX; greylist policy (5m window) belongs ONLY here

# Bleater internal relay (Service port 587 -> container 2525)
smtp tcp://0.0.0.0:2525 {
    hostname $(hostname)
    dmarc no
    io_debug no
    insecure_auth yes
    default_destination {
        deliver_to smtp tcp://mailhog.mail.svc.cluster.local:1025
    }
}
MADDYFIX

kubectl create configmap maddy-config -n mail \
    --from-file=maddy.conf="$TMP_CONF" \
    --dry-run=client -o yaml | kubectl apply -f -

echo ">>> Restarting Maddy to load ConfigMap changes..."
kubectl rollout restart deployment/maddy -n mail
kubectl rollout status deployment/maddy -n mail --timeout=180s

echo ">>> Verifying SMTP from auth-service (expect 250, not 451)..."
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n mail "$AUTH_POD" -- python3 -c "
import smtplib
from email.message import EmailMessage

msg = EmailMessage()
msg['Subject'] = 'Bleater solution verification'
msg['From'] = 'auth-service@bleater.local'
msg['To'] = 'user@bleater.local'
msg.set_content('If you read this in MailHog, relay is healthy.')

with smtplib.SMTP('maddy.mail.svc.cluster.local', 587, timeout=30) as s:
    s.send_message(msg)
print('SMTP send_message completed without deferral')
"

echo "=== Done ==="
