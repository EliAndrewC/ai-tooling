#!/bin/bash
# Tests suspects.py on a made-up process list (~1 s). Usage: ./test-suspects.sh
cd "$(dirname "$(readlink -f "$0")")" || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; fails=0
new() { rm -rf "${T:?}/p" "$T/s"; mkdir -p "$T/p" "$T/s/a"; : > "$T/s/a/cgroup.procs"; }
proc() { mkdir -p "$T/p/$1"; printf 'Name:\t%s\nPPid:\t%s\nRssAnon:\t%s kB\nRssShmem:\t0 kB\n' "$2" "$3" "$4" > "$T/p/$1/status"; echo "$1" >> "$T/s/a/cgroup.procs"; }
has() { o=$(SUSPECTS_PROC="$T/p" python3 -I suspects.py "$T/s"); if grep -qE "$2" <<< "$o"; then echo "ok    $1"; else echo "FAIL  $1: $o"; fails=1; fi; }
hasnt() { o=$(SUSPECTS_PROC="$T/p" python3 -I suspects.py "$T/s"); if grep -qE "$2" <<< "$o"; then echo "FAIL  $1: $o"; fails=1; else echo "ok    $1"; fi; }
new; proc 1 rustc 0 900000; for i in $(seq 100 140); do proc $i selftest $((i - 1)) 15000; done
has "a program that starts itself is named" " RUNAWAY: selftest has started itself 41 times in a row \(41 copies, 0.6 GB\)"
has "the biggest programs come first, added up" "By program: rustc x1 0.9 GB; selftest x41 0.6 GB\."
new; for i in $(seq 100 260); do proc $i worker 1 10000; done
has "many copies side by side" "LIKELY RUNAWAY: 161 copies of worker \(1.5 GB\)"
new; for i in $(seq 100 120); do proc $i rustc 1 400000; done; for i in $(seq 200 205); do proc $i bash $((i - 1)) 2000; done; for i in $(seq 300 500); do proc $i sleep 1 200; done
hasnt "ordinary builds, nested shells and many tiny sleeps are no runaway" "RUNAWAY"
new; proc 1 2.1.358 0 300000; proc 2 claude 0 300000; echo 99999 >> "$T/s/a/cgroup.procs"
has "Claude Code under its version number counts as claude; an ended process is skipped" "claude x2 0.6 GB"
new; for i in $(seq 100 120); do proc $i claude $((i - 1)) 90000; done
hasnt "Claude Code is never called a runaway" "RUNAWAY"
new; o=$(SUSPECTS_PROC="$T/p" python3 -I suspects.py "$T/s"); [ -z "$o" ] && echo "ok    no processes: no line" || { echo "FAIL  empty: $o"; fails=1; }
[ $fails = 0 ] && echo "all passed" || { echo failed; exit 1; }
