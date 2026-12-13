#!/usr/bin/env bash
# RED-SNOW-5.3-Flash (EXL3 SAGE 4.91bpw), TP=2 on two DGX Sparks (rank 0: this machine, the API; rank 1: WORKER), entirely in Docker.
# Edit the settings below; anything exported in your shell wins over them. Defaults: docker/config.sh.
#
#   ./start_with_env.sh                 build/ship the image if needed, start both ranks, wait for /health
#   ./start_with_env.sh restart         stop, then start
#   DRY_RUN=1 ./start_with_env.sh       print every docker command; change nothing
#   ./stop.sh                           stop both ranks, save logs to ~/.cache/redsnow53/logs
#   ./stop.sh --purge                   also remove rank 1's NFS volumes and the images on both nodes
#
# Status and logs:
#   docker ps --filter label=tf.recipe=redsnow53          (and: ssh $WORKER docker ps --filter ...)
#   docker logs -f redsnow53-tf                           rank 0
#   ssh $WORKER docker logs -f redsnow53-tf              rank 1
#
# One-time on rank 0 (sudo): export the pack and the drafter to rank 1's link address, read-only (README step 3):
#   echo "$HOME/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw <rank 1 link IP>(ro,no_subtree_check,all_squash,anonuid=$(id -u),anongid=$(id -g))" | sudo tee -a /etc/exports
#   echo "$HOME/models/GLM-5.3-Flash-DFlash2 <rank 1 link IP>(ro,no_subtree_check,all_squash,anonuid=$(id -u),anongid=$(id -g))" | sudo tee -a /etc/exports
#   sudo exportfs -ra
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

export WORKER="${WORKER:-}"                                    # required: rank 1's ssh target, e.g. user@spark-b
export MODEL_DIR="${MODEL_DIR:-$HOME/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw}"
export DRAFTER_DIR="${DRAFTER_DIR:-$HOME/models/GLM-5.3-Flash-DFlash2}"   # incoai/GLM-5.3-Flash-DFlash2 @ bf582e4e
export DRAFTS="${DRAFTS:-on}"                                  # off: serve without the drafter
export ACCEPT_DFLASH2_LICENSE="${ACCEPT_DFLASH2_LICENSE:-yes}"  # the drafter is CC BY-NC-ND 4.0: non-commercial use only
export PORT="${PORT:-8888}"
export SERVED_NAME="${SERVED_NAME:-RED-SNOW-5.3-Flash}"
# export CONTEXT=274432          # tokens per stream (upstream default: 2 x 274,432); e.g. PARALLEL=8 CONTEXT=65536
# export PARALLEL=2
# export KV_DTYPE=fp8            # or bf16
# export MEMORY_RESERVE_GIB=6
# export API_KEY=...             # require a key on the API

exec ./docker/start.sh "$@"
