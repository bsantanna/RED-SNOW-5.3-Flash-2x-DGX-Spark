# docker/start.sh: preflight, image, volumes, launch, readiness, smoke, dry run.

# start_fixture: shims, fake weights (2-shard pack + drafter), no containers anywhere, link already known.
start_fixture() {
  use_shims
  MODEL_DIR=$(mktemp -d) DRAFTER_DIR=$(mktemp -d) LOG_DIR=$(mktemp -d)
  echo '{}' > "$MODEL_DIR/config.json"
  echo '{"weight_map":{"a":"model-00001-of-00002.safetensors","b":"model-00002-of-00002.safetensors"}}' \
    > "$MODEL_DIR/model.safetensors.index.json"
  touch "$MODEL_DIR/model-00001-of-00002.safetensors" "$MODEL_DIR/model-00002-of-00002.safetensors"
  echo '{}' > "$DRAFTER_DIR/config.json"; touch "$DRAFTER_DIR/model.safetensors"
  echo 1 > "$SHIM_DIR/local.docker.inspect.rc"; echo 1 > "$SHIM_DIR/worker.docker.inspect.rc"
  export MODEL_DIR DRAFTER_DIR LOG_DIR WORKER=spark-b ACCEPT_DFLASH2_LICENSE=yes POLL_S=0.1
  export FABRIC="e0 h0 10.100.0.1 e1 h1 10.100.0.2"
  RS_NO_MAIN=1 source docker/start.sh
  read -r R0_IF R0_HCAS R0_IP R1_IF R1_HCAS R1_IP <<<"$FABRIC"
}

test_license_gate() { start_fixture; ACCEPT_DFLASH2_LICENSE=no DRAFTS=on
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" "CC BY-NC-ND" names_license; }

test_license_off_ok() { start_fixture; ACCEPT_DFLASH2_LICENSE=no DRAFTS=off; assert_exit 0 preflight; }

test_preflight_ok() { start_fixture; assert_exit 0 preflight; }

test_missing_shard() { start_fixture; rm "$MODEL_DIR/model-00002-of-00002.safetensors"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" model-00002 names_shard; }

test_missing_drafter() { start_fixture; rm "$DRAFTER_DIR/model.safetensors"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" "$DRAFTER_DIR" names_dir; }

test_preflight_foreign_container() { start_fixture; rm "$SHIM_DIR/local.docker.inspect.rc"; echo glm53-spark > "$SHIM_DIR/local.docker.inspect"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" "not started by this recipe" refuse; }

test_preflight_port_busy() { start_fixture; echo 'LISTEN 0 4096 0.0.0.0:8888 0.0.0.0:*' > "$SHIM_DIR/local.ss"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" 8888 names_port; }

test_preflight_worker_port_busy() { start_fixture; echo 'LISTEN 0 4096 127.0.0.1:8889 0.0.0.0:*' > "$SHIM_DIR/worker.ss"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" 8889 names_port; }

test_preflight_ssh_fails() { start_fixture; echo 255 > "$SHIM_DIR/ssh.rc"
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" spark-b names_worker; }

test_ensure_image_reships_on_id_mismatch() { start_fixture
  echo sha256:aaa > "$SHIM_DIR/local.docker.image"; echo sha256:bbb > "$SHIM_DIR/worker.docker.image"
  ensure_image; log=$(cat "$SHIM_LOG")
  assert_contains "$log" "WHERE=local docker save" ship; assert_contains "$log" "WHERE=worker docker load" load
  assert_not_contains "$log" "docker build" nobuild; }

test_ensure_image_no_ship_when_same() { start_fixture
  echo sha256:aaa > "$SHIM_DIR/local.docker.image"; echo sha256:aaa > "$SHIM_DIR/worker.docker.image"
  ensure_image; log=$(cat "$SHIM_LOG"); assert_not_contains "$log" "docker save" noship
  assert_contains "$log" "WHERE=worker docker image inspect" compared; }

test_ensure_image_builds_when_missing() { start_fixture; echo 1 > "$SHIM_DIR/local.docker.image.rc"
  ( ensure_image ) >/dev/null 2>&1; log=$(cat "$SHIM_LOG")
  assert_contains "$log" "WHERE=local docker build -f $REPO_ROOT/docker/Dockerfile" build
  assert_contains "$log" "TF_COMMIT=ae6404e553b3c3def6da9afea85724719af65e02" commit; }

test_volume_created_when_missing() { start_fixture; IMAGE=img; echo 1 > "$SHIM_DIR/worker.docker.volume.inspect.rc"
  ensure_volumes; log=$(cat "$SHIM_LOG")
  assert_contains "$log" "WHERE=worker docker volume create --driver local --opt type=nfs --opt o=addr=10.100.0.1,ro,nfsvers=4.2" opts
  assert_contains "$log" "--opt device=:$MODEL_DIR redsnow53-pack" pack
  assert_contains "$log" "--opt device=:$DRAFTER_DIR redsnow53-drafter" drafter; }

test_volume_mismatch() { start_fixture; IMAGE=img; echo ":/elsewhere addr=1.1.1.1,ro" > "$SHIM_DIR/worker.docker.volume.inspect"
  out=$(ensure_volumes 2>&1); assert_exit 1 ensure_volumes
  assert_contains "$out" "docker volume rm redsnow53-pack" names_fix; }

test_volume_read_fail_prints_export() { start_fixture; IMAGE=img
  echo ":$MODEL_DIR addr=10.100.0.1,$NFS_OPTS" > "$SHIM_DIR/worker.docker.volume.inspect"; echo 1 > "$SHIM_DIR/worker.docker.run.rc"
  out=$(ensure_volumes 2>&1); assert_exit 1 ensure_volumes
  assert_contains "$out" "$MODEL_DIR 10.100.0.2(ro,no_subtree_check,all_squash,anonuid=1000,anongid=1000)" export_line
  assert_contains "$out" "exportfs -ra" exportfs; }

test_launch_order() { start_fixture; IMAGE=img; launch; log=$(cat "$SHIM_LOG")
  w=$(grep -n "WHERE=worker docker run" <<<"$log" | head -1 | cut -d: -f1); l=$(grep -n "WHERE=local docker run" <<<"$log" | head -1 | cut -d: -f1)
  [[ -n $w && -n $l && $w -lt $l ]] || fail "rank 1 must start before rank 0 (worker line $w, local line $l)"; }

test_wait_ready_rank_exit() { start_fixture; echo 7 > "$SHIM_DIR/curl.rc"
  rm "$SHIM_DIR/local.docker.inspect.rc" "$SHIM_DIR/worker.docker.inspect.rc"
  echo true > "$SHIM_DIR/local.docker.inspect"; echo false > "$SHIM_DIR/worker.docker.inspect"
  READY_S=60; SECONDS=0; out=$(wait_ready 2>&1); rc=$?
  assert_eq 1 "$rc" fails; (( SECONDS < 10 )) || fail "took ${SECONDS}s"
  assert_contains "$out" "rank 1 exited" names_rank; assert_contains "$(cat "$SHIM_LOG")" "WHERE=worker docker logs --tail 40" logs; }

test_wait_ready_timeout() { start_fixture; echo 7 > "$SHIM_DIR/curl.rc"
  rm "$SHIM_DIR/local.docker.inspect.rc" "$SHIM_DIR/worker.docker.inspect.rc"
  echo true > "$SHIM_DIR/local.docker.inspect"; echo true > "$SHIM_DIR/worker.docker.inspect"
  READY_S=1; out=$(wait_ready 2>&1); rc=$?; assert_eq 1 "$rc" fails; assert_contains "$out" "not ready" timeout; }

test_wait_ready_ok() { start_fixture; assert_exit 0 wait_ready; }

test_smoke_ok() { start_fixture; echo '{"choices":[{"message":{"content":"OK"}}]}' > "$SHIM_DIR/curl.out"
  out=$(smoke 2>&1); assert_contains "$out" "smoke OK" ok; }

test_smoke_warns_never_fails() { start_fixture; echo '{}' > "$SHIM_DIR/curl.out"
  out=$(smoke 2>&1); assert_exit 0 smoke; assert_contains "$out" warning warns; }

test_dry_run_changes_nothing() { start_fixture; echo 1 > "$SHIM_DIR/local.docker.image.rc"; echo 1 > "$SHIM_DIR/worker.docker.volume.inspect.rc"
  out=$(DRY_RUN=1 bash docker/start.sh 2>&1); rc=$?; log=$(cat "$SHIM_LOG")
  assert_eq 0 "$rc" rc; assert_not_contains "$log" "docker run" norun; assert_not_contains "$log" "volume create" novol
  assert_not_contains "$log" "docker build" nobuild
  assert_contains "$out" "+ [spark-b] docker run" printed_r1; assert_contains "$out" "+ docker run" printed_r0; }

test_wait_ready_worker_unreachable_errexit() { start_fixture; echo 7 > "$SHIM_DIR/curl.rc"
  rm "$SHIM_DIR/local.docker.inspect.rc"; echo true > "$SHIM_DIR/local.docker.inspect"; echo 255 > "$SHIM_DIR/ssh.rc"
  out=$( set -euo pipefail; wait_ready 2>&1 ); rc=$?
  assert_eq 1 "$rc" "rs_die exit, not a silent 255"; assert_contains "$out" "cannot reach spark-b" names_worker; }

test_preflight_requires_worker() { start_fixture; WORKER=""
  out=$(preflight 2>&1); assert_exit 1 preflight; assert_contains "$out" "set WORKER" names_setting; }
