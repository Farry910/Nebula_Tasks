# syntax=docker/dockerfile:1
# Prefetch stage: pulls workload images during `docker build` so the k3s
# containerd cache at task runtime has them air-gapped. ~1.6 GB total.
#
# The image set covers a real Gitea Actions + Harbor + ArgoCD CI/CD pipeline:
#   - Gitea server + Gitea Actions runner (act_runner)
#   - Harbor (core + registry + registryctl + db + redis; portal/jobservice
#     deliberately skipped — agent uses curl, no UI; no scan/GC needed)
#   - ArgoCD (single image used by server + repo-server + app-controller + dex)
#   - argocd-image-updater
#   - python:3.11-alpine for cascade watchers
#   - busybox for the prebuilt "bleat-service:v0.1.0" base layer in Harbor
FROM debian:bookworm-slim AS prefetch
RUN apt-get update \
    && apt-get install -y --no-install-recommends skopeo ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*
COPY prefetch_inject_repotag.py /prefetch_inject_repotag.py
WORKDIR /out

# --- Gitea ---
RUN skopeo copy --retry-times=5 docker://docker.io/gitea/gitea:1.22.0 \
        docker-archive:/out/gitea-1.22.0.tar
RUN skopeo copy --retry-times=5 docker://docker.io/gitea/act_runner:0.2.10 \
        docker-archive:/out/act_runner-0.2.10.tar

# --- Harbor minimal (core + registry + registryctl + db + redis) ---
RUN skopeo copy --retry-times=5 docker://docker.io/goharbor/harbor-core:v2.10.0 \
        docker-archive:/out/harbor-core-v2.10.0.tar
RUN skopeo copy --retry-times=5 docker://docker.io/goharbor/registry-photon:v2.10.0 \
        docker-archive:/out/registry-photon-v2.10.0.tar
RUN skopeo copy --retry-times=5 docker://docker.io/goharbor/harbor-registryctl:v2.10.0 \
        docker-archive:/out/harbor-registryctl-v2.10.0.tar
RUN skopeo copy --retry-times=5 docker://docker.io/goharbor/harbor-db:v2.10.0 \
        docker-archive:/out/harbor-db-v2.10.0.tar
RUN skopeo copy --retry-times=5 docker://docker.io/goharbor/redis-photon:v2.10.0 \
        docker-archive:/out/redis-photon-v2.10.0.tar

# --- ArgoCD (single image, multi-component) + image-updater ---
RUN skopeo copy --retry-times=5 docker://quay.io/argoproj/argocd:v2.10.0 \
        docker-archive:/out/argocd-v2.10.0.tar
RUN skopeo copy --retry-times=5 docker://quay.io/argoprojlabs/argocd-image-updater:v0.13.1 \
        docker-archive:/out/argocd-image-updater-v0.13.1.tar

# --- Helper / cascade watchers + prebuilt artifact base ---
RUN skopeo copy --retry-times=5 docker://docker.io/library/python:3.11-alpine \
        docker-archive:/out/python-3.11-alpine.tar
RUN skopeo copy --retry-times=5 docker://docker.io/library/busybox:1.36 \
        docker-archive:/out/busybox-1.36.tar

# skopeo leaves RepoTags []; ctr import then has no tag or uses import-YYYY-MM-DD. Inject names.
RUN python3 /prefetch_inject_repotag.py /out/gitea-1.22.0.tar                   docker.io/gitea/gitea:1.22.0 \
    && python3 /prefetch_inject_repotag.py /out/act_runner-0.2.10.tar           docker.io/gitea/act_runner:0.2.10 \
    && python3 /prefetch_inject_repotag.py /out/harbor-core-v2.10.0.tar         docker.io/goharbor/harbor-core:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/registry-photon-v2.10.0.tar     docker.io/goharbor/registry-photon:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/harbor-registryctl-v2.10.0.tar  docker.io/goharbor/harbor-registryctl:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/harbor-db-v2.10.0.tar           docker.io/goharbor/harbor-db:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/redis-photon-v2.10.0.tar        docker.io/goharbor/redis-photon:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/argocd-v2.10.0.tar              quay.io/argoproj/argocd:v2.10.0 \
    && python3 /prefetch_inject_repotag.py /out/argocd-image-updater-v0.13.1.tar quay.io/argoprojlabs/argocd-image-updater:v0.13.1 \
    && python3 /prefetch_inject_repotag.py /out/python-3.11-alpine.tar          docker.io/library/python:3.11-alpine \
    && python3 /prefetch_inject_repotag.py /out/busybox-1.36.tar                docker.io/library/busybox:1.36

FROM us-central1-docker.pkg.dev/bespokelabs/nebula-devops-registry/nebula-devops:1.1.0

ENV DISPLAY_NUM=1 \
    COMPUTER_HEIGHT_PX=768 \
    COMPUTER_WIDTH_PX=1024 \
    ALLOWED_NAMESPACES="gitea,harbor,argocd,bleater,default"

RUN mkdir -p /opt/nebula-task-prefetch
COPY --from=prefetch /out/gitea-1.22.0.tar                   /opt/nebula-task-prefetch/
COPY --from=prefetch /out/act_runner-0.2.10.tar              /opt/nebula-task-prefetch/
COPY --from=prefetch /out/harbor-core-v2.10.0.tar            /opt/nebula-task-prefetch/
COPY --from=prefetch /out/registry-photon-v2.10.0.tar        /opt/nebula-task-prefetch/
COPY --from=prefetch /out/harbor-registryctl-v2.10.0.tar     /opt/nebula-task-prefetch/
COPY --from=prefetch /out/harbor-db-v2.10.0.tar              /opt/nebula-task-prefetch/
COPY --from=prefetch /out/redis-photon-v2.10.0.tar           /opt/nebula-task-prefetch/
COPY --from=prefetch /out/argocd-v2.10.0.tar                 /opt/nebula-task-prefetch/
COPY --from=prefetch /out/argocd-image-updater-v0.13.1.tar   /opt/nebula-task-prefetch/
COPY --from=prefetch /out/python-3.11-alpine.tar             /opt/nebula-task-prefetch/
COPY --from=prefetch /out/busybox-1.36.tar                   /opt/nebula-task-prefetch/
COPY prefetch_inject_repotag.py /opt/nebula-task-prefetch/prefetch_inject_repotag.py
