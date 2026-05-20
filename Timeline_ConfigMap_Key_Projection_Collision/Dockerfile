# syntax=docker/dockerfile:1
# Prefetch stage — pulls workload images during `docker build` (Horizon uses
# --network=host) so k3s never needs Docker Hub at runtime (air-gapped).
#
# Debian (not Alpine) for the prefetch stage — Horizon's pull-through block
# runs `dpkg-divert` right after the first FROM; on Alpine that step fails.
FROM debian:bookworm-slim AS prefetch
RUN apt-get update \
    && apt-get install -y --no-install-recommends skopeo ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*
COPY prefetch_inject_repotag.py /prefetch_inject_repotag.py
WORKDIR /out
RUN skopeo copy --retry-times=5 docker://docker.io/library/python:3.11-alpine \
        docker-archive:/out/python-3.11-alpine.tar
# skopeo leaves RepoTags []; ctr import then has no tag. Inject names.
RUN python3 /prefetch_inject_repotag.py /out/python-3.11-alpine.tar docker.io/library/python:3.11-alpine

FROM us-central1-docker.pkg.dev/bespokelabs/nebula-devops-registry/nebula-devops:1.1.0

ENV DISPLAY_NUM=1 \
    COMPUTER_HEIGHT_PX=768 \
    COMPUTER_WIDTH_PX=1024 \
    ALLOWED_NAMESPACES="bleater,default"

RUN mkdir -p /opt/nebula-task-prefetch
COPY --from=prefetch /out/python-3.11-alpine.tar /opt/nebula-task-prefetch/
COPY prefetch_inject_repotag.py /opt/nebula-task-prefetch/prefetch_inject_repotag.py
