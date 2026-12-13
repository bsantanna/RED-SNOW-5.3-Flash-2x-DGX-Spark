# Assertions and shim setup for docker/tests (sourced by run.sh before each test file).
fail() { printf '    %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected [$1], got [$2]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "$3: [$2] not in output:"$'\n'"$1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "$3: [$2] unexpectedly in output:"$'\n'"$1"; }
# assert_exit <code> <cmd...>: run cmd in a subshell (rs_die exits) and compare its exit code
assert_exit() { local want=$1; shift; ( "$@" ) >/dev/null 2>&1; local rc=$?; [[ $rc == "$want" ]] || fail "exit of [$*]: expected $want, got $rc"; }
# use_shims: fake docker/ssh/curl/ss on PATH; canned answers in $SHIM_DIR, every call logged to $SHIM_LOG
use_shims() {
  SHIM_DIR=$(mktemp -d); SHIM_LOG=$SHIM_DIR/log; : > "$SHIM_LOG"
  export SHIM_DIR SHIM_LOG PATH="$TESTS_DIR/shims:$PATH"
}
