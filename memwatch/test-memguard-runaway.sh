#!/bin/bash
# Does memguard.py kill a program that keeps starting itself, and only that? Real processes in a throwaway scope of their own (the
# only slice memguard is given), ~150 MB, ~15 s. Usage: ./test-memguard-runaway.sh
cd "$(dirname "$(readlink -f "$0")")" || exit 1
if [ -z "${IN_SCOPE:-}" ]; then
  exec env IN_SCOPE=1 timeout -k 5 90 systemd-run --user --scope --quiet -p MemoryMax=1500M -p TasksMax=400 "$(readlink -f "$0")"
fi
MG=$PWD/memguard.py; T=$(mktemp -d); mkdir "$T/mg"; fails=0; export T
CG=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
trap 'touch $T/stop; for p in $(cat $T/pids.* 2>/dev/null); do kill -9 $p 2>/dev/null; done; rm -rf "$T"' EXIT
ok() { if [ "$2" "$3" "$4" ]; then echo "ok    $1"; else echo "FAIL  $1: $2 $3 $4"; fails=1; fi; }
alive() { local n=0 p; for p in $(cat "$T/pids.$1" 2>/dev/null); do [ -d /proc/$p ] && ! grep -q '^State:.Z' /proc/$p/status 2>/dev/null && n=$((n + 1)); done; echo $n; }
# self.py NAME MAX [n]: holds 4 MB, then starts itself with the same arguments; MAX copies at most, one every 0.1 s
cat > "$T/self.py" <<'P'
import os, subprocess, sys, time
t, name, most = os.environ["T"], sys.argv[1], int(sys.argv[2])
f = f"{t}/pids.{name}"; open(f, "a").write(f"{os.getpid()}\n"); hold = b"x" * 4_000_000
time.sleep(0.1)
if len(open(f).read().split()) < most and not os.path.exists(t + "/stop"):
    subprocess.Popen([sys.executable, *sys.argv])
time.sleep(80)
P
cp "$(readlink -f /usr/bin/python3)" "$T/claude"
guard() { python3 "$MG" --slice "$CG" --dir "$T/mg" --stall 30 --ws 1000000000 "$@" > "$T/out" 2>&1; }

"$T/claude" "$T/self.py" decoy 16 &                        # Claude Code by name, 16 in a row: must never be touched
python3 "$T/self.py" short 6 &                             # only 6 in a row
python3 -c 'import os,sys,time; open(os.environ["T"]+"/pids.big","w").write(f"{os.getpid()}\n"); x=b"x"*30_000_000; time.sleep(80)' &
sleep 4
guard --dry-run; ok "a claude started 16 times in a row is no runaway; the biggest process is picked" "$(grep -c 'runaway\|claude' <(head -1 "$T/out"))" = 0
PY=$(python3 -c 'import sys; print(sys.executable)')
"$PY" "$T/self.py" loop 150 &                              # still growing when memguard runs; same argv[0] as its copies
sleep 3.5; before=$(alive loop); ok "the runaway is growing" "$before" -ge 12
guard; sleep 1; ok "every copy is gone, also those started meanwhile" "$(alive loop)" = 0
n=$(wc -w < "$T/pids.loop"); ok "and it stopped early, not at its own limit ($n of 150)" "$n" -lt 140
ok "the claude processes live" "$(alive decoy)" = 16
ok "the short chain lives" "$(alive short)" = 6
ok "the biggest process lives" "$(alive big)" = 1
ok "the notice calls it a program that kept starting itself" "$(grep -c 'kept starting itself' "$T"/mg/events/1.txt)" = 1
guard; sleep 0.3; ok "without a runaway the biggest process goes, as before" "$(alive big)" = 0
ok "and still no claude" "$(alive decoy)" = 16
[ $fails = 0 ] && echo "all passed" || { cat "$T/out"; echo failed; exit 1; }
