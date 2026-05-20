# syntax=docker/dockerfile:1
# Prefetch stage: pulls workload images during `docker build` so k3s containerd
# has them at task runtime (k3s uses its own image cache separate from the task
# container's docker cache). The parent Statping task doesn't need this because
# it doesn't deploy new workloads — it uses Statping/PostgreSQL/Redis/RabbitMQ
# pre-baked into the nebula-devops:1.1.0 base. Our task deploys log-shipper +
# Prom/Loki/Grafana stubs, all of which need their image in k3s containerd.
#
# Lightweight images only (nginx + python:3.11-alpine) — grafana/grafana:9.5.21
# was triggering cloud-build size limits on a previous attempt; replaced with
# nginx-based stubs.
FROM debian:bookworm-slim AS prefetch
RUN apt-get update \
    && apt-get install -y --no-install-recommends skopeo ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*
COPY prefetch_inject_repotag.py /prefetch_inject_repotag.py
WORKDIR /out
RUN skopeo copy --retry-times=5 docker://docker.io/library/nginx:1.25-alpine \
        docker-archive:/out/nginx-1.25-alpine.tar
RUN skopeo copy --retry-times=5 docker://docker.io/library/python:3.11-alpine \
        docker-archive:/out/python-3.11-alpine.tar
RUN python3 /prefetch_inject_repotag.py /out/nginx-1.25-alpine.tar docker.io/library/nginx:1.25-alpine \
    && python3 /prefetch_inject_repotag.py /out/python-3.11-alpine.tar docker.io/library/python:3.11-alpine

FROM us-central1-docker.pkg.dev/bespokelabs/nebula-devops-registry/nebula-devops:1.1.0

ENV DISPLAY_NUM=1 \
    COMPUTER_HEIGHT_PX=768 \
    COMPUTER_WIDTH_PX=1024 \
    ALLOWED_NAMESPACES="observability,default"

RUN mkdir -p /opt/nebula-task-prefetch
COPY --from=prefetch /out/nginx-1.25-alpine.tar /opt/nebula-task-prefetch/
COPY --from=prefetch /out/python-3.11-alpine.tar /opt/nebula-task-prefetch/
COPY prefetch_inject_repotag.py /opt/nebula-task-prefetch/prefetch_inject_repotag.py
