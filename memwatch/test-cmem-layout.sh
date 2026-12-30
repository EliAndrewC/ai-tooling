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
export NO_COLOR=1 CMEM_EXT=/none
fake 35 2; o=$(./disk-activity.py "$T" diagram)
has "stall is named" "drive read .* 35 ms STALL" "$o"; has "write delay has its own levels" "drive write .* 105 ms STALL" "$o"
has "image delay apart" "diagram read .* 35 ms STALL" "$o"; ok "grouped by place: drive read, drive write, diagram read, diagram write" "$(./disk-activity.py "$T" diagram | grep -oE '(drive|diagram) (read|write)' | paste -sd,)" "drive read,drive write,diagram read,diagram write"
has "image write delay" "diagram write .* 4.0 ms good" "$o"; has "write rate" "40 MB/s" "$o"; has "image share" "(diagram 75%)" "$o"
ok "stall only at the right end" "$(grep 'drive read' <<< "$o" | grep -oE '▁+█+' | sed 's/▁//g' | wc -m)" "$([ 1 ] && echo 4)"
fake 12 2; o=$(./disk-activity.py "$T"); has "slow" "12 ms slow" "$o"; ok "no image, no image rows" "$(grep -c 'ms ' <<< "$o")" 2
cut -f1-6 "$T/sysmon-$(date +%F).tsv" > "$T/x" && mv "$T/x" "$T/sysmon-$(date +%F).tsv"; has "older rows still count" "drive read .* 12 ms slow" "$(./disk-activity.py "$T" diagram 2>&1)"
# The external drive (2026-12-29): rows only while it is mounted; "/" stands in for its mount point.
fake 1 2; f="$T/sysmon-$(date +%F).tsv"; sed -i '1s/$/\text_read_mb\text_write_mb\text_read_ms\text_write_ms/; 2,$s/$/\t50\t300\t0.4\t2.5/' "$f"
o=$(CMEM_EXT=/ ./disk-activity.py "$T" diagram); has "external delays" "ext. write .* 2.5 ms good" "$o"; has "external speed and space as text" "ext. drive .*writes 30, reads 5 MB/s; [0-9]* GB free" "$o"
ok "external unplugged: no rows" "$(CMEM_EXT=/none ./disk-activity.py "$T" diagram | grep -c 'ext\.')" 0
fake 1 2; has "external just plugged in: said" "ext. drive .*no figures yet" "$(CMEM_EXT=/ ./disk-activity.py "$T" diagram)"
# The write limit (2026-12-29): an image write far slower than the drive's own is held by it, only while the limit is on.
echo '259:0 rbps=max wbps=60000000 riops=max wiops=max' > "$T/on"; echo '259:0 rbps=max wbps=max riops=max wiops=max' > "$T/off"
slowimg() { fake 1 2; for g in "$T"/sysmon-*.tsv; do awk -F'\t' -v OFS='\t' -v d="$1" 'FNR>1{$7=d;$9=513}1' "$g" > "$T/x" && mv "$T/x" "$g"; done; }
slowimg 0.3; o=$(CMEM_IOMAX="$T/on" ./disk-activity.py "$T" diagram); has "held by the limit" "diagram write .* 513 ms limit" "$o"; has "limit explained" "blue: held by the write limit" "$o"
o=$(CMEM_IOMAX="$T/off" ./disk-activity.py "$T" diagram); has "limit off: a stall" "diagram write .* 513 ms STALL" "$o"; ok "limit off: not explained" "$(grep -c 'write limit' <<< "$o")" 0
slowimg 300; o=$(CMEM_IOMAX="$T/on" ./disk-activity.py "$T" diagram); has "slow drive under the limit: a stall" "diagram write .* 513 ms STALL" "$o"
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
# "could": available must sit between the 2 GB warning and the lower of 3 GB and what the cap still lets the containers take, which moves with
# their use (2026-12-21: a fixed 4 GB failed while they were near the cap). Middle of that range, in kB; none = skip.
. ./memlib.sh; SL="${MEMWATCH_SLICE:-/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/claude.slice/claude-containers.slice}"
CAPB=0; for f in memory.max memory.high; do v=$(cat "$SL/$f" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] && { CAPB=$v; break; }; done  # as cmem
LEFTK=$(( ( CAPB - $(inuse "$SL") ) / 1024 )); COULD=$(( (2097152 + (LEFTK < 3145728 ? LEFTK : 3145728)) / 2 ))
run $COULD 0 0 could & run 6000000 8.2 0 waiting & run 1500000 0 0 out & run 15000000 0 0 fine & run 3250000 0 0 idle & run 15000000 0 22 cont &
NO_COLOR= CMEM_TTY=1 COLUMNS=141 CMEM_MEMINFO=$(mem 1500001) CMEM_DESK_STALL=0 CMEM_CONT_STALL=0 ./cmem.sh > "$T/color" 2>&1 & wait
if (( LEFTK > 2097152 + 262144 )); then
  has "RAM getting low: a note" "NOTE: laptop RAM is getting low" "$(cat "$T/could")"
else
  echo "SKIP RAM getting low: the containers have only $((LEFTK / 1024)) MB left under their cap (needs over 2.25 GB)"
fi
has "desktop waits for RAM: a warning" "WARNING: laptop RAM is the bottleneck" "$(cat "$T/waiting")"
has "nearly out of RAM: a warning" "WARNING: the laptop is nearly out" "$(cat "$T/out")"
has "containers wait for RAM: a warning" "WARNING: the containers are short" "$(cat "$T/cont")"
ok "over 3 GB available: nothing said, however much the cap still allows" "$(grep -cE '(NOTE|WARNING): .*laptop' "$T/idle")" 0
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
ok "worst case fits 141x41 (all warnings, external drive in)" "$(CMEM_EXT=/ COLUMNS=141 CMEM_TTY=1 CMEM_MEMINFO=$(mem 1500002) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=22 ./cmem.sh 2>&1 | ./fit-frame.py 41 | wc -l | awk '{print ($1<=40)}')" 1
printf '199.99 199.99 199.99 9/999 99999\n' > "$T/loadavg"
ok "load in the hundreds keeps 141x41 side by side (no cut)" "$(CMEM_EXT=/ COLUMNS=141 CMEM_TTY=1 CMEM_LOADAVG="$T/loadavg" CMEM_MEMINFO=$(mem 1500003) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=22 ./cmem.sh 2>&1 | wc -l | awk '{print ($1<=41)}')" 1
# 2026-12-23: that passed only while the real log's delays were short; a load over 100 beside a 3-digit "(838)" made 142 columns.
fake 1234 2; o=$(CMEM_EXT=/ COLUMNS=141 CMEM_TTY=1 CMEM_LOADAVG="$T/loadavg" CMEM_SYSMON_LOGS="$T" ./cmem.sh 2>&1)
ok "141 columns: load in the hundreds beside 4-digit delays" "$(grep -cE 'CPU \(.*Disk activity' <<< "$o")" 1
has "a load of 100 or more has no decimals" "load 200 200 200" "$o"
# One pie size (2026-12-21): a 2-row block and a 9-row block both get a 20-wide, 10-row pie.
pw() { NO_COLOR= COLUMNS=200 python3 ./pie.py 1:1 1:2 | sed 's/\x1b\[[0-9;]*m//g' | python3 -c "import sys; L=sys.stdin.read().split(chr(10))[1:]; print(len([l for l in L if l[:20].strip()]), max(len(l[:20].rstrip()) for l in L))"; }
ok "pie size: short block" "$(printf 'h\n@@1;a\n@@2;b\n' | pw)" "10 20"
ok "pie size: tall block" "$(printf 'h\n@@1;a\n@@2;b\nc\nd\ne\nf\ng\nh\ni\n' | pw)" "10 20"
ok "141 columns: everything side by side" "$(CMEM_EXT=/ COLUMNS=141 CMEM_TTY=1 ./cmem.sh 2>&1 | grep -cE 'Laptop RAM:.*Claude containers|CPU \(.*Disk activity|Laptop disk.*Disk image')" 3
ok "a warning replaces the note" "$(grep -c 'could become' "$T/waiting")" 0
ok "warning is red" "$(grep -c $'\e\\[1;38;2;255;85;85mWARNING' "$T/color")" 1
ok "no shell errors" "$(cat "$T"/{could,waiting,out,fine,cont,color} | grep -c 'cmem.sh: line')" 0
# One Python process a run (render.py, 2026-12-21; it was seven, ~0.7 of 2.1 CPU-seconds), its job folder removed after.
mkdir -p "$T/shim"; printf '#!/bin/sh\necho x >> "%s/pystarts"\nexec /usr/bin/python3 "$@"\n' "$T" > "$T/shim/python3"; chmod +x "$T/shim/python3"
# The run's own folder, by name: counting all of them failed when Eli's `cmem --watch` ran beside the test (2026-12-29).
printf '#!/bin/sh\nd=$(/usr/bin/mktemp "$@") || exit 1\necho "$d" | tee -a "%s/made"\n' "$T" > "$T/shim/mktemp"; chmod +x "$T/shim/mktemp"
rm -f "$T/pystarts" "$T/made"
PATH="$T/shim:$PATH" NO_COLOR= COLUMNS=141 CMEM_TTY=1 ./cmem.sh > "$T/one" 2>&1
ok "one python start a run" "$(wc -l < "$T/pystarts")" 1
has "job folder made" "/cmem\\." "$(cat "$T/made")"; ok "job folder removed" "$(while read -r d; do [ -e "$d" ] && echo "$d"; done < "$T/made")" ""
rm "$T/shim/mktemp"
has "pies still drawn" "●" "$(cat "$T/one")"
has "disk graphs still drawn" "drive read" "$(cat "$T/one")"
ok "CMEM_FIT_ROWS fits the frame (what --watch sets)" "$(COLUMNS=141 CMEM_TTY=1 CMEM_FIT_ROWS=20 CMEM_MEMINFO=$(mem 1500004) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=22 ./cmem.sh 2>&1 | wc -l | awk '{print ($1<=20)}')" 1
has "a fitted frame keeps its warnings" "WARNING: laptop RAM is the bottleneck" "$(COLUMNS=141 CMEM_TTY=1 CMEM_FIT_ROWS=20 CMEM_MEMINFO=$(mem 1500005) CMEM_DESK_STALL=8.2 CMEM_CONT_STALL=0 ./cmem.sh 2>&1)"
ok "no pies without color: no swatches" "$(NO_COLOR=1 COLUMNS=141 ./cmem.sh 2>&1 | grep -c '●')" 0
# Container names cached (2026-12-21): podman ps only when a scope id is not in the cache.
printf '#!/bin/sh\necho x >> "%s/podmans"\nexec /usr/bin/podman "$@"\n' "$T" > "$T/shim/podman"; chmod +x "$T/shim/podman"
rm -f "$T/podmans" "$T/names.tsv"
PATH="$T/shim:$PATH" CMEM_NAMES_CACHE="$T/names.tsv" ./cmem.sh > "$T/n1" 2>&1
PATH="$T/shim:$PATH" CMEM_NAMES_CACHE="$T/names.tsv" ./cmem.sh > "$T/n2" 2>&1
ok "podman asked once, then the cache" "$(wc -l < "$T/podmans")" 1
ok "cached names: same container lines" "$(grep -cE '^    [a-z]' "$T/n2")" "$(grep -cE '^    [a-z]' "$T/n1")"
sed -i '1s/^[0-9a-f]/0/' "$T/names.tsv"  # a container the cache doesn't know: asks podman again
PATH="$T/shim:$PATH" CMEM_NAMES_CACHE="$T/names.tsv" ./cmem.sh > "$T/n3" 2>&1
ok "an unknown id asks podman again" "$(wc -l < "$T/podmans")" 2
# A container podman doesn't list (a hung start, 2026-12-29; here podman's first line is hidden): asked every 2 minutes, not every refresh.
printf '#!/bin/sh\necho x >> "%s/podmans"\n/usr/bin/podman "$@" | tail -n +2\n' "$T" > "$T/shim/podman"; rm -f "$T/podmans" "$T/names.tsv"
un() { PATH="$T/shim:$PATH" CMEM_NAMES_CACHE="$T/names.tsv" ./cmem.sh > "$T/u" 2>&1; }
un; un; ok "a container unknown to podman: asked once" "$(wc -l < "$T/podmans")" 1
has "shown by its short id" "^    [0-9a-f]\{12\} " "$(cat "$T/u")"
touch -d '5 minutes ago' "$T/names.tsv"; un; ok "asked again after 2 minutes" "$(wc -l < "$T/podmans")" 2
exit $bad
