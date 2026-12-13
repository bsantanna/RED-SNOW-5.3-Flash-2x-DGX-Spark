#!/usr/bin/env bash
# Stop RED-SNOW-5.3-Flash on both Sparks (see start_with_env.sh).
#   ./stop.sh            stop both ranks, save their logs to ~/.cache/redsnow53/logs, remove the containers
#   ./stop.sh --purge    also remove rank 1's NFS volumes and this recipe's images on both nodes
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
export WORKER="${WORKER:-$(sed -n 's/^export WORKER="\${WORKER:-\(.*\)}".*/\1/p' start_with_env.sh)}"   # the one set in start_with_env.sh
exec ./docker/stop.sh "$@"
