#!/usr/bin/env python3
"""fit-frame.py ROWS: cmem --watch's frame (stdin) cut to ROWS lines, so the top never scrolls off the window (2026-12-21:
a frame taller than Eli's 141x41 terminal hid the RAM sections). The NOTE/WARNING lines at the end are kept; lines are cut
from the bottom of the body (the disk sections), and one line says how many and how to see them all."""
import re, sys
rows = int(sys.argv[1])
lines = sys.stdin.read().split("\n")
if lines and lines[-1] == "":
    lines.pop()
if len(lines) <= rows or rows < 3:
    sys.stdout.write("\n".join(lines)); sys.exit(0)
plain = lambda l: re.sub(r"\x1b\[[0-9;]*m", "", l)
tail = 0
while tail < len(lines) and re.match(r"\s*(NOTE|WARNING):", plain(lines[len(lines) - 1 - tail])):
    tail += 1
tail = min(tail, rows - 2)
body, warn = lines[:len(lines) - tail], lines[len(lines) - tail:]
keep = rows - 1 - len(warn)
while keep > 0 and plain(body[keep - 1]).strip() == "":   # don't end the kept part on a blank line
    keep -= 1
cut = len(body) - keep
out = body[:keep] + ["\x1b[2m  (%d lines below cut to fit the window; plain `cmem` shows them)\x1b[0m" % cut] + warn
sys.stdout.write("\n".join(out))
