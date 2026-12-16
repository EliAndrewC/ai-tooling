// What Enter should do, for GNOME Terminal, which sends the same byte for Enter and Shift+Enter. The
// spacebar-watch service writes "1" to the shift file while Shift is held. Anything but "1" (no service, an
// unreadable file) leaves Enter alone, so it still submits. Only chat:submit is rewritten: Enter in a menu
// keeps its meaning.
export async function enterAction(action, readShift) {
  if (action !== "chat:submit") return action
  try {
    return (await readShift()).trim() === "1" ? "chat:newline" : action
  } catch {
    return action
  }
}
