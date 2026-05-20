# syntax=docker/dockerfile:1
# No skopeo prefetch needed — base image's k3s containerd cache already
# has docker.io/library/python:3.11-slim, which we use for all stub
# workload Deployments in this task.
FROM us-central1-docker.pkg.dev/bespokelabs/nebula-devops-registry/nebula-devops:1.1.0

ENV DISPLAY_NUM=1 \
    COMPUTER_HEIGHT_PX=768 \
    COMPUTER_WIDTH_PX=1024 \
    ALLOWED_NAMESPACES="argocd,bleater,bleater-apps,bleater-services,bleater-fanout,fanout-svc,bleater-events,bleater-system,bleater-platform-system,default"
