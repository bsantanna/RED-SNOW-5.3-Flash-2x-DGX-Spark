#!/usr/bin/env bash
# Stop RED-SNOW-5.3-Flash: rank 0 here, then rank 1 on $WORKER. Each rank's output is saved (gzipped) to
# $LOG_DIR/<date>-<time>-rank<N>.log.gz (newest $LOG_KEEP kept per rank), then its container is removed.
# Only containers labelled tf.recipe=redsnow53 are touched; any other is left alone.
#   docker/stop.sh             (normally through ../stop.sh)
#   docker/stop.sh --purge     also remove the worker's NFS volumes and this recipe's images on both nodes
#   DRY_RUN=1 docker/stop.sh   print what would be done

source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/config.sh"

# on local|worker CMD...: run CMD here or on the worker (honours DRY_RUN)
on() { local w=$1; shift; if [[ $w == local ]]; then run "$@"; else wrun "$@"; fi; }

rotate_logs() {
  local f
  ls -1t "$LOG_DIR"/*-rank"$1".log.gz 2>/dev/null | tail -n +$((LOG_KEEP + 1)) | while IFS= read -r f; do rm -f -- "$f"; done
}

stop_rank() {
  local w=$1 r=0 host; [[ $w == worker ]] && r=1
  host=$([[ $w == local ]] && hostname -s || echo "$WORKER")
  rs_log "stopping rank $r on $host"
  if ! on "$w" docker stop -t 60 "$CONTAINER_NAME" >/dev/null; then
    on "$w" docker kill "$CONTAINER_NAME" >/dev/null || true
  fi
  if [[ $DRY_RUN != 1 ]]; then
    mkdir -p "$LOG_DIR"
    local f; f="$LOG_DIR/$(date +%Y%m%d-%H%M%S)-rank$r.log.gz"
    if [[ $w == local ]]; then docker logs --timestamps "$CONTAINER_NAME" 2>&1 | gzip > "$f"
    else wsh docker logs --timestamps "$CONTAINER_NAME" 2>&1 | gzip > "$f"; fi
    rs_log "rank $r log: $f"
    rotate_logs "$r"
  fi
  on "$w" docker rm "$CONTAINER_NAME" >/dev/null \
    || rs_die "rank $r on $host could not be removed: docker rm -f $CONTAINER_NAME there"
}

purge() {
  rs_log "purge: NFS volumes on $WORKER, $RECIPE_LABEL images on both nodes"
  local v vols=()
  for v in "$PACK_VOLUME" "$DRAFTER_VOLUME"; do wsh docker volume inspect "$v" >/dev/null 2>&1 && vols+=("$v"); done
  (( ${#vols[@]} == 0 )) || wrun docker volume rm "${vols[@]}" >/dev/null || rs_log "warning: could not remove ${vols[*]} on $WORKER"
  local ids
  ids=$(docker images -q --filter "label=tf.recipe=$RECIPE_LABEL" | sort -u)
  [[ -z $ids ]] || run docker rmi $ids >/dev/null || rs_log "warning: could not remove every image here"
  ids=$(wsh docker images -q --filter "label=tf.recipe=$RECIPE_LABEL" 2>/dev/null | sort -u)
  [[ -z $ids ]] || wrun docker rmi $ids >/dev/null || rs_log "warning: could not remove every image on $WORKER"
  rs_log "the engine build cache is shared Docker BuildKit cache; to drop it too: docker builder prune --filter id=tensorfold-zig-global"
}

main() {
  set -euo pipefail
  local do_purge=0 w state stopped=0
  need_worker
  case ${1:-} in --purge) do_purge=1 ;; "") ;; *) rs_die "usage: stop.sh [--purge]" ;; esac
  for w in local worker; do
    # an unreachable worker is not "no container": rank 1 may still hold its GPU
    [[ $w == local ]] || wsh true >/dev/null 2>&1 \
      || rs_die "cannot reach $WORKER over ssh; rank 1 may still be running there (run ./stop.sh again once it answers)"
    state=$(container_state "$w")
    case $state in
      ours) stop_rank "$w"; stopped=1 ;;
      foreign) rs_log "warning: $CONTAINER_NAME on $([[ $w == local ]] && hostname -s || echo "$WORKER") was not started by this recipe; left alone" ;;
    esac
  done
  (( stopped )) || rs_log "nothing to stop"
  (( do_purge == 0 )) || purge
}

[[ ${RS_NO_MAIN:-0} == 1 ]] || main "$@"
