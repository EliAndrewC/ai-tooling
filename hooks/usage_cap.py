#!/usr/bin/env python3
"""usage_cap.py - the weekly soft cap (every session, per account) and the per-goal usage cap.

THE SOFT CAP (always on; Eli, 2026-10-24). When an account's 7-day usage reaches its cap (default 90%), each session
on that account is told once, at its next tool call, to wind down: finish the step in hand, commit, push to a branch
where the project uses them, write down where it stopped, and stop - not finish the task. At cap + 5 new work is
refused (BACKSTOP), unless that would pass 100%: then there is no hard stop. Caps are per Claude account: two people can share one laptop, the login flips often, and a
project container can always run as the other account while a host tab runs as the first. Raising the cap re-arms the message at the
new number ("warned" records the cap and window it fired at), lowering it below the usage fires it at once, and the
weekly reset clears it. `continue` is not needed: once warned, a session hears nothing more until the cap changes,
and only raising the cap lifts the backstop.

THE PER-GOAL CAP (armed by one session; the GM, 2026-10-07): "a 75% stop on a particular goal" - notes as the figure
rises, a warning at cap-5, at the cap new work is refused. Both run side by side.

Where the numbers come from: Claude Code hands a status line script `rate_limits.seven_day.used_percentage` (the 5-hour
window is gone, 2026-11). `statusline` is that script: it prints the line and saves the session's own reading, with the account
it is logged in as (whose login token it holds - see _account; a container's .volume-overrides replace it), to
`latest-<session>.json`. Hooks read ONLY that file: the percentage is the session's own (true for whatever token it
bills), and the account only picks which cap applies. Never fall back to another session's reading - a session at
21% once read another account's 88% (2026-10-10). A session still on the old token after a /login elsewhere keeps its
own account (_reading_account, 2026-12-20: Eli's 77% was filed under the other account every other redraw). A reading
updates when the status line redraws (after each message, and every `statusLine.refreshInterval` seconds - 15, set
2026-11-24 for the page-session segment, `_pages`); a redraw while idle carries the same reading, and idle spends nothing.

Commands (the session runs these; CLAUDE_CODE_SESSION_ID names the session):
  cap                                         every account's soft cap and latest reading
  cap <N> [--account <email or name>]         set a soft cap (this session's account by default)
  cap off [--account <email or name>]         turn it off: no wind-down, no hard stop, no `cap` in the status line
                                              (setting a number turns it back on)
  arm <cap%> "<goal>" [--warn N] [--step N]   arm the per-goal cap (warn default cap-5, a note every N=1 points)
  disarm                                      the goal landed, or the GM said continue without a cap
  status                                      this session's reading, soft cap and budget
Hooks (wired in ~/.claude/settings.json):
  statusline                 statusLine.command
  hook post                  PostToolUse: the soft-cap wind-down; the per-goal notes, warning and cap notice
  hook pre                   PreToolUse: at soft cap + 5, or a per-goal cap, refuse new work; allow reading, git,
                             the stop-work step, filing tasks and features, this tool
  hook end                   SessionEnd: forget the session (budget, warned, reading)

State: ~/.claude/usage-cap/ (USAGE_CAP_DIR overrides; USAGE_CAP_CLAUDE_JSON and USAGE_CAP_CREDENTIALS override ~/.claude.json
and ~/.claude/.credentials.json, all for the self-test test-usage-cap.sh). caps.json holds {account uuid: {cap, email, name}}. Never fails a hook: any error in a
hook path exits 0 silently.
"""

import hashlib
import glob
import json
import os
import re
import subprocess
import sys
import time

DIR = os.environ.get("USAGE_CAP_DIR") or os.path.expanduser("~/.claude/usage-cap")
CAPS = os.path.join(DIR, "caps.json")
CLAUDE_JSON = os.environ.get("USAGE_CAP_CLAUDE_JSON") or os.path.expanduser("~/.claude.json")
CREDENTIALS = os.environ.get("USAGE_CAP_CREDENTIALS") or os.path.expanduser("~/.claude/.credentials.json")
TOKENS = os.path.join(DIR, "tokens.json")  # {sha256 of a token: account} - hashes only, never a token
PROFILE_URL = os.environ.get("USAGE_CAP_PROFILE_URL") or "https://api.anthropic.com/api/oauth/profile"
DEFAULT_CAP = 90.0
BACKSTOP = 5.0  # points past the soft cap where new work is refused


def _hard_stop(soft):
    """Where new work is refused: soft cap + BACKSTOP, or None when that would pass 100% (Eli, 2026-12-13:
    "The hard stop should not exist when it would be above 100%") - a cap of 96-100 means run to the weekly limit."""
    if soft is None:  # the cap is off for this account
        return None
    stop = soft + BACKSTOP
    return stop if stop <= 100 else None


def _hard_stop_text(soft):
    if soft is None:
        return "no wind-down, no hard stop"
    stop = _hard_stop(soft)
    return f"hard stop at {stop:g}%" if stop is not None else "no hard stop"

# At the cap these tools start new work; refused. Read, Grep, Glob, TaskStop and the like stay open.
DISPATCH_TOOLS = {"Agent", "Task", "Workflow"}
BLOCKED_TOOLS = {"Agent", "Task", "Workflow", "Edit", "Write", "NotebookEdit", "Skill", "SendMessage"}
# At the cap a Bash command passes only if EVERY segment (split on ; && || |) starts with one of these: read-only
# looks, git (commit), the stop-work step, and this tool itself.
ALLOWED_BASH = re.compile(
    r"^\s*(?:[A-Z_][A-Z0-9_]*=\S*\s+)*"
    r"(?:git|cat|ls|head|tail|wc|grep|rg|find|stat|date|echo|printf|pwd|true|"
    r"sed\s+-n|\S*sync-with-main\.sh|python3\s+\S*usage_cap\.py|\S*usage_cap\.py|"
    # recording a check that was already running when the cap hit (a verdict is work done, not new work)
    r"make\s+(?:-C\s+\S+\s+)?claims-(?:checked|triaged|report)|make\s+(?:-C\s+\S+\s+)?record-checked|"
    # paperwork: a task or feature filed, put on Eli's list, or sent to staging; the word that a stop hook asks for. Each is
    # a script and spends next to nothing (Eli, 2026-12-30: a feature he had asked for could not be filed at the hard stop).
    # None of them starts a builder or an agent.
    r"cd|export|make\s+(?:-s\s+|-C\s+\S+\s+)*(?:file-staged|claim|task-add|designate|open-features|stop-pass|owe|owed|owed-done))"
    r"(?![\w-])"
)
# At the cap a Write or Edit passes into a project's own task and feature files, for the same reason.
PAPERWORK = re.compile(r"/specs/(?!.*\.\.).+\.md$")
# At the cap a Write or Edit passes only into a scratch path: the reply file a recording command reads.
SCRATCH_PREFIXES = ("/tmp/",)


def _load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def _save(path, data):
    os.makedirs(DIR, exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def _budget_path(sid):
    return _sid_file("budget", sid)


def _sid_file(prefix, sid):
    return os.path.join(DIR, f"{prefix}-{re.sub(r'[^A-Za-z0-9_-]', '_', sid)}.json")


def _latest_path(sid):
    return _sid_file("latest", sid)


def _latest(sid=""):
    """The session's own last reading - never another session's: sessions on both accounts share this directory."""
    return (_load(_latest_path(sid)) if sid else None) or {}


def _token_hashes():
    o = (_load(CREDENTIALS) or {}).get("claudeAiOauth") or {}
    return [hashlib.sha256(t.encode()).hexdigest() for t in (o.get("accessToken"), o.get("refreshToken")) if t]


def _profile(token):
    import urllib.request

    req = urllib.request.Request(
        PROFILE_URL, headers={"Authorization": f"Bearer {token}", "anthropic-beta": "oauth-2025-04-20"}
    )
    a = (json.load(urllib.request.urlopen(req, timeout=3)).get("account") or {})
    if not a.get("uuid"):
        return {}
    email = a.get("email") or ""
    return {"uuid": a["uuid"], "email": email, "name": a.get("display_name") or email.split("@")[0]}


def _account():
    """{uuid, email, name} of the account this process's login token belongs to, or {}.

    From the token, not ~/.claude.json's oauthAccount: /login rewrites .credentials.json but left oauthAccount on
    the previous account (2026-10-24: after a /login, the status line still named the other account). Each new token is looked up
    once at the profile endpoint and cached by its hash (a refreshed access token still matches its refresh token);
    oauthAccount is only the fallback when the lookup cannot be made."""
    hashes = _token_hashes()
    cache = _load(TOKENS) or {}
    for h in hashes:
        if cache.get(h):
            acct = cache[h]
            break
    else:
        acct = {}
        if hashes:
            try:
                o = (_load(CREDENTIALS) or {}).get("claudeAiOauth") or {}
                acct = _profile(o["accessToken"])
            except Exception:
                acct = {}
    if acct:
        if any(cache.get(h) != acct for h in hashes):
            cache.update({h: acct for h in hashes})
            _save(TOKENS, cache)
        return acct
    a = (_load(CLAUDE_JSON) or {}).get("oauthAccount") or {}
    if not a.get("accountUuid"):
        return {}
    email = a.get("emailAddress") or ""
    return {"uuid": a["accountUuid"], "email": email, "name": a.get("displayName") or email.split("@")[0]}


def _soft_cap(uuid):
    """The account's soft cap; None when it is off (`cap off`: Eli, 2026-12-17), DEFAULT_CAP when never set."""
    entry = (_load(CAPS) or {}).get(uuid or "") or {}
    if entry.get("off"):
        return None
    c = entry.get("cap")
    return float(c) if isinstance(c, (int, float)) else DEFAULT_CAP


def _fmt_cap(cap):
    return "off" if cap is None else f"{cap:g}%"


def _live_pct(latest):
    """The reading's 7-day figure, or None once its window has reset (a stale figure from last week)."""
    resets = latest.get("seven_day_resets_at")
    if isinstance(resets, (int, float)) and time.time() > resets:
        return None
    return _pct(latest)


def _pct(latest):
    v = latest.get("seven_day")
    return float(v) if isinstance(v, (int, float)) else None


def _budget(sid):
    """The live budget for sid, or None; a budget whose 7-day window has reset is removed."""
    if not sid:
        return None
    b = _load(_budget_path(sid))
    if not b:
        return None
    resets = b.get("resets_at")
    if isinstance(resets, (int, float)) and time.time() > resets:
        _remove(sid)
        return None
    return b


def _remove(sid, *prefixes):
    for prefix in prefixes or ("budget",):
        try:
            os.remove(_sid_file(prefix, sid))
        except OSError:
            pass


def _fmt_pct(v):
    return "?" if v is None else f"{v:.0f}%"




# ---------------------------------------------------------------- status line


def _window_of(uuid):
    """The account's live 7-day reset time from its own last reading (account-<uuid>.json), or None (none, or reset)."""
    r = _load(_sid_file("account", uuid)) if uuid else None
    resets = (r or {}).get("seven_day_resets_at")
    return resets if isinstance(resets, (int, float)) and resets > time.time() else None


def _reading_account(sid, login, resets):
    """The account a session's reading belongs to: the session's own, not merely the shared login's (2026-12-20).

    WHY: ~/.claude/.credentials.json is shared, and a /login in one session rewrites it while every other session keeps
    billing the token it started with. Read from the file alone, a session still on Eli's token filed his 77% (resets
    12-24T03:00Z) under the other account, alternating with that account's own 88% (12-21T04:00Z) in its account file every 10 s, and the
    usage log and the caps read it. So a session keeps the account of its last reading (`latest-<sid>.json`), and the
    login's account replaces it only when the session's own 7-day window says its token changed: the reset time moved
    mid-week (a /login in this session), or, past a weekly reset, moved to the login account's own known window. Its first
    reading takes the login's account, unless that account's known window differs from the reading's and exactly one
    other account's matches it."""
    own = _latest(sid).get("account") or {}
    if not own.get("uuid"):
        return _first_account(login, resets)
    if not login.get("uuid") or login["uuid"] == own["uuid"]:
        return login or own
    old = _latest(sid).get("seven_day_resets_at")
    num = (int, float)
    if not isinstance(resets, num) or not isinstance(old, num) or resets == old:
        return own
    if old > time.time():
        return login
    return login if _window_of(login["uuid"]) == resets else own


def _first_account(login, resets):
    mine = _window_of(login.get("uuid"))
    if mine is None or not isinstance(resets, (int, float)) or mine == resets:
        return login
    try:
        names = os.listdir(DIR)
    except OSError:
        names = []
    others = []
    for n in names:
        if n.startswith("account-") and n.endswith(".json"):
            a = (_load(os.path.join(DIR, n)) or {}).get("account") or {}
            if a.get("uuid") and a["uuid"] != login["uuid"] and _window_of(a["uuid"]) == resets:
                others.append(a)
    return others[0] if len(others) == 1 else login


def _newest_week(uuid, reading):
    """The 7-day figure to show: the account's newest, from whichever session has it (Eli, 2026-12-23: idle tabs showed the
    figure of their own last turn). Claude Code gives an idle session the same old figure at every redraw, so what counts
    as new is when a session first saw its figure (`seen_at`), not when it was last drawn; only the newest is kept in
    account-<uuid>.json. Another figure is shown only for the same 7-day window, or once this session's window is over:
    an account mixed up by a /login never lends its number. The caps still go by the session's own reading."""
    path = _sid_file("account", uuid)
    known = _load(path) or {}
    rank = lambda x: (x.get("seen_at") or 0, _pct(x) or 0)
    if _live_pct(known) is None or rank(reading) >= rank(known):
        _save(path, reading)
        return reading["seven_day"]
    mine = reading["seven_day_resets_at"]
    over = isinstance(mine, (int, float)) and mine < time.time()
    return known["seven_day"] if over or mine == known.get("seven_day_resets_at") else reading["seven_day"]


def statusline(payload):
    rl = payload.get("rate_limits") or {}
    week = (rl.get("seven_day") or {}).get("used_percentage")
    sid = payload.get("session_id") or ""
    resets = (rl.get("seven_day") or {}).get("resets_at")
    acct = _reading_account(sid, _account(), resets) if sid else _account()
    if week is not None:
        prev = _latest(sid)
        same = (prev.get("seven_day"), prev.get("seven_day_resets_at")) == (week, resets)
        reading = {
            "seven_day": week,
            "seven_day_resets_at": resets,
            "at": time.time(),
            "seen_at": prev.get("seen_at", 0) if same else time.time(),
            "account": acct,
        }
        if sid:
            _save(_latest_path(sid), reading)
        if acct:
            week = _newest_week(acct["uuid"], reading)
    elif acct:  # no turn yet: the account's figure, if another session has one from this week
        week = _live_pct(_load(_sid_file("account", acct["uuid"])) or {})
    project = _project_segment(payload)
    # No "(resets Wed 11pm)" after the figure (Eli, 2026-12-17: "I kind of just do indeed know when that is").
    parts = [f"7d {_fmt_pct(week)}"]
    soft = _soft_cap(acct.get("uuid"))
    if soft is not None:  # an account with the cap off shows no cap segment
        parts.append(f"cap {soft:g}%")
    b = _budget(sid)
    if b:
        parts.append(f"goal cap {b['cap']:g}%")
    # No `ctx <n>%` (Eli, 2026-12-05: "doesn't need to be there ... get rid of it to make room for the rest of this").
    pages, project = _fold_researchers(_pages(payload), project)
    if pages:
        parts.append(pages)
    if project:
        parts.append(project)
    line = " · ".join(parts)
    full = f"{acct['name']} {line}" if acct else line
    if project and len(full) > STATUS_WIDTH:
        # Eli, 2026-12-05: past what he can see, drop the account, usage and cap at the front, never the project's end.
        rest = [p for p in parts[len(parts) - 1 - (1 if pages else 0):]]
        full = " · ".join(rest)
    print(full)


def _fold_researchers(pages, project):
    """(the page sessions' own part or None, the project segment). A project segment that opens with a builders count takes
    them into it: `8 + 1doc / 8 builders` -> `8 + 1doc + 1res / 8 builders` (Eli, 2026-12-22), leaving only a DEAD warning
    as a part of its own; a page session on documentation joins the doc count, `8 + 2doc` (Eli, 2026-12-26: `_is_doc`).
    Without such a segment (another project, or it failed or was slow) the counts stand alone: `1 researcher`."""
    if not pages:
        return None, project
    res, doc, warning = pages
    m = BUILDERS.match(project or "")
    if m:
        count = m[1]
        if doc:
            had = re.search(r" \+ (\d+)doc\b", count)
            if had:
                count = f"{count[:had.start(1)]}{int(had[1]) + doc}{count[had.end(1):]}"
            else:
                count += f" + {doc}doc"
        if res:
            count += f" + {res}res"
        return (f"{'researcher' if res else 'doc session'} {warning}" if warning else None), count + project[m.end(1):]
    words = [f"{n} {word}{'' if n == 1 else 's'}" for n, word in ((res, "researcher"), (doc, "doc session")) if n]
    return " + ".join(words) + (f" · {warning}" if warning else ""), project


BUILDERS = re.compile(r"(\d+(?: \+ \d+[A-Za-z]+)*) / \d+ builders?\b")
STATUS_WIDTH = 135  # characters Eli sees on one row (2026-12-05: his own example line, 135); past it the front parts go
SEGMENT_TIMEOUT = 0.5  # seconds a project's status segment may take before it is skipped for that redraw
# The most characters of a project's segment shown. 120 cut the diagram's 124-character lane segment mid-word
# while the terminal had room for about 20 more (the GM, 2026-12-13); a segment over this is still cut.
SEGMENT_MAX_CHARS = 145


def _project_segment(payload):
    """A project's own status segment (Eli, 2026-12-05: the diagram's builders and lane run as separate processes, so the
    window could not show what runs). The nearest `scripts/statusline-segment` above the session's directory, if executable,
    is run with no arguments from that root; its first stdout line, trimmed, is the segment. Absent, slow (past
    SEGMENT_TIMEOUT), failing or silent: no segment. Never raises."""
    try:
        cwd = (payload.get("workspace") or {}).get("current_dir") or payload.get("cwd") or ""
        if not cwd:
            return None
        root = cwd.split("/.git")[0]
        while root and root != "/":
            seg = os.path.join(root, "scripts", "statusline-segment")
            if os.path.isfile(seg) and os.access(seg, os.X_OK):
                kept = _kept_segment(root, seg)
                if kept:
                    return kept
                cache = os.path.join(SEGMENT_CACHE_DIR, root.strip("/").replace("/", "_") or "root")
                try:
                    out = subprocess.run([seg], cwd=root, capture_output=True, text=True, timeout=SEGMENT_TIMEOUT)
                    first = (out.stdout.splitlines() or [""])[0].strip()[:SEGMENT_MAX_CHARS] if out.returncode == 0 else ""
                    why = "" if first else f"exit {out.returncode}" + (", empty" if out.returncode == 0 else "")
                except subprocess.TimeoutExpired:
                    first, why = "", f"timeout {SEGMENT_TIMEOUT}s"
                if first:
                    try:
                        os.makedirs(SEGMENT_CACHE_DIR, exist_ok=True)
                        with open(cache + ".tmp", "w") as f:
                            f.write(first)
                        os.replace(cache + ".tmp", cache)
                    except OSError:
                        pass
                    return first
                return _segment_fallback(cache, root, why)
            root = os.path.dirname(root)
        return None
    except Exception:
        return None


KEPT_FRESH, KEPT_STALE = 10, 120  # seconds: `fresh` and `stale` of the diagram's scripts/statusline-segment


def _kept_segment(root, seg):
    """The line a project keeps in <git common dir>/l7r-lane/segment.txt (the line, then the second it was made), read here
    because under load the start of a shell alone can pass SEGMENT_TIMEOUT. Past KEPT_FRESH the script is started and not
    waited for: it starts the refresh. None where there is no such file or its line is past KEPT_STALE: the script is asked."""
    try:
        git = os.path.join(root, ".git")
        if os.path.isfile(git):  # a worktree: `gitdir: <common>/worktrees/<name>`
            with open(git) as f:
                git = os.path.join(root, f.read().split(":", 1)[1].strip().rsplit("/worktrees/", 1)[0])
        with open(os.path.join(git, "l7r-lane", "segment.txt")) as f:
            line, made = f.read().splitlines()[:2]
        age = time.time() - int(made)
        if not line.strip() or age > KEPT_STALE:
            return None
        if age >= KEPT_FRESH:
            subprocess.Popen([seg], cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        return line.strip()[:SEGMENT_MAX_CHARS]
    except (OSError, ValueError, IndexError):
        return None


SEGMENT_CACHE_DIR = os.environ.get("USAGE_CAP_SEGMENT_CACHE") or os.path.expanduser("~/.cache/usage-cap-segment")
SEGMENT_KEEP = 60  # seconds a project's last good segment stands in for a redraw whose run failed (Eli, 2026-12-06: it flickered)


def _segment_fallback(cache, root, why):
    """A failed or slow redraw keeps the last good segment if it is under SEGMENT_KEEP old, so the line does not blink out
    for a few seconds; each failure is logged (cause, root) beside the cache for diagnosing the flicker."""
    try:
        os.makedirs(SEGMENT_CACHE_DIR, exist_ok=True)
        with open(os.path.join(SEGMENT_CACHE_DIR, "failures.log"), "a") as f:
            f.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {why} {root}\n")
    except OSError:
        pass
    try:
        if time.time() - os.stat(cache).st_mtime <= SEGMENT_KEEP:
            with open(cache) as f:
                return f.read().strip() or None
    except OSError:
        pass
    return None


PAGES_FORGET = 12 * 3600  # a queue silent this long is a dead runner's log, not shown


def _mtime(path):
    try:
        return os.stat(path).st_mtime
    except OSError:
        return 0.0


def _runner_args(log):
    """The argv of the queue's runner (`l7r-gate page-session --work <dir> ... <run log>`): a list when one is live, [] when
    none is, None when /proc cannot be read. USAGE_CAP_PROC stands in for /proc in the self-test."""
    proc = os.environ.get("USAGE_CAP_PROC") or "/proc"
    try:
        pids = [d for d in os.listdir(proc) if d.isdigit()]
    except OSError:
        return None
    want = log.encode()
    for pid in pids:
        try:
            with open(os.path.join(proc, pid, "cmdline"), "rb") as fh:
                args = fh.read().split(b"\0")
        except OSError:
            continue
        if b"--work" in args and want in args:
            return args
    return []


def _runner_alive(log):
    """Whether the queue's runner is a live process. WHY (2026-11-24): the machine crashed under a queue and its log, which
    never got its `ALL DONE`, read QUIET for as long as anyone looked - quiet and dead must not look alike. Asked only once a
    queue has been silent a minute. An unreadable /proc counts as alive, so a failure here never calls a working queue dead."""
    return _runner_args(log) != []


def _runner_work(log):
    """The runner's --work directory, where its sessions run, or None. WHY (2026-12-07): page sessions moved to a worktree
    (`<repo>/.worktrees/pages`), so their transcripts sit under that directory's project folder, not the repository root's;
    read from the root's alone, a working session showed QUIET 29m (the run log's mtime was all it found)."""
    args = _runner_args(log) or []
    try:
        return args[args.index(b"--work") + 1].decode()
    except (ValueError, IndexError, UnicodeDecodeError):
        return None


def _research_trees(root):
    """The page trees (`<root>/.worktrees/pages<N>`) where a headless `claude -p` is at work. WHY (Eli, 2026-12-24): research
    sessions also run without the page runner, and the line said 3 while 8 ran. None are found when /proc cannot be read."""
    proc = os.environ.get("USAGE_CAP_PROC") or "/proc"
    tree = re.compile(re.escape(os.path.join(root, ".worktrees")) + r"/pages\d*(?=/|$)")
    found = set()
    try:
        pids = [d for d in os.listdir(proc) if d.isdigit()]
    except OSError:
        return found
    for pid in pids:
        try:
            with open(os.path.join(proc, pid, "cmdline"), "rb") as fh:
                args = fh.read(200).split(b"\0")
            if os.path.basename(args[0]) != b"claude" or args[1:2] != [b"-p"]:
                continue
            m = tree.match(os.readlink(os.path.join(proc, pid, "cwd")))
        except OSError:
            continue
        if m:
            found.add(m[0])
    return found


def _is_doc(root, work, sid):
    """Whether a page session's task is documentation, not research. WHY (Eli, 2026-12-26): one correcting a citation from the
    project's own archive showed as `1res` while research was switched off. `page-sessions/index.txt` maps the session to its
    brief, the brief's last `YOUR WORK:` line names the task (`the task standalone S1464`, `the task 521 T13`), and the task's
    own text says `research: rendering` (documentation) or `physical` / `sources` (research). Only a plain `rendering` is
    documentation: anything missing, unreadable or mixed stays a researcher, so research started by mistake still shows."""
    try:
        brief = None
        with open(os.path.join(root, ".git", "page-sessions", "index.txt"), encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                w = ln.split(None, 1)
                if len(w) == 2 and w[0] == sid:
                    brief = w[1].strip()
        # The index has the container's paths (/diagram/.git/...); on the host the same repository stands elsewhere.
        if not brief or "/.git/" not in brief:
            return False
        with open(os.path.join(root, ".git", brief.split("/.git/", 1)[1]), encoding="utf-8", errors="replace") as fh:
            named = [ln for ln in fh if ln.startswith("YOUR WORK:")]
        m = re.search(r"\bthe task (standalone S\d+|\d+ T\d+)\b", named[-1]) if named else None
        if not m:
            return False
        where, task = m[1].split()
        for base in [d for d in (work, root) if d]:  # the session's own tree first: the main checkout can be older
            if not os.path.isdir(base):  # a container's path, seen from the host
                base = os.path.join(root, ".worktrees", os.path.basename(base.rstrip("/")))
            kinds, specs = set(), os.path.join(glob.escape(base), "specs", "*")
            feature = os.path.join(specs, "features", where + "-*")
            own = (os.path.join(specs, "standalone-tasks", task + ".md") if where == "standalone"
                   else os.path.join(feature, "tasks", f"F{where}.{task}.md"))
            for path in glob.glob(own):  # a file of its own: the header's field
                with open(path, encoding="utf-8", errors="replace") as fh:
                    kinds.update(re.findall(r"^research:[ \t]*(.*?)[ \t]*$", fh.read().split("\n---", 1)[0], re.M) or ["none"])
            if where != "standalone" and not kinds:  # an older feature's task: a line of its lists
                for part in ("tasks.md", "tasks-done.md", os.path.join("archive", "tasks-done", "*.md")):
                    for path in glob.glob(os.path.join(feature, part)):
                        with open(path, encoding="utf-8", errors="replace") as fh:
                            for block in re.split(r"^(?=- \[.\] |#)", fh.read(), flags=re.M):
                                if re.match(r"- \[.\] " + task + r"\b", block):
                                    kinds.update(re.findall(r"\bresearch: *([\w-]+)", block) or ["none"])
            if kinds:
                return kinds == {"rendering"}
    except Exception:
        pass
    return False


def _pages(payload):
    """The page sessions, as (how many are research, how many documentation, a DEAD warning or None); None when there are none (Eli,
    2026-11-24): `make page-session` queues run as detached headless sessions the interface cannot list, so a window
    waiting on one looked frozen. For a queue started in this session's repository that has not ended: which brief is
    running and how long since that session (or a subagent of it) last wrote. Reads the queue's run log (`.git/page-
    sessions/run-*.log`: started / ended / continued lines, `ALL DONE` at the end) and the running session's transcript;
    needs `statusLine.refreshInterval`, since an idle window redraws on nothing else. Never raises: any error shows no
    segment."""
    try:
        cwd = (payload.get("workspace") or {}).get("current_dir") or payload.get("cwd") or ""
        if not cwd:
            return None
        root = cwd.split("/.git")[0]
        while root != "/" and not os.path.isdir(os.path.join(root, ".git", "page-sessions")):
            root = os.path.dirname(root)
        pdir = os.path.join(root, ".git", "page-sessions")
        if not os.path.isdir(pdir):
            return None
        projects = os.environ.get("USAGE_CAP_PROJECTS") or os.path.expanduser("~/.claude/projects")
        tdir = os.path.join(projects, re.sub(r"[^A-Za-z0-9]", "-", root))
        now, live, trees, docs = time.time(), [], _research_trees(root), {}
        for name in os.listdir(pdir):
            if not (name.startswith("run-") and name.endswith(".log")):
                continue
            log = os.path.join(pdir, name)
            with open(log, encoding="utf-8", errors="replace") as fh:
                lines = fh.read().splitlines()
            if not lines or any(ln.startswith(("ALL DONE", "STOPPED")) for ln in lines):
                continue
            brief, origin, sid, nth, running = {}, {}, None, 0, False
            for ln in lines:
                w = ln.split()
                if w[0] == "started" and len(w) >= 3:
                    sid, nth, running = w[1], nth + 1, True
                    brief[sid] = w[2]
                elif w[0] == "continued" and len(w) >= 4:
                    origin[w[3]] = origin.get(w[1], w[1])
                elif w[0] == "ended":
                    running = False
            if sid is None:
                continue
            tdirs = [tdir]
            work = _runner_work(log) if running else None
            if work:
                tdirs.append(os.path.join(projects, re.sub(r"[^A-Za-z0-9]", "-", work)))
            last = _mtime(log)
            for d in tdirs:
                last = max(last, _mtime(os.path.join(d, sid + ".jsonl")))
                sub = os.path.join(d, sid, "subagents")
                if os.path.isdir(sub):
                    last = max([last] + [_mtime(os.path.join(sub, f)) for f in os.listdir(sub)])
            if now - last > PAGES_FORGET:
                continue
            live.append((max(0, int(now - last)), log))
            work = work or _runner_work(log)
            tree = (work or log).rstrip("/")
            trees.add(tree)
            docs[tree] = docs.get(tree, True) and _is_doc(root, work, origin.get(sid, sid))
        if not trees:
            return None
        # A count, not a brief (Eli, 2026-12-13: "I'd prefer it to be simpler, e.g. `2 researchers`"): each page tree with a live queue
        # or a session of its own is one top-level research session; its own subagents (source readers, search passes) are not counted. A dead or quiet
        # queue still says so, the worst one's minutes.
        # `_fold_researchers` words the count. A session with no queue has no brief to read: a researcher.
        doc = sum(docs.values())
        dead = [idle for idle, log in live if idle >= 60 and not _runner_alive(log)]
        if dead:
            return len(trees) - doc, doc, f"DEAD {max(dead) // 60}m (its runner is gone: start it again)"
        # No QUIET notice (Eli, 2026-12-22: a watchdog should catch a problem; without one he need not see that it is quiet).
        return len(trees) - doc, doc, None
    except Exception:
        return None


# ---------------------------------------------------------------- hooks


def _context(event, text):
    print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}}))


def _soft_cap_note(sid):
    """The wind-down message, once per session per (cap, window); None otherwise."""
    latest = _latest(sid)
    pct = _live_pct(latest)
    if pct is None:
        return None
    acct = latest.get("account") or {}
    cap = _soft_cap(acct.get("uuid"))
    if cap is None or pct < cap:
        return None
    mark = {"cap": cap, "resets_at": latest.get("seven_day_resets_at")}
    warned = _load(_sid_file("warned", sid)) or {}
    if warned.get("cap") == mark["cap"] and warned.get("resets_at") == mark["resets_at"]:
        return None
    _save(_sid_file("warned", sid), mark)
    who = f"{acct['name']}'s account" if acct.get("name") else "this account"
    return (
        f"WEEKLY SOFT CAP REACHED on {who}: 7-day usage {_fmt_pct(pct)} >= soft cap {cap:g}%. Wind down now. Do NOT "
        "try to finish a long task. Finish only the step you are in the middle of. A request Eli sent himself counts as "
        "that step: do just what he asked, then stop (he is told the cap fired, so asking again means he wants it done). "
        "Make sure "
        "nothing is lost: commit the work locally; push it to a branch if this project uses a remote (a work-in-progress "
        "branch, not main, unless the project's own rules say otherwise); write down where you stopped and what comes "
        "next (the project's task notes or issue, and your final message). Let subagents already running finish and "
        "record their results; start no new agents or new pieces of work. Then stop and tell Eli where things stand. "
        + (
            f"At {_hard_stop(cap):g}% new work is refused outright. Eli lifts this by raising the cap: "
            "python3 ~/.claude/hooks/usage_cap.py cap <N>."
            if _hard_stop(cap) is not None
            else "There is no hard stop at this cap (it would pass 100%)."
        )
    )


def _budget_note(sid):
    b = _budget(sid)
    if not b:
        return None
    pct = _pct(_latest(sid))
    if pct is None:
        return None
    cap, warn, step = b["cap"], b["warn"], b["step"]
    last = b.get("last_reported")
    goal = b["goal"]
    if pct >= cap and not b.get("cap_reported"):
        b["cap_reported"] = True
        b["last_reported"] = pct
        _save(_budget_path(sid), b)
        return (
            f"USAGE CAP REACHED: 7-day usage {_fmt_pct(pct)} >= cap {cap:g}% (goal: {goal}). Start nothing new. Let "
            "the subagent checks already running finish and record their results, commit in the clone, run the "
            "stop-work step, then tell the GM where the goal stands and wait for them to say continue. New agents, "
            "edits and builds are refused from here."
        )
    if last is None or int(pct // step) > int(last // step):
        b["last_reported"] = pct
        note = f"Usage note: 7-day usage {_fmt_pct(pct)} (cap {cap:g}%, goal: {goal})."
        if pct >= warn and not b.get("warn_reported"):
            b["warn_reported"] = True
            note += f" WARNING: past {warn:g}% - finish the unit in hand and start nothing large."
        _save(_budget_path(sid), b)
        return note
    return None


def hook_post(payload):
    if payload.get("agent_id"):  # the notes are for the session that decides what starts next, not its subagents
        return
    sid = payload.get("session_id") or ""
    if not sid:
        return
    notes = [n for n in (_soft_cap_note(sid), _budget_note(sid)) if n]
    if notes:
        _context("PostToolUse", "\n\n".join(notes))


def _bash_allowed(command):
    # What stands in quotes is words, not commands (a task's title holds `;` and `>`), but where the shell would run it.
    command = re.sub(r"'[^']*'|\"(?:[^\"\\\\$`]|\\\\.|\$(?!\())*\"", "Q", command)
    if re.search(r"`|\$\(|<\(", command):
        return False
    # A redirect into a file, or find's -exec / -delete, turns a look into a write.
    if ">" in re.sub(r"\d?>&\d|\d?>\s*/dev/null", "", command) or re.search(r"\s-(?:exec|delete)\b", command):
        return False
    segments = [s for s in re.split(r"&&|\|\||;|\||\n", command) if s.strip()]
    return bool(segments) and all(ALLOWED_BASH.match(s) for s in segments)


def hook_pre(payload):
    sid = payload.get("session_id") or ""
    # A SUBAGENT's call carries the parent's session_id plus its own agent_id (measured 2026-10-07: a Bash call of a
    # general-purpose agent reached this hook with both). The GM: "let whatever subagents are currently running
    # complete" - so a running subagent's work passes; only its dispatching MORE agents is refused.
    if payload.get("agent_id") and (payload.get("tool_name") or "") not in DISPATCH_TOOLS:
        return
    latest = _latest(sid)
    b = _budget(sid)
    pct = _pct(latest)
    soft = _soft_cap(((latest.get("account") or {}).get("uuid")))
    over_goal = b is not None and pct is not None and pct >= b["cap"]
    live = _live_pct(latest)
    stop = _hard_stop(soft)
    over_soft = live is not None and stop is not None and live >= stop
    if not (over_goal or over_soft):
        return
    tool = payload.get("tool_name") or ""
    tool_input = payload.get("tool_input") or {}
    if tool == "Bash":
        if _bash_allowed(tool_input.get("command") or ""):
            return
    elif tool in ("Write", "Edit") and (
        str(tool_input.get("file_path") or "").startswith(SCRATCH_PREFIXES)
        or PAPERWORK.search(str(tool_input.get("file_path") or ""))
    ):
        return
    elif tool not in BLOCKED_TOOLS:
        return
    if over_soft:
        reason = (
            f"Weekly soft cap backstop: 7-day usage {_fmt_pct(live)} >= soft cap {soft:g}% + {BACKSTOP:g}. New work is "
            "refused; allowed are reading, git (commit, push to a branch), writes under /tmp, filing what Eli asked for "
            "(files under specs/, make claim, task-add, designate, file-staged, stop-pass) and usage_cap.py. Make "
            "sure the work is committed and pushed, say where you stopped, and stop. Only Eli lifts this, by raising the "
            "cap: python3 ~/.claude/hooks/usage_cap.py cap <N>."
        )
    else:
        reason = (
            f"Usage cap reached: 7-day usage {_fmt_pct(pct)} >= cap {b['cap']:g}% (goal: {b['goal']}). New work is "
            "refused; allowed are reading, git (commit), recording a running check's verdict (a reply file under /tmp, "
            "make claims-checked / claims-triaged / record-checked), the stop-work step (scripts/sync-with-main.sh "
            "done - no gate run: it refuses the landing and pushes the backup branch) and usage_cap.py. Let running "
            "checks finish, record them, commit, stop, and wait for the GM. When the GM says continue: "
            "python3 ~/.claude/hooks/usage_cap.py arm <higher cap> \"<goal>\" or ... disarm."
        )
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "deny",
                    "permissionDecisionReason": reason,
                }
            }
        )
    )


def hook_end(payload):
    sid = payload.get("session_id") or ""
    if sid:
        _remove(sid, "budget", "warned", "latest")


# ---------------------------------------------------------------- commands


def _sid_or_die():
    sid = os.environ.get("CLAUDE_CODE_SESSION_ID", "")
    if not sid:
        sys.exit("usage_cap: CLAUDE_CODE_SESSION_ID is not set - run this from a Claude Code session's Bash tool")
    return sid


def cmd_arm(args):
    import argparse

    p = argparse.ArgumentParser(prog="usage_cap.py arm")
    p.add_argument("cap", type=float)
    p.add_argument("goal")
    p.add_argument("--warn", type=float)
    p.add_argument("--step", type=float, default=1.0)
    a = p.parse_args(args)
    if not 0 < a.cap <= 100 or a.step <= 0:
        sys.exit("usage_cap: cap must be in (0, 100] and step > 0")
    sid = _sid_or_die()
    latest = _latest(sid)
    pct = _pct(latest)
    b = {
        "cap": a.cap,
        "warn": a.warn if a.warn is not None else max(a.cap - 5, 0),
        "step": a.step,
        "goal": a.goal,
        "armed_at": time.time(),
        "resets_at": latest.get("seven_day_resets_at"),
        "last_reported": pct,
    }
    _save(_budget_path(sid), b)
    age = f", read {time.time() - latest['at']:.0f}s ago" if latest.get("at") else ""
    print(f"armed: cap {a.cap:g}%, warn {b['warn']:g}%, note every {a.step:g} point(s); 7-day now {_fmt_pct(pct)}{age}")
    if pct is None:
        print(
            "WARNING: no usage figure yet - the status line has not reported rate_limits. The cap cannot fire until "
            "it does (it needs a claude.ai account and statusLine set to `usage_cap.py statusline`)."
        )


def cmd_disarm(_args):
    sid = _sid_or_die()
    existed = os.path.exists(_budget_path(sid))
    _remove(sid)
    print("disarmed" if existed else "not armed")


def cmd_status(_args):
    sid = os.environ.get("CLAUDE_CODE_SESSION_ID", "")
    latest = _latest(sid)
    acct = latest.get("account") or _account()
    age = f" (read {time.time() - latest['at']:.0f}s ago)" if latest.get("at") else ""
    who = f"{acct.get('name')} <{acct.get('email')}>: " if acct else ""
    print(f"{who}7-day {_fmt_pct(_pct(latest))}{age}")
    soft = _soft_cap(acct.get("uuid"))
    warned = _load(_sid_file("warned", sid)) if sid else None
    note = " (this session was told to wind down)" if warned and warned.get("cap") == soft else ""
    print(f"soft cap {_fmt_cap(soft)}, {_hard_stop_text(soft)}{note}")
    b = _budget(sid)
    print(f"armed: cap {b['cap']:g}%, goal: {b['goal']}" if b else "not armed in this session")


def _accounts():
    """Every account seen, {uuid: {email, name, reading}}; the caps file's entries too."""
    seen = {}
    for uuid, c in (_load(CAPS) or {}).items():
        seen[uuid] = {"email": c.get("email", ""), "name": c.get("name", ""), "reading": {}}
    try:
        names = os.listdir(DIR)
    except OSError:
        names = []
    for n in names:
        if n.startswith("account-") and n.endswith(".json"):
            r = _load(os.path.join(DIR, n)) or {}
            a = r.get("account") or {}
            if a.get("uuid"):
                seen[a["uuid"]] = {"email": a.get("email", ""), "name": a.get("name", ""), "reading": r}
    return seen


def cmd_cap(args):
    import argparse

    p = argparse.ArgumentParser(prog="usage_cap.py cap")
    p.add_argument("cap", nargs="?", help="a percentage, or off (no wind-down, no hard stop, nothing in the status line)")
    p.add_argument("--account", help="email or display name; default: the account this session is logged in as")
    a = p.parse_args(args)
    seen = _accounts()
    off = a.cap is not None and a.cap.lower() in ("off", "none", "unset")
    if a.cap is not None and not off:
        try:
            a.cap = float(a.cap.rstrip("%"))
        except ValueError:
            sys.exit(f"usage_cap: cap must be a number in (0, 100] or off, not {a.cap!r}")
    if a.cap is None:
        if not seen:
            print(f"no account seen yet; every account's soft cap is the default {DEFAULT_CAP:g}%")
        for uuid, info in seen.items():
            r = info["reading"]
            when = time.strftime(" at %a %H:%M", time.localtime(r["at"])) if r.get("at") else ""
            cap = _soft_cap(uuid)
            print(f"{info['name']} <{info['email']}>: soft cap {_fmt_cap(cap)} ({_hard_stop_text(cap)}), "
                  f"7-day {_fmt_pct(_live_pct(r))}{when}")
        return
    if not off and not 0 < a.cap <= 100:
        sys.exit("usage_cap: cap must be in (0, 100]")
    if a.account:
        want = a.account.lower()
        hits = [(u, i) for u, i in seen.items() if want in (i["email"].lower(), i["name"].lower())]
        if len(hits) != 1:
            known = ", ".join(f"{i['name']} <{i['email']}>" for i in seen.values()) or "none yet"
            sys.exit(f"usage_cap: no single account matches {a.account!r}; known: {known}")
        uuid, info = hits[0]
    else:
        acct = _latest(os.environ.get("CLAUDE_CODE_SESSION_ID", "")).get("account") or _account()
        if not acct:
            sys.exit("usage_cap: cannot tell which account this is (no login token or profile); use --account")
        uuid, info = acct["uuid"], acct
    caps = _load(CAPS) or {}
    entry = {"email": info["email"], "name": info["name"], "set_at": time.time()}
    entry.update({"off": True} if off else {"cap": a.cap})
    caps[uuid] = entry
    _save(CAPS, caps)
    cap = None if off else a.cap
    print(f"{info['name']} <{info['email']}>: soft cap {_fmt_cap(cap)}, {_hard_stop_text(cap)}")


def main(argv):
    if not argv:
        sys.exit(__doc__)
    cmd, rest = argv[0], argv[1:]
    if cmd in ("statusline", "hook"):
        try:
            payload = json.load(sys.stdin)
        except ValueError:
            payload = {}
        try:
            if cmd == "statusline":
                statusline(payload)
            else:
                {"post": hook_post, "pre": hook_pre, "end": hook_end}[rest[0]](payload)
        except Exception:  # a hook never fails the session
            if cmd == "statusline":
                print("7d ?")
        return
    {"arm": cmd_arm, "disarm": cmd_disarm, "status": cmd_status, "cap": cmd_cap}.get(cmd, lambda _a: sys.exit(__doc__))(rest)


if __name__ == "__main__":
    main(sys.argv[1:])
