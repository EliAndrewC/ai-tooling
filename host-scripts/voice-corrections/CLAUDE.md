# voice-corrections: fix dictated prompt text before it is sent

Load this file when: dictated text in Claude Code isn't being corrected (or is corrected wrongly), you're
adding or changing a correction rule, you're changing the mod or the space-bar service, or an unsent
prompt was lost and you want it back ("Unsent drafts"), or Shift+Enter submits instead of making a new line
("Shift+Enter").

Claude Code's voice dictation (hold space) mishears names and game terms the same way every time (Asawa
Ishii → Isawa Ishi, role → roll). This mod fixes them **in the prompt box**: once Eli releases space and
the box has been still for 1 s, the dictated text is rewritten in place, so he sees the corrected text
before pressing Enter. If he presses Enter sooner, the same correction is applied on submit.

| Piece | What it does |
|---|---|
| `mod/` | The Claude Code mod. `hooks/register.js` polls the prompt box every 100 ms (and autosaves unsent drafts, below), `hooks/corrector.mjs` applies the rules. Loaded in every session through `CLAUDE_CODE_PLUGIN_DIRS`: host from `~/.bash_aliases` (`docs/shell/bash_aliases`), containers from launch-container's `~/.bashrc` block (`/host-scripts/voice-corrections/mod`). |
| `~/.claude/voice-corrections/corrections.json` | The rules, in order. Shared by host and containers through the `~/.claude` mount. Backed up to `corrections.json` here by the `voice-corrections-backup.path` user unit (`docs/claude-code/`). |
| `voice-corrections` (on PATH; containers: `/host-scripts/voice-corrections/voice-corrections`) | Adds, removes, lists and checks rules, with a file lock and atomic writes. `--help` has the rule format. |
| `spacebar-watch.py` + `.service`, installed by `fix-voice-corrections.sh` (Eli, sudo) | System service that publishes whether space is held to `~/.claude/voice-corrections/spacebar`: `0` while held, otherwise the epoch ms of the last release. Also whether Shift is held, to `shift` beside it (`1`/`0`), and, in RAM, whether Shift was held at the last Enter press: `/run/user/<uid>/cc-socks/voice-keys` ("Shift+Enter" below). |

## How it decides what to correct

- **Only dictated text.** Claude Code puts dictation into the box without firing any mods event
  (`prompt.edit` fires only for keys and pastes; probed 2026-10-27). So a box change that no keystroke
  explains, with space seen held just before or during it, is dictation. The corrected span is the diff
  between the box before and after. Typed text, pastes and recalled history are never changed.
- **Never mid-recording.** Eli pauses 10+ s with space held to think, so no timer can tell a pause from
  the end. Only the space-bar file can. Wayland gives apps no global key state, so the service reads
  `/dev/input` itself. It runs as eli with `input` as a supplementary group, so no other process gets
  keyboard access, and it publishes only the space key, Shift and Enter (when it was last pressed). Don't replace it with "add eli to the `input`
  group": that lets every process of his log every key.
- **Typing a key** (not space) before a dictation's correction lands: after the dictated text (a
  paragraph break, more typing), the correction is applied first and the key lands on the corrected
  text; inside it, the correction is dropped, since Eli is fixing it by hand. Don't go back to "any key
  cancels": a quick Shift+Enter after each paragraph left whole paragraphs uncorrected (2026-10-27).
- **Without the service** (state file missing), corrections happen on submit only.
- **A rule added mid-conversation** applies to the very next dictation: the mod re-reads the rules file
  (if its mtime changed) right before every correction and submit, besides every 2 s.
- **A session without the mod** (started from a shell older than the `CLAUDE_CODE_PLUGIN_DIRS` setting)
  applies nothing. `~/.claude/hooks/voice-mod-check.sh` (SessionStart) then shows a warning saying how
  to restart; a "rule that doesn't work" is usually this.
- The rewrite uses `$.prompt.fill` replace, which leaves the cursor at the end of the box.

## Verbal tics ("uh", "um", "ah")

One rule, `{"fillers": ["uh", "um", "ah"]}`, near the top of the file so the later rules see the text without them. It strikes the word with
its commas ("but, uh, I" -> "but I"), moves the capital ("done. Um, not" -> "done. Not") and drops a trailing "Uh,". Change the list:
`voice-corrections fillers uh um ah er` (`--mid-only W`: strike W only inside a sentence); turn off: `voice-corrections remove fillers`. Left alone: "hmm", anything in backticks or against a quote, UH/ER in capitals, and a bare one mid-sentence without commas. Both commas go
even where one belonged (his choice). Not a `pattern` rule: a replacement string can't move the capital.
Checked 2026-12-22 on 10,633 past prompts: 512 changed, no broken punctuation, idempotent.

", like," between two commas (also ", uh, like," and ", like, um,") is a `pattern` rule placed before the fillers rule, which would eat its comma, and not a `fillers` entry: as a filler it also turned "things I like, such as tea" into "things I such as tea".

## Shift+Enter makes a new line

GNOME Terminal (VTE 0.68) sends the same byte, `\r`, for Enter and Shift+Enter (measured 2026-12-16, also with
modifyOtherKeys and the kitty protocol requested). So on each Enter at the prompt the mod's `ui.key` hook asks the
service's `voice-keys` file whether Shift was held **when that Enter was pressed**, and if so runs `chat:newline`
instead of `chat:submit` (`mod/hooks/shift-enter.mjs`). Same on the host and in containers.

- **Don't go back to "is Shift held now", or to a file on the SSD.** Both made Shift+Enter submit "sometimes" under
  load (2026-12-19, measured for 2 min under diagram builds): 3% of the file writes took over 50 ms (worst 664; in
  RAM 1.3), and sessions fell up to 0.9 s behind, so Shift was already up when they looked.
- The file is in `cc-socks` because that is the one RAM folder containers share with the host. A container without it
  (`CONTAINER_PEERS=0`) uses the SSD `shift` file, with the old weakness.
- Unit sandbox: `ReadWritePaths` must name `/run/user/<uid>` itself; `ProtectHome` overrides `/run/user`.

- **Second check at submit (2026-12-22):** the engine gives the `ui.key` hook 50 ms, file reads included, and submits when a
  stalled session takes longer. `prompt.submit` has 10 s, so it asks `voice-keys` again: Shift held at a press under 3 s old
  means it refuses the submit (`{ drop }`; a dim "Shift+Enter: new line, not sent" shows) and the next tick adds the line at the
  cursor. Don't fill the box inside that hook: Claude Code restores a refused prompt itself, and the text came out twice.
  Not for prompts with images or slash commands.
- **It fails toward submitting:** no mod in the session, service stopped, or a session more than 3 s behind.
  Claude Code shows this as `voice-corrections: ui.key hook skipped: ran past its 50ms budget`: a plain Enter is
  unaffected, a Shift+Enter is caught by the second check. Its rate tracks host load (2026-12-20: about 1 a day all week, 7 in
  the hour the CPU sat at 100 C and throttled); the fix is the load, not the hook.
  The unit deletes `shift` and `voice-keys` when the service stops, so a crash with Shift down can't block submitting.
- **No "Shift was released a moment ago" window:** prompts end in `?` and `!`, and those would stop submitting.
- **Always available:** Alt+Enter and Ctrl+J.
- **Can't work, don't suggest:** a `shift+enter` entry in `keybindings.json`, `/terminal-setup`, tmux
  `extended-keys`. The terminal never sends the difference. A terminal with extended keys (Ghostty, Kitty,
  WezTerm) would not need the hook.

## Unsent drafts (autosave)

The same 100 ms poll keeps the prompt box on disk, typed or dictated, in `~/.claude/prompt-drafts/`
(shared by host and containers; files older than 14 days are removed at session start):

- `<session id>.txt`: the box as of the last 2 s, once it is 40+ characters. Emptied when the box is
  (a sent prompt is in `~/.claude/history.jsonl`). It survives the session being killed or crashing.
- `<session id>.<UTC time>Z.cleared.txt`: a draft of 200+ characters that left the box without being
  sent (Ctrl+C, Esc Esc, recalled history over it): less than half of it remained.

Get one back: `ls -lt ~/.claude/prompt-drafts | head`, then `cat` the file (the session id is the
transcript's file name). Running sessions pick up a change to the mod without a restart (seen
2026-11-26: the days-old diagram session began saving drafts minutes after the install). Why it exists: 2026-11-26, a 15-minute dictated draft seemed lost when a container
tab dropped (it was still in the box; the launcher now reattaches by itself).

## `(X -> Y)` footnotes

When a submitted prompt (typed or dictated) contains "(Third Dawn -> 3rd Dan)", the mod runs
`voice-corrections add "Third Dawn" "3rd Dan"`, applies the swap to that message, removes the footnote, and
adds a `voice-corrections:` context line so Claude mentions it (or adds the rule itself if the CLI refused).
It only counts as a footnote when each side is 1-5 plain words, the left side has 3+ letters and also
appears elsewhere in the message, so "map each field (input -> output)" or "f(x -> y)" is left alone.

## Rules

`voice-corrections --help` documents them. In short: `from`/`to` whole-word swaps (case-insensitive;
a `to` with a capital is used as written, an all-lowercase one is capitalized only at a sentence start),
`near`/`not_near` context gates (roll vs role), and JavaScript `pattern`s. Each rule may carry `examples`
(`[dictated, expected]`), which `check` runs, along with an idempotency check (a second pass must change
nothing). `add` refuses a rule that fails either.

Leave a mis-hearing out when context can't decide it reliably (heat → Hida, worthy → wealthy,
think → feint). A wrong rewrite is worse than a missed one.

## Test

- Unit tests: `node host-scripts/voice-corrections/mod/hooks/test-corrector.mjs ~/.claude/voice-corrections/corrections.json`
  and `cd host-scripts/voice-corrections/mod && claude plugin test` (mod logic with a fake clock, box and space bar).
- Footnotes: send "how Rakugani budgeting works (Rakugani -> Rokugani)"; Claude should get "how Rokugani
  budgeting works" plus a context line, and `voice-corrections list Rakugani` shows the rule.
- Rules: `voice-corrections check`; `voice-corrections try "the Asawa Ishii third DOM technique"`.
- Service: `fix-voice-corrections.sh --check` while holding space in another window shows `space: held`
  (and `shift: held` for Shift; `key file:` gives the last Enter and whether it was with Shift).
- Shift+Enter: in a new `claude`, on the host and in a container, type a word, Shift+Enter, another word: two
  lines in the box. Enter then submits. The test kit can't raise prompt keys, so do this after any change to
  the `ui.key` or `prompt.submit` hook. For the second check, put `await $.clock.sleep(200)` first in a copy's `ui.key` hook. Try a change in a copy of `mod/` first: running sessions load edits here at once.
- Live: start a new `claude`, `/plugin` shows `voice-corrections` active. Dictate "the Asawa Ishii
  school", release, wait a second: the box changes to "the Isawa Ishi school".
- Drafts: in a new `claude`, type 200+ characters and wait 3 s: `~/.claude/prompt-drafts/<id>.txt` holds
  them. Press Ctrl+C: a `.cleared.txt` copy appears and `<id>.txt` is empty.
- Diagnose: `VOICE_CORRECTIONS_DEBUG=1 claude` logs every decision to `~/.claude/voice-corrections/debug.log`.
