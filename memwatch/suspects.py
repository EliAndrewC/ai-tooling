#!/usr/bin/env python3
"""suspects.py SLICE: who fills the containers' memory, by PROGRAM instead of by process, as one line for memwatch's notices.

Why: memguard takes the biggest process, so a swarm of small ones never shows (2026-12-31: a test program that started itself
over and over held 5.9 GB in 394 copies of 15 MB each, while five innocent processes were killed). "RUNAWAY" means one program is
its own ancestor CHAIN times over, or runs COPIES times with at least COPIES_GB in all. Read-only. SUSPECTS_PROC: tests.
"""
import collections, os, re, sys

CHAIN, COPIES, COPIES_GB = 12, 150, 1.0
PROC = os.environ.get("SUSPECTS_PROC", "/proc")
info = {}  # pid -> (program, parent, KiB it holds alone)
for root, _, files in os.walk(sys.argv[1]):
    if "cgroup.procs" not in files:
        continue
    try:
        pids = open(os.path.join(root, "cgroup.procs")).read().split()
    except OSError:
        continue
    for pid in pids:
        try:
            with open(f"{PROC}/{pid}/status", errors="replace") as f:
                d = dict(l.rstrip("\n").split(":", 1) for l in f if ":" in l)
        except OSError:
            continue  # ended meanwhile
        kib = sum(int(d.get(k, "0").split()[0]) for k in ("RssAnon", "RssShmem"))
        name = d["Name"].strip()
        info[int(pid)] = ("claude" if re.fullmatch(r"\d+\.\d+\.\d+", name) else name, int(d["PPid"]), kib)

count, held, chain = collections.Counter(), collections.Counter(), collections.Counter()
for pid, (name, parent, kib) in info.items():
    count[name] += 1
    held[name] += kib
    depth, seen = 1, {pid}
    while parent in info and info[parent][0] == name and parent not in seen:
        seen.add(parent)
        depth, parent = depth + 1, info[parent][1]
    chain[name] = max(chain[name], depth)
if not info:
    sys.exit(0)
gb = lambda n: f"{held[n] / 1048576:.1f} GB"
out = "By program: " + "; ".join(f"{n} x{count[n]} {gb(n)}" for n, _ in held.most_common(3)) + "."
for n, _ in held.most_common():
    if n == "claude":
        continue  # sessions start sessions; never one to stop
    if chain[n] >= CHAIN:
        out += f" RUNAWAY: {n} has started itself {chain[n]} times in a row ({count[n]} copies, {gb(n)}): stop what started it, then the copies."
    elif count[n] >= COPIES and held[n] >= COPIES_GB * 1048576:
        out += f" LIKELY RUNAWAY: {count[n]} copies of {n} ({gb(n)}): find what keeps starting them."
print(out + " A full cap is usually a bug (something growing without end, or far bigger than it needs to be), so find out what grew before you wait or retry.")
