#!/usr/bin/env bash
# Runs the k01-healthcheck bats suite in an AlmaLinux 8 container (bash 4.4,
# GNU coreutils, flock) like the target server. The container is removed at the end.
# Usage: tests/healthcheck/run.sh [bats args...]
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE=k01-healthcheck-test:el8
docker build -q -t "$IMAGE" "$REPO/tests/healthcheck" >/dev/null
exec docker run --rm --network none -v "$REPO:/repo:ro" "$IMAGE" \
    bats "${@:-tests/healthcheck/k01-healthcheck.bats}"
