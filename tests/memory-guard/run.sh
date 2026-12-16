#!/usr/bin/env bash
# Container test for harden-06-memory-guard.sh: AlmaLinux 8 + systemd + Apache
# with a thin fake cPanel layer. Needs network (dnf installs earlyoom from EPEL).
# One stack at a time; container and volumes are removed at the end.
# earlyoom reads /proc/meminfo, which in a container is the whole Docker VM:
# the earlyoom step is reliable only on a quiet VM (few other containers).
# Usage: tests/memory-guard/run.sh [logfile]
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE=k01-memguard-test:el8
NAME="k01mg-test-$$"
LOG="${1:-/dev/null}"

others=$(docker ps -q | wc -l | tr -d ' ')
if (( others >= 6 )); then echo "$others containers already running: wait and retry"; exit 3; fi

docker build -q -t "$IMAGE" "$REPO/tests/memory-guard" >/dev/null
trap 'docker rm -fv "$NAME" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$NAME" --privileged --cgroupns=private \
    --memory 3g --memory-swap 3g -v "$REPO:/repo:ro" "$IMAGE" >/dev/null
for _ in $(seq 60); do
    state=$(docker exec "$NAME" systemctl is-system-running 2>/dev/null || true)
    [[ "$state" == running || "$state" == degraded ]] && break
    sleep 1
done
docker exec "$NAME" bash -c 'echo "cgroup: $(stat -fc %T /sys/fs/cgroup) systemd: $(systemctl --version | head -1)"'
docker exec "$NAME" bash /repo/tests/memory-guard/scenario.sh 2>&1 | tee "$LOG"
