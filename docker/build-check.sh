#!/usr/bin/env bash
# Sanity check of a built RED-SNOW engine image: the server runs, takes the flags start.sh passes, carries the
# recipe's labels and the pinned commit, and has the libraries the TP=2 path dlopens (libibverbs, libnccl).
#   bash docker/build-check.sh redsnow53-tf:<tag>
set -uo pipefail
IMAGE=${1:?usage: build-check.sh <image>}
TF_COMMIT=ae6404e553b3c3def6da9afea85724719af65e02

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok   %s\n' "$*"; }

docker run --rm --entrypoint tensorfold-native "$IMAGE" --version >/dev/null 2>&1 \
  || fail "tensorfold-native --version does not run in $IMAGE"
ok "tensorfold-native --version"

# The help text does not list every flag (--kv-cache is parsed but not shown), so check that the parser accepts the
# exact flags start.sh passes: with a model path that does not exist it must fail on the path, not on an argument.
probe() { docker run --rm --network none --entrypoint tensorfold-native "$IMAGE" serve /nonexistent/arg-check "$@" 2>&1; }
for args in "--kv-cache fp8 --drafter /models/drafter" "--no-drafts --api-key x"; do
  # shellcheck disable=SC2086
  out=$(probe --name n --host 0.0.0.0 --port 8888 --context 274432 --parallel 2 $args)
  grep -q "unrecognized arguments" <<<"$out" && fail "serve rejects: $(grep -o 'unrecognized arguments.*' <<<"$out")"
  grep -q "neither a directory" <<<"$out" || fail "serve did not reach the model path check: $out"
done
# and the probe itself can tell a bad flag apart
grep -q "unrecognized arguments" <<<"$(probe --bogus-flag 1)" || fail "probe cannot detect an unknown flag"
ok "serve flags"

label() { docker image inspect -f "{{index .Config.Labels \"$1\"}}" "$IMAGE" 2>/dev/null; }
[[ $(label tf.recipe) == redsnow53 ]] || fail "label tf.recipe is '$(label tf.recipe)', not redsnow53"
[[ $(label tf.commit) == "$TF_COMMIT" ]] || fail "label tf.commit is '$(label tf.commit)', not $TF_COMMIT"
ok "labels"

docker run --rm --entrypoint cat "$IMAGE" /opt/tensorfold/BUILD-INFO 2>/dev/null | grep -qx "tf_commit=$TF_COMMIT" \
  || fail "BUILD-INFO does not record tf_commit=$TF_COMMIT"
ok "BUILD-INFO"

docker run --rm --entrypoint sh "$IMAGE" -c 'ls /usr/lib/*/libibverbs.so.1 && ls /usr/lib/*/libnccl.so.2*' >/dev/null 2>&1 \
  || fail "libibverbs.so.1 or libnccl.so.2 missing"
ok "libibverbs + libnccl"
echo "PASS $IMAGE"
