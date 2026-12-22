// Applies Eli's voice-to-text corrections to a piece of dictated text. Pure functions, no mods API, so
// node can test them directly (test-corrector.mjs) and register.js can import them.
//
// The rules come from ~/.claude/voice-corrections/corrections.json, in order. Four kinds:
//   { "from": "Asawa Ishii", "to": "Isawa Ishi" }        whole words, case-insensitive
//   { "from": "role", "to": "roll", "near": [...], "not_near": [...], "window": 5 }
//                                                         only when a `near` word/phrase is within
//                                                         `window` words, and no `not_near` one is;
//                                                         a phrase may include the word itself ("open role")
//   { "pattern": ", you know,(?= )", "flags": "i", "to": "" }   a JS regular expression ($1 etc.)
//   { "fillers": ["uh", "um"], "mid_only": ["ah"] }       verbal tics, struck with their commas (stripFillers)
// Optional on `from` rules: "case": "exact" matches only that exact spelling.
//
// Output case: a `to` with any capital letter is used as written (CLAUDE.md, Rokugan). An all-lowercase
// `to` is capitalized only at the start of a sentence, so "Role ..." -> "Roll ..." but "in Maine" ->
// "in main". Corrections must be idempotent: applying them twice gives the same text as once.

const WORD = "\\p{L}\\p{N}_'’"

function escapeRegex(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

// Whole-word match of `phrase`: not touching a letter, digit, underscore or apostrophe on either
// side, so "Don" never matches inside "Don't". Spaces in the phrase match any run of whitespace.
function wordRegex(phrase, flags) {
  const body = phrase.trim().split(/\s+/).map(escapeRegex).join("\\s+")
  return new RegExp(`(?<![${WORD}])${body}(?![${WORD}])`, flags)
}

function atSentenceStart(text, index) {
  const before = text.slice(0, index)
  return /^\s*$/.test(before) || /[.!?]["')\]]?\s+$/.test(before)
}

function caseFor(to, matched, text, index) {
  if (/\p{Lu}/u.test(to) || !to) return to
  if (/^\p{Lu}/u.test(matched) && atSentenceStart(text, index)) return to[0].toUpperCase() + to.slice(1)
  return to
}

function words(s) {
  return s.toLowerCase().match(new RegExp(`[${WORD}]+(?:[.-][${WORD}]+)*`, "gu")) || []
}

// True if any of `phrases` occurs as whole words in `context` (an array of lowercased words).
function contains(context, phrases) {
  const joined = " " + context.join(" ") + " "
  return phrases.some(p => joined.includes(" " + words(p).join(" ") + " "))
}

function contextOk(rule, text, index, length) {
  const window = rule.window || 5
  // Context stops at sentence ends, so one sentence's words don't trigger or veto the next one's.
  const head = text.slice(0, index).split(/[.!?;]+(?:\s+|$)/u).pop()
  const tail = text.slice(index + length).split(/[.!?;]+(?:\s+|$)/u)[0]
  const before = words(head).slice(-window)
  const after = words(tail).slice(0, window)
  // The matched words are part of the context, so a phrase can include them ("open role", "role call").
  const context = before.concat(words(text.slice(index, index + length)), after)
  if (rule.not_near && contains(context, rule.not_near)) return false
  if (rule.near && !contains(context, rule.near)) return false
  return true
}

// Strikes spoken fillers and the punctuation that came with them: "but, uh, I" -> "but I", "done. Um, not" -> "done. Not",
// "there? Uh," -> "there?", "is, uh... Does" -> "is... Does". `mid_only` words stay at a sentence start ("Ah, okay").
// Left alone: one inside `backticks` or touching a quote, and a bare one with no comma mid-sentence ("a trailing uh
// such as"): that is mostly someone writing about the word. Text before `floor` (typed, not dictated) is never changed.
export function stripFillers(text, re, midOnly, floor = 0) {
  for (let from = floor; ;) {
    re.lastIndex = from
    const m = re.exec(text)
    if (!m) return text
    const next = m.index + m[0].length
    const kept = text.slice(0, m.index).trimEnd()
    const gap = text.slice(kept.length, m.index)
    const rest = text.slice(next)
    const mark = m[2] || ""
    const atEnd = !rest.trim()
    const start = !kept || gap.includes("\n") || /[.!?…]["')\]]*$/.test(kept)
    const line = text.slice(text.lastIndexOf("\n", m.index) + 1, m.index)
    const comma = kept.endsWith(",")
    from = next
    if ((line.match(/`/g) || []).length % 2 || (kept.length < floor && gap.length && kept.length + gap.length < floor)) continue
    if (start) {
      if (midOnly.test(m[1]) || /[?!]/.test(mark)) continue
      let tail = rest.replace(/^[ \t]+/, "")
      // The next word takes over the capital, unless it isn't a plain word (a path, a name with a dot).
      if (/^\p{Lu}/u.test(m[1]) && /^\p{Ll}[\p{L}'’]*[,.;:?!]?(?=\s|$)/u.test(tail)) tail = tail[0].toUpperCase() + tail.slice(1)
      const lead = text.slice(0, m.index)
      from = tail ? lead.length : Math.max(kept.length, floor)
      text = tail ? lead + tail : text.slice(0, from)
    } else if (comma || mark) {
      // Its own two commas go together; with only the one before it, that comma belongs to the sentence.
      const strike = comma && (mark || atEnd) && kept.length > floor
      const head = strike ? kept.slice(0, -1) : kept.length >= floor ? kept : text.slice(0, floor).trimEnd()
      text = head + (mark === "," ? "" : mark) + (atEnd ? "" : rest)
      from = Math.max(head.length, floor)
    }
  }
}

// "uh" also matches Uh, uhh and uhhh; never UH or ER, which are acronyms.
function fillerRegex(list) {
  const one = w => `[${w[0].toLowerCase()}${w[0].toUpperCase()}]${escapeRegex(w.slice(1))}${escapeRegex(w.slice(-1))}*`
  return list.length ? list.map(one).join("|") : "(?!)"
}

export function compile(rules) {
  const compiled = []
  for (const rule of rules || []) {
    try {
      if (rule.fillers) {
        const midOnly = rule.mid_only || []
        const re = new RegExp(`(?<=^|\\s)(${fillerRegex(rule.fillers.concat(midOnly))})(\\.{2,}|[,.…?!])?(?=\\s|$)`, "gu")
        compiled.push({ rule, re, midOnly: new RegExp(`^(?:${fillerRegex(midOnly)})$`, "u") })
      } else if (rule.pattern) {
        const flags = (rule.flags || "").replace(/[gu]/g, "") + "gu"
        compiled.push({ rule, re: new RegExp(rule.pattern, flags) })
      } else if (rule.from && typeof rule.to === "string") {
        const flags = rule.case === "exact" ? "gu" : "giu"
        // Each word of `from`, lowercased: correct() skips the rule when one is missing from the text.
        const needles = rule.from.trim().toLowerCase().split(/\s+/)
        compiled.push({ rule, re: wordRegex(rule.from, flags), needles })
      }
    } catch (err) {
      // A bad pattern skips that rule only; voice-corrections check reports it
    }
  }
  return compiled
}

export function correct(text, compiled) {
  // Skip a `from` rule whose words aren't all in the text (plain substring test, lowercased) before running
  // its regex. A regex with \p{L} classes costs ~1.5 ms to compile on its first use in Node 12, so a fresh
  // process (`voice-corrections try`, run per dictation by whisper-toggle) spent ~250 ms on 145 rules that
  // mostly can't match. Exact: a whole-word, case-insensitive match contains each word as a substring.
  let lower = null
  for (const { rule, re, needles, midOnly } of compiled) {
    re.lastIndex = 0
    if (rule.fillers) {
      const before = text
      text = stripFillers(text, re, midOnly)
      if (text !== before) lower = null
      continue
    }
    if (rule.pattern) {
      const before = text
      text = text.replace(re, rule.to)
      if (text !== before) lower = null
      continue
    }
    if (lower === null) lower = text.toLowerCase()
    if (needles && !needles.every(n => lower.includes(n))) continue
    const source = text
    text = source.replace(re, (matched, ...rest) => {
      const index = rest[rest.length - 2]
      if ((rule.near || rule.not_near) && !contextOk(rule, source, index, matched.length)) return matched
      return caseFor(rule.to, matched, source, index)
    })
    if (text !== source) lower = null
  }
  return text
}

// Where `after` differs from `before`: the common prefix and suffix are kept, the middle is what was
// inserted or replaced (the dictated span). Returns { prefix, span, suffix } with prefix + span + suffix
// === after.
export function diffSpan(before, after) {
  let p = 0
  const max = Math.min(before.length, after.length)
  while (p < max && before[p] === after[p]) p++
  let s = 0
  while (s < max - p && before[before.length - 1 - s] === after[after.length - 1 - s]) s++
  return { prefix: after.slice(0, p), span: after.slice(p, after.length - s), suffix: after.slice(after.length - s) }
}

// Corrects only the part of `after` that differs from `before`. The span is widened to whole words
// (a dictated chunk can share its first letters with what was there), and the text before it is passed
// as context for sentence-start capitalization and `near` rules.
export function correctSpan(before, after, compiled) {
  let { prefix, span, suffix } = diffSpan(before, after)
  const head = prefix.match(new RegExp(`[${WORD}]*$`, "u"))[0]
  const tail = suffix.match(new RegExp(`^[${WORD}]*`, "u"))[0]
  prefix = prefix.slice(0, prefix.length - head.length)
  suffix = suffix.slice(tail.length)
  span = head + span + tail
  if (!span.trim()) return after
  // Fillers first, with the text before them in view but never changed.
  for (const { re, midOnly, rule } of compiled) {
    if (rule.fillers) span = stripFillers(prefix + span, re, midOnly, prefix.length).slice(prefix.length)
  }
  compiled = compiled.filter(c => !c.rule.fillers)
  // Correct prefix+span together so sentence starts and `near` context see what came before, then keep
  // the prefix exactly as it was (typed text is never changed).
  const fixed = correct(prefix + span, compiled)
  const fixedPrefix = fixed.slice(0, prefix.length)
  if (fixedPrefix !== prefix) {
    // A rule reached back into the prefix; fall back to the span on its own.
    return prefix + correct(span, compiled) + suffix
  }
  return fixed + suffix
}

// Eli's inline dictation fixes: "(Third Dawn -> 3rd Dan)". Each side is 1-5 words of letters, digits,
// apostrophes, hyphens or dots. A footnote counts only when its left side also appears in the message
// outside the parentheses, and has 3+ letters, so "(input -> output)" or "f(x -> y)" written about code
// isn't taken as a dictation fix.
// Returns [{ full, from, to }]; stripFootnote removes one from the text along with the space before it.
const FOOTNOTE = /\(\s*([\p{L}\p{N}'’.-]+(?:\s+[\p{L}\p{N}'’.-]+){0,4})\s*->\s*([\p{L}\p{N}'’.-]+(?:\s+[\p{L}\p{N}'’.-]+){0,4})\s*\)/gu

export function findFootnotes(text) {
  const found = []
  for (const m of text.matchAll(FOOTNOTE)) {
    const [full, from, to] = m
    if (from === to || (from.match(/\p{L}/gu) || []).length < 3) continue
    const rest = text.slice(0, m.index) + text.slice(m.index + full.length)
    if (!wordRegex(from, "iu").test(rest)) continue
    found.push({ full, from, to })
  }
  return found
}

export function stripFootnote(text, full) {
  const i = text.indexOf(full)
  if (i < 0) return text
  let start = i
  while (start > 0 && /[ \t]/.test(text[start - 1])) start--
  return text.slice(0, start) + text.slice(i + full.length)
}
