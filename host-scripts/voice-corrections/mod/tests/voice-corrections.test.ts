import { expect, mock, test } from 'claude-code/testing'
import { enterAction, slipped, withNewline } from '../hooks/shift-enter.mjs'

const DIR = '/home/test/.claude/voice-corrections'
const RULES = JSON.stringify({ rules: [
  { from: 'role', to: 'roll', near: ['dice', 'tact'] },
  { from: 'Asawa', to: 'Isawa' },
] })

// A fake world: the prompt box, the space-bar file, and what the mod wrote into the box.
function world(on, opts: { space?: boolean, draftsFail?: boolean, keys?: () => string } = {}) {
  const clock = mock.clock(on, { now: 1_000_000 })
  mock.env(on, { HOME: '/home/test' })
  const w = { box: '', space: String(1_000_000 - 5000), fills: [] as string[], clock, files: {} as Record<string, string>, writes: 0 }
  on('fs.stat', () => ({ value: { kind: 'file', size: 1, mtimeMs: 1, isLink: false } }))
  on('fs.exists', () => ({ value: false }))
  on('fs.write', ($, e) => {
    if (opts.draftsFail && e.path.includes('/prompt-drafts/')) return { deny: 'EROFS' }
    w.files[e.path] = e.text; w.writes++; return { value: undefined }
  })
  on('fs.read', ($, e) => {
    if (e.path.endsWith('corrections.json')) return { value: RULES }
    if (e.path.endsWith('spacebar')) return opts.space === false ? { deny: 'ENOENT' } : { value: w.space }
    if (e.path.endsWith('voice-keys') && opts.keys) return { value: opts.keys() }
    return { deny: 'unexpected read ' + e.path }
  })
  on('prompt.read', () => ({ value: { text: w.box, cursor: w.box.length } }))
  on('prompt.fill', ($, e) => { w.fills.push(e.text); w.box = e.text; return { isFilled: true } })
  on('prompt.submit', ($, e) => ({ text: e.text }))
  on('session.start', () => ({ cwd: '/work' }))
  return w
}

async function start($) {
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work' })
}

test('rewrites dictated text once space is up and the box has settled', async ($, on) => {
  const w = world(on)
  await start($)
  w.space = '0'                                   // hold space
  await w.clock.advance(300)
  w.box = 'make an open role'                     // provisional text streams in
  await w.clock.advance(300)
  w.box = 'make an open role for tact'
  await w.clock.advance(5000)                     // a long pause while still holding: no rewrite
  expect(w.fills).toEqual([])
  w.space = String(w.clock.now())                 // release
  await w.clock.advance(500)
  expect(w.fills).toEqual([])                     // not yet a full second
  await w.clock.advance(700)
  expect(w.fills).toEqual(['make an open roll for tact'])
})

test('leaves text alone that appeared without the space bar being held', async ($, on) => {
  const w = world(on)
  await start($)
  w.box = 'the role of dice'                      // e.g. recalled history
  await w.clock.advance(3000)
  expect(w.fills).toEqual([])
})

test('corrects at submit when Enter comes before the box settles', async ($, on) => {
  const w = world(on)
  await start($)
  w.space = '0'
  await w.clock.advance(200)
  w.box = 'an Asawa shugenja'
  await w.clock.advance(200)
  w.space = String(w.clock.now())
  await w.clock.advance(200)
  const out = await $.prompt.submit({ text: 'an Asawa shugenja' })
  expect(out.text).toBe('an Isawa shugenja')
  expect(w.fills).toEqual([])
})

test('without the space-bar service, corrects at submit only', async ($, on) => {
  const w = world(on, { space: false })
  await start($)
  w.box = 'an Asawa shugenja'
  await w.clock.advance(3000)
  expect(w.fills).toEqual([])
  const out = await $.prompt.submit({ text: 'an Asawa shugenja' })
  expect(out.text).toBe('an Isawa shugenja')
})

test('a typed prompt is submitted unchanged', async ($, on) => {
  const w = world(on)
  await start($)
  const out = await $.prompt.submit({ text: 'an Asawa shugenja' })
  expect(out.text).toBe('an Asawa shugenja')
})

test('typing a key while a correction waits cancels it; warm-up spaces do not', async ($, on) => {
  const w = world(on)
  on('prompt.edit', ($, e) => {
    const text = e.text.slice(0, e.start) + e.inputText + e.text.slice(e.end)
    return { text, cursor: e.start + e.inputText.length }
  })
  await start($)
  // First dictation, then a second hold whose warm-up space is typed before its text streams in
  w.space = '0'
  await w.clock.advance(200)
  w.box = 'an Asawa'
  await w.clock.advance(200)
  await $.prompt.edit({ origin: { kind: 'composer' }, text: 'an Asawa', cursor: 8, start: 8, end: 8, inputText: ' ' })
  w.box = 'an Asawa shugenja'
  await w.clock.advance(200)
  w.space = String(w.clock.now())
  await w.clock.advance(1500)
  expect(w.fills).toEqual(['an Isawa shugenja'])

  // A dictation, then a key typed INSIDE it before it settles: Eli is fixing it by hand, left alone
  w.space = '0'
  await w.clock.advance(200)
  w.box = 'an Isawa shugenja and Asawa'
  await w.clock.advance(200)
  w.space = String(w.clock.now())
  await $.prompt.edit({ origin: { kind: 'composer' }, text: w.box, cursor: 3, start: 3, end: 3, inputText: 'x' })
  w.box = 'an xIsawa shugenja and Asawa'
  await w.clock.advance(2000)
  expect(w.fills).toEqual(['an Isawa shugenja'])
})

test('a paragraph break typed right after a dictation lands on the corrected text', async ($, on) => {
  const w = world(on)
  on('prompt.edit', ($, e) => {
    const text = e.text.slice(0, e.start) + e.inputText + e.text.slice(e.end)
    return { text, cursor: e.start + e.inputText.length }
  })
  await start($)
  w.space = '0'
  await w.clock.advance(200)
  w.box = 'an Asawa shugenja'
  await w.clock.advance(200)
  w.space = String(w.clock.now())
  await w.clock.advance(300)                      // Enter pressed well inside the 1 s settle time
  const r = await $.prompt.edit({ origin: { kind: 'composer' }, text: w.box, cursor: 17, start: 17, end: 17, inputText: '\n' })
  expect(r.text).toBe('an Isawa shugenja\n')
  w.box = r.text
  await w.clock.advance(2000)
  expect(w.fills).toEqual([])                     // nothing left to rewrite
})

test('a (A -> B) footnote is added as a rule, applied, and removed', async ($, on) => {
  const w = world(on)
  const runs: string[][] = []
  on('process.run', ($, e) => { if (e.argv[0] !== 'find') runs.push(e.argv); return { value: { exitCode: 0, stdout: 'added', stderr: '' } } })  // find: the draft prune at start
  await start($)
  const out = await $.prompt.submit({ text: 'how Rakugani budgeting works (Rakugani -> Rokugani)' })
  expect(out.text).toBe('how Rokugani budgeting works')
  expect(runs.length).toBe(1)
  expect(runs[0].slice(1, 5)).toEqual([runs[0][1], 'add', 'Rakugani', 'Rokugani'])
  expect(runs[0][1]).toMatch(/voice-corrections\/mod\/\.\.\/voice-corrections$|\/voice-corrections$/)
})

test('a refused footnote is still applied to the message', async ($, on) => {
  const w = world(on)
  on('process.run', () => ({ value: { exitCode: 1, stdout: '', stderr: 'voice-corrections: refused, not idempotent' } }))
  await start($)
  const out = await $.prompt.submit({ text: 'the Third Dawn technique (Third Dawn -> 3rd Dan)' })
  expect(out.text).toBe('the 3rd Dan technique')
})

test('a rule added mid-session applies to the very next dictation', async ($, on) => {
  const clock = mock.clock(on, { now: 1_000_000 })
  mock.env(on, { HOME: '/home/test' })
  const w = { box: '', space: String(1_000_000 - 5000), fills: [] as string[] }
  let rules = JSON.stringify({ rules: [] })
  let mtime = 1
  on('fs.stat', () => ({ value: { kind: 'file', size: 1, mtimeMs: mtime, isLink: false } }))
  on('fs.exists', () => ({ value: false }))
  on('fs.write', () => ({ value: undefined }))
  on('fs.read', ($, e) => e.path.endsWith('corrections.json') ? { value: rules } : { value: w.space })
  on('prompt.read', () => ({ value: { text: w.box, cursor: w.box.length } }))
  on('prompt.fill', ($, e) => { w.fills.push(e.text); w.box = e.text; return { isFilled: true } })
  on('session.start', () => ({ cwd: '/work' }))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work' })
  await clock.advance(500)
  rules = JSON.stringify({ rules: [{ from: 'perm AB', to: 'perf-ab' }] })   // another session adds a rule
  mtime = 2
  w.space = '0'                                   // ...and Eli dictates right away
  await clock.advance(200)
  w.box = 'run perm AB'
  await clock.advance(200)
  w.space = String(clock.now())
  await clock.advance(1500)
  expect(w.fills).toEqual(['run perf-ab'])
})

// --- draft autosave: the unsent box is kept in ~/.claude/prompt-drafts/<session id>.txt
const DRAFTS = '/home/test/.claude/prompt-drafts'
const LONG = 'a long unsent prompt, typed or dictated, that must not be lost. '.repeat(5)
const current = (w) => Object.entries(w.files).filter(([p]) => p.startsWith(DRAFTS) && !p.includes('.cleared.'))
const cleared = (w) => Object.entries(w.files).filter(([p]) => p.startsWith(DRAFTS) && p.includes('.cleared.'))

test('draft: the unsent box is saved, at most every 2 s, and short text is not', async ($, on) => {
  const w = world(on)
  await start($)
  w.box = 'too short to keep'
  await w.clock.advance(3000)
  expect(current(w)).toEqual([])
  w.box = LONG
  await w.clock.advance(2500)
  expect(current(w).length).toBe(1)
  expect(current(w)[0][1]).toBe(LONG)
  const before = w.writes
  for (let i = 0; i < 10; i++) { w.box += ' more'; await w.clock.advance(100) }   // 1 s of streaming text
  expect(w.writes - before).toBeLessThanOrEqual(1)
  await w.clock.advance(2500)
  expect(current(w)[0][1]).toBe(w.box)
})

test('draft: a long draft cleared without a submit is kept in its own file', async ($, on) => {
  const w = world(on)
  await start($)
  w.box = LONG
  await w.clock.advance(2500)
  w.box = ''                                      // Esc Esc, Ctrl+C
  await w.clock.advance(2500)
  expect(cleared(w).map(([, text]) => text)).toEqual([LONG])
  expect(current(w)[0][1]).toBe('')               // nothing unsent any more
})

test('draft: a sent prompt and an edited one are not kept as cleared', async ($, on) => {
  const w = world(on)
  await start($)
  w.box = LONG
  await w.clock.advance(2500)
  w.box = LONG.slice(0, -30) + ' with a new ending'   // a hand edit near the end
  await w.clock.advance(2500)
  const sent = w.box
  await $.prompt.submit({ text: sent })
  w.box = ''
  await w.clock.advance(2500)
  expect(cleared(w)).toEqual([])
  expect(current(w)[0][1]).toBe('')
})

test('draft: a failing write never stops a correction', async ($, on) => {
  const w = world(on, { draftsFail: true })
  await start($)
  w.space = '0'
  await w.clock.advance(300)
  w.box = 'the Asawa family, ' + LONG
  await w.clock.advance(300)
  w.space = String(w.clock.now())
  await w.clock.advance(1500)
  expect(w.fills).toEqual(['the Isawa family, ' + LONG])
  expect(current(w)).toEqual([])                  // and the write really was refused
})

// keys: what successive reads of the RAM file give (the last one repeats); shift: the SSD file.
const T0 = 1_800_000_000_000
let t = T0
function io(keys: string[] | null, shift: string | null = null) {
  let n = 0
  return {
    readKeys: async () => { if (!keys) throw new Error('ENOENT'); return keys[Math.min(n++, keys.length - 1)] + '\n' },
    readShift: async () => { if (shift === null) throw new Error('ENOENT'); return shift + '\n' },
    now: async () => t,
    sleep: async () => {},
  }
}

test('Enter goes by whether Shift was held when it was pressed, not by now', async () => {
  t += 1000
  expect(await enterAction('chat:submit', io([`0 ${t - 900} 1`]))).toBe('chat:newline')  // late: Shift is up again
  t += 1000
  expect(await enterAction('chat:submit', io([`1 ${t - 900} 0`]))).toBe('chat:submit')   // Shift went down afterwards
})

test('Enter waits a moment for its own record and never reuses an old one', async () => {
  t += 1000
  const used = `0 ${t} 1`
  expect(await enterAction('chat:submit', io([used]))).toBe('chat:newline')
  expect(await enterAction('chat:submit', io([used]))).toBe('chat:submit')
  expect(await enterAction('chat:submit', io([used, `0 ${t + 5} 1`]))).toBe('chat:newline')
  t += 60_000
  expect(await enterAction('chat:submit', io([`0 ${t - 10_000} 1`]))).toBe('chat:submit')  // another window's, long ago
  expect(await enterAction('chat:submit', io([`1 ${t - 10_000} 0`]))).toBe('chat:newline') // no record, Shift down now
})

test('Enter falls back to the SSD file, then to submitting', async () => {
  for (const keys of [null, [''], ['junk']]) {
    expect(await enterAction('chat:submit', io(keys, '1'))).toBe('chat:newline')
    expect(await enterAction('chat:submit', io(keys, '0'))).toBe('chat:submit')
    expect(await enterAction('chat:submit', io(keys))).toBe('chat:submit')
  }
})

test('Enter in a menu keeps its meaning', async () => {
  t += 1000
  expect(await enterAction('autocomplete:accept', io([`1 ${t} 1`], '1'))).toBe('autocomplete:accept')
  expect(await enterAction(undefined, io([`1 ${t} 1`], '1'))).toBe(undefined)
})

// A Shift+Enter that the engine submitted because the ui.key hook ran past its 50 ms.
const T = 1_000_000
const press = (keys: string) => ({ readKeys: async () => keys, now: async () => T })
const typed = { text: 'one', origin: { kind: 'composer' } }

test('a submit is a slipped Shift+Enter only if Shift was held at a fresh press of a typed prompt', async () => {
  expect(await slipped(typed, press(`0 ${T - 900} 1`))).toBe(true)
  expect(await slipped(typed, press(`1 ${T - 900} 0`))).toBe(false)              // plain Enter, Shift down afterwards
  expect(await slipped(typed, press(`0 ${T - 9000} 1`))).toBe(false)             // an old press
  expect(await slipped({ ...typed, origin: { kind: 'peer' } }, press(`0 ${T} 1`))).toBe(false)
  expect(await slipped({ ...typed, command: { name: 'x' } }, press(`0 ${T} 1`))).toBe(false)
  expect(await slipped({ ...typed, attachments: [{}] }, press(`0 ${T} 1`))).toBe(false)
  expect(await slipped(typed, { readKeys: async () => { throw new Error('ENOENT') }, now: async () => T })).toBe(false)
})

// The kit gives every submit its own origin, so the hook's refusal itself is checked live (../../CLAUDE.md).
test('the new line goes where the cursor was, else at the end', async () => {
  expect(withNewline('one two', { text: 'one two', cursor: 3 })).toEqual({ text: 'one\n two', cursor: 4 })
  expect(withNewline('one', { text: 'one\n', cursor: 4 })).toEqual({ text: 'one\n\n', cursor: 5 })  // the text sent is trimmed
  expect(withNewline('one', { text: 'older', cursor: 2 })).toEqual({ text: 'one\n', cursor: 4 })
  expect(withNewline('one', null)).toEqual({ text: 'one\n', cursor: 4 })
})
