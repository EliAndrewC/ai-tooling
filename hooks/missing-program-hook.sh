#!/usr/bin/env bash
# missing-program-hook.sh - when a Bash command in a CONTAINER finds a program missing, remind the session that the
# container has passwordless sudo, so it installs the program instead of working around it.
#
# The GM, 2026-10-01 (diagram feature 301): "You have sudo as access in this container specifically so that you can
# install things ... every time you run a command and then get a message about that command not being found ... a
# hook that reminds you" - covering "both which and really just all of the different ways that you would check to see
# whether something exists" - and "ideally the hook would check and see whether or not we are in a container or not.
# Because I do want this hook to apply to all of my projects. In many different directories, in many different
# containers. But all containers have sudo access." Host sessions get nothing: the host is not assumed to have sudo.
#
# Wired in ~/.claude/settings.json on BOTH PostToolUse and PostToolUseFailure, matcher Bash: a missing command exits
# 127 and an empty `which` exits 1, and Claude Code reports a non-zero exit as a failure (the memwatch hook is wired
# on both for the same reason). Fires every time - no once-per-session limit (the GM's "every time").
#
# What counts as "missing":
#   - the shell's own error: `bash: foo: command not found`, `sh: 1: foo: not found`, `env: 'foo': No such file or
#     directory`, `/bin/sh: foo: not found`, `zsh: command not found: foo`;
#   - Python's `ModuleNotFoundError: No module named 'x'` / `No module named x`;
#   - an existence check whose answer is "no": which, command -v, type, hash, whereis, dpkg -s / -l / dpkg-query,
#     apt list --installed, apt-cache policy, pip show / pip list | grep / python -m pip show, test -x / [ -x ] / ls on
#     a program path (/bin, /sbin, /usr/bin, /usr/local/bin, /opt, ~/.local/bin).
#
# A program that IS here, in a per-user folder off that shell's PATH (~/.cargo/bin, ~/.local/bin ...), is not missing: the
# notice gives its path instead (2026-12-22: told "Missing: cargo, rustc", an agent installed other versions from apt over rustup's).
#
# What each check found is read from its output; a check whose output says neither yes nor no (its answer redirected, piped on or
# thrown away) is answered by looking for the program here, where the command ran (2026-12-26: `command -v git >/dev/null` was noted
# as missing, `dpkg -s x 2>/dev/null` was not). Off-PATH programs get the sudo reminder too, beside their path.
#
# PROCESS: CONTAINER_MISSING_PROGRAM_SUDO.found_silent, CONTAINER_MISSING_PROGRAM_SUDO.sudo_reminder, CONTAINER_MISSING_PROGRAM_SUDO.off_path_named
# (names in the decision record kept by the project that uses this hook most).
# Self-test: ~/.claude/hooks/test-missing-program-hook.sh. Never fails a hook: every path exits 0.
# Test seams: MPH_ROOT replaces / for the container markers, and when it is set MPH_CONTAINER_ENV replaces $container.
# MPH_PATH replaces the PATH the looking is done on.

command -v python3 >/dev/null 2>&1 || exit 0  # a container with no python3: say nothing rather than fail the hook
exec python3 -c '
import json, os, re, shlex, shutil, subprocess, sys

def in_container():
    root = os.environ.get("MPH_ROOT")
    env = os.environ.get("MPH_CONTAINER_ENV", "") if root is not None else os.environ.get("container", "")
    root = root if root is not None else "/"
    if env:
        return True
    for marker in ("run/.containerenv", ".dockerenv"):
        if os.path.exists(os.path.join(root, marker)):
            return True
    try:
        with open(os.path.join(root, "proc/1/cgroup")) as fh:
            return bool(re.search(r"docker|podman|libpod|containerd|kubepods|lxc", fh.read()))
    except OSError:
        return False

SHELL_MISSING = [
    re.compile(r"^(?:[\w./-]*(?:bash|sh|zsh|dash|ksh)|\(eval\)):\s*(?:line \d+:\s*|\d+:\s*)?(?:exec:\s*)?([^\s:]+):\s*(?:command not found|not found|No such file or directory)\s*$", re.M),
    re.compile(r"^zsh: command not found: (\S+)", re.M),
    re.compile(r"^(?:/usr/bin/|/bin/)?env: [\x27‘]?([^\s\x27’:]+)[\x27’]?: No such file or directory", re.M),
    re.compile(r"^([^\s:]+): command not found\s*$", re.M),
]
# As Python opens it (or pytest, or `python -m`): the words inside a printed line are a mention (2026-12-26).
NO_MODULE = re.compile(r"(?m)(?:^(?:E\s+)?|\()(?:\w*Error: |\S*python[\d.]*: )No module named [\x27\"]?([\w.]+)")
BIN_PATH = re.compile(r"^(?:/usr/local/bin|/usr/bin|/bin|/usr/sbin|/sbin|/opt/\S+|~?/[^\s]*\.local/bin|\$HOME/\.local/bin)/")

def stray_path(m):
    """`bash: line 3: out.log: No such file or directory` is a redirect from or into a missing file, not a missing program: the
    shell says that of a program only when it was called by its path, so a name outside the bin directories is left alone
    (misfires 2026-10-03, and 2026-12-24 with no slash in the name). env says it of a plain name too."""
    if "No such file" not in m.group(0) or BIN_PATH.match(m.group(1)):
        return False
    return "/" in m.group(1) or not re.match(r"(?:/usr/bin/|/bin/)?env:", m.group(0))

# A quoted or escaped stretch (kept), a redirect with its target, or a trailing comment (both dropped).
NOT_WORDS = re.compile(r"(\\.|\x27[^\x27]*\x27|\"(?:\\.|[^\"\\])*\")"
                       r"|(?:(?<![^\s;|&()])(?:\d+|&))?(?:<<<|<<-?|<>|<&|>&|>>|>\||<|>)(?!\()[ \t]*(?:\\.|\x27[^\x27]*\x27|\"(?:\\.|[^\"\\])*\"|[^\s<>();|&])*"
                       r"|(?<!\S)#[^\n]*", re.S)

def drop_redirects(command):
    """The command without its redirects and comments: neither is an argument of the program before it (2026-12-24)."""
    return NOT_WORDS.sub(lambda m: m.group(1) or " ", command)

def split_unquoted(command):
    """The parts of a shell line between ; && || | and newlines OUTSIDE quotes: a quoted argument is data - a ledger line
    LINE= argument holding "| a | which south side ..." was split on its pipes and read as a which-check (misfire 2026-10-13)."""
    parts, cur, quote, i = [], [], "", 0
    while i < len(command):
        c = command[i]
        if quote:
            cur.append(c)
            if c == quote:
                quote = ""
            elif c == "\\" and quote == "\"" and i + 1 < len(command):
                cur.append(command[i + 1])
                i += 1
        elif c in "\x27\"":
            quote = c
            cur.append(c)
        elif c == "\\" and i + 1 < len(command):
            cur.append(c + command[i + 1])
            i += 1
        elif c in ";\n" or (c == "|") or (c == "&" and command[i + 1:i + 2] == "&"):
            parts.append("".join(cur))
            cur = []
            if command[i + 1:i + 2] in ("|", "&") and c in "|&":
                i += 1
        else:
            cur.append(c)
        i += 1
    parts.append("".join(cur))
    return parts

HEREDOC = re.compile(r"(<<-?[ \t]*[\x27\"]?(\w+)[\x27\"]?[^\n]*)\n.*?\n[ \t]*\2[ \t]*(?=\n|$)", re.S)

def segments(command):
    """Simple commands of a shell line: split on ; && || | and newlines (quotes respected loosely). A heredoc body is data,
    not commands: a prose line beginning "which ..." was read as a which-check and every word reported missing (2026-10-02)."""
    out = []
    command = drop_redirects(HEREDOC.sub(r"\1", command))
    for part in split_unquoted(command):
        try:
            words = shlex.split(part, posix=True)
        except ValueError:
            words = part.split()
        while words and re.match(r"^\w+=", words[0]):
            words = words[1:]
        while words and words[0] in ("sudo", "!", "time", "exec", "then", "do", "if", "while", "until", "else", "{", "("):
            words = words[1:]
        if words:
            out.append(words)
    return out

VIEWERS = {"cat", "sed", "head", "tail", "grep", "rg", "less", "awk", "wc", "nl", "cut", "sort", "uniq", "cd"}
PRINTERS = VIEWERS | {"echo", "printf", "ls", "find", "diff", "git"}  # these too, unless a $( ) in the command runs something else

GIT_READS = re.compile(r"git (?:(?:-C|-c) \S+ |--?[\w-]+(?:=\S+)? )*(?:grep|show|log|diff|blame|status|ls-files|cat-file)\b")

def viewing_only(command):
    """A command that only prints files: its output is the text of the files, so an error message quoted in one (a test of
    this hook, read with sed) is a mention, not a failure (misfire 2026-10-03); only the viewer itself can be missing.
    Returns the viewers named, or an empty set when anything else runs."""
    heads = {"git" if GIT_READS.match(" ".join(w)) else os.path.basename(w[0]) + " " * (w[0] == "git") for w in segments(command)}
    return heads if heads and heads <= (VIEWERS if "$(" in command or "`" in command else PRINTERS) else set()

PROGRAM = re.compile(r"^(?=.*[A-Za-z\[])(?:\$HOME/)?[\w@%+:.~/\[-]+$")

def checks(command):
    """(tool, program) for every existence check in the command; the variable of a `for` loop stands for each of its words."""
    out, loops = [], {}
    segs = segments(command)
    def add(name, args):
        for a in args:
            a = a.rstrip(")") if "(" not in a else a
            var = next((v for v in loops if a.find("$" + v) >= 0 or a.find("${" + v + "}") >= 0), None)
            for word in loops[var] if var else [""]:
                out.append((name, a.replace("${%s}" % var, word).replace("$%s" % var, word)))
    for i, w in enumerate(segs):
        if w[0] == "for" and w[2:3] == ["in"]:
            loops[w[1]] = w[3:]
            continue
        tool, args = w[0].rsplit("/", 1)[-1], [a for a in w[1:] if not a.startswith("-")]
        pip = "pip" if "/" not in w[0] else "a pip of its own"
        if tool == "command" and "-v" in w[1:3]:
            add("command -v", [a for a in w[w.index("-v") + 1:] if not a.startswith("-")])
        elif tool in ("which", "type", "hash", "whereis"):
            add(tool, args)
        elif tool in ("dpkg", "dpkg-query") and any(f in w for f in ("-s", "-l", "-W", "--status", "--list", "--show")):
            add("dpkg", args)
        elif tool == "apt" and "list" in w and "--installed" in w:
            add("apt list", [a for a in args if a != "list"])
        elif tool == "apt-cache" and "policy" in w:
            add("apt-cache policy", [a for a in args if a != "policy"])
        elif tool in ("pip", "pip3") and "show" in w:
            add(pip + " show", [a for a in args if a != "show"])
        elif tool.startswith("python") and "-m" in w and "pip" in w and "show" in w:
            add(pip + " show", [a for a in args if a not in ("pip", "show")])
        elif tool in ("pip", "pip3") and "list" in w and i + 1 < len(segs) and segs[i + 1][0] == "grep":
            add(pip + " list", [a for a in segs[i + 1][1:] if not a.startswith("-")])
        elif tool in ("test", "[", "[["):
            add("test " + ("-x" if "-x" in w else "-e"), [a for j, a in enumerate(w) if j > 0 and w[j - 1] in ("-x", "-f", "-e")])
        elif tool == "ls":
            add("ls", args)
    return [(t, a) for t, a in out if not t.startswith(("test", "ls")) or BIN_PATH.match(a)]

def said(tool, prog, text):
    """What the output says of the program: True it is missing, False it is here, None neither."""
    base = re.escape(prog.rsplit("/", 1)[-1])
    def has(rx, flags=re.M):
        return bool(re.search(rx, text, flags))
    if tool in ("which", "command -v"):
        # A bare name alone on its line is no answer: a loop echoes it as readily as `command -v` prints a builtin.
        yes, no = has(r"^\S*/" + base + r"\s*$") or has(r"^(?:alias " + base + r"=|function " + base + r"\b)"), has(r"\bno " + base + r" in \(")
    elif tool in ("type", "hash"):
        yes, no = has(r"^" + base + r" is (?:an? |/|hashed|aliased)"), has(r"(?<![\w-])" + base + r": not found")
    elif tool == "whereis":
        yes, no = has(r"^" + base + r":[ \t]*\S"), has(r"^" + base + r":[ \t]*$")
    elif tool == "dpkg":
        yes = has(r"^(?:Status: install ok installed|ii\s+" + base + r"(?::\S+)?\s)") and has(r"^(?:Package:|ii)\s+" + base + r"(?::\S+)?(?:\s|$)")
        no = has(r"(?:package [\x27`‘]?" + base + r"[\x27`’]? is not installed|no packages found matching " + base + r"(?:\s|$))", re.M | re.I)
    elif tool == "apt list":
        yes, no = has(r"^" + base + r"/"), False
    elif tool == "apt-cache policy":
        yes, no = has(r"^" + base + r":\n\s+Installed: (?!\(none\))"), has(r"^" + base + r":\n\s+Installed: \(none\)")
    elif tool.endswith(" show"):
        yes, no = has(r"^Name: " + base + r"\s*$", re.M | re.I), has(r"package\(s\) not found:.*(?<![\w-])" + base + r"(?![\w-])", re.I)
    elif tool.endswith(" list"):
        yes, no = has(r"^\S*" + base + r"\S*\s", re.M | re.I), False
    elif tool == "ls":
        yes, no = has(r"(?:^|\s)" + re.escape(prog) + r"(?:\s|$)"), has(r"cannot access [\x27‘]?" + re.escape(prog) + r"[\x27’]?: No such file or directory")
    else:
        yes, no = False, False  # test prints nothing
    return True if no else False if yes else None

def answers(argv, path=None):
    try:
        return subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3, text=True,
                              env=dict(os.environ, PATH=path) if path else None).stdout
    except Exception:
        return None

def looked(tool, prog, command, failed):
    """Whether the program is missing, by looking for it here: for a check whose output does not say. Where this shell cannot know
    (the command set a PATH or used a pip of its own), the command having failed is the only sign."""
    path = os.environ.get("MPH_PATH") or os.environ.get("PATH", "")
    if tool in ("which", "command -v", "type", "hash", "whereis"):
        if re.search(r"(?<![\w-])" + re.escape(prog) + r"\s*\(\s*\)", command):
            return False  # a function the command itself defines
        if re.search(r"(?<!\w)PATH=|/activate\b", command):
            return failed
        return answers([shutil.which("bash") or "/bin/bash", "-c", "type -- \"$1\" >/dev/null 2>&1 && echo here || echo gone", "_", os.path.expandvars(os.path.expanduser(prog))], path) == "gone\n"
    if tool in ("dpkg", "apt list", "apt-cache policy"):
        query = shutil.which("dpkg-query", path=path)
        got = answers([query, "-W", "-f=${db:Status-Status}\\n", prog]) if query else None
        return got is not None and "installed" not in got.split()
    if tool.startswith("a pip of its own"):
        return failed
    if tool.startswith("pip"):
        from importlib import metadata
        flat = lambda n: re.sub(r"[-_.]+", "-", n or "").lower()
        names = [flat(d.metadata["Name"]) for d in metadata.distributions()]
        return not any(flat(prog) in n if tool == "pip list" else flat(prog) == n for n in names)
    full = os.path.expandvars(os.path.expanduser(prog))
    return not (os.access(full, os.X_OK) if tool == "test -x" else os.path.lexists(full))

def missing_by_check(tool, prog, command, text, failed):
    told = said(tool, prog, text)
    if told is None and PROGRAM.match(prog):
        return looked(tool, prog, command, failed)
    return bool(told)

USER_BINS = ("~/.cargo/bin", "~/.local/bin", "~/bin", "~/go/bin", "/usr/local/go/bin", "~/.npm-global/bin", "~/.bun/bin", "~/.deno/bin")

def off_path(prog):
    """Where a program named without a path sits in a per-user bin folder, or None."""
    if "/" in prog or " " in prog:
        return None
    for d in USER_BINS:
        p = os.path.join(os.path.expanduser(d), prog)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None

def main():
    try:
        inp = json.loads(sys.stdin.read() or "{}")
    except Exception:
        return
    if inp.get("tool_name") != "Bash" or not in_container():
        return
    event = inp.get("hook_event_name") or "PostToolUse"
    command = (inp.get("tool_input") or {}).get("command") or ""
    resp = inp.get("tool_response")
    parts = []
    if isinstance(resp, dict):
        parts += [str(resp.get(k) or "") for k in ("stdout", "stderr", "output")]
    elif resp:
        parts.append(str(resp))
    parts.append(str(inp.get("error") or ""))
    text = "\n".join(parts)
    failed = event == "PostToolUseFailure" or bool(inp.get("error"))
    missing = []
    heads = viewing_only(command)
    for rx in SHELL_MISSING:
        missing += [m.group(1) for m in rx.finditer(text) if not stray_path(m) and PROGRAM.match(m.group(1)) and (not heads or m.group(1) in heads)]
    if not heads:
        missing += ["python module " + m.group(1) for m in NO_MODULE.finditer(text)]
    missing += [prog for tool, prog in checks(command) if missing_by_check(tool, prog, command, text, failed)]
    missing = list(dict.fromkeys(m.strip("\x27\"‘’") for m in missing if m))
    if not missing:
        return
    here = {m: off_path(m) for m in missing}
    here = {m: p for m, p in here.items() if p}
    missing = [m for m in missing if m not in here]
    note = "(Automatic notice from the user-level missing-program hook, ~/.claude/hooks/missing-program-hook.sh.)"
    msg = ""
    if here:
        msg = ("Installed, but not on this shell\x27s PATH: " + ", ".join(here.values()) + ". Do not install another copy: call it by that "
               "path, or run export PATH=\"" + ":".join(dict.fromkeys(os.path.dirname(p) for p in here.values())) + ":$PATH\" first. ")
        if not missing:
            msg += "This container has passwordless sudo, for a program that is not installed at all. "
    if missing:
        msg += ("Missing: " + ", ".join(missing) + ". This container has passwordless sudo - install what is missing "
           "(sudo apt-get install -y <package>, pip install <package>) rather than working around it or going without. ")
    msg += note
    print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext": msg}}))

try:
    main()
except Exception:
    pass
' 2>/dev/null
exit 0
