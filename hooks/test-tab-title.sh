#!/usr/bin/env bash
# Tests for tab-title.sh's stalled-background-shell detection (2026-11-24).
# Run: bash ~/ai-tooling/hooks/test-tab-title.sh   (exit 0 = all green; takes about 35 s)
#
# Every case starts REAL processes writing to a task output file laid out as Claude Code does
# (<scratchpad_dir>/../tasks/<id>.output on fd 1 and 2) and drives the real hook with a Stop payload
# of the real shape. The stall limit is cut to 2 s through TAB_TITLE_STALL_SECS.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HOOK="$HERE/tab-title.sh"
T=$(mktemp -d)
PIDS=()
trap 'kill -- "${PIDS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
export TMPDIR="$T" TAB_TITLE_STALL_SECS=2 TAB_TITLE_STALL_CHECK_SECS=1 TAB_TITLE_SESSIONS_DIR="$T/sessions" TAB_TITLE_CONFIG="$T/no-config.json"
RUN="$T/tab-title-$(id -u)"
mkdir -p "$RUN" "$T/proj/scratchpad" "$T/proj/tasks" "$T/sessions"
PASS=0; FAIL=0
ok() { echo "  ok      $1"; PASS=$((PASS+1)); }
no() { echo "  FAIL    $1 ${2:-}"; FAIL=$((FAIL+1)); }

task() {  # task <id> <bash code> -> starts it as a background shell task
  setsid bash -c "$2" </dev/null >"$T/proj/tasks/$1.output" 2>&1 &
  PIDS+=("-$!")
}
payload() {  # payload <session> <background_tasks json> [session_crons json]
  printf '{"session_id":"s","scratchpad_dir":"%s","background_tasks":%s,"session_crons":%s}' \
    "$T/proj/scratchpad" "$2" "${3:-[]}" > "$RUN/$1.stop.json"
}
shell() { printf '{"id":"%s","type":"shell","status":"running"}' "$1"; }
verdict() {  # verdict <session> -> "stalled" | "working", after sampling across the limit
  bash "$HOOK" __stalled "$1"; sleep 1; bash "$HOOK" __stalled "$1"; sleep 1.5
  if bash "$HOOK" __stalled "$1"; then echo stalled; else echo working; fi
}
expect() {  # expect <want> <session> <label>
  local got; got=$(verdict "$2")
  if [ "$got" = "$1" ]; then ok "$3"; else no "$3" "(got $got, want $1)"; fi
}

task hung 'sleep infinity'
task hungpipe 'sleep infinity | cat | head'
task busy 'while :; do :; done'
task chatty 'while sleep 0.3; do echo line; done'
task poll 'until [ -e /nonexistent ]; do sleep 0.3; done'
sleep 0.5

payload 1 "[$(shell hung)]"
bash "$HOOK" __stalled 1 && no "first sample is never stalled" || ok "first sample is never stalled"
expect stalled 1 "a shell that sleeps forever is stalled after the limit"
payload 2 "[$(shell hungpipe)]";                 expect stalled 2 "a silent pipeline is stalled"
payload 3 "[$(shell busy)]";                     expect working 3 "a shell burning CPU is working"
payload 4 "[$(shell chatty)]";                   expect working 4 "a shell writing output is working"
payload 5 "[$(shell poll)]";                     expect working 5 "a polling loop (new processes) is working"
payload 6 "[$(shell hung),$(shell busy)]";       expect working 6 "one working shell keeps the hourglass"
payload 7 "[$(shell hung),{\"id\":\"a1\",\"type\":\"subagent\",\"status\":\"running\"}]"
expect working 7 "a subagent beside a hung shell keeps the hourglass"
payload 8 "[$(shell hung)]" '[{"id":"c","recurring":false}]'
expect working 8 "a one-shot cron keeps the hourglass"
payload 9 "[$(shell gone)]";                     expect working 9 "a shell with no visible process keeps the hourglass"
payload 10 "[]";                                 expect working 10 "no background tasks: nothing to judge"

# A standing wake-up (make lane-wait, 2026-11-29) is not work: it never holds the hourglass.
lw() { printf '{"id":"%s","type":"shell","status":"running","command":"%s"}' "$1" "$2"; }
LANE="make -C /diagram/.clones/diagram-backlog lane-wait 2>&1 | cut -c1-900"
payload 11 "[$(shell hung),$(lw lane "$LANE")]"; expect stalled 11 "a hung shell beside lane-wait is judged alone"

# The watcher: the hourglass turns to IDLE on the tab, and comes back when the shell works again.
sleep 600 & TAB=$!; PIDS+=("$TAB")
printf '{"pid":%s,"sessionId":"s","name":"My tab"}' "$TAB" > "$T/sessions/$TAB.json"
task wakes 'trap "while :; do :; done" USR1; while :; do sleep infinity & wait $!; done'
WAKES=$!
sleep 0.3
payload 20 "[$(shell wakes)]"; printf '⏳' > "$RUN/20.icon"; : > "$T/tty"
setsid bash "$HOOK" __watch "$TAB" "$T/tty" 20 </dev/null >/dev/null 2>&1 & PIDS+=("-$!")
sleep 6
case "$(cat "$T/tty")" in *"✳ My tab"*) ok "watcher shows IDLE for a stalled shell" ;; *) no "watcher shows IDLE for a stalled shell" "(tty: $(cat -v "$T/tty"))" ;; esac
kill -USR1 "$WAKES"
sleep 3
case "$(cat "$T/tty")" in *"⏳ My tab"*) ok "watcher restores the hourglass when the shell works again" ;; *) no "watcher restores the hourglass when the shell works again" "(tty: $(cat -v "$T/tty"))" ;; esac

# The hook end to end, on a session whose terminal is a real pty (its output lands in $T/pty).
script -qfc 'exec sleep 600' /dev/null </dev/null >"$T/pty" 2>&1 & SCRIPT=$!; PIDS+=("$SCRIPT")
sleep 0.5
SESS=$(pgrep -P "$SCRIPT" | head -1); PIDS+=("$SESS")
printf '{"pid":%s,"sessionId":"e2e","name":"E2E"}' "$SESS" > "$T/sessions/$SESS.json"
bash -c 'exec -a "old __watch" sleep 600' & OLD=$!; PIDS+=("$OLD")
echo "$OLD" > "$RUN/$SESS.watch"  # the file an older tab-title.sh wrote: a pid, no version
stop() {
  printf '{"session_id":"e2e","hook_event_name":"Stop","scratchpad_dir":"%s","background_tasks":[%s],"session_crons":[]}' \
    "$T/proj/scratchpad" "$(shell hung)" | bash "$HOOK" stop
}
titles() { grep -ao '[^;]* E2E' "$T/pty" | tr '\n' ' '; }
out=$(stop 2>&1)
[ -z "$out" ] && ok "hook prints nothing" || no "hook prints nothing" "($out)"
sleep 0.3
[ "$(titles)" = "⏳ E2E " ] && ok "Stop with a background shell shows the hourglass" || no "Stop with a background shell shows the hourglass" "($(titles))"
read -r W V < "$RUN/$SESS.watch"; PIDS+=("$W")
if ! kill -0 "$OLD" 2>/dev/null && [ "$V" = "$(sed -n "s/^WATCH_VERSION=//p" "$HOOK")" ] && kill -0 "$W" 2>/dev/null; then ok "an old-version watcher is replaced"; else no "an old-version watcher is replaced" "(watch file: $W $V)"; fi
sleep 5
[ "$(titles)" = "⏳ E2E ✳ E2E " ] && ok "the hook's watcher turns it to IDLE once stalled" || no "the hook's watcher turns it to IDLE once stalled" "($(titles))"
stop; sleep 0.3
[ "$(titles)" = "⏳ E2E ✳ E2E ✳ E2E " ] && ok "a later Stop with the same hung shell stays IDLE" || no "a later Stop with the same hung shell stays IDLE" "($(titles))"
read -r W2 _ < "$RUN/$SESS.watch"
[ "$W2" = "$W" ] && ok "a current watcher is kept" || no "a current watcher is kept"

classify() {  # classify <background_tasks json> [session_crons json] -> the icon the real hook titles the E2E tab with
  printf '{"session_id":"e2e","hook_event_name":"Stop","scratchpad_dir":"%s","background_tasks":%s,"session_crons":%s}' \
    "$T/proj/scratchpad" "$1" "${2:-[]}" | bash "$HOOK" stop
  sleep 0.3; titles | awk '{print $(NF-1)}'
}
# PLANNED (2026-12-21): a cron alone is "(✳)", one-shot or recurring; beside work, the hourglass; ignore_crons = nothing.
[ "$(classify "[]" '[{"id":"c","recurring":false}]')" = "(✳)" ] && ok "a one-shot cron alone is PLANNED" || no "a one-shot cron alone is PLANNED" "($(titles))"
[ "$(classify "[$(lw w1 "$LANE")]" '[{"id":"c","recurring":false}]')" = "(✳)" ] && ok "a one-shot cron beside an ignored wait is PLANNED" || no "a one-shot cron beside an ignored wait is PLANNED"
[ "$(classify "[$(lw w2 "cargo build")]" '[{"id":"c","recurring":false}]')" = ⏳ ] && ok "a one-shot cron beside work keeps the hourglass" || no "a one-shot cron beside work keeps the hourglass"
[ "$(classify "[]" '[{"id":"c","recurring":true,"prompt":"20-minute health check"}]')" = "(✳)" ] && ok "a recurring cron alone is PLANNED (Eli 2026-12-21)" || no "a recurring cron alone is PLANNED (Eli 2026-12-21)" "($(titles))"
cat > "$T/ignore-cron.json" <<'JSON'
{"ignore_crons": [{"pattern": "^always-on sweep", "why": "test"}]}
JSON
[ "$(TAB_TITLE_CONFIG="$T/ignore-cron.json" classify "[]" '[{"id":"c","recurring":true,"prompt":"always-on sweep, hourly"}]')" = ✳ ] && ok "a cron on ignore_crons alone is IDLE" || no "a cron on ignore_crons alone is IDLE" "($(titles))"
[ "$(TAB_TITLE_CONFIG="$T/ignore-cron.json" classify "[]" '[{"id":"c","recurring":true,"prompt":"always-on sweep"},{"id":"d","recurring":false,"prompt":"review at 4"}]')" = "(✳)" ] && ok "another cron beside an ignored one is PLANNED" || no "another cron beside an ignored one is PLANNED"
# A compaction fires SessionStart (source compact) while the tab waits: the last Stop's icon stays (2026-12-21,
# A shell that only waits (waiting_background_shells, 2026-12-22) counts like a cron.
echo '{"waiting_background_shells": [{"pattern": "# tab: waiting", "why": "test"}]}' > "$T/waiting.json"
W='until [ -e /x ]; do sleep 30; done # tab: waiting'
[ "$(TAB_TITLE_CONFIG="$T/waiting.json" classify "[$(lw w1 "$W")]")" = "(✳)" ] && ok "a marked waiting shell alone is PLANNED" || no "a marked waiting shell alone is PLANNED" "($(titles))"
[ "$(TAB_TITLE_CONFIG="$T/waiting.json" classify "[$(lw w1 "$W"),$(lw w2 "make build")]")" = ⏳ ] && ok "a waiting shell beside work is BACKGROUND" || no "a waiting shell beside work is BACKGROUND" "($(titles))"
[ "$(classify "[$(lw w1 "$W")]")" = ⏳ ] && ok "without the config entry it is BACKGROUND" || no "without the config entry it is BACKGROUND" "($(titles))"

# an idle compaction turned "(✳) Host" into "✳ Host").
idle_after() {  # idle_after <source> -> the icon after a Stop with one cron, then SessionStart with that source
  classify "[]" '[{"id":"c","recurring":false}]' >/dev/null
  printf '{"session_id":"e2e","hook_event_name":"SessionStart","source":"%s"}' "$1" | bash "$HOOK" idle
  sleep 0.3; titles | awk '{print $(NF-1)}'
}
[ "$(idle_after compact)" = "(✳)" ] && ok "a compaction keeps PLANNED" || no "a compaction keeps PLANNED" "($(titles))"
[ "$(idle_after startup)" = ✳ ] && ok "a fresh start is IDLE" || no "a fresh start is IDLE" "($(titles))"
classify "[$(lw w2 "cargo build")]" >/dev/null
printf '{"session_id":"e2e","hook_event_name":"SessionStart","source":"compact"}' | bash "$HOOK" idle; sleep 0.3
[ "$(titles | awk '{print $(NF-1)}')" = ⏳ ] && ok "a compaction keeps BACKGROUND" || no "a compaction keeps BACKGROUND" "($(titles))"
classify "[]" >/dev/null
printf '{"session_id":"e2e","hook_event_name":"SessionStart","source":"compact"}' | bash "$HOOK" idle; sleep 0.3
[ "$(titles | awk '{print $(NF-1)}')" = ✳ ] && ok "a compaction after a plain Stop is IDLE" || no "a compaction after a plain Stop is IDLE" "($(titles))"
# A subagent's permission prompt in bypass mode is refused by prompt-timeout.py, not answered by Eli (2026-12-25).
ask_after_idle() {  # ask_after_idle <more payload json> -> the icon after a plain Stop, then a permission prompt
  classify "[]" >/dev/null
  printf '{"session_id":"e2e","hook_event_name":"PermissionRequest","tool_name":"Bash"%s}' "$1" | bash "$HOOK" ask
  sleep 0.3; titles | awk '{print $(NF-1)}'
}
[ "$(ask_after_idle ',"permission_mode":"bypassPermissions","agent_id":"a1"')" = ✳ ] && ok "a subagent's prompt in bypass mode keeps the icon" || no "a subagent's prompt in bypass mode keeps the icon" "($(titles))"
[ "$(ask_after_idle ',"permission_mode":"bypassPermissions"')" = ❯ ] && ok "the main thread's prompt in bypass mode is ASK" || no "the main thread's prompt in bypass mode is ASK" "($(titles))"
[ "$(ask_after_idle ',"permission_mode":"default","agent_id":"a1"')" = ❯ ] && ok "a subagent's prompt outside bypass mode is ASK" || no "a subagent's prompt outside bypass mode is ASK" "($(titles))"
[ "$(classify "[$(lw w1 "$LANE")]")" = ✳ ] && ok "make lane-wait alone is IDLE" || no "make lane-wait alone is IDLE"
[ "$(classify "[$(lw w1 "scripts/gates/l7r-gate.sh lane wait")]")" = ✳ ] && ok "l7r-gate lane wait alone is IDLE" || no "l7r-gate lane wait alone is IDLE"
[ "$(classify "[$(lw w1 "karo-gate lane wait")]")" = ✳ ] && ok "karo-gate lane wait alone is IDLE" || no "karo-gate lane wait alone is IDLE"
[ "$(classify "[$(lw w1 "$LANE"),$(lw w2 "cargo build")]")" = ⏳ ] && ok "other work beside lane-wait keeps the hourglass" || no "other work beside lane-wait keeps the hourglass"
[ "$(classify "[$(lw w1 "bash lane-wait.sh")]")" = ⏳ ] && ok "a script named lane-wait.sh still counts" || no "a script named lane-wait.sh still counts"
# The ignore list in tab-title.json (2026-12-17), re-read each time; no file or a malformed one = the default
cat > "$T/ignore.json" <<'JSON'
{"ignore_background_shells": [{"pattern": "(^|[^[:alnum:]_-])alert-wait([^[:alnum:]_.-]|$)", "why": "test"}]}
JSON
echo '{not json' > "$T/bad.json"
[ "$(TAB_TITLE_CONFIG="$T/ignore.json" classify "[$(lw w1 "alert-wait")]")" = ✳ ] && ok "a shell on the config list alone is IDLE" || no "a shell on the config list alone is IDLE"
[ "$(TAB_TITLE_CONFIG="$T/ignore.json" classify "[$(lw w1 "$LANE")]")" = ⏳ ] && ok "the config list replaces the default (lane-wait not on it counts)" || no "the config list replaces the default (lane-wait not on it counts)"
[ "$(TAB_TITLE_CONFIG="$T/ignore.json" classify "[$(lw w1 "bash alert-wait.sh")]")" = ⏳ ] && ok "a near-miss name on the list still counts" || no "a near-miss name on the list still counts"
[ "$(TAB_TITLE_CONFIG="$T/bad.json" classify "[$(lw w1 "$LANE")]")" = ✳ ] && ok "a malformed config falls back to the default" || no "a malformed config falls back to the default"
[ "$(TAB_TITLE_IGNORE_BG= classify "[$(lw w1 "$LANE")]")" = ⏳ ] && ok "an empty TAB_TITLE_IGNORE_BG counts every shell" || no "an empty TAB_TITLE_IGNORE_BG counts every shell"
# A headless `claude -p` (entrypoint sdk-cli) started from a tab inherits its terminal: it never titles it (2026-12-05,
# the lane runner's tier-cycle wrote "coordinator-fa" over the coordinator's tab).
printf '{"pid":%s,"sessionId":"sdk","name":"coordinator-fa","entrypoint":"sdk-cli"}' "$SESS" > "$T/sessions/sdk-$SESS.json"
before=$(titles)
printf '{"session_id":"sdk","hook_event_name":"Stop","scratchpad_dir":"%s","background_tasks":[],"session_crons":[]}' \
  "$T/proj/scratchpad" | bash "$HOOK" stop
printf '{"session_id":"sdk"}' | bash "$HOOK" busy
sleep 0.3
if ! grep -aq 'coordinator-fa' "$T/pty" && [ "$(titles)" = "$before" ]; then ok "a headless sdk-cli session never titles the tab"; else no "a headless sdk-cli session never titles the tab" "($(grep -ao '[^;]*coordinator-fa' "$T/pty"))"; fi
rm -f "$T/sessions/sdk-$SESS.json"
# A background job reattached with `claude attach` titles the attached pane, also when the tab it was parked from is gone
# (2026-12-23: a container restart). A made-up claude process and tmux; the dry run says which tty it would title.
mkdir -p "$T/bin"; printf '#!/bin/sh\n[ "$4" = %%77 ] && echo /dev/pts/77\nexit 0\n' > "$T/bin/tmux"; chmod +x "$T/bin/tmux"
printf '{"pid":%s,"sessionId":"bgj","jobId":"jobtt77","name":"bgname77"}' "$TAB" > "$T/sessions/bgj.json"
bgtab() { printf '{"session_id":"bgj"}' | PATH="$T/bin:$PATH" TAB_TITLE_DRYRUN=1 bash "$HOOK" busy; }
[ "$(bgtab)" = "<no tab>" ] && ok "a background job shown in no tab has no tab" || no "a background job shown in no tab has no tab" "($(bgtab))"
for how in jobtt77 bgname77; do
  TMUX_PANE=%77 bash -c 'sleep 60; :' claude attach "$how" & AT=$!; PIDS+=("$AT"); sleep 0.3
  [ "$(bgtab | cut -f3,4)" = "$(printf '/dev/pts/77\tbgname77')" ] && ok "attached by $how, parking tab gone: the attached pane" || no "attached by $how, parking tab gone: the attached pane" "($(bgtab))"
  pkill -P "$AT" 2>/dev/null; kill "$AT" 2>/dev/null; wait "$AT" 2>/dev/null
done
# A bare `claude agents` tab shows the job without naming it (2026-12-24: it kept a respawn message as its title)
TMUX_PANE=%77 bash -c 'sleep 60; :' claude agents & AT=$!; PIDS+=("$AT"); sleep 0.3
[ "$(bgtab | cut -f3,4)" = "$(printf '/dev/pts/77\tbgname77')" ] && ok "a claude agents tab, the only job" || no "a claude agents tab, the only job" "($(bgtab))"
printf '{"pid":%s,"sessionId":"bgk","jobId":"jobtt78","name":"other78"}' "$TAB" > "$T/sessions/bgk.json"
[ "$(bgtab | cut -f4)" = bgname77 ] && ok "a claude agents tab, the other job blank" || no "a claude agents tab, the other job blank" "($(bgtab))"
printf '{"pid":%s,"sessionId":"bgk","jobId":"jobtt78","name":"other78","promptedAt":5}' "$TAB" > "$T/sessions/bgk.json"
[ "$(bgtab)" = "<no tab>" ] && ok "a claude agents tab, two jobs: no guess" || no "a claude agents tab, two jobs: no guess" "($(bgtab))"
rm -f "$T/sessions/bgk.json"; pkill -P "$AT" 2>/dev/null; kill "$AT" 2>/dev/null; wait "$AT" 2>/dev/null
rm -f "$T/sessions/bgj.json"
echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
