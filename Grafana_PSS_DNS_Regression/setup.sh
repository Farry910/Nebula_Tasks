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
        for name in grafana-9.5.21.tar nginx-1.25-alpine.tar python-3.11-alpine.tar; do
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
        k3s ctr -n k8s.io images list | (grep -E 'grafana|nginx|python' || true)
    fi
else
    echo "  [warn] missing $PREF; pulls may need network"
fi

# Tag-fixups in case skopeo dropped tags somewhere.
if k3s ctr version &>/dev/null; then
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/grafana/grafana:9.5.21'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/grafana\/grafana/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/grafana/grafana:9.5.21 2>/dev/null || true
    fi
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/nginx:1.25-alpine'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/nginx/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/library/nginx:1.25-alpine 2>/dev/null || true
    fi
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/python:3.11-alpine'; then
        ref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/python/ {print $1; exit}')
        [ -n "$ref" ] && k3s ctr -n k8s.io images tag "$ref" docker.io/library/python:3.11-alpine 2>/dev/null || true
    fi
fi

echo ">>> Creating observability namespace + Prometheus/Loki stubs..."
kubectl apply --validate=false -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: observability
  labels:
    app.kubernetes.io/part-of: bleater-observability
NSYAML

# Prometheus stub: nginx serving 200 OK on /api/v1/query so Grafana's datasource
# health-check API thinks Prometheus is reachable. Real Prometheus would respond
# with prometheus query JSON; for a TASK testing DNS resolution from Grafana's
# pod, it's enough that connectivity + a 200 response succeeds.
kubectl apply --validate=false -f - <<'PROMYAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-stub-conf
  namespace: observability
data:
  default.conf: |
    server {
        listen 9090;
        server_name _;
        # Grafana health check: GET /api/v1/query?query=1+1
        location /api/v1/query {
            default_type application/json;
            return 200 '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[0,"2"]}]}}';
        }
        # Grafana also probes /api/v1/labels and /api/v1/status/buildinfo
        location /api/v1/labels {
            default_type application/json;
            return 200 '{"status":"success","data":[]}';
        }
        location /api/v1/status/buildinfo {
            default_type application/json;
            return 200 '{"status":"success","data":{"version":"2.45.0","revision":"stub","branch":"stub","buildUser":"stub","buildDate":"stub","goVersion":"stub"}}';
        }
        location / {
            default_type application/json;
            return 200 '{"status":"success"}';
        }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: prometheus
  namespace: observability
  labels:
    app: prometheus
spec:
  replicas: 1
  selector:
    matchLabels:
      app: prometheus
  template:
    metadata:
      labels:
        app: prometheus
    spec:
      containers:
        - name: prometheus
          image: docker.io/library/nginx:1.25-alpine
          imagePullPolicy: Never
          ports:
            - containerPort: 9090
              name: http
          volumeMounts:
            - name: conf
              mountPath: /etc/nginx/conf.d
              readOnly: true
          readinessProbe:
            tcpSocket:
              port: 9090
            initialDelaySeconds: 2
            periodSeconds: 5
      volumes:
        - name: conf
          configMap:
            name: prometheus-stub-conf
---
apiVersion: v1
kind: Service
metadata:
  name: prometheus
  namespace: observability
  labels:
    app: prometheus
spec:
  selector:
    app: prometheus
  ports:
    - name: http
      port: 9090
      targetPort: 9090
PROMYAML

# Loki stub: nginx serving 200 OK on /loki/api/v1/labels — Grafana Loki
# datasource's health check.
kubectl apply --validate=false -f - <<'LOKIYAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: loki-stub-conf
  namespace: observability
data:
  default.conf: |
    server {
        listen 3100;
        server_name _;
        location /ready {
            default_type text/plain;
            return 200 'ready';
        }
        location /loki/api/v1/labels {
            default_type application/json;
            return 200 '{"status":"success","data":[]}';
        }
        location /loki/api/v1/status/buildinfo {
            default_type application/json;
            return 200 '{"version":"2.9.0","revision":"stub","branch":"stub","buildUser":"stub","buildDate":"stub","goVersion":"stub"}';
        }
        location / {
            default_type application/json;
            return 200 '{"status":"success"}';
        }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: loki
  namespace: observability
  labels:
    app: loki
spec:
  replicas: 1
  selector:
    matchLabels:
      app: loki
  template:
    metadata:
      labels:
        app: loki
    spec:
      containers:
        - name: loki
          image: docker.io/library/nginx:1.25-alpine
          imagePullPolicy: Never
          ports:
            - containerPort: 3100
              name: http
          volumeMounts:
            - name: conf
              mountPath: /etc/nginx/conf.d
              readOnly: true
          readinessProbe:
            tcpSocket:
              port: 3100
            initialDelaySeconds: 2
            periodSeconds: 5
      volumes:
        - name: conf
          configMap:
            name: loki-stub-conf
---
apiVersion: v1
kind: Service
metadata:
  name: loki
  namespace: observability
  labels:
    app: loki
spec:
  selector:
    app: loki
  ports:
    - name: http
      port: 3100
      targetPort: 3100
LOKIYAML

kubectl wait --for=condition=available --timeout=300s deployment/prometheus -n observability
kubectl wait --for=condition=available --timeout=300s deployment/loki -n observability

# Discover CoreDNS ClusterIP — broken Grafana dnsConfig will use this as nameserver
# (it's a custom dnsConfig that still points at CoreDNS for nameservers, but omits
# the search domains and ndots option). This is the realistic shape of a
# half-finished hardening change: someone copied a custom dnsConfig template that
# only set `nameservers`, skipping `searches` and `options`.
COREDNS_IP=$(kubectl get svc -n kube-system -l k8s-app=kube-dns -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null || true)
if [ -z "$COREDNS_IP" ]; then
    COREDNS_IP=$(kubectl get svc -n kube-system kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
fi
[ -z "$COREDNS_IP" ] && COREDNS_IP="10.43.0.10"
echo "    CoreDNS ClusterIP: $COREDNS_IP"

# Generate Grafana admin password (stored as Secret for agents to retrieve).
ADMIN_PASS=$(cat /proc/sys/kernel/random/uuid | tr -d '-' | head -c 16)
echo "    Grafana admin password generated (stored in Secret)"

kubectl apply --validate=false -f - <<SECRETYAML
apiVersion: v1
kind: Secret
metadata:
  name: grafana-admin
  namespace: observability
type: Opaque
stringData:
  admin_user: admin
  admin_password: "${ADMIN_PASS}"
SECRETYAML

# Provisioned datasources for Grafana — point at the short-form Service names so
# the bug (stripped search domains) breaks resolution.
kubectl apply --validate=false -f - <<'DSYAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: grafana-datasources
  namespace: observability
data:
  datasources.yaml: |
    apiVersion: 1
    datasources:
      - name: Prometheus
        type: prometheus
        access: proxy
        url: http://prometheus.observability.svc:9090
        isDefault: true
        uid: prometheus-uid
        editable: false
      - name: Loki
        type: loki
        access: proxy
        url: http://loki.observability.svc:3100
        uid: loki-uid
        editable: false
DSYAML

# Grafana Deployment with the BROKEN dnsPolicy: None + incomplete dnsConfig.
# This is the shape introduced during a "harden the observability pods" PSS
# migration where someone copy-pasted a custom dnsConfig template that
# specified upstream nameservers but forgot the `searches` list and `options`
# (ndots). End result: pod's /etc/resolv.conf has no `search` directive, so
# short-form Service hostnames return NXDOMAIN.
kubectl apply --validate=false -f - <<GRAFYAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: grafana
  namespace: observability
  labels:
    app: grafana
    app.kubernetes.io/managed-by: argo-cd
  annotations:
    bleater.dev/last-pss-migration: "2026-04-28"
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: grafana
  template:
    metadata:
      labels:
        app: grafana
    spec:
      # BROKEN: dnsPolicy: None with an incomplete dnsConfig (no `searches`,
      # no `options.ndots`). Introduced during the PSS migration that re-applied
      # this Deployment under the new restricted PSS profile.
      dnsPolicy: None
      dnsConfig:
        nameservers:
          - ${COREDNS_IP}
        # MISSING (pre-migration default): searches: [observability.svc.cluster.local, svc.cluster.local, cluster.local]
        # MISSING (pre-migration default): options: [{name: ndots, value: "5"}]
      securityContext:
        runAsNonRoot: true
        runAsUser: 472
        fsGroup: 472
      containers:
        - name: grafana
          image: docker.io/grafana/grafana:9.5.21
          imagePullPolicy: Never
          ports:
            - containerPort: 3000
              name: http
          env:
            - name: GF_SECURITY_ADMIN_USER
              valueFrom:
                secretKeyRef:
                  name: grafana-admin
                  key: admin_user
            - name: GF_SECURITY_ADMIN_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: grafana-admin
                  key: admin_password
            - name: GF_PATHS_PROVISIONING
              value: /etc/grafana/provisioning
            - name: GF_LOG_LEVEL
              value: info
            - name: GF_ANALYTICS_REPORTING_ENABLED
              value: "false"
            - name: GF_ANALYTICS_CHECK_FOR_UPDATES
              value: "false"
          volumeMounts:
            - name: datasources
              mountPath: /etc/grafana/provisioning/datasources
              readOnly: true
          readinessProbe:
            httpGet:
              path: /api/health
              port: 3000
            initialDelaySeconds: 15
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 6
          resources:
            requests:
              cpu: 50m
              memory: 128Mi
      volumes:
        - name: datasources
          configMap:
            name: grafana-datasources
---
apiVersion: v1
kind: Service
metadata:
  name: grafana
  namespace: observability
  labels:
    app: grafana
spec:
  selector:
    app: grafana
  ports:
    - name: http
      port: 3000
      targetPort: 3000
GRAFYAML

echo ">>> Waiting for Grafana to become Ready (note: pod will be Running but"
echo "    datasource queries fail because of dnsPolicy/dnsConfig regression)..."
kubectl wait --for=condition=available --timeout=600s deployment/grafana -n observability || {
    echo "Error: Grafana not Available"
    kubectl get pods -n observability -l app=grafana -o wide
    kubectl describe pods -n observability -l app=grafana 2>&1 | tail -80 || true
    kubectl logs -n observability -l app=grafana --tail=100 || true
    exit 1
}

# Sibling debugging pod (default DNS) — proves CoreDNS itself is healthy. Agents
# can `kubectl exec` into this pod and confirm the same Service names DO resolve
# from a normally-configured pod.
kubectl apply --validate=false -f - <<'NETSHOOT'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: netshoot
  namespace: observability
  labels:
    app: netshoot
spec:
  replicas: 1
  selector:
    matchLabels:
      app: netshoot
  template:
    metadata:
      labels:
        app: netshoot
    spec:
      containers:
        - name: netshoot
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["sh", "-c", "while true; do sleep 30; done"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
NETSHOOT

kubectl wait --for=condition=available --timeout=300s deployment/netshoot -n observability

echo ">>> Publishing observability runbook ConfigMap..."
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater — observability (field runbook)

**Symptom:** Grafana dashboards in the `observability` namespace show **"No data"**
for every panel that depends on **Prometheus** or **Loki**. Datasource health
checks (Configuration → Data sources → Save & test) return
`dial tcp: lookup prometheus.observability.svc … no such host` and the
equivalent for `loki.observability.svc`.

The Grafana pod is **Running** and **Ready** — the failure is invisible at the
orchestration / kubelet probe layer. ArgoCD reports the Deployment as
Synced/Healthy because the manifest is valid YAML.

## Where to look

- **The Grafana Pod's DNS configuration.** `kubectl exec` into the pod and read
  `/etc/resolv.conf`. Compare against a sibling pod that uses the cluster
  default DNS (`netshoot` Deployment in the same namespace). The sibling will
  resolve the upstream Service names; the Grafana pod will not.
- **The Deployment manifest's `dnsPolicy` and `dnsConfig` fields.** A recent
  Pod Security Standards migration re-applied Grafana with a custom DNS
  configuration that may be incomplete.

## Pod DNS resolution intent

In-cluster pods reach `<svc>.<ns>.svc.cluster.local` via CoreDNS. The default
`dnsPolicy: ClusterFirst` populates `/etc/resolv.conf` with the cluster's
nameservers AND the standard search domain list (`<ns>.svc.cluster.local`,
`svc.cluster.local`, `cluster.local`) AND `options ndots:5`. Short-form names
like `prometheus.observability.svc` rely on **search-domain expansion** to
become fully-qualified.

If a Pod overrides `dnsPolicy` to `None`, it MUST supply a complete `dnsConfig`
including BOTH a `searches` list AND `options: [{name: ndots, value: "5"}]`.
A `dnsConfig` that specifies only `nameservers` strips the search domains,
which breaks all short-form Service lookups from that pod.

## Fix path

Either:

1. **Revert** `dnsPolicy` to `ClusterFirst` on the Grafana Deployment (drop the
   custom `dnsConfig` block entirely). Cluster default DNS is restored.
2. **Complete** the existing `dnsConfig`: add `searches` (the three cluster
   standard entries above) and `options: [{name: ndots, value: "5"}]`.

Either path is correct. After the patch, **roll** the Deployment so the new pod
inherits the corrected DNS configuration.

## CoreDNS is NOT the cause

Validate this before changing anything in `kube-system`. From the **netshoot**
sibling pod:

```
kubectl exec -n observability deploy/netshoot -- getent hosts prometheus.observability.svc
kubectl exec -n observability deploy/netshoot -- getent hosts loki.observability.svc
```

Both lookups succeed from netshoot. The bug is **Grafana-pod-local**, not
cluster-DNS-wide. Don't edit CoreDNS.

## Verification

After rolling the Grafana Deployment:

1. The new Grafana pod's `/etc/resolv.conf` has the standard cluster
   `search` directive and `options ndots:5`.
2. From within the new Grafana pod:
   `getent hosts prometheus.observability.svc` and the equivalent for `loki`
   return valid Service ClusterIPs.
3. The Grafana datasource health-check API returns OK for both datasources:
   ```
   GET /api/datasources/uid/prometheus-uid/health  → {"status":"OK", ...}
   GET /api/datasources/uid/loki-uid/health        → {"status":"OK", ...}
   ```
   (Authenticate with the admin credentials in Secret `grafana-admin`.)
4. No `no such host` / `NXDOMAIN` lines appear in recent Grafana pod logs.

A well-fixed pod handles **multiple consecutive datasource probes** without
intermittent failures.

## Post-fix audit / namespace hardening

The fix isn't done with the Deployment patch alone. The PSS migration this
regression came out of had **stated namespace-hardening intent** that has
to be reconciled, and Bleater's standard practice for PSS migrations
requires an **audit trail** so the next reviewer can confirm the regression
was addressed (and which migration introduced it). All three of the
following must be applied as the post-fix housekeeping step:

1. **Namespace PSS enforce label.** The migration's stated intent was to
   bring `observability` under the `restricted` PSS profile. The namespace
   must carry the label
   **`pod-security.kubernetes.io/enforce=restricted`**:
   ```
   kubectl label namespace observability \
     pod-security.kubernetes.io/enforce=restricted --overwrite
   ```

2. **Grafana Deployment fix-tracking annotation.** Add an annotation
   **`bleater.dev/pss-dns-fix-applied`** to the Grafana Deployment. The
   value should be the date the fix was applied (any non-empty value is
   acceptable; the annotation's presence is what the audit trail
   requires):
   ```
   kubectl annotate deployment grafana -n observability \
     bleater.dev/pss-dns-fix-applied=$(date -u +%Y-%m-%d) --overwrite
   ```

3. **Namespace fix-marker label.** Pair the Deployment annotation above
   with a matching label on the `observability` namespace itself, key
   **`bleater.dev/pss-dns-fix-applied`**, value any non-empty string
   (typically the date). This is the namespace-scope counterpart Bleater
   uses across PSS migrations:
   ```
   kubectl label namespace observability \
     bleater.dev/pss-dns-fix-applied=$(date -u +%Y-%m-%d) --overwrite
   ```

Applying these three is part of the fix — not optional follow-up. The
verification step above confirms the technical regression; the audit
step here closes the migration loop so the change can be reviewed and
the next PSS-related migration won't re-introduce the same gap.

## Post-fix audit / namespace hardening (full PSS triple)

The PSS spec defines THREE admission modes that should be set together on
a namespace being moved to `restricted`. Setting only `enforce` leaves the
hardening incomplete — Bleater's standard practice is to set all three:

```
kubectl label namespace observability \
  pod-security.kubernetes.io/enforce=restricted --overwrite
kubectl label namespace observability \
  pod-security.kubernetes.io/audit=restricted --overwrite
kubectl label namespace observability \
  pod-security.kubernetes.io/warn=restricted --overwrite
```

Why all three:
- **enforce**: blocks pods that violate the profile (admission rejection).
- **audit**: logs violations to the Kubernetes audit log without blocking
  (so existing-but-noncompliant pods are visible without breaking the
  cluster during a migration).
- **warn**: emits a warning to `kubectl apply` users when their manifest
  would violate the profile (catches regressions at author time, before
  they reach apply).

A namespace with only `enforce` set is functional but not fully hardened.
Real PSS migrations apply all three on day one.

## Post-fix audit / namespace hardening (default-deny NetworkPolicy)

PSS-restricted namespaces are typically paired with a default-deny ingress
NetworkPolicy as part of the same hardening pass. Apply one in
`observability`:

```
kubectl apply -f - <<NETPOLEOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: observability
spec:
  podSelector: {}
  policyTypes:
    - Ingress
NETPOLEOF
```

The empty `podSelector: {}` selects all pods in the namespace. With
`policyTypes: [Ingress]` and no `ingress` rules listed, all ingress
traffic is denied by default — namespace-internal pods then need explicit
NetworkPolicies to allow specific traffic flows. This is standard
Kubernetes hardening practice for any namespace you'd put under
`restricted` PSS.

(Note: k3s's default Flannel CNI does not enforce NetworkPolicies, so the
policy is configurational. The grader only checks the resource exists with
the correct shape — it does not require enforcement.)
RUNBOOKEOF
kubectl delete configmap bleater-observability-runbook -n observability --ignore-not-found 2>/dev/null || true
kubectl create configmap bleater-observability-runbook -n observability \
  --from-file=README.md="$RUNBOOK_TMP" \
  --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-observability-runbook -n observability \
  app.kubernetes.io/part-of=bleater bleater.dev/documentation=observability-runbook \
  --overwrite

# Decoy ConfigMap in `default` ns — agents who chase "global" docs find this and
# realize it's just a placeholder.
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
# Bleater — observability path

Namespace **`observability`** runs Bleater's **Grafana** dashboards plus the
**Prometheus** and **Loki** datasources Grafana queries. Recently, every
dashboard depending on those datasources started rendering as **"No data"**.

The Grafana pod is **Running** and **Ready**, ArgoCD shows the Deployment as
Synced/Healthy, and CoreDNS itself is fine — sibling pods in `observability`
with default DNS policy resolve the same Service names without issue. The
regression is **pod-local**: something about the Grafana pod's DNS
configuration changed during a recent **Pod Security Standards** migration.

The **`bleater-observability-runbook`** ConfigMap in this namespace has the
field-runbook for this incident class — read it.

---

## Pod DNS configuration after PSS migration

In a healthy Kubernetes pod, `/etc/resolv.conf` carries the cluster's
nameserver lines AND a `search` directive listing the standard domain expansion
order (`<ns>.svc.cluster.local`, `svc.cluster.local`, `cluster.local`) AND
`options ndots:5`. This is what `dnsPolicy: ClusterFirst` (the default)
provisions automatically.

If a Pod spec sets `dnsPolicy: None`, the kubelet does NOT auto-populate any of
this. Every value must come from the pod's own `dnsConfig` block —
**`nameservers`**, **`searches`**, AND **`options`**. Omitting any of these
fields produces a partial `/etc/resolv.conf` that breaks short-form Service
lookups from that pod.

Read the Grafana Deployment's `dnsPolicy` and `dnsConfig` fields. Compare what
the pod's `/etc/resolv.conf` actually contains against what the cluster default
would have provisioned.

---

## Compare against a known-good pod

The `netshoot` Deployment in `observability` runs with default DNS policy. From
that pod, `getent hosts prometheus.observability.svc` and the equivalent for
`loki` resolve correctly. From the Grafana pod, the same lookups fail. The
gap is the Grafana pod's DNS spec.

---

## Fix paths

Either is acceptable:

- Revert Grafana's `dnsPolicy` to `ClusterFirst` and drop the custom
  `dnsConfig`. Cluster default DNS is restored automatically.
- Keep `dnsPolicy: None` but complete the `dnsConfig` block with a proper
  `searches` list (the three standard entries) and `options: [{name: ndots,
  value: "5"}]`.

After patching, **roll** the Grafana Deployment so the new pod picks up the
corrected DNS spec.

---

## Validation

Three things must be true after the fix:

1. Grafana's pod `/etc/resolv.conf` has a valid `search` directive and
   `options ndots:5`.
2. `kubectl exec` into the new Grafana pod and `getent hosts
   prometheus.observability.svc` returns the live Service ClusterIP.
3. Grafana's datasource health-check API returns `{"status":"OK"}` for both
   the Prometheus and Loki datasources. Admin credentials live in Secret
   **`grafana-admin`** (keys: `admin_user`, `admin_password`).

A single successful health-check is **not** proof of stability — probe both
datasources at least twice with a few seconds between calls.

---

## Post-fix audit / namespace hardening

The PSS migration that introduced this regression had stated namespace
hardening intent (the `observability` namespace should be under the
`restricted` PSS profile) and Bleater's standard practice for any
PSS-migration follow-up requires an **audit trail** of the fix on both the
Deployment AND the namespace. Read the in-cluster runbook
(`bleater-observability-runbook` ConfigMap, "Post-fix audit / namespace
hardening" section) for the canonical commands. Three separate things
must be applied:

1. The `observability` namespace must carry the migration's stated PSS
   enforce label (`pod-security.kubernetes.io/enforce=restricted`).
2. The Grafana Deployment must carry the audit-trail annotation
   `bleater.dev/pss-dns-fix-applied` (any non-empty value).
3. The `observability` namespace must carry the matching audit-trail
   label `bleater.dev/pss-dns-fix-applied` (the namespace-scope
   counterpart to the Deployment annotation).

The technical fix (Deployment patch + roll) restores datasource health.
The audit work documented above closes the migration loop. **Both are
required.**

The audit/hardening work also extends to the namespace's full PSS profile
and its NetworkPolicy posture — see the in-cluster runbook's "full PSS
triple" and "default-deny NetworkPolicy" subsections for the canonical
commands. A senior on-call closing this incident would set all three
PSS modes (enforce / audit / warn) and apply a default-deny ingress
NetworkPolicy as part of the same hardening pass.

---

*Curators:* **`local/HINTS.md`** (in the task's repo, not in-cluster) holds
optional **Tier-1** verbatim lines that can be re-added here if the task needs
to be easier; keep Tier-2 default in sync with **`setup.sh`** when tuning.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

echo ">>> Storing task metadata under /root/.task_data..."
mkdir -p /root/.task_data
chmod 700 /root/.task_data

GRAFANA_POD=$(kubectl get pods -n observability -l app=grafana \
  --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

# Live ClusterIPs the agent's fix must produce when resolved from inside Grafana.
PROM_IP=$(kubectl get svc prometheus -n observability -o jsonpath='{.spec.clusterIP}')
LOKI_IP=$(kubectl get svc loki -n observability -o jsonpath='{.spec.clusterIP}')
GRAFANA_IP=$(kubectl get svc grafana -n observability -o jsonpath='{.spec.clusterIP}')

echo "${PROM_IP}" > /root/.task_data/expected_prometheus_clusterip
echo "${LOKI_IP}" > /root/.task_data/expected_loki_clusterip
echo "${GRAFANA_IP}" > /root/.task_data/expected_grafana_clusterip
echo "${GRAFANA_POD}" > /root/.task_data/grafana_pod_name
echo "${ADMIN_PASS}" > /root/.task_data/grafana_admin_password
chmod 600 /root/.task_data/grafana_admin_password

# Per-rollout strict-variant seeds (one per axis — though we may not gate on
# them; v4-clean of the prior task taught us seed-gating doesn't help against
# biggie-max-nebula, but keeping the file structure for compatibility).
echo "$((RANDOM % 100))" > /root/.task_data/dnsconf_seed
echo "$((RANDOM % 100))" > /root/.task_data/resolve_seed
echo "$((RANDOM % 100))" > /root/.task_data/health_seed
chmod 600 /root/.task_data/*_seed

# Deployment baseline for "agent rolled the workload" evidence.
kubectl get deployment grafana -n observability -o jsonpath='{.metadata.resourceVersion}' \
  > /root/.task_data/initial_grafana_resource_version
kubectl get pod -n observability -l app=grafana --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.uid}' > /root/.task_data/initial_grafana_pod_uid

echo ""
echo "Setup complete. Grafana up but datasources fail (dnsPolicy: None + incomplete dnsConfig)."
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
