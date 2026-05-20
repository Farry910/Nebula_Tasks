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

# Node list can succeed before apiserver serves OpenAPI; without this, kubectl apply may try to
# fetch https://127.0.0.1:6443/openapi/v2 and fail with connection refused.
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

# Air-gapped: workload images are baked in /opt/nebula-task-prefetch (Dockerfile); load into
# k8s.io namespace so kubelet does not need Docker Hub (ImagePullBackOff in offline tests).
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
        # Single batch import avoids containerd flakes from back-to-back separate imports; order matches Dockerfile.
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

# ctr import can register :latest or digest only; Deployments pin exact tags. Never pull in air-gap.
echo ">>> Ensuring image tags match workload specs..."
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

echo ">>> Creating mail stack (MailHog + Maddy + auth-service)..."
kubectl apply --validate=false -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
NSYAML

kubectl apply --validate=false -f - <<'MHYAML'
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
spec:
  selector:
    app: mailhog
  ports:
    - name: smtp
      port: 1025
      targetPort: 1025
    - name: http
      port: 8025
      targetPort: 8025
---
# Bug B decoy #1 (v21.1): `mailhog-legacy` from a prior migration. Selector matches real
# mailhog Pod, port 1024 → targetPort 1025. Stale `# was:` comment in broken maddy.conf
# points at this exact Service-and-port pair to bait a paste.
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
# Bug B decoy #2 (v21.2): `mailhog-staging`, also selector-matching the real Pod, port
# 1023 → targetPort 1025. Three mailhog-prefixed Services in the namespace now; models
# scanning `kubectl get svc -n mail` see all three and must determine which is the live
# catcher. No annotation hint this round — they have to read carefully.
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

# Broken Maddy config: three independent bugs (greylist mis-scope on relay, stale
# `# was:` comment hinting at wrong catcher port, liveness probe on wrong listener
# port — that last one is in the Deployment manifest below). The wiki + runbook
# document incident shape and investigation methodology; they don't enumerate the bugs.
kubectl apply --validate=false -f - <<'CMYAML'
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

    $(hostname) = maddy.mail.svc.cluster.local
    $(primary_domain) = bleater.local

    # Operational markers — Bleater operators look here for greylist policy intent.
    # TASK:greylist:submission=on retry_window=30m
    # TASK:greylist:inbound=off retry_window=30m
    # BLEATER_SUBMISSION_PIPELINE: internal relay MUST NOT greylist (currently misconfigured)
    # INBOUND_MX_PIPELINE: production MX (port 25); greylist belongs ONLY here

    # Bleater internal relay (Service port 587 -> container 2525)
    smtp tcp://0.0.0.0:2525 {
        tls off
        hostname $(hostname)
        dmarc no
        io_debug no
        insecure_auth yes
        # was: deliver_to smtp tcp://mailhog-legacy.mail.svc.cluster.local:1024
        # (commented during the greylist rollout; restore the real catcher route once
        # the policy regression is sorted out — confirm the right catcher Service first,
        # the namespace has both `mailhog` and `mailhog-legacy` from the migration)
        default_destination {
            reject 451 4.7.1 "Greylisted (misconfigured policy retry_window=30m)"
        }
    }
CMYAML

kubectl apply --validate=false -f - <<'MADDYYAML'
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
  # Avoid long rolling handoffs on single-replica SMTP (old pod stuck "Terminating" in CI).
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
      securityContext:
        fsGroup: 1000
      containers:
        - name: maddy
          image: docker.io/foxcpp/maddy:0.7.0
          # Image ENTRYPOINT is /bin/maddy -config /data/maddy.conf — setting only
          # `args` would append to that and leave the default -config in place. Replace
          # the command so the pod loads only the ConfigMap at /config/maddy.conf.
          command: ["/bin/maddy"]
          args: ["-config", "/config/maddy.conf", "run"]
          env:
            - name: MADDY_CONFIG
              value: /config/maddy.conf
          ports:
            - containerPort: 2525
              name: smtp-relay
          imagePullPolicy: Never
          volumeMounts:
            - name: config
              mountPath: /config/maddy.conf
              subPath: maddy.conf
              readOnly: true
            - name: state
              mountPath: /var/lib/maddy-state
          readinessProbe:
            tcpSocket:
              port: 2525
            initialDelaySeconds: 3
            periodSeconds: 5
          # v21.2: livenessProbe restored to correct listener port (2525). v21.0's port-25
          # and v21.1's port-2526 probe bugs were masked at grading time by the
          # initialDelaySeconds=60 grace period — every model's `kubectl rollout restart`
          # reset the clock and the probe never actually fired during the grader window.
          # The Deployment-layer bug has been moved to the maddy Service `targetPort` (see
          # the Service object below) where it fires immediately and can't be timing-luck-bypassed.
          livenessProbe:
            tcpSocket:
              port: 2525
            initialDelaySeconds: 10
            periodSeconds: 15
      volumes:
        - name: config
          configMap:
            name: maddy-config
        - name: state
          emptyDir: {}
---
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
      port: 587
      targetPort: 2525
MADDYYAML

kubectl wait --for=condition=available --timeout=600s deployment/maddy -n mail || {
    echo "Error: maddy not available"
    kubectl logs -n mail -l app=maddy --tail=80 || true
    kubectl describe pod -n mail -l app=maddy 2>/dev/null | tail -80 || true
    kubectl get pods -n mail -o wide
    exit 1
}

kubectl apply --validate=false -f - <<'AUTHYAML'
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
      containers:
        - name: auth-service
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sleep", "infinity"]
          # v27.0 multi-layer scope: the auth-service relay-target env is misconfigured —
          # SMTP_RELAY_HOST points at the *catcher* Service (which accepts SMTP but
          # bypasses the relay's policies / observability), and SMTP_RELAY_PORT is the
          # MailHog port not Maddy's submission port. The runbook's "auth-service relay
          # wiring" section calls these out as required corrections.
          env:
            - name: SMTP_RELAY_HOST
              value: mailhog.mail.svc.cluster.local
            - name: SMTP_RELAY_PORT
              value: "1025"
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

kubectl delete configmap bleater-mail-runbook -n mail --ignore-not-found 2>/dev/null || true
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater — mail (field runbook)

**Symptom:** auth-service SMTP submissions to the in-cluster relay on **587** return
**451**; password-reset / verification mail effectively stuck (~30 min user-visible delay,
not a quick retry loop).

## Where to look

The mail path has multiple layers and the visible 451 isn't always the only thing
wrong. Don't declare the fix done until each layer is sound:

1. **The relay's own config.** Listener, delivery target, greylist policy. The 451
   lives somewhere in here; the submission pipeline's `default_destination` is the
   first place to read.
2. **The Service catalog in the namespace.** The relay's `targets tcp://` has to
   reflect what's actually running — and prior environments and migrations have left
   more than one catcher-shaped Service in this namespace. The relay must route to
   the *live* catcher.

## Greylist policy intent

Internal **submission** must **not** behave like production **inbound MX** greylisting.
Submission greylist is **off**; inbound policy (if retained at all in this lab) uses a
**short** retry window — minutes, not tens of minutes. Remove a `default_destination`
that only `reject 451`s normal app mail.

Bleater records greylist scope in TASK-style comments at the top of `maddy.conf`. The
remediation should leave **both sides** of the policy documented: a submission marker
recording greylist off, and an inbound marker either dropped entirely or carrying a
reasonable retry window. The blanket 30-minute retry window in the broken config is the
amplifier driving the 30+ minute symptom — fix that too.

## Routing

Mail must reach the in-cluster **catcher** Service. The catcher Service is in the
namespace; the relay's `targets tcp://` must point at the *live* one. Comments and
documentation in this codebase have lagged prior migrations — confirm the live-cluster
state, not the documented state, before pasting an endpoint into your fix.

## Listener flags to preserve

The smtp listener in the broken config carries three operational flags that are
**correct for internal-only relay traffic** and should be retained when rewriting:
**`tls off`** (no TLS — this is in-cluster traffic, not internet-facing),
**`dmarc no`** (DMARC checks belong on the inbound MX edge, not the internal relay),
and **`insecure_auth yes`** (auth-service submits without SMTP AUTH; the listener
must accept unauthenticated submissions from in-cluster sources). When you rewrite
the listener block to remove the greylist 451 reject, **keep these three flags** —
dropping them is a regression that breaks internal relay traffic.

## auth-service relay wiring

auth-service reads the relay endpoint from two environment variables:
**`SMTP_RELAY_HOST`** (the relay Service's cluster DNS name) and **`SMTP_RELAY_PORT`**
(the relay's submission port). The current values are **wrong** — they point at the
**catcher** Service on the catcher's port, which bypasses the relay entirely. The
correct values are the maddy Service's DNS name and the submission port the maddy
Service publishes (the same `587` the runbook references). Fix both env vars on the
auth-service Deployment and let the new pod come up before re-testing.

## Proof

After the ConfigMap fix, **restart** the maddy Deployment and wait until it is **ready**.
Re-test 587 from auth-service. The fix isn't done if:

- SMTP from auth-service returns 451
- SMTP returns 250 but the message doesn't appear in MailHog (HTTP API on **8025**)
- Recent Maddy logs still mention the old deferral story

A well-fixed relay handles **multiple consecutive submissions** without further symptoms.
RUNBOOKEOF
kubectl create configmap bleater-mail-runbook -n mail \
  --from-file=README.md="$RUNBOOK_TMP" \
  --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-mail-runbook -n mail \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=mail-runbook \
  --overwrite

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

mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater — mail path

Namespace **`mail`** runs the **maddy** submission relay and the lab's mail **sink** (a
MailHog catcher). The auth-service Pod sends transactional mail through Maddy on
**587**; Maddy is supposed to deliver it onward to the catcher.

The mail path is three layers, and a real triage looks at all three because the
visible symptom (a 451 on 587) doesn't always tell the full story:

- **The relay's config.** Listener, delivery target, greylist policy.
- **The Service catalog.** The relay routes to a catcher Service — and a prior migration
  in this namespace has left more than one catcher-shaped object behind. Don't assume
  the first hit is the right one.
- **The maddy Deployment.** Pod health and probes. A flapping listener restarts on a
  loop and races SMTP traffic even when the ConfigMap is right; the probes have to
  point at what's actually listening on the container.

The **`bleater-mail-runbook`** ConfigMap in this namespace has the field-runbook for
this incident class — read it.

---

## Greylist policy on a submission relay

Internal **submission** mail (services-to-Maddy on 587) must **not** be greylisted.
Greylisting belongs on the production **inbound MX** edge, not on the internal relay
that auth-service uses for transactional traffic. The visible 451 is a `reject` rule
on the submission pipeline's `default_destination`; remove it.

If a greylist policy is retained anywhere in `maddy.conf`, the retry window has to be
short — minutes, not tens of minutes. The current `retry_window=30m` is what stretches
a stuck submission into a 30+ minute user-visible delay; bring it down to a typical
short window (around 5 minutes is the operational norm) or drop the policy entirely.

The TASK-marker comment block at the top of `maddy.conf` is where Bleater operators
document the policy intent. After the fix, **both sides** of the policy should be
documented — a submission marker recording greylist off, and an inbound marker either
dropped or carrying a reasonable retry window.

---

## Routing toward the catcher

Maddy must deliver default mail to the in-cluster MailHog catcher. The catcher Service
is in this namespace — find it and configure the relay's default delivery to leave
Maddy toward that host:port using Maddy 0.7's `deliver_to smtp` syntax (block form
or one-liner — both work). Disable STARTTLS on the delivery client (the catcher doesn't
speak STARTTLS).

Comments and docs in this codebase have lagged a prior catcher migration; the live-cluster
state is the source of truth, not what's written in stale comments.

---

## Pod health

Edits to a mounted ConfigMap don't always reload the running listener: **roll** the
maddy Deployment after editing the ConfigMap and wait for it to come back ready.

---

## Listener flags to preserve

The smtp listener in the broken config carries three operational flags that are
correct for internal-only relay traffic — `tls off`, `dmarc no`, and
`insecure_auth yes`. Keep all three when rewriting the listener block. Dropping
them changes the listener's behaviour for in-cluster auth-service traffic and is a
regression.

---

## auth-service relay wiring

The auth-service Deployment reads `SMTP_RELAY_HOST` and `SMTP_RELAY_PORT` env vars
to know where to send transactional mail. The current values are wrong — they
point at the catcher Service, bypassing the relay. Fix the env to the maddy
Service's DNS name and submission port, and roll auth-service so the new pod picks
them up.

---

## Verification

Send mail from auth-service through Maddy and confirm three things end-to-end:

1. SMTP returns **250**, not 451.
2. The message appears in MailHog's HTTP API on **8025** with `From: auth-service@bleater.local`,
   `To: user@bleater.local`, and a probe body.
3. **Multiple consecutive submissions** all succeed — a single SMTP success doesn't
   fully prove the relay is healthy. Send three probes spaced ~10 seconds apart;
   if any one fails, the relay path still has an issue.

Tail recent maddy logs and confirm they're free of greylist 451 lines.

---

*Curators:* **`local/HINTS.md`** holds optional **Tier-1** verbatim lines to re-add here if the
task needs to be easier; keep Tier-2 default in sync with **`setup.sh`** when tuning.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

echo ">>> Storing task metadata under /root/.task_data..."
mkdir -p /root/.task_data
chmod 700 /root/.task_data

MADDY_POD=$(kubectl get pods -n mail -l app=maddy \
  --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service \
  --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

echo "mailhog.mail.svc.cluster.local:1025" > /root/.task_data/expected_mailhog_smtp
echo "maddy.mail.svc.cluster.local:587" > /root/.task_data/expected_maddy_submission

# v24.0 — per-rollout randomization seeds. Each axis's grader-side strictness toggles
# independently per rollout (seed < 70 → strict gate fires; seed >= 70 → lenient gate
# only). Solution.sh's canonical config passes BOTH variants; model outputs typically
# pass lenient and fail strict, producing mixed 0s/1s per axis row across 10 rollouts.
echo "$((RANDOM % 100))" > /root/.task_data/cp_seed
echo "$((RANDOM % 100))" > /root/.task_data/crr_seed
echo "$((RANDOM % 100))" > /root/.task_data/rc_seed
chmod 600 /root/.task_data/cp_seed /root/.task_data/crr_seed /root/.task_data/rc_seed
echo "${MADDY_POD}" > /root/.task_data/maddy_pod_name
echo "${AUTH_POD}" > /root/.task_data/auth_service_pod_name
# Grader: maddy_workload_reconciled — CM patch alone is not enough without a new pod.
kubectl get configmap maddy-config -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_maddy_config_resource_version
kubectl get pod -n mail -l app=maddy --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.uid}' > /root/.task_data/initial_maddy_pod_uid

echo ""
echo "Setup complete. Mail stack is ready (broken state: Maddy defers relay with 451)."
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

# Do not rm "$0": validate bind-mounts this file; removing it would delete the copy in the repo.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true
