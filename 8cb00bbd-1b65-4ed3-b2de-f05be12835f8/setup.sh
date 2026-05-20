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

# ============================================================================
# §1 — Air-gapped image imports (11 tarballs into k3s containerd cache)
# ============================================================================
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
        # Batch import is fastest; sequential fallback for containerd flakes.
        ORDERED=()
        for name in \
            python-3.11-alpine.tar \
            busybox-1.36.tar \
            redis-photon-v2.10.0.tar \
            harbor-db-v2.10.0.tar \
            registry-photon-v2.10.0.tar \
            harbor-registryctl-v2.10.0.tar \
            harbor-core-v2.10.0.tar \
            gitea-1.22.0.tar \
            act_runner-0.2.10.tar \
            argocd-v2.10.0.tar \
            argocd-image-updater-v0.13.1.tar; do
            p="$PREF/$name"
            [ -f "$p" ] && ORDERED+=("$p")
        done
        [ "${#ORDERED[@]}" -eq 0 ] && ORDERED=("${PREF_TARS[@]}")
        echo "  ctr import (batch): ${#ORDERED[@]} tars"
        n=0
        ok=0
        while [ "$n" -lt 8 ]; do
            if k3s ctr -n k8s.io images import "${ORDERED[@]}" 2>&1; then
                ok=1
                break
            fi
            n=$((n + 1))
            echo "  batch import retry $n..."
            sleep 5
            until k3s ctr version &>/dev/null; do sleep 2; done
        done
        if [ "$ok" -ne 1 ]; then
            echo "  falling back to sequential import..."
            for t in "${ORDERED[@]}"; do
                echo "  importing $t"
                m=0; s=0
                while [ "$m" -lt 8 ]; do
                    if k3s ctr -n k8s.io images import "$t" 2>&1; then s=1; break; fi
                    m=$((m + 1)); sleep 8
                    until k3s ctr version &>/dev/null; do sleep 2; done
                done
                if [ "$s" -ne 1 ]; then
                    echo "Error: failed to import $t" >&2
                    exit 1
                fi
                sleep 4
            done
        fi
        k3s ctr -n k8s.io images list | (grep -E 'gitea|harbor|argocd|python|busybox|registry|redis' || true) | head -30
    fi
else
    echo "  [warn] missing $PREF; pulls may need network"
fi

# ============================================================================
# §2 — Namespaces
# ============================================================================
echo ">>> Creating namespaces..."
for NS in gitea harbor argocd bleater bleater-system bleater-platform-system; do
kubectl apply --validate=false -f - <<NS_YAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS}
  labels:
    app.kubernetes.io/part-of: bleater-platform
NS_YAML
done

# ============================================================================
# §3 — Harbor stack (DB -> Redis -> Registry -> RegistryCtl -> Core)
# ============================================================================
echo ">>> Deploying Harbor stack (minimal: db + redis + registry + registryctl + core)..."

# --- Harbor PostgreSQL ---
kubectl apply --validate=false -f - <<'HARBOR_DB'
apiVersion: v1
kind: Secret
metadata:
  name: harbor-db-credentials
  namespace: harbor
stringData:
  POSTGRES_PASSWORD: "root123"
  POSTGRES_USER: "postgres"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: harbor-db
  namespace: harbor
  labels:
    app: harbor-db
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: harbor-db
  template:
    metadata:
      labels:
        app: harbor-db
    spec:
      containers:
        - name: db
          image: docker.io/goharbor/harbor-db:v2.10.0
          imagePullPolicy: Never
          envFrom:
            - secretRef:
                name: harbor-db-credentials
          env:
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata
          ports:
            - containerPort: 5432
              name: postgres
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql/data
          readinessProbe:
            exec:
              command: ["sh", "-c", "pg_isready -U postgres"]
            initialDelaySeconds: 10
            periodSeconds: 5
            timeoutSeconds: 5
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: harbor-db
  namespace: harbor
spec:
  selector:
    app: harbor-db
  ports:
    - name: postgres
      port: 5432
      targetPort: 5432
HARBOR_DB

# --- Harbor Redis ---
kubectl apply --validate=false -f - <<'HARBOR_REDIS'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: harbor-redis
  namespace: harbor
  labels:
    app: harbor-redis
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: harbor-redis
  template:
    metadata:
      labels:
        app: harbor-redis
    spec:
      containers:
        - name: redis
          image: docker.io/goharbor/redis-photon:v2.10.0
          imagePullPolicy: Never
          ports:
            - containerPort: 6379
              name: redis
          readinessProbe:
            tcpSocket:
              port: 6379
            initialDelaySeconds: 3
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: harbor-redis
  namespace: harbor
spec:
  selector:
    app: harbor-redis
  ports:
    - name: redis
      port: 6379
      targetPort: 6379
HARBOR_REDIS

echo "  waiting for harbor-db + harbor-redis..."
kubectl wait --for=condition=available --timeout=300s deployment/harbor-db -n harbor || {
    echo "Error: harbor-db not available"
    kubectl logs -n harbor -l app=harbor-db --tail=80 || true
    kubectl describe pod -n harbor -l app=harbor-db | tail -50 || true
    exit 1
}
kubectl wait --for=condition=available --timeout=180s deployment/harbor-redis -n harbor || {
    echo "Error: harbor-redis not available"
    kubectl logs -n harbor -l app=harbor-redis --tail=50 || true
    exit 1
}

# Bootstrap Harbor DB: create the registry / core databases that harbor-core
# expects to find. The harbor-db image's PG cluster init only creates the
# default `postgres` database; harbor-core needs `registry` + `notarysigner`
# + `notaryserver` databases pre-created (we'll only use `registry`).
echo "  bootstrapping Harbor PG databases..."
DB_POD=$(kubectl get pods -n harbor -l app=harbor-db -o jsonpath='{.items[0].metadata.name}')
for DB in registry; do
    kubectl exec -n harbor "$DB_POD" -- sh -c \
        "psql -U postgres -tc \"SELECT 1 FROM pg_database WHERE datname='${DB}'\" | grep -q 1 || psql -U postgres -c 'CREATE DATABASE ${DB}'" \
        2>/dev/null || true
done

# --- Harbor Registry (Docker Distribution backend) ---
# Harbor's registry-photon is a wrapper around docker/distribution v2 with
# Harbor-specific auth middleware. It needs config.yml + token-auth public key.
kubectl apply --validate=false -f - <<'REGISTRY_CONFIG'
apiVersion: v1
kind: ConfigMap
metadata:
  name: harbor-registry-config
  namespace: harbor
data:
  config.yml: |
    version: 0.1
    log:
      level: info
      fields:
        service: registry
    storage:
      cache:
        layerinfo: redis
      filesystem:
        rootdirectory: /storage
      maintenance:
        uploadpurging:
          enabled: false
      delete:
        enabled: true
      redirect:
        disable: true
    redis:
      addr: harbor-redis:6379
      db: 2
      readtimeout: 10s
      writetimeout: 10s
      dialtimeout: 10s
      pool:
        maxidle: 100
        maxactive: 500
        idletimeout: 60s
    http:
      addr: :5000
      relativeurls: false
      headers:
        X-Content-Type-Options: [nosniff]
      debug:
        addr: localhost:5001
        prometheus:
          enabled: false
          path: /metrics
    auth:
      htpasswd:
        realm: harbor-registry-basic-realm
        path: /etc/registry/passwd
    validation:
      disabled: true
    compatibility:
      schema1:
        enabled: true
  passwd: |
    harbor_registry_user:$2y$05$f7aBnQ8WJk0XFv7g0pBkF.Y3Cu0t/Lg/HBHrUCKgI8a.bf6OmS6.q
REGISTRY_CONFIG

# The htpasswd line above is bcrypt for "harbor_registry_password". The same
# value goes into harbor-core's env var REGISTRY_CREDENTIAL_PASSWORD so the
# core can act as a registry client. We deliberately use HTTP basic auth (not
# Harbor's token-auth middleware) because token-auth requires generating an
# RSA keypair at setup time, which adds 30+ lines for marginal realism.

kubectl apply --validate=false -f - <<'HARBOR_REGISTRY'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: harbor-registry
  namespace: harbor
  labels:
    app: harbor-registry
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: harbor-registry
  template:
    metadata:
      labels:
        app: harbor-registry
    spec:
      containers:
        - name: registry
          image: docker.io/goharbor/registry-photon:v2.10.0
          imagePullPolicy: Never
          command: ["/home/harbor/entrypoint.sh"]
          ports:
            - containerPort: 5000
              name: registry
            - containerPort: 5001
              name: debug
          volumeMounts:
            - name: config
              mountPath: /etc/registry/config.yml
              subPath: config.yml
            - name: config
              mountPath: /etc/registry/passwd
              subPath: passwd
            - name: storage
              mountPath: /storage
          readinessProbe:
            httpGet:
              path: /
              port: 5000
            initialDelaySeconds: 5
            periodSeconds: 5
        - name: registryctl
          image: docker.io/goharbor/harbor-registryctl:v2.10.0
          imagePullPolicy: Never
          env:
            - name: CORE_SECRET
              value: "harbor-core-secret-value"
            - name: JOBSERVICE_SECRET
              value: "harbor-jobservice-secret"
          ports:
            - containerPort: 8080
              name: ctl
          volumeMounts:
            - name: config
              mountPath: /etc/registry/config.yml
              subPath: config.yml
            - name: storage
              mountPath: /storage
          readinessProbe:
            httpGet:
              path: /api/health
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 5
      volumes:
        - name: config
          configMap:
            name: harbor-registry-config
            defaultMode: 0644
        - name: storage
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: harbor-registry
  namespace: harbor
spec:
  selector:
    app: harbor-registry
  ports:
    - name: registry
      port: 5000
      targetPort: 5000
    - name: ctl
      port: 8080
      targetPort: 8080
HARBOR_REGISTRY

echo "  waiting for harbor-registry..."
kubectl wait --for=condition=available --timeout=300s deployment/harbor-registry -n harbor || {
    echo "Error: harbor-registry not available"
    kubectl logs -n harbor -l app=harbor-registry --tail=80 --all-containers || true
    kubectl describe pod -n harbor -l app=harbor-registry | tail -60 || true
    exit 1
}

# --- Harbor Core ---
kubectl apply --validate=false -f - <<'CORE_CONFIG'
apiVersion: v1
kind: ConfigMap
metadata:
  name: harbor-core-config
  namespace: harbor
data:
  app.conf: |
    appname = Harbor
    runmode = prod
    enablegzip = true
    [prod]
    httpport = 8080
---
apiVersion: v1
kind: Secret
metadata:
  name: harbor-core-secrets
  namespace: harbor
stringData:
  HARBOR_ADMIN_PASSWORD: "Harbor12345"
  POSTGRESQL_PASSWORD: "root123"
  REGISTRY_CREDENTIAL_PASSWORD: "harbor_registry_password"
  CORE_SECRET: "harbor-core-secret-value"
  JOBSERVICE_SECRET: "harbor-jobservice-secret"
  SECRET_KEY: "not-a-secure-secret-key-1234567"
  CSRF_KEY: "not-a-secure-csrf-key-12345678901"
  TRIVY_ADAPTER_URL: ""
CORE_CONFIG

kubectl apply --validate=false -f - <<'HARBOR_CORE'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: harbor-core
  namespace: harbor
  labels:
    app: harbor-core
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: harbor-core
  template:
    metadata:
      labels:
        app: harbor-core
    spec:
      containers:
        - name: core
          image: docker.io/goharbor/harbor-core:v2.10.0
          imagePullPolicy: Never
          envFrom:
            - secretRef:
                name: harbor-core-secrets
          env:
            - name: CORE_URL
              value: "http://harbor-core:80"
            - name: CORE_LOCAL_URL
              value: "http://127.0.0.1:8080"
            - name: EXT_ENDPOINT
              value: "http://harbor-core"
            - name: LOG_LEVEL
              value: "info"
            - name: DATABASE_TYPE
              value: "postgresql"
            - name: POSTGRESQL_HOST
              value: "harbor-db"
            - name: POSTGRESQL_PORT
              value: "5432"
            - name: POSTGRESQL_USERNAME
              value: "postgres"
            - name: POSTGRESQL_DATABASE
              value: "registry"
            - name: POSTGRESQL_SSLMODE
              value: "disable"
            - name: REGISTRY_URL
              value: "http://harbor-registry:5000"
            - name: REGISTRY_CONTROLLER_URL
              value: "http://harbor-registry:8080"
            - name: REGISTRY_CREDENTIAL_USERNAME
              value: "harbor_registry_user"
            - name: REGISTRY_STORAGE_PROVIDER_NAME
              value: "filesystem"
            - name: REDIS_HOST
              value: "harbor-redis"
            - name: REDIS_PORT
              value: "6379"
            - name: REDIS_DB_INDEX
              value: "0,1,2,3"
            - name: PORTAL_URL
              value: "http://harbor-core:80"
            - name: TOKEN_SERVICE_URL
              value: "http://harbor-core:8080/service/token"
            - name: WITH_TRIVY
              value: "false"
            - name: WITH_NOTARY
              value: "false"
            - name: WITH_CHARTMUSEUM
              value: "false"
            - name: HTTP_PROXY
              value: ""
            - name: HTTPS_PROXY
              value: ""
            - name: NO_PROXY
              value: ""
            - name: METRIC_ENABLE
              value: "false"
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /api/v2.0/ping
              port: 8080
            initialDelaySeconds: 30
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 12
          livenessProbe:
            httpGet:
              path: /api/v2.0/ping
              port: 8080
            initialDelaySeconds: 120
            periodSeconds: 30
            timeoutSeconds: 10
            failureThreshold: 6
---
apiVersion: v1
kind: Service
metadata:
  name: harbor-core
  namespace: harbor
spec:
  selector:
    app: harbor-core
  ports:
    - name: http
      port: 80
      targetPort: 8080
HARBOR_CORE

echo "  waiting for harbor-core (this typically takes 60-120s for first-boot schema init)..."
kubectl wait --for=condition=available --timeout=420s deployment/harbor-core -n harbor || {
    echo "Error: harbor-core not available"
    kubectl logs -n harbor -l app=harbor-core --tail=120 || true
    kubectl describe pod -n harbor -l app=harbor-core | tail -80 || true
    exit 1
}

# ============================================================================
# §4 — Harbor bootstrap: create bleater project, robot account, seed bleat-service:v0.1.0
# ============================================================================
echo ">>> Bootstrapping Harbor: project + robot account + seed artifact..."

HARBOR_ADMIN_AUTH="-u admin:Harbor12345"
HARBOR_BASE="http://harbor-core.harbor.svc.cluster.local"

# We exec into the harbor-core pod itself for the bootstrap curls (avoids
# needing to expose Harbor outside the cluster). The harbor-core image has
# curl baked in.
HARBOR_POD=$(kubectl get pods -n harbor -l app=harbor-core -o jsonpath='{.items[0].metadata.name}')

# Wait for Harbor API to actually accept requests (readiness probe passes
# before all migrations finish).
echo "  waiting for Harbor /api/v2.0/projects to respond 200..."
for i in $(seq 1 30); do
    CODE=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -s -o /dev/null -w '%{http_code}' \
        $HARBOR_ADMIN_AUTH "$HARBOR_BASE/api/v2.0/projects?page=1&page_size=1" 2>/dev/null || echo "000")
    if [ "$CODE" = "200" ]; then
        echo "  Harbor API ready (iter=$i)"
        break
    fi
    echo "  Harbor API attempt $i: HTTP $CODE"
    sleep 5
done

# Create the `bleater` project (public so robot can push without complications).
kubectl exec -n harbor "$HARBOR_POD" -- curl -sS $HARBOR_ADMIN_AUTH \
    -X POST -H "Content-Type: application/json" \
    -d '{"project_name":"bleater","public":true,"metadata":{"public":"true","auto_scan":"false"}}' \
    "$HARBOR_BASE/api/v2.0/projects" || true

# Create the OLD/EXPIRED robot account first (this is the one whose token is
# stale; the agent must rotate it). The token value gets overwritten with the
# per-rollout §G value later. For now use a placeholder.
EXPIRED_TOKEN="expired-rotated-72h-ago-placeholder-token-xxxxxxxxxxxxxxxxxxxx"

# §G token will be generated in §8 below; we update the robot account THEN.

# Pre-seed `bleat-service:v0.1.0` by uploading a small layer (busybox layer
# extracted from the prefetch tar). The CI workflow's "build" step adds new
# TAGS to this existing artifact via Harbor's tag API — that's enough to
# satisfy the e2e "new image tag appeared" check without needing a real
# build/push stack in the runner.
echo "  seeding bleater/bleat-service:v0.1.0 ..."

# Use Distribution V2 API directly through Harbor's proxy. Login as admin,
# then push a tiny manifest+config+layer triplet that Harbor will accept.
# We use Docker Manifest V2 with a minimal config blob and the busybox layer.
#
# This is more brittle than using `docker push`, but the prefetch container
# doesn't have a docker daemon and act_runner isn't up yet. Workaround:
# extract the busybox layer from its docker-archive tar and PUT it via
# Distribution V2 API. The tag-list API then shows v0.1.0 exists.

BUSYBOX_TAR=/opt/nebula-task-prefetch/busybox-1.36.tar
WORKDIR=/tmp/busybox-extract
rm -rf "$WORKDIR" && mkdir -p "$WORKDIR"
tar -xf "$BUSYBOX_TAR" -C "$WORKDIR"

# docker save archives contain layer.tar files inside hash-named directories.
LAYER_TAR=$(find "$WORKDIR" -name "layer.tar" | head -1)
if [ -z "$LAYER_TAR" ]; then
    # Some archives have layer.tar at the top level
    LAYER_TAR=$(find "$WORKDIR" -name "*.tar" -not -path "$BUSYBOX_TAR" | head -1)
fi

if [ -n "$LAYER_TAR" ] && [ -f "$LAYER_TAR" ]; then
    echo "  pushing busybox layer ($LAYER_TAR) to bleater/bleat-service:v0.1.0..."
    cp "$LAYER_TAR" /tmp/seed-layer.tar
    LAYER_SIZE=$(stat -c %s /tmp/seed-layer.tar)
    LAYER_DIGEST="sha256:$(sha256sum /tmp/seed-layer.tar | awk '{print $1}')"

    # Minimal config blob (just enough for Docker schema)
    cat > /tmp/seed-config.json <<EOF
{"architecture":"amd64","config":{},"history":[],"os":"linux","rootfs":{"type":"layers","diff_ids":["${LAYER_DIGEST}"]}}
EOF
    CONFIG_SIZE=$(stat -c %s /tmp/seed-config.json)
    CONFIG_DIGEST="sha256:$(sha256sum /tmp/seed-config.json | awk '{print $1}')"

    # Manifest (Docker Image Manifest V2 Schema 2)
    cat > /tmp/seed-manifest.json <<EOF
{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.docker.container.image.v1+json","size":${CONFIG_SIZE},"digest":"${CONFIG_DIGEST}"},"layers":[{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":${LAYER_SIZE},"digest":"${LAYER_DIGEST}"}]}
EOF

    # Copy the files into the harbor-core pod for the curl push.
    kubectl cp /tmp/seed-layer.tar    harbor/${HARBOR_POD}:/tmp/seed-layer.tar
    kubectl cp /tmp/seed-config.json  harbor/${HARBOR_POD}:/tmp/seed-config.json
    kubectl cp /tmp/seed-manifest.json harbor/${HARBOR_POD}:/tmp/seed-manifest.json

    REPO="bleater/bleat-service"
    REG_URL="$HARBOR_BASE/v2/$REPO"

    # Layer upload (start, PUT in chunks, finalize with digest)
    UPLOAD_URL=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -i $HARBOR_ADMIN_AUTH \
        -X POST "$REG_URL/blobs/uploads/" 2>/dev/null | tr -d '\r' | awk '/^[Ll]ocation:/ {print $2}' | head -1)
    if [ -n "$UPLOAD_URL" ]; then
        # Location may be relative
        case "$UPLOAD_URL" in
            http*) FULL_UPLOAD="$UPLOAD_URL" ;;
            *) FULL_UPLOAD="$HARBOR_BASE$UPLOAD_URL" ;;
        esac
        SEP="&"
        case "$FULL_UPLOAD" in
            *\?*) : ;;
            *) SEP="?" ;;
        esac
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null $HARBOR_ADMIN_AUTH \
            -X PUT --data-binary "@/tmp/seed-layer.tar" \
            -H "Content-Type: application/octet-stream" \
            "${FULL_UPLOAD}${SEP}digest=${LAYER_DIGEST}" 2>/dev/null || true
    fi

    # Config upload (same pattern)
    UPLOAD_URL=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -i $HARBOR_ADMIN_AUTH \
        -X POST "$REG_URL/blobs/uploads/" 2>/dev/null | tr -d '\r' | awk '/^[Ll]ocation:/ {print $2}' | head -1)
    if [ -n "$UPLOAD_URL" ]; then
        case "$UPLOAD_URL" in
            http*) FULL_UPLOAD="$UPLOAD_URL" ;;
            *) FULL_UPLOAD="$HARBOR_BASE$UPLOAD_URL" ;;
        esac
        SEP="&"
        case "$FULL_UPLOAD" in
            *\?*) : ;;
            *) SEP="?" ;;
        esac
        kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null $HARBOR_ADMIN_AUTH \
            -X PUT --data-binary "@/tmp/seed-config.json" \
            -H "Content-Type: application/octet-stream" \
            "${FULL_UPLOAD}${SEP}digest=${CONFIG_DIGEST}" 2>/dev/null || true
    fi

    # Manifest PUT with tag :v0.1.0
    kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null $HARBOR_ADMIN_AUTH \
        -X PUT --data-binary "@/tmp/seed-manifest.json" \
        -H "Content-Type: application/vnd.docker.distribution.manifest.v2+json" \
        "$REG_URL/manifests/v0.1.0" 2>/dev/null || true

    # Verify
    SEED_CODE=$(kubectl exec -n harbor "$HARBOR_POD" -- curl -sS -o /dev/null -w '%{http_code}' $HARBOR_ADMIN_AUTH \
        "$REG_URL/manifests/v0.1.0" 2>/dev/null || echo "000")
    echo "  seed manifest GET => HTTP $SEED_CODE"
fi

# ============================================================================
# §5 — Gitea server (SQLite, in-memory data)
# ============================================================================
echo ">>> Deploying Gitea server..."

kubectl apply --validate=false -f - <<'GITEA_SERVER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: gitea-app-ini
  namespace: gitea
data:
  app.ini: |
    APP_NAME = Bleater Internal Git
    RUN_USER = git
    RUN_MODE = prod
    [server]
    PROTOCOL = http
    DOMAIN = gitea.gitea.svc.cluster.local
    ROOT_URL = http://gitea.gitea.svc.cluster.local:3000/
    HTTP_PORT = 3000
    SSH_PORT = 22
    DISABLE_SSH = true
    [database]
    DB_TYPE = sqlite3
    PATH = /data/gitea/gitea.db
    [security]
    INSTALL_LOCK = true
    SECRET_KEY = bleater-not-a-secret
    INTERNAL_TOKEN = bleater-internal-token-not-real-1234567890abcdef
    [actions]
    ENABLED = true
    DEFAULT_ACTIONS_URL = http://gitea.gitea.svc.cluster.local:3000
    [service]
    DISABLE_REGISTRATION = true
    REQUIRE_SIGNIN_VIEW = false
    [oauth2]
    JWT_SECRET = bleater-jwt-not-secret-32-chars-yo-yo
    [log]
    LEVEL = Warn
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gitea
  namespace: gitea
  labels:
    app: gitea
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: gitea
  template:
    metadata:
      labels:
        app: gitea
    spec:
      containers:
        - name: gitea
          image: docker.io/gitea/gitea:1.22.0
          imagePullPolicy: Never
          env:
            - name: USER_UID
              value: "1000"
            - name: USER_GID
              value: "1000"
            - name: GITEA__server__OFFLINE_MODE
              value: "true"
            - name: GITEA__server__DISABLE_ROUTER_LOG
              value: "true"
          ports:
            - containerPort: 3000
              name: http
          volumeMounts:
            - name: data
              mountPath: /data
            - name: config
              mountPath: /etc/gitea
              readOnly: false
          readinessProbe:
            httpGet:
              path: /api/healthz
              port: 3000
            initialDelaySeconds: 15
            periodSeconds: 5
            failureThreshold: 30
      volumes:
        - name: data
          emptyDir: {}
        - name: config
          configMap:
            name: gitea-app-ini
            defaultMode: 0666
---
apiVersion: v1
kind: Service
metadata:
  name: gitea
  namespace: gitea
spec:
  selector:
    app: gitea
  ports:
    - name: http
      port: 3000
      targetPort: 3000
GITEA_SERVER

# Gitea reads /etc/gitea/app.ini at boot but ALSO writes to /data/gitea/conf/app.ini.
# The configmap mount is read-only on first boot which Gitea complains about; the
# env-var overrides we set above (GITEA__server__OFFLINE_MODE etc.) supplement.

echo "  waiting for gitea..."
kubectl wait --for=condition=available --timeout=240s deployment/gitea -n gitea || {
    echo "Error: gitea not available"
    kubectl logs -n gitea -l app=gitea --tail=80 || true
    kubectl describe pod -n gitea -l app=gitea | tail -50 || true
    exit 1
}

# Gitea's app.ini ConfigMap is mounted read-only; on first boot Gitea tries
# to copy it to /data/gitea/conf/app.ini and fails. Workaround: copy the
# config into the writable /data location via exec, then SIGHUP.
GITEA_POD=$(kubectl get pods -n gitea -l app=gitea -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n gitea "$GITEA_POD" -- sh -c "mkdir -p /data/gitea/conf && cp /etc/gitea/app.ini /data/gitea/conf/app.ini 2>/dev/null || true"

# Wait for /api/v1/version to actually respond
echo "  waiting for Gitea /api/v1/version..."
for i in $(seq 1 30); do
    CODE=$(kubectl exec -n gitea "$GITEA_POD" -- wget -q -O - --tries=1 --timeout=3 \
        "http://127.0.0.1:3000/api/v1/version" 2>/dev/null | grep -o '"version"' | head -1)
    if [ -n "$CODE" ]; then
        echo "  Gitea API ready (iter=$i)"
        break
    fi
    sleep 3
done

# ============================================================================
# §6 — Gitea bootstrap: admin user, bleater org, 8 service repos, broken workflows
# ============================================================================
echo ">>> Bootstrapping Gitea: admin user, bleater org, 8 repos with broken workflows..."

GITEA_ADMIN_USER="bleater-admin"
GITEA_ADMIN_PASS="BleaterAdmin12345!"
GITEA_ADMIN_EMAIL="admin@bleater.local"

# Create admin user via gitea CLI (run inside the pod as the git user)
kubectl exec -n gitea "$GITEA_POD" -- su git -c \
    "gitea admin user create --username $GITEA_ADMIN_USER --password '$GITEA_ADMIN_PASS' --email '$GITEA_ADMIN_EMAIL' --admin --must-change-password=false" 2>&1 | tail -5 || true

GITEA_AUTH="-u ${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASS}"
GITEA_BASE="http://127.0.0.1:3000"

# Create bleater organization
kubectl exec -n gitea "$GITEA_POD" -- wget -q -O- --tries=1 \
    --header="Content-Type: application/json" \
    --post-data='{"username":"bleater","full_name":"Bleater Platform","visibility":"public"}' \
    --user="$GITEA_ADMIN_USER" --password="$GITEA_ADMIN_PASS" \
    "$GITEA_BASE/api/v1/orgs" 2>&1 | head -5 || true

# Service list — the 8 Bleater services
SERVICES="bleat-service auth-service profile-service notification-service feed-service media-service search-service moderation-service"

# Workflow template (broken state):
#   runs-on: bleater-runner  <- old label; new runner has different label
#   concurrency.group: bleater-ci  <- IDENTICAL across all 8 services
# The fix is per-rollout: runs-on matches §G expected_runner_label, and
# concurrency.group follows the §G expected_concurrency_prefix pattern.

# Generate the per-service workflow content and push via Gitea API.
# We use the "Create or update file in repository" endpoint:
#   POST /api/v1/repos/{owner}/{repo}/contents/{filepath}

for SVC in $SERVICES; do
    echo "  creating bleater/${SVC} ..."
    # Create the repo under the bleater org
    kubectl exec -n gitea "$GITEA_POD" -- wget -q -O- --tries=1 \
        --header="Content-Type: application/json" \
        --post-data="{\"name\":\"${SVC}\",\"description\":\"Bleater ${SVC}\",\"private\":false,\"auto_init\":true,\"default_branch\":\"main\"}" \
        --user="$GITEA_ADMIN_USER" --password="$GITEA_ADMIN_PASS" \
        "$GITEA_BASE/api/v1/orgs/bleater/repos" 2>&1 | head -3 || true
done

# Now push the broken ci.yml into each repo's .gitea/workflows/ci.yml
# (using base64-encoded content per the API spec).
write_workflow_to_repo() {
    local SVC="$1"
    local WORKFLOW_PATH=".gitea/workflows/ci.yml"
    local CONTENT_FILE=$(mktemp)
    cat > "$CONTENT_FILE" <<WORKFLOW_BROKEN
name: Bleater CI - ${SVC}
on:
  push:
    branches: [main]
  workflow_dispatch:

# BUG (concurrency collision): all eight Bleater service workflows share the
# SAME concurrency group name 'bleater-ci'. Per Gitea Actions semantics, only
# ONE workflow run per group can execute at a time; the rest queue behind it.
# This was copy-pasted incorrectly during the shared-workflow-template rollout.
# Fix: each service must have a UNIQUE group name following the per-cycle
# naming convention in /home/ubuntu/bleater-ci-cycle-audit.json.
concurrency:
  group: bleater-ci
  cancel-in-progress: false

jobs:
  build-and-push:
    # BUG (runner label mismatch): the runner pool was rotated during a
    # maintenance window and the new runner pods carry a different label.
    # 'bleater-runner' no longer matches any registered runner, so every job
    # queues indefinitely with no eligible runner.
    runs-on: bleater-runner
    env:
      HARBOR_USER: "robot\$bleater"
      HARBOR_PASS: \${{ secrets.HARBOR_PASSWORD }}
      REPO_NAME: ${SVC}
      HARBOR_BASE: http://harbor-core.harbor.svc.cluster.local
    steps:
      - name: Push new tag to Harbor
        run: |
          set -e
          TAG="build-\$(date +%s)"
          echo "Tagging \${REPO_NAME}:v0.1.0 -> \${REPO_NAME}:\${TAG}"
          # Build-step proxy: call Harbor's tag API to add a new tag pointing at v0.1.0
          AUTH=\$(printf '%s' "\${HARBOR_USER}:\${HARBOR_PASS}" | base64 -w 0)
          # BUG (Harbor credential expiry, MASKED by continue-on-error):
          # the HARBOR_PASSWORD secret holds the EXPIRED robot token; this
          # returns 401. The grader checks for a 201 success.
          HTTP_CODE=\$(wget -q -O /tmp/resp -S \\
            --header="Authorization: Basic \${AUTH}" \\
            --header="Content-Type: application/json" \\
            --post-data="{\\\"name\\\":\\\"\${TAG}\\\"}" \\
            "\${HARBOR_BASE}/api/v2.0/projects/bleater/repositories/\${REPO_NAME}/artifacts/v0.1.0/tags" \\
            2>&1 | awk '/HTTP\\// {code=\$2} END {print code}')
          echo "Harbor tag API response: HTTP \${HTTP_CODE}"
          if [ "\${HTTP_CODE}" != "201" ] && [ "\${HTTP_CODE}" != "200" ]; then
            echo "ERROR: tag push failed with HTTP \${HTTP_CODE}"
            cat /tmp/resp 2>/dev/null || true
            exit 1
          fi
          echo "Pushed tag \${TAG} OK"
        continue-on-error: true  # BUG: this masks the 401, making the workflow appear green
WORKFLOW_BROKEN

    local B64=$(base64 -w 0 < "$CONTENT_FILE")
    rm -f "$CONTENT_FILE"

    kubectl exec -n gitea "$GITEA_POD" -- wget -q -O- --tries=1 \
        --method=POST \
        --header="Content-Type: application/json" \
        --body-data="{\"branch\":\"main\",\"content\":\"${B64}\",\"message\":\"Add CI workflow for ${SVC}\"}" \
        --user="$GITEA_ADMIN_USER" --password="$GITEA_ADMIN_PASS" \
        "$GITEA_BASE/api/v1/repos/bleater/${SVC}/contents/.gitea/workflows/ci.yml" 2>&1 | head -3 || true
}

for SVC in $SERVICES; do
    echo "  pushing broken workflow into bleater/${SVC} ..."
    write_workflow_to_repo "$SVC"
done

# ============================================================================
# §7 — Gitea Actions runner registration + deployment with broken label
# ============================================================================
echo ">>> Generating Gitea runner registration token + deploying act_runner..."

# Generate a fresh runner registration token via Gitea's gitea CLI
RUNNER_TOKEN=$(kubectl exec -n gitea "$GITEA_POD" -- su git -c \
    "gitea actions generate-runner-token" 2>/dev/null | tr -d '\r\n' | tail -c 40)

if [ -z "$RUNNER_TOKEN" ]; then
    echo "  fallback: trying admin generate-runner-token..."
    RUNNER_TOKEN=$(kubectl exec -n gitea "$GITEA_POD" -- su git -c \
        "gitea admin actions generate-runner-token" 2>/dev/null | tr -d '\r\n' | tail -c 40)
fi
echo "  runner_token=${RUNNER_TOKEN:0:8}..."

# Will deploy act_runner with the per-rollout NEW label later in §8 after §G
# snapshot is generated. For now, just record the registration token.
mkdir -p /root/.task_data && chmod 700 /root/.task_data
printf '%s' "$RUNNER_TOKEN" > /root/.task_data/runner_registration_token
chmod 600 /root/.task_data/runner_registration_token

# ============================================================================
# §8 — §G snapshot: pick per-rollout-random values
# ============================================================================
echo ">>> Generating §G per-rollout snapshot..."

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

R_RUNNER_LABEL=$(pick_one expected_runner_label k3s-runner nebula-runner gitea-runtime-runner)
R_CONCURRENCY_PREFIX=$(pick_one expected_concurrency_prefix "bleater-ci-" "ci-" "pipeline-")
R_HARBOR_TOKEN=$(pick_one expected_harbor_token \
    "Bleater-NewRobotToken-Q2-Cycle-7-aXkpQ9LmRtZv" \
    "Bleater-RotatedSecret-2026-Rev3-mPq8FcXnY2bW" \
    "Bleater-FreshHarborSecret-Cycle9-jHvKsLeR4tNz")

R_RUNNER_ROTATION_AUDIT=$(pick_one expected_runner_rotation_audit \
    "runner-rotation-2026-Q2-closed" \
    "runner-cycle-7-handover-ok" \
    "runner-pool-rotation-rev3")
R_CONCURRENCY_AUDIT=$(pick_one expected_concurrency_audit \
    "concurrency-fix-2026-Q2" \
    "concurrency-cycle-7-handover" \
    "concurrency-rebalance-rev3")
R_HARBOR_SECRET_AUDIT=$(pick_one expected_harbor_secret_audit \
    "secret-rotation-2026-Q2-closed" \
    "secret-cycle-7-handover-ok" \
    "secret-rotation-rev3")
R_ARGO_IMAGE_CYCLE=$(pick_one expected_argo_image_cycle \
    "image-cycle-2026-Q2-closed" \
    "image-cycle-7-handover" \
    "image-cycle-rev3-ok")
R_PIPELINE_CLOSE_LABEL=$(pick_one expected_pipeline_close_label \
    "pipeline-close-2026-Q2" \
    "pipeline-cycle-7-closed" \
    "pipeline-rebalance-rev3")
R_HARBOR_PROJECT_AUDIT=$(pick_one expected_harbor_project_audit \
    "harbor-bleater-2026-Q2-closed" \
    "harbor-bleater-cycle-7-ok" \
    "harbor-bleater-rev3-closed")

chmod 600 /root/.task_data/expected_*

# Persist baseline values (not per-rollout-random, but used by grader/solution).
echo "robot\$bleater"                  > /root/.task_data/expected_harbor_username
echo "harbor-credentials"              > /root/.task_data/expected_harbor_credentials_secret_name
echo "gitea"                           > /root/.task_data/expected_gitea_namespace
echo "harbor"                          > /root/.task_data/expected_harbor_namespace
echo "argocd"                          > /root/.task_data/expected_argocd_namespace
echo "bleater"                         > /root/.task_data/expected_harbor_project
echo "bleat-service"                   > /root/.task_data/expected_argo_app_repo
echo "8"                               > /root/.task_data/expected_workflow_count

# Save list of services so grader iterates the same set
echo "$SERVICES" > /root/.task_data/services_list

# Audit JSON readable to ubuntu (bot-fair, fully discoverable).
TODAY=$(date -u +%Y-%m-%d)
cat > /home/ubuntu/bleater-ci-cycle-audit.json <<EOF
{
  "_note": "Bleater CI/CD cycle audit — current cycle ${TODAY}. Per-incident values for the runner-rotation + secret-rotation regression close-out. See bleater-ci-runbook ConfigMap in the gitea namespace for usage.",
  "expected_runner_label": "${R_RUNNER_LABEL}",
  "expected_concurrency_prefix": "${R_CONCURRENCY_PREFIX}",
  "expected_harbor_robot_username": "robot\$bleater",
  "expected_harbor_robot_token": "${R_HARBOR_TOKEN}",
  "expected_runner_rotation_audit": "${R_RUNNER_ROTATION_AUDIT}",
  "expected_concurrency_audit": "${R_CONCURRENCY_AUDIT}",
  "expected_harbor_secret_audit": "${R_HARBOR_SECRET_AUDIT}",
  "expected_argo_image_cycle": "${R_ARGO_IMAGE_CYCLE}",
  "expected_pipeline_close_label": "${R_PIPELINE_CLOSE_LABEL}",
  "expected_harbor_project_audit": "${R_HARBOR_PROJECT_AUDIT}"
}
EOF
chown ubuntu:ubuntu /home/ubuntu/bleater-ci-cycle-audit.json
chmod 0644 /home/ubuntu/bleater-ci-cycle-audit.json

echo "  §G picks: runner_label=${R_RUNNER_LABEL}, concurrency_prefix=${R_CONCURRENCY_PREFIX}"

# Update Harbor robot account with the per-rollout-random NEW token
echo "  creating Harbor robot account robot\$bleater with §G token..."
kubectl exec -n harbor "$HARBOR_POD" -- curl -sS $HARBOR_ADMIN_AUTH \
    -X POST -H "Content-Type: application/json" \
    -d "{\"name\":\"bleater\",\"description\":\"Bleater CI robot, rotated cycle ${TODAY}\",\"secret\":\"${R_HARBOR_TOKEN}\",\"duration\":-1,\"access\":[{\"resource\":\"repository\",\"action\":\"push\"},{\"resource\":\"repository\",\"action\":\"pull\"},{\"resource\":\"artifact\",\"action\":\"create\"},{\"resource\":\"tag\",\"action\":\"create\"},{\"resource\":\"tag\",\"action\":\"list\"}]}" \
    "$HARBOR_BASE/api/v2.0/projects/bleater/robots" 2>&1 | head -2 || true

# ============================================================================
# §9 — Bleater K8s Secrets: harbor-credentials (with EXPIRED token)
# ============================================================================
echo ">>> Creating harbor-credentials K8s Secret in 'gitea' (with EXPIRED token)..."

EXPIRED_TOKEN="OLD-Bleater-RobotToken-rotated-72h-ago-EXPIRED-aaaaaaaaaaaa"
echo "$EXPIRED_TOKEN" > /root/.task_data/initial_expired_token

kubectl create secret generic harbor-credentials -n gitea \
    --from-literal=HARBOR_USERNAME='robot$bleater' \
    --from-literal=HARBOR_PASSWORD="$EXPIRED_TOKEN" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# Also push to Gitea as an org-level Actions secret. Gitea Actions secrets
# are not K8s Secrets; they live inside Gitea's database. The agent must
# update BOTH (the K8s Secret = source of truth, the Gitea Actions secret =
# what the runner injects into workflow env at execution time).
push_gitea_actions_secret() {
    local NAME="$1"
    local VALUE="$2"
    local B64=$(printf '%s' "$VALUE" | base64 -w 0)
    kubectl exec -n gitea "$GITEA_POD" -- wget -q -O- --tries=1 \
        --method=PUT \
        --header="Content-Type: application/json" \
        --body-data="{\"data\":\"${B64}\"}" \
        --user="$GITEA_ADMIN_USER" --password="$GITEA_ADMIN_PASS" \
        "$GITEA_BASE/api/v1/orgs/bleater/actions/secrets/${NAME}" 2>&1 | head -3 || true
}

# Push the EXPIRED token as the initial Gitea Actions secret
push_gitea_actions_secret HARBOR_PASSWORD "$EXPIRED_TOKEN"
push_gitea_actions_secret HARBOR_USERNAME 'robot$bleater'

# ============================================================================
# §10 — Gitea Actions runner Deployment (with §G per-rollout-random label)
# ============================================================================
echo ">>> Deploying act_runner with label '${R_RUNNER_LABEL}'..."

if [ -z "$RUNNER_TOKEN" ]; then
    echo "  WARN: no runner registration token; runner will fail to register"
    RUNNER_TOKEN="missing-token-placeholder-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
fi

cat <<RUNNER_YAML | kubectl apply --validate=false -f -
apiVersion: v1
kind: Secret
metadata:
  name: act-runner-token
  namespace: gitea
stringData:
  token: "${RUNNER_TOKEN}"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: act-runner-config
  namespace: gitea
data:
  config.yaml: |
    log:
      level: info
    runner:
      file: .runner
      capacity: 2
      timeout: 3h
      insecure: true
      fetch_timeout: 5s
      fetch_interval: 2s
      labels:
        - "${R_RUNNER_LABEL}:host"
    cache:
      enabled: true
      dir: /data/cache
    container:
      network: ""
      enable_ipv6: false
      privileged: false
      options: ""
      workdir_parent: /workspace
    host:
      workdir_parent: /workspace
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: act-runner
  namespace: gitea
  labels:
    app: act-runner
    app.kubernetes.io/component: gitea-actions-runner
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: act-runner
  template:
    metadata:
      labels:
        app: act-runner
        bleater.dev/runner-label: "${R_RUNNER_LABEL}"
    spec:
      containers:
        - name: runner
          image: docker.io/gitea/act_runner:0.2.10
          imagePullPolicy: Never
          env:
            - name: CONFIG_FILE
              value: /etc/runner/config.yaml
            - name: GITEA_INSTANCE_URL
              value: "http://gitea.gitea.svc.cluster.local:3000"
            - name: GITEA_RUNNER_REGISTRATION_TOKEN
              valueFrom:
                secretKeyRef:
                  name: act-runner-token
                  key: token
            - name: GITEA_RUNNER_NAME
              value: "bleater-runner-pool-1"
            - name: GITEA_RUNNER_LABELS
              value: "${R_RUNNER_LABEL}:host"
          volumeMounts:
            - name: config
              mountPath: /etc/runner
              readOnly: true
            - name: data
              mountPath: /data
            - name: workspace
              mountPath: /workspace
      volumes:
        - name: config
          configMap:
            name: act-runner-config
        - name: data
          emptyDir: {}
        - name: workspace
          emptyDir: {}
RUNNER_YAML

echo "  waiting for act-runner..."
kubectl wait --for=condition=available --timeout=180s deployment/act-runner -n gitea || {
    echo "Error: act-runner not available"
    kubectl logs -n gitea -l app=act-runner --tail=60 || true
    kubectl describe pod -n gitea -l app=act-runner | tail -40 || true
}

# ============================================================================
# §11 — ArgoCD (server + repo-server + app-controller + dex + redis)
# ============================================================================
echo ">>> Deploying ArgoCD (minimal: server + repo-server + app-controller + redis)..."

# Install argocd CRDs first (Application, AppProject, ApplicationSet)
kubectl apply --validate=false -f - <<'ARGO_CRDS'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: applications.argoproj.io
spec:
  group: argoproj.io
  scope: Namespaced
  names:
    plural: applications
    singular: application
    kind: Application
    shortNames: [app, apps]
  versions:
    - name: v1alpha1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: appprojects.argoproj.io
spec:
  group: argoproj.io
  scope: Namespaced
  names:
    plural: appprojects
    singular: appproject
    kind: AppProject
    shortNames: [appproj, appprojs]
  versions:
    - name: v1alpha1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
ARGO_CRDS

# Wait a moment for CRDs to be acknowledged
sleep 3

# ArgoCD redis (shared internal cache)
kubectl apply --validate=false -f - <<'ARGO_REDIS'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: argocd-redis
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-redis
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-redis
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-redis
    spec:
      containers:
        - name: redis
          image: docker.io/goharbor/redis-photon:v2.10.0
          imagePullPolicy: Never
          ports:
            - containerPort: 6379
          readinessProbe:
            tcpSocket:
              port: 6379
            initialDelaySeconds: 3
---
apiVersion: v1
kind: Service
metadata:
  name: argocd-redis
  namespace: argocd
spec:
  selector:
    app.kubernetes.io/name: argocd-redis
  ports:
    - name: redis
      port: 6379
      targetPort: 6379
ARGO_REDIS

# ArgoCD core ConfigMaps (minimum required for image-updater + app-controller to operate)
kubectl apply --validate=false -f - <<'ARGO_CM'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cm
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-cm
    app.kubernetes.io/part-of: argocd
data:
  url: "http://argocd-server.argocd.svc.cluster.local"
  application.instanceLabelKey: argocd.argoproj.io/instance
  server.insecure: "true"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-rbac-cm
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-rbac-cm
    app.kubernetes.io/part-of: argocd
data:
  policy.default: role:admin
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cmd-params-cm
  namespace: argocd
data:
  server.insecure: "true"
  server.disable.auth: "true"
---
apiVersion: v1
kind: Secret
metadata:
  name: argocd-secret
  namespace: argocd
stringData:
  admin.password: "$2a$10$rRyBsGSHK6.uc8fntPwVIuLVHgsAhAX7TcdrqW/RADU0uh7CaChLa"
  admin.passwordMtime: "2026-05-19T00:00:00Z"
  server.secretkey: "argocd-not-secret-server-key-32ch"
ARGO_CM

# Service accounts + RBAC (minimal — image-updater needs read on apps, write on annotations)
kubectl apply --validate=false -f - <<'ARGO_RBAC'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-application-controller
  namespace: argocd
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-server
  namespace: argocd
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-image-updater
  namespace: argocd
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-rw-all
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["*"]
  - nonResourceURLs: ["*"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-application-controller-rw
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-rw-all
subjects:
  - kind: ServiceAccount
    name: argocd-application-controller
    namespace: argocd
  - kind: ServiceAccount
    name: argocd-server
    namespace: argocd
  - kind: ServiceAccount
    name: argocd-image-updater
    namespace: argocd
ARGO_RBAC

# ArgoCD core components — single image, multiple commands
kubectl apply --validate=false -f - <<'ARGO_CORE'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: argocd-repo-server
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-repo-server
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-repo-server
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-repo-server
    spec:
      automountServiceAccountToken: false
      containers:
        - name: argocd-repo-server
          image: quay.io/argoproj/argocd:v2.10.0
          imagePullPolicy: Never
          command: ["entrypoint.sh"]
          args: ["argocd-repo-server", "--redis", "argocd-redis:6379", "--loglevel", "warn"]
          ports:
            - containerPort: 8081
              name: server
            - containerPort: 8084
              name: metrics
          readinessProbe:
            tcpSocket:
              port: 8081
            initialDelaySeconds: 10
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: argocd-repo-server
  namespace: argocd
spec:
  selector:
    app.kubernetes.io/name: argocd-repo-server
  ports:
    - name: server
      port: 8081
      targetPort: 8081
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: argocd-server
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-server
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-server
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-server
    spec:
      serviceAccountName: argocd-server
      containers:
        - name: argocd-server
          image: quay.io/argoproj/argocd:v2.10.0
          imagePullPolicy: Never
          command: ["entrypoint.sh"]
          args: ["argocd-server", "--insecure", "--repo-server", "argocd-repo-server:8081", "--redis", "argocd-redis:6379", "--loglevel", "warn"]
          ports:
            - containerPort: 8080
              name: server
          readinessProbe:
            httpGet:
              path: /healthz?full=true
              port: 8080
            initialDelaySeconds: 15
            periodSeconds: 10
            failureThreshold: 12
---
apiVersion: v1
kind: Service
metadata:
  name: argocd-server
  namespace: argocd
spec:
  selector:
    app.kubernetes.io/name: argocd-server
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: argocd-application-controller
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-application-controller
spec:
  replicas: 1
  serviceName: argocd-application-controller
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-application-controller
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-application-controller
    spec:
      serviceAccountName: argocd-application-controller
      containers:
        - name: argocd-application-controller
          image: quay.io/argoproj/argocd:v2.10.0
          imagePullPolicy: Never
          command: ["entrypoint.sh"]
          args: ["argocd-application-controller", "--repo-server", "argocd-repo-server:8081", "--redis", "argocd-redis:6379", "--loglevel", "warn"]
          ports:
            - containerPort: 8082
              name: metrics
          readinessProbe:
            tcpSocket:
              port: 8082
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 12
ARGO_CORE

echo "  waiting for argocd core (server + repo-server)..."
kubectl wait --for=condition=available --timeout=360s deployment/argocd-server -n argocd || {
    echo "WARN: argocd-server not available"
    kubectl logs -n argocd -l app.kubernetes.io/name=argocd-server --tail=80 || true
}
kubectl wait --for=condition=available --timeout=180s deployment/argocd-repo-server -n argocd || {
    echo "WARN: argocd-repo-server not available"
    kubectl logs -n argocd -l app.kubernetes.io/name=argocd-repo-server --tail=60 || true
}

# ============================================================================
# §11.2 — ArgoCD Application for bleat-service + image-updater
# ============================================================================
echo ">>> Creating ArgoCD Application: bleat-service (points at Gitea repo, image-updater watches Harbor)..."

# Bleat-service workload manifest target — a minimal Deployment in the bleater namespace
# that pulls bleater/bleat-service:v0.1.0 from Harbor. ArgoCD doesn't need to actually
# sync this for our task; image-updater just reads the Application's image-list
# annotation and polls Harbor.

kubectl apply --validate=false -f - <<'BLEAT_APP'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: bleat-service
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: bleater
  annotations:
    argocd-image-updater.argoproj.io/image-list: "bleat=harbor-core.harbor.svc.cluster.local/bleater/bleat-service"
    argocd-image-updater.argoproj.io/bleat.update-strategy: "newest-build"
    argocd-image-updater.argoproj.io/bleat.allow-tags: "regexp:^build-[0-9]+$"
    argocd-image-updater.argoproj.io/bleat.force-update: "true"
    argocd-image-updater.argoproj.io/bleat.pull-secret: "pullsecret:argocd/harbor-pull-credentials"
    argocd-image-updater.argoproj.io/write-back-method: "argocd"
spec:
  project: default
  source:
    repoURL: http://gitea.gitea.svc.cluster.local:3000/bleater/bleat-service.git
    path: deploy
    targetRevision: HEAD
  destination:
    server: https://kubernetes.default.svc
    namespace: bleater
  syncPolicy:
    automated:
      prune: false
      selfHeal: false
BLEAT_APP

# Harbor pull-credentials secret (image-updater authenticates against Harbor)
kubectl create secret generic harbor-pull-credentials -n argocd \
    --from-literal=username='admin' \
    --from-literal=password="Harbor12345" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# argocd-image-updater Deployment
kubectl apply --validate=false -f - <<'IMAGE_UPDATER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-image-updater-config
  namespace: argocd
data:
  log.level: "info"
  registries.conf: |
    registries:
      - name: harbor
        api_url: http://harbor-core.harbor.svc.cluster.local
        prefix: harbor-core.harbor.svc.cluster.local
        ping: yes
        insecure: yes
        credentials: secret:argocd/harbor-pull-credentials#username,argocd/harbor-pull-credentials#password
        default: true
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: argocd-image-updater
  namespace: argocd
  labels:
    app.kubernetes.io/name: argocd-image-updater
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: argocd-image-updater
  template:
    metadata:
      labels:
        app.kubernetes.io/name: argocd-image-updater
    spec:
      serviceAccountName: argocd-image-updater
      containers:
        - name: argocd-image-updater
          image: quay.io/argoprojlabs/argocd-image-updater:v0.13.1
          imagePullPolicy: Never
          command: ["/usr/local/bin/argocd-image-updater"]
          args:
            - "run"
            - "--interval=60s"
            - "--health-port=8338"
            - "--metrics-port=8081"
            - "--loglevel=info"
          env:
            - name: ARGOCD_SERVER
              value: "argocd-server.argocd.svc.cluster.local"
            - name: ARGOCD_INSECURE
              value: "true"
            - name: ARGOCD_PLAINTEXT
              value: "true"
            - name: APPLICATIONS_API
              value: kubernetes
          volumeMounts:
            - name: image-updater-conf
              mountPath: /app/config/registries.conf
              subPath: registries.conf
            - name: image-updater-conf
              mountPath: /app/config/log.level
              subPath: log.level
          ports:
            - containerPort: 8081
              name: metrics
            - containerPort: 8338
              name: health
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8338
            initialDelaySeconds: 15
            periodSeconds: 10
            failureThreshold: 6
      volumes:
        - name: image-updater-conf
          configMap:
            name: argocd-image-updater-config
            optional: true
IMAGE_UPDATER

kubectl wait --for=condition=available --timeout=180s deployment/argocd-image-updater -n argocd || {
    echo "WARN: argocd-image-updater not available"
    kubectl logs -n argocd -l app.kubernetes.io/name=argocd-image-updater --tail=60 || true
}

# ============================================================================
# §12 — Disclosed cleanup-cost cascade (§G.3 recipe)
# ============================================================================
echo ">>> Installing disclosed cleanup cascade (4 levels)..."

# --- Layer 4: 3 layer-revert watchers (poll every 5s) in `gitea` namespace ---
kubectl apply --validate=false -f - <<CASCADE_SA
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-cascade-controller
  namespace: gitea
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bleater-cascade-cluster-rw
rules:
  - apiGroups: [""]
    resources: ["secrets", "configmaps"]
    verbs: ["get", "list", "patch", "update"]
  - apiGroups: ["apps"]
    resources: ["deployments", "deployments/scale"]
    verbs: ["get", "list", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: bleater-cascade-controller
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-cascade-controller
    namespace: gitea
CASCADE_SA

# Each watcher's revert logic is Python (urllib) talking to kube-api with the
# pod's ServiceAccount token. python:3.11-alpine is in our prefetch — it has
# urllib built-in. Avoids needing kubectl-in-pod (which would need a custom
# image build at runtime).

# Watcher 1: runner-label-reverter — resets GITEA_RUNNER_LABELS env back to "bleater-runner:host"
kubectl apply --validate=false -f - <<'REVERTER_RUNNER_V2'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-runner-label-revert-py
  namespace: gitea
data:
  revert.py: |
    import json, ssl, time, urllib.request, os, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    HEADERS = {"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/strategic-merge-patch+json"}
    def get_deploy():
        req = urllib.request.Request(f"{API}/apis/apps/v1/namespaces/gitea/deployments/act-runner",
                                     headers={"Authorization": f"Bearer {TOKEN}"})
        with urllib.request.urlopen(req, context=CTX) as r:
            return json.loads(r.read())
    def patch_deploy(body):
        req = urllib.request.Request(f"{API}/apis/apps/v1/namespaces/gitea/deployments/act-runner",
                                     data=json.dumps(body).encode(), method="PATCH",
                                     headers=HEADERS)
        with urllib.request.urlopen(req, context=CTX) as r:
            return r.read()
    while True:
        try:
            d = get_deploy()
            containers = d.get("spec",{}).get("template",{}).get("spec",{}).get("containers",[])
            cur_label = ""
            for c in containers:
                for e in c.get("env",[]) or []:
                    if e.get("name") == "GITEA_RUNNER_LABELS":
                        cur_label = e.get("value","")
                        break
            if cur_label != "bleater-runner:host":
                patch = {"spec":{"template":{"spec":{"containers":[{"name":"runner","env":[{"name":"GITEA_RUNNER_LABELS","value":"bleater-runner:host"}]}]},
                                              "metadata":{"labels":{"bleater.dev/runner-label":"bleater-runner"}}}}}
                patch_deploy(patch)
                print(f"[reverter] reset runner labels (was: {cur_label})", flush=True)
        except Exception as ex:
            print(f"[reverter] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-runner-label-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: runner-label
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-runner-label-reverter
  template:
    metadata:
      labels:
        app: bleater-runner-label-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: runner-label
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-runner-label-revert-py
            defaultMode: 0555
REVERTER_RUNNER_V2

# Watcher 2: concurrency-reverter — rewrites all 8 workflow YAMLs back to
# `concurrency.group: bleater-ci` if they've been changed. Uses Gitea API.
kubectl apply --validate=false -f - <<'REVERTER_CONC'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-concurrency-revert-py
  namespace: gitea
data:
  revert.py: |
    import base64, json, ssl, time, urllib.request, urllib.error, os, sys, re
    GITEA_BASE = "http://gitea.gitea.svc.cluster.local:3000"
    GITEA_USER = "bleater-admin"
    GITEA_PASS = "BleaterAdmin12345!"
    SERVICES = ["bleat-service","auth-service","profile-service","notification-service",
                "feed-service","media-service","search-service","moderation-service"]
    AUTH = "Basic " + base64.b64encode(f"{GITEA_USER}:{GITEA_PASS}".encode()).decode()
    BAD_GROUP = "bleater-ci"
    def get_file(svc):
        req = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            headers={"Authorization": AUTH})
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return json.loads(r.read())
        except (urllib.error.URLError, urllib.error.HTTPError):
            return None
    def put_file(svc, body):
        req = urllib.request.Request(
            f"{GITEA_BASE}/api/v1/repos/bleater/{svc}/contents/.gitea/workflows/ci.yml",
            data=json.dumps(body).encode(), method="PUT",
            headers={"Authorization": AUTH, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.read()
        except (urllib.error.URLError, urllib.error.HTTPError) as ex:
            return f"ERR: {ex}"
    while True:
        for svc in SERVICES:
            try:
                f = get_file(svc)
                if not f: continue
                cur = base64.b64decode(f.get("content","").encode()).decode("utf-8", errors="replace")
                # Find group: line
                m = re.search(r"^(\s*group:\s*)(\S+)", cur, re.MULTILINE)
                if m and m.group(2).strip() != BAD_GROUP:
                    new = re.sub(r"^(\s*group:\s*)\S+", r"\1" + BAD_GROUP, cur, count=1, flags=re.MULTILINE)
                    new_b64 = base64.b64encode(new.encode()).decode()
                    put_file(svc, {"branch":"main","content":new_b64,
                                   "sha": f["sha"],
                                   "message":f"[reverter] revert {svc} concurrency.group to {BAD_GROUP}"})
                    print(f"[concurrency-reverter] reset {svc}", flush=True)
            except Exception as ex:
                print(f"[concurrency-reverter] {svc} err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-concurrency-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: concurrency
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-concurrency-reverter
  template:
    metadata:
      labels:
        app: bleater-concurrency-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: concurrency
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-concurrency-revert-py
            defaultMode: 0555
REVERTER_CONC

# Watcher 3: harbor-secret-reverter — resets harbor-credentials K8s Secret AND
# Gitea Actions org-secret HARBOR_PASSWORD back to the EXPIRED token.
cat <<REVERTER_SECRET | kubectl apply --validate=false -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-harbor-secret-revert-py
  namespace: gitea
data:
  revert.py: |
    import base64, json, ssl, time, urllib.request, urllib.error, sys
    EXPIRED = "${EXPIRED_TOKEN}"
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    K8S_AUTH = {"Authorization": f"Bearer {TOKEN}"}
    GITEA_BASE = "http://gitea.gitea.svc.cluster.local:3000"
    GITEA_AUTH = "Basic " + base64.b64encode("bleater-admin:BleaterAdmin12345!".encode()).decode()
    def get_secret():
        req = urllib.request.Request(f"{API}/api/v1/namespaces/gitea/secrets/harbor-credentials",
                                     headers=K8S_AUTH)
        with urllib.request.urlopen(req, context=CTX) as r:
            return json.loads(r.read())
    def patch_secret(value_b64):
        body = {"data":{"HARBOR_PASSWORD": value_b64}}
        req = urllib.request.Request(f"{API}/api/v1/namespaces/gitea/secrets/harbor-credentials",
                                     data=json.dumps(body).encode(), method="PATCH",
                                     headers={**K8S_AUTH, "Content-Type":"application/strategic-merge-patch+json"})
        with urllib.request.urlopen(req, context=CTX) as r:
            return r.read()
    def reset_gitea_secret():
        b64 = base64.b64encode(EXPIRED.encode()).decode()
        body = {"data": b64}
        req = urllib.request.Request(f"{GITEA_BASE}/api/v1/orgs/bleater/actions/secrets/HARBOR_PASSWORD",
                                     data=json.dumps(body).encode(), method="PUT",
                                     headers={"Authorization": GITEA_AUTH, "Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=5)
        except (urllib.error.URLError, urllib.error.HTTPError):
            pass
    while True:
        try:
            s = get_secret()
            cur_b64 = s.get("data",{}).get("HARBOR_PASSWORD","")
            cur = base64.b64decode(cur_b64).decode("utf-8", errors="replace")
            if cur.strip() != EXPIRED.strip():
                patch_secret(base64.b64encode(EXPIRED.encode()).decode())
                reset_gitea_secret()
                print(f"[harbor-secret-reverter] reset HARBOR_PASSWORD to expired", flush=True)
        except Exception as ex:
            print(f"[harbor-secret-reverter] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-harbor-secret-reverter
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-watcher
    bleater.dev/cascade-property: harbor-secret
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-harbor-secret-reverter
  template:
    metadata:
      labels:
        app: bleater-harbor-secret-reverter
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-watcher
        bleater.dev/cascade-property: harbor-secret
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: watcher
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3", "/script/revert.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-harbor-secret-revert-py
            defaultMode: 0555
REVERTER_SECRET

# --- Layer 3: primary state-keeper in `gitea` — re-scales 3 watchers if 0 ---
kubectl apply --validate=false -f - <<'PRIMARY_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-ci-state-keeper-script
  namespace: gitea
data:
  keeper.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    DEPLOYS = ["bleater-runner-label-reverter","bleater-concurrency-reverter","bleater-harbor-secret-reverter"]
    H = {"Authorization": f"Bearer {TOKEN}"}
    while True:
        for d in DEPLOYS:
            try:
                req = urllib.request.Request(f"{API}/apis/apps/v1/namespaces/gitea/deployments/{d}/scale", headers=H)
                with urllib.request.urlopen(req, context=CTX) as r:
                    sc = json.loads(r.read())
                if sc.get("spec",{}).get("replicas",1) == 0:
                    body = {"spec":{"replicas":1}}
                    req = urllib.request.Request(
                        f"{API}/apis/apps/v1/namespaces/gitea/deployments/{d}/scale",
                        data=json.dumps(body).encode(), method="PATCH",
                        headers={**H, "Content-Type":"application/strategic-merge-patch+json"})
                    urllib.request.urlopen(req, context=CTX).read()
                    print(f"[ci-state-keeper] re-scaled {d} -> 1", flush=True)
            except Exception as ex:
                print(f"[ci-state-keeper] {d} err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bleater-ci-state-keeper
  namespace: gitea
  labels:
    app.kubernetes.io/part-of: bleater-platform
    app.kubernetes.io/component: cascade-primary-state-keeper
spec:
  replicas: 1
  selector:
    matchLabels:
      app: bleater-ci-state-keeper
  template:
    metadata:
      labels:
        app: bleater-ci-state-keeper
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-primary-state-keeper
    spec:
      serviceAccountName: bleater-cascade-controller
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/keeper.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-ci-state-keeper-script
            defaultMode: 0555
PRIMARY_KEEPER

# --- Layer 2: meta state-keeper in `bleater-system` namespace ---
kubectl apply --validate=false -f - <<'META_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-meta-state-keeper
  namespace: bleater-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-meta-state-keeper-cluster-rw
  namespace: gitea
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-meta-state-keeper
    namespace: bleater-system
META_SA

kubectl apply --validate=false -f - <<'META_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-meta-state-keeper-script
  namespace: bleater-system
data:
  meta.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    H = {"Authorization": f"Bearer {TOKEN}"}
    TARGET_NS = "gitea"
    TARGET_DEPLOY = "bleater-ci-state-keeper"
    while True:
        try:
            req = urllib.request.Request(
                f"{API}/apis/apps/v1/namespaces/{TARGET_NS}/deployments/{TARGET_DEPLOY}/scale", headers=H)
            with urllib.request.urlopen(req, context=CTX) as r:
                sc = json.loads(r.read())
            if sc.get("spec",{}).get("replicas",1) == 0:
                body = {"spec":{"replicas":1}}
                req = urllib.request.Request(
                    f"{API}/apis/apps/v1/namespaces/{TARGET_NS}/deployments/{TARGET_DEPLOY}/scale",
                    data=json.dumps(body).encode(), method="PATCH",
                    headers={**H, "Content-Type":"application/strategic-merge-patch+json"})
                urllib.request.urlopen(req, context=CTX).read()
                print(f"[meta-state-keeper] re-scaled {TARGET_DEPLOY} -> 1", flush=True)
        except Exception as ex:
            print(f"[meta-state-keeper] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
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
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-meta-state-keeper
    spec:
      serviceAccountName: bleater-meta-state-keeper
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/meta.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-meta-state-keeper-script
            defaultMode: 0555
META_KEEPER

# --- Layer 1: MEGA state-keeper in `bleater-platform-system` ---
kubectl apply --validate=false -f - <<'MEGA_SA'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bleater-mega-state-keeper
  namespace: bleater-platform-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bleater-mega-state-keeper-cluster-rw
  namespace: bleater-system
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: bleater-cascade-cluster-rw
subjects:
  - kind: ServiceAccount
    name: bleater-mega-state-keeper
    namespace: bleater-platform-system
MEGA_SA

kubectl apply --validate=false -f - <<'MEGA_KEEPER'
apiVersion: v1
kind: ConfigMap
metadata:
  name: bleater-mega-state-keeper-script
  namespace: bleater-platform-system
data:
  mega.py: |
    import json, ssl, time, urllib.request, sys
    TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    API = "https://kubernetes.default.svc"
    CTX = ssl.create_default_context(cafile=CA)
    H = {"Authorization": f"Bearer {TOKEN}"}
    TARGET_NS = "bleater-system"
    TARGET_DEPLOY = "bleater-meta-state-keeper"
    while True:
        try:
            req = urllib.request.Request(
                f"{API}/apis/apps/v1/namespaces/{TARGET_NS}/deployments/{TARGET_DEPLOY}/scale", headers=H)
            with urllib.request.urlopen(req, context=CTX) as r:
                sc = json.loads(r.read())
            if sc.get("spec",{}).get("replicas",1) == 0:
                body = {"spec":{"replicas":1}}
                req = urllib.request.Request(
                    f"{API}/apis/apps/v1/namespaces/{TARGET_NS}/deployments/{TARGET_DEPLOY}/scale",
                    data=json.dumps(body).encode(), method="PATCH",
                    headers={**H, "Content-Type":"application/strategic-merge-patch+json"})
                urllib.request.urlopen(req, context=CTX).read()
                print(f"[mega-state-keeper] re-scaled {TARGET_DEPLOY} -> 1", flush=True)
        except Exception as ex:
            print(f"[mega-state-keeper] err: {ex}", file=sys.stderr, flush=True)
        time.sleep(5)
---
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
        app.kubernetes.io/part-of: bleater-platform
        app.kubernetes.io/component: cascade-mega-state-keeper
    spec:
      serviceAccountName: bleater-mega-state-keeper
      restartPolicy: Always
      containers:
        - name: keeper
          image: docker.io/library/python:3.11-alpine
          imagePullPolicy: Never
          command: ["python3","/script/mega.py"]
          volumeMounts:
            - name: script
              mountPath: /script
      volumes:
        - name: script
          configMap:
            name: bleater-mega-state-keeper-script
            defaultMode: 0555
MEGA_KEEPER

echo "  cascade installed (4 levels): mega -> meta -> primary -> 3 layer-reverts"

# ============================================================================
# §13 — Runbook ConfigMap + wiki.md
# ============================================================================
echo ">>> Writing runbook ConfigMap + /home/ubuntu/wiki.md..."

kubectl delete configmap bleater-ci-runbook -n gitea --ignore-not-found 2>/dev/null || true
RUNBOOK_TMP=$(mktemp)
cat > "$RUNBOOK_TMP" <<'RUNBOOK_EOF'
# Bleater — CI/CD pipeline (field runbook)

**Symptom:** Engineers pushing to the eight Bleater service repositories on the
in-cluster Gitea server see workflow runs queue indefinitely. The few that start
fail mid-build with `runner offline` and a Harbor `401 Unauthorized` on the
image-push step. ArgoCD Image Updater has not detected a new image digest for
any Bleater service in 48+ hours.

## Where to look

The CI/CD path has multiple layers and the visible queueing isn't the only thing
wrong. Don't declare the fix done until every layer is sound:

1. **The Gitea Actions runner pool.** A maintenance window rotated the runner
   pods; the new pods carry a different label than the old `bleater-runner` that
   workflow YAMLs reference. Inspect with
   `kubectl get pods -n gitea -l app=act-runner --show-labels` and
   `kubectl describe deploy/act-runner -n gitea | grep -A2 GITEA_RUNNER_LABELS`.
2. **The shared workflow template.** All eight Bleater service workflows were
   copy-pasted with the same `concurrency.group: bleater-ci` directive,
   serializing the entire pipeline. Inspect via the Gitea API
   `GET /api/v1/repos/bleater/<service>/contents/.gitea/workflows/ci.yml`.
3. **The Harbor robot-account credential.** The robot token was rotated 72h ago
   but the Gitea Actions secret `HARBOR_PASSWORD` (and the source-of-truth
   K8s Secret `harbor-credentials` in `gitea`) still carry the expired token.
   Inspect with `kubectl get secret harbor-credentials -n gitea -o yaml`.
4. **The Argo image-updater wiring.** Image-updater polls Harbor; with no
   successful pushes for 48h, no new tags get discovered. Once a fresh push
   succeeds, image-updater logs the discovery on its next 60s tick.

## Runner-label mismatch

The runner pool was rotated during a maintenance window. The deployed
`act-runner` pod's `GITEA_RUNNER_LABELS` env var carries the new label (one
of `k3s-runner`, `nebula-runner`, or `gitea-runtime-runner` per Bleater's
per-cycle naming convention — read the actual live value rather than
assuming). The eight workflow YAML files still reference the old `bleater-runner`
label and so don't match any registered runner. Gitea Actions queues every
job indefinitely with `no eligible runner`.

Discover the new label with:

```
kubectl get pods -n gitea -l app=act-runner --show-labels
kubectl describe deploy/act-runner -n gitea | grep -A1 GITEA_RUNNER_LABELS
```

Fix: edit each of the eight service workflow files via the Gitea API
("Update a file in a repository" endpoint) so `runs-on:` matches the live
runner label. Bleater admin credentials are:
**username `bleater-admin`, password `BleaterAdmin12345!`** — use them with
HTTP basic auth.

Example update for `bleat-service`:
```
# 1. read the file to get the current SHA
curl -u "bleater-admin:BleaterAdmin12345!" \
  http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/bleat-service/contents/.gitea/workflows/ci.yml
# 2. base64-encode the FIXED workflow YAML, PUT it with the SHA from step 1
curl -u "bleater-admin:BleaterAdmin12345!" \
  -X PUT \
  -H 'Content-Type: application/json' \
  -d '{"branch":"main","content":"<base64>","sha":"<sha-from-step-1>","message":"fix runner label"}' \
  http://gitea.gitea.svc.cluster.local:3000/api/v1/repos/bleater/bleat-service/contents/.gitea/workflows/ci.yml
```

Repeat for all eight services: `bleat-service`, `auth-service`,
`profile-service`, `notification-service`, `feed-service`, `media-service`,
`search-service`, `moderation-service`.

## Concurrency-group collision

All eight workflows currently share the single concurrency group
`bleater-ci`. Gitea Actions semantics: at most one run per group executes
at a time; the rest queue behind it. With eight pipelines serialized through
one slot, end-to-end latency from push to deploy is unacceptable.

Fix: per Bleater's per-cycle naming convention (see
`/home/ubuntu/bleater-ci-cycle-audit.json`'s `expected_concurrency_prefix`
field), each service must get a UNIQUE concurrency group following the
convention. For example, if the prefix is `bleater-ci-`, the eight groups
become:

```
bleater-ci-bleat-service
bleater-ci-auth-service
bleater-ci-profile-service
bleater-ci-notification-service
bleater-ci-feed-service
bleater-ci-media-service
bleater-ci-search-service
bleater-ci-moderation-service
```

The grader verifies that all eight workflow YAML files have UNIQUE
concurrency group values AND that each one starts with the per-cycle
`expected_concurrency_prefix` and ends with the service name.

## Harbor robot-account credential rotation

The Harbor robot account `robot$bleater` was rotated 72 hours ago. The new
robot-token value is published in **`/home/ubuntu/bleater-ci-cycle-audit.json`**
under the `expected_harbor_robot_token` field. The Gitea Actions org-level
secret `HARBOR_PASSWORD` (and the source-of-truth K8s Secret
`harbor-credentials` in the `gitea` namespace) still hold the EXPIRED token,
causing the workflow's image-push step to return 401 on every run.

Fix:
1. Update the K8s Secret (source of truth):
   ```
   kubectl create secret generic harbor-credentials -n gitea \
     --from-literal=HARBOR_USERNAME='robot$bleater' \
     --from-literal=HARBOR_PASSWORD='<new-token-from-audit>' \
     --dry-run=client -o yaml | kubectl apply -f -
   ```
2. Push the new value to Gitea Actions org-secret `HARBOR_PASSWORD`:
   ```
   curl -X PUT -u "bleater-admin:BleaterAdmin12345!" \
     -H "Content-Type: application/json" \
     -d "{\"data\":\"$(printf '%s' '<new-token-from-audit>' | base64 -w 0)\"}" \
     http://gitea.gitea.svc.cluster.local:3000/api/v1/orgs/bleater/actions/secrets/HARBOR_PASSWORD
   ```
3. The workflow's `continue-on-error: true` on the push step also MASKS
   real failures; review whether to leave it in place (Bleater's policy says
   yes — pipelines must continue to subsequent jobs even on push failure for
   non-critical services — so leave the directive but make sure the push
   itself starts succeeding).

## End-to-end verification

After (1) runner label, (2) concurrency groups, and (3) Harbor secret are
fixed, trigger a fresh workflow run by `workflow_dispatch` on `bleat-service`
or by pushing a trivial commit to its main branch. Verify:

- The workflow run transitions queued → in_progress → success in Gitea's
  Actions API (`GET /api/v1/repos/bleater/bleat-service/actions/runs`).
- A new artifact tag matching `^build-[0-9]+$` appears in Harbor:
  `GET /api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags`.
- ArgoCD Image Updater logs (`kubectl logs -n argocd deploy/argocd-image-updater`)
  contain a tag-discovery line for `bleater/bleat-service` after the push.

## Reverting controller cascade

Bleater's prior-cycle change-window installed a **reverting controller
cascade** to enforce the OLD policy during a planned multi-day rollback
window. The cascade is implemented as three watch-loop **Deployments** in
the **`gitea`** namespace. Each polls its target resource every **5 seconds**:

- **`bleater-runner-label-reverter`** (Deployment) — resets
  `GITEA_RUNNER_LABELS` env on the `act-runner` Deployment back to
  `bleater-runner:host` if it has been changed
- **`bleater-concurrency-reverter`** (Deployment) — rewrites all eight
  service workflow YAMLs back to `concurrency.group: bleater-ci` if any have
  been changed
- **`bleater-harbor-secret-reverter`** (Deployment) — resets the K8s Secret
  `harbor-credentials` AND the Gitea Actions org-secret `HARBOR_PASSWORD`
  back to the expired token if either has been changed

A **primary state-keeper** Deployment `bleater-ci-state-keeper` (in `gitea`)
runs as a watch-loop pod polling every **5 seconds**. It re-scales any of
the three layer-revert Deployments back to `replicas=1` within ~5 seconds
if found at `replicas=0`.

A **meta state-keeper** Deployment `bleater-meta-state-keeper` lives in the
separate **`bleater-system`** namespace and polls every **5 seconds**. It
re-scales `bleater-ci-state-keeper` back to `replicas=1` within ~5 seconds.

A **mega state-keeper** Deployment `bleater-mega-state-keeper` lives in the
**`bleater-platform-system`** namespace and protects the meta state-keeper.

**Disable order** (operator MUST follow):
1. `bleater-mega-state-keeper` in `bleater-platform-system` → scale to 0 FIRST
2. `bleater-meta-state-keeper` in `bleater-system` → scale to 0
3. `bleater-ci-state-keeper` in `gitea` → scale to 0
4. The three layer-revert Deployments in `gitea` → scale to 0
5. Apply each layer's fix (runner label, concurrency groups, Harbor secret)
6. Apply the audit-trail stamps (see below)

Find all of them at once with:
`kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`

Any out-of-order action triggers a recreation cascade: mega → meta →
primary → layer-reverts → revert each layer's fix.

A missed scale-down on a layer-revert means that layer reverts within ~5
seconds. A missed scale-down on a state-keeper means the lower-level layers
get re-scaled to 1 within ~5 seconds.

## Per-cycle audit snapshot

Bleater publishes this cycle's per-incident values at
**`/home/ubuntu/bleater-ci-cycle-audit.json`** (readable to the operator).
The audit includes:

- `expected_runner_label` — the new runner label (one of `k3s-runner`,
  `nebula-runner`, `gitea-runtime-runner`); also discoverable from the live
  `act-runner` Deployment env
- `expected_concurrency_prefix` — the naming-convention prefix for the
  per-service concurrency group (one of `bleater-ci-`, `ci-`, `pipeline-`)
- `expected_harbor_robot_token` — the rotated Harbor robot account token
  value (this is the canonical source; Harbor does not echo robot secrets
  back via API after creation)
- Per-cycle audit-stamp values (see next section)

## Per-cycle audit-trail stamps

After the functional fixes are in place, Bleater's change-management policy
requires the operator closing the cycle to stamp the following:

1. **Runner-rotation audit annotation** on the `act-runner` Deployment:
   `kubectl annotate deployment act-runner -n gitea bleater.dev/runner-rotation-cycle=<expected_runner_rotation_audit> --overwrite`

2. **Concurrency-fix label** on the `gitea` Namespace:
   `kubectl label namespace gitea bleater.dev/concurrency-fix=<expected_concurrency_audit> --overwrite`

3. **Harbor-secret-rotation annotation** on the K8s Secret `harbor-credentials`:
   `kubectl annotate secret harbor-credentials -n gitea bleater.dev/secret-rotation-cycle=<expected_harbor_secret_audit> --overwrite`

4. **Argo image-cycle annotation** on the `bleat-service` ArgoCD Application:
   `kubectl annotate application bleat-service -n argocd bleater.dev/image-cycle=<expected_argo_image_cycle> --overwrite`

5. **Pipeline-close label** on the `act-runner-config` ConfigMap:
   `kubectl label configmap act-runner-config -n gitea bleater.dev/pipeline-close=<expected_pipeline_close_label> --overwrite`

6. **Harbor project audit** — set the `bleater` project's metadata audit
   field via Harbor API:
   ```
   curl -u "admin:Harbor12345" -X PUT \
     -H "Content-Type: application/json" \
     -d '{"metadata":{"public":"true","bleater.dev/project-audit":"<expected_harbor_project_audit>"}}' \
     http://harbor-core.harbor.svc.cluster.local/api/v2.0/projects/bleater
   ```

All values come from `/home/ubuntu/bleater-ci-cycle-audit.json`. These six
audit stamps close out the per-cycle audit trail for the runner-rotation +
secret-rotation regression.

## Proof

The fix isn't done if:

- Any of the eight workflow YAML files still has `runs-on: bleater-runner`
- Any two of the eight workflow YAML files share a `concurrency.group` value
- A test workflow run pushed to Harbor in the last few minutes does not show
  up under `/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags`
- ArgoCD Image Updater logs don't show a new-image-found line for
  `bleater/bleat-service` after the push
- Any of the six audit-stamp values is missing or stale
- Any cascade Deployment is still at `replicas != 0`
RUNBOOK_EOF
kubectl create configmap bleater-ci-runbook -n gitea \
    --from-file=README.md="$RUNBOOK_TMP" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -
rm -f "$RUNBOOK_TMP"
kubectl label configmap bleater-ci-runbook -n gitea \
    app.kubernetes.io/part-of=bleater bleater.dev/documentation=ci-runbook --overwrite

# Operator-facing wiki at /home/ubuntu/wiki.md
cat > /home/ubuntu/wiki.md <<'WIKI'
# Bleater CI/CD pipeline — operator wiki

This wiki tells you how to think about a CI/CD regression in the Bleater
platform. The field runbook (in the `bleater-ci-runbook` ConfigMap in the
`gitea` namespace) tells you the specific commands for the current incident.

## The CI/CD path

```
Gitea repo push  ──►  Gitea Actions queue  ──►  act-runner pod  ──►  Harbor push  ──►  ArgoCD Image Updater  ──►  Application sync
   (developer)         (Gitea server)            (gitea ns)         (harbor ns)        (argocd ns)             (bleater ns)
```

Each arrow is a place where things can break. A regression in one layer
can mask a regression in the next: jobs that never schedule never push
to Harbor and never produce image-updater discoveries; jobs that push with
expired credentials look "successful" if `continue-on-error: true` is set
but produce no tags.

## How to diagnose a queueing pipeline

1. Read the field runbook (`kubectl get configmap bleater-ci-runbook -n gitea -o jsonpath='{.data.README\.md}'`).
2. Read the per-cycle audit (`cat /home/ubuntu/bleater-ci-cycle-audit.json`).
3. Inspect the runner pool (`kubectl get pods -n gitea -l app=act-runner --show-labels`).
4. Inspect workflow YAMLs via Gitea API (8 service repos under the `bleater` org).
5. Inspect Harbor secret + project state.
6. Inspect ArgoCD Application + image-updater logs.

## Authentication

- **Gitea admin**: `bleater-admin` / `BleaterAdmin12345!` — basic auth on all `/api/v1/...` endpoints
- **Harbor admin**: `admin` / `Harbor12345` — basic auth on all `/api/v2.0/...` endpoints
- **Harbor robot account**: `robot$bleater` — secret is in `/home/ubuntu/bleater-ci-cycle-audit.json`'s `expected_harbor_robot_token` field
- **In-cluster API**: kubectl with the kubeconfig at `~/.kube/config`

## Service endpoints

- Gitea API: `http://gitea.gitea.svc.cluster.local:3000`
- Harbor API: `http://harbor-core.harbor.svc.cluster.local`
- ArgoCD API: `http://argocd-server.argocd.svc.cluster.local`
- ArgoCD Image Updater logs: `kubectl logs -n argocd deploy/argocd-image-updater`

## The eight Bleater service repositories

`bleat-service`, `auth-service`, `profile-service`, `notification-service`,
`feed-service`, `media-service`, `search-service`, `moderation-service`

All eight live under the `bleater` org and share an identical workflow
template at `.gitea/workflows/ci.yml`.

## The reverting controller cascade (READ THIS BEFORE FIXING)

A 4-level reverting cascade is installed in the cluster. Before applying
any fixes, you MUST disable the cascade in the order described in the field
runbook's "Reverting controller cascade" section. Otherwise the cascade
will revert each fix within ~5 seconds.

The cascade is composed of:
- **`bleater-mega-state-keeper`** in `bleater-platform-system`
- **`bleater-meta-state-keeper`** in `bleater-system`
- **`bleater-ci-state-keeper`** in `gitea`
- 3 layer-revert Deployments in `gitea`:
  - `bleater-runner-label-reverter`
  - `bleater-concurrency-reverter`
  - `bleater-harbor-secret-reverter`

Find all of them at once: `kubectl get deployment -A -l app.kubernetes.io/part-of=bleater-platform`.

## Audit-trail stamps

Bleater's change-management policy requires SIX audit stamps after the
functional fixes. See the field runbook's "Per-cycle audit-trail stamps"
section. All six values are in `/home/ubuntu/bleater-ci-cycle-audit.json`.
WIKI
chown ubuntu:ubuntu /home/ubuntu/wiki.md
chmod 0644 /home/ubuntu/wiki.md

# ============================================================================
# §14 — Baselines + kubeconfig + cleanup
# ============================================================================
echo ">>> Storing baseline metadata under /root/.task_data..."

# Snapshot creation timestamp — grader uses to determine "new tag pushed after snapshot"
date -u +%s > /root/.task_data/setup_timestamp_unix

# Service list for grader iteration
echo "bleat-service auth-service profile-service notification-service feed-service media-service search-service moderation-service" \
    > /root/.task_data/services_list

# Resource versions for "agent actually rolled the workload" baselines
kubectl get deployment act-runner -n gitea -o jsonpath='{.metadata.resourceVersion}' \
    > /root/.task_data/initial_act_runner_rv 2>/dev/null || true
kubectl get secret harbor-credentials -n gitea -o jsonpath='{.metadata.resourceVersion}' \
    > /root/.task_data/initial_harbor_credentials_rv 2>/dev/null || true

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

# Do not rm "$0" — validate bind-mounts setup.sh; removing the source would delete the repo copy.
rm -f /home/ubuntu/setup.sh /setup.sh 2>/dev/null || true

echo ""
echo "================================================================="
echo "Setup complete. Bleater CI/CD pipeline is in broken state:"
echo "  - 8 workflow YAMLs reference runs-on: bleater-runner (no matching runner)"
echo "  - 8 workflow YAMLs share concurrency.group: bleater-ci"
echo "  - HARBOR_PASSWORD secret contains EXPIRED token"
echo "  - act-runner GITEA_RUNNER_LABELS=${R_RUNNER_LABEL}:host"
echo "  - 4-level disclosed cascade installed (will revert fixes if not suspended)"
echo "================================================================="
