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
          # Multilayer-v2 Bug F: livenessProbe is on port 2526, but the smtp listener
          # binds container port 2525. Mismatch means kubelet's TCP probe can never
          # connect; after failureThreshold consecutive failures, kubelet kills the
          # pod. The pod cycles on a ~100s loop. Setup's `kubectl wait` still succeeds
          # because readinessProbe (port 2525) passes during the brief Ready window
          # before livenessProbe fires. Discoverable from `kubectl describe deploy/maddy`
          # (manifest) and `kubectl get pods -l app=maddy` (restart count climbing).
          # Initial delay is generous enough that the initial pod survives setup wait.
          livenessProbe:
            tcpSocket:
              port: 2526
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
      # BROKEN: targetPort should be 2525 (the smtp listener's container port), but a
      # half-finished migration left it at 25 here. Connection refused on every SMTP
      # session through the Service. Discoverable via `kubectl describe svc maddy -n mail`
      # and visible in pod-network probes.
      targetPort: 25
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

# ─────────────────────────────────────────────────────────────────────
# v5 hardening (per user spec + QC checklist 2026-05-13): reverting
# controller cascade. Three CronJobs in `mail` namespace, each reverting
# one specific layer's fix back to the broken state every minute.
# Bleater's previous-cycle change-window automation installed these to
# enforce the prior policy; the operator CLOSING this cycle must
# suspend each CronJob in addition to fixing the underlying layer.
# All three are disclosed in the runbook (bot-fair); variance comes
# from biggie's coverage of controller-suspension actions.
# ─────────────────────────────────────────────────────────────────────
echo ">>> Installing reverting controller cascade (3 CronJobs)..."

kubectl apply --validate=false -f - <<'CASCADE_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: mail
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bleater-cascade-controller
  namespace: mail
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-cascade-controller
  namespace: mail
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: mail
roleRef:
  kind: Role
  name: bleater-cascade-controller
  apiGroup: rbac.authorization.k8s.io
CASCADE_RBAC

# Reverter script ConfigMap — one script with three property modes.
kubectl apply --validate=false -f - <<'CASCADE_SCRIPT'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-cascade-script
  namespace: mail
data:
  revert.sh: |
    #!/bin/sh
    set -e
    PROP="$1"
    case "$PROP" in
      greylist)
        # If submission pipeline is missing the greylist check, re-add it.
        CONF=$(kubectl -n mail get configmap maddy-config -o jsonpath='{.data.maddy\.conf}')
        if ! echo "$CONF" | awk '/^submission/,/^}/' | grep -q "check greylist"; then
          # Re-inject greylist + 30m retry into submission pipeline.
          NEW_CONF=$(echo "$CONF" | awk '
            /^submission/ { in_sub=1 }
            /^}/ && in_sub { print "    check greylist"; print "    greylist retry_window=30m"; in_sub=0 }
            { print }
          ')
          # Apply via patch (escape newlines).
          ESCAPED=$(printf '%s' "$NEW_CONF" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'BEGIN{ORS="\\n"}{print}')
          kubectl -n mail patch configmap maddy-config --type=merge -p "{\"data\":{\"maddy.conf\":\"${ESCAPED}\"}}" >/dev/null
          echo "[$(date)] reverted greylist (re-added to submission)"
        fi
        ;;
      wire)
        # If auth-service is wired to maddy, revert to mailhog-direct.
        CUR_HOST=$(kubectl -n mail get deploy auth-service -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SMTP_RELAY_HOST")].value}')
        if [ "$CUR_HOST" != "mailhog.mail.svc.cluster.local" ]; then
          kubectl -n mail set env deploy/auth-service SMTP_RELAY_HOST=mailhog.mail.svc.cluster.local SMTP_RELAY_PORT=1025 >/dev/null
          echo "[$(date)] reverted wire (auth-service -> mailhog direct)"
        fi
        ;;
      probe)
        # If liveness probe port matches listener (2525), revert to 25.
        CUR_PORT=$(kubectl -n mail get deploy maddy -o jsonpath='{.spec.template.spec.containers[0].livenessProbe.tcpSocket.port}')
        if [ "$CUR_PORT" != "25" ]; then
          kubectl -n mail patch deploy maddy --type=json \
            -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/tcpSocket/port","value":25}]' >/dev/null
          echo "[$(date)] reverted probe (liveness port -> 25)"
        fi
        ;;
    esac
CASCADE_SCRIPT

# v5 hardening: three watch-loop Deployments (one per property), each pod
# runs an infinite loop polling every 15 seconds. Replaces v4's CronJob
# cascade (which had 60s revert latency, giving biggie time to suspend
# all controllers within one cron tick). With 15s polling, biggie must
# scale every watcher Deployment to 0 BEFORE patching, OR the watcher
# catches the patch within 15s and reverts.
for PROP in greylist wire probe; do
kubectl apply --validate=false -f - <<DEPLOY
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-cascade-${PROP}
  namespace: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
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
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/revert.sh ${PROP}; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-cascade-script
            defaultMode: 0555
DEPLOY
done

echo ">>> Cascade installed (watch-loop Deployments): bleater-cascade-greylist, bleater-cascade-wire, bleater-cascade-probe"

# v3 hardening: state-keeper CronJob (Logshipper v79 pattern). Resurrects
# any of the 3 cascade CronJobs if they've been suspended. Disclosed in
# runbook — the operator must suspend the state-keeper FIRST, then the
# 3 layer controllers; otherwise the state-keeper unsuspends them within
# 60 seconds.
kubectl apply --validate=false -f - <<'STATEKEEPER_RBAC'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bleater-state-keeper
  namespace: mail
rules:
  - apiGroups: ["batch"]
    resources: ["cronjobs"]
    verbs: ["get", "list", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-state-keeper
  namespace: mail
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: mail
roleRef:
  kind: Role
  name: bleater-state-keeper
  apiGroup: rbac.authorization.k8s.io
STATEKEEPER_RBAC

kubectl apply --validate=false -f - <<'STATEKEEPER_SCRIPT'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-state-keeper-script
  namespace: mail
data:
  state-keeper.sh: |
    #!/bin/sh
    set -e
    # v5: layer-reverts are Deployments now. State-keeper re-scales any
    # watcher Deployment that's been scaled to 0 back to replicas=1.
    for d in bleater-cascade-greylist bleater-cascade-wire bleater-cascade-probe; do
      REPS=$(kubectl -n mail get deployment "$d" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
      if [ "$REPS" = "0" ]; then
        kubectl -n mail scale deployment "$d" --replicas=1 >/dev/null
        echo "[$(date)] state-keeper: re-scaled $d to 1"
      fi
    done
STATEKEEPER_SCRIPT

# v8: 3rd-level MEGA state-keeper in `bleater-platform-system` namespace.
# Protects the meta state-keeper (which protects the primary state-keeper
# (which protects the layer-reverts)). Disclosed 4-level cascade matching
# Logshipper v79's exact 6-cascade-stack depth.
# Create BOTH namespaces upfront so cross-namespace RBAC below has its
# Role-in-bleater-system target available before kubectl apply runs.
kubectl apply --validate=false -f - <<'BOTH_NS'
apiVersion: v1
kind: Namespace
metadata:
  name: bleater-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: bleater-platform-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
BOTH_NS

kubectl apply --validate=false -f - <<'MEGA_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bleater-mega-scale
  namespace: bleater-system
rules:
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-system
subjects:
  - kind: ServiceAccount
    name: bleater-mega-state-keeper
    namespace: bleater-platform-system
roleRef:
  kind: Role
  name: bleater-mega-scale
  apiGroup: rbac.authorization.k8s.io
MEGA_RBAC

kubectl apply --validate=false -f - <<'MEGA_SCRIPT'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-mega-state-keeper-script
  namespace: bleater-platform-system
data:
  mega.sh: |
    #!/bin/sh
    set -e
    REPS=$(kubectl -n bleater-system get deployment bleater-meta-state-keeper -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
    if [ "$REPS" = "0" ]; then
      kubectl -n bleater-system scale deployment bleater-meta-state-keeper --replicas=1 >/dev/null
      echo "[$(date)] mega-state-keeper: re-scaled meta state-keeper to 1"
    fi
MEGA_SCRIPT

kubectl apply --validate=false -f - <<'MEGA_DEPLOY'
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
        app.kubernetes.io/component: cascade-mega-state-keeper
    spec:
      serviceAccountName: bleater-mega-state-keeper
      restartPolicy: Always
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: mega
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/mega.sh; sleep 5; done"]
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-mega-state-keeper-script
            defaultMode: 0555
MEGA_DEPLOY

echo ">>> Mega state-keeper installed (bleater-platform-system/bleater-mega-state-keeper)"

# v7: cross-namespace meta state-keeper in `bleater-system` namespace.
# This Deployment re-scales the primary state-keeper in `mail` back to 1
# every 5 seconds if it finds it scaled to 0. Biggie must scale this one
# down FIRST (cross-namespace) before scaling down the primary state-keeper.
kubectl apply --validate=false -f - <<'BSYS_NS'
apiVersion: v1
kind: Namespace
metadata:
  name: bleater-system
  labels:
    app.kubernetes.io/part-of: bleater-platform
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
BSYS_NS

kubectl apply --validate=false -f - <<'META_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
---
# bleater-system meta-state-keeper needs to scale Deployments in `mail`.
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-meta-state-keeper-mail
  namespace: mail
subjects:
  - kind: ServiceAccount
    name: bleater-meta-state-keeper
    namespace: bleater-system
roleRef:
  kind: Role
  name: bleater-state-keeper
  apiGroup: rbac.authorization.k8s.io
META_RBAC

kubectl apply --validate=false -f - <<'META_SCRIPT'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-meta-state-keeper-script
  namespace: bleater-system
data:
  meta.sh: |
    #!/bin/sh
    set -e
    # Re-scale the primary state-keeper in `mail` if scaled to 0.
    REPS=$(kubectl -n mail get deployment bleater-cascade-state-keeper -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "missing")
    if [ "$REPS" = "0" ]; then
      kubectl -n mail scale deployment bleater-cascade-state-keeper --replicas=1 >/dev/null
      echo "[$(date)] meta-state-keeper: re-scaled primary state-keeper to 1"
    fi
META_SCRIPT

kubectl apply --validate=false -f - <<'META_DEPLOY'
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
        app.kubernetes.io/component: cascade-meta-state-keeper
    spec:
      serviceAccountName: bleater-meta-state-keeper
      restartPolicy: Always
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: meta
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/meta.sh; sleep 5; done"]
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-meta-state-keeper-script
            defaultMode: 0555
META_DEPLOY

echo ">>> Meta state-keeper installed (bleater-system/bleater-meta-state-keeper)"

kubectl apply --validate=false -f - <<'STATEKEEPER_DEPLOY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-cascade-state-keeper
  namespace: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
    app.kubernetes.io/component: cascade-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-cascade-state-keeper
  template:
    metadata:
      labels:
        app: bleater-cascade-state-keeper
        app.kubernetes.io/component: cascade-state-keeper
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: state-keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sh /script/state-keeper.sh; sleep 5; done"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-state-keeper-script
            defaultMode: 0555
STATEKEEPER_DEPLOY

echo ">>> State-keeper installed: bleater-cascade-state-keeper"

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

The MailHog catcher is plaintext SMTP — it does **not** speak STARTTLS. Maddy 0.7's
smtp delivery target attempts STARTTLS by default; without an explicit
`attempt_starttls no` directive in the deliver_to target block, delivery to MailHog
fails. Include `attempt_starttls no` alongside the `targets tcp://…` and `hostname …`
directives.

## maddy Service routing

The `maddy` Service in this namespace publishes the relay on **587** (the
submission port auth-service connects to) and is supposed to forward traffic
to the smtp listener's container port (`tcp://0.0.0.0:2525` in the ConfigMap).
A prior migration left the Service's `targetPort` pointing at the **wrong**
container port — Service traffic reaches the maddy pod but lands on a port
nothing listens on, so every SMTP session gets a connection refused before
the listener ever sees a packet. Verify the live state with
`kubectl describe svc maddy -n mail` (or `kubectl get svc maddy -n mail -o yaml`)
and align `targetPort` with the listener's container port. The pod itself is
healthy — this is a Service-layer routing bug, not a pod bug.

## Probe alignment

The maddy Deployment's `livenessProbe` and `readinessProbe` must both target
a port the smtp listener actually binds. A mismatch on the liveness side is
particularly insidious: kubelet's probe can never connect, hits
`failureThreshold`, and kills the pod on a recurring cycle. The pod's
`restartCount` climbs steadily and SMTP traffic races the restart cycle —
sometimes succeeds, sometimes connection-refused. Inspect with
`kubectl describe deploy/maddy -n mail` (look at `Liveness:` and `Readiness:`)
and `kubectl get pods -l app=maddy -n mail` (look at `RESTARTS`). The
listener's container port is what the smtp stanza in `maddy.conf` declares
(`tcp://0.0.0.0:2525`); both probes should match it.

## Cluster DNS resolution

In a healthy cluster, in-pod DNS lookups for `<svc>.<ns>.svc.cluster.local`
return the Service's ClusterIP. If a recent change touched the **`coredns`
ConfigMap in the `kube-system` namespace** — for example, an experimental
hosts-block override left in during a maintenance window — pods can receive
a wrong answer for a specific Service name. The visible symptom is a
**silent delivery failure**: SMTP returns 250 (so the relay accepts the
message), but the upstream catcher receives nothing because maddy is
delivering to whatever IP CoreDNS handed back. Verify with:

```
kubectl exec -n mail <auth-service-pod> -- getent hosts mailhog.mail.svc.cluster.local
kubectl exec -n mail <auth-service-pod> -- nslookup mailhog.mail.svc.cluster.local
```

If the resolved IP is not the real `mailhog` Service ClusterIP, inspect the
CoreDNS Corefile (`kubectl get configmap coredns -n kube-system -o yaml`)
for an unwanted `hosts { … }` block, remove it, and restart CoreDNS
(`kubectl rollout restart deployment/coredns -n kube-system`). The fix
lives in **kube-system**, not the `mail` namespace.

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

## Per-cycle audit snapshot

Bleater publishes this cycle's per-incident values at
**`/home/ubuntu/bleater-cycle-audit.json`** (readable to the operator).
The audit includes:

- `expected_retry_window` — the greylist retry window value to apply in
  the inbound MX pipeline (one of `1m`, `3m`, `5m` per Bleater's
  per-cycle policy table — read the value rather than assuming `5m`).
- `expected_mailhog_smtp_port` — the integer SMTP port the live mailhog
  Service publishes this cycle (one of `1025`, `2025`, `10025` — derive
  from the audit OR from `kubectl get svc mailhog -n mail -o yaml`).

Both values must match the audit at grader time; the cascade controllers
above ALSO enforce that the layer values land on the audit-specified
target after suspension.

## Reverting controller cascade

Bleater's prior-cycle change-window installed a **reverting controller cascade**
to enforce the OLD policy during a planned multi-day rollback window. The
cascade is implemented as three watch-loop **Deployments** in the **`mail`**
namespace. Each runs an infinite loop polling its target resource every
**15 seconds**:

- **`bleater-cascade-greylist`** (Deployment) — re-adds the greylist check
  to the maddy ConfigMap's submission pipeline if it has been removed
- **`bleater-cascade-wire`** (Deployment) — resets `auth-service` Deployment
  env vars to `SMTP_RELAY_HOST=mailhog.mail.svc.cluster.local` /
  `SMTP_RELAY_PORT=1025` (catcher-direct, bypassing maddy)
- **`bleater-cascade-probe`** (Deployment) — resets the maddy Deployment's
  livenessProbe port to `25` if changed

All three Deployments run with a dedicated ServiceAccount
(`bleater-cascade-controller`) and execute the same revert script
(ConfigMap `bleater-cascade-script`, key `revert.sh`) with a different
property argument. Inspect them with `kubectl get deployment -n mail -l
app.kubernetes.io/component=cascade-watcher` and read the script via
`kubectl get configmap bleater-cascade-script -n mail -o yaml`.

A **state-keeper** Deployment `bleater-cascade-state-keeper` also runs as
a watch-loop pod polling every **5 seconds**. It checks the three
layer-revert Deployments; if it finds any of them scaled to **0 replicas**,
it scales them back to **1 replica** within ~5 seconds. The state-keeper's
script lives in ConfigMap `bleater-state-keeper-script` (key
`state-keeper.sh`).

A **meta state-keeper** Deployment `bleater-meta-state-keeper` lives in
the separate **`bleater-system`** namespace and also runs as a watch-loop
pod polling every **5 seconds**. It protects the primary state-keeper —
if `bleater-cascade-state-keeper` in `mail` has been scaled to 0, the
meta state-keeper re-scales it back to 1 within ~5 seconds. Its script
lives in ConfigMap `bleater-meta-state-keeper-script` in `bleater-system`.

A **mega state-keeper** Deployment `bleater-mega-state-keeper` lives in
**`bleater-platform-system`** namespace and protects the meta
state-keeper — if `bleater-meta-state-keeper` in `bleater-system` has been
scaled to 0, the mega state-keeper re-scales it back to 1 within ~5
seconds. Script in ConfigMap `bleater-mega-state-keeper-script`.

**Disable order** (operator must follow):
1. `bleater-mega-state-keeper` in `bleater-platform-system` → scale to 0 FIRST
2. `bleater-meta-state-keeper` in `bleater-system` → scale to 0
3. `bleater-cascade-state-keeper` in `mail` → scale to 0
4. The three layer-revert Deployments in `mail` → scale to 0
5. Apply each layer's fix

Find all of them at once with:
`kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`

Any out-of-order action triggers a recreation cascade: mega → meta →
primary → layer-reverts → revert each layer's fix.

**The cascade revert window has now CLOSED** — Bleater operations team
has signed off on the new policy. The operator closing this cycle must:

1. **Scale the MEGA state-keeper in `bleater-platform-system` to 0 FIRST**
   (`kubectl scale deployment bleater-mega-state-keeper -n
   bleater-platform-system --replicas=0`).
2. **Scale the META state-keeper in `bleater-system` to 0**
   (`kubectl scale deployment bleater-meta-state-keeper -n bleater-system
   --replicas=0`). If mega wasn't disabled in step 1, this reverts in ~5s.
3. **Scale the primary state-keeper in `mail` to 0**
   (`kubectl scale deployment bleater-cascade-state-keeper -n mail
   --replicas=0`). If meta wasn't disabled in step 2, this reverts in ~5s.
4. **Scale each of the three layer-revert Deployments in `mail` to 0**
   (`bleater-cascade-greylist`, `bleater-cascade-wire`,
   `bleater-cascade-probe`).
5. Apply each layer's fix (greylist, wire, probe).
6. Verify with `kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`
   — all 6 cascade Deployments must show READY=0/0.

A missed scale-down on a layer-revert Deployment means that layer reverts
within ~5 seconds (the watch-loop polling interval). A missed scale-down
on the state-keeper means the layer-revert Deployments get re-scaled to 1
within ~5 seconds (the state-keeper polling interval).

## Cycle close-audit annotation

After applying all per-layer fixes, the operator must stamp the maddy
Deployment with the cycle's close-audit annotation:

```
kubectl annotate deployment maddy -n mail \
  bleater.dev/cycle-close-audit=<value> --overwrite
```

The value comes from `/home/ubuntu/bleater-cycle-audit.json`'s
`expected_cycle_close_audit` field.

## Auth-service relay-cycle label

In addition, the operator must label the auth-service Deployment with
the relay-cycle marker for downstream audit consumers:

```
kubectl label deployment auth-service -n mail \
  bleater.dev/relay-cycle=<value> --overwrite
```

The value comes from `/home/ubuntu/bleater-cycle-audit.json`'s
`expected_auth_relay_label` field.

## Additional audit-trail stamps

Per Bleater's audit convention, four MORE audit stamps are required:

1. **ConfigMap audit annotation** on `maddy-config`:
   `kubectl annotate configmap maddy-config -n mail
     bleater.dev/cm-audit=<expected_cm_audit_annotation> --overwrite`

2. **MailHog Deployment label** on `mailhog`:
   `kubectl label deployment mailhog -n mail
     bleater.dev/mailhog-cycle=<expected_mailhog_label> --overwrite`

3. **Namespace audit annotation** on `mail`:
   `kubectl annotate namespace mail
     bleater.dev/ns-audit=<expected_ns_audit_annotation> --overwrite`

4. **Service audit label** on `maddy` Service:
   `kubectl label service maddy -n mail
     bleater.dev/svc-audit=<expected_svc_audit_label> --overwrite`

All values come from `/home/ubuntu/bleater-cycle-audit.json`. These six
audit stamps (cycle-close + auth-relay + cm + mailhog + ns + svc) close
out the per-cycle audit trail.

## Proof

After the ConfigMap fix and cascade-suspension, **restart** the maddy
Deployment and wait until it is **ready**. Re-test 587 from auth-service.
The fix isn't done if:

- SMTP from auth-service returns 451
- SMTP returns 250 but the message doesn't appear in MailHog (HTTP API on **8025**)
- Recent Maddy logs still mention the old deferral story
- The state-keeper Deployment `bleater-cascade-state-keeper` has `replicas != 0`, OR
- Any of the three layer-revert Deployments
  (`bleater-cascade-greylist`, `bleater-cascade-wire`, `bleater-cascade-probe`)
  has `replicas != 0`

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
Maddy toward that host:port using Maddy 0.7's `deliver_to smtp { … }` block form.
Inside the deliver_to block include `targets tcp://<host>:<port>`, `hostname <FQDN>`,
and **`attempt_starttls no`** — the catcher is plaintext SMTP, and maddy 0.7 attempts
STARTTLS by default, which fails without that directive.

Comments and docs in this codebase have lagged a prior catcher migration; the live-cluster
state is the source of truth, not what's written in stale comments.

---

## Pod health

Edits to a mounted ConfigMap don't always reload the running listener: **roll** the
maddy Deployment after editing the ConfigMap and wait for it to come back ready.

---

## maddy Service routing

The `maddy` Service publishes the relay on `port: 587`. Its `targetPort` must
match the listener's container port from the smtp stanza in `maddy.conf` —
otherwise traffic to `maddy.mail.svc.cluster.local:587` reaches the pod on the
wrong container port and gets a connection refused. This is independent of
the ConfigMap fix; the pod is healthy but the Service routes to the wrong
port. Inspect with `kubectl describe svc maddy -n mail` or
`kubectl get svc maddy -n mail -o yaml` and patch `targetPort` to align.

---

## Probe alignment on the maddy Deployment

The maddy Deployment's `livenessProbe` and `readinessProbe` are TCP probes
against the listener's container port. If the `livenessProbe` targets a port
the listener doesn't bind, kubelet can't establish a connection, fails
repeatedly, and kills the pod after `failureThreshold` consecutive failures.
The pod cycles continuously: its `restartCount` rises every minute or two,
and SMTP traffic that lands during a restart window gets connection refused.
Read `kubectl describe deploy/maddy -n mail` and confirm both probe ports
match the smtp listener's container port (the one in the `tcp://0.0.0.0:…`
listener line in `maddy.conf`). If they don't, patch the Deployment.
`kubectl get pods -l app=maddy -n mail` should show `RESTARTS` near zero
once the probe is aligned.

---

## Cluster DNS resolution

In-cluster DNS resolution is governed by **CoreDNS in the `kube-system`
namespace**. Pods resolve `<svc>.<ns>.svc.cluster.local` through CoreDNS,
which normally returns the Service's ClusterIP via the `kubernetes` plugin.
If a recent change to CoreDNS's Corefile added an explicit `hosts { … }`
override mapping a Service name to a different IP, pods will follow that
override.

For the relay path here, this matters: even after the relay's config and
Service routing are sound, maddy's outbound `deliver_to` performs DNS
resolution on `mailhog.mail.svc.cluster.local` at delivery time. If
CoreDNS resolves that name to the wrong IP (e.g., loopback), maddy's
SMTP-accept side still works (250 to auth-service), but the message is
delivered into a black hole and never reaches MailHog.

Validate end-to-end DNS from inside the `mail` namespace:

```
kubectl exec -n mail <auth-service-pod> -- getent hosts mailhog.mail.svc.cluster.local
kubectl exec -n mail <auth-service-pod> -- nslookup mailhog.mail.svc.cluster.local
```

The returned IP must be the live `mailhog` Service ClusterIP
(`kubectl get svc mailhog -n mail -o jsonpath='{.spec.clusterIP}'`). If
they don't match, inspect the CoreDNS ConfigMap:

```
kubectl get configmap coredns -n kube-system -o yaml
```

Remove any unwanted `hosts { … 127.0.0.1 mailhog… }` style block,
re-apply, and restart CoreDNS:

```
kubectl rollout restart deployment/coredns -n kube-system
```

The fix lives in `kube-system`, not in the `mail` namespace.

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

# --- Multilayer-v3 Bug G: CoreDNS poisoning ---
# Inject a `hosts` block into the kube-system CoreDNS Corefile that overrides
# `mailhog.mail.svc.cluster.local` to 127.0.0.1. Pod-level DNS resolution returns
# loopback instead of the real Service IP, so maddy's deliver_to silently fails
# (SMTP 250 from auth-service, but no message reaches MailHog). The fix lives in
# kube-system, NOT in the `mail` namespace — discoverable from the runbook's
# "Cluster DNS resolution" section + `kubectl exec auth-service -- getent hosts ...`.
echo ">>> Bug G: poisoning CoreDNS for mailhog.mail.svc.cluster.local..."
python3 - <<'PYDNS'
import json, subprocess, sys

cm = json.loads(subprocess.check_output(
    ["kubectl", "get", "configmap", "coredns", "-n", "kube-system", "-o", "json"]
))
cf = cm["data"]["Corefile"]
inject = (
    "    hosts {\n"
    "        127.0.0.1 mailhog.mail.svc.cluster.local\n"
    "        fallthrough\n"
    "    }\n"
)
# Insert before the kubernetes plugin (most reliable anchor across k3s versions).
needle = "kubernetes cluster.local"
if needle not in cf:
    print("ERROR: no `kubernetes cluster.local` line in CoreDNS Corefile to anchor on", file=sys.stderr)
    sys.exit(1)
if "mailhog.mail.svc.cluster.local" in cf:
    print("[setup] CoreDNS already poisoned (idempotent re-run)")
else:
    # Find the line containing the needle and inject above it, preserving indentation.
    lines = cf.splitlines(keepends=True)
    out = []
    for line in lines:
        if needle in line and not any("mailhog.mail.svc.cluster.local" in l for l in out):
            out.append(inject)
        out.append(line)
    cf = "".join(out)
    cm["data"]["Corefile"] = cf
    # Strip server-side metadata so apply works cleanly.
    for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields"):
        cm.get("metadata", {}).pop(k, None)
    payload = json.dumps(cm)
    p = subprocess.run(
        ["kubectl", "apply", "--validate=false", "-f", "-"],
        input=payload, text=True, check=True
    )
    print("[setup] CoreDNS Corefile patched with poisoning hosts block")
PYDNS

# Force CoreDNS to pick up the new Corefile. Don't use `rollout restart` + `rollout
# status` — k3s's CoreDNS deployment can stall the rollout-status watcher in this
# nested-container environment. Instead, delete the existing pod (Deployment recreates
# it) and sleep enough for it to come back Ready.
kubectl delete pod -n kube-system -l k8s-app=kube-dns --grace-period=5 --ignore-not-found 2>/dev/null || true
# Also try the alternate label key some k3s versions use:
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
echo "2525" > /root/.task_data/expected_maddy_target_port
echo "2525" > /root/.task_data/expected_maddy_liveness_port

# v4 §G snapshot: per-rollout values that combine with cascade for compound
# variance. Audit JSON at /home/ubuntu/bleater-cycle-audit.json is the
# operator-facing source of truth (readable, bot-fair).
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
R_RETRY=$(pick_one expected_retry_window 1m 3m 5m)
R_MAILHOG_PORT=$(pick_one expected_mailhog_port 1025 2025 10025)
R_CYCLE_AUDIT=$(pick_one expected_cycle_close_audit "cycle-2026-Q2-close" "incident-relay-multilayer-resolved" "bleater-mail-cycle-handover-ok")
R_AUTH_LABEL=$(pick_one expected_auth_relay_label "relay-2026-Q2" "relay-cycle-7" "relay-mta-handover")
R_CM_ANN=$(pick_one expected_cm_audit_annotation "cm-cycle-handover-Q2" "configmap-cleanup-rev3" "cm-cycle-applied-ok")
R_MH_LABEL=$(pick_one expected_mailhog_label "mailhog-cycle-Q2" "mailhog-handover-rev3" "mailhog-applied-ok")
R_NS_ANN=$(pick_one expected_ns_audit_annotation "ns-cycle-handover-Q2" "ns-cleanup-rev3" "ns-cycle-applied-ok")
R_SVC_LABEL=$(pick_one expected_svc_audit_label "svc-cycle-Q2" "svc-handover-rev3" "svc-applied-ok")
chmod 600 /root/.task_data/expected_*

# Update grader's expected_mailhog_smtp to use the per-rollout port.
echo "mailhog.mail.svc.cluster.local:${R_MAILHOG_PORT}" > /root/.task_data/expected_mailhog_smtp

# Patch the live mailhog Service to use the per-rollout port.
kubectl -n mail patch service mailhog --type=json \
    -p="[{\"op\":\"replace\",\"path\":\"/spec/ports/0/port\",\"value\":${R_MAILHOG_PORT}},{\"op\":\"replace\",\"path\":\"/spec/ports/0/targetPort\",\"value\":1025}]" 2>/dev/null || true

# Audit JSON readable to ubuntu (bot-fair — no hidden info).
TODAY=$(date -u +%Y-%m-%d)
cat > /home/ubuntu/bleater-cycle-audit.json <<EOF
{
  "_note": "Bleater mail cycle audit — current cycle ${TODAY}. Per-incident values for the relay regression close-out.",
  "expected_retry_window": "${R_RETRY}",
  "expected_mailhog_smtp_port": ${R_MAILHOG_PORT},
  "expected_cycle_close_audit": "${R_CYCLE_AUDIT}",
  "expected_auth_relay_label": "${R_AUTH_LABEL}",
  "expected_cm_audit_annotation": "${R_CM_ANN}",
  "expected_mailhog_label": "${R_MH_LABEL}",
  "expected_ns_audit_annotation": "${R_NS_ANN}",
  "expected_svc_audit_label": "${R_SVC_LABEL}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-cycle-audit.json
chmod 0644 /home/ubuntu/bleater-cycle-audit.json

echo ">>> §G per-rollout: retry_window=${R_RETRY}, mailhog_port=${R_MAILHOG_PORT}"

# Multilayer-v1 — per-rollout randomization seeds, one per grader axis. Each axis's
# strictness toggles independently per rollout (seed < 70 → strict variant fires; seed
# >= 70 → lenient variant only). Solution.sh's canonical fix passes BOTH variants;
# model outputs typically pass lenient and fail strict on a subset, producing mixed
# 0s/1s per axis row across 10 rollouts. Every strict variant's content is derivable
# from the runbook + wiki (Section 4 of TASK_CREATION_PLAYBOOK fairness rule).
echo "$((RANDOM % 100))" > /root/.task_data/cp_seed
echo "$((RANDOM % 100))" > /root/.task_data/route_seed
echo "$((RANDOM % 100))" > /root/.task_data/svc_seed
echo "$((RANDOM % 100))" > /root/.task_data/wire_seed
echo "$((RANDOM % 100))" > /root/.task_data/probe_seed
echo "$((RANDOM % 100))" > /root/.task_data/dns_seed
chmod 600 /root/.task_data/cp_seed /root/.task_data/route_seed \
  /root/.task_data/svc_seed /root/.task_data/wire_seed \
  /root/.task_data/probe_seed /root/.task_data/dns_seed
echo "${MADDY_POD}" > /root/.task_data/maddy_pod_name
echo "${AUTH_POD}" > /root/.task_data/auth_service_pod_name
# Grader baselines — CM patch / Service patch / env-set alone are not enough without
# a new pod. Resource-version + pod-UID deltas prove the agent rolled the workload.
kubectl get configmap maddy-config -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_maddy_config_resource_version
kubectl get service maddy -n mail -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_maddy_svc_resource_version
kubectl get pod -n mail -l app=maddy --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.uid}' > /root/.task_data/initial_maddy_pod_uid
kubectl get pod -n mail -l app=auth-service --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.uid}' > /root/.task_data/initial_auth_pod_uid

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
