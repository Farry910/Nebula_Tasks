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

echo ">>> Creating mail stack (MailHog + Maddy + auth-service)..."
kubectl apply -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
NSYAML

kubectl apply -f - <<'MHYAML'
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
          imagePullPolicy: IfNotPresent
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
MHYAML

kubectl wait --for=condition=available --timeout=600s deployment/mailhog -n mail || {
    echo "Error: mailhog not available after 600s"
    kubectl get pods -n mail -o wide
    kubectl describe pod -n mail -l app=mailhog 2>/dev/null | tail -80 || true
    kubectl get events -n mail --sort-by='.lastTimestamp' | tail -30 || true
    exit 1
}

# Broken Maddy config: 451 on internal relay; TASK markers for grader + runbook.
kubectl apply -f - <<'CMYAML'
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

    # ---- Operational markers (do not remove; automation may rely on them) ----
    # TASK:greylist:submission=on retry_window=30m
    # TASK:greylist:inbound=off retry_window=30m
    # BLEATER_SUBMISSION_PIPELINE: internal relay MUST NOT greylist (currently misconfigured)
    # INBOUND_MX_PIPELINE: production MX (port 25); greylist belongs ONLY here — not exposed in this lab

    # Bleater internal relay (Service port 587 -> container 2525)
    smtp tcp://0.0.0.0:2525 {
        hostname $(hostname)
        dmarc no
        io_debug no
        insecure_auth yes
        default_destination {
            reject 451 4.7.1 "Greylisted (misconfigured policy retry_window=30m)"
        }
    }
CMYAML

kubectl apply -f - <<'MADDYYAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: maddy
  namespace: mail
  labels:
    app: maddy
spec:
  replicas: 1
  selector:
    matchLabels:
      app: maddy
  template:
    metadata:
      labels:
        app: maddy
    spec:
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
          imagePullPolicy: IfNotPresent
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

kubectl apply -f - <<'AUTHYAML'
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
          imagePullPolicy: IfNotPresent
          command: ["sleep", "infinity"]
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
kubectl create configmap bleater-mail-runbook -n mail \
  --from-literal=README.md='Bleater mail relay — authoritative notes

## Symptom
auth-service receives SMTP 451 from Maddy on the **internal relay** path.

## Where configuration lives
- ConfigMap **`maddy-config`** (`mail`), key **`maddy.conf`**
- Deployment **`maddy`** (`mail`) — restart after ConfigMap changes

## Policy
- **Greylist / temporary deferral** belongs on the **inbound MX** pipeline (port **25**), not on the
  Bleater **submission / internal relay** path (Service port **587** -> workload port **2525**).
- Greylist **retry window** should be about **5 minutes**, not **30 minutes**.

## Sink
Transactional mail in this lab is delivered to **MailHog** SMTP:
**`mailhog.mail.svc.cluster.local:1025`**.

## Markers
The `maddy.conf` file includes `TASK:greylist:*` comment lines used by platform checks.
After remediation, **`TASK:greylist:submission`** should be **`off`** with no 30m window on
that path; inbound documentation should reflect a **5m** window if greylisting is enabled.
' \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap bleater-mail-runbook -n mail \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=mail-runbook \
  --overwrite

kubectl apply -f - <<'NOISEYAML'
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
# Bleater — transactional mail (Maddy)

**Start here:** ConfigMap **`bleater-mail-runbook`** in namespace **`mail`**
(`kubectl get configmap bleater-mail-runbook -n mail -o yaml`).

Operational summary:
- **Maddy** (`mail/maddy`) fronts Bleater application SMTP. **auth-service** sends mail to
  **`maddy.mail.svc.cluster.local:587`** (internal relay).
- **MailHog** (`mail/mailhog`) is the lab sink for delivered mail (SMTP **1025**, HTTP API **8025**).

If users report delayed verification mail, inspect **`maddy-config`** / **`maddy.conf`** for
mis-scoped **greylist** / **451** behavior on the **587** path and for an overly long **retry window**.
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
echo "${MADDY_POD}" > /root/.task_data/maddy_pod_name
echo "${AUTH_POD}" > /root/.task_data/auth_service_pod_name

echo ""
echo "Setup complete. Mail stack is ready (broken state: Maddy defers relay with 451)."
echo ">>> Wiping Kubernetes events..."
kubectl delete events --all -A 2>/dev/null || true

rm -f /home/ubuntu/setup.sh /setup.sh "$0" 2>/dev/null || true
