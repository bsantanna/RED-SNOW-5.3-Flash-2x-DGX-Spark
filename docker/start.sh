#!/usr/bin/env bash
# Start RED-SNOW-5.3-Flash on two DGX Sparks in Docker: rank 1 on $WORKER, then rank 0 here (the API).
#   docker/start.sh [restart]        (normally through ../start_with_env.sh, which sets the env)
#   DRY_RUN=1 docker/start.sh        print every docker command; nothing is built, created or started
# Steps: preflight → image (build here, ship to the worker) → link → NFS volumes on the worker → launch →
# /health → smoke request → summary. A rank that exits during startup fails the start (containers are left for
# `docker logs`; ./stop.sh removes them). Settings and their defaults: docker/config.sh.

source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/config.sh"

LICENSE_MSG="the DFlash2 drafter (incoai/GLM-5.3-Flash-DFlash2) is CC BY-NC-ND 4.0: non-commercial use only.
Set ACCEPT_DFLASH2_LICENSE=yes to accept it, or DRAFTS=off to serve without drafting."
EXPORT_OPTS='ro,no_subtree_check,all_squash,anonuid=1000,anongid=1000'

port_busy() { [[ -n $("$@" 2>/dev/null) ]]; }

preflight() {
  need_worker
  [[ $DRAFTS == on || $DRAFTS == off ]] || rs_die "DRAFTS is on or off, not $DRAFTS"
  [[ $DRAFTS == off || $ACCEPT_DFLASH2_LICENSE == yes ]] || rs_die "$LICENSE_MSG"

  [[ -f $MODEL_DIR/config.json && -f $MODEL_DIR/model.safetensors.index.json ]] \
    || rs_die "no RED-SNOW pack in $MODEL_DIR (config.json, model.safetensors.index.json)"
  local missing
  missing=$(python3 -I -c 'import json, os, sys
d = sys.argv[1]
shards = sorted(set(json.load(open(os.path.join(d, "model.safetensors.index.json")))["weight_map"].values()))
print(" ".join(s for s in shards if not os.path.isfile(os.path.join(d, s))))' "$MODEL_DIR") \
    || rs_die "cannot read $MODEL_DIR/model.safetensors.index.json"
  [[ -z $missing ]] || rs_die "shards missing in $MODEL_DIR: $missing"
  if [[ $DRAFTS == on ]]; then
    [[ -f $DRAFTER_DIR/config.json && -f $DRAFTER_DIR/model.safetensors ]] \
      || rs_die "no DFlash2 drafter in $DRAFTER_DIR (config.json, model.safetensors); or DRAFTS=off"
  fi

  wsh true >/dev/null 2>&1 || rs_die "cannot reach $WORKER over key-based ssh"

  local where state stopped=0
  for where in local worker; do
    state=$(container_state "$where")
    if [[ $state == foreign ]]; then
      rs_die "a container named $CONTAINER_NAME on $([[ $where == local ]] && hostname -s || echo "$WORKER") was not started by this recipe (no tf.recipe=$RECIPE_LABEL label); remove or rename it first"
    elif [[ $state == ours && $stopped == 0 ]]; then
      rs_log "a previous $RECIPE_LABEL run is still there: stopping it first"
      run "$REPO_ROOT/docker/stop.sh" || rs_die "could not stop the previous run"
      stopped=1
    fi
  done

  if [[ $DRY_RUN != 1 || $stopped == 0 ]]; then
    ! port_busy ss -ltnH "sport = :$PORT" || rs_die "port $PORT is in use on $(hostname -s) (another model server?)"
    ! port_busy wsh ss -ltnH "sport = :$((PORT + 1))" || rs_die "port $((PORT + 1)) is in use on $WORKER"
  fi
  rs_log "preflight OK: weights, drafter ${DRAFTS}, $WORKER reachable, ports $PORT/$((PORT + 1)) free"
}

ensure_image() {
  IMAGE=$(image_tag)
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    rs_log "building $IMAGE (the first build takes a while)"
    run docker build -f "$REPO_ROOT/docker/Dockerfile" \
      --build-arg "TF_REPO=$TF_REPO" --build-arg "TF_COMMIT=$TF_COMMIT" --build-arg "ZIG_VERSION=$ZIG_VERSION" \
      --build-arg "ZIG_SHA256=$ZIG_SHA256" --build-arg "CUDA_VERSION=$CUDA_VERSION" \
      --build-arg "DOCKERFILE_SHA=$(sha256sum "$REPO_ROOT/docker/Dockerfile" | cut -c1-8)" \
      -t "$IMAGE" "$REPO_ROOT/docker" || rs_die "image build failed"
  fi
  if [[ $DRY_RUN == 1 ]] && ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    printf '+ docker save %s | ssh %s docker load\n' "$IMAGE" "$WORKER" >&2; return 0
  fi
  local here there
  here=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null) || rs_die "no image $IMAGE after the build"
  there=$(wsh docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null) || there=""
  [[ $here == "$there" ]] && { rs_log "image $IMAGE on both nodes"; return 0; }
  if [[ $DRY_RUN == 1 ]]; then printf '+ docker save %s | ssh %s docker load\n' "$IMAGE" "$WORKER" >&2; return 0; fi
  rs_log "shipping $IMAGE to $WORKER (docker save | docker load)"
  docker save "$IMAGE" | wsh docker load >/dev/null || rs_die "could not ship $IMAGE to $WORKER"
}

ensure_volumes() {
  local addr=${NFS_SERVER:-$R0_IP} pair vol path want have
  local pairs=("$PACK_VOLUME:$MODEL_DIR"); [[ $DRAFTS == on ]] && pairs+=("$DRAFTER_VOLUME:$DRAFTER_DIR")
  for pair in "${pairs[@]}"; do
    vol=${pair%%:*} path=${pair#*:} want=":$path addr=$addr,$NFS_OPTS"
    if have=$(wsh docker volume inspect -f '{{.Options.device}} {{.Options.o}}' "$vol" 2>/dev/null); then
      [[ $have == "$want" ]] || rs_die "volume $vol on $WORKER points to [$have], not [$want]. Remove it there: ssh $WORKER docker volume rm $vol"
    else
      wrun docker volume create --driver local --opt type=nfs --opt "o=addr=$addr,$NFS_OPTS" --opt "device=:$path" "$vol" \
        >/dev/null || rs_die "could not create volume $vol on $WORKER"
    fi
    [[ $DRY_RUN == 1 ]] && continue
    wsh docker run --rm -v "$vol:/w:ro" --entrypoint test "$IMAGE" -f /w/config.json >/dev/null 2>&1 \
      || rs_die "$WORKER cannot read $path over NFS from $addr. Export it once on $(hostname -s):
  echo '$path ${R1_IP}($EXPORT_OPTS)' | sudo tee -a /etc/exports
  sudo exportfs -ra"
  done
}

launch() {
  local a
  mapfile -t a < <(rank_run_args 1)
  rs_log "starting rank 1 on $WORKER"
  wrun docker run "${a[@]}" >/dev/null || rs_die "rank 1 did not start on $WORKER"
  mapfile -t a < <(rank_run_args 0)
  rs_log "starting rank 0 here"
  run docker run "${a[@]}" >/dev/null || rs_die "rank 0 did not start"
}

dump_logs() {
  printf '── rank 0 (%s): last 40 lines\n' "$(hostname -s)" >&2; docker logs --tail 40 "$CONTAINER_NAME" >&2 2>&1 || true
  printf '── rank 1 (%s): last 40 lines\n' "$WORKER" >&2; wsh docker logs --tail 40 "$CONTAINER_NAME" >&2 2>&1 || true
}

wait_ready() {
  local t0=$SECONDS r st
  while :; do
    if curl -sf -m 2 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then rs_log "ready after $((SECONDS - t0)) s"; return 0; fi
    for r in 0 1; do
      # `|| st=…`: under set -e a failing inspect/ssh must reach rs_die with logs, not kill the script silently
      if [[ $r == 0 ]]; then st=$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null) || st=gone
      else st=$(wsh docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null) || st=unreachable; fi
      [[ $st != unreachable ]] || { dump_logs; rs_die "cannot reach $WORKER while rank 1 loads (out of memory? network?); ./stop.sh cleans up once it answers"; }
      [[ $st == true ]] || { dump_logs; rs_die "rank $r exited during startup (logs above; ./stop.sh cleans up)"; }
    done
    (( SECONDS - t0 < READY_S )) || { dump_logs; rs_die "not ready after ${READY_S}s (logs above)"; }
    sleep "$POLL_S"
  done
}

smoke() {
  local body reply text auth=()
  [[ -z $API_KEY ]] || auth=(-H "Authorization: Bearer $API_KEY")
  body=$(jq -cn --arg m "$SERVED_NAME" '{model: $m, max_tokens: 64, messages: [{role: "user", content: "Reply with OK."}]}')
  reply=$(curl -s -m 180 "${auth[@]}" -H 'Content-Type: application/json' -d "$body" \
            "http://127.0.0.1:$PORT/v1/chat/completions" 2>/dev/null) || reply=""
  text=$(jq -r '.choices[0].message | (.content // .reasoning // .reasoning_content // "")' <<<"$reply" 2>/dev/null) || text=""
  if [[ -n ${text//[[:space:]]/} ]]; then rs_log "smoke OK: ${text:0:40}"
  else rs_log "warning: smoke test failed (no content in the reply); the server is still running"; fi
  return 0
}

main() {
  set -euo pipefail
  if [[ ${1:-} == restart ]]; then shift; "$REPO_ROOT/docker/stop.sh"; fi
  preflight
  ensure_image
  local fab=${FABRIC:-}
  [[ -n $fab ]] || fab=$(pair_fabric "$(rdma_ports)" "$(wrdma_ports)") \
    || rs_die "no RDMA subnet shared by $(hostname -s) and $WORKER (ibdev2netdev on both)"
  read -r R0_IF R0_HCAS R0_IP R1_IF R1_HCAS R1_IP <<<"$fab"
  rs_log "link: $(hostname -s) $R0_IF [$R0_HCAS] $R0_IP <-> $WORKER $R1_IF [$R1_HCAS] $R1_IP"
  ensure_volumes
  launch
  if [[ $DRY_RUN == 1 ]]; then rs_log "DRY_RUN: nothing was built, created or started"; return 0; fi
  wait_ready
  smoke
  local ip; ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  cat <<EOF

  RED-SNOW-5.3-Flash is serving
    API      http://${ip:-$(hostname -s)}:$PORT/v1   (model: $SERVED_NAME${API_KEY:+, API key required})
    Window   $CONTEXT tokens × $PARALLEL streams · $KV_DTYPE KV · drafts $DRAFTS
    Image    $IMAGE
    Logs     docker logs -f $CONTAINER_NAME   |   ssh $WORKER docker logs -f $CONTAINER_NAME
    Stop     ./stop.sh   (./stop.sh --purge also removes the NFS volumes and images)

EOF
}

[[ ${RS_NO_MAIN:-0} == 1 ]] || main "$@"
