#!/bin/bash
# host-priority: for a while, give the desktop more room by lowering the Claude containers' shared memory cap,
# then put it back by itself. For times the laptop has to stay snappy (an RPG session on Discord with a screen
# share, a Zoom meeting). Every Claude session, in the containers and on the host, is told when it starts and
# when it ends (a memwatch event, delivered by hooks/memwatch-hook.sh), and Eli gets a desktop notification.
#
#   host-priority rpg              8G for 3 h        (presets: see PRESETS below)
#   host-priority meeting          8G for 90 min
#   host-priority 7G 2h            any cap and time  (time: 90m, 2h, 1h30m, or a plain number of minutes)
#   host-priority status           what's in effect, and until when
#   host-priority off              back to normal now (the timer does this at the end by itself)
#   host-priority 8G 6h call       what call-watch.sh runs when a call starts; it ends that mode (off call-ended)
#                                  when the call does, and leaves a mode Eli started by hand alone
#
# The end is a real user timer (host-priority-revert.timer, Persistent=true), so a reboot mid-meeting still puts the
# cap back at the next login. launch-container.sh reads the state file and keeps the lowered cap while it's active.
# Lowering the cap below what the containers hold makes the kernel drop their file caches first; if their processes
# alone need more, memguard or the kernel kills one (that is the trade). No root needed. Doc: CLAUDE.md here.
set -euo pipefail

SLICE="${HOST_PRIORITY_SLICE:-claude-containers.slice}"
NORMAL="${HOST_PRIORITY_NORMAL:-${CONTAINER_SLICE_MAX:-10G}}"   # launch-container.sh's default shared cap
STATE_DIR="${HOST_PRIORITY_STATE:-$HOME/.local/state/host-priority}"
STATE="$STATE_DIR/state"                                        # "<until epoch> <cap> <label>"
MW_DIR="${MEMWATCH_DIR:-$HOME/.claude/memwatch}"
UNIT_DIR="${HOST_PRIORITY_UNIT_DIR:-$HOME/.config/systemd/user}"
TIMER="${HOST_PRIORITY_TIMER:-host-priority-revert}"
declare -A PRESETS=( [rpg]="8G 180" [meeting]="8G 90" )
declare -A WHY=( [rpg]="an RPG session on Discord with a screen share" [meeting]="a video meeting"
                 [call]="a call (call-watch saw Zoom or Chrome using the microphone)" )

die() { echo "host-priority: $*" >&2; exit 2; }
minutes() {  # 90m, 2h, 1h30m, 90 -> minutes
  local s=$1 m=0
  [[ "$s" =~ ^[0-9]+$ ]] && { echo "$s"; return; }
  [[ "$s" =~ ^(([0-9]+)h)?(([0-9]+)m)?$ ]] && [ -n "$s" ] || die "can't read the time '$s' (try 90m, 2h, 1h30m)"
  m=$(( ${BASH_REMATCH[2]:-0} * 60 + ${BASH_REMATCH[4]:-0} ))
  (( m > 0 )) || die "the time must be more than 0"
  echo "$m"
}
bytes() { numfmt --from=iec "${1%B}"; }
gb() { awk -v b="$1" 'BEGIN{printf "%g", b/1073741824}'; }
set_cap() { systemctl --user set-property "$SLICE" "MemoryHigh=$1" "MemoryMax=$1"; }

# A notice for every Claude session (memwatch event: events/<seq>.txt, then latest), under a lock so two writers
# can't take the same number.
notify_sessions() {
  [ -d "$MW_DIR/events" ] || return 0
  (
    flock -w 5 9 || exit 0
    local seq; seq=$(( $(cut -d' ' -f1 "$MW_DIR/latest" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$1" > "$MW_DIR/events/$seq.txt.tmp" && mv "$MW_DIR/events/$seq.txt.tmp" "$MW_DIR/events/$seq.txt"
    echo "$seq $(date +%s)" > "$MW_DIR/latest.tmp" && mv "$MW_DIR/latest.tmp" "$MW_DIR/latest"
  ) 9>"$MW_DIR/.host-priority.lock"
}
desktop() { [ -z "${HOST_PRIORITY_QUIET:-}" ] && command -v notify-send >/dev/null && notify-send -i preferences-system-performance "$@" 2>/dev/null || true; }

status() {
  local now cap; now=$(date +%s); cap=$(systemctl --user show "$SLICE" -p MemoryMax --value 2>/dev/null || echo "?")
  [[ "$cap" =~ ^[0-9]+$ ]] && cap="$(gb "$cap") GB"
  if read -r until c label 2>/dev/null < "$STATE" && (( until > now )); then
    echo "$label mode: containers capped at $c until $(date -d @"$until" +%H:%M) ($(( (until - now + 59) / 60 )) min left); now $cap"
  else
    echo "normal: containers' shared cap $cap (normal is $NORMAL)"
  fi
}

off() {  # [auto]
  local c label
  if ! read -r _ c label 2>/dev/null < "$STATE"; then
    [ "${1:-}" = auto ] || { set_cap "$NORMAL"; echo "no mode was on; containers' shared cap set to $NORMAL"; }
    return 0
  fi
  set_cap "$NORMAL"
  rm -f "$STATE"
  # Disabled, not deleted, when the timer itself runs this (deleting its own unit mid-run makes systemd complain);
  # the next `on` overwrites the files. A manual off removes them.
  systemctl --user disable --now "$TIMER.timer" >/dev/null 2>&1 || true
  [ "${1:-}" = auto ] || { rm -f "$UNIT_DIR/$TIMER.timer" "$UNIT_DIR/$TIMER.service"; systemctl --user daemon-reload; }
  local how="Eli turned it off early"
  case "${1:-}" in auto) how="its time was up" ;; call-ended) how="the call ended (call-watch)" ;; esac
  notify_sessions "Not a memory problem: host-priority (${label:-?} mode) ended at $(date +%H:%M) because $how. The Claude containers' shared memory cap is back to $NORMAL (it was ${c:-?} during the mode). Memory-heavy work can go back to its usual size."
  desktop "Containers back to $NORMAL" "${label:-host-priority} mode ended"
  echo "normal again: containers' shared cap $NORMAL"
}

on() {  # cap minutes label
  local cap=$1 min=$2 label=$3 until
  bytes "$cap" >/dev/null 2>&1 || die "can't read the cap '$cap' (try 8G)"
  (( $(bytes "$cap") < $(bytes "$NORMAL") )) || die "$cap isn't below the normal $NORMAL; this only lowers the cap"
  (( $(bytes "$cap") >= 4 * 1073741824 )) || die "$cap is too low to keep the containers working; use 4G or more"
  until=$(( $(date +%s) + min * 60 ))
  mkdir -p "$STATE_DIR" "$UNIT_DIR"
  echo "$until $cap $label" > "$STATE"
  # The revert: a real timer unit (Persistent=true), so a reboot in between still runs it at the next login.
  # The service carries this run's settings, so a test run (other slice, timer, folders) reverts only itself.
  { printf '[Unit]\nDescription=host-priority: put the containers'"'"' memory cap back\n[Service]\nType=oneshot\n'
    local v; for v in HOST_PRIORITY_SLICE HOST_PRIORITY_NORMAL HOST_PRIORITY_STATE MEMWATCH_DIR HOST_PRIORITY_UNIT_DIR HOST_PRIORITY_TIMER HOST_PRIORITY_QUIET; do
      [ -n "${!v:-}" ] && printf 'Environment=%s=%s\n' "$v" "${!v}"; done
    printf 'ExecStart=%s off auto\n' "$(readlink -f "$0")"; } > "$UNIT_DIR/$TIMER.service"
  printf '[Unit]\nDescription=host-priority: end of %s mode\n[Timer]\nOnCalendar=%s\nPersistent=true\nAccuracySec=1s\n[Install]\nWantedBy=timers.target\n' \
    "$label" "$(date -d @"$until" '+%Y-%m-%d %H:%M:%S')" > "$UNIT_DIR/$TIMER.timer"
  systemctl --user daemon-reload
  # Enabled so it is loaded again after a reboot; Persistent=true then runs a missed end at once.
  systemctl --user enable "$TIMER.timer" >/dev/null 2>&1
  systemctl --user restart "$TIMER.timer"
  echo "lowering the containers' shared cap to $cap (they may drop file caches for a moment)..."
  set_cap "$cap"
  local why=${WHY[$label]:-something that needs a snappy desktop} end; end=$(date -d @"$until" +%H:%M)
  notify_sessions "Not a memory problem: Eli turned on host-priority ($label mode) at $(date +%H:%M) for $why. The Claude containers' shared memory cap is $cap until $end (normally $NORMAL); it goes back by itself and another notice will say so. Until then keep memory-heavy work (parallel builds and test runs, batch jobs, test browsers) small enough to fit, about $(( $(bytes "$cap") / 1073741824 - 1 )) GB in use across all containers (cmem shows it), or memguard or the kernel will kill processes."
  desktop "Containers capped at $cap until $end" "$label mode: the desktop gets the rest. host-priority off to end it early."
  echo "$label mode: containers capped at $cap until $end"
}

case "${1:-status}" in
  status) status ;;
  off) off "${2:-}" ;;
  -h|--help|help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)
    if [ -n "${PRESETS[$1]:-}" ]; then
      read -r cap min <<< "${PRESETS[$1]}"; [ -n "${2:-}" ] && min=$(minutes "$2"); on "$cap" "$min" "$1"
    elif [ $# -ge 2 ]; then
      on "$1" "$(minutes "$2")" "${3:-custom}"
    else
      die "usage: host-priority rpg|meeting [TIME] | CAP TIME | status | off   (host-priority --help)"
    fi ;;
esac
