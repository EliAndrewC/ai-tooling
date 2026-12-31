#!/usr/bin/env bash
# test-usage-cap.sh - the self-test of usage_cap.py (the per-goal usage cap, 2026-10-07; the per-account weekly soft
# cap, 2026-10-24: wind-down once per cap and window, re-armed by a raise, never a refusal, two accounts apart).
# Unarmed sessions see nothing; an armed one gets a note per whole point, the warning once, the cap notice once; at the
# cap new work is refused while reading, git, the stop-work step and the tool itself pass; a reset window and
# SessionEnd disarm. Run directly, or by the diagram repository's `make hooks-test`.
set -uo pipefail
TOOL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/usage_cap.py"
pass=0; fail=0
export USAGE_CAP_DIR; USAGE_CAP_DIR=$(mktemp -d); trap 'rm -rf "$USAGE_CAP_DIR"' EXIT
export CLAUDE_CODE_SESSION_ID=s1
ACCTS=$(mktemp -d); trap 'rm -rf "$USAGE_CAP_DIR" "$ACCTS"' EXIT
echo '{"oauthAccount":{"accountUuid":"u-eli","emailAddress":"eli@example.org","displayName":"Eli"}}' >"$ACCTS/eli.json"
echo '{"oauthAccount":{"accountUuid":"u-alex","emailAddress":"alex@example.org","displayName":"Alex"}}' >"$ACCTS/alex.json"
export USAGE_CAP_CLAUDE_JSON="$ACCTS/eli.json"
export USAGE_CAP_CREDENTIALS=/nonexistent  # no login token: the ~/.claude.json profile is the fallback
export USAGE_CAP_PROFILE_URL=http://127.0.0.1:9/  # never the network in the test

ok() { pass=$((pass+1)); }
bad() { fail=$((fail+1)); printf 'FAIL [%s]: %s\n' "$1" "$2"; }
check() {  # label want-regex(or "^$" for silent) output
  if grep -Eq -- "$2" <<<"$3" || { [ "$2" = '^$' ] && [ -z "$3" ]; }; then ok; else bad "$1" "$3"; fi
}
usage() {  # seven_day [resets_at] -> through the status line, as Claude Code would
  local resets=${2:-9999999999}
  printf '{"session_id":"s1","rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s},"five_hour":{"used_percentage":10}}}' \
    "$1" "$resets" | python3 "$TOOL" statusline
}
post() { printf '{"session_id":"%s","tool_name":"Read","tool_input":{}}' "${1:-s1}" | python3 "$TOOL" hook post; }
pre() {  # tool [command] [sid]
  python3 -c 'import json,sys; t,c,s=sys.argv[1:4]; print(json.dumps({"session_id":s,"tool_name":t,"tool_input":{"command":c}}))' \
    "$1" "${2:-}" "${3:-s1}" | python3 "$TOOL" hook pre
}

check "statusline prints" '^Eli 7d 60% · cap 90%$' "$(usage 60)"
check "unarmed post silent" '^$' "$(post)"
check "unarmed pre silent" '^$' "$(usage 80 >/dev/null; pre Agent)"
usage 60 >/dev/null
check "arm" '^armed: cap 75%, warn 70%' "$(python3 "$TOOL" arm 75 "test goal")"
check "statusline shows cap" 'cap 75%' "$(usage 60)"
check "no rise, no note" '^$' "$(post)"
check "fraction, no note" '^$' "$(usage 60.9 >/dev/null; post)"
check "point rise notes" 'Usage note: 7-day usage 61%' "$(usage 61.2 >/dev/null; post)"
check "once per point" '^$' "$(post)"
check "other session silent" '^$' "$(usage 64 >/dev/null; post s2)"
check "skipped points: one note" 'usage 64%' "$(post)"
check "warn" 'WARNING: past 70%' "$(usage 70.4 >/dev/null; post)"
check "warn once" '^(Usage note[^W]*)?$' "$(usage 71.1 >/dev/null; post | grep WARNING)"
check "below cap: agent allowed" '^$' "$(pre Agent)"
usage 75 >/dev/null
check "cap notice" 'USAGE CAP REACHED' "$(post)"
check "cap notice once" '^$' "$(usage 76 >/dev/null; post | grep 'CAP REACHED')"
for t in Agent Workflow Edit Write Skill SendMessage; do check "deny $t" '"permissionDecision": "deny"' "$(pre "$t")"; done
for c in "make quick" "python3 x.py" "git status && make done" "cat a > b" "echo hi > f" "find . -delete" "rm -rf x"; do
  check "deny bash: $c" '"deny"' "$(pre Bash "$c")"
done
for c in "git -C /diagram/.clones/x commit -F msg" "/diagram/.clones/x/scripts/sync-with-main.sh done" \
         "scripts/sync-with-main.sh done 2>&1" "cat log | tail -5" "sed -n 1,5p f" "python3 ~/.claude/hooks/usage_cap.py disarm" \
         "ls /tmp 2>/dev/null"; do
  check "allow bash: $c" '^$' "$(pre Bash "$c")"
done
for t in Read Grep Glob TaskStop; do check "allow $t" '^$' "$(pre "$t")"; done
for c in "make claims-checked BUNDLE=/tmp/b REPLY=/tmp/r" "make claims-triaged BUNDLE=/tmp/b REPLY=/tmp/r" "make record-checked X=1"; do
  check "allow recording: $c" '^$' "$(pre Bash "$c")"
done
filepre() {  # tool path
  python3 -c 'import json,sys; t,p=sys.argv[1:3]; print(json.dumps({"session_id":"s1","tool_name":t,"tool_input":{"file_path":p}}))' "$1" "$2" | python3 "$TOOL" hook pre
}
check "allow Write to /tmp reply" '^$' "$(filepre Write /tmp/x/reply.txt)"
check "deny Write in a repo" '"deny"' "$(filepre Write /diagram/.clones/x/a.py)"
check "deny Edit in a repo" '"deny"' "$(filepre Edit /diagram/.clones/x/a.py)"
check "deny make done" '"deny"' "$(pre Bash "make done")"
subpre() {  # tool [command] - a subagent's call: the parent's session_id plus an agent_id
  python3 -c 'import json,sys; t,c=sys.argv[1:3]; print(json.dumps({"session_id":"s1","agent_id":"a1","agent_type":"glyph-check","tool_name":t,"tool_input":{"command":c}}))' \
    "$1" "${2:-}" | python3 "$TOOL" hook pre
}
check "running subagent's Bash passes" '^$' "$(subpre Bash "make map GEN=x")"
check "running subagent's Edit passes" '^$' "$(subpre Edit)"
check "subagent dispatching an agent is refused" '"deny"' "$(subpre Agent)"
check "subagent gets no usage note" '^$' "$(usage 77 >/dev/null; printf '{"session_id":"s1","agent_id":"a1","tool_name":"Read"}' | python3 "$TOOL" hook post)"
check "other session not capped" '^$' "$(pre Agent "" s2)"
check "disarm" '^disarmed$' "$(python3 "$TOOL" disarm)"
check "disarmed: agent allowed" '^$' "$(pre Agent)"
# the window resets -> the budget goes
usage 76 1 >/dev/null; python3 "$TOOL" arm 75 g >/dev/null
check "reset window disarms" '^$' "$(pre Agent)"
check "reset window removed file" '^not armed' "$(python3 "$TOOL" status | tail -1)"
# SessionEnd
usage 76 >/dev/null; python3 "$TOOL" arm 75 g >/dev/null
echo '{"session_id":"s1"}' | python3 "$TOOL" hook end
check "session end disarms" '^$' "$(pre Agent)"
check "garbage stdin never fails" '^$' "$(echo 'not json' | python3 "$TOOL" hook pre; echo -n)"
check "no figure warns at arm" 'WARNING: no usage figure' "$(rm -f "$USAGE_CAP_DIR"/latest*.json; python3 "$TOOL" arm 75 g)"
# another account's session redraws its status line: this session keeps reading its own figure (2026-10-10, 21% vs 88%)
python3 "$TOOL" disarm >/dev/null; usage 21 >/dev/null; python3 "$TOOL" arm 90 g >/dev/null
printf '{"session_id":"otthem","rate_limits":{"seven_day":{"used_percentage":95,"resets_at":9999999999}}}' | python3 "$TOOL" statusline >/dev/null
check "own reading, not another account's" '7-day 21%' "$(python3 "$TOOL" status | head -1)"
check "another account's figure never caps" '^$' "$(pre Agent)"


# ---- the weekly soft cap (per account)
python3 "$TOOL" disarm >/dev/null
sread() {  # sid account seven_day [resets_at]
  printf '{"session_id":"%s","rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s},"five_hour":{"used_percentage":5}}}' \
    "$1" "$3" "${4:-9999999999}" | USAGE_CAP_CLAUDE_JSON="$ACCTS/$2.json" python3 "$TOOL" statusline
}
spost() { printf '{"session_id":"%s","tool_name":"Read","tool_input":{}}' "$1" | python3 "$TOOL" hook post; }
check "no account file: plain line" '^7d 50% · cap 90%$' "$(printf '{"session_id":"x","rate_limits":{"seven_day":{"used_percentage":50}}}' | USAGE_CAP_CLAUDE_JSON=/nonexistent python3 "$TOOL" statusline)"
check "alex's line names them" '^Alex 7d 40%' "$(sread jm alex 40)"
sread e1 eli 89 >/dev/null; sread e2 eli 89 >/dev/null
check "under default 90: silent" '^$' "$(spost e1)"
sread e1 eli 90 >/dev/null; sread e2 eli 90.5 >/dev/null
check "at 90: wind-down" "WEEKLY SOFT CAP REACHED on Eli's account: 7-day usage 90% >= soft cap 90%" "$(spost e1)"
check "wind-down says save, don't finish" 'Do NOT try to finish a long task.*request Eli sent himself counts.*commit the work locally.*branch' "$(spost e2)"
check "wind-down once" '^$' "$(sread e1 eli 92 >/dev/null; spost e1)"
check "alex's session unaffected by eli's cap" '^$' "$(spost jm)"
check "subagent gets no wind-down" '^$' "$(sread e3 eli 92 >/dev/null; printf '{"session_id":"e3","agent_id":"a","tool_name":"Read"}' | python3 "$TOOL" hook post)"
check "over the soft cap: agents allowed" '^$' "$(pre Agent "" e1)"
check "over the soft cap: edits allowed" '^$' "$(pre Edit "" e1)"
check "raise to 95 (this session's account)" '^Eli <eli@example.org>: soft cap 95%$' "$(CLAUDE_CODE_SESSION_ID=e1 python3 "$TOOL" cap 95)"
check "statusline shows the raised cap" 'cap 95%' "$(sread e1 eli 92)"
check "raised: silent between caps" '^$' "$(sread e1 eli 94 >/dev/null; spost e1)"
check "raised: fires again at the new cap" 'soft cap 95%' "$(sread e1 eli 95 >/dev/null; spost e1)"
check "alex's cap still the default" '^Alex.*soft cap 90%' "$(python3 "$TOOL" cap | grep Alex)"
check "cap by name" '^Alex <alex@example.org>: soft cap 50%' "$(python3 "$TOOL" cap 50 --account alex)"
check "lowered below usage: fires at once" "on Alex's account: 7-day usage 60% >= soft cap 50%" "$(sread jm alex 60 >/dev/null; spost jm)"
check "eli unaffected by alex's cap" '^$' "$(sread e4 eli 60 >/dev/null; spost e4)"
check "unknown account refused" 'no single account matches' "$(python3 "$TOOL" cap 50 --account bob 2>&1)"
python3 "$TOOL" cap 80 >/dev/null  # s1's account (eli)
# no hard stop, however far past the soft cap (Eli, 2026-12-30); it used to refuse from cap + 5
sread jm alex 99 >/dev/null
for t in Agent Workflow Edit Write Skill SendMessage; do check "far over the soft cap: $t passes" '^$' "$(pre "$t" "" jm)"; done
check "far over the soft cap: a build passes" '^$' "$(pre Bash "make done" jm)"
check "wind-down names the raise and no refusal" 'Eli lifts this by raising the cap' "$(sread n1 alex 99 >/dev/null; spost n1 | grep -viE 'refused|hard stop')"
# the per-goal cap still refuses
CLAUDE_CODE_SESSION_ID=jm python3 "$TOOL" arm 50 "a goal" >/dev/null
check "goal cap: agents refused" '"deny"' "$(pre Agent "" jm)"
check "goal cap: git push passes" '^$' "$(pre Bash "git push -u origin wip/x" jm)"
check "goal cap: reading passes" '^$' "$(pre Read "" jm)"
# Paperwork passes at a goal cap (Eli, 2026-12-30); what starts work, and what hides a command in one, does not.
for c in "make file-staged COMMITTED=1" "make -C /karo/.worktrees/coordinator -s file-staged COMMITTED=1" "make -s claim SLUG=a-b" "make task-add TITLE='a; b > c | d && e' TYPE=\\\"Rule text\\\"" "make -s designate ADD=S1" "make stop-pass RULE=unfiled WHY='the cap; waits'"; do
  check "goal cap: paperwork passes: ${c:0:40}" '^$' "$(pre Bash "$c" jm)"
done
for c in "make pool-start TASKS=S1" "make quiet-job SCRIPT=/tmp/x" "make claimed" "make task-add TITLE=x; make done" "make task-add TITLE=\$(rm x)" "make task-add TITLE=\\\"\$(rm x)\\\"" "make task-add TITLE=x > /etc/y" "gitx push" "make task-add-all"; do
  check "goal cap: work refused: ${c:0:40}" '"deny"' "$(pre Bash "$c" jm)"
done
for f in /karo/.worktrees/coordinator/specs/open/features/533-x/request.md:'^$' /karo/rust/src/specs.rs:'"deny"' /karo/specs/../rust/a.md:'"deny"'; do
  check "goal cap: a write to ${f%%:*}" "${f#*:}" "$(printf '{"session_id":"jm","tool_name":"Write","tool_input":{"file_path":"%s"}}' "${f%%:*}" | python3 "$TOOL" hook pre)"
done
check "goal cap: running subagent's edit passes" '^$' "$(printf '{"session_id":"jm","agent_id":"a","tool_name":"Edit","tool_input":{}}' | python3 "$TOOL" hook pre)"
CLAUDE_CODE_SESSION_ID=jm python3 "$TOOL" disarm >/dev/null
check "goal cap gone: agents pass" '^$' "$(pre Agent "" jm)"
# cap off (Eli, 2026-12-17): no wind-down, no `cap` segment; a number turns it back on
check "cap off" '^Eli <eli@example.org>: soft cap off$' "$(CLAUDE_CODE_SESSION_ID=e5 python3 "$TOOL" cap off)"
check "cap off: statusline has no cap segment" '^Eli 7d 99%$' "$(sread o1 eli 99)"
check "cap off: no wind-down at 99" '^$' "$(spost o1)"
check "cap off: not blocked at 104" '^$' "$(sread o1 eli 104 >/dev/null; pre Agent "" o1)"
check "cap off: listed as off" '^Eli <eli@example.org>: soft cap off' "$(python3 "$TOOL" cap | grep Eli)"
check "cap off: alex untouched" '^Alex.*soft cap [0-9]+%' "$(python3 "$TOOL" cap | grep Alex)"
check "cap off: status says off" 'soft cap off' "$(CLAUDE_CODE_SESSION_ID=o1 python3 "$TOOL" status)"
check "bad cap word refused" 'must be a number in \(0, 100\] or off' "$(python3 "$TOOL" cap banana 2>&1)"
check "a number turns it back on" 'cap 90%$' "$(python3 "$TOOL" cap 90 >/dev/null; sread o1 eli 50)"
python3 "$TOOL" cap 90 >/dev/null
# a new week: the old window's figure is stale and ignored; the next week warns again
sread w1 eli 96 1 >/dev/null
check "reset window: stale figure ignored" '^$' "$(spost w1; pre Agent "" w1)"
sread w2 eli 91 1000 >/dev/null; spost w2 >/dev/null; sread w2 eli 91 9999999999 >/dev/null
check "new window warns again" 'SOFT CAP REACHED' "$(spost w2)"
check "status shows soft cap" 'soft cap 90% \(this session was told to wind down\)' "$(CLAUDE_CODE_SESSION_ID=w2 python3 "$TOOL" status)"
echo '{"session_id":"w2"}' | python3 "$TOOL" hook end
check "session end forgets the session" '^$' "$(ls "$USAGE_CAP_DIR" | grep -- '-w2\.json')"
check "both accounts listed" 'Eli <eli@example.org>: soft cap 90%.*' "$(python3 "$TOOL" cap | grep Eli)"

# the login token decides the account, not ~/.claude.json's stale profile (2026-10-24: after /login the line still named the other account)
echo '{"claudeAiOauth":{"accessToken":"tokA","refreshToken":"refA"}}' >"$ACCTS/cred.json"
h() { printf %s "$1" | sha256sum | cut -d' ' -f1; }
printf '{"%s":{"uuid":"u-eli","email":"eli@example.org","name":"Eli"}}' "$(h refA)" >"$USAGE_CAP_DIR/tokens.json"
tok() { printf '{"session_id":"%s","rate_limits":{"seven_day":{"used_percentage":30}}}' "${1:-t1}" | USAGE_CAP_CREDENTIALS="$ACCTS/cred.json" USAGE_CAP_CLAUDE_JSON="$ACCTS/alex.json" python3 "$TOOL" statusline; }
check "token's account beats a stale profile" '^Eli ' "$(tok)"
check "refreshed access token cached too" "$(h tokA)" "$(cat "$USAGE_CAP_DIR/tokens.json")"
check "tokens are stored only as hashes" '^$' "$(grep -l 'tokA\|refA' "$USAGE_CAP_DIR"/*.json)"
echo '{"claudeAiOauth":{"accessToken":"tokB","refreshToken":"refB"}}' >"$ACCTS/cred.json"
check "unknown token, lookup fails: profile fallback" '^Alex ' "$(tok t2)"
check "a session keeps its first account though the shared login changed" '^Eli ' "$(tok)"

# the shared login is not the session's account (2026-12-20: a session still on Eli's token filed his 77%, resets
# 12-24T03:00Z, under the other account after a /login there, alternating with its 88%, 12-21T04:00Z, every 10 s)
printf '{"%s":{"uuid":"u-ev","email":"ev@example.org","name":"Ev"},"%s":{"uuid":"u-jo","email":"jo@example.org","name":"Jo"}}' \
  "$(h refE)" "$(h refJ)" >"$USAGE_CAP_DIR/tokens.json"
RE=9000000000; RJ=8000000000
login() { echo "{\"claudeAiOauth\":{\"accessToken\":\"x$1\",\"refreshToken\":\"ref$1\"}}" >"$ACCTS/cred.json"; }
lread() {  # sid seven_day resets_at -> the status line under the shared login
  printf '{"session_id":"%s","rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s}}}' "$1" "$2" "$3" \
    | USAGE_CAP_CREDENTIALS="$ACCTS/cred.json" python3 "$TOOL" statusline
}
acctfile() { python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(r["account"]["name"], r["seven_day"])' "$USAGE_CAP_DIR/account-$1.json"; }
login E; lread ev1 77 $RE >/dev/null
login J; lread jo1 88 $RJ >/dev/null
# an idle session (same old figure) names the login's account, which its next turn will bill (Eli, 2026-12-30); a turn that
# still ran on the old token brings a new figure, and the line names the old account
check "after another's /login, an idle session's line names the login's account" '^Jo 7d 88%' "$(lread ev1 77 $RE)"
check "and its cap" 'cap 35%' "$(python3 "$TOOL" cap 35 --account jo >/dev/null; lread ev1 77 $RE; python3 "$TOOL" cap 90 --account jo >/dev/null)"
check "a turn on the old token after the /login: its own account" '^Ev 7d 77%' "$(lread ev1 76 $RE >/dev/null; lread ev1 77 $RE)"
check "its reading stays in its own account's file" '^Ev 77$' "$(acctfile u-ev)"
check "the login's account file keeps its own figure" '^Jo 88$' "$(acctfile u-jo)"
check "its soft cap is its own account's" "on Ev's account" "$(CLAUDE_CODE_SESSION_ID=ev1 python3 "$TOOL" cap 50 --account ev >/dev/null; lread ev1 77 $RE >/dev/null; spost ev1)"
python3 "$TOOL" cap 90 --account ev >/dev/null
check "a session's first reading on the old token, after the login moved: its window names it" '^Ev 7d 78%' "$(lread ev2 78 $RE)"
check "a /login in the session itself: its window moves mid-week to the login's" '^Jo 7d 89%' "$(lread ev1 89 $RJ)"
login E; lread ev3 70 1 >/dev/null; lread ev4 70 1 >/dev/null; login J
check "past its weekly reset, a window the login's account does not hold keeps its own" '^Ev 7d 1%' "$(login J; lread ev3 1 $((RE + 1)))"
check "past its weekly reset, the login account's own window switches it" '^Jo 7d 90%' "$(lread ev4 90 $RJ)"

# the 5-hour window is gone (2026-11): never shown, even if Claude Code still sends it
check "no reset note (Eli, 2026-12-17)" '^$' "$(usage 60 | grep resets)"
check "no 5h segment" '^Eli 7d 60% · cap 90%$' "$(usage 60)"

# the page-session segment (2026-11-24): a queue started in this session's repository, which brief is running and
# how long since its session last wrote; nothing when no queue is live
REPO=$(mktemp -d); PROJ=$(mktemp -d); trap 'rm -rf "$USAGE_CAP_DIR" "$ACCTS" "$REPO" "$PROJ"' EXIT
mkdir -p "$REPO/.git/page-sessions" "$REPO/sub/dir"
TDIR="$PROJ/$(printf %s "$REPO" | sed 's/[^A-Za-z0-9]/-/g')"; mkdir -p "$TDIR"
pg() {  # [cwd] -> the status line for a session standing there
  printf '{"session_id":"s1","workspace":{"current_dir":"%s"},"rate_limits":{"seven_day":{"used_percentage":60}}}' "${1:-$REPO}" \
    | USAGE_CAP_PROJECTS="$PROJ" python3 "$TOOL" statusline
}
RUN="$REPO/.git/page-sessions/run-aaaa.log"
# the runner's process, as /proc shows it: a queue silent a minute with no such process is DEAD
FPROC=$(mktemp -d); trap 'rm -rf "$USAGE_CAP_DIR" "$ACCTS" "$REPO" "$PROJ" "$FPROC"' EXIT
mkdir -p "$FPROC/4242" "$FPROC/self"; printf 'l7r-gate\0page-session\0--work\0%s\0name\0[]\0[]\0%s\0' "$REPO" "$RUN" >"$FPROC/4242/cmdline"
export USAGE_CAP_PROC="$FPROC"
check "no queue: no pages segment" 'cap 90%$' "$(pg)"
printf 'started sidA s1-write.md\nended sidA rc=0\nALL DONE\n' >"$RUN"
check "an ended queue: no pages segment" 'cap 90%$' "$(pg)"
printf 'started sidA s1-write.md\n' >"$RUN"; : >"$TDIR/sidA.jsonl"
check "a running session: one researcher" '1 researcher$' "$(pg)"
check "seen from a directory below the root" '1 researcher$' "$(pg "$REPO/sub/dir")"
check "seen from inside .git" '1 researcher$' "$(pg "$REPO/.git/page-sessions")"
RUN2="$REPO/.git/page-sessions/run-bbbb.log"; printf 'started sidC s1-write.md\n' >"$RUN2"; : >"$TDIR/sidC.jsonl"
check "two queues running: a count, never a brief (2026-12-13)" '· 2 researchers$' "$(pg)"
rm "$RUN2" "$TDIR/sidC.jsonl"
check "another repository sees nothing" 'cap 90%$' "$(pg "$PROJ")"
printf 'started sidA s1-write.md\nended sidA rc=0\ncontinued sidA -> sidB\nstarted sidB continue.md\n' >"$RUN"; : >"$TDIR/sidB.jsonl"
check "a continuation is the same researcher" '1 researcher$' "$(pg)"
touch -d '9 minutes ago' "$RUN" "$TDIR/sidB.jsonl"
check "no write for minutes: no notice (Eli, 2026-12-22)" 'cap 90% · 1 researcher$' "$(pg)"
rm "$FPROC/4242/cmdline"
check "silent with its runner gone: DEAD" '1 researcher · DEAD 9m \(its runner is gone' "$(pg)"
check "an unreadable /proc never calls a queue dead" 'cap 90% · 1 researcher$' "$(USAGE_CAP_PROC=/nonexistent pg)"
printf 'l7r-gate\0page-session\0--work\0%s\0name\0[]\0[]\0%s\0' "$REPO" "$RUN" >"$FPROC/4242/cmdline"
mkdir -p "$TDIR/sidB/subagents"; : >"$TDIR/sidB/subagents/agent-1.jsonl"
check "a subagent's write counts as activity" '1 researcher$' "$(pg)"
rm -r "$TDIR/sidB"; printf 'started sidA s1-write.md\nended sidA rc=0\n' >"$RUN"
check "between two sessions" '1 researcher$' "$(pg)"
touch -d '13 hours ago' "$RUN" "$TDIR/sidA.jsonl"
check "a dead runner's log is forgotten" 'cap 90%$' "$(pg)"
printf 'started sidA s1-write.md\nSTOPPED s2-write.md: over the cap\n' >"$RUN"
check "a stopped queue: no pages segment" 'cap 90%$' "$(pg)"
# WHY (2026-12-07): page sessions moved to a worktree (`--work <repo>/.worktrees/pages`), whose transcripts sit under that
# directory's project folder, not the repository root's - the segment read only the run log's mtime and showed a working
# session QUIET 29m. The transcript folder comes from the runner's --work directory.
WORK="$REPO/.worktrees/pages"; WDIR="$PROJ/$(printf %s "$WORK" | sed 's/[^A-Za-z0-9]/-/g')"; mkdir -p "$WORK" "$WDIR"
printf 'l7r-gate\0page-session\0--work\0%s\0name\0[]\0[]\0%s\0' "$WORK" "$RUN" >"$FPROC/4242/cmdline"
printf 'started sidW s1-write.md\n' >"$RUN"; touch -d '20 minutes ago' "$RUN"; : >"$WDIR/sidW.jsonl"
check "a session in a worktree: its transcript there counts" '1 researcher$' "$(pg)"
mkdir -p "$WDIR/sidW/subagents"; touch -d '20 minutes ago' "$WDIR/sidW.jsonl"; : >"$WDIR/sidW/subagents/agent-1.jsonl"
check "a session in a worktree: its subagent's write counts" '1 researcher$' "$(pg)"
rm -r "$WDIR/sidW"
check "a session in a worktree, quiet: the count alone" 'cap 90% · 1 researcher$' "$(pg)"

# WHY (2026-12-24): research also runs as a plain `claude -p` in a page tree, with no queue: 8 ran and the line said 3.
proc() { mkdir -p "$FPROC/$1" "$2"; ln -sfn "$2" "$FPROC/$1/cwd"; printf "$3" >"$FPROC/$1/cmdline"; }  # pid, directory, argv
proc 5001 "$REPO/.worktrees/pages" '/x/bin/claude\0-p\0do it\0'
check "the queue's own session is not counted twice" 'cap 90% · 1 researcher$' "$(pg)"
proc 5002 "$REPO/.worktrees/pages7/specs" 'claude\0-p\0do it\0'; proc 5003 "$REPO/.worktrees/pages7" 'claude\0-p\0more\0'
check "a session with no queue counts, its tree once" '· 2 researchers$' "$(pg)"
proc 5004 "$REPO/.worktrees/b1" 'claude\0-p\0build\0'; proc 5005 "$REPO/.worktrees/pages8" 'bash\0-c\0claude -p x\0'; proc 5006 "$REPO/.worktrees/pages9" 'claude\0--resume\0x\0'
check "a builder, a shell and an open window are no researchers" '· 2 researchers$' "$(pg)"
mv "$RUN" "$RUN.off"
check "no queue at all: the sessions alone" 'cap 90% · 1 researcher$' "$(rm -r "$FPROC/5001"; pg)"
mv "$RUN.off" "$RUN"; rm -r "$FPROC"/500[2-6]

# With the project's builders segment, the researchers join its count (2026-12-22); a warning keeps a part of its own
mkdir -p "$REPO/scripts"; export USAGE_CAP_SEGMENT_CACHE="$REPO/cache"
bseg() { printf '#!/bin/sh\necho "%s"\n' "$1" >"$REPO/scripts/statusline-segment"; chmod +x "$REPO/scripts/statusline-segment"; }
FRONT='^Eli 7d 60% · cap 90% · '
bseg '8 + 1doc / 8 builders · lane idle'
check "quiet beside a builders count: folded, no notice" "${FRONT}8 \\+ 1doc \\+ 1res / 8 builders · lane idle\$" "$(pg)"
mv "$FPROC/4242/cmdline" "$FPROC/saved"
check "dead beside a builders count: folded, the warning kept" "${FRONT}researcher DEAD 20m \\(its runner is gone.* · 8 \\+ 1doc \\+ 1res / 8 builders" "$(pg)"
mv "$FPROC/saved" "$FPROC/4242/cmdline"
bseg "8 / 8 builders · $(printf 'x%.0s' $(seq 1 110))"
mv "$FPROC/4242/cmdline" "$FPROC/saved"
check "past the width the warning stays with the segment" '^researcher DEAD 20m \(its runner is gone.* · 8 \+ 1res / 8 builders · x+$' "$(pg)"
mv "$FPROC/saved" "$FPROC/4242/cmdline"
: >"$WDIR/sidW.jsonl"
check "past the width, no warning: the segment alone" '^8 \+ 1res / 8 builders · x+$' "$(pg)"
bseg '8 + 1doc / 8 builders · lane idle'
check "a researcher joins the builders count" "${FRONT}8 \\+ 1doc \\+ 1res / 8 builders · lane idle\$" "$(pg)"
printf 'started sidC s1-write.md\n' >"$RUN2"; : >"$TDIR/sidC.jsonl"
check "several researchers join it" "${FRONT}8 \\+ 1doc \\+ 2res / 8 builders · lane idle\$" "$(pg)"
rm "$RUN2" "$TDIR/sidC.jsonl"
bseg '2 + 1LR / 3 builders, 5 queued'
check "a capital suffix folds too" "${FRONT}2 \\+ 1LR \\+ 1res / 3 builders, 5 queued\$" "$(pg)"
bseg 'lane idle'
check "a segment with no builders count: the researcher stands alone" "${FRONT}1 researcher · lane idle\$" "$(pg)"
# WHY (2026-12-26): a page session on documentation (its task says `research: rendering`) showed as `1res` with research off
BRIEF="$REPO/.git/l7r-lane/research/pages.md"; mkdir -p "${BRIEF%/*}" "$REPO/specs/open/standalone-tasks" "$REPO/specs/closed/features/521-x/archive/tasks-done"
echo 'sidW /diagram/.git/l7r-lane/research/pages.md' >"$REPO/.git/page-sessions/index.txt"
work() { printf 'Where the last line opens `YOUR WORK:`\nYOUR WORK: %s\n' "$1" >"$BRIEF"; }
task() { printf -- '---\nid: S14\n%s\n---\nresearch: physical\n' "$1" >"$REPO/specs/open/standalone-tasks/S14.md"; }
bseg '8 + 1doc / 8 builders · lane idle'; work 'item 2, the task standalone S14, in pages'; task 'research: rendering'
check "a documentation task joins the doc count" "${FRONT}8 \\+ 2doc / 8 builders · lane idle\$" "$(pg)"
printf 'started sidC s1-write.md\n' >"$RUN2"; : >"$TDIR/sidC.jsonl"
check "beside a researcher: each its own count" "${FRONT}8 \\+ 2doc \\+ 1res / 8 builders" "$(pg)"
rm "$RUN2" "$TDIR/sidC.jsonl"
bseg '8 / 8 builders'; check "no doc count yet: one is added" "${FRONT}8 \\+ 1doc / 8 builders\$" "$(pg)"
bseg 'lane idle'; check "no builders count: said alone" "${FRONT}1 doc session · lane idle\$" "$(pg)"
bseg '8 / 8 builders'
for t in 'research: physical' 'research: sources' 'kind: docs/map' 'research: rendering or physical'; do
  task "$t"; check "a task with '$t' stays a researcher" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
done
task 'research: rendering'; work 'item 1, the finished work in pages that staging lacks'
check "a brief naming no task: a researcher" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
work 'item 2, the task standalone S99, in pages'
check "a task with no file: a researcher" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
work 'item 2, the task 521 T13, in pages'
printf -- '- [ ] T1 one\n  research: rendering\n- [ ] T13 two\n  research: physical\n- [ ] T14 three\n  research: rendering\n' >"$REPO/specs/closed/features/521-x/tasks.md"
check "a feature's research task, its neighbours not read" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
printf -- '- [ ] T1 one\n' >"$REPO/specs/closed/features/521-x/tasks.md"
printf -- '- [x] T13 two (research: rendering)\n' >"$REPO/specs/closed/features/521-x/archive/tasks-done/001.md"
check "a feature's documentation task, archived" "${FRONT}8 \\+ 1doc / 8 builders\$" "$(pg)"
mkdir -p "$REPO/specs/open/features/521-x/tasks"
printf -- '---\nid: F521.T13\nresearch: physical\n---\n' >"$REPO/specs/open/features/521-x/tasks/F521.T13.md"
check "a feature's task with a file of its own: that decides" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
sed -i 's/physical/rendering/' "$REPO/specs/open/features/521-x/tasks/F521.T13.md"; rm "$REPO/specs/closed/features/521-x/archive/tasks-done/001.md"
check "...and as documentation" "${FRONT}8 \\+ 1doc / 8 builders\$" "$(pg)"
rm "$REPO/.git/page-sessions/index.txt"
check "no index: a researcher" "${FRONT}8 \\+ 1res / 8 builders\$" "$(pg)"
rm "$RUN"; bseg '8 / 8 builders'
check "no researcher: the builders count untouched" "${FRONT}8 / 8 builders\$" "$(pg)"
unset USAGE_CAP_SEGMENT_CACHE

# A project's status segment (2026-12-05): the nearest executable scripts/statusline-segment above the session's
# directory adds its first line and drops the reset note; absent, failing or slow (past 0.5 s): no segment, the note kept.
SEG=$(mktemp -d); mkdir -p "$SEG/repo/scripts" "$SEG/repo/sub" "$SEG/plain"
export USAGE_CAP_SEGMENT_CACHE="$SEG/cache"
seg() {  # dir -> the status line run from it
  printf '{"session_id":"s9","rate_limits":{"seven_day":{"used_percentage":60,"resets_at":9999999999}},"workspace":{"current_dir":"%s"}}' "$1" \
    | python3 "$TOOL" statusline
}
printf '#!/bin/sh\necho "b 2 · tier idle"\necho second\n' >"$SEG/repo/scripts/statusline-segment"; chmod +x "$SEG/repo/scripts/statusline-segment"
check "segment appended, reset note dropped" '^Eli 7d 60% · cap [0-9]+% · b 2 · tier idle$' "$(seg "$SEG/repo/sub")"
check "no segment outside the project" '^Eli 7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/plain")"
printf '#!/bin/sh\nexit 3\n' >"$SEG/repo/scripts/statusline-segment"
check "a failing redraw keeps the last good segment (2026-12-06: it flickered)" '· b 2 · tier idle$' "$(seg "$SEG/repo")"
check "the failure is logged with its cause" 'exit 3' "$(cat "$SEG/cache/failures.log")"
rm -rf "$SEG/cache"
check "a failing segment shows nothing" '7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/repo")"
printf '#!/bin/sh\nsleep 2\necho late\n' >"$SEG/repo/scripts/statusline-segment"
check "a slow segment is skipped" '7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/repo")"
check "a slow segment's failure is logged as a timeout" 'timeout 0.5s' "$(cat "$SEG/cache/failures.log")"
OLD="$SEG/cache/$(printf '%s' "${SEG#/}/repo" | tr / _)"; mkdir -p "$SEG/cache"; printf 'b 2 · old' >"$OLD"; touch -d '2 minutes ago' "$OLD"
check "a last good segment past 60 s is not shown" '7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/repo")"
LONG="$(printf 'x%.0s' $(seq 1 120))"
printf '#!/bin/sh\necho "%s"\n' "$LONG" >"$SEG/repo/scripts/statusline-segment"; chmod +x "$SEG/repo/scripts/statusline-segment"
check "past the width the front parts go, the segment kept" "^${LONG}\$" "$(seg "$SEG/repo")"
printf '#!/bin/sh\necho "b 2 · tier idle"\n' >"$SEG/repo/scripts/statusline-segment"
check "within the width the front parts stay" '^Eli 7d 60% · cap [0-9]+% · b 2 · tier idle$' "$(seg "$SEG/repo")"
# a kept line is read here, the script started beside it and not waited for (S2031): a shell slower than the limit leaves no gap
mkdir -p "$SEG/repo/.git/karo-lane"; KEPT="$SEG/repo/.git/karo-lane/segment.txt"; rm -rf "$SEG/cache"
printf '#!/bin/sh\necho ran >>"%s/ran"\nsleep 1\necho late\n' "$SEG" >"$SEG/repo/scripts/statusline-segment"
printf 'kept line\n%s\n' "$(date +%s)" >"$KEPT"
check "a fresh kept line is shown" '· kept line$' "$(seg "$SEG/repo")"
sleep 0.3; check "a fresh kept line starts nothing" '^$' "$(cat "$SEG/ran" 2>/dev/null)"
printf 'kept line\n%s\n' "$(($(date +%s) - 30))" >"$KEPT"
check "a kept line 30 s old is shown though the script is slow" '· kept line$' "$(seg "$SEG/repo")"
sleep 0.3; check "a kept line 30 s old starts the script" '^ran$' "$(cat "$SEG/ran" 2>/dev/null)"
check "a kept line logs no timeout" '^$' "$(cat "$SEG/cache/failures.log" 2>/dev/null)"
mkdir -p "$SEG/tree/scripts"; cp "$SEG/repo/scripts/statusline-segment" "$SEG/tree/scripts/"
printf 'gitdir: %s/repo/.git/worktrees/t\n' "$SEG" >"$SEG/tree/.git"
check "a worktree reads the common directory's line" '· kept line$' "$(seg "$SEG/tree")"
printf 'old line\n%s\n' "$(($(date +%s) - 300))" >"$KEPT"
check "a kept line past 120 s is not shown" '7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/repo")"
rm -rf "$SEG/repo/.git"
chmod -x "$SEG/repo/scripts/statusline-segment"
check "a segment not executable is ignored" '^Eli 7d [0-9]+% · cap [0-9]+%$' "$(seg "$SEG/repo")"
rm -rf "$SEG"
check "no ctx segment" '^Eli 7d 60% · cap [0-9]+%$' "$(printf '{"session_id":"s9","rate_limits":{"seven_day":{"used_percentage":60,"resets_at":9999999999}},"context_window":{"used_percentage":54}}' | python3 "$TOOL" statusline)"

# Every tab shows the account's newest figure (Eli, 2026-12-23), though idle ones keep being redrawn with their own old one.
OLD_DIR=$USAGE_CAP_DIR; USAGE_CAP_DIR=$(mktemp -d)
nw() {  # session figure [resets_at] [login] -> its status line
  printf '{"session_id":"%s","rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s}}}' "$1" "$2" "${3:-9999999999}" \
    | USAGE_CAP_CLAUDE_JSON="$ACCTS/${4:-eli}.json" python3 "$TOOL" statusline
}
fresh() { printf '{"session_id":"%s"}' "$1" | python3 "$TOOL" statusline; }
check "no figure anywhere: ?" '^Eli 7d \?' "$(fresh n0)"
nw idle 54 >/dev/null; nw busy 54 >/dev/null
check "a busy tab's new figure" '^Eli 7d 55%' "$(nw busy 55)"
check "an idle tab shows it at its next redraw" '^Eli 7d 55%' "$(nw idle 54)"
check "and its redraws don't bring the old one back" '^Eli 7d 55%' "$(nw idle 54 >/dev/null; nw busy 55)"
check "nor in \`cap\`" '7-day 55%' "$(python3 "$TOOL" cap)"
check "a tab with no turn yet shows it too" '^Eli 7d 55%' "$(fresh n1)"
check "a lower figure that is newer counts" '^Eli 7d 40%' "$(nw busy 40 >/dev/null; nw idle 54)"
check "the caps keep the session's own reading" '"seven_day": 54' "$(cat "$USAGE_CAP_DIR/latest-idle.json")"
check "another window's figure isn't borrowed" '^Eli 7d 21%' "$(nw busy 41 >/dev/null; printf '{"seven_day": 21, "seven_day_resets_at": 9999990000, "seen_at": 5, "account": {"uuid": "u-eli", "email": "e", "name": "Eli"}}' >"$USAGE_CAP_DIR/latest-odd.json"; nw odd 21 9999990000)"
check "the other account keeps its own" '^Alex 7d 12%' "$(nw alex1 12 9999999000 alex)"
check "after a weekly reset an idle tab follows" '^Eli 7d 3%' "$(nw stale 88 1000 >/dev/null; nw busy 3 9999999999 >/dev/null; nw stale 88 1000)"
rm -rf "$USAGE_CAP_DIR"; USAGE_CAP_DIR=$OLD_DIR

printf 'usage-cap self-test: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
