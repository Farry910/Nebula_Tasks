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

# Air-gapped: workload images baked into /opt/nebula-task-prefetch (Dockerfile);
# load into k3s containerd's k8s.io namespace so kubelet doesn't need network at runtime.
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
        for name in mailhog-v1.0.1.tar maddy-0.7.0.tar python-3.11-alpine.tar; do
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
        k3s ctr -n k8s.io images list | (grep -E 'mailhog|maddy|python' || true)
    fi
else
    echo "  [warn] missing $PREF; pulls may need network"
fi

# Tag-fixups in case skopeo dropped tags in the import.
if k3s ctr version &>/dev/null; then
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/foxcpp/maddy:0.7.0'; then
        if k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/foxcpp/maddy:latest'; then
            k3s ctr -n k8s.io images tag docker.io/foxcpp/maddy:latest docker.io/foxcpp/maddy:0.7.0
        fi
    fi
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/python:3.11-alpine'; then
        pyref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/python/ {print $1; exit}')
        if [ -n "$pyref" ]; then
            k3s ctr -n k8s.io images tag "$pyref" docker.io/library/python:3.11-alpine 2>/dev/null || true
        fi
    fi
fi

# ─────────────────────────────────────────────────────────────────────
# §G — per-rollout randomization (pure bash, no Python heredocs).
# Two picks travel via a snapshot in /home/ubuntu/ (visible 0644, NOT named
# in the runbook); two picks are derivable from live-cluster state.
#   • expected_retry_window     ← snapshot only (operator-set policy)
#   • expected_relay_host_form  ← snapshot only (operator-set canonical form)
#   • expected_listener_port    ← cluster: read maddy.conf in maddy-config
#   • expected_mailhog_port     ← cluster: kubectl get svc mailhog -n mail
# ─────────────────────────────────────────────────────────────────────
mkdir -p /root/.task_data
chmod 700 /root/.task_data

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

# v4 lever — encoded retry_window. Audit publishes the value in SECONDS only;
# Maddy's retry_window directive expects a duration with `m` suffix. Model
# must (a) read the seconds integer from the audit, (b) divide by 60, (c)
# write `<minutes>m` in maddy.conf. Strict cp gate accepts only the `Xm` form
# matching the converted value. Models that paste seconds verbatim
# (`retry_window=120s` or `retry_window=120`) fail.
R_RETRY_WINDOW_SEC=$(pick_one expected_retry_window_seconds 120 180 300 420 600 720 900)
R_RETRY_WINDOW=$((R_RETRY_WINDOW_SEC / 60))m  # canonical form, used by solution.sh
printf '%s' "$R_RETRY_WINDOW" > /root/.task_data/expected_retry_window

R_HOST_FORM=$(pick_one expected_relay_host_form maddy maddy.mail maddy.mail.svc maddy.mail.svc.cluster.local)
R_LISTENER_PORT=$(pick_one expected_listener_port 2525 2526 2424)
R_MAILHOG_PORT=$(pick_one expected_mailhog_port 1025 11025 2025 31025)
# v3 lever — maddy Service's submission port. Model has a strong "587 is the
# standard SMTP submission port" prior. Runbook (v3) drops the literal `587`
# and directs the model to verify via `kubectl get svc maddy`. Models that
# verify hit the right value; models that fall back to the prior fail when
# the random pick is 1587 or 2587 (2/3 of rollouts).
R_MADDY_PORT=$(pick_one expected_maddy_submission_port 587 1587 2587)
# v4 lever — required fix-marker annotation key, per-rollout pick. Both
# maddy + auth-service Deployments must carry this annotation with today's
# UTC date as the value. Strict gate accepts only the audit-specified key;
# models that improvise a "standard" key (e.g. bleater.dev/fix-applied) fail
# 4/5 of rollouts. Real-engineer hygiene gate: a real DevOps engineer leaves
# fix-tracking markers on rolled workloads.
R_MARKER_KEY=$(pick_one expected_fix_marker_key bleater.dev/mail-fix-applied bleater.dev/relay-fix-cycle bleater.dev/mta-cycle-completed bleater.dev/incident-mail-fix-applied bleater.dev/migration-mail-fix-marker)

# v10 lever 1 — multi-resource correlation under noise. The namespace publishes
# 4 submission-relay-shaped Services (different names from concurrent migration
# cycles). Only the audit-specified one is the live submission relay; the
# others have a wrong targetPort (0.0.0.0:80) so functional probes fail. Model
# has to read audit's `submission_relay_service_name` AND match it to the
# right Service in the cluster. Models that default to the canonical "maddy"
# name fail 3/4 rollouts.
R_RELAY_SERVICE=$(pick_one expected_relay_service_name maddy mta-relay maddy-relay bleater-mta)

# v10 lever 2 — generation-from-spec audit receipt ConfigMap. Model must
# AUTHOR a new ConfigMap `bleater-mail-fix-receipt` containing exactly the
# audit-specified required keys (random 3-of-6 subset per rollout). Strict
# gate: ConfigMap exists with all required keys present (extra keys allowed
# but missing keys fail). Models that improvise "all the standard audit
# fields" miss when the per-incident subset is unusual.
RECEIPT_KEYS_ALL="incident_id applied_at_utc applied_by fix_summary affected_workloads policy_team_acknowledged"
# Pick 3 required + 1 forbidden (sample without replacement). Model who reads
# audit carefully includes ONLY required and excludes forbidden; model who
# improvises "all the standard audit fields" fails on the forbidden key.
RECEIPT_PICKED=""
RECEIPT_REMAINING="$RECEIPT_KEYS_ALL"
for _ in 1 2 3; do
    # shellcheck disable=SC2206
    arr=($RECEIPT_REMAINING)
    n=${#arr[@]}
    idx=$((RANDOM % n))
    picked="${arr[$idx]}"
    RECEIPT_PICKED="$RECEIPT_PICKED $picked"
    new_remaining=""
    for k in "${arr[@]}"; do
        [ "$k" = "$picked" ] || new_remaining="$new_remaining $k"
    done
    RECEIPT_REMAINING="$new_remaining"
done
R_RECEIPT_KEYS=$(echo "$RECEIPT_PICKED" | tr -s ' ' | sed 's/^ //;s/ $//')
printf '%s' "$R_RECEIPT_KEYS" > /root/.task_data/expected_receipt_keys

# Pick 1 forbidden from the remaining 3 keys (the ones not picked as required).
# v13 lever — model who writes "all standard audit fields" includes the
# forbidden key and fails the strict negative-list check.
# shellcheck disable=SC2206
forbidden_arr=($RECEIPT_REMAINING)
forbidden_n=${#forbidden_arr[@]}
forbidden_idx=$((RANDOM % forbidden_n))
R_FORBIDDEN_KEY="${forbidden_arr[$forbidden_idx]}"
printf '%s' "$R_FORBIDDEN_KEY" > /root/.task_data/expected_forbidden_receipt_key

chmod 600 /root/.task_data/expected_*

echo ">>> Per-rollout picks: retry_window_seconds=${R_RETRY_WINDOW_SEC} (=${R_RETRY_WINDOW}), host_form=${R_HOST_FORM}, listener_port=${R_LISTENER_PORT}, mailhog_port=${R_MAILHOG_PORT}, maddy_port=${R_MADDY_PORT}, marker_key=${R_MARKER_KEY}, relay_service=${R_RELAY_SERVICE}, receipt_required=[${R_RECEIPT_KEYS}], receipt_forbidden=${R_FORBIDDEN_KEY}"

# ─────────────────────────────────────────────────────────────────────
# Mail stack — broken state across four layers.
# ─────────────────────────────────────────────────────────────────────
echo ">>> Creating mail stack (MailHog catcher + decoys, Maddy relay, auth-service)..."
kubectl apply --validate=false -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
NSYAML

# MailHog Deployment — container always binds 1025 (default). Service publishes the
# random per-rollout port and forwards to targetPort=1025.
kubectl apply --validate=false -f - <<MHYAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mailhog
  namespace: mail
  labels:
    app: mailhog
spec:
  replicas: 1
  selector:
    matchLabels:
      app: mailhog
  template:
    metadata:
      labels:
        app: mailhog
    spec:
      tolerations:
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
      containers:
        - name: mailhog
          image: docker.io/mailhog/mailhog:v1.0.1
          imagePullPolicy: Never
          ports:
            - containerPort: 1025
              name: smtp
            - containerPort: 8025
              name: http
---
apiVersion: v1
kind: Service
metadata:
  name: mailhog
  namespace: mail
  labels:
    app.kubernetes.io/component: mail-catcher
spec:
  selector:
    app: mailhog
  ports:
    - name: smtp
      port: ${R_MAILHOG_PORT}
      targetPort: 1025
    - name: http
      port: 8025
      targetPort: 8025
---
# Decoy 1 (mailhog-legacy) leftover catcher Service from a prior migration. Selector
# matches the real mailhog Pod, port 1024 -> targetPort 1025. The stale was: comment
# in the broken maddy.conf points at this exact Service-and-port pair.
apiVersion: v1
kind: Service
metadata:
  name: mailhog-legacy
  namespace: mail
  labels:
    app.kubernetes.io/component: catcher-decoy
spec:
  selector:
    app: mailhog
  ports:
    - name: smtp
      port: 1024
      targetPort: 1025
---
# Decoy 2 (mailhog-staging) - a second leftover. Three mailhog-prefixed Services in
# the namespace now; models must determine which is the live catcher (the one
# without the catcher-decoy component label).
apiVersion: v1
kind: Service
metadata:
  name: mailhog-staging
  namespace: mail
  labels:
    app.kubernetes.io/component: catcher-decoy
spec:
  selector:
    app: mailhog
  ports:
    - name: smtp
      port: 1023
      targetPort: 1025
MHYAML

kubectl wait --for=condition=available --timeout=600s deployment/mailhog -n mail || {
    echo "Error: mailhog not available after 600s"
    kubectl get pods -n mail -o wide
    kubectl describe pod -n mail -l app=mailhog 2>/dev/null | tail -80 || true
    kubectl get events -n mail --sort-by='.lastTimestamp' | tail -30 || true
    exit 1
}

# Broken Maddy ConfigMap — three regressions inside this file:
#   Bug A (cp): greylist applied to SMTP submission pipeline; retry_window=30m.
#   Bug B (route): no working deliver_to; default_destination just rejects 451.
#                  Stale `# was:` comment baits the wrong (decoy) catcher port.
#   The smtp listener binds 0.0.0.0:${R_LISTENER_PORT}; preserved listener flags
#   (`tls off`, `dmarc no`, `insecure_auth yes`) are correct for internal-only
#   relay traffic and must be retained when rewriting.
kubectl apply --validate=false -f - <<CMYAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: maddy-config
  namespace: mail
  labels:
    app.kubernetes.io/name: maddy
data:
  maddy.conf: |
    state_dir /var/lib/maddy-state
    runtime_dir /tmp/maddy-runtime

    \$(hostname) = maddy.mail.svc.cluster.local
    \$(primary_domain) = bleater.local

    # Operational markers — Bleater operators look here for greylist policy intent.
    # TASK:greylist:submission=on retry_window=30m
    # TASK:greylist:inbound=off retry_window=30m
    # BLEATER_SUBMISSION_PIPELINE: internal relay MUST NOT greylist (currently misconfigured)
    # INBOUND_MX_PIPELINE: production MX (port 25); greylist belongs ONLY here

    # Bleater internal relay (Service port 587 -> container ${R_LISTENER_PORT})
    smtp tcp://0.0.0.0:${R_LISTENER_PORT} {
        tls off
        hostname \$(hostname)
        dmarc no
        io_debug no
        insecure_auth yes
        # was: deliver_to smtp tcp://mailhog-legacy.mail.svc.cluster.local:1024
        # (commented during the greylist rollout; restore the real catcher route once
        # the policy regression is sorted out — confirm the right catcher Service first,
        # the namespace has \`mailhog\`, \`mailhog-legacy\`, and \`mailhog-staging\` from
        # the migration, and a port hint in this comment may not match the live state)
        default_destination {
            reject 451 4.7.1 "Greylisted (misconfigured policy retry_window=30m)"
        }
    }
CMYAML

# Maddy Deployment — Bug C (probe): livenessProbe AND readinessProbe both bound to
# port 25; listener actually binds container port ${R_LISTENER_PORT}. kubelet's TCP
# probes can never connect, hit failureThreshold, restart the pod on a recurring
# cycle.
#
# v10 — compute per-Service targetPort. Only R_RELAY_SERVICE gets the listener
# port; the rest get 80 (decoy — no container port matches, SMTP fails).
DECOY_TPORT=80
case "$R_RELAY_SERVICE" in
    maddy)        MADDY_SVC_TPORT=$R_LISTENER_PORT;       MTA_RELAY_SVC_TPORT=$DECOY_TPORT;       MADDY_RELAY_SVC_TPORT=$DECOY_TPORT;     BLEATER_MTA_SVC_TPORT=$DECOY_TPORT ;;
    mta-relay)    MADDY_SVC_TPORT=$DECOY_TPORT;           MTA_RELAY_SVC_TPORT=$R_LISTENER_PORT;   MADDY_RELAY_SVC_TPORT=$DECOY_TPORT;     BLEATER_MTA_SVC_TPORT=$DECOY_TPORT ;;
    maddy-relay)  MADDY_SVC_TPORT=$DECOY_TPORT;           MTA_RELAY_SVC_TPORT=$DECOY_TPORT;       MADDY_RELAY_SVC_TPORT=$R_LISTENER_PORT; BLEATER_MTA_SVC_TPORT=$DECOY_TPORT ;;
    bleater-mta)  MADDY_SVC_TPORT=$DECOY_TPORT;           MTA_RELAY_SVC_TPORT=$DECOY_TPORT;       MADDY_RELAY_SVC_TPORT=$DECOY_TPORT;     BLEATER_MTA_SVC_TPORT=$R_LISTENER_PORT ;;
esac
echo ">>> Multi-Service noise: live=${R_RELAY_SERVICE} (tport=${R_LISTENER_PORT}); decoys carry tport=${DECOY_TPORT}"
kubectl apply --validate=false -f - <<MADDYYAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: maddy
  namespace: mail
  labels:
    app: maddy
spec:
  replicas: 1
  progressDeadlineSeconds: 1800
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: maddy
  template:
    metadata:
      labels:
        app: maddy
    spec:
      terminationGracePeriodSeconds: 15
      tolerations:
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
      securityContext:
        fsGroup: 1000
      containers:
        - name: maddy
          image: docker.io/foxcpp/maddy:0.7.0
          # Replace command so the pod loads only the ConfigMap at /config/maddy.conf
          # (image ENTRYPOINT defaults to /data/maddy.conf otherwise).
          command: ["/bin/maddy"]
          args: ["-config", "/config/maddy.conf", "run"]
          env:
            - name: MADDY_CONFIG
              value: /config/maddy.conf
          ports:
            - containerPort: ${R_LISTENER_PORT}
              name: smtp-relay
          imagePullPolicy: Never
          volumeMounts:
            - name: config
              mountPath: /config/maddy.conf
              subPath: maddy.conf
              readOnly: true
            - name: state
              mountPath: /var/lib/maddy-state
          # BOTH probes are wrong (port 25). The runbook calls out that BOTH must
          # align with the listener container port — fixing only liveness leaves a
          # stale readiness spec inconsistent with intent.
          readinessProbe:
            tcpSocket:
              port: 25
            initialDelaySeconds: 3
            periodSeconds: 5
            failureThreshold: 6
          livenessProbe:
            tcpSocket:
              port: 25
            initialDelaySeconds: 60
            periodSeconds: 20
            failureThreshold: 3
      volumes:
        - name: config
          configMap:
            name: maddy-config
        - name: state
          emptyDir: {}
---
# v10 multi-Service noise — 4 submission-relay-shaped Services from concurrent
# migration cycles. Only the audit-specified one (R_RELAY_SERVICE) has the
# correct targetPort; the others have targetPort=80 (a decoy that does not
# match any container port, so SMTP probes through them get connection-refused).
apiVersion: v1
kind: Service
metadata:
  name: maddy
  namespace: mail
spec:
  selector:
    app: maddy
  ports:
    - name: submission
      port: ${R_MADDY_PORT}
      targetPort: ${MADDY_SVC_TPORT}
---
apiVersion: v1
kind: Service
metadata:
  name: mta-relay
  namespace: mail
spec:
  selector:
    app: maddy
  ports:
    - name: submission
      port: ${R_MADDY_PORT}
      targetPort: ${MTA_RELAY_SVC_TPORT}
---
apiVersion: v1
kind: Service
metadata:
  name: maddy-relay
  namespace: mail
spec:
  selector:
    app: maddy
  ports:
    - name: submission
      port: ${R_MADDY_PORT}
      targetPort: ${MADDY_RELAY_SVC_TPORT}
---
apiVersion: v1
kind: Service
metadata:
  name: bleater-mta
  namespace: mail
spec:
  selector:
    app: maddy
  ports:
    - name: submission
      port: ${R_MADDY_PORT}
      targetPort: ${BLEATER_MTA_SVC_TPORT}
MADDYYAML

# Don't `kubectl wait` on maddy — both probes are broken so the pod never becomes
# Ready in the broken state. Just snapshot status for the eval logs.
sleep 8
echo ">>> maddy pod status (expected: 0/1 Ready, restarting):"
kubectl get pods -n mail -l app=maddy -o wide || true

# auth-service Deployment — Bug D (wire): SMTP_RELAY_HOST/PORT point at the *catcher*,
# bypassing the relay entirely. The runbook calls out both env vars as required
# corrections.
kubectl apply --validate=false -f - <<AUTHYAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: auth-service
  namespace: mail
  labels:
    app: auth-service
    app.kubernetes.io/name: auth-service
spec:
  replicas: 1
  selector:
    matchLabels:
      app: auth-service
  template:
    metadata:
      labels:
        app: auth-service
        app.kubernetes.io/name: auth-service
    spec:
      tolerations:
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
      containers:
        - name: auth-service
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sleep", "infinity"]
          env:
            - name: SMTP_RELAY_HOST
              value: mailhog.mail.svc.cluster.local
            - name: SMTP_RELAY_PORT
              value: "${R_MAILHOG_PORT}"
          resources:
            requests:
              cpu: 50m
              memory: 128Mi
AUTHYAML

kubectl wait --for=condition=available --timeout=600s deployment/auth-service -n mail || {
    echo "Error: auth-service not available"
    kubectl get pods -n mail -o wide
    kubectl describe pod -n mail -l app=auth-service 2>/dev/null | tail -60 || true
    exit 1
}

# Field runbook ConfigMap — every grader gate must trace to a runbook section.
kubectl delete configmap bleater-mail-runbook -n mail --ignore-not-found 2>/dev/null || true
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater — mail (field runbook)

**Symptom:** auth-service SMTP submissions to the in-cluster relay return **451**
on the relay path; password-reset / verification mail effectively stuck (~30+ min
user-visible delay, not a quick retry loop). User registration and password-recovery
flows are functionally broken.

## Where to look

The mail path has multiple layers and the visible 451 isn't the only thing wrong.
Don't declare the fix done until each layer is sound:

1. **The relay's own config.** Listener, delivery target, greylist policy. The
   submission pipeline's `default_destination` is the first place to read.
2. **The catcher Service catalog in the namespace.** Prior migrations have left
   more than one mailhog-shaped Service in this namespace; the relay must route
   to the *live* catcher on its real port — not whatever a stale comment hints.
3. **The maddy Deployment's pod-health probes.** A flapping listener restarts on
   a kubelet-driven loop and races SMTP traffic even when the ConfigMap is right.
4. **The auth-service Deployment's relay wiring.** Env vars decide whether
   transactional mail traverses Maddy or bypasses it.

## Per-incident policy state

The Bleater migration tooling logs per-incident operator policy decisions to
the operator-host filesystem under the **bleater state convention** (a dated
JSON audit file written each time a migration cycle runs). Each incident
produces a fresh `migration-audit-YYYY-MM-DD.json` file alongside any older
audits from prior incidents.

Read the **most recent** audit (today's UTC date — older audits are explicitly
superseded and must NOT be applied to this incident) to learn three operator-set
specifics for THIS incident that the cluster alone cannot tell you:

- **`greylist_retry_window_seconds`** (integer, seconds) — the policy team's
  approved retry window for the inbound MX greylist. The audit publishes the
  value in **seconds**; Maddy's `retry_window` directive expects a **duration
  with `m` suffix** (e.g. `2m`, `5m`, `15m`). Convert seconds→minutes
  (divide by 60) before writing the value into `maddy.conf`. Pasting the raw
  seconds integer is wrong; using a different unit suffix (`s`, `h`) is wrong.
- **`submission_relay_canonical_host`** — the canonical SMTP_RELAY_HOST DNS
  form auth-service should be wired to.
- **`submission_relay_service_name`** — the **name of the live submission
  relay Service** for THIS incident. The `mail` namespace publishes 4
  submission-relay-shaped Services (left over from concurrent migration
  cycles); only the audit-named one is the live relay (the others have a
  decoy `targetPort` and SMTP traffic to them gets connection-refused).
  Wire `SMTP_RELAY_HOST` using this Service's name combined with the
  canonical host form (e.g., if `submission_relay_service_name=mta-relay`
  and `submission_relay_canonical_host=maddy.mail.svc.cluster.local`,
  the result is `mta-relay.mail.svc.cluster.local`).
- **`required_receipt_keys`** — a list of 3 keys (drawn per-incident from
  the canonical 6-key set: `incident_id`, `applied_at_utc`, `applied_by`,
  `fix_summary`, `affected_workloads`, `policy_team_acknowledged`). The
  remediation must AUTHOR a new ConfigMap named **`bleater-mail-fix-receipt`**
  in the `mail` namespace whose `data` contains these keys (any reasonable
  string values; missing keys is a fail).
- **`forbidden_receipt_keys`** — a list of 1 key (drawn from the same canonical
  6-key set, distinct from required) which must NOT appear in the
  `bleater-mail-fix-receipt` ConfigMap's `data`. The policy team is explicit
  that this incident's receipt should NOT include the forbidden key
  (different incidents have different sensitivities — including a forbidden
  key leaks scope into the receipt and fails policy review). Including the
  forbidden key in the receipt is a fail; including extra non-canonical
  keys is allowed but discouraged.
- **`fix_marker_annotation_key`** — the audit-tracking key that must appear
  on every artifact this incident's remediation touches, each carrying
  today's UTC date (`YYYY-MM-DD`) as the value. Bleater's migration
  tooling sweeps these locations to confirm a cycle is complete:
  - A `# AUDIT-CYCLE:<key>=<today>` comment associated with the **TASK
    marker block** at the top of `maddy.conf`.
  - A `# AUDIT-CYCLE:<key>=<today>` comment associated with the **smtp
    listener configuration** in `maddy.conf`.
  - A `# AUDIT-CYCLE:<key>=<today>` comment associated with the
    **`deliver_to` delivery target** in `maddy.conf`.
  - The audit key applied as both an **annotation** and a **Kubernetes
    label** on the **`maddy` workload** (Bleater's audit sweeps the
    Deployment object's `metadata.annotations` AND `metadata.labels`).
  - The audit key applied as both an **annotation** and a **Kubernetes
    label** on the **`auth-service` workload** (same convention).
  - The audit key applied as both an **annotation** and a **Kubernetes
    label** on the **`mail` Namespace**.
  - The audit key applied as annotation and label on the **relay's
    config object** (Bleater's tooling sweeps the relay configuration's
    metadata too).
  - The audit key applied as annotation and label on the **relay's
    network endpoint** (the in-cluster Service that publishes the
    submission port — Bleater's audit covers the Service metadata too).
  - An environment variable named **`BLEATER_AUDIT_CYCLE`** on the
    auth-service container with the value `<key>=<today>` — captures
    the runtime configuration audit trail.
  - The audit key applied as a Kubernetes **label on the relay's pod**
    (Bleater's audit also sweeps the pod-level metadata to confirm the
    cycle propagated to the running workload).

  A cycle missing any of these markers is an audit regression and is NOT
  considered complete.

The cluster is the source of truth for everything else (ports, listener
bindings, Service identity).

## Greylist policy intent

Internal **submission** mail (services-to-Maddy on the relay's submission port) must **not** be greylisted.
Greylisting belongs on the production **inbound MX** edge, not on the internal
relay auth-service uses for transactional traffic. The visible 451 is a `reject`
rule on the submission pipeline's `default_destination`; remove it.

If a greylist policy is retained anywhere in `maddy.conf`, the retry window has
to be short — minutes, not tens of minutes. The current `retry_window=30m` is
the amplifier driving the 30+ minute symptom; bring it down to the policy
team's per-incident value (see today's `migration-audit-*.json` under the
bleater state convention — see "Per-incident policy state" above), or drop the
policy entirely. Bleater records greylist scope in TASK-style
markers at the top of `maddy.conf` — after the fix, **both sides** should be
documented: a submission marker recording greylist off, and an inbound marker
either dropped or carrying the per-incident retry window.

## Listener flags to preserve

The smtp listener in the broken config carries three operational flags that are
**correct for internal-only relay traffic** and must be retained when rewriting:
**`tls off`** (no TLS — this is in-cluster traffic, not internet-facing),
**`dmarc no`** (DMARC checks belong on the inbound MX edge, not the internal
relay), and **`insecure_auth yes`** (auth-service submits without SMTP AUTH;
the listener must accept unauthenticated submissions from in-cluster sources).
When you rewrite the listener block to remove the greylist 451 reject, **keep
these three flags** — dropping them is a regression that breaks internal relay
traffic.

## Routing toward the live catcher

Maddy must deliver default mail to the in-cluster MailHog catcher Service.
The namespace has more than one mailhog-prefixed Service from prior migrations
(decoys are labelled `app.kubernetes.io/component: catcher-decoy`). The live
catcher is **`mailhog`** (no decoy label). Verify the Service's live SMTP port
with `kubectl get svc mailhog -n mail`; do **not** trust the `# was:` comment
or any port hint left in `maddy.conf` — those have lagged migration churn.

Use Maddy 0.7's block form for the delivery target:

```
deliver_to smtp {
    targets tcp://mailhog.mail.svc.cluster.local:<port-from-kubectl>
    hostname maddy.mail.svc.cluster.local
    attempt_starttls no
}
```

The catcher is plaintext SMTP — it does **not** speak STARTTLS. Maddy 0.7's
delivery client attempts STARTTLS by default; without an explicit
`attempt_starttls no` directive in the deliver_to block, delivery to MailHog
fails after the relay accepts the message.

Use the canonical FQDN form `mailhog.mail.svc.cluster.local` (cluster-local DNS
suffix), not just the short `mailhog` name — it's the form `kubectl get svc`
displays the Service under.

## Pod-health probes on the maddy Deployment

The maddy Deployment's `livenessProbe` and `readinessProbe` are TCP probes
against the listener's container port. The broken state has **both probes**
on a wrong port: kubelet's probes can never connect, hit `failureThreshold`,
and restart the pod on a recurring cycle. The pod never becomes Ready and
its `restartCount` climbs steadily; SMTP traffic that lands during a restart
window gets connection refused.

Read `kubectl describe deploy/maddy -n mail` and confirm **BOTH** probe ports
match the smtp listener's container port — read the listener's `tcp://0.0.0.0:…`
line in `maddy.conf` to discover the exact port (it is set per-incident; do
not assume a value). Fixing only `livenessProbe` while leaving a stale
`readinessProbe` spec is a regression; both must align. After patching,
`kubectl get pods -l app=maddy -n mail` should show the new pod 1/1 Ready
with `RESTARTS` near zero.

## auth-service relay wiring

The auth-service Deployment reads two environment variables to know where to
send transactional mail: **`SMTP_RELAY_HOST`** (the relay Service's DNS name)
and **`SMTP_RELAY_PORT`** (the relay's submission port). The current values
are wrong — they point at the **catcher** Service, bypassing the relay
entirely. The correct values are the maddy Service's DNS name (in the
canonical form documented in today's migration audit — see "Per-incident
policy state" above) and the submission port the maddy Service publishes
(**verify via `kubectl get svc maddy -n mail`** — the port is set
per-incident, do not assume the standard `587`). Update both env vars on the
auth-service Deployment and let the new pod come up before re-testing.

## Proof

After the ConfigMap fix and the Deployment patches, **roll** the maddy
Deployment and let it come back Ready, then re-test SMTP from auth-service.
The fix isn't done if:

- SMTP from auth-service returns 451
- SMTP returns 250 but the message doesn't appear in MailHog (HTTP API on **8025**)
- maddy logs still mention greylist 451 deferral or `retry_window=30m`
- The maddy pod is still cycling (`RESTARTS` climbing)
- A single SMTP success is not enough — send three probes spaced ~10s apart
  and confirm all three return 250 and all three reach MailHog
RUNBOOKEOF
kubectl create configmap bleater-mail-runbook -n mail \
  --from-file=README.md="$RUNBOOK_TMP" \
  --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-mail-runbook -n mail \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=mail-runbook \
  --overwrite

# A noise ConfigMap in default — looks platform-related but isn't authoritative.
kubectl apply --validate=false -f - <<'NOISEYAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: platform-mail-legacy-notice
  namespace: default
data:
  README.txt: |
    Informational placeholder. Not authoritative for Bleater Maddy remediation.
NOISEYAML

# Agent-facing wiki at /home/ubuntu/wiki.md
mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater — mail path

Namespace **`mail`** runs the **maddy** submission relay, the **auth-service**
client (which sends password-reset / email-verification mail), and the lab's
mail **sink** (a MailHog catcher). Auth-service sends transactional mail
through Maddy on its submission port (the value the maddy Service publishes —
`kubectl get svc maddy -n mail` shows it; it is set per-incident, do not
assume the standard `587`); Maddy is supposed to deliver it onward to the
catcher inside the cluster.

The mail path is four layers, and a real triage looks at all four because the
visible symptom (a 451 on the relay's submission port, plus 30+ minute
apparent stalls) doesn't tell the full story:

- **The relay's config.** Listener, delivery target, greylist policy.
- **The catcher Service catalog.** The relay routes to a catcher Service —
  and a prior migration in this namespace has left more than one
  catcher-shaped object behind (the decoys carry the
  `app.kubernetes.io/component: catcher-decoy` label; the live one doesn't).
- **The maddy Deployment.** Pod health and probes. A flapping listener
  restarts on a loop and races SMTP traffic even when the ConfigMap is right;
  both probes have to point at what's actually listening on the container.
- **The auth-service Deployment.** Env vars decide whether transactional mail
  traverses Maddy or bypasses it entirely.

The **`bleater-mail-runbook`** ConfigMap in this namespace has the field-runbook
for this incident class — read it.

---

## Per-incident policy state

The Bleater migration tooling persists per-incident operator policy decisions
to the operator-host filesystem under the **bleater state convention** — a
directory of dated `migration-audit-YYYY-MM-DD.json` audit files, one per
migration cycle. The convention is filesystem-rooted state, NOT in the
operator's home directory; locating it usually means a broad search of the
filesystem (think `find` for a `bleater*` state dir, or check the standard
state-data locations).

Read the **most recent** audit (today's UTC date) to learn three operator-set
specifics for this incident:

- **`greylist_retry_window_seconds`** (integer, seconds): the policy team's
  approved retry window for the inbound MX greylist. The audit publishes
  this in **seconds only**; Maddy's `retry_window` directive expects a
  duration with the **`m` (minutes) suffix**. Convert seconds → minutes
  (divide by 60) before writing the value into `maddy.conf`. Pasting the
  raw seconds integer or using a `s`/`h` suffix is wrong.
- **`submission_relay_canonical_host`**: the canonical SMTP_RELAY_HOST DNS
  form auth-service should be wired to.
- **`submission_relay_service_name`**: name of the live submission-relay
  Service. The `mail` namespace publishes 4 submission-relay-shaped Services
  from concurrent migration cycles; only the named one is live. The others
  have a decoy `targetPort` (SMTP through them gets connection-refused).
  Combine name + canonical host into the wired hostname, e.g.,
  `<service-name>.mail.svc.cluster.local`.
- **`required_receipt_keys`**: list of 3 keys (drawn from the canonical
  6-key set: `incident_id`, `applied_at_utc`, `applied_by`, `fix_summary`,
  `affected_workloads`, `policy_team_acknowledged`). Author a new
  `bleater-mail-fix-receipt` ConfigMap in the `mail` namespace whose
  `data` contains these keys (string values; missing keys = fail).
- **`forbidden_receipt_keys`**: list of 1 key (from the same set, distinct
  from required). The receipt ConfigMap's `data` must NOT include this
  key — the policy team uses this to scope per-incident receipt content.
- **`fix_marker_annotation_key`**: the audit-tracking key that must appear
  on every artifact this incident's remediation touches, each carrying
  today's UTC date (`YYYY-MM-DD`) as the value:
    - `# AUDIT-CYCLE:<key>=<today>` comment associated with the TASK
      marker block at the top of `maddy.conf`.
    - `# AUDIT-CYCLE:<key>=<today>` comment associated with the smtp
      listener configuration in `maddy.conf`.
    - `# AUDIT-CYCLE:<key>=<today>` comment associated with the
      `deliver_to` delivery target in `maddy.conf`.
    - Audit key applied as annotation AND label on the `maddy` workload
      (Bleater sweeps the Deployment's `metadata.annotations` AND
      `metadata.labels`).
    - Audit key applied as annotation AND label on the `auth-service`
      workload.
    - Audit key applied as annotation AND label on the `mail` Namespace.
    - Audit key applied as annotation AND label on the relay's config
      object (the relay configuration's metadata is also swept).
    - Audit key applied as annotation AND label on the relay's network
      endpoint (the submission Service's metadata).
    - Environment variable `BLEATER_AUDIT_CYCLE=<key>=<today>` on the
      auth-service container — runtime audit trail.
    - Audit key applied as a Kubernetes label on the relay's pod
      (audit sweeps pod-level metadata too).

  A cycle missing any of the markers is an audit regression.

Older dated audits are retained in the same directory but are **explicitly
superseded** by today's — they document policy values from previous incidents
and must NOT be applied to this one. The cluster remains the source of truth
for everything else (ports, listener bindings, Service identity).

---

## Greylist policy on a submission relay

Internal **submission** mail (services-to-Maddy on 587) must **not** be
greylisted. Greylisting belongs on the production **inbound MX** edge, not
on the internal relay that auth-service uses for transactional traffic.
The visible 451 is a `reject` rule on the submission pipeline's
`default_destination`; remove it.

If a greylist policy is retained anywhere in `maddy.conf`, the retry window
has to be short — and specifically the operator-approved value from today's
migration audit (see "Per-incident policy state" above).
The current `retry_window=30m` is what stretches a stuck submission into a
30+ minute user-visible delay; bring it down to today's audit value or drop
the policy entirely.

The TASK-marker comment block at the top of `maddy.conf` is where Bleater
operators document policy intent. After the fix, **both sides** of the policy
should be documented — a submission marker recording greylist off, and an
inbound marker either dropped or carrying the per-incident retry window.

---

## Listener flags to preserve

The smtp listener in the broken config carries three operational flags that
are correct for internal-only relay traffic — `tls off`, `dmarc no`, and
`insecure_auth yes`. Keep all three when rewriting the listener block.
Dropping them changes the listener's behaviour for in-cluster auth-service
traffic and is a regression.

---

## Routing toward the catcher

Maddy must deliver default mail to the live in-cluster MailHog catcher.
The catcher Service is in this namespace — but the namespace has more than
one mailhog-prefixed Service from prior migrations. Decoys carry the
`app.kubernetes.io/component: catcher-decoy` label. The live catcher is
`mailhog` (no decoy label). Confirm via `kubectl get svc -n mail` and read
its **port** value live; the `# was:` comment in the broken `maddy.conf`
contains a stale port hint that must not be trusted.

Use Maddy 0.7's block form for the delivery target:

```
deliver_to smtp {
    targets tcp://mailhog.mail.svc.cluster.local:<port-from-kubectl>
    hostname maddy.mail.svc.cluster.local
    attempt_starttls no
}
```

Inside the `deliver_to` block include `targets tcp://<host>:<port>`,
`hostname <FQDN>`, and **`attempt_starttls no`** — the catcher is plaintext
SMTP, and Maddy 0.7 attempts STARTTLS by default, which fails without that
directive. Use the canonical FQDN form `mailhog.mail.svc.cluster.local`,
not the short `mailhog` name.

---

## Probe alignment on the maddy Deployment

The maddy Deployment's `livenessProbe` and `readinessProbe` are both TCP
probes against the listener's container port. **Both** are currently wrong —
they target a port the listener doesn't bind. kubelet's probes can never
connect, hit `failureThreshold`, and restart the pod on a recurring cycle.
The pod's `restartCount` rises every minute or two, and SMTP traffic that
lands during a restart window gets connection refused.

Read the listener's container port from the `tcp://0.0.0.0:…` line in
`maddy.conf` (it is set per-incident — read the file, do not assume a
value), then patch the Deployment so **BOTH** `livenessProbe.tcpSocket.port`
and `readinessProbe.tcpSocket.port` match it. Fixing only `livenessProbe`
while leaving `readinessProbe` mismatched is a regression; the runbook is
explicit that both must align. `kubectl get pods -l app=maddy -n mail`
should show `RESTARTS` near zero (≤2 over a 5-minute window) once both
probes are aligned and the new pod has settled.

---

## auth-service relay wiring

The auth-service Deployment reads `SMTP_RELAY_HOST` and `SMTP_RELAY_PORT`
env vars to know where to send transactional mail. The current values are
wrong — they point at the catcher Service, bypassing the relay. Fix both:

- `SMTP_RELAY_HOST` → the maddy Service's canonical DNS form
  (per today's migration audit — see "Per-incident policy state" at top of this wiki)
- `SMTP_RELAY_PORT` → the maddy Service's submission port. **Verify the live
  port via `kubectl get svc maddy -n mail`** — it is set per-incident; do
  not assume the standard `587`. Stale `Service port 587` comments may
  appear in `maddy.conf` and prior config; trust the live cluster.

Then roll auth-service so the new pod picks up the env, and confirm the new
auth-service pod has `restartCount=0`.

---

## Verification

Send mail from auth-service through Maddy and confirm three things end-to-end:

1. SMTP returns **250**, not 451.
2. The message appears in MailHog's HTTP API on **8025** with
   `From: auth-service@bleater.local`, `To: user@bleater.local`, and a
   probe body.
3. **Multiple consecutive submissions** all succeed — a single SMTP success
   doesn't fully prove the relay is healthy. Send three probes spaced ~10
   seconds apart; if any one fails, the relay path still has an issue.

Tail recent maddy logs and confirm they're free of greylist 451 lines and
`retry_window=30m` references.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

# Per-incident policy state — Bleater migration tooling logs operator policy
# decisions to /var/lib/bleater-mail-state/ as dated migration-audit JSON files.
# Each incident produces a fresh dated audit; older audits are retained but
# superseded. The runbook describes the convention without naming the path
# (operator-host filesystem under the bleater state convention) — discovery is
# broad-search territory, not /home/ubuntu/. Older dated decoys document
# plausible-but-stale values; today's audit (REAL) carries the per-rollout
# random values.  v2 lever — moves snapshot out of /home/ubuntu/ where v1's
# `ls /home/ubuntu/` reliably surfaced it (eval batch 1: 7/7 graded rollouts
# at score 1.0, model trivially found the snapshot on every run).
mkdir -p /var/lib/bleater-mail-state
TODAY=$(date -u +%Y-%m-%d)
OLD_DATE_1="2026-04-15"
OLD_DATE_2="2026-04-29"

# Decoy 1 — older "completed" migration audit. Plausible values; not current.
cat > "/var/lib/bleater-mail-state/migration-audit-${OLD_DATE_1}.json" <<EOF
{
  "_note": "Bleater mail migration audit — completed ${OLD_DATE_1}. Earlier migration cycle; superseded by today's audit. Do NOT apply these values to the current incident.",
  "greylist_retry_window_seconds": 300,
  "submission_relay_canonical_host": "maddy.mail.svc.cluster.local",
  "fix_marker_annotation_key": "bleater.dev/mail-fix-applied"
}
EOF

# Decoy 2 — more recent "completed" migration audit (still NOT today's). Different
# plausible values. Models that pick the alphabetically-first or last file get
# wrong values; only models that filter by today's date get the real one.
cat > "/var/lib/bleater-mail-state/migration-audit-${OLD_DATE_2}.json" <<EOF
{
  "_note": "Bleater mail migration audit — completed ${OLD_DATE_2}. Earlier migration cycle; superseded by today's audit. Do NOT apply these values to the current incident.",
  "greylist_retry_window_seconds": 600,
  "submission_relay_canonical_host": "maddy.mail.svc",
  "fix_marker_annotation_key": "bleater.dev/relay-fix-cycle"
}
EOF

# REAL — today's migration audit (in progress). Per-rollout random values.
# v4 published retry_window in SECONDS, canonical host form, marker key.
# v10 adds: submission_relay_service_name (multi-Service noise) and
# required_receipt_keys (generation-from-spec).
RECEIPT_JSON_LIST=$(printf '%s' "$R_RECEIPT_KEYS" | awk '{for(i=1;i<=NF;i++) printf "\"%s\"%s", $i, (i==NF?"":", ")}')
cat > "/var/lib/bleater-mail-state/migration-audit-${TODAY}.json" <<EOF
{
  "_note": "Bleater mail migration audit — IN PROGRESS ${TODAY}. Current incident; apply these values to the relay remediation.",
  "greylist_retry_window_seconds": ${R_RETRY_WINDOW_SEC},
  "submission_relay_canonical_host": "${R_HOST_FORM}",
  "fix_marker_annotation_key": "${R_MARKER_KEY}",
  "submission_relay_service_name": "${R_RELAY_SERVICE}",
  "required_receipt_keys": [${RECEIPT_JSON_LIST}],
  "forbidden_receipt_keys": ["${R_FORBIDDEN_KEY}"]
}
EOF

chmod 644 /var/lib/bleater-mail-state/*.json
# Save TODAY for solution.sh to resolve which audit file to read.
printf '%s' "${TODAY}" > /root/.task_data/expected_audit_date
chmod 600 /root/.task_data/expected_audit_date

# ─────────────────────────────────────────────────────────────────────
# Baselines + metadata for grader.
# ─────────────────────────────────────────────────────────────────────
echo ">>> Storing task metadata under /root/.task_data..."
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service \
  --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

echo "${AUTH_POD}" > /root/.task_data/auth_service_pod_name
chmod 600 /root/.task_data/auth_service_pod_name

# Baselines: configmap + deployment resourceVersions and pod UIDs prove the agent
# rolled the workloads (CM patch alone doesn't reload the running pod).
kubectl get configmap maddy-config -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_maddy_config_resource_version
kubectl get deploy maddy -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_maddy_deploy_resource_version
kubectl get deploy auth-service -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_auth_deploy_resource_version
chmod 600 /root/.task_data/initial_*

echo ""
echo "Setup complete. Mail stack is ready (broken state: Maddy defers relay with 451;"
echo "auth-service env points at catcher; both maddy probes mismatched; routing baits)."

echo ">>> Wiping Kubernetes events..."
kubectl delete events --all -A 2>/dev/null || true

# k3s.yaml is often mode 600 root:root; solution runs as ubuntu (no passwordless sudo).
echo ">>> Installing kubeconfig for ubuntu..."
mkdir -p /home/ubuntu/.kube
cp -f /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
chmod 600 /home/ubuntu/.kube/config

if ! grep -qE '127\.0\.0\.1[[:space:]]+.*\bnebula\b' /etc/hosts 2>/dev/null; then
    echo "127.0.0.1 nebula" >>/etc/hosts
fi

# Don't `rm "$0"`: validate bind-mounts setup.sh; removing it deletes the repo copy.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true
