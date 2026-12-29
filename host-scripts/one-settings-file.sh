#!/bin/bash
# one-settings-file.sh [HOME]: move ~/.claude.json into ~/.claude/claude.json and leave a link, so new containers share it for good
# (CLAUDE.md, "One settings file"). Safe while Claude runs: under Claude Code's own lock, and the link replaces the file in one step.
set -euo pipefail
H=${1:-$HOME}; F=$H/.claude.json; N=$H/.claude/claude.json; L=$F.lock
[ ! -L "$F" ] || { echo "already a link: $(readlink "$F")"; exit 0; }
[ -f "$F" ] || { echo "no $F" >&2; exit 1; }; [ ! -e "$N" ] || { echo "$N exists already; look at it first" >&2; exit 1; }
for _ in $(seq 100); do mkdir "$L" 2>/dev/null && break; sleep 0.1; [ "$_" != 100 ] || { echo "$F stays locked" >&2; exit 1; }; done
trap 'rmdir "$L"' EXIT
python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$F"
cp -p "$F" "$F.before-link"; cp -p "$F" "$N"; ln -s .claude/claude.json "$F.newlink"; cmp "$F" "$N"; mv -T "$F.newlink" "$F"
echo "$F -> $(readlink "$F"); the old file is kept as $F.before-link"
