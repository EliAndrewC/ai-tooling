#!/bin/bash
# When does memwatch-events.sh let memguard kill? Fake slice folders, dry run, nothing real is touched.
# The cases run at the same time; ~8 s. Usage: ./test-memguard-gate.sh
cd "$(dirname "$(readlink -f "$0")")" || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
G=1073741824; CAP=$((11 * G)); fails=0
run() {  # run <name> <in use, MB> <active_file, MB> <stall %>
  local d="$T/$1" i=0 full=0 use=$(( $2 * 1048576 )) af=$(( $3 * 1048576 ))
  mkdir -p "$d/s" "$d/mw"
  echo $CAP > "$d/s/memory.max"; echo $((use + af)) > "$d/s/memory.current"; echo "oom_kill 0" > "$d/s/memory.events"
  printf 'anon %d\nactive_file %d\ninactive_file 0\nslab_reclaimable 0\nfile_mapped 0\n' $use $af > "$d/s/memory.stat"
  echo "full avg10=0 avg60=0 avg300=0 total=0" > "$d/s/memory.pressure"
  MEMWATCH_SLICE="$d/s" MEMWATCH_DIR="$d/mw" MEMWATCH_INTERVAL=3600 MEMGUARD_INTERVAL=1 MEMGUARD_DRY_RUN=1 \
    timeout 7 ./memwatch-events.sh > "$d/out" 2>&1 &
  local pid=$! t0; t0=$(date +%s%N)
  while kill -0 $pid 2>/dev/null; do  # total climbs in step with the clock, so the share is exact
    full=$(( ($(date +%s%N) - t0) / 1000 * $4 / 100 ))
    echo "full avg10=0 avg60=0 avg300=0 total=$full" > "$d/s/p.tmp"; mv "$d/s/p.tmp" "$d/s/memory.pressure"; sleep 0.05
  done
}
check() {  # check <name> <kill|refuse|quiet> <what>
  local o="$T/$1/out" got=quiet
  grep -q 'NOT killing' "$o" && got=refuse
  grep -q 'nothing to kill' "$o" && got=kill   # memguard.py ran; the fake slice has no processes
  if [ "$got" = "$2" ]; then echo "ok    $3"; else echo "FAIL  $3: want $2, got $got"; cat "$o"; fails=$((fails + 1)); fi
}
run near    10400  900 30 &   # within 1 GB of the cap
run early    9900   50 80 &   # the 2026-12-22 1:45 PM freeze
run cache    9900  900 80 &   # file cache left: a disk storm
run mild     9900   50 40 &   # no cache, but not badly stalled
run far      8000   50 80 &   # more than 2 GB below
run calm    10400   50  5 &
wait
check near  kill   "within 1 GB of the cap, 30% stalled: kills"
check early kill   "1.3 GB below, no file cache, 80% stalled: kills early"
check cache refuse "1.3 GB below, file cache left: refuses"
check mild  refuse "1.3 GB below, no file cache, 40% stalled: refuses"
check far   refuse "3 GB below: refuses"
check calm  quiet  "near the cap but 5% stalled: does nothing"
grep -q 'memguard: early:' "$T/early/out" && ! grep -q 'memguard: early:' "$T/near/out" && echo "ok    only the early case says why" || { echo "FAIL  early log line"; fails=$((fails + 1)); }
[ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
