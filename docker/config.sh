# RED-SNOW-5.3-Flash docker layer: defaults and helpers, sourced by docker/start.sh and docker/stop.sh.
# Precedence: exported environment > start_with_env.sh (which exports with ${VAR:-...}) > the defaults below.
# Sourcing has no side effects: no ssh, no docker, no files.

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ── nodes and weights ────────────────────────────────────────────────────────
WORKER="${WORKER:-}"                                                          # rank 1 (ssh target): required
MODEL_DIR="${MODEL_DIR:-$HOME/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw}"
DRAFTER_DIR="${DRAFTER_DIR:-$HOME/models/GLM-5.3-Flash-DFlash2}"
NFS_SERVER="${NFS_SERVER:-}"                                                  # empty: rank 0's link address

# ── serving (upstream native/engine.env defaults) ────────────────────────────
SERVED_NAME="${SERVED_NAME:-RED-SNOW-5.3-Flash}"
HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8888}"                                                          # rank 1 serves PORT+1 on 127.0.0.1
API_KEY="${API_KEY:-}"
CONTEXT="${CONTEXT:-274432}"
PARALLEL="${PARALLEL:-2}"
KV_DTYPE="${KV_DTYPE:-fp8}"
MEMORY_RESERVE_GIB="${MEMORY_RESERVE_GIB:-6}"
DRAFTS="${DRAFTS:-on}"                                                        # on | off
ACCEPT_DFLASH2_LICENSE="${ACCEPT_DFLASH2_LICENSE:-no}"
MASTER_PORT="${MASTER_PORT:-29741}"
READY_S="${READY_S:-1200}"
POLL_S="${POLL_S:-5}"

# ── image and containers ─────────────────────────────────────────────────────
TF_REPO="${TF_REPO:-https://github.com/justincasey/TensorFold.git}"
TF_COMMIT="${TF_COMMIT:-ae6404e553b3c3def6da9afea85724719af65e02}"           # tag redsnow-native-v1.1.0
ZIG_VERSION="${ZIG_VERSION:-0.17.0}"
ZIG_SHA256="${ZIG_SHA256:-9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8}"
CUDA_VERSION="${CUDA_VERSION:-13.3.1}"
CONTAINER_NAME="${CONTAINER_NAME:-redsnow53-tf}"
RECIPE_LABEL="${RECIPE_LABEL:-redsnow53}"
PACK_VOLUME="${PACK_VOLUME:-redsnow53-pack}"
DRAFTER_VOLUME="${DRAFTER_VOLUME:-redsnow53-drafter}"
NFS_OPTS="${NFS_OPTS:-ro,nfsvers=4.2,rsize=1048576,wsize=1048576,hard,proto=tcp,nconnect=8,timeo=600,retrans=2}"
LOG_DIR="${LOG_DIR:-$HOME/.cache/redsnow53/logs}"
LOG_KEEP="${LOG_KEEP:-10}"
DRY_RUN="${DRY_RUN:-0}"
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

rs_log() { printf '[redsnow53] %s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
rs_die() { rs_log "error: $*"; exit 1; }
need_worker() { [[ -n $WORKER ]] || rs_die "set WORKER (rank 1's ssh target, e.g. user@spark-b) in start_with_env.sh"; }

# wsh CMD...: run CMD on the worker, each argument arriving exactly as given
wsh() { ssh "${SSH_OPTS[@]}" "$WORKER" -- "$(printf '%q ' "$@")"; }

# masked ARGS...: the arguments as one line, the value after --api-key replaced by ***
masked() {
  local out="" prev="" a
  for a in "$@"; do [[ $prev == --api-key ]] && a='***'; out+="${out:+ }$a"; prev=$a; done
  printf '%s' "$out"
}
# run / wrun CMD...: execute here / on the worker; with DRY_RUN=1 only print "+ CMD" / "+ [<worker>] CMD"
run() { if [[ $DRY_RUN == 1 ]]; then printf '+ %s\n' "$(masked "$@")" >&2; else "$@"; fi; }
wrun() { if [[ $DRY_RUN == 1 ]]; then printf '+ [%s] %s\n' "${WORKER%%.*}" "$(masked "$@")" >&2; else wsh "$@"; fi; }

image_tag() {
  if [[ -n ${IMAGE:-} ]]; then printf '%s\n' "$IMAGE"; return; fi
  printf 'redsnow53-tf:%s-%s\n' "${TF_COMMIT:0:12}" "$(sha256sum "$REPO_ROOT/docker/Dockerfile" | cut -c1-8)"
}

# passthrough_env: "-e" "KEY=value" (one per line) for the engine variables in this environment, as upstream's
# native/cluster.sh engine_env() passes them; the three NCCL keys start.sh sets per rank are left out.
passthrough_env() {
  env | grep -E '^(TF_GLM_|TF_KV_|TF_ROCE_|TF_HEAT_|TENSORFOLD_|NCCL_)[A-Z0-9_]*=' \
      | grep -vE '^NCCL_(IB_HCA|SOCKET_IFNAME|COMM_ID)=' | sort | while IFS= read -r kv; do printf -- '-e\n%s\n' "$kv"; done
}

# pair_fabric R0_LINES R1_LINES: from "dev netdev ip" lines (Up RDMA ports) of each node, the pair's rails, exactly as
# upstream's native/cluster.sh fabric(): netdevs sharing a /24; the first pair carries NCCL's sockets and the address.
# Prints "R0_IF R0_HCAS R0_IP R1_IF R1_HCAS R1_IP"; returns 1 when nothing pairs.
pair_fabric() {
  local r0_if="" r0_hca="" r0_ip="" r1_if="" r1_hca="" r1_ip="" d0 n0 ip0 d1 n1 ip1
  while read -r d0 n0 ip0; do
    [[ -n $ip0 ]] || continue
    while read -r d1 n1 ip1; do
      [[ -n $ip1 && ${ip1%.*} == "${ip0%.*}" ]] || continue
      if [[ -z $r0_if ]]; then r0_if=$n0 r0_ip=$ip0 r1_if=$n1 r1_ip=$ip1; fi
      r0_hca+=${r0_hca:+,}$d0 r1_hca+=${r1_hca:+,}$d1
    done <<<"$2"
  done <<<"$1"
  [[ -n $r0_if ]] || return 1
  printf '%s %s %s %s %s %s\n' "$r0_if" "$r0_hca" "$r0_ip" "$r1_if" "$r1_hca" "$r1_ip"
}

RDMA_PORTS_Q='ibdev2netdev 2>/dev/null | while read -r dev _ _ _ net state; do
  [[ $state == "(Up)" ]] || continue
  ip -4 -br addr show "$net" | awk -v d="$dev" -v n="$net" "{split(\$3,a,\"/\"); print d, n, a[1]}"
done | sort'
rdma_ports() { bash -c "$RDMA_PORTS_Q"; }
wrdma_ports() { wsh bash -c "$RDMA_PORTS_Q"; }

# rank_run_args RANK: the `docker run` arguments (one per line) for that rank; needs R0_IF R0_HCAS R0_IP R1_IF R1_HCAS
# and IMAGE. Rank 1 reads the weights from the NFS volumes, rank 0 from the host paths. No restart policy.
rank_run_args() {
  local r=$1 iface hcas pack drafter bind=$HOST port=$PORT
  if [[ $r == 0 ]]; then iface=$R0_IF hcas=$R0_HCAS pack=$MODEL_DIR drafter=$DRAFTER_DIR
  else iface=$R1_IF hcas=$R1_HCAS pack=$PACK_VOLUME drafter=$DRAFTER_VOLUME bind=127.0.0.1 port=$((PORT + 1)); fi
  local a=(-d --name "$CONTAINER_NAME" --label "tf.recipe=$RECIPE_LABEL" --label "tf.rank=$r"
           --gpus all --ipc=host --network host --shm-size 16g --cap-add IPC_LOCK
           --ulimit memlock=-1 --ulimit stack=67108864 --device /dev/infiniband
           -e TF_GLM_RANK="$r" -e TF_GLM_WORLD=2 -e "NCCL_COMM_ID=$R0_IP:$MASTER_PORT"
           -e "NCCL_SOCKET_IFNAME=$iface" -e "NCCL_IB_HCA=$hcas" -e "TF_ROCE_HCA=${TF_ROCE_HCA:-$hcas}"
           -e "NCCL_DEBUG=${NCCL_DEBUG:-WARN}")
  [[ -n ${TENSORFOLD_MEMORY_RESERVE_GIB:-} ]] || a+=(-e "TENSORFOLD_MEMORY_RESERVE_GIB=$MEMORY_RESERVE_GIB")
  local pe; mapfile -t pe < <(passthrough_env); a+=("${pe[@]}")
  a+=(-v "$pack:/models/pack:ro")
  [[ $DRAFTS == on ]] && a+=(-v "$drafter:/models/drafter:ro")
  a+=("$IMAGE" tensorfold-native serve /models/pack --name "$SERVED_NAME" --host "$bind" --port "$port"
      --context "$CONTEXT" --parallel "$PARALLEL" --kv-cache "$KV_DTYPE")
  if [[ $DRAFTS == on ]]; then a+=(--drafter /models/drafter); else a+=(--no-drafts); fi
  [[ -z $API_KEY ]] || a+=(--api-key "$API_KEY")
  printf '%s\n' "${a[@]}"
}

# container_state local|worker: none (no $CONTAINER_NAME), ours (label tf.recipe=$RECIPE_LABEL) or foreign
container_state() {
  local fmt='{{index .Config.Labels "tf.recipe"}}' label
  if [[ $1 == worker ]]; then label=$(wsh docker inspect -f "$fmt" "$CONTAINER_NAME" 2>/dev/null) || { echo none; return; }
  else label=$(docker inspect -f "$fmt" "$CONTAINER_NAME" 2>/dev/null) || { echo none; return; }; fi
  if [[ $label == "$RECIPE_LABEL" ]]; then echo ours; else echo foreign; fi
}
