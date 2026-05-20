#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

"$HERE/validate_static.sh"

if [[ "${1:-}" == "--static-only" ]]; then
  echo "=== --static-only: skipping Docker Compose ==="
  exit 0
fi

echo "=== Docker Compose (MailHog + Maddy + verify) ==="
if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE=(docker-compose)
elif [[ -x "$HERE/bin/docker-compose" ]]; then
  COMPOSE=("$HERE/bin/docker-compose")
else
  echo "SKIP: docker compose not installed (static checks already passed)" >&2
  exit 0
fi
docker info >/dev/null 2>&1 || {
  echo "SKIP: Docker daemon not running (static checks already passed)" >&2
  exit 0
}

cleanup() {
  "${COMPOSE[@]}" -f "$HERE/docker-compose.yaml" down -v >/dev/null 2>&1 || true
}
trap cleanup EXIT

cd "$HERE"
"${COMPOSE[@]}" -f docker-compose.yaml up --pull always --abort-on-container-exit --exit-code-from verify
echo "=== Local compose test passed ==="
