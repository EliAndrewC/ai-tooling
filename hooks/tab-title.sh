#!/usr/bin/env bash
# tab-title.sh - the terminal tab's title shows which of THREE states a Claude Code
# session is in (GM 2026-09-26), in place of Claude Code's own title, which shows the
# same asterisk whether it is waiting for you or waiting on background work.
#
#   IDLE   - done; waiting for you
#   ASK    - stopped mid-task on a question (AskUserQuestion) or a permission prompt;
#            needs your answer to go on (added 2026-10-01: the tab kept showing BUSY)
#   BUSY   - working in the foreground right now
#   BACKGROUND - the turn ended, but background work (a shell, a subagent, a
#            monitor, a workflow) will bring it back
#   PLANNED - "(✳) name": waiting for you, with only a scheduled job pending (Eli 2026-12-21:
#            a reminder hours away made an idle tab look busy under the hourglass). One-shot or
#            recurring alike; an always-on recurring job goes in the config's ignore_crons.
#
# Wired in ~/.claude/settings.json (with CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 so
# Claude Code does not overwrite it):
#   SessionStart      -> tab-title.sh idle   (after a compaction: keeps PLANNED/BACKGROUND)
#   UserPromptSubmit  -> tab-title.sh busy
#   PreToolUse        -> tab-title.sh busy   (also covers a background task waking
#                                             the session, which is not a prompt; an
#                                             AskUserQuestion call shows ASK instead)
#   PermissionRequest -> tab-title.sh ask    (a permission dialog is showing; not a
#                                             subagent's in bypass mode)
#   PostToolUse       -> tab-title.sh busy   (the question was answered / the permission
#                                             granted, so back to BUSY)
#   Stop              -> tab-title.sh stop   (reads the hook's JSON: non-empty
#                                             background_tasks -> BACKGROUND; else a
#                                             cron -> PLANNED; otherwise IDLE. Recurring
#                                             crons count too (Eli 2026-12-21, replacing
#                                             the 2026-10-01 rule) unless ignore_crons
#                                             matches their prompt)
#
# WHICH TAB (rewritten 2026-09-26 after two failures in one evening). A session is found by the
# session_id in the hook's own input, looked up in Claude Code's session registry
# (~/.claude/sessions/<pid>.json) - NEVER by walking up the process tree. Claude Code can hand a
# session's conversation to a background session (`kind: "bg"`) hosted by a daemon (`claude daemon
# run --origin transient`) that another session happened to spawn; every such background session's
# hooks then run under that daemon, so the process tree leads to the SPAWNING session's tab. Measured:
# the first version stopped at the daemon (whose output is /dev/null) and the "Diagram buildings" tab
# froze; the ancestor-walk fix then walked past it and wrote the "Diagram research" session's icons -
# and its Stop payload - onto the "Diagram buildings" tab. So:
#   - the registry entry with this session_id is the session;
#   - if it names a tmux pane, that pane is the tab;
#   - if it is a background job (`jobId`, no pane), the tab is the interactive session whose
#     `parkedJobId` is that job - the tab the user parked it from - and the title uses THAT tab's
#     name (the background copy is auto-named "<name> (2)" when the name is taken);
#   - a tab showing the job through `claude attach <job id or name>` comes before the tab it was parked from;
#   - failing both, a tab running `claude agents` (it shows jobs too, and names none) when this is the only live background job ever prompted;
#   - a background job no tab has parked or shows has no tab, and nothing is written.
# The title escape is written to the pane's own terminal (tmux's #{pane_tty}); tmux's set-titles
# passes it on to the tab. Outside tmux, a session's own terminal (/proc/<pid>/fd/1) is used.
#
# /rename fires no hook, so the first call in a session also starts ONE watcher per tab (setsid,
# detached from the hook's pipes, gone when the tab's session ends) that re-titles within a second of
# the tab's registry name changing, keeping the current icon. $RUN_DIR/<tab pid>.watch holds its pid
# and WATCH_VERSION.
#
# The last Stop payload is kept per session at $RUN_DIR/<session pid>.stop.json (overwritten each
# turn): when a tab shows the hourglass and you think it should not, it says which background task or
# cron Claude Code reported.
# A ScheduleWakeup left pending as a "fallback" was the usual culprit (2026-09-26 diagram, 2026-10-27
# character-sheet); wakeup-guard.py now refuses one outside a live /loop and blocks a turn from ending
# while one is pending, so a stray hourglass should no longer come from that.
#
# A STALLED BACKGROUND SHELL IS NOT WORK (2026-11-24). A background shell that hangs stays "running"
# in every later Stop payload, and nothing in the payload says it is hung: a `grep -r /` blocked
# reading /dev/snd/timer kept one tab on the hourglass for 15 hours. So while the icon is BACKGROUND
# the watcher measures, every $TAB_TITLE_STALL_CHECK_SECS (60), the processes of each background
# shell (found by the task's output file, <scratchpad_dir>/../tasks/<id>.output, on their fd 1 or 2,
# plus all descendants). When, for $TAB_TITLE_STALL_SECS (1800) on end, the set of processes is the
# same, they have read and written no bytes, the output file has not changed and they used under 1%
# of a core (a hung ugrep still polls select()), the tab shows IDLE. It goes back to the hourglass if
# any of that moves. Only when EVERY background task is such a shell and no cron is pending:
# subagents, monitors and workflows are never judged, and a shell whose processes can't be found
# keeps the hourglass. Known false positive: one silent wait longer than the limit (`sleep 3600`, a
# quiet `tail -f`) shows IDLE until it ends; a polling loop does not (its process set changes).
# A STANDING WAKE-UP IS NOT WORK EITHER (2026-11-29). The diagram coordinator keeps `make lane-wait`
# running in the background for good: it blocks until the landing lane owes a line, and is restarted
# each time it returns. With it, every Stop showed the hourglass although the session was waiting on
# the lane like it waits on you, and the stall check can't help (it polls). A background shell whose
# command matches the IGNORE LIST is left out of every judgment: alone it shows IDLE; beside other work,
# only that work counts. The list (Eli, 2026-12-17) is ~/.claude/tab-title.json ($TAB_TITLE_CONFIG):
# {"ignore_background_shells": [{"pattern": "<extended regex on the shell's command>", "why": "..."}],
#  "ignore_crons": [{"pattern": "<extended regex on the cron's prompt>", "why": "..."}]}, re-read at every
# judgment, so a new entry needs no restart (the containers share it through the ~/.claude mount). No file, or a
# malformed one: lane-wait and `karo-gate lane wait` (l7r-gate until 2026-12-29). $TAB_TITLE_IGNORE_BG, when set, replaces the list (empty = count
# every shell; the tests use it).
# A SHELL THAT ONLY WAITS IS PLANNED (Eli, 2026-12-22): one whose command matches the config's "waiting_background_shells"
# (same entries; suggested: the marker comment `# tab: waiting`) counts like a pending cron: "(✳) name", or the hourglass beside real work.
# `tab-title.sh __stalled <session pid>` runs one measurement (exit 0 = stalled); the samples are in
# $RUN_DIR/<session pid>.stall. Tests: test-tab-title.sh.
# Never fails a hook: every path exits 0 and prints nothing.

ICON_IDLE="✳"
ICON_BUSY="◐"
ICON_ASK="❯"
ICON_BACKGROUND="⏳"
ICON_PLANNED="(✳)"

SESSIONS_DIR="${TAB_TITLE_SESSIONS_DIR:-$HOME/.claude/sessions}"
RUN_DIR="${TMPDIR:-/tmp}/tab-title-$(id -u)"

set_title() {  # set_title <tty> <icon> <name>
  printf '\033]0;%s %s\007' "$2" "$3" > "$1" 2>/dev/null
}

registry_name() {  # registry_name <pid> -> the tab's name in the registry, else its folder
  local n
  n=$(grep -o '"name":"[^"]*"' "$SESSIONS_DIR/$1.json" 2>/dev/null | head -1 | cut -d'"' -f4)
  [ -n "$n" ] || n=$(basename "$(readlink "/proc/$1/cwd" 2>/dev/null || echo "$PWD")")
  printf '%s' "$n"
}

# Bump when the watcher's code changes: a hook call replaces a running watcher of another version
# (watchers live as long as their tab, which can be weeks).
WATCH_VERSION=6
STALL_SECS="${TAB_TITLE_STALL_SECS:-1800}"
STALL_CHECK_SECS="${TAB_TITLE_STALL_CHECK_SECS:-60}"
export TAB_TITLE_CONFIG="${TAB_TITLE_CONFIG:-$HOME/.claude/tab-title.json}"

stalled() {  # stalled <session pid>: takes one sample; exit 0 when every background task is a stalled shell
  python3 - "$RUN_DIR/$1.stop.json" "$RUN_DIR/$1.stall" "$STALL_SECS" 2>/dev/null <<'PY'
import json, os, subprocess, sys, time
stop_path, state_path, limit = sys.argv[1], sys.argv[2], float(sys.argv[3])
NO = 1  # not stalled, or can't tell: the hourglass stays
DEFAULT_IGNORE = r"(^|[^[:alnum:]_-])lane-wait([^[:alnum:]_.-]|$)|(l7r|karo)-gate(\.sh)? lane wait"
def ignore_pattern():  # $TAB_TITLE_IGNORE_BG if set, else the config (re-read every time), else the default
    pat = os.environ.get("TAB_TITLE_IGNORE_BG")
    if pat is not None:
        return pat
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or ""))["ignore_background_shells"]
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: the default, never a crash
        return DEFAULT_IGNORE
    return "|".join("(" + x + ")" for x in pats)
def ignored(t):  # a standing wake-up shell (the ignore list): not work
    pat = ignore_pattern()
    if not pat or not isinstance(t, dict) or t.get("type") != "shell":
        return False
    return subprocess.run(["grep", "-qE", "--", pat], input=str(t.get("command") or ""), text=True).returncode == 0
def waiting(t):  # a shell that only waits (waiting_background_shells in the config): planned, like a cron
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or "")).get("waiting_background_shells") or []
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: none
        return False
    if not pats or not isinstance(t, dict) or t.get("type") != "shell":
        return False
    return subprocess.run(["grep", "-qE", "--", "|".join("(" + x + ")" for x in pats)], input=str(t.get("command") or ""), text=True).returncode == 0
try:
    d = json.load(open(stop_path))
except Exception:
    sys.exit(NO)
bg = [t for t in (d.get("background_tasks") or []) if not ignored(t)]
waits = [t for t in bg if waiting(t)]
bg = [t for t in bg if t not in waits]
def cron_ignored(c):  # an always-on recurring job (ignore_crons in the config, matched on its prompt): not planned work
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or "")).get("ignore_crons") or []
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: no cron is ignored
        return False
    if not pats or not isinstance(c, dict):
        return False
    return subprocess.run(["grep", "-qE", "--", "|".join("(" + x + ")" for x in pats)], input=str(c.get("prompt") or ""), text=True).returncode == 0
crons = [c for c in (d.get("session_crons") or []) if not cron_ignored(c)]
if crons or waits or not bg:
    sys.exit(NO)
if any(not isinstance(t, dict) or t.get("type") != "shell" or not t.get("id") for t in bg):
    sys.exit(NO)
scratch = (d.get("scratchpad_dir") or "").rstrip("/")
if not scratch:
    sys.exit(NO)
tasks = os.path.join(os.path.dirname(scratch), "tasks")
outs = sorted(os.path.join(tasks, str(t["id"]) + ".output") for t in bg)

ppid, ticks, roots = {}, {}, {o: set() for o in outs}
for name in os.listdir("/proc"):
    if not name.isdigit():
        continue
    pid = int(name)
    try:
        f = open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()
        ppid[pid], ticks[pid] = int(f[1]), int(f[11]) + int(f[12])  # ppid, utime + stime
    except Exception:
        continue
    for fd in (1, 2):
        try:
            target = os.readlink("/proc/%d/fd/%d" % (pid, fd))
        except OSError:
            continue
        if target in roots:
            roots[target].add(pid)
if not all(roots.values()):
    sys.exit(NO)  # a task with no process we can see: finished, or laid out in a way we do not know
tree = set().union(*roots.values())
grew = True
while grew:
    more = {p for p, pp in ppid.items() if pp in tree and p not in tree}
    grew = bool(more)
    tree |= more
io = 0
for pid in tree:
    try:
        for line in open("/proc/%d/io" % pid):
            if line.startswith(("rchar:", "wchar:")):
                io += int(line.split()[1])
    except Exception:
        sys.exit(NO)  # another user's process (sudo ...): can't measure it
try:
    out = [[os.stat(o).st_mtime_ns, os.stat(o).st_size] for o in outs]
except OSError:
    sys.exit(NO)
now = time.time()
cur = {"t": now, "pids": sorted(tree), "io": io, "cpu": sum(ticks[p] for p in tree), "out": out, "since": now}
try:
    prev = json.load(open(state_path))
    quiet = (prev["pids"] == cur["pids"] and prev["io"] == io and prev["out"] == out
             and cur["cpu"] - prev["cpu"] <= 1 + 0.01 * os.sysconf("SC_CLK_TCK") * (now - prev["t"]))
    if quiet:
        cur["since"] = prev["since"]
except Exception:
    pass
try:
    tmp = "%s.%d" % (state_path, os.getpid())
    json.dump(cur, open(tmp, "w"))
    os.replace(tmp, state_path)
except Exception:
    sys.exit(NO)
sys.exit(0 if now - cur["since"] >= limit else NO)
PY
}

if [ "${1:-}" = __stalled ]; then stalled "${2:-}"; exit $?; fi

if [ "${1:-}" = __watch ]; then  # the watcher: __watch <tab pid> <tty> <session pid>
  tab=$2 tty=$3 me=$4 last=$(registry_name "$2") n=0 over="" lastover=""
  while kill -0 "$tab" 2>/dev/null; do
    sleep 1
    n=$((n + 1))
    name=$(registry_name "$tab")
    icon=$(cat "$RUN_DIR/$me.icon" 2>/dev/null || echo "$ICON_IDLE")
    if [ "$icon" = "$ICON_BACKGROUND" ]; then
      if [ $((n % STALL_CHECK_SECS)) -eq 0 ]; then
        if stalled "$me"; then over=1; else over=""; fi
      fi
    else
      over=""
    fi
    if [ "$name" != "$last" ] || [ "$over" != "$lastover" ]; then
      last=$name lastover=$over
      [ -n "$over" ] && icon=$ICON_IDLE
      set_title "$tty" "$icon" "$name"
    fi
  done
  rm -f "${RUN_DIR:?}/${tab:?}.watch"
  exit 0
fi

state="${1:-}"
case "$state" in idle|busy|ask|stop) ;; *) exit 0 ;; esac
input="$(cat 2>/dev/null)"

# A SUBAGENT'S PROMPT IN BYPASS MODE IS NOT FOR YOU (Eli, 2026-12-25): it shows in no tab, and prompt-timeout.py refuses it after 2 minutes;
# meanwhile the idle diagram tab said ASK. The icon stays as it is. The main thread's prompts, and any prompt outside bypass mode, still show ASK.
if [ "$state" = ask ] && printf '%s' "$input" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    sys.exit(0 if isinstance(d.get("agent_id"), str) and d["agent_id"] and d.get("permission_mode") == "bypassPermissions" else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null; then exit 0; fi

# -> "<session pid>\t<tab pid>\t<tty>\t<tab name>", or nothing when this session has no tab to title.
target=$(printf '%s' "$input" | python3 -c '
import json, os, subprocess, sys
sd = sys.argv[1]
try:
    sid = json.loads(sys.stdin.read() or "{}").get("session_id") or ""
except Exception:
    sid = ""
if not sid:
    sys.exit(0)
regs = []
for f in os.listdir(sd):
    if not f.endswith(".json"):
        continue
    try:
        d = json.load(open(os.path.join(sd, f)))
        os.kill(int(d["pid"]), 0)  # a live session only - stale files of dead pids stay behind
    except Exception:
        continue
    regs.append(d)
me = next((d for d in regs if d.get("sessionId") == sid), None)
if me is None:
    sys.exit(0)
if str(me.get("entrypoint") or "").startswith("sdk"):
    # A headless `claude -p` (entrypoint sdk-cli; the diagram lane runner tier-cycle and repairs) has no tab of its own.
    # Started from a tab shell, it inherits that tab TMUX_PANE, registers the pane as its own, and used to write its
    # derived name ("coordinator-fa") over the tab title (GM, 2026-12-05). It never titles anything.
    sys.exit(0)
tab = me
if not me.get("tmux") and me.get("jobId"):
    tab = next((d for d in regs if d.get("parkedJobId") == me["jobId"]), None)  # None: gone (a container restart), or never parked
tty = ""
pane = ""
agents = ""
def same_ns(base):  # the host sees the containers processes too, and their panes are not its panes
    try:
        return os.readlink(base + "/ns/pid") == os.readlink("/proc/self/ns/pid")
    except OSError:
        return True  # unreadable: so is its environment, and the caller skips it
if me.get("jobId"):
    # A bare `claude agents` tab shows a job without naming it. After a respawn it kept the client message "cc-detach-msg;ERESPAWNING: worker
    # stalled, restarting" as its title (GM, 2026-12-24). Used last, and only when no other live background job could be the one shown
    # (a job never prompted is a blank one the view opened: 6247cd99, the same day).
    only = not any(d.get("jobId") and d["jobId"] != me["jobId"] and d.get("promptedAt") for d in regs)
    # `claude attach <job>` in another tmux pane shows the job there, and that attach client has no registry entry of
    # its own: title ITS pane, not the pane the job was parked from (GM, 2026-12-20: the reattached diagram tab kept the bash title
    # "agent:/diagram" while the titles went to the old pane).
    for p in os.listdir(os.environ.get("TAB_TITLE_PROC", "/proc")):
        try:
            base = os.path.join(os.environ.get("TAB_TITLE_PROC", "/proc"), p)
            argv = open(base + "/cmdline", "rb").read().split(b"\0")
            argv = [x.decode(errors="replace") for x in argv if x]
            view = only and argv[-1:] == ["agents"] and os.path.basename((argv[-2:-1] or [""])[0]) == "claude" and same_ns(base)
            if not view and ("attach" not in argv or argv[argv.index("attach") + 1:argv.index("attach") + 2] not in ([me["jobId"]], [me.get("name")])):
                continue
            env = dict(x.split("=", 1) for x in open(base + "/environ", "rb").read().decode(errors="replace").split("\0") if "=" in x)
            if view:
                agents = agents or env.get("TMUX_PANE") or ""
            elif env.get("TMUX_PANE"):
                pane = env["TMUX_PANE"]
                break
        except (OSError, ValueError, IndexError):
            continue
if tab is None:
    # Looked at only after the attach search (2026-12-23: a container restart took the parking tab with it, and the reattached
    # tab kept the bash title because the hook gave up here first).
    pane = pane or agents
    if not pane:
        sys.exit(0)  # a background job shown in no tab: nothing to title
    tab = me
if not pane and tab.get("tmux"):
    pane = tab["tmux"].rsplit(".", 1)[-1]
if pane:
    tty = subprocess.run(["tmux", "display", "-p", "-t", pane, "#{pane_tty}"], capture_output=True, text=True).stdout.strip()
elif tab is me:
    try:
        t = os.readlink("/proc/%s/fd/1" % me["pid"])
    except OSError:
        t = ""
    if t.startswith(("/dev/pts/", "/dev/tty")):
        tty = t
if not tty:
    sys.exit(0)
name = tab.get("name") or os.path.basename(tab.get("cwd") or "")
print("%s\t%s\t%s\t%s" % (me["pid"], tab["pid"], tty, name))
' "$SESSIONS_DIR" 2>/dev/null)
[ -n "${TAB_TITLE_DRYRUN:-}" ] && { printf "%s\n" "${target:-<no tab>}"; exit 0; }  # testing: say which tab, write nothing
[ -n "$target" ] || exit 0
IFS=$'\t' read -r me tab tty name <<< "$target"
[ -n "$tty" ] || exit 0

case "$state" in
  idle)
    icon=$ICON_IDLE
    # A compaction fires SessionStart too, often while the session waits (idle compaction, 2026-12-21:
    # it turned a "(✳) Host" into "✳ Host" an hour after the Stop). Compacting changes no background
    # task or cron, so the icon the last Stop chose stays.
    if printf '%s' "$input" | grep -qE '"source"[[:space:]]*:[[:space:]]*"compact"'; then
      prev=$(cat "$RUN_DIR/$me.icon" 2>/dev/null)
      case "$prev" in "$ICON_PLANNED"|"$ICON_BACKGROUND") icon=$prev ;; esac
    fi ;;
  busy)
    if printf '%s' "$input" | grep -qE '"tool_name"[[:space:]]*:[[:space:]]*"AskUserQuestion"' \
       && printf '%s' "$input" | grep -qE '"hook_event_name"[[:space:]]*:[[:space:]]*"PreToolUse"'; then
      icon=$ICON_ASK  # the question is on screen until its PostToolUse
    else
      icon=$ICON_BUSY
    fi ;;
  ask) icon=$ICON_ASK ;;
  stop)
    # Non-empty background_tasks = BACKGROUND. A cron alone (one-shot or recurring) = PLANNED
    # (2026-12-21): it will bring the session back, but nothing runs now. The 2026-10-01 rule (a
    # recurring cron alone shows IDLE) is gone at Eli's word: a temporary timer is planned work too.
    # An always-on recurring job is listed in the config's ignore_crons and counts as nothing.
    # A standing wake-up shell (the ignore list, e.g. make lane-wait) does not count.
    printf '%s' "$input" | python3 -c '
import json, os, subprocess, sys
DEFAULT_IGNORE = r"(^|[^[:alnum:]_-])lane-wait([^[:alnum:]_.-]|$)|(l7r|karo)-gate(\.sh)? lane wait"
def ignore_pattern():  # $TAB_TITLE_IGNORE_BG if set, else the config (re-read every time), else the default
    pat = os.environ.get("TAB_TITLE_IGNORE_BG")
    if pat is not None:
        return pat
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or ""))["ignore_background_shells"]
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: the default, never a crash
        return DEFAULT_IGNORE
    return "|".join("(" + x + ")" for x in pats)
def ignored(t):  # a standing wake-up shell (the ignore list): not work
    pat = ignore_pattern()
    if not pat or not isinstance(t, dict) or t.get("type") != "shell":
        return False
    return subprocess.run(["grep", "-qE", "--", pat], input=str(t.get("command") or ""), text=True).returncode == 0
def waiting(t):  # a shell that only waits (waiting_background_shells in the config): planned, like a cron
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or "")).get("waiting_background_shells") or []
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: none
        return False
    if not pats or not isinstance(t, dict) or t.get("type") != "shell":
        return False
    return subprocess.run(["grep", "-qE", "--", "|".join("(" + x + ")" for x in pats)], input=str(t.get("command") or ""), text=True).returncode == 0
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
bg = [t for t in (d.get("background_tasks") or []) if not ignored(t)]
waits = [t for t in bg if waiting(t)]
bg = [t for t in bg if t not in waits]
def cron_ignored(c):  # an always-on recurring job (ignore_crons in the config, matched on its prompt): not planned work
    try:
        entries = json.load(open(os.environ.get("TAB_TITLE_CONFIG") or "")).get("ignore_crons") or []
        pats = [e["pattern"] for e in entries if isinstance(e, dict) and isinstance(e.get("pattern"), str) and e["pattern"]]
    except Exception:  # missing, unreadable or malformed: no cron is ignored
        return False
    if not pats or not isinstance(c, dict):
        return False
    return subprocess.run(["grep", "-qE", "--", "|".join("(" + x + ")" for x in pats)], input=str(c.get("prompt") or ""), text=True).returncode == 0
crons = [c for c in (d.get("session_crons") or []) if not cron_ignored(c)]
sys.exit(0 if bg else 2 if crons or waits else 1)' 2>/dev/null
    case $? in 0) icon=$ICON_BACKGROUND ;; 2) icon=$ICON_PLANNED ;; *) icon=$ICON_IDLE ;; esac ;;
esac

mkdir -p "$RUN_DIR" 2>/dev/null
printf '%s' "$icon" > "$RUN_DIR/$me.icon" 2>/dev/null
[ "$state" = stop ] && printf '%s' "$input" > "$RUN_DIR/$me.stop.json" 2>/dev/null
shown=$icon
# The same hung shell is in every later Stop payload: don't flash the hourglass until the next check.
[ "$icon" = "$ICON_BACKGROUND" ] && stalled "$me" && shown=$ICON_IDLE
set_title "$tty" "$shown" "$name"

# One rename watcher per tab, started by whichever hook call comes first.
# (Not `kill -0 0`: signal 0 to pid 0 is the caller's own process group and succeeds.)
watcher="" wver=""
{ read -r watcher wver < "$RUN_DIR/$tab.watch"; } 2>/dev/null
if [ -n "$watcher" ] && [ "$wver" != "$WATCH_VERSION" ]; then
  # A watcher running older code. Only if that pid still is one: the pid may have been reused.
  grep -qa __watch "/proc/$watcher/cmdline" 2>/dev/null && kill "$watcher" 2>/dev/null
  watcher=""
fi
if [ -z "$watcher" ] || ! kill -0 "$watcher" 2>/dev/null; then
  setsid bash "$0" __watch "$tab" "$tty" "$me" </dev/null >/dev/null 2>&1 &
  echo "$! $WATCH_VERSION" > "$RUN_DIR/$tab.watch" 2>/dev/null
fi
exit 0
