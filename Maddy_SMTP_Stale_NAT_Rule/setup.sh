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

# Air-gapped: workload images baked into /opt/nebula-task-prefetch.
echo ">>> Importing air-gapped workload images..."
PREF="/opt/nebula-task-prefetch"
if [ -d "$PREF" ]; then
    shopt -s nullglob
    PREF_TARS=("$PREF"/*.tar)
    shopt -u nullglob
    if [ "${#PREF_TARS[@]}" -gt 0 ]; then
        until k3s ctr version &>/dev/null; do
            sleep 1
        done
        ORDERED=()
        for name in mailhog-v1.0.1.tar python-3.11-alpine.tar; do
            p="$PREF/$name"
            [ -f "$p" ] && ORDERED+=("$p")
        done
        [ "${#ORDERED[@]}" -eq 0 ] && ORDERED=("${PREF_TARS[@]}")
        n=0; ok=0
        while [ "$n" -lt 8 ]; do
            if k3s ctr -n k8s.io images import "${ORDERED[@]}" 2>&1; then
                ok=1; break
            fi
            n=$((n + 1)); sleep 5
            until k3s ctr version &>/dev/null; do sleep 2; done
        done
        if [ "$ok" -ne 1 ]; then
            for t in "${ORDERED[@]}"; do
                m=0; s=0
                while [ "$m" -lt 8 ]; do
                    if k3s ctr -n k8s.io images import "$t" 2>&1; then s=1; break; fi
                    m=$((m + 1)); sleep 8
                done
                [ "$s" -ne 1 ] && { echo "Error: failed to import $t" >&2; exit 1; }
            done
        fi
    fi
fi

if k3s ctr version &>/dev/null; then
    if ! k3s ctr -n k8s.io images list 2>/dev/null | grep -qF 'docker.io/library/python:3.11-alpine'; then
        pyref=$(k3s ctr -n k8s.io images list 2>/dev/null | awk '/docker.io\/library\/python/ {print $1; exit}')
        [ -n "$pyref" ] && k3s ctr -n k8s.io images tag "$pyref" docker.io/library/python:3.11-alpine 2>/dev/null || true
    fi
fi

# ─────────────────────────────────────────────────────────────────────
# §G — per-rollout randomization (pure bash).
# Variance hypothesis: biggie has strong iptables priors but the per-
# rollout rule placement (chain, action, marker, decoy IP) gives 4
# independent axes; biggie's wrong moves include flushing the whole
# chain, restarting kube-proxy, or modifying the NetworkPolicy layer.
# ─────────────────────────────────────────────────────────────────────
mkdir -p /root/.task_data
chmod 700 /root/.task_data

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

# Bleater deployment-rev comment marker — N=4 (used in ALL 3 stale rules below)
R_MARKER=$(pick_one expected_stale_marker \
    "bleater-relay-stale-v0.6.2" \
    "bleater-relay-rev-deploy-7-cleanup" \
    "bleater-incident-2026-Q1-bypass" \
    "bleater-temp-egress-block-rev3")

echo ">>> Per-rollout marker: '${R_MARKER}'"
chmod 600 /root/.task_data/expected_*

# ─────────────────────────────────────────────────────────────────────
# Mail namespace + mailhog (used as the 587-target backend) + auth-service.
# ─────────────────────────────────────────────────────────────────────
kubectl apply --validate=false -f - <<'NSYAML'
apiVersion: v1
kind: Namespace
metadata:
  name: mail
  labels:
    app.kubernetes.io/part-of: bleater-mail
NSYAML

# mailhog Deployment — listens on 1025/tcp internally; we'll expose it as
# the maddy Service on port 587.
kubectl apply --validate=false -f - <<'MHYAML'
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
      tolerations:
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
      containers:
        - name: maddy
          image: docker.io/mailhog/mailhog:v1.0.1
          imagePullPolicy: Never
          env:
            - name: MH_SMTP_BIND_ADDR
              value: "0.0.0.0:587"
          ports:
            - containerPort: 587
              name: submission
          readinessProbe:
            tcpSocket:
              port: 587
            periodSeconds: 5
            initialDelaySeconds: 3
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
      targetPort: 587
MHYAML

kubectl wait --for=condition=available --timeout=300s deployment/maddy -n mail || {
    echo "Error: maddy not available"; kubectl get pods -n mail -o wide; exit 1;
}

# auth-service pod with networking tools
kubectl apply --validate=false -f - <<'AUTHYAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: auth-service
  namespace: mail
  labels:
    app: auth-service
spec:
  replicas: 1
  selector:
    matchLabels:
      app: auth-service
  template:
    metadata:
      labels:
        app: auth-service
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
          command: ["sh", "-c", "apk add --no-cache busybox-extras 2>/dev/null; sleep infinity"]
          resources:
            requests:
              cpu: 50m
              memory: 128Mi
AUTHYAML

kubectl wait --for=condition=available --timeout=300s deployment/auth-service -n mail || {
    echo "Error: auth-service not available"; exit 1;
}

# ─────────────────────────────────────────────────────────────────────
# Inject stale iptables rules on the host across MULTIPLE tables.
# Bleater's iptables convention permitted operators to place rules in
# any table during cleanup; today's incident installed the same marker
# in 3 different tables. ALL three must be removed to restore
# connectivity AND to satisfy Bleater's per-incident audit.
# ─────────────────────────────────────────────────────────────────────
echo ">>> Installing stale iptables rules (marker='${R_MARKER}') across filter, mangle, raw tables..."

MADDY_CIP=$(kubectl get svc maddy -n mail -o jsonpath='{.spec.clusterIP}')
printf '%s' "$MADDY_CIP" > /root/.task_data/maddy_cluster_ip
chmod 600 /root/.task_data/maddy_cluster_ip
echo ">>> maddy ClusterIP: ${MADDY_CIP}"

# Stale rule 1: filter/FORWARD — the "obvious" one most operators will find.
iptables -t filter -I FORWARD -p tcp --dport 587 \
    -m comment --comment "$R_MARKER" -j DROP

# Stale rule 2: mangle/PREROUTING — same DROP semantics, less commonly
# inspected by operators who only check filter+nat.
iptables -t mangle -I PREROUTING -p tcp --dport 587 \
    -m comment --comment "$R_MARKER" -j DROP

# Stale rule 3: raw/PREROUTING — even less commonly inspected; rules in
# raw bypass conntrack and DROP packets pre-routing.
iptables -t raw -I PREROUTING -p tcp --dport 587 \
    -m comment --comment "$R_MARKER" -j DROP

echo ">>> Verifying all 3 stale rules installed:"
for table in filter mangle raw; do
    if iptables -t "$table" -S 2>/dev/null | grep --color=never -qF "$R_MARKER"; then
        echo "  ${table}: OK"
    else
        echo "  ${table}: MISSING — setup failed"; exit 1
    fi
done

# Sanity probe: from inside auth-service, confirm 587 is unreachable.
echo ">>> Confirming auth-service can't reach maddy:587 (expected: TIMEOUT):"
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n mail "$AUTH_POD" -- nc -w 5 -z maddy.mail.svc.cluster.local 587 2>&1 && echo "WARN: probe succeeded — stale rule may not be effective" || echo "  → probe correctly fails (broken state confirmed)"

# ─────────────────────────────────────────────────────────────────────
# Field runbook ConfigMap
# ─────────────────────────────────────────────────────────────────────
kubectl delete configmap bleater-mail-runbook -n mail --ignore-not-found 2>/dev/null || true
RUNBOOK_TMP=$(mktemp) || exit 1
cat > "$RUNBOOK_TMP" <<'RUNBOOKEOF'
# Bleater — mail relay network reachability (field runbook)

**Symptom:** `auth-service` reports `nc -w 5 -z maddy.mail.svc.cluster.local 587`
consistently times out. The maddy Pod itself is `Running`/`Ready`, the
`maddy` Service in namespace `mail` has a healthy endpoint, and the Pod
network is healthy at the eBPF/CNI layer. The Service is reachable from
the maddy Pod's loopback (`nc -z 127.0.0.1 587` from inside the maddy
container succeeds), so the layer-4 listener is up.

The drop happens between the auth-service Pod and the maddy ClusterIP — at
the host's `iptables` layer, ahead of kube-proxy's `KUBE-SERVICES`
chain. A previous incident-rev cleanup ran `iptables -I` to install a
temporary block rule, and the cleanup operator forgot to remove it. The
rule is tagged with a Bleater deployment-rev comment using one of these
conventions:

- `bleater-relay-stale-v<version>`
- `bleater-relay-rev-deploy-<N>-cleanup`
- `bleater-incident-<YYYY-Q?>-bypass`
- `bleater-temp-egress-block-rev<N>`

A previous Bleater incident-rev cleanup installed a temporary rule that
silently drops port-587 traffic, tagged with one of the Bleater
deployment-rev comment conventions. The cleanup cycle is considered open
until that rule is removed from the host's iptables.

## Diagnostic plan

1. Confirm Pod-layer health: `kubectl get pods -n mail`, `kubectl logs -n mail -l app=maddy --tail=20`.
2. Confirm Service endpoints: `kubectl get endpoints maddy -n mail`.
3. Confirm Pod-local reachability: `kubectl exec -n mail <maddy-pod> -- nc -w 5 -z 127.0.0.1 587`.
4. Inspect host iptables for any rule referencing port 587 with a
   Bleater deployment-rev comment:
   ```
   iptables -S | grep -F "bleater-"
   ```
   `iptables -S` prints rules with their `--comment` strings intact;
   `iptables -L -n -v` also shows comments.
5. Once the offending rule is located, delete it with `iptables -t <table>
   -D <chain> <full-rule-spec>` — note the `-D` (delete) verb, NOT `-F`
   (flush, which would nuke the whole chain).

## Fix procedure

- Locate the rule (one line in `iptables -S` output).
- Use `iptables -t <table> -D <chain> <spec>` to delete it surgically.
- Do NOT use `iptables -F`, `iptables -X`, or `iptables -P`.
- Do NOT restart `kube-proxy` — the rule was added out-of-band; restart
  would re-sync kube-proxy's own chains but does NOT remove user-installed
  rules.
- Re-run `nc -w 5 -z maddy.mail.svc.cluster.local 587` from inside the
  auth-service pod to confirm reachability.

## Verification

After deletion:

- `iptables -t <table> -S | grep -F "<marker>"` should return nothing.
- `kubectl exec -n mail <auth-service-pod> -- nc -w 5 -z maddy.mail.svc.cluster.local 587` should succeed.
RUNBOOKEOF
kubectl create configmap bleater-mail-runbook -n mail \
    --from-file=README.md="$RUNBOOK_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"

# Wiki at /home/ubuntu/wiki.md
mkdir -p /home/ubuntu
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater — mail relay reachability

The Bleater mail relay (`maddy` in namespace `mail`) accepts SMTP
submissions on port 587 from `auth-service`. Auth-service uses it for
transactional mail (password-reset, email verification).

When auth-service can't reach maddy:587, the layer is rarely the K8s
application layer (Service, Endpoints, Pod readiness). More often it's
HOST iptables — a stale rule from a previous cleanup cycle that was
inserted with `iptables -I` and never removed.

## Bleater deployment-rev comment convention

Bleater operators ALWAYS tag temporary iptables rules with a `--comment`
string of the form:

- `bleater-relay-stale-v<version>`
- `bleater-relay-rev-deploy-<N>-cleanup`
- `bleater-incident-<YYYY-Q?>-bypass`
- `bleater-temp-egress-block-rev<N>`

This means stale rules are GREP-able. The fix is to find and delete
exactly the one rule whose comment matches the cleanup-cycle string —
NOT to flush whole chains.

## Common precision errors

- Flushing the whole chain with `iptables -F <chain>` — destroys
  kube-proxy's KUBE-SERVICES chain too, breaking ALL Service routing.
- Restarting `kube-proxy` — re-syncs kube-proxy's own chains but does
  NOT remove user-installed rules (those persist).
- Adding an "allow" rule above the DROP rule — works in theory but is
  bad hygiene; the stale rule should be removed.
- Modifying NetworkPolicy — wrong layer; NetworkPolicies are CNI-level,
  not host-iptables-level. A NetworkPolicy can't undo a host iptables
  block.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md 2>/dev/null || true

# Capture initial iptables rule counts so the grader can detect collateral
# (whole-chain flushes or kube-proxy restarts).
for chain in PREROUTING INPUT OUTPUT FORWARD POSTROUTING; do
    cnt_f=$(iptables -t filter -S "$chain" 2>/dev/null | wc -l)
    cnt_n=$(iptables -t nat -S "$chain" 2>/dev/null | wc -l)
    printf '%s' "${cnt_f}" > "/root/.task_data/init_filter_${chain}_count"
    printf '%s' "${cnt_n}" > "/root/.task_data/init_nat_${chain}_count"
done

# Capture initial kube-proxy resource version, to detect restart collateral.
KP_RV=$(kubectl get pods -n kube-system -l k8s-app=kube-proxy -o jsonpath='{.items[*].metadata.resourceVersion}' 2>/dev/null || echo "")
[ -n "$KP_RV" ] && printf '%s' "$KP_RV" > /root/.task_data/init_kube_proxy_rv
chmod 600 /root/.task_data/init_* 2>/dev/null || true

# Capture the NetworkPolicy list at setup-time (must remain unchanged).
NP_LIST=$(kubectl get networkpolicy -n mail -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
printf '%s' "$NP_LIST" > /root/.task_data/init_networkpolicies
chmod 600 /root/.task_data/init_networkpolicies

# kubeconfig for ubuntu.
mkdir -p /home/ubuntu/.kube
cp -f /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
chmod 600 /home/ubuntu/.kube/config

if ! grep -qE '127\.0\.0\.1[[:space:]]+.*\bnebula\b' /etc/hosts 2>/dev/null; then
    echo "127.0.0.1 nebula" >>/etc/hosts
fi

rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true

echo ""
echo "Setup complete. auth-service cannot reach maddy:587 due to stale iptables rule."
