#!/bin/bash
# call-watch: the backup for host-priority (host-priority.sh). When Eli is on a call and forgot to start a mode by
# hand, lower the Claude containers' shared cap (host-priority's "call" mode, 8G); when the call ends, put it back.
# Runs as the user service `call-watch` (call-watch.service here). Doc: CLAUDE.md here, "call-watch".
#
# A call = a microphone stream (PulseAudio source-output) from the Zoom or Discord app, or from Chrome while a Discord or Zoom
# tab was in front at some moment since the stream began. Chrome doesn't say which tab records, and Eli also dictates into
# websites (2026-12-31: that lowered the cap for 4 min and cost two builds); his calls are only Zoom and Discord. In case the tab
# was never seen in front, a Chrome stream that lasts LONG_POLLS (~15 min) counts too.
# An allowlist by process binary, so Eli's own dictation (parecord, nerd-dictation) and Claude Code's voice never count.
# Starts after it has been a call for START_POLLS polls in a row (~30 s: a mic test or a short voice message
# doesn't count), ends after END_POLLS polls without a stream (~2 min: a device switch or a reconnect doesn't end it).
# Never touches a mode Eli started by hand (rpg, meeting, custom): it only ends the "call" mode it started itself.
#   call-watch            run (the service does this)
#   call-watch --once     print what it sees now (microphone streams, the tab in front) and exit
set -u
POLL="${CALL_WATCH_POLL:-5}"
START_POLLS="${CALL_WATCH_START_POLLS:-6}"
END_POLLS="${CALL_WATCH_END_POLLS:-24}"
LONG_POLLS="${CALL_WATCH_LONG_POLLS:-180}"
CAP="${CALL_WATCH_CAP:-8G}"
SAFETY="${CALL_WATCH_SAFETY:-6h}"     # the mode's own timer, in case this service dies mid-call
BROWSERS="chrome|google-chrome|chromium|chromium-browser"
APPS="${CALL_WATCH_APPS:-zoom|ZoomWebviewHost|$BROWSERS|Discord|discord}"
# Chrome's window titles on a call: "Discord | #general | Game Night - Google Chrome" ("• " or "(3) " before it with unread messages),
# "Sam Lee's Zoom Meeting - Google Chrome". Anchored, so a mail about a Zoom meeting doesn't count.
TABS="${CALL_WATCH_TABS:-^(• |\([0-9]+\) )*Discord( \||  ?-)|^(Zoom|[^-|]*Zoom (Meeting|Webinar|Workplace))( - Zoom)? - Google Chrome}"
HP="$(dirname "$(readlink -f "$0")")/host-priority.sh"
STATE="${HOST_PRIORITY_STATE:-$HOME/.local/state/host-priority}/state"

# The recording streams that count as a call, one "binary: application name" per line.
calls() {
  pactl list source-outputs 2>/dev/null | awk -v apps="^($APPS)$" '
    /^Source Output #/ { if (bin ~ apps) print bin ": " name; bin = ""; name = "" }
    /application.process.binary = / { bin = $0; sub(/.*= "/, "", bin); sub(/"$/, "", bin) }
    /application.name = / { name = $0; sub(/.*= "/, "", name); sub(/"$/, "", name) }
    END { if (bin ~ apps) print bin ": " name }'
}
# The title of the window in front.
front() {
  local w; w=$(timeout 2 xprop -root _NET_ACTIVE_WINDOW 2>/dev/null | awk '{print $NF}')
  case "$w" in 0x0|"") return ;; esac
  timeout 2 xprop -id "$w" _NET_WM_NAME 2>/dev/null | sed -n 's/^[^=]*= "\(.*\)"$/\1/p'
}
mode() { local u c l; { read -r u c l; } 2>/dev/null < "$STATE" && (( u > $(date +%s) )) && echo "$l"; }

if [ "${1:-}" = --once ]; then
  c=$(calls); echo "microphone streams of call programs: ${c:-none}"; t=$(front)
  echo "in front: $t"; grep -qE "$TABS" <<< "$t" && echo "  = a Discord or Zoom tab" || echo "  = not a Discord or Zoom tab"; echo "host-priority mode: $(mode || echo none)"; exit 0
fi

# started: the "call" mode now on is ours. held: Eli ended it (host-priority off) during this call, so leave it off
# until the call is over. A manual mode that runs out while the call goes on is followed by the call mode.
on=0; off=0; started=0; held=0; mic=0; why=""   # why: what made this stream a call (kept until the stream is gone for END_POLLS)
while :; do
  c=$(calls)
  if [ -n "$c" ]; then
    off=0; mic=$((mic + 1))
    if [ -z "$why" ]; then
      if grep -qvE "^($BROWSERS): " <<< "$c"; then why="the app"
      elif t=$(front); grep -qE "$TABS" <<< "$t"; then why="tab: $t"
      elif (( mic >= LONG_POLLS )); then why="Chrome has used the microphone for a long time"; fi
    fi
    (( mic == START_POLLS )) && [ -z "$why" ] && echo "microphone in use, not a call so far: $(paste -sd, - <<< "$c")"
    if [ -n "$why" ]; then on=$((on + 1)); fi
  else off=$((off + 1)); on=0; (( off >= END_POLLS )) && { why=""; mic=0; }; fi
  m=$(mode)
  if (( started )) && [ "$m" != call ]; then
    started=0; [ -z "$m" ] && (( on )) && { held=1; echo "call mode ended while the call goes on (host-priority off, or its timer); not restarting it for this call"; }
  fi
  if (( on >= START_POLLS )) && [ -z "$m" ] && (( ! held )); then
    echo "call started: $(paste -sd, - <<< "$c") ($why)"
    "$HP" "$CAP" "$SAFETY" call && started=1
  elif (( off >= END_POLLS )); then
    held=0
    if [ "$m" = call ]; then echo "call ended"; "$HP" off call-ended; started=0; fi
  fi
  sleep "$POLL"
done
