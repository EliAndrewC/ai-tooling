#!/bin/bash
# Which microphone use counts as a call? Stubbed pactl, xprop and host-priority, nothing real is touched; ~5 s, all at once.
# Usage: ./test-call-watch.sh
cd "$(dirname "$(readlink -f "$0")")" || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; fails=0
run() {  # run NAME BINARY TITLE [LATER_TITLE]: a stream for 2.5 s, the second title from 0.5 s on
  local d=$T/$1; mkdir -p "$d/bin"; echo "$3" > "$d/title"; echo "$2" > "$d/mic"; cp call-watch.sh "$d/"
  printf '#!/bin/bash\n[ -s %s/mic ] && printf "Source Output #1\\n\\tapplication.name = \\"x\\"\\n\\tapplication.process.binary = \\"$(cat %s/mic)\\"\\n"\n' "$d" "$d" > "$d/bin/pactl"
  printf '#!/bin/bash\ncase "$*" in *-root*) echo "A: window id # 0x5" ;; *) echo "_NET_WM_NAME(UTF8_STRING) = \\"$(cat %s/title)\\"" ;; esac\n' "$d" > "$d/bin/xprop"
  printf '#!/bin/bash\necho "$*" >> %s/hp\nif [ "$1" = off ]; then rm -f %s/state; else echo "$(( $(date +%%s) + 999 )) 8 call" > %s/state; fi\n' "$d" "$d" "$d" > "$d/host-priority.sh"
  chmod +x "$d/bin/"* "$d/host-priority.sh"
  PATH="$d/bin:$PATH" HOST_PRIORITY_STATE=$d CALL_WATCH_POLL=0.1 CALL_WATCH_START_POLLS=3 CALL_WATCH_END_POLLS=4 CALL_WATCH_LONG_POLLS=${LONG:-999} \
    timeout 4.5 "$d/call-watch.sh" > "$d/out" 2>&1 &
  sleep 0.5; [ -n "${4:-}" ] && echo "$4" > "$d/title"; sleep 2; : > "$d/mic"; wait
}
want() { local got; got=$(paste -sd, "$T/$1/hp" 2>/dev/null); if [ "$got" = "$2" ]; then echo "ok    $3"; else echo "FAIL  $3: '$got'"; cat "$T/$1/out"; fails=1; fi; }
CALL="8G 6h call,off call-ended"
run discord chrome 'Discord | #general | Game Night - Google Chrome' &
run unread  chrome '• Discord | #music | Book Club - Google Chrome' &
run zoomtab chrome "Sam Lee's Zoom Meeting - Google Chrome" &
run zoomapp zoom 'Inbox (3) - Gmail - Google Chrome' &
run website chrome 'New chat - Google Chrome' &
run mail    chrome 'Re: Discord | Zoom Meeting on Sunday - Gmail - Google Chrome' &
run left    chrome 'Discord | #general | Game Night - Google Chrome' 'map.png - Google Chrome' &
run later   chrome 'New chat - Google Chrome' 'Discord | General | Game Night - Google Chrome' &
LONG=5 run long chrome 'New chat - Google Chrome' &
wait
want discord "$CALL" "a Discord tab in front: a call, and it ends"
want unread  "$CALL" "Discord with unread messages: a call"
want zoomtab "$CALL" "a Zoom meeting in a tab: a call"
want zoomapp "$CALL" "the Zoom app, whatever is in front: a call"
want website ""      "dictating into another website: no call"
want mail    ""      "a mail that names Discord and a Zoom meeting: no call"
want left    "$CALL" "Discord at the start, another tab later: one call to the end"
want later   "$CALL" "Discord in front only later: a call from then on"
want long    "$CALL" "Chrome's microphone in use for very long: a call"
grep -q 'not a call so far' "$T/website/out" && echo "ok    the log says why it did nothing" || { echo "FAIL  log line"; fails=1; }
[ $fails = 0 ] && echo "all passed" || { echo failed; exit 1; }
