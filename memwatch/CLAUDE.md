# memwatch, memguard, cmem: Claude dev containers and memory

Load this file when: a session was told about a memory warning or an OOM kill, memguard killed something,
you want to know how much of the containers' memory cap is in use or how much disk each container takes,
or you're changing any of these.

The dev containers (started by `launch-container`, `host-scripts/launch-container.sh`) share one memory
limit, the user-level `claude-containers.slice` (see the launcher's header for its numbers). These tools
watch that slice. Files: `memwatch-events.sh` (producer, user service `memwatch`, unit `memwatch.service`
here), `memlib.sh` (the shared "memory in use" measure), `memguard.py` (the kill), `cmem.sh` (on PATH as
`cmem`; its pies are `pie.py`, its columns `beside.py`, its disk graphs `disk-activity.py`, all run in one Python process by `render.py`), `host-priority.sh` (a lower cap for a meeting, then back), `cdisk-scan.sh` (per-container disk sizes for `cmem`, user timer `cdisk-scan.timer`), and the consumer hook `hooks/memwatch-hook.sh` (installed by `hooks/install.sh`).

Install: `cp memwatch/memwatch.service ~/.config/systemd/user/ && systemctl --user daemon-reload &&
systemctl --user enable --now memwatch`; for cmem's disk figures `cp memwatch/cdisk-scan.{service,timer}
~/.config/systemd/user/ && systemctl --user daemon-reload && systemctl --user enable --now cdisk-scan.timer`; then wire `memwatch-hook.sh` as in `hooks/settings.example.json`.

## `cmem`: how much of the container cap is in use (2026-10-01)

`cmem` (`memwatch/cmem.sh`, on PATH as `cmem`) splits the cap into
in use (memlib.sh's measure, same as memwatch; also per container with its Claude sessions; a `claude` process with a terminal counts as a session, one without, e.g. `claude -p` launched by a script, as "headless") + caches (file cache and dentry/inode cache, freed
on demand) + unused = cap, and prints AVAILABLE = unused + caches (and how much is left before
the memwatch warning), plus the laptop's `MemAvailable` (free + droppable file cache; excludes tmpfs/shmem). The figures are rounded so the column adds up. Use it before starting another container session. `cmem --watch` (or `-w`) refreshes every 10 s, `cmem --watch 3` every 3 s; the terminal title reads `cmem` while it runs and is restored on Ctrl-C (xterm title stack, which gnome-terminal supports). `--watch` is cmem's own redraw loop on the alternate screen, not `watch(1)`: Ubuntu 22.04's procps 3.3.17 `watch` can't pass 24-bit color, so don't go back to it.
Below that it prints CPU and disk (next sections).
htop can't show this split: it only shows the whole laptop. If the laptop has less available than
the containers have left, the laptop's RAM is the real limit, and `cmem` says so.

## `host-priority`: a lower cap for a while (2026-12-18)

`host-priority.sh` (on PATH as `host-priority`): `rpg` (8G, 3 h), `meeting` (8G, 90 min), `CAP TIME` (`7G 2h`), `status`,
`off`; a preset takes another time too (`rpg 4h`). It sets the containers' slice `MemoryHigh`=`MemoryMax`=CAP, writes
`~/.local/state/host-priority/state` (`<until epoch> <cap> <label>`), and an enabled user timer
`host-priority-revert.timer` (`OnCalendar`=end, `Persistent=true`, so a reboot still reverts at the next login) runs
`off auto`. Start and end each post a broadcast memwatch event (every session, 60 min; flock on `.host-priority.lock`
because memguard writes events too) and a desktop notification. `launch-container.sh` keeps the lower cap while the state
is active. Only lowers (4G floor; not above the normal `CONTAINER_SLICE_MAX`, 10G). Lowering below what the containers hold
drops their caches first; if their processes need more, memguard or the kernel kills one. Test without touching the real
slice: `HOST_PRIORITY_SLICE=hp-test.slice HOST_PRIORITY_STATE=<dir> MEMWATCH_DIR=<dir with events/ and latest>
HOST_PRIORITY_TIMER=hp-test-revert HOST_PRIORITY_QUIET=1` after `systemctl --user start hp-test.slice`, then `rpg 1` and
wait a minute: `status` says normal, `events/` has the start and end notices.

## `call-watch`: the call mode by itself (2026-12-18)

The backup for when Eli forgets `host-priority`: user service `call-watch` (`call-watch.service` here; install `cp
memwatch/call-watch.service ~/.config/systemd/user/ && systemctl --user daemon-reload && systemctl --user enable --now
call-watch`). Every 5 s it lists PulseAudio source-outputs and counts one only if its
`application.process.binary` is on the allowlist (`zoom`, `ZoomWebviewHost`, Chrome/Chromium, Discord: the native Zoom
app, and Discord/Zoom in Chrome). Dictation (`parecord`/`pacat`, nerd-dictation) and Claude Code's voice never
count: allowlist, not denylist. **Chrome's microphone is a call only if a Discord or Zoom tab was the window in front at some moment while the stream
ran** (title pattern `TABS`), or after 15 min of it (2026-12-31: Eli dictated into a website, the cap fell to 8 GB for 4 min and memguard killed two karo
processes; his calls are only Zoom and Discord). PulseAudio doesn't say which tab records. Limit: looking at Discord while dictating elsewhere counts as a
call. Google Meet counts only by the 15 min. Test: `memwatch/test-call-watch.sh` (~5 s). A call for 6 polls in a row (~30 s) starts `host-priority 8G 6h call` if no mode is
on; 24 polls without a stream (~2 min) ends it (`off call-ended`), only if the mode is still `call`. A manual mode (rpg, meeting,
custom) is never ended by it; if one runs out mid-call, call mode follows. `host-priority off` during a call holds it off
until that call is over. `call-watch --once` prints what it sees now. Log: `journalctl --user -u call-watch`.
Not yet confirmed on a real call: whether Discord in Chrome keeps the mic stream while self-muted (check with `--once`).
Test without the real slice: a copy of `pacat` named `chrome` (`chrome --record /dev/null`) is a fake call; run it with
`host-priority`'s test variables (section above) and `CALL_WATCH_POLL=1 CALL_WATCH_END_POLLS=3`.

## `cmem` pie charts (2026-12-18)

**Layout (2026-12-19):** two blocks to a row when the terminal is wide enough (Eli's window is 141x41; keep the widest line
under that and the whole output under 41 lines). `--watch` also cuts each frame to the window's height (`fit-frame.py`, keeping the NOTE/WARNING lines and saying how
many lines were cut), so the top never scrolls away; its size comes from `stty size </dev/tty` (`tput lines` in `$( )`
fell back to 24). The CPU/disk-activity row is ~1 column from stacking at 141: one more digit (load 100.50, 2026-12-21)
stacked it and ran to 48 lines, hence the one-decimal load. `test-cmem-layout.sh` pins both. Every pie is one size, 20 columns by 10 rows (`pie.py` DIAMETER; Eli 2026-12-21: same size
everywhere, two rows bigger than the old 16); the short labels ("= total", "busy, load", "(36%)") are what keep the three
pairs within 141 columns at that size, else one under the other: laptop RAM without the containers | containers'
RAM; CPU | disk activity; laptop disk | disk image. `beside.py` does it; NOTE lines go under everything. Piped output is
always one column, without color.

**External drive** (2026-12-29): while `/mnt/ext/builds` (`CMEM_EXT`) is mounted, Disk activity also shows `ext. read`, `ext. write` and an `ext. drive` line with its speed and free space, as text on purpose (it won't fill up, so no pie).
**Held by the write limit** (2026-12-29): while the containers' write limit is on (`io.max` of `claude.slice`, `CMEM_IOMAX`), an image write that took 50 ms or more, and over four times the drive's own average, is blue and says `limit` instead of slow/STALL: it waited for the limit, not for the drive. An estimate per sample; over 100 ms, 41% look like this with the limit on, 7% with it off.
**Disk activity** (`disk-activity.py`) graphs the last 10 minutes of writes, reads and four delays (ms per read and
per write, for the whole drive and for the diagram image alone; reads: green < 10, yellow < 20, red from 20; writes: 50 / 100,
a guess, since programs rarely wait for writes) plus the total written today, from the disk columns of this-laptop's `sysmon` log
(`CMEM_SYSMON_LOGS`). Not a pie and not a "% of maximum": the drive has no fixed maximum (it has stalled at 10 MB/s), so the
read delay is what shows a bottleneck. "drive" is everything, the image included: the kernel has no delay figure for the desktop
alone, so its share shows as "desktop + apps" waiting for disk. "diagram" slow with "drive" fast = the image's own queue. Test both: `./test-cmem-layout.sh`.

**Notes and warnings (Eli, 2026-12-19):** orange NOTE = could become a problem, red WARNING = is one now, warnings first. Don't
call a possible limit the limit. RAM: NOTE under 3 GB available when that is also less than the containers' cap lets them take (Eli, 2026-12-30: without the 3 GB it showed at 7.8 GB, with the containers idle);
WARNING when desktop programs waited for memory 5%+ of the last minute, the laptop has under 2 GB available, or the
containers waited 10%+. Disks: NOTE under 10% free, WARNING under 5%. The figures themselves turn orange/red too: laptop
AVAILABLE (3 / 2 GB), containers' AVAILABLE at memwatch's warning, "desktop + apps" waiting (10 / 25%), read delay (10 / 20 ms).

Laptop RAM (in use + caches + free = all RAM less what the containers hold, same measure as `inuse`), memory (containers + caches + unused = cap), CPU (containers + everything else + idle) and disk (containers, images,
everything else, free now), and each disk image (used + free now, live `df`; `~/l7r/diagram`, 2026-12-19) each get a pie at the left of their rows, under the section's first line; a `●` on a row
marks its slice. `pie.py` draws them: cmem builds each section's text with `@@N;` markers (N = slice position) and passes
the slices as `VALUE:COLOR` arguments. The pie is `▀` half blocks in 24-bit color (two square pixels per character), so
it comes out round; VTE 0.68 has no sixel, so real images aren't an option. Colors: each container keeps one palette
slot (1-5, alphabetical over running containers and the last disk scan) in every pie (an image's used slice takes the color of the container named like its folder), 6 = container images,
7 = everything else, gray = unused/free/idle, tan = caches. No pies (and the markers turn into plain indentation) when
stdout isn't a terminal, with `NO_COLOR=1`, with `cmem --no-pie`, or when a section doesn't fit beside its pie (the width
ignores a trailing `   (note)`). Test: `cmem | grep -c $'\e'` is 0; `COLUMNS=130 script -qc cmem /dev/null | grep -c
$'\e\[38;2'` is above 0; `cmem --no-pie` in a terminal has no color.

## `cmem` CPU section (2026-12-16)

Share of the whole laptop's CPU (all threads = 100%) for the laptop, each container and everything else, from
two samples at least 1 s apart (`/proc/stat`, each scope's `cpu.stat`), so `cmem` takes about a second. Then how
much of the last 10 s something waited for CPU or disk (PSI "some" avg10), for the containers' slice and for the
desktop (the highest of `session.slice`, `app.slice` and Xorg's scope). Containers waiting for CPU is by design:
`claude.slice` has a low weight so the desktop goes first. The desktop row is the one that means a slow laptop.
Test: `podman exec <c> timeout 5 sh -c 'while :; do :; done'` shows as 100/threads % for that container.

## `cmem` Disk section and `cdisk-scan` (2026-11-25)

`cmem` also prints the disk: live `df` (used, free, % free), then per container its total (its writable layer: what
it wrote outside its bind mounts, `/tmp`, `~/.cache`; plus the repo checkout on the host it works in, since 2026-12-16;
the inside/checkout columns were dropped 2026-12-21 to fit the disk image beside it), with the change over ~1 h and
~1 day, "container images" (with unused old layers), and "everything else" (host files, system; checkouts taken off). The checkout counts whole, untracked build
caches included: one project keeps 200+ GB of Rust build cache there only so it survives a container rebuild.
The split comes from what `df` said at the scan, with growth since on its own line, since a build cache moves
by GBs an hour and that drift would otherwise land in "everything else". Deltas show `-` until a reference scan has the
same parts. Under 10% free
it prints a NOTE. Per-container sizes come from `cdisk-scan.sh`'s cache, `~/.cache/cmem/disk-history.tsv`
(`<epoch> TAB <name> TAB <MB>`, 8 days kept; `checkout:<container>`, `_images`, `_used`, `image:<mountpoint>`), because a live `du` of a 200 GB layer
takes 2-4 min. The figures for a container you just stopped linger until the next scan.

The checkout is the bind mount whose destination is the container's working directory. `du` exiting 1 is normal (files
vanish under it during a build) and its totals are used; before 2026-12-16 that failed the whole scan, about 1 in 12.
Podman's `--format` turns tabs into spaces: keep `|` as the separator.

**Disk images are disks of their own (2026-12-17).** `~/l7r/diagram` is a 300 GB ext4 image file
(`~/.local/share/diagram.img`) loop-mounted on the laptop disk (this-laptop `docs/memory/diagram-fs-plan.md`). `loop_images`
in `memlib.sh` finds every writable loop device whose backing file is on the storage filesystem and is mounted (snaps are
read-only and skipped). `cmem` takes those files out of the laptop disk's size and use ("Laptop disk (461 GB, less 300 GB of
disk images…)"), and prints each image as its own block with its own pie: used, free, and its change since the scans ~1 h / ~1 day ago,
labelled with their real age ("in 8 h": the hourly scan skips while the disk is busy).
`cdisk-scan` matches it: a checkout on another filesystem is not listed (it's on the image, not the laptop disk), `_used` is
`df` less the image files, and each image's use is stored as `image:<mountpoint>`. Don't fold the image back into the laptop
figures: its fixed 300 GB says nothing about what fills the disk, and it pushed "everything else" to 337 GB. The history was
reset on 2026-12-17 because the older scans counted the checkout on the laptop disk.

The scan must never be what slows the laptop (its freezes are disk stalls). So: hourly; idle I/O class +
nice 19 + `IOWeight=10`/`CPUWeight=10` like `claude.slice` (idle class only works because the NVMe scheduler
is bfq; under `none`, which this laptop uses since 2026-12-23, it does nothing); skips when PSI io
"full" avg60 >= 5%; SIGSTOPs its own `du` while io full avg10 >= 5% and resumes below 2.5%; gives up after
30 min keeping the last figures. Tunables: `CDISK_SKIP_FULL`, `CDISK_PAUSE_FULL`, `CDISK_MAX_SECS`,
`CDISK_HISTORY`, `CDISK_STORAGE`. Don't match `du` by command line to pause or kill it: two scans (timer +
manual) run the same line, and the 2026-11-25 test killed the timer's scan that way; `dupids()` walks this
scan's own process tree.

- **Check it:** `systemctl --user list-timers cdisk-scan.timer`, `journalctl --user -u cdisk-scan` (one line
  per run: sizes, or "skipped"/"gave up"), `cmem | tail -12`.
- **Test without touching the live cache:** `CDISK_HISTORY=<scratch>/t.tsv CDISK_SKIP_FULL=0 ./cdisk-scan.sh`
  (must say skipped); `... CDISK_SKIP_FULL=100 CDISK_PAUSE_FULL=0 CDISK_MAX_SECS=12 ./cdisk-scan.sh` with a decoy
  `podman unshare du -x --block-size=1M -d 1 overlay` running: its own `du` shows state `T`, gives up at 12 s,
  and the decoy must survive. `CDISK_HISTORY=<scratch>/none.tsv cmem` shows the "no figures yet" hint.

## memwatch: sessions are told about warnings and OOM kills (2026-09-29)

Every Claude session (in the containers and on the laptop, main threads and subagents) is told
when the containers get within 1 GB of their cap, and when the kernel OOM-kills something in them. A
session whose job died with "Killed" / exit 137 then knows why, and doesn't just re-run it.

- **Producer:** `memwatch/memwatch-events.sh`, enabled user service `memwatch`. Every 10 s it reads
  the slice's **memory in use** and the `oom_kill` count in `memory.events`. In use is `inuse()` in
  `memwatch/memlib.sh` (shared with `cmem`): `memory.current − inactive_file − active_file −
  slab_reclaimable + file_mapped`, i.e. process and kernel memory plus mapped program code, without the
  file and dentry/inode caches the kernel frees before killing anything. Warnings, re-arming, per-container
  figures and memguard's near-cap gate all use it; the warning also gives the caches. Don't go back to
  subtracting only `inactive_file` (the 2026-09-30 "working set"): on 2026-11-19 a container that had
  stat'ed ~1.7 M files carried 5.4 GB of `slab_reclaimable` plus 2 GB of `active_file` against 1.7 GB of
  anon, the warning fired for hours, and memguard's gate stood open (20:02: "working set" 9.5 GB, 11% stalled).
  Raw `memory.current` is worse still (~50 warnings with no kill, 2026-09-29/30). Keep `file_mapped` counted:
  evicting mapped code is the 2026-10-02 thrash. Keep the awk `printf "%.0f"`: mawk's `%d` caps at 2 GB. It writes events to
  `~/.claude/memwatch/events/<seq>.txt` and `~/.claude/memwatch/latest`; `~/.claude` is mounted in
  every container. A kill message names the process, its container and its size, taken from `journalctl -k`
  (Eli is in `adm`). The warning is re-armed once usage falls 512 MB below the warning level.
- **Consumer:** `~/.claude/hooks/memwatch-hook.sh`, wired in `~/.claude/settings.json`. Its source is `hooks/memwatch-hook.sh`;
  after editing it, run `hooks/install.sh`.
  - PostToolUse / PostToolUseFailure / UserPromptSubmit → `deliver`: unseen events as
    `additionalContext`, once per session and once per subagent (`agent_id`).
  - Stop → `wait` (`asyncRewake`, timeout 24 h): if the turn ended with `background_tasks` or
    `session_crons`, it waits and exits 2 on a new event, which **wakes the idle session**. With nothing
    in flight it exits at once, so a session that's simply done is not woken; it sees the event with
    Eli's next prompt. The next Stop replaces the waiter.
  - An empty file `events/<seq>.quiet` marks an event that asks nothing of anyone (ram-hours' scheduled cap changes, 2026-12-26):
    it is shown in the next open turn and never wakes a session. Test: `hooks/test-memwatch-quiet.sh`.
  - Events are delivered for 60 min. A session or subagent seen for the first time gets only the last 10 min.
- **Gap:** work Claude launched outside its own task tracking (`nohup … &`) doesn't count as
  "something running", so that session isn't woken.
- **Messaging one session that `SendMessage` can't reach** (e.g. a container made before the shared socket
  folder): write a targeted event by hand. `events/<seq>.mine.txt` = the message, `events/<seq>.to` =
  `sid:<session id>` and/or `pid:<readlink /proc/<pid>/ns/pid>:<claude pid as the container sees it>`
  (`podman exec <c> pgrep -x claude`), `events/<seq>.txt` **empty** (an empty text reaches no one else;
  the hook skips it since 2026-11-28), then `latest` = `<seq> <epoch>`, each via a temp file + `mv`. Start the
  message by saying it isn't a memory event: the hook's header calls it one. Delivered when
  `seen/<session id>` reaches `<seq>`.
- **Why not the session inbox socket** (cross-session messaging, which would also wake idle
  sessions): its message format isn't documented, and reading it out of the binary was blocked
  (it touches the session token). `asyncRewake` is documented and does the same job.
- **Tested 2026-09-29, on the laptop:** a real OOM kill in a throwaway 300 MB cgroup
  (`MEMWATCH_SLICE=… MEMWATCH_LABEL=TEST`) gave the warning and then the kill event. Live delivery
  worked after a tool call in the main thread and in a subagent, and an idle session with a background
  job was woken ~5 s after the event. It shows in the transcript as "Stop hook blocking error" (only a
  label).
- **End-to-end in a container, 2026-09-29:** a throwaway container from the real `launch-container.sh`
  (`CONTAINER_PREFIX=mwtest CONTAINER_MEMORY=3g CONTAINER_SLICE=claude-memtest.slice
  CONTAINER_SLICE_HIGH=2G CONTAINER_SLICE_MAX=2G … --no-shell --no-ports --no-pull --no-apt --no-setup`,
  then `systemctl --user set-property --runtime claude-memtest.slice MemorySwapMax=0`). A second
  producer ran on that slice with `MEMWATCH_DIR=~/.claude/memwatch-test`, and the test session got the same
  `MEMWATCH_DIR`, so real sessions never saw the test events. The session ran a script growing to
  1.3 GB and then past 2 GB as a background task. It was **woken by the warning** while idle. When the
  kernel killed `python3` (1.8 GB, not Claude), Claude Code's own "exit code 137" notice woke it, and
  the kill notice arrived on its next tool call. Claude can't start the test session itself: the
  auto-mode classifier blocks launching `claude` ("Create Unsafe Agents"), even in auto mode, so Eli
  starts it (`podman exec -it -e MEMWATCH_DIR=… -w /memtest mwtest-memtest claude --permission-mode auto`).
  Don't `pkill -f memwatch-events` from a shell whose own command line contains that text: it kills
  the shell, and it stops the real service too.
- **Check it:** `systemctl --user status memwatch`, `ls ~/.claude/memwatch/events`, and
  `pgrep -af "memwatch-hook.sh wait"`, which lists the waiters of sessions paused on background work.
- **Print mode:** the Stop waiter exits at once in a `claude -p`/`--print` session (it walks up to the `claude` process):
  nobody can see a notice there, and a waiter kept finished headless diagram builders alive (2026-12-21). Test:
  `hooks/test-memwatch-printmode.sh` (~20 s, own `MEMWATCH_DIR`).
- **Turn off:** remove the `memwatch-hook.sh` entries from `~/.claude/settings.json` (a backup from
  before they were added is not kept in the repo), then `systemctl --user disable --now memwatch`.

## memguard: kill the biggest process when the containers thrash (2026-10-02)

Part of the `memwatch` service (no separate unit). Every 2 s `memwatch-events.sh` reads the slice's
`memory.pressure` and works out the share of time in which *every* task in the slice was stalled on memory.
At ≥ **10%** for **3 samples in a row** (~6 s), **and only if memory in use (memlib.sh) is within 1 GB of the cap**,
it runs `memwatch/memguard.py`. Every stalled sample logs in use, the raw figure, anon, `active_file`,
`slab_reclaimable`, the cap, and laptop RAM available. Don't drop the near-cap check. A disk/swap storm stalls the slice on memory too: on 2026-10-03 at
14:49 a Claude Code update put disk I/O stall at 25%, and the slice was 12–16% stalled at 6.3 of 10 GB.
memguard killed an innocent 0.3 GB process, which did nothing for the storm. It now logs `memguard: NOT
killing: …` instead. Reclaiming a huge dentry cache at the cap stalls the slice too (2026-11-19: 29–36% at
2/3 samples with ~2.6 GB in use), which the same gate now covers.
**Early kill (2026-12-22):** below that line it also kills when all three hold: in use within 2 GB of the cap, `active_file` at most 256 MB
(no file cache left to drop, so programs' own code is being re-read) and the third sample at ≥ 60% stalled. That state froze the desktop for
10-15 s while the gate refused for 2 min. The journal says `memguard: early: …`. On that day's log it would have added 12 kills to 9.
memguard.py:

1. Picks the process in the slice with the most anonymous memory. Never Claude Code, conmon, tini, tmux etc.
   Claude Code started by its versioned path has `comm` = its version (`2.1.321`); `is_claude()` matches that
   and `/claude/versions/` in the exe link (before 2026-11-19 the dry run picked a resumed session as victim).
2. Traces it to the Claude session(s) that started it. Every command a session runs inherits
   `CLAUDE_CODE_SESSION_ID` and `CLAUDE_PID`, even after `nohup`. memguard reads them from `/proc/<pid>/environ` of the process and its
   ancestors inside the same container, plus any `claude` ancestor. Nested `claude -p` inside a session's
   script: both are traced.
3. Kills it (SIGKILL). If the same session already had a memguard kill **1–15 min earlier** (its work
   refilled the cap: a kill-and-relaunch loop), it kills the victim's **whole command** instead. That is its
   Unix session, i.e. one Bash tool call, including any `make`/pool/loop that would relaunch it. If
   that group would include a `claude`, it tries the process group, else only the victim. Kills within 60 s of
   each other count as one episode (several workers may need killing), so they don't escalate.
4. Writes a memwatch event with two texts. The responsible session gets "MEMGUARD KILLED ONE OF YOUR
   PROCESSES … do NOT re-run it as it was, cut parallelism at least in half, next time the whole command
   goes" (or "…YOUR WHOLE COMMAND … tell the user"). Every other session gets "memguard killed X in the Y
   container, which belongs to another session; nothing of yours was killed; hold off on memory-heavy work".
   Files: `events/<seq>.txt` (general), `<seq>.mine.txt` + `<seq>.to` (match keys `sid:<id>` and
   `pid:<pid namespace>:<claude pid>`). The hook matches either key, so a session still gets its message
   after `/clear` changes its id. Kill history for the escalation: `~/.claude/memwatch/memguard-history.json`.

**Who filled the cap (2026-12-31):** the low-memory warning and both kill texts end with a line from `suspects.py`: the three programs holding
most, all their processes added up, and `RUNAWAY` when one has started itself 12+ times in a row (or `LIKELY RUNAWAY`: 150+ copies, 1 GB+).
memguard takes the biggest *process*, so a swarm escapes it: a test program that started itself held 5.9 GB in 394 copies while five innocent
processes died. By hand: `python3 -I memwatch/suspects.py <slice>`. Test: `memwatch/test-suspects.sh` (~1 s).

**A program that keeps starting itself goes as a whole (Eli, 2026-12-31):** when memguard is about to kill anyway, and one program has 12+ copies in a row
(`MEMGUARD_RUNAWAY_CHAIN`), each the child of the one before, holding more than the biggest process does, it kills all copies instead. A copy =
same container, same program file, exactly the same arguments, so nested shells and makes don't count. Claude Code never does (name, version number or
program file). Copies side by side are only named in the notice, not killed: that can be honest parallel work. It freezes them (SIGSTOP), looks again until
none is new, kills, and keeps looking for 3 s, because one copy caught between fork and exec begins the chain again. The process that started the first
copy stays. Test: `memwatch/test-memguard-runaway.sh` (~15 s, real processes in a scope of their own, with a fake `claude` chain that must live).

The kernel's own OOM kills (at the cap, without thrashing) are still reported by memwatch to everyone, but
can't be targeted: the process is gone before memwatch can read its environment.

- **Tuning:** `MEMGUARD_FULL_PCT` (10), `MEMGUARD_SAMPLES` (3), `MEMGUARD_INTERVAL` (2 s), `MEMGUARD_NEAR_CAP_MB` (1024),
  `MEMGUARD_EARLY_CAP_MB` (2048), `MEMGUARD_EARLY_FILE_MB` (256), `MEMGUARD_EARLY_PCT` (60; 1000 turns the early kill off),
  `MEMGUARD_EPISODE_GAP` (60 s), `MEMGUARD_REPEAT_WINDOW` (900 s), `MEMGUARD_DRY_RUN=1` (log only); set with
  `Environment=` in a drop-in for `memwatch.service`. The journal logs every 2 s sample at ≥ 2% stalled, to tune
  against. For scale: in the 2026-10-02 freeze the whole *system* was fully stalled on memory 20–60% of the
  time (the slice is at least that). Normal cap hits stay ≤ 1–2% system-wide. A small throwaway cgroup
  thrashing a file only reached 7–13%.
- **Test when it kills:** `memwatch/test-memguard-gate.sh` (~8 s, fake slices, dry run; ends `all passed`).
- **Test the near-cap gate by hand** with a fake slice dir (files `memory.max`, `memory.current`, `memory.stat`,
  `memory.events`, and `memory.pressure` whose `full … total=` climbs 60000 every 0.25 s), run with
  `MEMWATCH_SLICE=<dir> MEMWATCH_DIR=<scratch> MEMGUARD_INTERVAL=1 MEMGUARD_DRY_RUN=1 timeout 8 ./memwatch-events.sh`.
  At `memory.current` 10.3 GB: with `memory.stat` mostly `active_file`/`slab_reclaimable` (anon 2 GB) you should see
  no warning and `memguard: NOT killing`; with anon 9.7 GB, or a `memory.stat` holding only `anon`/`inactive_file`,
  or none at all, the warning fires and memguard.py runs.
- **Real-kernel check of the measure:** in `systemd-run --user --scope -p MemoryMax=1200M -p MemorySwapMax=0`,
  touch + stat 200k files and read a 400 MB file twice: `inuse` stays ~1 MB while `memory.current` is ~730 MB;
  then hold a 500 MB `bytearray`: `inuse` ~508 MB (2026-11-19).
- **Dry run against the real slice** (shows what it would kill and whom it would tell; touches nothing):
  `python3 memwatch/memguard.py --slice /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/claude.slice/claude-containers.slice --dir /tmp/mg --stall 0 --dry-run`
- **Tested 2026-10-02** in a 300 MB scope (`systemd-run --user --scope -p MemoryMax=300M -p MemorySwapMax=0`) with
  a 150 MB decoy named `claude` and a loop relaunching a 100 MB-anon + 150 MB-file scanner, producer run with
  `MEMWATCH_SLICE=<scope> MEMWATCH_DIR=<scratch> MEMWATCH_LABEL=TEST MEMGUARD_FULL_PCT=4 MEMGUARD_EPISODE_GAP=5`.
  First episode: killed the scanner only. After the relaunch: killed the whole command (loop + scanner), so
  nothing relaunched. The decoy was never touched. The hook gave this session the targeted texts (also under a
  different session id, by claude pid) and a session outside it the general text. The keys computed on the host for a
  diagram-container process matched the keys computed inside the container.

## cmem's own cost (2026-12-21)

One run took 6.2 CPU-seconds, so `--watch` (10 s) kept 60% of a core busy. Now it takes about 1.25 CPU-seconds (1.8 s wall,
1 s of it the CPU-sample pause). Don't re-add, because each one cost that much again:

- **A process per container process** (`$(cat /proc/PID/comm)` in `claudes()`): about 1,100 forks, 4 CPU-s. Use builtin `read`.
- **A Python start per pie or graph:** 7 starts, 0.6 CPU-s. `pie`/`act` in cmem.sh write a job to a temp folder and print
  `@@JOB:<name>`. `render.py` runs them in-process, then the layout, then (`CMEM_FIT_ROWS`, set by `--watch`) the fit.
  The scripts keep their command lines for tests and other callers.
- **`podman ps` every run:** 0.3 CPU-s. Names are cached in `~/.cache/cmem/names.tsv` (`CMEM_NAMES_CACHE`); podman is
  asked only when a `libpod-<id>.scope` id isn't in the cache.
- **A `cat` per loop device** (`memlib.sh loop_images`, ~30 snaps) and **an `awk` per GB figure** (`gb`).

Test: `test-cmem-layout.sh` counts the Python starts (1) and the podman calls (1, then 0 from the cache, 1 for an unknown
id). Measure with `/usr/bin/time -f "%e s, %U+%S CPU-s" cmem >/dev/null`.

