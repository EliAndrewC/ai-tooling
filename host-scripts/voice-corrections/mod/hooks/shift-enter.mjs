// What Enter should do, for GNOME Terminal, which sends the same byte for Enter and Shift+Enter. The
// spacebar-watch service says whether Shift was held when Enter was pressed. Only chat:submit is rewritten:
// Enter in a menu keeps its meaning. With no answer (no service, unreadable files) Enter still submits.
//
// readKeys: the service's RAM file, "<shift now> <ms of the last Enter> <shift held at that Enter>".
// readShift: the older file on the SSD, "1" while Shift is held; for a container without the RAM folder.
//
// The press is judged by its own record, not by whether Shift is down now: a busy session gets to the key up to
// a second late, after Shift was released (measured 2026-12-19; Shift+Enter then submitted "sometimes").
const FRESH_MS = 3000
const TRIES = 3      // the engine gives the whole hook 50 ms
const RETRY_MS = 4

let lastEnter = 0    // the newest press already used, so one record never answers for two presses

export async function enterAction(action, { readKeys, readShift, now, sleep }) {
  if (action !== "chat:submit") return action
  const pick = held => (held ? "chat:newline" : action)
  try {
    let shiftNow = false
    for (let i = 0; i < TRIES; i++) {
      if (i) await sleep(RETRY_MS)
      const [shift, ms, held] = (await readKeys()).trim().split(" ")
      const at = Number(ms)
      if (!(at >= 0) || held === undefined) throw new Error("bad key file")
      shiftNow = shift === "1"
      if (at > lastEnter && (await now()) - at < FRESH_MS) {
        lastEnter = at
        return pick(held === "1")
      }
    }
    return pick(shiftNow)  // no record of this press (a key sent by a program)
  } catch {}
  try {
    return pick((await readShift()).trim() === "1")
  } catch {
    return action
  }
}
