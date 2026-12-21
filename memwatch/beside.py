#!/usr/bin/env python3
"""beside.py: lay text blocks out in two columns (used by cmem for its pies and graphs).

  beside.py LEFT1 RIGHT1 [LEFT2 RIGHT2 ...]     (each argument is a whole block of text; "" = nothing there)

Every pair goes side by side when it fits the terminal (COLUMNS), with one common right-hand column if all pairs fit that
way, else each pair by its own width; a pair that doesn't fit is stacked. Color codes don't count as width.
"""
import os, re, shutil, sys

ESC = re.compile(r"\x1b\[[0-9;]*m")
GAP = 3


def width(block):
    return max((len(ESC.sub("", l)) for l in block), default=0)


def layout(pairs, term):
    col = max((width(l) for l, r in pairs if r), default=0) + GAP
    common = all(col + width(r) <= term for l, r in pairs if r)
    out = []
    for l, r in pairs:
        if out:
            out.append("")
        at = col if common else width(l) + GAP
        if not r or not l:
            out += l or r
        elif at + width(r) <= term:
            for i in range(max(len(l), len(r))):
                a, b = l[i] if i < len(l) else "", r[i] if i < len(r) else ""
                out.append((a + " " * (at - len(ESC.sub("", a))) + b).rstrip() if b else a)
        else:
            out += l + [""] + r
    return out


def lay_out(args):
    """The blocks (whole texts, "" = nothing there) laid out as the CLI does: a list of lines."""
    blocks = [a.rstrip("\n").split("\n") if a.strip() else [] for a in args]
    blocks += [[]] * (len(blocks) % 2)
    term = int(os.environ.get("COLUMNS") or 0) or shutil.get_terminal_size((80, 24)).columns
    if os.environ.get("CMEM_STACK"):
        term = 0
    return layout([p for p in zip(blocks[::2], blocks[1::2]) if p[0] or p[1]], term)


if __name__ == "__main__":
    print("\n".join(lay_out(sys.argv[1:])))
