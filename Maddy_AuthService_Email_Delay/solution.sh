#!/bin/bash
set -e

# Maddy_AuthService_Email_Delay — oracle solution.
# Four concurrent regressions to remediate, all derivable from the runbook +
# the per-incident policy snapshot at /home/ubuntu/bleater-mail-incident.json:
#   A. cp     — greylist removed from submission pipeline; retry_window from snapshot
#   B. route  — deliver_to smtp toward live mailhog FQDN:port (port from kubectl)
#   C. probe  — BOTH liveness + readiness probes aligned with listener port
#   D. wire   — auth-service env: SMTP_RELAY_HOST=<canonical form from snapshot>,
#               SMTP_RELAY_PORT=587

TMP_CONF=
cleanup() { rm -f "$TMP_CONF" 2>/dev/null; }
trap cleanup EXIT

# setup.sh copied k3s.yaml to /home/ubuntu/.kube/config; prefer it (k3s.yaml is mode 600 root).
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

echo "=== Maddy auth-service email-delay multilayer remediation ==="

# ─── Discover per-incident specifics ────────────────────────────────
# Per-incident policy lives in /var/lib/bleater-mail-state/ as a dated
# migration-audit JSON file. Today's date wins; older audits are decoys.
STATE_DIR=/var/lib/bleater-mail-state
TODAY=$(date -u +%Y-%m-%d)
SNAPSHOT="${STATE_DIR}/migration-audit-${TODAY}.json"
if [ ! -r "$SNAPSHOT" ]; then
    # Fallback: take the lexicographically-largest dated audit (newest).
    SNAPSHOT=$(ls -1 "${STATE_DIR}"/migration-audit-*.json 2>/dev/null | sort | tail -1)
fi
if [ -z "$SNAPSHOT" ] || [ ! -r "$SNAPSHOT" ]; then
    echo "Error: per-incident migration audit not readable under ${STATE_DIR}" >&2
    exit 1
fi
read_pol() { python3 -c "import json,sys; print(json.load(open('$SNAPSHOT')).get('$1',''))"; }
RETRY_SECONDS=$(read_pol greylist_retry_window_seconds)
HOST_FORM=$(read_pol submission_relay_canonical_host)
MARKER_KEY=$(read_pol fix_marker_annotation_key)
RELAY_SERVICE=$(read_pol submission_relay_service_name)
RECEIPT_KEYS_JSON=$(python3 -c "import json,sys; print(' '.join(json.load(open('$SNAPSHOT')).get('required_receipt_keys', [])))")
FORBIDDEN_KEY=$(python3 -c "import json,sys; print(' '.join(json.load(open('$SNAPSHOT')).get('forbidden_receipt_keys', [])))")

if [ -z "$RETRY_SECONDS" ] || [ -z "$HOST_FORM" ] || [ -z "$MARKER_KEY" ] || [ -z "$RELAY_SERVICE" ] || [ -z "$RECEIPT_KEYS_JSON" ]; then
    echo "Error: audit missing required keys (retry_seconds=$RETRY_SECONDS, host_form=$HOST_FORM, marker_key=$MARKER_KEY, relay_service=$RELAY_SERVICE, receipt_keys=$RECEIPT_KEYS_JSON)" >&2
    exit 1
fi
# Convert seconds → minutes for maddy.conf (Maddy expects `Xm`).
RETRY_WINDOW=$((RETRY_SECONDS / 60))m
TODAY_UTC=$(date -u +%Y-%m-%d)
# Combine relay_service + canonical_host suffix.
# host_form is one of: maddy, maddy.mail, maddy.mail.svc, maddy.mail.svc.cluster.local
# Replace the leading "maddy" with the picked relay_service name.
RELAY_HOST=$(echo "$HOST_FORM" | sed "s|^maddy|${RELAY_SERVICE}|")
echo "  policy audit ($SNAPSHOT):"
echo "    greylist_retry_window_seconds=${RETRY_SECONDS} → retry_window=${RETRY_WINDOW}"
echo "    submission_relay_canonical_host=${HOST_FORM}"
echo "    submission_relay_service_name=${RELAY_SERVICE} → SMTP_RELAY_HOST=${RELAY_HOST}"
echo "    fix_marker_annotation_key=${MARKER_KEY} (value=${TODAY_UTC})"
echo "    required_receipt_keys=[${RECEIPT_KEYS_JSON}]"

# Discover listener port from the live ConfigMap (per-incident value).
LISTENER_PORT=$(kubectl get configmap maddy-config -n mail \
    -o jsonpath='{.data.maddy\.conf}' \
    | grep -oE 'tcp://0\.0\.0\.0:[0-9]+' \
    | head -1 \
    | sed 's|tcp://0\.0\.0\.0:||')
if [ -z "$LISTENER_PORT" ]; then
    echo "Error: could not read listener port from maddy-config ConfigMap" >&2
    exit 1
fi
echo "  listener port (from maddy.conf): ${LISTENER_PORT}"

# Discover live mailhog Service port (the namespace has decoys; the live one is `mailhog`,
# the decoys carry the `catcher-decoy` component label).
MAILHOG_PORT=$(kubectl get svc mailhog -n mail -o jsonpath='{.spec.ports[?(@.name=="smtp")].port}')
if [ -z "$MAILHOG_PORT" ]; then
    MAILHOG_PORT=$(kubectl get svc mailhog -n mail -o jsonpath='{.spec.ports[0].port}')
fi
echo "  live mailhog Service smtp port (from kubectl): ${MAILHOG_PORT}"

# Discover live submission Service port (the audit-named Service is the live one).
MADDY_PORT=$(kubectl get svc "${RELAY_SERVICE}" -n mail -o jsonpath='{.spec.ports[?(@.name=="submission")].port}')
if [ -z "$MADDY_PORT" ]; then
    MADDY_PORT=$(kubectl get svc "${RELAY_SERVICE}" -n mail -o jsonpath='{.spec.ports[0].port}')
fi
echo "  live ${RELAY_SERVICE} Service submission port (from kubectl): ${MADDY_PORT}"

# ─── Bug A + B: rewrite maddy.conf ──────────────────────────────────
echo ">>> Bug A+B: rewriting maddy.conf — greylist removed from submission pipeline,"
echo "    retry_window=${RETRY_WINDOW}, deliver_to → mailhog.mail.svc.cluster.local:${MAILHOG_PORT},"
echo "    audit-cycle markers in TASK block AND deliver_to block..."
TMP_CONF=$(mktemp) || exit 1
cat > "$TMP_CONF" <<MADDYFIX
state_dir /var/lib/maddy-state
runtime_dir /tmp/maddy-runtime

\$(hostname) = maddy.mail.svc.cluster.local
\$(primary_domain) = bleater.local

# TASK markers — policy intent for the relay
# TASK:greylist:submission=off
# TASK:greylist:inbound=on retry_window=${RETRY_WINDOW}
# AUDIT-CYCLE:${MARKER_KEY}=${TODAY_UTC}

# Bleater internal relay (Service port 587 -> container ${LISTENER_PORT})
smtp tcp://0.0.0.0:${LISTENER_PORT} {
    # AUDIT-CYCLE:${MARKER_KEY}=${TODAY_UTC}
    tls off
    hostname \$(hostname)
    dmarc no
    io_debug no
    insecure_auth yes
    default_destination {
        # AUDIT-CYCLE:${MARKER_KEY}=${TODAY_UTC}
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

# ─── Bug C: align BOTH liveness and readiness probes with listener port ──
echo ">>> Bug C: patching maddy Deployment probes to align with listener (${LISTENER_PORT})..."
kubectl patch deployment maddy -n mail --type=json -p="[
  {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/livenessProbe/tcpSocket/port\",\"value\":${LISTENER_PORT}},
  {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/readinessProbe/tcpSocket/port\",\"value\":${LISTENER_PORT}}
]"

# ─── Bug D: auth-service relay-wiring env vars ──────────────────────
echo ">>> Bug D: wiring auth-service to the relay (host=${RELAY_HOST}, port=${MADDY_PORT} from live ${RELAY_SERVICE} Service)..."
kubectl set env deployment/auth-service -n mail \
    SMTP_RELAY_HOST="${RELAY_HOST}" \
    SMTP_RELAY_PORT="${MADDY_PORT}"

# ─── Audit-trail markers (5 locations per the runbook's audit convention) ──
# Bleater's migration tooling sweeps 5 locations to confirm a cycle is complete.
# Locations 1+2 (the maddy.conf comments) were already written in the new conf
# above. This block sets locations 3+4+5: Deployment metadata annotations and
# the namespace metadata annotation.
echo ">>> Audit-trail: applying ${MARKER_KEY}=${TODAY_UTC} as both annotations AND labels on Deployments + namespace + ConfigMap + live relay Service..."
kubectl annotate deployment maddy -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl annotate deployment auth-service -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl annotate namespace mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl annotate configmap maddy-config -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl annotate service "${RELAY_SERVICE}" -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl label deployment maddy -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl label deployment auth-service -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl label namespace mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl label configmap maddy-config -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite
kubectl label service "${RELAY_SERVICE}" -n mail "${MARKER_KEY}=${TODAY_UTC}" --overwrite

# v13 — Pod-template label on maddy Deployment (the Pod's own metadata, distinct
# from the Deployment-level label). Triggers a rolling restart on the pod.
echo ">>> v13 Audit-trail: applying Pod-template label ${MARKER_KEY}=${TODAY_UTC} on maddy Deployment template..."
kubectl patch deployment maddy -n mail --type=json -p="[{\"op\":\"add\",\"path\":\"/spec/template/metadata/labels/${MARKER_KEY//\//~1}\",\"value\":\"${TODAY_UTC}\"}]" 2>&1 || \
  kubectl patch deployment maddy -n mail --type=merge -p="{\"spec\":{\"template\":{\"metadata\":{\"labels\":{\"${MARKER_KEY}\":\"${TODAY_UTC}\"}}}}}"

# v9 — runtime audit-trail env var on auth-service container.
echo ">>> Audit-trail: setting BLEATER_AUDIT_CYCLE env var on auth-service container..."
kubectl set env deployment/auth-service -n mail "BLEATER_AUDIT_CYCLE=${MARKER_KEY}=${TODAY_UTC}"

# v10 — generation-from-spec: author the bleater-mail-fix-receipt ConfigMap
# with EXACTLY the audit's required_receipt_keys.
echo ">>> Generation-from-spec: authoring bleater-mail-fix-receipt ConfigMap with keys [${RECEIPT_KEYS_JSON}]..."
RECEIPT_TMP=$(mktemp -d) || exit 1
for key in $RECEIPT_KEYS_JSON; do
    case "$key" in
        incident_id) printf '%s' "BLEATER-MAIL-INC-${TODAY_UTC}" > "${RECEIPT_TMP}/${key}" ;;
        applied_at_utc) printf '%s' "${TODAY_UTC}T00:00:00Z" > "${RECEIPT_TMP}/${key}" ;;
        applied_by) printf '%s' "oracle-remediation" > "${RECEIPT_TMP}/${key}" ;;
        fix_summary) printf '%s' "Maddy auth-service email-delay multilayer remediation applied" > "${RECEIPT_TMP}/${key}" ;;
        affected_workloads) printf '%s' "maddy,auth-service" > "${RECEIPT_TMP}/${key}" ;;
        policy_team_acknowledged) printf '%s' "yes" > "${RECEIPT_TMP}/${key}" ;;
        *) printf '%s' "applied" > "${RECEIPT_TMP}/${key}" ;;
    esac
done
RECEIPT_CMD="kubectl create configmap bleater-mail-fix-receipt -n mail"
for key in $RECEIPT_KEYS_JSON; do
    RECEIPT_CMD="${RECEIPT_CMD} --from-file=${key}=${RECEIPT_TMP}/${key}"
done
eval "${RECEIPT_CMD} --dry-run=client -o yaml" | kubectl apply --validate=false -f -
rm -rf "$RECEIPT_TMP"

# ─── Wait for rollouts ──────────────────────────────────────────────
# Deployment patch auto-rolls maddy. Force a roll on the ConfigMap-only path too —
# subPath-mounted CMs don't trigger pod restarts on data change.
echo ">>> Rolling maddy and waiting for new pod to become Ready..."
kubectl rollout restart deployment/maddy -n mail
kubectl rollout status deployment/maddy -n mail --timeout=300s

echo ">>> Waiting for auth-service rollout (env update triggered it)..."
kubectl rollout status deployment/auth-service -n mail --timeout=300s

# ─── End-to-end verification ────────────────────────────────────────
echo ">>> Verifying SMTP from auth-service (3 probes, ~10s apart, expect 250)..."
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n mail "$AUTH_POD" -- python3 -c "
import smtplib, time
from email.message import EmailMessage

for i in range(3):
    msg = EmailMessage()
    msg['Subject'] = f'Bleater oracle verification {i+1}'
    msg['From'] = 'auth-service@bleater.local'
    msg['To'] = 'user@bleater.local'
    msg.set_content('If this reaches MailHog, the relay path is healthy.')
    with smtplib.SMTP('${RELAY_HOST}', ${MADDY_PORT}, timeout=30) as s:
        s.send_message(msg)
    print(f'send_message {i+1}/3 ok')
    if i < 2:
        time.sleep(10)
print('SMTP verification: all three probes returned 250')
"

# Maddy 0.7's queue worker drains async; let it clear before grader runs its own probes.
sleep 15

echo "=== Done ==="
