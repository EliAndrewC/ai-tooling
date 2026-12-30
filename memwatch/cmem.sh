#!/bin/bash
# cmem: how the Claude containers and the laptop are doing: memory against the containers' cap, CPU, disk.
# Uses the same measure as memwatch (memlib.sh: in use = memory.current less file and dentry/inode
# caches the kernel frees on demand; mapped program code counts as in use), so
# "left before warning" matches when sessions get the LOW MEMORY WARNING. Also shows the laptop's
# own free RAM, since the containers can't use more than the host has. No root needed.
# CPU section: share of the whole laptop's CPU over the ~1 s this script runs, and how much of the last 10 s
# something had to wait for CPU or disk (PSI "some"). Containers waiting for CPU is normal: they have a low
# weight so the desktop goes first. The desktop waiting is what makes the laptop feel slow.
# Disk section: live df, plus per-container sizes and their 1 h / 1 day change from cdisk-scan.sh's
# cache (user timer cdisk-scan.timer; a live du of a big container layer takes minutes).
#   cmem                   one snapshot
#   cmem --watch [SECS]    refresh every SECS s (default 10; -w works too), Ctrl-C to stop.
#                          The terminal's title is "cmem" meanwhile and goes back afterwards.
#   cmem --no-pie ...      without the pie charts and colors (also NO_COLOR=1, or when output isn't a terminal)
# Layout, two blocks to a row when the terminal is wide enough (~140 columns), else one under the other (beside.py):
#   laptop RAM without the containers | containers' RAM;  CPU | disk activity;  laptop disk | disk image (~/l7r/diagram).
# Each but disk activity has a pie at the left of its rows (pie.py); a ● on a row is its slice. Disk activity
# (disk-activity.py) graphs the last 10 minutes from sysmon's log (CMEM_SYSMON_LOGS, default ~/this-laptop/docs/memory/logs).
set -u
[ "${1:-}" = "--no-pie" ] && { export CMEM_NO_PIE=1; shift; }
if [ "${1:-}" = "-w" ] || [ "${1:-}" = "--watch" ]; then
  secs=${2:-10}
  [[ "$secs" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "cmem: --watch takes seconds, e.g. cmem --watch 5" >&2; exit 2; }
  # Our own loop, not watch(1): Ubuntu 22.04's watch (procps 3.3.17) can't pass the pies' 24-bit color.
  # Each frame is drawn over the last one, then the rest of the screen is cleared, so it doesn't flicker.
  if [ -t 1 ]; then
    # Push the current title on the terminal's title stack (XTPUSHTITLE), set ours; switch to the alternate
    # screen (as watch did) with the cursor hidden. All undone on exit.
    printf '\e[22;0t\e]0;cmem\a'; tput smcup; tput civis
    trap 'tput cnorm; tput rmcup; printf "\e[23;0t"' EXIT
    trap 'exit 130' INT TERM
  fi
  while :; do
    # The window's size from the terminal itself: `tput lines` inside $( ) can fall back to 24 (2026-12-21).
    read -r rows cols < <(stty size </dev/tty 2>/dev/null) || true
    # Cut to the window's height (fit-frame.py, run inside render.py): a taller frame scrolls the RAM sections off the top.
    frame=$(COLUMNS=${cols:-$(tput cols 2>/dev/null || echo 80)} CMEM_TTY=1 CMEM_FIT_ROWS=${rows:-41} "$0" 2>&1)
    printf '\e[H%s\e[K\e[J' "${frame//$'\n'/$'\e[K\n'}"
    sleep "$secs"
  done
fi

U=$(id -u)
SLICE="${MEMWATCH_SLICE:-/sys/fs/cgroup/user.slice/user-$U.slice/user@$U.service/claude.slice/claude-containers.slice}"
MEMINFO="${CMEM_MEMINFO:-/proc/meminfo}"  # CMEM_MEMINFO, CMEM_DESK_STALL, CMEM_CONT_STALL: made-up figures for the tests
WARN_BELOW=$(( ${MEMWATCH_WARN_BELOW_CAP_MB:-1024} * 1048576 ))

gb() {  # bytes -> "%5.1f" GB, rounded half up; no awk (it was ~16 awk processes a run)
  local b=$1 sign=""; (( b < 0 )) && { sign=-; b=$(( -b )); }
  local t=$(( (b * 10 + 536870912) / 1073741824 )); printf '%5s' "$sign$((t / 10)).$((t % 10))"
}
. "$(dirname "$(readlink -f "$0")")/memlib.sh"  # inuse <cgroup dir>
claudes() {  # "3 sessions" or "3 sessions + 2 headless": claude processes in a cgroup tree.
  # Sessions Eli started run in a terminal; ones a script launched (claude -p) have no tty.
  # Builtin reads only: a $(cat) per process forked ~1,100 times a run, 2 of cmem's 6 CPU-seconds (2026-12-21).
  local i=0 h=0 p rest comm
  for p in $(cat $(find "$1" -name cgroup.procs 2>/dev/null) 2>/dev/null); do
    comm=""; { read -r comm < /proc/$p/comm; } 2>/dev/null
    [ "$comm" = claude ] || continue
    { read -r rest < /proc/$p/stat; } 2>/dev/null || continue
    rest=${rest##*) }
    set -- $rest  # $5 is tty_nr; 0 means no controlling terminal
    if [ "${5:-0}" != 0 ]; then i=$((i + 1)); else h=$((h + 1)); fi
  done
  echo "$i session$( ((i == 1)) || echo s)$( ((h)) && echo " + $h headless")"
}

if [ ! -d "$SLICE" ]; then
  echo "No containers slice ($SLICE); no containers running?"; exit 1
fi

# First CPU sample; the second is taken at the CPU section, at least 1 s later.
scopes() { local d; for d in "$SLICE"/libpod-*.scope; do case "$d" in */libpod-conmon-*) ;; *) [ -d "$d" ] && echo "$d" ;; esac; done; }
usec() { local k v; while read -r k v; do [ "$k" = usage_usec ] && { echo "$v"; return; }; done 2>/dev/null < "$1/cpu.stat"; }
ticks() { awk '/^cpu /{t=0; for(i=2;i<=9;i++) t+=$i; printf "%.0f %.0f\n", t, t-$5-$6; exit}' /proc/stat; }  # total, busy
declare -A CPU0
cpu_sample0() { local d; T0=${EPOCHREALTIME/./}; read -r TOT0 BUSY0 < <(ticks); for d in "$SLICE" $(scopes); do CPU0[$d]=$(usec "$d"); done; }
cpu_sample0

cap=""
for f in memory.max memory.high; do
  v=$(cat "$SLICE/$f" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] && { cap=$v; break; }
done
used=$(inuse "$SLICE"); raw=$(cat "$SLICE/memory.current")
host_avail=$(( $(awk '$1=="MemAvailable:"{print $2}' "$MEMINFO") * 1024 ))
host_total=$(( $(awk '$1=="MemTotal:"{print $2}' "$MEMINFO") * 1024 ))

# Container names by id. `podman ps` cost 0.3 CPU-seconds a run (2026-12-21), so its answer is cached and asked again
# only when a container scope's id is not in the cache (a new or recreated container). An id podman doesn't know either (a
# container start that hangs, 2026-12-29) is cached as its short id for 2 minutes, else every refresh would ask again.
declare -A NAME
NAMES_CACHE="${CMEM_NAMES_CACHE:-$HOME/.cache/cmem/names.tsv}"
names_fresh=1
names_age=""
[ -r "$NAMES_CACHE" ] && while read -r id name; do
  if [ "$name" = "${id:0:12}" ]; then
    [ -n "$names_age" ] || names_age=$((EPOCHSECONDS - $(stat -c %Y "$NAMES_CACHE")))
    [ "$names_age" -lt 120 ] || continue
  fi
  NAME[$id]=$name
done < "$NAMES_CACHE"
for d in "$SLICE"/libpod-*.scope; do
  id=${d##*/libpod-}; id=${id%.scope}
  case "$id" in conmon-*|"*") continue ;; esac
  [ -n "${NAME[$id]:-}" ] || { names_fresh=""; break; }
done
if [ -z "$names_fresh" ]; then
  NAME=()
  while read -r id name; do NAME[$id]=${name#claude-}; done \
    < <(podman ps --no-trunc --format '{{.ID}} {{.Names}}' 2>/dev/null)
  for d in "$SLICE"/libpod-*.scope; do
    id=${d##*/libpod-}; id=${id%.scope}
    case "$id" in conmon-*|"*") ;; *) : "${NAME[$id]:=${id:0:12}}" ;; esac
  done
  mkdir -p "${NAMES_CACHE%/*}" 2>/dev/null &&
    for id in "${!NAME[@]}"; do printf '%s %s\n' "$id" "${NAME[$id]}"; done > "$NAMES_CACHE.$$" 2>/dev/null &&
    mv -f "$NAMES_CACHE.$$" "$NAMES_CACHE" 2>/dev/null
fi

# Pie charts (pie.py): each section's rows carry @@N markers that become colored swatches, the pie beside them.
# Off (markers become spaces) when stdout isn't a terminal (--watch sets CMEM_TTY), with NO_COLOR, or --no-pie.
HERE="$(dirname "$(readlink -f "$0")")"
PIE="$HERE/pie.py"
# Blocks are captured before they are laid out, so what stdout is has to be asked here.
if { [ -t 1 ] || [ -n "${CMEM_TTY:-}" ]; } && [ -z "${CMEM_NO_PIE:-}" ] && [ -z "${NO_COLOR:-}" ]; then COLOR=1; else COLOR=""; fi
if [ -t 1 ]; then export COLUMNS="${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"; elif [ -z "${CMEM_TTY:-}" ]; then export CMEM_STACK=1; fi
# Printed under everything (too wide to fit beside another block). An orange NOTE could become a problem; a red WARNING is
# one now. Warnings come first. Figures of concern in the blocks take the same two colors.
NOTES=""; WARNINGS=""
ORANGE=""; RED=""; OFF=""
[ -n "$COLOR" ] && { ORANGE=$'\e[38;2;240;150;40m'; RED=$'\e[1;38;2;255;85;85m'; OFF=$'\e[0m'; }
note() { NOTES+="  ${ORANGE}NOTE: $1$OFF"$'\n'; }
warning() { WARNINGS+="  ${RED}WARNING: $1$OFF"$'\n'; }
over() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a + 0 >= b + 0)}'; }  # over <number> <limit>: decimals allowed
level() {  # level <text> <number> <orange from> <red from>: the text, colored by how high the number is
  if over "$2" "$4"; then printf '%s' "$RED$1$OFF"; elif over "$2" "$3"; then printf '%s' "$ORANGE$1$OFF"; else printf '%s' "$1"; fi
}
disk_note() {  # disk_note <free> <size> <name> <what to do>: NOTE under 10% free, WARNING under 5%
  if (( $1 * 20 < $2 )); then warning "under 5% of $3 is free. $4"; elif (( $1 * 10 < $2 )); then note "under 10% of $3 is free. $4"; fi
}
# pie and act start no Python: each writes a job and prints "@@JOB:<name>", which render.py (cmem's one Python process,
# 2026-12-21) draws at the end. Names are unique across the $( ) subshells they run in.
JOBS=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/cmem.XXXXXX") || exit 1
trap 'rm -rf "$JOBS"' EXIT
job() {  # job <kind> [args...]: stdin is the job's input
  local n="$BASHPID-$RANDOM$RANDOM"
  printf '%s\n' "$1" > "$JOBS/$n.kind"; shift
  printf '%s\n' "$@" > "$JOBS/$n.args"
  cat > "$JOBS/$n.in"
  [ -n "$COLOR" ] || : > "$JOBS/$n.nocolor"
  printf '@@JOB:%s' "$n"
}
pie() { if [ -n "$COLOR" ]; then job pie "$@"; else job pie; fi; }
# Each container keeps one palette slot (1-5, by name) in every pie; 6 = container images, 7 = everything else.
declare -A SLOT
slot_n=0
for n in $( { printf '%s\n' "${NAME[@]}"; [ -s "${CDISK_HISTORY:-$HOME/.cache/cmem/disk-history.tsv}" ] &&
    awk -F'\t' '{ if ($1 > L) { L = $1; delete k } if ($1 == L && $2 !~ /^_|^checkout:|^image:/) k[$2] } END { for (x in k) print x }' \
    "${CDISK_HISTORY:-$HOME/.cache/cmem/disk-history.tsv}"; } | sort -u); do
  slot_n=$((slot_n + 1)); SLOT[$n]=$(( slot_n <= 5 ? slot_n : 0 ))  # 0: past the palette, drawn gray
done
SLOTS_CSV=$(for n in "${!SLOT[@]}"; do printf '%s=%s,' "$n" "${SLOT[$n]}"; done)

cache=$(( raw - used ))
[ -n "$cap" ] && left=$(( cap - used ))
t() { echo $(( ($1 * 10 + 536870912) / 1073741824 )); }  # bytes -> tenths of a GB
# Built as text in this shell (a { } | pipe would lose pie_args to a subshell), then drawn with its pie.
txt=""; pie_args=()
add() { local l; printf -v l "$@"; txt+=$l; }
if [ -n "$cap" ]; then
  add "Claude containers: %s GB cap, %s\n" "$(gb "$cap" | tr -d ' ')" "$(claudes "$SLICE")"
else
  add "Claude containers: no cap set, %s\n" "$(claudes "$SLICE")"
fi
add "  %-16s %s GB\n" "in use" "$(gb "$used")"
# Name column as wide as the longest container name: a fixed 12 ran a 13-letter name into its "(" (2026-12-21).
nw=7; for n in "${NAME[@]}"; do [ ${#n} -gt $nw ] && nw=${#n}; done
for d in "$SLICE"/libpod-*.scope; do
  [ -d "$d" ] || continue
  case "$d" in */libpod-conmon-*) continue ;; esac
  id=${d##*/libpod-}; id=${id%.scope}
  m=$(inuse "$d") || continue
  n=${NAME[$id]:-${id:0:12}}; pie_args+=("$m:${SLOT[$n]:-0}")
  add "  @@%s;%-${nw}s (%s GB, %s)\n" "${#pie_args[@]}" "$n" "$(gb "$m" | tr -d ' ')" "$(claudes "$d")"
done
pie_args+=("$cache:light")
add "@@%s;%-16s %s GB\n" "${#pie_args[@]}" "+ caches" "$(gb "$cache")"
if [ -n "$cap" ]; then
  # Round in/cache to 0.1 GB first and derive unused from them, so the printed column adds up.
  unused=$(( ($(t "$cap") - $(t "$used") - $(t "$cache")) * 107374182 )); (( unused < 0 )) && unused=0
  pie_args+=("$unused:gray")
  add "@@%s;%-16s %s GB\n" "${#pie_args[@]}" "+ unused" "$(gb "$unused")"
  add "  %-16s %s GB\n" "= cap" "$(gb "$cap")"
fi
if [ -n "$cap" ]; then
  warn_left=$(( cap - WARN_BELOW - used )); (( warn_left < 0 )) && warn_left=0
  c_avail="$(gb $(( unused + $(t "$cache") * 107374182 ))) GB"; (( warn_left == 0 )) && c_avail="$RED$c_avail$OFF"
  add "  %-16s %s   (%s to warning)\n" "AVAILABLE" "$c_avail" "$(gb "$warn_left" | tr -d ' ')"
fi
B_CONT=$(printf '%s' "$txt" | pie "${pie_args[@]}")

# The laptop's RAM without what the containers hold (their use and their caches), by the same measure as inuse().
read -r m_free m_file < <(awk '{v[$1]=$2} END{printf "%.0f %.0f\n", v["MemFree:"]*1024, (v["Active(file):"]+v["Inactive(file):"]+v["SReclaimable:"]-v["Mapped:"])*1024}' "$MEMINFO")
h_cache=$(( m_file - cache )); (( h_cache < 0 )) && h_cache=0
h_used=$(( host_total - raw - m_free - h_cache )); (( h_used < 0 )) && h_used=0
txt=""; pie_args=("$h_used:7" "$h_cache:light" "$m_free:gray")
# The pie's total first, then how it's worked out (Eli, 2026-12-21); same figure as "= total" below.
# Worked from the rounded figures, so the subtraction shown adds up (15.1 - 9.0 read 6.0 when rounded on its own).
h_tot=$(gb "$host_total" | tr -d ' '); h_cont=$(gb "$raw" | tr -d ' '); h_not=$(awk -v a="$h_tot" -v b="$h_cont" 'BEGIN{printf "%.1f", a - b}')
add "Laptop RAM: %s GB (%s GB - %s GB held by the containers)\n" "$h_not" "$h_tot" "$h_cont"
add "@@1;%-9s %s GB   (desktop, apps)\n" "in use" "$(gb "$h_used")"
add "@@2;%-9s %s GB   (freeable)\n" "+ caches" "$(gb "$h_cache")"
add "@@3;%-9s %s GB\n" "+ free" "$(gb "$m_free")"
# Short labels and notes: with all pies 20 wide (10 rows) this block must fit beside the containers one at 141 (2026-12-21).
add "  %-9s %5s GB\n" "= total" "$h_not"
# RAM is the limit when programs wait for it, not when a cap says it could be. From 373,000 sysmon samples to 2026-12-19:
# with 5 GB or more available the share of time anything waited for memory was 0% (median); under 3 GB 5%, under 2 GB 9%.
# avg60, so one short wait doesn't turn the line red.
some60() { local d; for d; do cat "$d/memory.pressure" 2>/dev/null; done | awk '/^some/{sub("avg60=","",$3); if ($3+0>m) m=$3+0} END{printf "%.1f", m}'; }
UM=${SLICE%%/claude.slice*}  # user@.service
desk_stall=${CMEM_DESK_STALL:-$(some60 "$UM/session.slice" "$UM/app.slice")}
cont_stall=${CMEM_CONT_STALL:-$(some60 "$SLICE")}
h_avail="$(gb "$host_avail") GB"
if (( host_avail < 2147483648 )); then h_avail="$RED$h_avail$OFF"; elif (( host_avail < 3221225472 )); then h_avail="$ORANGE$h_avail$OFF"; fi
add "  %-9s %s   (whole laptop)\n" "AVAILABLE" "$h_avail"
B_HOST=$(printf '%s' "$txt" | pie "${pie_args[@]}")
host_gb="$(gb "$host_avail" | tr -d ' ') GB"
if over "$desk_stall" 5; then
  warning "laptop RAM is the bottleneck: desktop programs spent ${desk_stall}% of the last minute waiting for memory ($host_gb available)."
elif (( host_avail < 2147483648 )); then
  warning "the laptop is nearly out of RAM: $host_gb available."
elif [ -n "$cap" ] && (( host_avail < 3221225472 && host_avail < left )); then
  # Only once RAM is getting low (AVAILABLE is orange too). Without that it showed whenever the containers were nearly idle,
  # their whole cap still to take, with 7.8 GB available (Eli, 2026-12-30).
  note "laptop RAM is getting low: $host_gb available, less than the $(gb "$left" | tr -d ' ') GB the containers may still take."
fi
if over "$cont_stall" 10; then
  warning "the containers are short of RAM: they spent ${cont_stall}% of the last minute waiting for memory."
fi

# CPU: the second sample. Percentages are of the whole laptop (all threads = 100%).
waited=$(( ${EPOCHREALTIME/./} - T0 ))
(( waited < 1000000 )) && sleep "$(awk -v w="$waited" 'BEGIN{printf "%.3f", (1000000 - w) / 1000000}')"
T1=${EPOCHREALTIME/./}; read -r TOT1 BUSY1 < <(ticks); ncpu=$(nproc --all)
share() {  # <cgroup dir>: its CPU use since the first sample, in tenths of a % of the laptop; none if it's new
  local now; now=$(usec "$1"); [ -n "$now" ] && [ -n "${CPU0[$1]:-}" ] || return 1
  echo $(( (now - CPU0[$1]) * 1000 / ((T1 - T0) * ncpu) ))
}
pct() { printf "%3d%%" $(( ($1 + 5) / 10 )); }
busy=$(( TOT1 > TOT0 ? (BUSY1 - BUSY0) * 1000 / (TOT1 - TOT0) : 0 ))
txt=""; pie_args=()
add "CPU (%s threads, over the last %s s)\n" "$ncpu" "$(awk -v u=$((T1 - T0)) 'BEGIN{printf "%.1f", u/1000000}')"
# Load with one decimal: "100.50" pushed the CPU block 1 column too wide to sit beside disk activity at 141, and the
# stacked layout ran past the 41-line window (2026-12-21); no decimals from 100 up, 3 columns more (2026-12-23). CMEM_LOADAVG: a fake /proc/loadavg for the tests.
add "  %-20s %s busy, load %s\n" "laptop" "$(pct "$busy")" "$(awk 'function f(x) { return sprintf(x < 99.95 ? "%.1f" : "%.0f", x) } {print f($1), f($2), f($3)}' "${CMEM_LOADAVG:-/proc/loadavg}")"
for d in $(scopes); do
  id=${d##*/libpod-}; id=${id%.scope}; n=${NAME[$id]:-${id:0:12}}
  c=$(share "$d") || continue
  pie_args+=("$c:${SLOT[$n]:-0}")
  add "  @@%s;%-18s %s\n" "${#pie_args[@]}" "$n" "$(pct "$c")"
done
rest=$(( busy - $(share "$SLICE" || echo 0) )); (( rest < 0 )) && rest=0
pie_args+=("$rest:7" "$(( 1000 - busy )):gray")
add "  @@%s;%-18s %s\n" "$(( ${#pie_args[@]} - 1 ))" "everything else" "$(pct "$rest")"
add "  @@%s;%-18s %s\n" "${#pie_args[@]}" "idle" "$(pct $(( 1000 - busy )))"
some10() {  # <cpu|io> <cgroup dir>...: the highest "some avg10" among them
  local r=$1 d; shift
  for d; do cat "$d/$r.pressure" 2>/dev/null; done | awk '/^some/{sub("avg10=","",$2); if ($2+0>m) m=$2+0} END{printf "%3.0f%%", m}'
}
# Xorg runs outside $UM, in the login session's scope
xorg=$(pgrep -x Xorg | head -1); xorg=${xorg:+/sys/fs/cgroup$(sed -n 's/^0:://p' "/proc/$xorg/cgroup" 2>/dev/null)}
# "desktop + apps" waiting is the figure that climbs when the laptop feels slow: orange from 10%, red from 25%. The containers'
# isn't colored: they have the low weight, so waiting is normal for them.
add "  %-21s %6s %6s\n" "waiting, last 10 s" "CPU" "disk"
add "    %-19s %6s %6s\n" "containers" "$(some10 cpu "$SLICE")" "$(some10 io "$SLICE")"
w_cpu=$(some10 cpu "$UM/session.slice" "$UM/app.slice" $xorg); w_io=$(some10 io "$UM/session.slice" "$UM/app.slice" $xorg)
add "    %-19s %s %s\n" "desktop + apps" "$(level "$(printf '%6s' "$w_cpu")" "${w_cpu%\%}" 10 25)" "$(level "$(printf '%6s' "$w_io")" "${w_io%\%}" 10 25)"
B_CPU=$(printf '%s' "$txt" | pie "${pie_args[@]}")

# Disk: live df for the totals; per-container sizes from cdisk-scan's cache (a live du takes minutes).
STORAGE="${CDISK_STORAGE:-$HOME/.local/share/containers/storage}"
HIST="${CDISK_HISTORY:-$HOME/.cache/cmem/disk-history.tsv}"
read -r d_size d_used d_avail < <(df --block-size=1M --output=size,used,avail "$STORAGE" | tail -1)
# Loop-mounted image files (2026-12-17: ~/l7r/diagram's 300 GB image) are disks of their own: shown below, and taken out of
# the laptop disk's size and use so its figures say what everything else takes.
imgs=$(loop_images "$STORAGE")
img_mb=0
while IFS=$'\t' read -r mnt _ alloc _; do [ -n "$mnt" ] && img_mb=$(( img_mb + alloc )); done <<< "$imgs"
img_name=$(cut -f1 <<< "$imgs"); [ "$(grep -c . <<< "$imgs")" = 1 ] && img_name=${img_name##*/} || img_name="disk images"
[ -n "$imgs" ] || img_name=""
act() { job act "$@" </dev/null; }
B_ACT=$(act "${CMEM_SYSMON_LOGS:-$HOME/this-laptop/docs/memory/logs}" "$img_name")
d_whole=$d_size; d_size=$(( d_size - img_mb )); d_used=$(( d_used - img_mb ))
txt=$(awk -v s="$d_size" -v w="$d_whole" -v u="$d_used" -v a="$d_avail" -v i="$img_mb" 'BEGIN{
  if (i > 0) printf "Laptop disk (%.0f GB, less %.0f GB of disk images shown on their own)\n", w/1024, i/1024
  else printf "Laptop disk (%.0f GB)\n", w/1024
  printf "  %-9s %5.1f GB used, %.1f GB free (%.0f%%)\n", "laptop", u/1024, a/1024, 100*a/(u+a) }')
if [ ! -s "$HIST" ]; then
  B_DISK="$txt"
  note "no per-container disk figures yet (written hourly). Run one now: systemctl --user start cdisk-scan; see ~/ai-tooling/memwatch/CLAUDE.md"
else
  # The awk below ends with a "PIE <value:color>..." line: the slices for the pie beside these rows.
  txt+=$'\n'$(awk -F'\t' -v now="$(date +%s)" -v used="$d_used" -v avail="$d_avail" -v slots="$SLOTS_CSV" '
    # own files + checkout of container k in scan t; "" if that scan lacks a part the latest one has
    function total(t, k,   c) {
      c = "checkout:" k
      if (!((t, k) in v) || ((L, c) in v && !((t, c) in v))) return ""
      return v[t, k] + (((t, c) in v) ? v[t, c] : 0)
    }
    function rest(t,   i, x, sum) {  # what is left of df once every item of scan t is taken off
      if (!((t, "_used") in v)) return ""
      for (i = 1; i <= n; i++) if (((L, "checkout:" order[i]) in v) && ((t, order[i]) in v) && total(t, order[i]) == "") return ""
      for (i = 1; i <= NR; i++) if (ts[i] == t && nm[i] != "_used" && nm[i] !~ /^image:/) sum += mb[i]
      return v[t, "_used"] - sum
    }
    function diff(t, a, b) { return (t && b != "") ? sprintf("%+8.1f", (a - b) / 1024) : sprintf("%8s", "-") }
    function past(t, k) { return ((t, k) in v) ? v[t, k] : "" }
    function gb(x) { return sprintf("%9.1f", x / 1024) }
    function slice(x, color) { pie = pie " " (x > 0 ? x : 0) ":" color; return "@@" ++np ";" }
    BEGIN { ns = split(slots, sl, ","); for (i = 1; i <= ns; i++) { split(sl[i], kv, "="); slot[kv[1]] = kv[2] } }
    { ts[NR] = $1; nm[NR] = $2; mb[NR] = $3; v[$1, $2] = $3; if ($1 > L) L = $1 }
    END {
      h = 0; d = 0  # reference scans: the newest at least ~1 h / ~1 day before the latest
      for (i = 1; i <= NR; i++) {
        if (ts[i] <= L - 3300 && ts[i] > h) h = ts[i]
        if (ts[i] <= L - 85000 && ts[i] > d) d = ts[i]
      }
      for (i = 1; i <= NR; i++) if (ts[i] == L && nm[i] !~ /^_|^checkout:|^image:/) order[++n] = nm[i]
      # Split what df said at the scan, not now: else everything written since lands in "everything else".
      printf "  %-9s %+5.1f GB since the scan %s ago\n", "change", (used - v[L, "_used"]) / 1024, (now - L < 5400) ? int((now - L) / 60) " min" : sprintf("%.0f h", (now - L) / 3600)
      # Total per container only (its layer + its checkout), and short labels, so the disk image fits beside this block at
      # 141 columns (Eli, 2026-12-21: the inside/checkout columns and "old layers" / "(your files)" were not worth a row).
      W = 18
      printf "  %-" (W - 2) "s %9s %8s %8s\n", "at the scan, GB", "total", "1 h", "1 day"
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)  # biggest first
        if (total(L, order[j]) > total(L, order[i])) { t = order[i]; order[i] = order[j]; order[j] = t }
      for (i = 1; i <= n; i++) {
        k = order[i]; c = "checkout:" k; a = total(L, k)
        printf "%s%-" W "s %s %s %s\n", slice(a, (k in slot) ? slot[k] : 0), k, gb(a), diff(h, a, total(h, k)), diff(d, a, total(d, k))
      }
      printf "%s%-" W "s %s %s %s\n", slice(v[L, "_images"], 6), "container images", gb(v[L, "_images"]), diff(h, v[L, "_images"], past(h, "_images")), diff(d, v[L, "_images"], past(d, "_images"))
      a = rest(L)
      printf "%s%-" W "s %s %s %s\n", slice(a, 7), "everything else", gb(a), diff(h, a, rest(h)), diff(d, a, rest(d))
      printf "%s%-" W "s %s\n", slice(avail, "gray"), "free (now)", gb(avail)
      print "PIE" pie
    }
  ' "$HIST")
  read -ra pie_args <<< "$(sed -n 's/^PIE //p' <<< "$txt")"
  B_DISK=$(grep -v '^PIE' <<< "$txt" | pie "${pie_args[@]}")
fi
disk_note "$d_avail" "$d_size" "the laptop disk" "What to clean, biggest first: ~/this-laptop/docs/disk/CLAUDE.md"
# Each image: its own size, use and free (live df, with a pie; used = the color of the container named like its folder),
# and its change since the scans ~1 h / ~1 day ago. The scan skips hours when the disk is busy, so the label gives the
# real age of the scan compared with. The first one goes beside the laptop disk, any others under it in pairs.
B_IMGS=()
while IFS=$'\t' read -r mnt _ _ isize iused iavail; do
  [ -n "$mnt" ] || continue
  txt=$(awk -F'\t' -v m="$mnt" -v s="$isize" -v u="$iused" -v a="$iavail" -v now="$(date +%s)" '
    $2 == "image:" m { t[++n] = $1; v[$1] = $3 }
    function age(x,   mins) { mins = (now - x) / 60; return mins < 90 ? "1 h" : mins < 2640 ? sprintf("%.0f h", mins / 60) : sprintf("%.0f days", mins / 1440) }
    function diff(x) { return x ? sprintf("%+.0f GB in %s", (u - v[x]) / 1024, age(x)) : "-" }
    END {
      for (i = 1; i <= n; i++) { if (t[i] <= now - 3300 && t[i] > h) h = t[i]; if (t[i] <= now - 85000 && t[i] > d) d = t[i] }
      mm = m; sub("^" ENVIRON["HOME"], "~", mm)
      printf "Disk image %s (%.0f GB)\n", mm, s / 1024
      printf "@@1;%-11s %5.1f GB   (%.0f%%)\n", "used", u / 1024, 100 * u / (u + a)
      printf "@@2;%-11s %5.1f GB   (%.0f%%)\n", "free (now)", a / 1024, 100 * a / (u + a)
      printf "  %-11s %s%s\n", "change", diff(h), (d && d != h) ? ", " diff(d) : ""
    }' "$( [ -f "$HIST" ] && echo "$HIST" || echo /dev/null )")
  B_IMGS+=("$(pie "$iused:${SLOT[${mnt##*/}]:-7}" "$iavail:gray" <<< "$txt")")
  disk_note "$iavail" "$isize" "${mnt/#$HOME/\~}'s disk image" "What fills it, and growing it: ~/this-laptop/docs/memory/diagram-fs-plan.md"
done <<< "$imgs"

python3 "$HERE/render.py" "$JOBS" "$B_HOST" "$B_CONT" "$B_CPU" "$B_ACT" "$B_DISK" "${B_IMGS[@]}" -- "$WARNINGS$NOTES"
exit 0
