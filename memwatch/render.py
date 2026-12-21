#!/usr/bin/env python3
"""render.py: cmem's one Python process (2026-12-21). It draws every pie and the disk-activity graphs, lays the blocks out
(beside.py) and, under --watch, cuts the frame to the window (fit-frame.py).

  render.py JOBDIR BLOCK... [-- TAIL]

Each BLOCK is a whole text, or "@@JOB:<name>" for a job cmem.sh wrote into JOBDIR instead of starting Python for it:
<name>.kind ("pie" or "act"), <name>.args (one argument per line), <name>.in (the pie's rows), <name>.nocolor (present =
NO_COLOR). TAIL is printed after the layout (the NOTE/WARNING lines). CMEM_FIT_ROWS set = fit the whole frame to that
many rows.

WHY: cmem started Python seven times a run (five pies, the disk graphs, the layout) and once more per --watch frame to
fit it: about 0.7 of its 2.1 CPU-seconds, most of it Python's own start-up. pie.py, disk-activity.py, beside.py and
fit-frame.py keep their command lines; this file only calls them in-process.
"""
import contextlib, importlib.util, io, os, sys

HERE = os.path.dirname(os.path.realpath(__file__))


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


pie, activity, beside, fitframe = (load(n) for n in ("pie", "disk-activity", "beside", "fit-frame"))


def read(path, default=""):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def run_job(jobdir, name):
    """The job's output, as the script it stands for would have printed it (without the newline $( ) drops)."""
    base = os.path.join(jobdir, name)
    kind = read(base + ".kind").strip()
    args = [a for a in read(base + ".args").split("\n") if a != ""]
    nocolor = os.path.exists(base + ".nocolor")
    saved_env, saved_in = os.environ.get("NO_COLOR"), sys.stdin
    out = io.StringIO()
    try:
        if nocolor:
            os.environ["NO_COLOR"] = "1"
        sys.stdin = io.StringIO(read(base + ".in"))
        with contextlib.redirect_stdout(out):
            if kind == "pie":
                pie.main(args)
            elif kind == "act":
                activity.main(*args[:2])
    finally:
        sys.stdin = saved_in
        if saved_env is None:
            os.environ.pop("NO_COLOR", None)
        else:
            os.environ["NO_COLOR"] = saved_env
    return out.getvalue().rstrip("\n")


def main(argv):
    jobdir, rest = argv[0], argv[1:]
    tail = ""
    if "--" in rest:
        i = rest.index("--")
        rest, tail = rest[:i], "".join(rest[i + 1:])
    blocks = [run_job(jobdir, b[len("@@JOB:"):]) if b.startswith("@@JOB:") else b for b in rest]
    text = "\n".join(beside.lay_out(blocks)) + "\n"
    if tail:
        text += "\n" + tail
    rows = os.environ.get("CMEM_FIT_ROWS")
    if rows:
        sys.stdout.write(fitframe.fit(text, int(rows)))
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main(sys.argv[1:])
