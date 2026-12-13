#!/usr/bin/env bash
# Run docker/tests: every test_* function of every test_*.sh (or the files named), each in its own subshell.
#   bash docker/tests/run.sh [test_config.sh ...]
TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); export TESTS_DIR
cd "$TESTS_DIR/../.." || exit 2
files=("$@"); (( ${#files[@]} )) || files=("$TESTS_DIR"/test_*.sh)
pass=0 failed=0
for f in "${files[@]}"; do
  [[ -f $f ]] || f=$TESTS_DIR/$f
  for t in $(bash -c "source '$f' 2>/dev/null; declare -F" | awk '$3 ~ /^test_/ {print $3}'); do
    if ( source "$TESTS_DIR/lib.sh"; source "$f"; "$t" ) 2> >(sed 's/^/  /' >&2); then
      printf 'PASS %s %s\n' "${f##*/}" "$t"; pass=$((pass + 1))
    else
      printf 'FAIL %s %s\n' "${f##*/}" "$t"; failed=$((failed + 1))
    fi
  done
done
wait
printf '%d passed, %d failed\n' "$pass" "$failed"
(( failed == 0 ))
