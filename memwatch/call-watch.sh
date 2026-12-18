#!/bin/bash
# call-watch: the backup for host-priority (host-priority.sh). When Eli is on a call and forgot to start a mode by
# hand, lower the Claude containers' shared cap (host-priority's "call" mode, 8G); when the call ends, put it back.
# Runs as the user service `call-watch` (call-watch.service here). Doc: CLAUDE.md here, "call-watch".
#
# A call = a microphone stream (PulseAudio source-output) from Zoom or Chrome (Discord, Meet, Zoom in a tab):
# an allowlist by process binary, so Eli's own dictation (parecord, nerd-dictation) and Claude Code's voice never count.
# Starts after the stream has been there for START_POLLS polls in a row (~30 s: a mic test or a short voice message
# doesn't count), ends after END_POLLS polls without one (~2 min: a device switch or a reconnect doesn't end it).
# Never touches a mode Eli started by hand (rpg, meeting, custom): it only ends the "call" mode it started itself.
#   call-watch            run (the service does this)
#   call-watch --once     print what it sees now (streams counted as a call) and exit
set -u
POLL="${CALL_WATCH_POLL:-15}"
START_POLLS="${CALL_WATCH_START_POLLS:-2}"
END_POLLS="${CALL_WATCH_END_POLLS:-8}"
CAP="${CALL_WATCH_CAP:-8G}"
SAFETY="${CALL_WATCH_SAFETY:-6h}"     # the mode's own timer, in case this service dies mid-call
APPS="${CALL_WATCH_APPS:-zoom|ZoomWebviewHost|chrome|google-chrome|chromium|chromium-browser|Discord|discord}"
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
mode() { local u c l; { read -r u c l; } 2>/dev/null < "$STATE" && (( u > $(date +%s) )) && echo "$l"; }

if [ "${1:-}" = --once ]; then
  c=$(calls); echo "streams counted as a call: ${c:-none}"; echo "host-priority mode: $(mode || echo none)"; exit 0
fi

# started: the "call" mode now on is ours. held: Eli ended it (host-priority off) during this call, so leave it off
# until the call is over. A manual mode that runs out while the call goes on is followed by the call mode.
on=0; off=0; started=0; held=0
while :; do
  if [ -n "$(calls)" ]; then on=$((on + 1)); off=0; else off=$((off + 1)); on=0; fi
  m=$(mode)
  if (( started )) && [ "$m" != call ]; then
    started=0; [ -z "$m" ] && (( on )) && { held=1; echo "call mode ended while the call goes on (host-priority off, or its timer); not restarting it for this call"; }
  fi
  if (( on >= START_POLLS )) && [ -z "$m" ] && (( ! held )); then
    echo "call started: $(calls | paste -sd, -)"
    "$HP" "$CAP" "$SAFETY" call && started=1
  elif (( off >= END_POLLS )); then
    held=0
    if [ "$m" = call ]; then echo "call ended"; "$HP" off call-ended; started=0; fi
  fi
  sleep "$POLL"
done
