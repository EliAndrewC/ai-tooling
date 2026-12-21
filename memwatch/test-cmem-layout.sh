#!/bin/bash
# Tests for cmem's layout helpers (beside.py, disk-activity.py) on made-up data. Run: ./test-cmem-layout.sh
cd "$(dirname "$(readlink -f "$0")")" || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; bad=0
ok() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2', want '$3'"; bad=1; fi; }
has() { if grep -q -- "$2" <<< "$3"; then echo "PASS $1"; else echo "FAIL $1: no '$2'"; bad=1; fi; }
fake() {  # fake <read ms of the newest rows> <seconds ago of the newest row>: 12 min of rows, 10 s apart
  python3 - "$T" "$1" "$2" <<'P'
import sys,datetime as d
T,ms,ago=sys.argv[1],float(sys.argv[2]),int(sys.argv[3]);now=d.datetime.now()-d.timedelta(seconds=ago);files={}
for i in range(72,-1,-1):
    t=now-d.timedelta(seconds=10*i);files.setdefault(t.date(),[]).append(f"{t:%H:%M:%S}\t10\t100\t400\t{ms if i<6 else 1}\t300\t{ms*3}\t{ms if i<6 else 2}\t4")
for day,r in files.items(): open(f"{T}/sysmon-{day}.tsv","w").write("time\tdisk_secs\tdisk_read_mb\tdisk_write_mb\tdisk_read_ms\timage_write_mb\tdisk_write_ms\timage_read_ms\timage_write_ms\n"+"\n".join(r)+"\n")
P
}
export NO_COLOR=1
fake 35 2; o=$(./disk-activity.py "$T" diagram)
has "stall is named" "drive read .* 35 ms STALL" "$o"; has "write delay has its own levels" "drive write .* 105 ms STALL" "$o"
has "image delay apart" "diagram read .* 35 ms STALL" "$o"; ok "grouped by place: drive read, drive write, diagram read, diagram write" "$(./disk-activity.py "$T" diagram | grep -oE '(drive|diagram) (read|write)' | paste -sd,)" "drive read,drive write,diagram read,diagram write"
has "image write delay" "diagram write .* 4.0 ms good" "$o"; has "write rate" "40 MB/s" "$o"; has "image share" "(diagram 75%)" "$o"
ok "stall only at the right end" "$(grep 'drive read' <<< "$o" | grep -oE '▁+█+' | sed 's/▁//g' | wc -m)" "$([ 1 ] && echo 4)"
fake 12 2; o=$(./disk-activity.py "$T"); has "slow" "12 ms slow" "$o"; ok "no image, no image rows" "$(grep -c 'ms ' <<< "$o")" 2
cut -f1-6 "$T/sysmon-$(date +%F).tsv" > "$T/x" && mv "$T/x" "$T/sysmon-$(date +%F).tsv"; has "older rows still count" "drive read .* 12 ms slow" "$(./disk-activity.py "$T" diagram 2>&1)"
fake 1 300; has "stale log is said" "no recent figures" "$(./disk-activity.py "$T")"
has "no log" "no recent figures" "$(./disk-activity.py "$T/none")"
fake 35 2; ok "red in color" "$(NO_COLOR= ./disk-activity.py "$T" | grep -c '38;2;235;98;99')" 2
ok "side by side" "$(COLUMNS=20 ./beside.py $'ab\nc' xy ff gg | head -1)" "ab   xy"
ok "stacked when narrow" "$(COLUMNS=6 ./beside.py ab xy | paste -sd,)" "ab,,xy"
ok "odd block alone" "$(COLUMNS=20 ./beside.py ab xy zz | paste -sd,)" "ab   xy,,zz"
ok "color codes have no width" "$(COLUMNS=7 ./beside.py $'\e[31mab\e[0m' xy | wc -l)" 1
# Notes and warnings, through cmem itself with made-up RAM figures (needs the containers' slice, so a real host).
mem() { sed -E "s/^(MemAvailable: +)[0-9]+/\1$1/" /proc/meminfo > "$T/meminfo$1"; echo "$T/meminfo$1"; }
run() { CMEM_MEMINFO=$(mem "$1") CMEM_DESK_STALL=$2 CMEM_CONT_STALL=$3 ./cmem.sh > "$T/$4" 2>&1; }
run 4000000 0 0 could & run 6000000 8.2 0 waiting & run 1500000 0 0 out & run 15000000 0 0 fine & run 15000000 0 22 cont &
NO_COLOR= CMEM_TTY=1 COLUMNS=141 CMEM_MEMINFO=$(mem 1500001) CMEM_DESK_STALL=0 CMEM_CONT_STALL=0 ./cmem.sh > "$T/color" 2>&1 & wait
has "RAM could become the limit: a note" "NOTE: laptop RAM could become the limit" "$(cat "$T/could")"
has "desktop waits for RAM: a warning" "WARNING: laptop RAM is the bottleneck" "$(cat "$T/waiting")"
has "nearly out of RAM: a warning" "WARNING: the laptop is nearly out" "$(cat "$T/out")"
has "containers wait for RAM: a warning" "WARNING: the containers are short" "$(cat "$T/cont")"
ok "plenty of RAM: nothing said" "$(grep -cE '(NOTE|WARNING).*RAM' "$T/fine")" 0
# 2026-12-21: a fixed 12-wide name column ran a 13-letter name into its "(0.4 GB"; only bites while such a container runs.
ok "container name never runs into its (" "$(grep -cE '^ +[a-z][a-z0-9_.-]*\([0-9.]+ GB' "$T/fine")" 0
# Height: Eli's window is 141x41, and --watch must never scroll the top away (2026-12-21).
tall=$(printf 'top\n%s\n\nNOTE: a\n  WARNING: b\n' "$(seq 1 60)")
ok "fit: as tall as the window" "$(./fit-frame.py 41 <<< "$tall" | wc -l)" 40
ok "fit: top kept" "$(./fit-frame.py 41 <<< "$tall" | head -1)" "top"
ok "fit: warnings kept" "$(./fit-frame.py 41 <<< "$tall" | tail -2 | paste -sd,)" "NOTE: a,  WARNING: b"
has "fit: says what was cut" "lines below cut to fit" "$(./fit-frame.py 41 <<< "$tall")"
ok "fit: short frame untouched" "$(printf 'a\nb\n' | ./fit-frame.py 41 | paste -sd,)" "a,b"
ok "worst case fits 141x41 (all warnings)" "$(COLUMNS=141 CMEM_TTY=1 CMEM_MEMINFO=$(mem 1500002) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=22 ./cmem.sh 2>&1 | ./fit-frame.py 41 | wc -l | awk '{print ($1<=40)}')" 1
printf '199.99 199.99 199.99 9/999 99999\n' > "$T/loadavg"
ok "load in the hundreds keeps 141x41 side by side (no cut)" "$(COLUMNS=141 CMEM_TTY=1 CMEM_LOADAVG="$T/loadavg" CMEM_MEMINFO=$(mem 1500003) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=22 ./cmem.sh 2>&1 | wc -l | awk '{print ($1<=41)}')" 1
# One pie size (2026-12-21): a 2-row block and a 9-row block both get a 20-wide, 10-row pie.
pw() { NO_COLOR= COLUMNS=200 python3 ./pie.py 1:1 1:2 | sed 's/\x1b\[[0-9;]*m//g' | python3 -c "import sys; L=sys.stdin.read().split(chr(10))[1:]; print(len([l for l in L if l[:20].strip()]), max(len(l[:20].rstrip()) for l in L))"; }
ok "pie size: short block" "$(printf 'h\n@@1;a\n@@2;b\n' | pw)" "10 20"
ok "pie size: tall block" "$(printf 'h\n@@1;a\n@@2;b\nc\nd\ne\nf\ng\nh\ni\n' | pw)" "10 20"
ok "141 columns: everything side by side" "$(COLUMNS=141 CMEM_TTY=1 ./cmem.sh 2>&1 | grep -cE 'Laptop RAM:.*Claude containers|CPU \(.*Disk activity|Laptop disk.*Disk image')" 3
ok "a warning replaces the note" "$(grep -c 'could become' "$T/waiting")" 0
ok "warning is red" "$(grep -c $'\e\\[1;38;2;255;85;85mWARNING' "$T/color")" 1
ok "no shell errors" "$(cat "$T"/{could,waiting,out,fine,cont,color} | grep -c 'cmem.sh: line')" 0
exit $bad
