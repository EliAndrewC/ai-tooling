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
#   cmem --no-pie ...      without the pie charts (also NO_COLOR=1, or when output isn't a terminal)
# Pie charts: memory, CPU, disk and each disk image (~/l7r/diagram) get one at the left of their rows (pie.py); a ● on a row is its slice.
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
    frame=$(COLUMNS=$(tput cols 2>/dev/null || echo 80) CMEM_TTY=1 "$0" 2>&1)
    printf '\e[H%s\e[K\e[J' "${frame//$'\n'/$'\e[K\n'}"
    sleep "$secs"
  done
fi

U=$(id -u)
SLICE="${MEMWATCH_SLICE:-/sys/fs/cgroup/user.slice/user-$U.slice/user@$U.service/claude.slice/claude-containers.slice}"
WARN_BELOW=$(( ${MEMWATCH_WARN_BELOW_CAP_MB:-1024} * 1048576 ))

gb() { awk -v b="$1" 'BEGIN{printf "%5.1f", b/1073741824}'; }
. "$(dirname "$(readlink -f "$0")")/memlib.sh"  # inuse <cgroup dir>
claudes() {  # "3 sessions" or "3 sessions + 2 headless": claude processes in a cgroup tree.
  # Sessions Eli started run in a terminal; ones a script launched (claude -p) have no tty.
  local i=0 h=0 p rest
  for p in $(cat $(find "$1" -name cgroup.procs 2>/dev/null) 2>/dev/null); do
    [ "$(cat /proc/$p/comm 2>/dev/null)" = claude ] || continue
    rest=$(sed 's/.*) //' /proc/$p/stat 2>/dev/null) || continue
    set -- $rest  # $5 is tty_nr; 0 means no controlling terminal
    if [ "${5:-0}" != 0 ]; then i=$((i + 1)); else h=$((h + 1)); fi
  done
  echo "$i sessions$( ((h)) && echo " + $h headless")"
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
host_avail=$(( $(awk '$1=="MemAvailable:"{print $2}' /proc/meminfo) * 1024 ))
host_total=$(( $(awk '$1=="MemTotal:"{print $2}' /proc/meminfo) * 1024 ))

declare -A NAME
while read -r id name; do NAME[$id]=${name#claude-}; done \
  < <(podman ps --no-trunc --format '{{.ID}} {{.Names}}' 2>/dev/null)

# Pie charts (pie.py): each section's rows carry @@N markers that become colored swatches, the pie beside them.
# Off (markers become spaces) when stdout isn't a terminal (--watch sets CMEM_TTY), with NO_COLOR, or --no-pie.
PIE="$(dirname "$(readlink -f "$0")")/pie.py"
pie() { if { [ -t 1 ] || [ -n "${CMEM_TTY:-}" ]; } && [ -z "${CMEM_NO_PIE:-}" ]; then python3 "$PIE" "$@"; else NO_COLOR=1 python3 "$PIE"; fi; }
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
  add "Claude containers: %s GB cap, %s\n" "$(gb "$cap" | tr -d ' ')" "$(claudes "$SLICE" | sed "s/sessions/Claude sessions/")"
else
  add "Claude containers: no cap set, %s\n" "$(claudes "$SLICE" | sed "s/sessions/Claude sessions/")"
fi
add "  %-20s %s GB\n" "in use" "$(gb "$used")"
for d in "$SLICE"/libpod-*.scope; do
  [ -d "$d" ] || continue
  case "$d" in */libpod-conmon-*) continue ;; esac
  id=${d##*/libpod-}; id=${id%.scope}
  m=$(inuse "$d") || continue
  n=${NAME[$id]:-${id:0:12}}; pie_args+=("$m:${SLOT[$n]:-0}")
  add "  @@%s;%-18s(%s GB, %s)\n" "${#pie_args[@]}" "$n" "$(gb "$m" | tr -d ' ')" "$(claudes "$d")"
done
pie_args+=("$cache:light")
add "@@%s;%-20s %s GB   (file + directory caches; freed automatically when needed)\n" "${#pie_args[@]}" "+ caches" "$(gb "$cache")"
if [ -n "$cap" ]; then
  # Round in/cache to 0.1 GB first and derive unused from them, so the printed column adds up.
  unused=$(( ($(t "$cap") - $(t "$used") - $(t "$cache")) * 107374182 )); (( unused < 0 )) && unused=0
  pie_args+=("$unused:gray")
  add "@@%s;%-20s %s GB\n" "${#pie_args[@]}" "+ unused" "$(gb "$unused")"
  add "  %-20s %s GB\n" "= cap" "$(gb "$cap")"
fi
printf '%s' "$txt" | pie "${pie_args[@]}"
if [ -n "$cap" ]; then
  warn_left=$(( cap - WARN_BELOW - used )); (( warn_left < 0 )) && warn_left=0
  echo
  printf "  %-20s %s GB   (unused + caches; %s GB before the memwatch warning)\n" "AVAILABLE" "$(gb $(( unused + $(t "$cache") * 107374182 )))" "$(gb "$warn_left" | tr -d ' ')"
fi
echo
echo "Laptop"
printf "  %-20s %s GB of %s GB   (free + file cache)\n" "available" "$(gb "$host_avail")" "$(gb "$host_total")"
if [ -n "$cap" ] && (( host_avail < left )); then
  echo "  NOTE: the host has less free than the containers' cap allows; host RAM is the real limit."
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
echo
txt=""; pie_args=()
add "CPU (%s threads, over the last %s s)\n" "$ncpu" "$(awk -v u=$((T1 - T0)) 'BEGIN{printf "%.1f", u/1000000}')"
add "  %-20s %s busy   (load %s)\n" "laptop" "$(pct "$busy")" "$(cut -d' ' -f1-3 /proc/loadavg)"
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
printf '%s' "$txt" | pie "${pie_args[@]}"
some10() {  # <cpu|io> <cgroup dir>...: the highest "some avg10" among them
  local r=$1 d; shift
  for d; do cat "$d/$r.pressure" 2>/dev/null; done | awk '/^some/{sub("avg10=","",$2); if ($2+0>m) m=$2+0} END{printf "%3.0f%%", m}'
}
UM=${SLICE%%/claude.slice*}  # user@.service; Xorg runs outside it, in the login session's scope
xorg=$(pgrep -x Xorg | head -1); xorg=${xorg:+/sys/fs/cgroup$(sed -n 's/^0:://p' "/proc/$xorg/cgroup" 2>/dev/null)}
printf "  %-21s %6s %6s\n" "waiting, last 10 s" "CPU" "disk"
printf "    %-19s %6s %6s\n" "containers" "$(some10 cpu "$SLICE")" "$(some10 io "$SLICE")"
printf "    %-19s %6s %6s   (if this climbs, the laptop feels slow)\n" "desktop + apps" \
  "$(some10 cpu "$UM/session.slice" "$UM/app.slice" $xorg)" "$(some10 io "$UM/session.slice" "$UM/app.slice" $xorg)"

# Disk: live df for the totals; per-container sizes from cdisk-scan's cache (a live du takes minutes).
STORAGE="${CDISK_STORAGE:-$HOME/.local/share/containers/storage}"
HIST="${CDISK_HISTORY:-$HOME/.cache/cmem/disk-history.tsv}"
read -r d_size d_used d_avail < <(df --block-size=1M --output=size,used,avail "$STORAGE" | tail -1)
# Loop-mounted image files (2026-12-17: ~/l7r/diagram's 300 GB image) are disks of their own: shown below, and taken out of
# the laptop disk's size and use so its figures say what everything else takes.
imgs=$(loop_images "$STORAGE")
img_mb=0
while IFS=$'\t' read -r mnt _ alloc _; do [ -n "$mnt" ] && img_mb=$(( img_mb + alloc )); done <<< "$imgs"
d_whole=$d_size; d_size=$(( d_size - img_mb )); d_used=$(( d_used - img_mb ))
echo
txt=$(awk -v s="$d_size" -v w="$d_whole" -v u="$d_used" -v a="$d_avail" -v i="$img_mb" 'BEGIN{
  if (i > 0) printf "Laptop disk (%.0f GB, less %.0f GB of disk images counted on their own below)\n", w/1024, i/1024
  else printf "Laptop disk (%.0f GB)\n", w/1024
  printf "  %-31s %5.1f GB used, %.1f GB free (%.0f%% free)\n", "laptop", u/1024, a/1024, 100*a/(u+a) }')
if [ ! -s "$HIST" ]; then
  echo "$txt"
  echo "  (no per-container figures yet: the cdisk-scan timer writes them hourly."
  echo "   Run one now: systemctl --user start cdisk-scan; not installed? see ~/ai-tooling/memwatch/CLAUDE.md)"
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
      printf "  %-31s %+5.1f GB\n", "since the scan " int((now - L) / 60) " min ago", (used - v[L, "_used"]) / 1024
      printf "  %-20s %9s %9s %9s %8s %8s\n", "at the scan, in GB", "inside", "checkout", "total", "1 h", "1 day"
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)  # biggest first
        if (total(L, order[j]) > total(L, order[i])) { t = order[i]; order[i] = order[j]; order[j] = t }
      for (i = 1; i <= n; i++) {
        k = order[i]; c = "checkout:" k; a = total(L, k)
        printf "%s%-20s %s %s %s %s %s\n", slice(a, (k in slot) ? slot[k] : 0), k, gb(v[L, k]), ((L, c) in v) ? gb(v[L, c]) : sprintf("%9s", "-"), gb(a), diff(h, a, total(h, k)), diff(d, a, total(d, k))
      }
      printf "%s%-40s %s %s %s\n", slice(v[L, "_images"], 6), "container images + unused old layers", gb(v[L, "_images"]), diff(h, v[L, "_images"], past(h, "_images")), diff(d, v[L, "_images"], past(d, "_images"))
      a = rest(L)
      printf "%s%-40s %s %s %s\n", slice(a, 7), "everything else (your files, system)", gb(a), diff(h, a, rest(h)), diff(d, a, rest(d))
      printf "%s%-40s %s\n", slice(avail, "gray"), "free (now)", gb(avail)
      print "PIE" pie
    }
  ' "$HIST")
  read -ra pie_args <<< "$(sed -n 's/^PIE //p' <<< "$txt")"
  grep -v '^PIE' <<< "$txt" | pie "${pie_args[@]}"
fi
if (( d_avail * 10 < d_size )); then
  echo "  NOTE: under 10% of the laptop disk is free. What to clean, biggest first: ~/this-laptop/docs/disk/CLAUDE.md"
fi
# Each image: its own size, use and free (live df, with a pie; used = the color of the container named like its folder),
# and its change since the scans ~1 h / ~1 day ago. The scan skips hours when the disk is busy, so the label gives the
# real age of the scan compared with. The NOTE stays outside the pie: too wide to fit beside it in a normal terminal.
while IFS=$'\t' read -r mnt back _ isize iused iavail; do
  [ -n "$mnt" ] || continue
  echo
  txt=$(awk -F'\t' -v m="$mnt" -v b="${back/#$HOME/\~}" -v s="$isize" -v u="$iused" -v a="$iavail" -v now="$(date +%s)" '
    $2 == "image:" m { t[++n] = $1; v[$1] = $3 }
    function age(x,   mins) { mins = (now - x) / 60; return mins < 90 ? "1 h" : mins < 2640 ? sprintf("%.0f h", mins / 60) : sprintf("%.0f days", mins / 1440) }
    function diff(x) { return x ? sprintf("%+.1f GB in %s", (u - v[x]) / 1024, age(x)) : "-" }
    END {
      for (i = 1; i <= n; i++) { if (t[i] <= now - 3300 && t[i] > h) h = t[i]; if (t[i] <= now - 85000 && t[i] > d) d = t[i] }
      mm = m; sub("^" ENVIRON["HOME"], "~", mm)
      printf "Disk image %s (%.0f GB, file %s)\n", mm, s / 1024, b
      printf "@@1;%-18s %5.1f GB   (%.0f%%)\n", "used", u / 1024, 100 * u / (u + a)
      printf "@@2;%-18s %5.1f GB   (%.0f%%)\n", "free (now)", a / 1024, 100 * a / (u + a)
      printf "  %-18s %s%s\n", "change", diff(h), (d && d != h) ? ", " diff(d) : ""
    }' "$( [ -f "$HIST" ] && echo "$HIST" || echo /dev/null )")
  pie "$iused:${SLOT[${mnt##*/}]:-7}" "$iavail:gray" <<< "$txt"
  if (( iavail * 10 < isize )); then
    echo "  NOTE: under 10% of this image is free. What fills it, and growing it: ~/this-laptop/docs/memory/diagram-fs-plan.md"
  fi
done <<< "$imgs"
