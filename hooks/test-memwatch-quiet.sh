#!/bin/bash
# A memwatch event marked quiet (events/<seq>.quiet) never wakes a waiting session and is shown in its next open turn;
# any other event wakes it at once and brings the quiet ones along. Run: hooks/test-memwatch-quiet.sh [HOOK]   (~9 s)
H=${1:-$(cd "$(dirname "$0")" && pwd)/memwatch-hook.sh}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: got '$2', want '$3'"; fail=1; fi; }
put() { [ "$4" = quiet ] && : >"$1/events/$2.quiet"; echo "$3" >"$1/events/$2.txt"; echo "$2 $(date +%s)" >"$1/latest"; }
wait_() { echo '{"session_id":"s","background_tasks":[{"id":"x"}]}' | MEMWATCH_DIR=$1 timeout 8 "$H" wait 2>&1; echo "rc=$?"; }
for d in a b; do mkdir -p "$T/$d/events" "$T/$d/seen"; echo 0 >"$T/$d/seen/s"; put "$T/$d" 1 SCHEDULED quiet; done
put "$T/b" 2 KILLED
wait_ "$T/a" >"$T/a.out" & wait_ "$T/b" >"$T/b.out" & wait
ok "a quiet event alone: still waiting" "$(tail -1 "$T/a.out")" rc=124
ok "...and not marked seen" "$(cat "$T/a/seen/s")" 0
ok "the next open turn shows it" "$(echo '{"session_id":"s","hook_event_name":"UserPromptSubmit"}' | MEMWATCH_DIR=$T/a "$H" deliver | grep -c SCHEDULED)" 1
ok "a kill wakes" "$(tail -1 "$T/b.out")" rc=2
ok "...with both texts" "$(grep -c 'SCHEDULED\|KILLED' "$T/b.out")" 2
exit $fail
