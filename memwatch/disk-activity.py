#!/usr/bin/env python3
"""disk-activity.py: cmem's "Disk activity" block: graphs of the last 10 minutes of writes, reads and their delays.

  disk-activity.py LOGDIR [IMAGE_NAME]

Reads the disk columns sysmon.sh writes (~/this-laptop/docs/memory/logs/sysmon-DATE.tsv, a row every ~10-20 s). The delays
tell whether the disk is the bottleneck: the drive has no fixed maximum MB/s (it has stalled at 10 MB/s), so a share of one
would look fine in a stall. Delay = average ms per read or write, for the whole drive (everything on the laptop, the image
included; the kernel keeps no figure for the desktop alone) and for the loop-mounted image alone (IMAGE_NAME: the diagram
container's partition: its own queue plus the drive), and for the external drive while it's plugged in (ext.; one more row gives its speed and space). Levels, green/yellow/red: LEVELS below. Reads: 20 ms is the level the
2026-12-18 stalls were measured by. Writes: a GUESS, higher because programs rarely wait for a write (it goes to RAM first);
on 2026-12-19 under normal build load the drive's were 1-8 ms, the image's 4-23 ms.
Graphs are scaled to their own peak, but never below FLOOR / the red level, so an idle disk looks idle. NO_COLOR: no colors.
"""
import datetime as dt, os, sys

MINUTES, CELLS, ROWS = 10, 25, 2
BARS = " ▁▂▃▄▅▆▇█"
FLOOR = 50.0  # MB/s
LEVELS = {"read": (10, 20), "write": (50, 100)}  # ms: slow from, stall from
COLS = ("disk_secs", "disk_read_mb", "disk_write_mb", "disk_read_ms", "image_write_mb")
LATER = ("disk_write_ms", "image_read_ms", "image_write_ms",  # rows before 2026-12-19 afternoon lack them
         "ext_read_mb", "ext_write_mb", "ext_read_ms", "ext_write_ms")  # since 2026-12-29; empty while it's unplugged
EXT = os.environ.get("CMEM_EXT", "/mnt/ext/builds")  # the external drive: rows only while it's mounted, its space as text
BLUE, TEAL, GREEN, YELLOW, RED = "#338ced", "#00a888", "#0aac23", "#d28e05", "#eb6263"


def paint(s, h):
    if os.environ.get("NO_COLOR") or not s.strip():
        return s
    return "\x1b[38;2;%d;%d;%dm%s\x1b[0m" % (*(int(h[i:i + 2], 16) for i in (1, 3, 5)), s)


def load(path, day):
    """[(when, secs, read MB, write MB, read ms, image MB, write ms, image read ms, image write ms,
    external: read MB, write MB, read ms, write ms)] of one day's log; rows
    without disk figures left out, None for a figure an older row lacks."""
    try:
        lines = open(path, errors="replace").read().split("\n")
    except OSError:
        return []
    head = lines[0].split("\t")
    if any(c not in head for c in COLS):
        return []
    at, out = [head.index(c) for c in COLS], []
    later = [head.index(c) if c in head else len(head) for c in LATER]
    for l in lines[1:]:
        f = l.split("\t")
        try:
            v = [float(f[i]) for i in at]
            t = dt.datetime.combine(day, dt.time.fromisoformat(f[0]))
        except (ValueError, IndexError):
            continue
        if v[0] > 0:
            out.append((t, *v, *(float(f[i]) if i < len(f) and f[i] else None for i in later)))
    return out


def limited(path=os.environ.get("CMEM_IOMAX", f"/sys/fs/cgroup/user.slice/user-{os.getuid()}.slice/user@{os.getuid()}.service/claude.slice/io.max")):
    """Is the containers' write limit on (~/this-laptop: write-limit)? It covers the laptop's drive only, never the external one."""
    try:
        return any(w.startswith("wbps=") and w != "wbps=max" for w in open(path).read().split())
    except OSError:
        return False


def held(r):
    """An image write that waited while the drive itself was quick: with the limit on, the limit holds it (Eli, 2026-12-29).
    26-29 Dec, image writes over 100 ms: 41% look like this with the limit on, 7% with it off."""
    return r[8] is not None and r[6] is not None and r[8] >= LEVELS["write"][0] and r[6] < r[8] / 4


def level(ms, kind):
    slow, stall = LEVELS[kind]
    return ("good", GREEN) if ms < slow else ("slow", YELLOW) if ms < stall else ("STALL", RED)


def graph(vals, top, color, rows=ROWS):
    """`rows` lines of bars, newest at the right; None (no figures) is blank, anything else at least the lowest bar."""
    out = []
    for row in range(rows - 1, -1, -1):
        s = ""
        for v in vals:
            if v is None:
                s += " "
                continue
            h = max(1, round(min(v / top, 1) * rows * 8)) - row * 8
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
    for name, i, color in (("writes", 3, BLUE), ("reads", 2, TEAL)):
        vals = [rate(c, i) for c in cells]
        peak = max(v for v in vals if v is not None)
        a, b = graph(vals, max(peak, FLOOR), lambda v: color)
        print(f"  {'':13} {a}  peak {peak:.0f} MB/s")
        print(f"  {name:13} {b} {last[i] / last[1]:4.0f} MB/s")
    lim = bool(image) and limited()
    blue = lim and any(held(r) for c in cells for r in c)
    print("  delay in ms, worst in ( ); blue: held by the write limit" if blue else "  delay per read or write, ms; worst of the 10 min in ( )")
    ms = lambda v: f"{v:.1f}" if v < 9.95 else f"{v:.0f}"
    # Grouped by place, then read/write, so the words line up (Eli, 2026-12-21): drive read, drive write, diagram read...
    rows = [("read", "drive", 4), ("write", "drive", 6), ("read", image, 7), ("write", image, 8)]
    ext = os.path.ismount(EXT)
    if ext:
        rows += [("read", "ext.", 11), ("write", "ext.", 12)]
    for kind, where, i in rows:
        # the worst sample of each cell: an average would hide a short stall
        vals = [max((r[i] for r in c if r[i] is not None), default=None) for c in cells]
        if not where or last[i] is None or all(v is None for v in vals):
            continue
        peak = max(v for v in vals if v is not None)
        by_limit = {r[8] for c in cells for r in c if held(r)} if lim and i == 8 else set()
        lev = lambda v: ("limit", BLUE) if v in by_limit else level(v, kind)
        g = graph(vals, max(peak, LEVELS[kind][1]), lambda v: lev(v)[1], 1)[0]
        word, color = lev(last[i])
        pworst = lev(peak)
        worst = paint(f"({ms(peak)})", pworst[1]) if pworst[0] != "good" else f"({ms(peak)})"
        print(f"  {where + ' ' + kind:13} {g} {ms(last[i]):>4} ms {paint(word, color)}{' ' * (5 - len(word))} {worst}")
    if ext:
        v = os.statvfs(EXT)
        now_ = "no figures yet" if last[9] is None else f"writes {last[10] / last[1]:.0f}, reads {last[9] / last[1]:.0f} MB/s"
        print(f"  {'ext. drive':13} {now_}; {v.f_bavail * v.f_frsize / 2**30:.0f} GB free")
    if today:
        first, total, img = today[0][0], sum(r[3] for r in today), sum(r[5] for r in today)
        since = "today" if first.hour == 0 and first.minute < 5 else f"since {first:%-I:%M %p}"
        size = f"{total / 1e6:.2f} TB" if total >= 1e6 else f"{total / 1e3:.0f} GB"
        share = f"   ({image} {100 * min(img / total, 1):.0f}%)" if image and total > 0 else ""
        print(f"  {'written':13} {size} {since}{share}")


if __name__ == "__main__":
    main(*sys.argv[1:3])
