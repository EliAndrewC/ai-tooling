#!/usr/bin/env python3
"""spacebar-watch: publish whether the space bar and Shift are held, for the voice-corrections mod.

Why: Claude Code's voice dictation records while space is held, and Eli pauses for 10+ seconds mid-sentence
while holding it. The voice-corrections mod must never rewrite the prompt box during a recording, and no
timer can tell a thinking pause from the end of a recording. Wayland gives apps no global key state, so
this reads the kernel's keyboard devices directly.

Shift (2026-12-16): GNOME Terminal sends the same byte for Enter and Shift+Enter, so the mod asks this
service whether Shift is held and turns Shift+Enter into a new line.

Security: the input devices are root:input. Rather than put Eli in the `input` group (every process of his
could then log every key, passwords included), this one process runs as the installing user with `input` as a
supplementary group (spacebar-watch.service), watches KEY_SPACE, the two Shift keys and Enter only, and
publishes only those.

State file: ~/.claude/voice-corrections/spacebar (under ~/.claude so dev containers see it through their
~/.claude mount). Written atomically (temp + rename), only on a transition:
    0                  space is down on some keyboard
    <epoch ms>         every keyboard's space is up; the time of the last release
Beside it, `shift`: 1 while either Shift key is held on some keyboard, else 0. The unit removes it when the
service stops, so a crash with Shift down can't leave every Enter making a new line.

Key file, in RAM (2026-12-19): <--ram-dir>/voice-keys, one line "<shift 0|1> <enter ms> <enter shift 0|1>":
whether Shift is held now, when Enter was last pressed (the kernel's timestamp), and whether Shift was held at
that moment. The mod uses it for Shift+Enter, so neither a slow session (Shift already released when it gets to
the key) nor a stalled SSD matters. Measured under diagram builds: 3% of writes to the files above took over
50 ms, the worst 664 ms. Those are written by a thread, so a stall there never delays the RAM file. --ram-dir is
Claude's socket folder, the one tmpfs folder containers share; it is never created here, and until a session
makes it only the files above exist.
The mod reads `spacebar` on every poll tick: "0" = recording may be in progress; a timestamp = released at that time.

Keyboards: every /dev/input/event* whose key capabilities include KEY_SPACE (laptop keyboard, USB and
Bluetooth keyboards, ydotoold's virtual one). Rescanned every 2 s for hotplug; a device that errors is dropped
(and its keys counted as up). On (re)open, EVIOCGKEY gives the current state, so a key already held counts.

Run by spacebar-watch.service (installed by fix-voice-corrections.sh). Foreground test, as root or with
input access:  spacebar-watch.py --state /tmp/spacebar-test --verbose
"""
import argparse
import fcntl
import glob
import os
import select
import struct
import sys
import threading
import time

EV_KEY = 1
KEY_SPACE = 57
SHIFT_KEYS = (42, 54)  # left, right
ENTER_KEYS = (28, 96)  # main, keypad
WATCHED = (KEY_SPACE, *SHIFT_KEYS)
KEY_MAX = 0x2FF
EVENT = struct.Struct("llHHi")  # struct input_event on 64-bit: timeval, type, code, value
KEYBITS_LEN = KEY_MAX // 8 + 1
EVIOCGKEY = (2 << 30) | (KEYBITS_LEN << 16) | (ord("E") << 8) | 0x18
RESCAN_SECONDS = 2.0


def has_space_key(event_path):
    """True if the device's key capability bitmap includes KEY_SPACE (from sysfs; no device access needed)."""
    name = os.path.basename(event_path)
    try:
        with open(f"/sys/class/input/{name}/device/capabilities/key") as f:
            words = f.read().split()
    except OSError:
        return False
    # Space-separated hex words, most significant first; each word is one unsigned long (64 bits here).
    bits = 0
    for word in words:
        bits = (bits << 64) | int(word, 16)
    return bool(bits >> KEY_SPACE & 1)


def keys_down_now(fd):
    """The watched keys held on this device right now."""
    buf = bytearray(KEYBITS_LEN)
    fcntl.ioctl(fd, EVIOCGKEY, buf)
    return {k for k in WATCHED if buf[k // 8] >> (k % 8) & 1}


def write(path, value):
    """Atomic: a reader sees the old line or the new one, never a partial one."""
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(value + "\n")
    os.replace(tmp, path)


class DiskWriter(threading.Thread):
    """Writes files on the SSD without holding up the key loop. Only the newest value per file matters."""

    def __init__(self):
        super().__init__(daemon=True)
        self.todo = {}  # path -> value
        self.cond = threading.Condition()

    def put(self, path, value):
        with self.cond:
            self.todo.pop(path, None)
            self.todo[path] = value
            self.cond.notify()

    def run(self):
        while True:
            with self.cond:
                while not self.todo:
                    self.cond.wait()
                path = next(iter(self.todo))
                value = self.todo.pop(path)
            try:
                write(path, value)
            except OSError as e:
                print(f"can't write {path}: {e}", file=sys.stderr, flush=True)


class Watcher:
    def __init__(self, state_path, ram_dir=None, verbose=False):
        self.state_path = state_path
        self.verbose = verbose
        self.devices = {}  # path -> fd
        self.down = set()  # (path, key code) of every watched key held
        self.published = None
        self.shift_path = os.path.join(os.path.dirname(state_path), "shift")
        self.shift_published = None
        self.ram_path = os.path.join(ram_dir, "voice-keys") if ram_dir else None
        self.ram_published = None
        self.enter = (0, 0)  # ms of the last Enter press, and whether Shift was held then
        self.disk = DiskWriter()
        self.disk.start()

    def log(self, msg):
        if self.verbose:
            print(msg, file=sys.stderr, flush=True)

    def rescan(self):
        for path in sorted(glob.glob("/dev/input/event*")):
            if path in self.devices or not has_space_key(path):
                continue
            try:
                fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            except OSError as e:
                self.log(f"skip {path}: {e}")
                continue
            self.devices[path] = fd
            try:
                self.down |= {(path, k) for k in keys_down_now(fd)}
            except OSError:
                pass
            self.log(f"watching {path}")

    def drop(self, path):
        os.close(self.devices.pop(path))
        self.down = {(p, k) for p, k in self.down if p != path}
        self.log(f"dropped {path}")

    def shift_held(self):
        return int(any(k in SHIFT_KEYS for _, k in self.down))

    def publish(self):
        self.publish_ram()  # first: Shift+Enter waits on it
        self.publish_shift()
        self.publish_space()

    def publish_ram(self):
        if not self.ram_path:
            return
        value = f"{self.shift_held()} {self.enter[0]} {self.enter[1]}"
        if value == self.ram_published:
            return
        try:
            write(self.ram_path, value)
        except OSError as e:  # no session has made the folder yet, or the login session is gone
            self.log(f"can't write {self.ram_path}: {e}")
            return
        self.ram_published = value

    def publish_shift(self):
        value = str(self.shift_held())
        if value != self.shift_published:
            self.disk.put(self.shift_path, value)
            self.shift_published = value
            self.log(f"shift {value}")

    def publish_space(self):
        value = "0" if any(k == KEY_SPACE for _, k in self.down) else None
        if value is None:
            if self.published not in (None, "0"):
                return  # still up; keep the original release time
            value = str(int(time.time() * 1000))
        if value == self.published:
            return
        self.disk.put(self.state_path, value)
        self.published = value
        self.log(f"published {value}")

    def read_events(self, path):
        fd = self.devices[path]
        try:
            data = os.read(fd, EVENT.size * 64)
        except BlockingIOError:
            return
        except OSError:
            self.drop(path)
            return
        if not data:
            self.drop(path)
            return
        for off in range(0, len(data) - EVENT.size + 1, EVENT.size):
            sec, usec, etype, code, value = EVENT.unpack_from(data, off)
            if etype == EV_KEY and code in WATCHED:
                if value == 0:
                    self.down.discard((path, code))
                else:  # 1 press, 2 autorepeat
                    self.down.add((path, code))
            elif etype == EV_KEY and code in ENTER_KEYS and value:  # events come in order, so Shift is as of this press
                self.enter = (sec * 1000 + usec // 1000, self.shift_held())

    def run(self):
        os.makedirs(os.path.dirname(self.state_path), exist_ok=True)
        self.rescan()
        self.publish()
        next_scan = time.monotonic() + RESCAN_SECONDS
        while True:
            fds = {fd: path for path, fd in self.devices.items()}
            timeout = max(0.0, next_scan - time.monotonic())
            ready, _, _ = select.select(list(fds), [], [], timeout)
            for fd in ready:
                if fds[fd] in self.devices:
                    self.read_events(fds[fd])
            if time.monotonic() >= next_scan:
                self.rescan()
                next_scan = time.monotonic() + RESCAN_SECONDS
            self.publish()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--state", default=os.path.expanduser("~/.claude/voice-corrections/spacebar"))
    ap.add_argument("--ram-dir", help="existing tmpfs folder for the voice-keys file")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()
    Watcher(args.state, args.ram_dir, args.verbose).run()


if __name__ == "__main__":
    main()
