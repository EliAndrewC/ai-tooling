#!/usr/bin/env bash
# test-missing-program-hook.sh - the self-test of missing-program-hook.sh (diagram feature 301, FR-026).
# Every listed form fires in a container, on both payload kinds and on every repetition; a found program, an unrelated
# failure, and every miss on the host stay silent. Run directly, or by the diagram repository's `make hooks-test`.
set -uo pipefail
HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/missing-program-hook.sh"
pass=0; fail=0
CT=$(mktemp -d); HOST=$(mktemp -d); BIN=$(mktemp -d); trap 'rm -rf "$CT" "$HOST" "$BIN"' EXIT
# The PATH the hook looks on where a check's output does not answer: `here` is a program and a package there, pandoc is neither.
printf '#!/bin/sh\n' > "$BIN/here"; chmod +x "$BIN/here"
printf '#!/bin/sh\nfor p; do :; done\n[ "$p" = here ] && printf "installed\\n"\n' > "$BIN/dpkg-query"; chmod +x "$BIN/dpkg-query"
mkdir -p "$BIN/py/here-1.dist-info" && printf 'Name: here\nVersion: 1\n' > "$BIN/py/here-1.dist-info/METADATA"
mkdir -p "$CT/run" && : > "$CT/run/.containerenv"
mkdir -p "$HOST/proc/1" && echo "0::/user.slice" > "$HOST/proc/1/cgroup"

payload() {  # event command output -> JSON
  python3 -c 'import json,sys; ev,cmd,out=sys.argv[1:4]
d={"hook_event_name":ev,"tool_name":"Bash","tool_input":{"command":cmd},"session_id":"t"}
if ev=="PostToolUseFailure": d["error"]=out
else: d["tool_response"]={"stdout":out,"stderr":"","interrupted":False}
print(json.dumps(d))' "$1" "$2" "$3"
}
run() {  # root container_env event command output
  payload "$3" "$4" "$5" | MPH_ROOT="$1" MPH_CONTAINER_ENV="$2" MPH_PATH="$BIN" PYTHONPATH="$BIN/py" bash "$HOOK"
}
expect() {  # want(fire|silent) label root env event command output
  local want=$1 label=$2; shift 2
  local out; out=$(run "$@")
  local got=silent; [ -n "$out" ] && got=fire
  if [ "$got" = "$want" ] && { [ "$got" = silent ] || grep -q 'passwordless sudo' <<<"$out"; }; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); printf 'FAIL [%s] want %s got %s: %s\n' "$label" "$want" "$got" "$out"
  fi
}

# Each case: command@@output (both events are tried for every firing case; F: marks a failure-only case - a
# command that exits 0 on success, so its "no" can only arrive as a failure).
FIRING=(
  "resvg x.svg@@Exit code 127
bash: line 1: resvg: command not found"
  "foo --version@@Exit code 127
/bin/bash: foo: command not found"
  "sh -c bar@@Exit code 127
sh: 1: bar: not found"
  "env baz@@Exit code 127
env: 'baz': No such file or directory"
  "rg foo src@@Exit code 127
bash: rg: command not found"
  "which git-filter-repo@@Exit code 1"
  "command -v pandoc@@Exit code 1"
  "type pandoc@@Exit code 1
bash: type: pandoc: not found"
  "hash pandoc@@Exit code 1
bash: hash: pandoc: not found"
  "whereis pandoc@@pandoc:"
  "dpkg -s pandoc@@Exit code 1
dpkg-query: package 'pandoc' is not installed and no information is available"
  "dpkg -l pandoc@@Exit code 1
dpkg-query: no packages found matching pandoc"
  "apt list --installed pandoc@@Listing..."
  "apt-cache policy pandoc@@pandoc:
  Installed: (none)
  Candidate: 3.1"
  "pip show shapely2@@WARNING: Package(s) not found: shapely2"
  "python3 -m pip show shapely2@@WARNING: Package(s) not found: shapely2"
  "pip list | grep -i shapely2@@Exit code 1"
  "python3 -c 'import yaml'@@Exit code 1
ModuleNotFoundError: No module named 'yaml'"
  "F:test -x /usr/bin/pandoc@@Exit code 1"
  "F:[ -x /usr/local/bin/pandoc ] && echo ok@@Exit code 1"
  "ls /usr/bin/pandoc@@Exit code 2
ls: cannot access '/usr/bin/pandoc': No such file or directory"
  "which pandoc; echo done@@done"
)
for case in "${FIRING[@]}"; do
  cmd=${case%%@@*}; out=${case#*@@}; evs="PostToolUse PostToolUseFailure"
  case $cmd in F:*) cmd=${cmd#F:}; evs=PostToolUseFailure ;; esac
  for ev in $evs; do
    expect fire "$cmd ($ev)" "$CT" "" "$ev" "$cmd" "$out"
    expect fire "$cmd ($ev, again)" "$CT" "" "$ev" "$cmd" "$out"     # every time, no once-per-session limit
    expect silent "$cmd ($ev, host)" "$HOST" "" "$ev" "$cmd" "$out"  # the host: no markers, no notice
  done
done
# A check whose answer is redirected, piped on or thrown away (2026-12-24, S1321): the hook looks for the program itself, so a
# missing one is noted by name alone, on success as on failure, and one that is here is not.
only() { # event command output want-names ("" for no note)
  local out names; out=$(run "$CT" "" "$1" "$2" "$3")
  names=$(sed -n 's/.*Missing: \(.*\)\. This container has passwordless sudo.*/\1/p' <<<"$out")
  if [ "$names" = "$4" ] && { [ -n "$4" ] || [ -z "$out" ]; }; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL [$2 ($1)] want '$4' got: $out"; fi
}
HIDDEN=(
  "command -v @ >/dev/null && echo yes" "command -v @ > /dev/null 2>&1" "command -v @ &>/dev/null; echo done" "which @ 2>/dev/null | head -1"
  "if ! command -v @ >/dev/null 2>&1; then echo no; fi" "(cd /tmp && which @)" "type @ 2>/dev/null" "type @ >/dev/null 2>&1 || true" "hash @ 2>/dev/null || true"
  "whereis @ >/tmp/w" "dpkg -s @ 2>/dev/null" "dpkg -l @ 2>/dev/null | tail -1" "apt list --installed @ 2>/dev/null >/tmp/l"
  "apt-cache policy @ >/dev/null" "pip show @ >/dev/null 2>&1 || true" "python3 -m pip show @ 2>/dev/null"
  "pip list 2>/dev/null | grep -i @ >/dev/null" "which @ # is it here" "for t in @; do command -v \$t >/dev/null || true; done"
  "for t in @; do echo \"\${t}\"; command -v \"\${t}\" >/dev/null; done"
)
for cmd in "${HIDDEN[@]}"; do
  for ev in PostToolUse PostToolUseFailure; do only $ev "${cmd//@/pandoc}" "" pandoc; only $ev "${cmd//@/here}" "" ""; done
done
for ev in PostToolUse PostToolUseFailure; do
  only $ev "ls /usr/bin/no-such-prog 2>/dev/null" "" /usr/bin/no-such-prog
  only $ev "ls /usr/bin/env 2>/dev/null" "" ""
  only $ev "ls -la /usr/bin/no-such-prog" "-rwxr-xr-x 1 root root 9 Dec 1 10:00 /usr/bin/no-such-prog" ""  # the listing answers
  only $ev "ls; echo ==; cat hook-test.sh" "bash: foo: command not found" ""                   # text printed, no failure
  only $ev "git -C /x diff --stat; git log -1" "+bash: foo: command not found
bash: foo: command not found" ""
  only $ev "git commit -m x" "bash: foo: command not found" foo                                # a git hook may lack one
  only $ev "make notes" "  the words \"No module named x\" and \"ModuleNotFoundError: No module named 'y'\"" ""
  only $ev "python3 -m resvg2" "/usr/bin/python3: No module named resvg2" "python module resvg2"
  only $ev "pytest" "E   ModuleNotFoundError: No module named 'resvg2'" "python module resvg2"
  only $ev "echo \$(foo)" "bash: line 1: foo: command not found" foo
  only $ev "test -x /usr/bin/no-such-prog; echo done" "done" /usr/bin/no-such-prog
  only $ev "[ -x /usr/bin/env ] && make x" "x failed" ""
  only $ev "for t in here pandoc resvg2; do command -v \$t >/dev/null || echo \"\$t missing\"; done" "pandoc missing
resvg2 missing" "pandoc, resvg2"
  only $ev "for t in pandoc; do echo \$t; command -v \$t; done" "pandoc" pandoc                 # its name echoed is no answer
  only $ev "which \$prog >/dev/null" "" ""                                                    # a name the hook cannot know
  only $ev "helper() { :; }; command -v helper >/dev/null" "" ""                              # a function of the command's own
  only $ev "command -v cd >/dev/null && command -v if >/dev/null" "" ""                       # a builtin, a keyword
  only $ev "wc -c <t.txt" "bash: line 1: t.txt: No such file or directory" ""
  only $ev "for f in a b; do wc -c < \$f.txt; done" "/bin/bash: line 1: a.txt: No such file or directory
/bin/bash: line 1: b.txt: No such file or directory" ""
  only $ev "bash go.sh" "bash: go.sh: No such file or directory" ""
  only $ev "/usr/local/bin/resvg2 x" "bash: line 1: /usr/local/bin/resvg2: No such file or directory" /usr/local/bin/resvg2
  only $ev "apt-cache policy here pandoc" "here:
  Installed: 1.0
pandoc:
  Installed: (none)" pandoc                                                                   # the one that is here is not named with it
  only $ev "pip show here shapely2" "WARNING: Package(s) not found: shapely2
Name: here" shapely2
done
# Where this shell cannot know - a PATH the command set, a pip of its own - the command having failed is the only sign.
only PostToolUse ". v/bin/activate && command -v pandoc >/dev/null && echo ok" "ok" ""
only PostToolUseFailure "export PATH=/x:\$PATH; command -v pandoc >/dev/null" "Exit code 1" pandoc
only PostToolUse "v/bin/pip show pandoc >/dev/null; echo ok" "ok" ""
only PostToolUseFailure "v/bin/pip show pandoc >/dev/null" "Exit code 1" pandoc

# The container detected by the environment alone, and by cgroup.
expect fire "env-detected" "$HOST" "podman" PostToolUseFailure "which pandoc" "Exit code 1"
mkdir -p "$CT/cg/proc/1" && echo "0::/libpod_parent/x" > "$CT/cg/proc/1/cgroup"
expect fire "cgroup-detected" "$CT/cg" "" PostToolUseFailure "which pandoc" "Exit code 1"

SILENT=(
  "make append LINE='| a | which south side the survey counted; size | b |'@@appended"
  "cat >> notes.md <<'EOF'
which writes no attempt line until this feature lands.
type a word here; hash it out
EOF@@"
  "which git@@/usr/bin/git"
  "command -v python3@@/usr/bin/python3"
  "command -v cd@@cd"
  "type ls@@ls is /usr/bin/ls"
  "whereis git@@git: /usr/bin/git /usr/share/man/man1/git.1.gz"
  "dpkg -s resvg@@Package: resvg
Status: install ok installed"
  "apt list --installed resvg@@Listing...
resvg/now 0.38 amd64 [installed]"
  "pip show shapely@@Name: shapely
Version: 2.0"
  "pip list | grep -i shapely@@shapely   2.0.6"
  "ls /usr/bin/git@@/usr/bin/git"
  "ls missing.txt@@ls: cannot access 'missing.txt': No such file or directory"
  "echo hi > /tmp/nodir/out.log@@bash: line 1: /tmp/nodir/out.log: No such file or directory"
  "sed -n 38,46p test-missing-program-hook.sh@@env: 'baz': No such file or directory"
  "grep -r foo src@@Exit code 1"
  "make test@@Exit code 2
FAILED tests/test_x.py::test_y"
  "cat notes.txt@@the phrase command not found appears in prose here"
)
for case in "${SILENT[@]}"; do
  cmd=${case%%@@*}; out=${case#*@@}
  for ev in PostToolUse PostToolUseFailure; do
    expect silent "$cmd ($ev)" "$CT" "" "$ev" "$cmd" "$out"
  done
done
# Not Bash: silent.
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{},"tool_response":"bash: x: command not found"}' \
  | MPH_ROOT="$CT" MPH_CONTAINER_ENV="" bash "$HOOK" | grep -q . && { fail=$((fail+1)); echo "FAIL [non-Bash tool fired]"; } || pass=$((pass+1))

# A program in a per-user folder off the PATH (2026-12-22): its path and the sudo reminder, no install advice; a really missing one beside it still gets it.
FH=$(mktemp -d); mkdir -p "$FH/.cargo/bin"; printf '#!/bin/sh\n' > "$FH/.cargo/bin/cargo"; chmod +x "$FH/.cargo/bin/cargo"; : > "$FH/.cargo/bin/rustc"
says() { # label want-regex unwanted-regex command output
  local out; out=$(HOME="$FH" run "$CT" "" PostToolUseFailure "$4" "$5")
  if grep -qE "$2" <<<"$out" && ! grep -qE "$3" <<<"$out"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL [$1]: $out"; fi
}
says "cargo in ~/.cargo/bin" "not on this shell.*$FH/.cargo/bin/cargo.*passwordless sudo" "Missing:|install what" "cargo build" "Exit code 127
bash: line 1: cargo: command not found"
says "which cargo" "$FH/.cargo/bin/cargo.*passwordless sudo" "Missing:|install what" "which cargo" "Exit code 1"
says "one here, one missing" "$FH/.cargo/bin/cargo.*Missing: pandoc\\." "Missing: [^.]*cargo" "which cargo pandoc" "Exit code 1"
says "a file that is not executable is no program" "Missing: rustc" "not on this shell" "rustc -V" "Exit code 127
bash: rustc: command not found"
rm -rf "$FH"
printf 'missing-program-hook: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
