#!/usr/bin/env python3
"""disk-activity.py: cmem's "Disk activity" block: graphs of the last 10 minutes of writes, reads and read delay.

  disk-activity.py LOGDIR [IMAGE_NAME]

Reads the disk columns sysmon.sh writes (~/this-laptop/docs/memory/logs/sysmon-DATE.tsv, a row every ~10-20 s). Read delay is
the row that tells whether the disk is the bottleneck: the drive has no fixed maximum MB/s (it has stalled at 10 MB/s), so a
share of one would look fine in a stall. Green under 10 ms, yellow under 20, red from 20 (the level the 2026-12-18 stalls were
measured by). Each graph is scaled to its own peak, but never below FLOOR, so an idle disk looks idle.
IMAGE_NAME: the loop-mounted image's share of the writes is shown under that name. NO_COLOR: no colors.
"""
import datetime as dt, os, sys

MINUTES, CELLS, ROWS = 10, 25, 2
BARS = " ▁▂▃▄▅▆▇█"
FLOOR = {"write": 50.0, "read": 50.0, "delay": 20.0}
COLS = ("disk_secs", "disk_read_mb", "disk_write_mb", "disk_read_ms", "image_write_mb")
BLUE, TEAL, GREEN, YELLOW, RED = "#338ced", "#00a888", "#0aac23", "#d28e05", "#eb6263"


def paint(s, h):
    if os.environ.get("NO_COLOR") or not s.strip():
        return s
    return "\x1b[38;2;%d;%d;%dm%s\x1b[0m" % (*(int(h[i:i + 2], 16) for i in (1, 3, 5)), s)


def load(path, day):
    """[(when, secs, read MB, write MB, read ms, image MB)] of one day's log; rows without disk figures left out."""
    try:
        lines = open(path, errors="replace").read().split("\n")
    except OSError:
        return []
    head = lines[0].split("\t")
    if any(c not in head for c in COLS):
        return []
    at, out = [head.index(c) for c in COLS], []
    for l in lines[1:]:
        f = l.split("\t")
        try:
            v = [float(f[i]) for i in at]
            t = dt.datetime.combine(day, dt.time.fromisoformat(f[0]))
        except (ValueError, IndexError):
            continue
        if v[0] > 0:
            out.append((t, *v))
    return out


def ms_color(ms):
    return GREEN if ms < 10 else YELLOW if ms < 20 else RED


def graph(vals, top, color):
    """ROWS lines of bars, newest at the right; None (no figures) is blank, anything else at least the lowest bar."""
    out = []
    for row in range(ROWS - 1, -1, -1):
        s = ""
        for v in vals:
            if v is None:
                s += " "
                continue
            h = max(1, round(min(v / top, 1) * ROWS * 8)) - row * 8
            s += paint(BARS[max(0, min(8, h))], color(v))
        out.append(s)
    return out


def main(logdir, image=""):
    now = dt.datetime.now()
    today = load(f"{logdir}/sysmon-{now:%F}.tsv", now.date())
    recent = today
    if now.hour == 0 and now.minute <= MINUTES:
        y = now.date() - dt.timedelta(days=1)
        recent = load(f"{logdir}/sysmon-{y:%F}.tsv", y) + today
    print(f"Disk activity (last {MINUTES} min, newest at the right)")
    span = MINUTES * 60 / CELLS
    cells = [[] for _ in range(CELLS)]
    for r in recent:
        k = int((now - r[0]).total_seconds() // span)
        if 0 <= k < CELLS:
            cells[CELLS - 1 - k].append(r)
    if not recent or (now - recent[-1][0]).total_seconds() > 90:
        print("  no recent figures: is the logger running? systemctl --user status sysmon")
        if not any(cells):
            return
    for i in range(1, CELLS):  # rows can be further apart than a cell is wide: carry the last one over a single empty cell
        if not cells[i] and cells[i - 1] and (i + 1 == CELLS or cells[i + 1]):
            cells[i] = [cells[i - 1][-1]]
    rate = lambda c, i: sum(r[i] for r in c) / sum(r[1] for r in c) if c else None
    last = recent[-1]
    show = [
        ("writes", [rate(c, 3) for c in cells], "write", lambda v: BLUE, f"{last[3] / last[1]:4.0f} MB/s", "MB/s"),
        ("reads", [rate(c, 2) for c in cells], "read", lambda v: TEAL, f"{last[2] / last[1]:4.0f} MB/s", "MB/s"),
        # the worst sample of each cell: an average would hide a short stall
        ("read delay", [max((r[4] for r in c), default=None) for c in cells], "delay", ms_color,
         f"{last[4]:4.0f} ms   " + paint(*(("good", GREEN) if last[4] < 10 else ("slow", YELLOW) if last[4] < 20 else ("STALLING", RED))), "ms"),
    ]
    for name, vals, kind, color, text, unit in show:
        peak = max(v for v in vals if v is not None)
        a, b = graph(vals, max(peak, FLOOR[kind]), color)
        print(f"  {'':10} {a}  peak {peak:.0f} {unit}")
        print(f"  {name:10} {b}  {text}")
    if today:
        first, total, img = today[0][0], sum(r[3] for r in today), sum(r[5] for r in today)
        since = "today" if first.hour == 0 and first.minute < 5 else f"since {first:%-I:%M %p}"
        size = f"{total / 1e6:.2f} TB" if total >= 1e6 else f"{total / 1e3:.0f} GB"
        share = f"   ({image} {100 * min(img / total, 1):.0f}%)" if image and total > 0 else ""
        print(f"  {'written':10} {size} {since}{share}")


if __name__ == "__main__":
    main(*sys.argv[1:3])
