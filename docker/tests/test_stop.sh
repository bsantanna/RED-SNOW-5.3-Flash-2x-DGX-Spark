# docker/stop.sh: stop both ranks, archive logs, leave foreign containers alone, --purge.

stop_fixture() {
  use_shims; LOG_DIR=$(mktemp -d); export LOG_DIR WORKER=spark-b
  echo redsnow53 > "$SHIM_DIR/local.docker.inspect"; echo redsnow53 > "$SHIM_DIR/worker.docker.inspect"
  echo "rank log line" > "$SHIM_DIR/local.docker.logs"; echo "rank log line" > "$SHIM_DIR/worker.docker.logs"
}

test_stop_both_ours() { stop_fixture; bash docker/stop.sh 2>/dev/null; rc=$?; log=$(cat "$SHIM_LOG")
  assert_eq 0 "$rc" rc
  assert_contains "$log" "WHERE=local docker stop -t 60 redsnow53-tf" stop_r0
  assert_contains "$log" "WHERE=worker docker stop -t 60 redsnow53-tf" stop_r1
  assert_contains "$log" "WHERE=local docker rm redsnow53-tf" rm_r0
  assert_contains "$log" "WHERE=worker docker rm redsnow53-tf" rm_r1
  r0=$(ls "$LOG_DIR"/*-rank0.log.gz) && r1=$(ls "$LOG_DIR"/*-rank1.log.gz) || fail "logs not archived"
  assert_eq "rank log line" "$(zcat "$r1")" worker_log_content
  l0=$(grep -n "WHERE=local docker stop" <<<"$log" | cut -d: -f1); l1=$(grep -n "WHERE=worker docker stop" <<<"$log" | cut -d: -f1)
  (( l0 < l1 )) || fail "rank 0 must stop first"; }

test_stop_foreign_untouched() { stop_fixture; echo glm53-spark > "$SHIM_DIR/local.docker.inspect"
  out=$(bash docker/stop.sh 2>&1); log=$(cat "$SHIM_LOG")
  assert_not_contains "$log" "WHERE=local docker stop" untouched; assert_not_contains "$log" "WHERE=local docker rm" not_removed
  assert_contains "$out" "left alone" warns; assert_contains "$log" "WHERE=worker docker rm redsnow53-tf" worker_still_stopped; }

test_stop_idempotent() { stop_fixture; echo 1 > "$SHIM_DIR/local.docker.inspect.rc"; echo 1 > "$SHIM_DIR/worker.docker.inspect.rc"
  out=$(bash docker/stop.sh 2>&1); rc=$?
  assert_eq 0 "$rc" rc; assert_contains "$out" "nothing to stop" msg; assert_not_contains "$(cat "$SHIM_LOG")" "docker stop" nostop; }

test_stop_kills_when_stop_fails() { stop_fixture; echo 1 > "$SHIM_DIR/local.docker.stop.rc"
  bash docker/stop.sh >/dev/null 2>&1; assert_contains "$(cat "$SHIM_LOG")" "WHERE=local docker kill redsnow53-tf" kill; }

test_rotate_logs() { stop_fixture; RS_NO_MAIN=1 source docker/stop.sh
  for i in $(seq 12); do touch -d "-$i min" "$LOG_DIR/202612$(printf %02d "$i")-000000-rank0.log.gz"; done
  touch "$LOG_DIR/20261201-000000-rank1.log.gz"
  LOG_KEEP=10 rotate_logs 0
  assert_eq 10 "$(ls "$LOG_DIR"/*-rank0.log.gz | wc -l)" keep
  [[ -e $LOG_DIR/20261201-000000-rank0.log.gz && ! -e $LOG_DIR/20261212-000000-rank0.log.gz ]] || fail "kept the wrong files"
  assert_eq 1 "$(ls "$LOG_DIR"/*-rank1.log.gz | wc -l)" other_rank_untouched; }

test_purge() { stop_fixture; echo img1 > "$SHIM_DIR/local.docker.images"; echo img2 > "$SHIM_DIR/worker.docker.images"
  bash docker/stop.sh --purge >/dev/null 2>&1; log=$(cat "$SHIM_LOG")
  assert_contains "$log" "WHERE=worker docker volume rm redsnow53-pack redsnow53-drafter" vols
  assert_contains "$log" "docker images -q --filter label=tf.recipe=redsnow53" filter
  assert_contains "$log" "WHERE=local docker rmi img1" rmi_local; assert_contains "$log" "WHERE=worker docker rmi img2" rmi_worker; }

test_stop_dry_run() { stop_fixture; echo img1 > "$SHIM_DIR/local.docker.images"
  out=$(DRY_RUN=1 bash docker/stop.sh --purge 2>&1); log=$(cat "$SHIM_LOG")
  assert_not_contains "$log" "docker rm " norm; assert_not_contains "$log" "docker stop" nostop; assert_not_contains "$log" "volume rm" novol
  assert_not_contains "$log" "docker rmi" normi
  assert_contains "$out" "+ docker stop -t 60 redsnow53-tf" printed; assert_contains "$out" "+ [spark-b] docker volume rm" printed_vol
  assert_eq "" "$(ls "$LOG_DIR")" no_logs_written; }

test_stop_worker_unreachable() { stop_fixture; echo 255 > "$SHIM_DIR/ssh.rc"
  out=$(bash docker/stop.sh 2>&1); rc=$?
  assert_eq 1 "$rc" fails; assert_contains "$out" "cannot reach spark-b" names_worker
  assert_contains "$out" "rank 1 may still be running" warns; assert_not_contains "$out" "nothing to stop" no_false_success
  assert_contains "$(cat "$SHIM_LOG")" "WHERE=local docker stop -t 60 redsnow53-tf" rank0_still_stopped; }

test_stop_requires_worker() { stop_fixture; export WORKER=""
  out=$(bash docker/stop.sh 2>&1); rc=$?; assert_eq 1 "$rc" fails; assert_contains "$out" "set WORKER" names_setting; }
