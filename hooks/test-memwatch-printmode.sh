#!/bin/bash
# The memwatch Stop waiter leaves at once in a print-mode session (claude -p / --print), which can never be woken (a
# waiter there kept finished headless diagram builders alive, 2026-12-21), and still waits in an interactive one.
# Run: hooks/test-memwatch-printmode.sh [HOOK]   (default: the repo copy; ~20 s, it times an interactive wait)
H=${1:-$(cd "$(dirname "$0")" && pwd)/memwatch-hook.sh}
# An empty state folder of its own: the real one has events this test session never saw, which the hook would deliver.
export MEMWATCH_DIR=$(mktemp -d); trap 'rm -rf "$MEMWATCH_DIR"' EXIT
in='{"session_id":"memwatch-selftest","background_tasks":[{"id":"x"}]}'; fail=0
for flag in -p --print; do
  s=$(date +%s); bash -c "exec -a claude bash -c 'echo '\''$in'\'' | timeout 20 $H wait' $flag"; t=$(( $(date +%s) - s ))
  [ $t -le 5 ] && echo "ok    print mode ($flag): left in $t s" || { echo "FAIL  print mode ($flag): waited $t s"; fail=1; }
done
bash -c "exec -a claude bash -c 'echo '\''$in'\'' | timeout 8 $H wait' x"; rc=$?
[ $rc = 124 ] && echo "ok    interactive: still waits" || { echo "FAIL  interactive: exited $rc instead of waiting"; fail=1; }
exit $fail
