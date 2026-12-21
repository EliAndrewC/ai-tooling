#!/usr/bin/env python3
"""pie.py: put a terminal pie chart at the left of a block of text, under its first line (used by cmem).

  some-text | pie.py [--min-cols N] VALUE[:gray|:light] ...

Each VALUE is one slice, drawn clockwise from 12 o'clock in the order given. In the text, the marker @@N;
(N = the slice's position, 1-based) is replaced by a two-column colored swatch "● " for that slice, so the
text's own rows are the legend. Lines without a marker are printed as they are. A slice's color: ":N" =
palette slot N (cmem gives each container a fixed slot, so it keeps its color in every pie), ":gray" = dim
gray (unused, free, idle), ":light" = pale tan (caches), nothing = the next slot after the last one used. The pie is drawn with "▀" half blocks in 24-bit color: each character
is two square-ish pixels, one above the other, so the pie comes out round.

With NO_COLOR set, or when the terminal is narrower than the pie plus the text under the first line (a
trailing "   (note)" not counted; COLUMNS or the tty's width; --min-cols forces a floor), it prints the
text alone, markers turned into two spaces.
"""
import math, os, re, shutil, sys

# Categorical slots, dark-surface steps of a CVD-checked palette, fixed order (never cycled).
SLOTS = ["#338ced", "#e76624", "#00a888", "#d28e05", "#e24d8b", "#0aac23", "#9887ef", "#eb6263"]
GRAY, LIGHT = "#4a4a4a", "#b8a98a"
MARK = re.compile(r"@@(\d+);")
WIDTH_RE = re.compile(r"\x1b\[[0-9;]*m")
NOTE = re.compile(r"   \(.*\)$")
DIAMETER = 20


def rgb(h):
    return tuple(int(h[i:i + 2], 16) for i in (1, 3, 5))


def colors(specs):
    out, n = [], 0
    for kind in specs:
        if kind == "gray":
            out.append(GRAY)
        elif kind == "light":
            out.append(LIGHT)
        elif kind.isdigit():
            k = int(kind)
            out.append(SLOTS[k - 1] if 1 <= k <= len(SLOTS) else GRAY)
        else:
            out.append(SLOTS[n] if n < len(SLOTS) else GRAY)
            n += 1
    return out


def pie_rows(values, cols, diameter):
    """Rows of a pie `diameter` pixels across (diameter // 2 text rows), slices clockwise from 12 o'clock."""
    total = sum(values)
    bounds, acc = [], 0.0
    for v in values:
        acc += v / total if total > 0 else 0
        bounds.append(acc)
    r = diameter / 2

    def px(x, y):  # color of the pixel at column x, pixel row y, or None outside the disc
        dx, dy = x + 0.5 - r, y + 0.5 - r
        if dx * dx + dy * dy > r * r:
            return None
        frac = (math.atan2(dx, -dy) / (2 * math.pi)) % 1.0
        for i, b in enumerate(bounds):
            if frac < b:
                return cols[i]
        return cols[-1]

    rows = []
    for ty in range(diameter // 2):
        s = []
        for x in range(diameter):
            top, bot = px(x, 2 * ty), px(x, 2 * ty + 1)
            if top is None and bot is None:
                s.append(" ")
            elif bot is None:
                s.append("\x1b[38;2;%d;%d;%dm▀\x1b[0m" % rgb(top))
            elif top is None:
                s.append("\x1b[38;2;%d;%d;%dm▄\x1b[0m" % rgb(bot))
            else:
                s.append("\x1b[38;2;%d;%d;%d;48;2;%d;%d;%dm▀\x1b[0m" % (rgb(top) + rgb(bot)))
        rows.append("".join(s))
    return rows


def main(argv):
    min_cols, args = 0, []
    it = iter(argv)
    for a in it:
        if a == "--min-cols":
            min_cols = int(next(it))
        else:
            args.append(a)
    values, kinds = [], []
    for a in args:
        v, _, k = a.partition(":")
        values.append(max(float(v), 0.0))
        kinds.append(k)
    lines = sys.stdin.read().rstrip("\n").split("\n")
    cols = colors(kinds)

    # Width of the text, not counting a trailing "   (note)": in a narrow terminal only a note wraps.
    width = max((len(NOTE.sub("", WIDTH_RE.sub("", MARK.sub("  ", l)))) for l in lines[1:]), default=0)
    term = max(int(os.environ.get("COLUMNS") or 0) or shutil.get_terminal_size((80, 24)).columns, min_cols)
    # One size for every pie (Eli, 2026-12-21: pies side by side at different sizes looked wrong), 20 columns and 10
    # text rows ("two rows bigger" than the CPU pie's 16). A block with fewer rows gets blank rows under its text.
    diameter = DIAMETER
    show = bool(values) and sum(values) > 0 and not os.environ.get("NO_COLOR") and term >= width + 2 + diameter

    def swatch(m):
        i = int(m.group(1)) - 1
        if not show or i >= len(cols):
            return "  "
        return "\x1b[38;2;%d;%d;%dm●\x1b[0m " % rgb(cols[i])

    out = [MARK.sub(swatch, l) for l in lines]
    if show:  # header line as it is, then the pie at the left of the rows under it
        pie = pie_rows(values, cols, diameter)
        body = out[1:] + [""] * max(0, len(pie) - len(out) + 1)
        out = out[:1] + [(pie[i] if i < len(pie) else " " * diameter) + "  " + l for i, l in enumerate(body)]
        out = [l.rstrip() for l in out]
    print("\n".join(out))


if __name__ == "__main__":
    main(sys.argv[1:])
