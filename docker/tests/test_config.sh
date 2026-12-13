# docker/config.sh: defaults, precedence, pure helpers.

test_defaults() { source docker/config.sh
  assert_eq 8888 "$PORT" port; assert_eq 274432 "$CONTEXT" ctx; assert_eq 2 "$PARALLEL" par
  assert_eq fp8 "$KV_DTYPE" kv; assert_eq redsnow53-tf "$CONTAINER_NAME" name; assert_eq 29741 "$MASTER_PORT" master
  assert_eq 6 "$MEMORY_RESERVE_GIB" reserve; assert_eq on "$DRAFTS" drafts; assert_eq 1200 "$READY_S" ready; }

test_env_wins() { export PORT=9000 CONTEXT=65536; source docker/config.sh
  assert_eq 9000 "$PORT" port; assert_eq 65536 "$CONTEXT" ctx; assert_eq 2 "$PARALLEL" untouched_default; }

test_image_tag() { source docker/config.sh
  assert_eq "redsnow53-tf:ae6404e553b3-$(sha256sum docker/Dockerfile | cut -c1-8)" "$(image_tag)" tag; }

test_image_tag_explicit() { export IMAGE=mine:1; source docker/config.sh; assert_eq mine:1 "$(image_tag)" explicit; }

test_passthrough() { export TF_GLM_X=1 NCCL_DEBUG=INFO NCCL_IB_HCA=bad TENSORFOLD_Y='a b' OTHER=no; source docker/config.sh
  out=$(passthrough_env)
  assert_contains "$out" $'-e\nTF_GLM_X=1' glm; assert_contains "$out" $'-e\nNCCL_DEBUG=INFO' nccl
  assert_contains "$out" $'-e\nTENSORFOLD_Y=a b' spaces
  assert_not_contains "$out" NCCL_IB_HCA excluded; assert_not_contains "$out" OTHER other; }

test_pair_fabric() { source docker/config.sh
  r0=$'rocep1s0f1 enp1s0f1np1 10.100.0.1\nroceP2p1s0f1 enP2p1s0f1np1 10.101.0.1'
  r1=$'rocep1s0f1 enp1s0f1np1 10.100.0.2\nroceP2p1s0f1 enP2p1s0f1np1 10.101.0.2'
  assert_eq "enp1s0f1np1 rocep1s0f1,roceP2p1s0f1 10.100.0.1 enp1s0f1np1 rocep1s0f1,roceP2p1s0f1 10.100.0.2" \
    "$(pair_fabric "$r0" "$r1")" pair; }

test_pair_fabric_none() { source docker/config.sh; assert_exit 1 pair_fabric "a b 10.0.0.1" "c d 10.9.0.2"; }

rank_fixture() { R0_IF=e0 R0_HCAS=h0 R0_IP=10.100.0.1 R1_IF=e1 R1_HCAS=h1 IMAGE=img; }

test_rank1_args() { source docker/config.sh; rank_fixture; out=$(rank_run_args 1)
  for s in --name redsnow53-tf tf.recipe=redsnow53 tf.rank=1 TF_GLM_RANK=1 TF_GLM_WORLD=2 \
           NCCL_COMM_ID=10.100.0.1:29741 NCCL_SOCKET_IFNAME=e1 NCCL_IB_HCA=h1 TF_ROCE_HCA=h1 \
           redsnow53-pack:/models/pack:ro redsnow53-drafter:/models/drafter:ro /dev/infiniband \
           $'--host\n127.0.0.1' $'--port\n8889' $'--drafter\n/models/drafter' $'--kv-cache\nfp8' \
           $'--context\n274432' $'--parallel\n2' $'img\ntensorfold-native\nserve\n/models/pack'; do
    assert_contains "$out" "$s" "$s"; done
  assert_not_contains "$out" --restart norestart; }

test_rank0_args_nodrafts() { export DRAFTS=off; source docker/config.sh; rank_fixture; out=$(rank_run_args 0)
  assert_contains "$out" "$MODEL_DIR:/models/pack:ro" bind; assert_contains "$out" --no-drafts nodraft
  assert_not_contains "$out" /models/drafter nodrafter; assert_contains "$out" $'--host\n0.0.0.0' host
  assert_contains "$out" $'--port\n8888' port; assert_contains "$out" NCCL_SOCKET_IFNAME=e0 if0; }

test_rank_args_api_key() { export API_KEY=sekret; source docker/config.sh; rank_fixture
  assert_contains "$(rank_run_args 0)" $'--api-key\nsekret' key; }

test_dry_run_masks_key() { export DRY_RUN=1 API_KEY=sekret WORKER=spark-b; source docker/config.sh
  out=$(run docker run x --api-key sekret 2>&1)
  assert_not_contains "$out" sekret mask; assert_contains "$out" "+ docker run x --api-key ***" masked
  out=$(wrun docker run y 2>&1); assert_contains "$out" "+ [spark-b] docker run y" worker; }

test_wsh_quotes_args() { use_shims; export WORKER=spark-b; source docker/config.sh
  out=$(wsh printf '%s|' 'a b' "c'd"); assert_eq "a b|c'd|" "$out" quoting; }

test_source_no_side_effects() { use_shims; source docker/config.sh; declare -F rank_run_args >/dev/null || fail "config.sh not loaded"
  assert_eq "" "$(cat "$SHIM_LOG")" quiet; }

test_container_state() { use_shims; export WORKER=spark-b; source docker/config.sh
  echo redsnow53 > "$SHIM_DIR/local.docker.inspect"; assert_eq ours "$(container_state local)" ours
  echo glm53-spark > "$SHIM_DIR/worker.docker.inspect"; assert_eq foreign "$(container_state worker)" foreign
  echo 1 > "$SHIM_DIR/local.docker.inspect.rc"; assert_eq none "$(container_state local)" none; }
