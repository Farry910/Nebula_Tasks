# syntax=docker/dockerfile:1
# v2: minimal prefetch — Nebula base image (nebula-devops:1.1.0) ALREADY ships
# with Gitea (1.25.4) + act_runner + full Harbor (v2.14.1) + ArgoCD pre-deployed
# in the cluster. v1 redeployed everything from scratch and exceeded 300s on
# harbor-db (ErrImageNeverPull on v2.10.0 vs the pre-baked v2.14.1). v2 leans
# on the pre-baked stack and only prefetches the two images the base doesn't
# already have: python:3.11-alpine (cascade watchers) + argocd-image-updater.
FROM debian:bookworm-slim AS prefetch
RUN apt-get update \
    && apt-get install -y --no-install-recommends skopeo ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*
COPY prefetch_inject_repotag.py /prefetch_inject_repotag.py
WORKDIR /out

RUN skopeo copy --retry-times=5 docker://docker.io/library/python:3.11-alpine \
        docker-archive:/out/python-3.11-alpine.tar
RUN skopeo copy --retry-times=5 docker://quay.io/argoprojlabs/argocd-image-updater:v0.13.1 \
        docker-archive:/out/argocd-image-updater-v0.13.1.tar
RUN python3 /prefetch_inject_repotag.py /out/python-3.11-alpine.tar docker.io/library/python:3.11-alpine \
    && python3 /prefetch_inject_repotag.py /out/argocd-image-updater-v0.13.1.tar quay.io/argoprojlabs/argocd-image-updater:v0.13.1

FROM us-central1-docker.pkg.dev/bespokelabs/nebula-devops-registry/nebula-devops:1.1.0

ENV DISPLAY_NUM=1 \
    COMPUTER_HEIGHT_PX=768 \
    COMPUTER_WIDTH_PX=1024 \
    ALLOWED_NAMESPACES="gitea,harbor,argocd,bleater,bleater-system,bleater-platform-system,default"

RUN mkdir -p /opt/nebula-task-prefetch
COPY --from=prefetch /out/python-3.11-alpine.tar           /opt/nebula-task-prefetch/
COPY --from=prefetch /out/argocd-image-updater-v0.13.1.tar /opt/nebula-task-prefetch/
COPY prefetch_inject_repotag.py /opt/nebula-task-prefetch/prefetch_inject_repotag.py
