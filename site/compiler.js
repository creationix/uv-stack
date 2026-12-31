// The figures of blog/compiler.md. The chart and the replay read their numbers from the table in
// the page. The two machines run the real code of `word_end`, from site/word-end.js.

import { highlight } from '/site/highlight.js'
import { SOURCE, TREE, RAW, STACK, REGISTERS } from '/site/word-end.js'

const $ = (id) => document.getElementById(id)
const still = matchMedia('(prefers-reduced-motion: reduce)').matches
const NAMES = { uvstack: 'UVStack', bun: 'Bun', node: 'Node' }

function el(name, props = {}, ...children) {
  const node = document.createElement(name)
  Object.assign(node, props)
  node.append(...children)
  return node
}
function svg(name, attrs, parent) {
  const node = document.createElementNS('http://www.w3.org/2000/svg', name)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v)
  parent.append(node)
  return node
}
/** A row of buttons of which one is pressed. */
function choice(labels, pick, chosen = 0) {
  const buttons = labels.map((label, i) => el('button', { type: 'button', textContent: label, onclick: () => set(i) }))
  const set = (i) => { buttons.forEach((b, k) => b.setAttribute('aria-pressed', k === i)); pick(i) }
  return { buttons, set: () => set(chosen) }
}
/** Call `fn` the first time that `node` is on screen. */
function whenSeen(node, fn) {
  const seen = new IntersectionObserver(([entry]) => { if (entry.isIntersecting) { seen.disconnect(); fn() } }, { threshold: 0.4 })
  seen.observe(node)
}

// ---- line charts

/** The shape of a series' points, so that its colour is not all that tells it apart. */
const SHAPES = {
  uvstack: 'M0-5a5 5 0 1 0 .01 0z', bun: 'M-4.5-4.5h9v9h-9z', node: 'M0-6l6 6l-6 6l-6-6z',
}
const key = (id) => {
  const node = el('span', { className: `key ${id}` })
  svg('path', { d: SHAPES[id] }, svg('svg', { viewBox: '-7 -7 14 14' }, node))
  node.append(NAMES[id])
  return node
}
const thousands = (n) => Math.round(n).toLocaleString('en-US')

/** A chart of `series` ({ id: values }) over `xs`, with a crosshair that reads all of them. */
function plot(host, { xs, series, x, y, xTicks, yTicks, xName, tipName, ref }) {
  const W = 600, H = 300, L = 52, R = 14, T = 16, B = 40
  const px = (v) => L + x(v) * (W - L - R), py = (v) => H - B - y(v) * (H - T - B)
  host.replaceChildren()
  const root = svg('svg', { viewBox: `0 0 ${W} ${H}`, role: 'img', 'aria-label': `${host.dataset.label}. The table below has the numbers.` }, host)
  for (const v of yTicks) {
    svg('line', { x1: L, x2: W - R, y1: py(v), y2: py(v), class: 'grid' }, root)
    svg('text', { x: L - 7, y: py(v) + 4, 'text-anchor': 'end' }, root).textContent = v >= 1000 ? `${v / 1000} s` : `${v} ms`
  }
  for (const v of xTicks) svg('text', { x: px(v), y: H - B + 18, 'text-anchor': 'middle' }, root).textContent = thousands(v)
  svg('text', { x: (L + W - R) / 2, y: H - 5, 'text-anchor': 'middle' }, root).textContent = xName
  if (ref) {
    svg('line', { x1: L, x2: W - R, y1: py(ref.at), y2: py(ref.at), class: 'ref' }, root)
    svg('text', { x: W - R, y: py(ref.at) - 7, 'text-anchor': 'end' }, root).textContent = ref.label
  }
  const cross = svg('line', { y1: T, y2: H - B, class: 'cross' }, root)
  for (const [id, values] of Object.entries(series)) {
    const g = svg('g', { class: id }, root)
    svg('path', { d: values.map((v, i) => `${i ? 'L' : 'M'}${px(xs[i])} ${py(v)}`).join(''), class: 'line' }, g)
    if (xs.length < 12) values.forEach((v, i) => svg('path', { d: SHAPES[id], transform: `translate(${px(xs[i])} ${py(v)})`, class: 'dot' }, g))
  }
  const tip = el('div', { className: 'tip', hidden: true })
  host.append(tip)
  root.addEventListener('pointermove', (e) => {
    const box = root.getBoundingClientRect(), at = ((e.clientX - box.left) / box.width) * W
    const i = xs.reduce((best, v, k) => (Math.abs(px(v) - at) < Math.abs(px(xs[best]) - at) ? k : best), 0)
    cross.setAttribute('x1', px(xs[i]))
    cross.setAttribute('x2', px(xs[i]))
    cross.style.visibility = 'visible'
    tip.hidden = false
    tip.replaceChildren(tipName(xs[i]), ...Object.entries(series).map(([id, values]) => el('div', {}, el('b', { textContent: `${thousands(values[i])} ms` }), key(id))))
    const left = (px(xs[i]) / W) * box.width
    tip.style.left = `${left > box.width / 2 ? Math.max(4, left - tip.offsetWidth - 8) : left + 22}px`
  })
  root.addEventListener('pointerleave', () => { tip.hidden = true; cross.style.visibility = 'hidden' })
}

// The table's rows: a size, then wall and CPU time for each of the three
const rows = [...$('sizes').tBodies[0].rows].map((row) => [...row.cells].map((cell) => Number(cell.textContent.replace(/\D/g, ''))))
const measured = (cpu) => Object.fromEntries(Object.keys(NAMES).map((id, i) => [id, rows.map((row) => row[1 + i + (cpu ? 3 : 0)])]))

function drawSizes() {
  const log = (from, to) => (v) => Math.log(v / from) / Math.log(to / from)
  const views = choice(['Time to finish', 'CPU time'], (i) => plot($('size-plot'), {
    xs: rows.map((row) => row[0]), series: measured(i === 1), x: log(15, 60000), y: log(8, 4000),
    xTicks: [20, 200, 2000, 20000], yTicks: [10, 30, 100, 300, 1000, 3000],
    xName: 'lines of source (both scales are logarithmic)', tipName: (v) => `${thousands(v)} lines`,
  }))
  $('size-bar').append(...Object.keys(NAMES).map(key), ...views.buttons)
  views.set()
}

function drawWarm() {
  const host = $('warm-plot'), series = Object.fromEntries(['bun', 'node'].map((id) => [id, host.dataset[id].split(' ').map(Number)]))
  const xs = series.bun.map((_, i) => i + 1)
  plot(host, {
    xs, series, x: (v) => (v - 1) / 29, y: (v) => v / 250, xTicks: [1, 5, 10, 15, 20, 25, 30], yTicks: [0, 50, 100, 150, 200, 250],
    xName: 'compiles in the same process', tipName: (v) => `Compile ${v}`, ref: { at: 230, label: 'UVStack, a new process each time: 230 ms' },
  })
  $('warm-bar').append(key('bun'), key('node'))
  $('warm-table').append(el('table', {}, el('tbody', {}, ...['bun', 'node'].map((id) => el('tr', {}, el('th', { textContent: NAMES[id] }), ...series[id].map((v) => el('td', { textContent: v })))))))
}

// ---- the race, replayed

function drawRace() {
  const wall = measured(false), lanes = $('lanes'), sizes = [0, 3, 4, 7]
  const lane = Object.fromEntries(Object.keys(NAMES).map((id) => {
    const bar = el('i'), out = el('output')
    lanes.append(el('div', { className: `lane-row ${id}` }, el('span', {}, NAMES[id], el('small', { textContent: id === 'uvstack' ? 'interpreter' : 'JIT' })), el('div', { className: 'track' }, bar), out))
    return [id, { bar, out }]
  }))
  let run = 0
  const race = (size) => {
    const times = Object.keys(NAMES).map((id) => [id, wall[id][size]]), longest = Math.max(...times.map(([, t]) => t)), quickest = Math.min(...times.map(([, t]) => t))
    const mine = ++run, slow = 3000 / longest, from = performance.now()
    $('slow').textContent = slow >= 1.5 ? `slowed ${Math.round(slow)} times` : slow >= 1 ? 'about real speed' : `sped up ${(1 / slow).toFixed(1)} times`
    const frame = (now) => {
      if (mine !== run) return
      const t = still ? longest : Math.max(0, now - from) / slow
      for (const [id, end] of times) {
        lane[id].bar.style.transform = `scaleX(${Math.min(t, end) / longest})`
        lane[id].out.textContent = `${thousands(Math.min(t, end))} ms`
        lane[id].out.parentNode.classList.toggle('first', t >= end && end === quickest)
      }
      if (t < longest) requestAnimationFrame(frame)
    }
    requestAnimationFrame(frame)
  }
  const pick = choice(sizes.map((i) => thousands(rows[i][0])), (i) => race(sizes[i]), 2)
  $('race-bar').append(...pick.buttons)
  whenSeen(lanes, pick.set)
}

// ---- six lines, at every stage

const registerText = ([op, a, b, c, some, none]) => ({
  byte_at: `byte_at  s${a} = r${b}[s${c}], then ${some} else ${none}`, ext: '  (more of the one before)', jmp: `jmp      ${a}`,
  loadi: `loadi    s${a} = ${b}`, mov: `mov      s${a} = s${b}`, call: `call     s${b} = ${a}(s${c})`, jeqi: `jeqi     if s${a} == ${b} go to ${c}`,
  jnei: `jnei     if s${a} != ${b} go to ${c}`, jlti: `jlti     if s${a} < ${b} go to ${c}`, addi: `addi     s${a} = s${b} + ${c}`, loop: `loop     go back to ${a}`,
  le: `le       s${a} = s${b} <= s${c}`, eq: `eq       s${a} = s${b} == s${c}`, ret: `ret      s${a}`,
}[op])
const numbered = (list) => list.map((text, i) => `${String(i).padStart(2)}  ${text}`).join('\n')

function tokens() {
  const box = el('div', { className: 'chips' })
  for (const [text] of SOURCE.matchAll(/\n|->|\w+|\S/g)) {
    const kind = text === '\n' ? 'Newline' : /^\d/.test(text) ? 'Number' : /^(fn|let|mut|loop|if|break)$/.test(text) ? 'Keyword' : /^\w/.test(text) ? 'Id' : 'Op'
    box.append(el('span', {}, el('small', { textContent: `${kind} ` }), text === '\n' ? '↵' : text))
  }
  return box
}
const listing = (text, language = '') => el('pre', {}, el('code', { textContent: text, className: language }))

function drawStages() {
  const stage = $('stage')
  const raw = listing(numbered(RAW), 'language-uva')
  raw.firstChild.dataset.lines = ''
  const STAGES = [
    ['Source', () => listing(SOURCE, 'language-uvs'), 'The lexer reads bytes and makes a list of tokens. This function is part of it: it finds where a word ends.'],
    ['Tokens', tokens, 'Each token is a case of an enum, with the position it came from. The parser asks for the next one, and never looks back at the text.'],
    ['Tree', () => listing(TREE), 'A tree of enums that contain themselves. Checking its types and generating its code are one walk over it.'],
    ['Stack code', () => raw, 'What the walk emits: 16 instructions. The struck ones go next. NOT, JFALSE and JMP are one jump, and GET, INT, IADD and SET add 1 to a local.'],
    ['Optimised', () => listing(numbered(STACK.word_end), 'language-uva'), 'The module’s own code: 11 instructions. INC took the place of four, and end now shares a slot with from, which nothing reads any more.'],
    ['Registers', () => listing(numbered(REGISTERS.word_end.map(registerText))), 'What the VM runs. It makes this the first time the function is called, with byte put in place of its call. The Option that byte takes apart is never made: a byte is there, or it isn’t.'],
  ]
  const pick = choice(STAGES.map(([name]) => name), (i) => {
    const [, make, words] = STAGES[i]
    stage.replaceChildren(make())
    highlight(stage)
    for (const at of i === 3 ? [6, 7, 8, 9, 10, 11, 12] : []) stage.querySelector(`[data-line="${at + 1}"]`).classList.add('gone')
    $('stage-words').textContent = words
    stage.classList.remove('play')
    void stage.offsetWidth // so that the animation starts again
    stage.classList.add('play')
  })
  $('stage-bar').append(...pick.buttons)
  pick.set()
}

// ---- two machines

const TEXT = 'counter = 1'
const NATIVE = { 'core.bytes.get': (s) => { const at = s.pop(); s.pop(); s.push(at < TEXT.length ? { some: TEXT.charCodeAt(at) } : null) }, 'core.byte.to_int': () => {} }

/** Runs the module's stack code, one instruction for each step. */
function* stackMachine() {
  const frames = [{ name: 'word_end', pc: 0, locals: [TEXT, 0] }], stack = []
  while (frames.length) {
    const f = frames.at(-1), [op, a, b] = STACK[f.name][f.pc].split(' ')
    yield { name: f.name, pc: f.pc, at: frames[0].locals[1], state: [`stack: ${stack.map(shown).join('  ') || 'empty'}`, `calls: ${frames.map((x) => x.name).join(' > ')}`] }
    f.pc++
    const jumps = { JILT: () => { const y = stack.pop(); return stack.pop() < y }, JFALSE: () => !stack.pop(), JTRUE: () => stack.pop(), JMP: () => true }[op]
    if (jumps) { if (jumps()) f.pc = Number(a) }
    else if (op === 'GET' || op === 'GETR') stack.push(f.locals[a])
    else if (op === 'SET') f.locals[a] = stack.pop()
    else if (op === 'INC') f.locals[a] += Number(b)
    else if (op === 'INT' || op === 'BOOL') stack.push(Number(a))
    else if (op === 'ILE') { const y = stack.pop(); stack.push(Number(stack.pop() <= y)) }
    else if (op === 'EQ') stack.push(Number(stack.pop() === stack.pop()))
    else if (op === 'NATIVE') NATIVE[a](stack)
    else if (op === 'SWITCH') { const of = stack.pop(); if (of) stack.push(of.some); f.pc = Number(of ? b : a) }
    else if (op === 'CALL') frames.push({ name: a, pc: 0, locals: stack.splice(a === 'byte' ? -2 : -1) })
    else frames.pop() // RET: the value stays on the stack
  }
}
const shown = (v) => (typeof v === 'string' ? 'src' : v && typeof v === 'object' ? `Some(${v.some})` : v === null ? 'None' : v)

/** Runs the VM's register code. A call's frame begins at its argument, so nothing is copied. */
function* registerMachine() {
  const s = [0, 0, 0, 0, 0], frames = [{ name: 'word_end', pc: 0, base: 0 }]
  while (frames.length) {
    const f = frames.at(-1), ins = REGISTERS[f.name][f.pc], [op, a, b, c, some, none] = ins
    const get = (i) => s[f.base + i], set = (i, v) => { s[f.base + i] = Number(v) }
    yield { name: f.name, pc: f.pc, at: s[0], state: [`s0 to s4: ${s.join('  ')}`, `calls: ${frames.map((x) => x.name).join(' > ')}`] }
    f.pc++
    if (op === 'byte_at') { const there = get(c) < TEXT.length; if (there) set(a, TEXT.charCodeAt(get(c))); f.pc = there ? some : none }
    else if (op === 'loadi') set(a, b)
    else if (op === 'mov') set(a, get(b))
    else if (op === 'addi') set(a, get(b) + c)
    else if (op === 'le') set(a, get(b) <= get(c))
    else if (op === 'eq') set(a, get(b) === get(c))
    else if (op === 'jmp' || op === 'loop') f.pc = a
    else if (op === 'jlti' ? get(a) < b : op === 'jeqi' ? get(a) === b : op === 'jnei' && get(a) !== b) f.pc = c
    else if (op === 'call') { f.pc++; frames.push({ name: a, pc: 0, base: f.base + c, to: f.base + b }) }
    else if (op === 'ret') { const value = get(a); frames.pop(); if (frames.length) s[f.to] = value }
  }
}

function drawMachines() {
  const letters = [...TEXT].map((c) => el('span', { textContent: c === ' ' ? '\u00a0' : c }))
  $('word').append(...letters)
  const machine = (host, start, code) => {
    const list = el('ol'), count = el('span', { className: 'count' }), name = el('span'), state = el('p', { className: 'state' })
    host.firstChild.append(name, count)
    host.append(list, state)
    let run, steps, now, shownName
    return {
      reset() { run = start(); steps = 0; this.step() },
      step() {
        const next = run.next()
        if (next.done) { this.done = true; count.textContent = `${steps} steps, done`; return }
        this.done = false
        now = next.value
        if (now.name !== shownName) { shownName = now.name; name.textContent = now.name; list.replaceChildren(...code(now.name).map((text, i) => el('li', { textContent: `${String(i).padStart(2)} ${text}` }))) }
        for (const [i, li] of [...list.children].entries()) li.classList.toggle('lit', i === now.pc)
        const lit = list.children[now.pc]
        list.scrollTop = lit.offsetTop - list.clientHeight / 2
        count.textContent = `${++steps} steps`
        state.replaceChildren(...now.state.flatMap((line) => [line, el('br')]))
      },
      at: () => now.at,
    }
  }
  const a = machine($('stack-machine'), stackMachine, (name) => STACK[name])
  const b = machine($('register-machine'), registerMachine, (name) => REGISTERS[name].map(registerText))
  const mark = () => letters.forEach((span, i) => { span.classList.toggle('a', i === a.at()); span.classList.toggle('b', i === b.at()) })
  let timer
  const play = el('button', { type: 'button' }), step = el('button', { type: 'button', textContent: 'Step' }), again = el('button', { type: 'button', textContent: 'Restart' })
  const running = (on) => { clearInterval(timer); timer = on ? setInterval(advance, 140) : undefined; play.textContent = on ? 'Pause' : 'Play' }
  const reset = () => { a.reset(); b.reset(); mark() }
  const advance = () => {
    if (!a.done) a.step()
    if (!b.done) b.step()
    mark()
    if (a.done && b.done) running(false)
  }
  play.onclick = () => { if (a.done && b.done) reset(); running(!timer) }
  step.onclick = () => { running(false); advance() }
  again.onclick = () => { reset(); if (!still) running(true) }
  $('machine-bar').append(play, step, again)
  reset()
  running(false)
  if (!still) whenSeen($('machine-bar').parentNode, () => running(true))
}

// ---- source with notes: each begins with a <b data-at="first-last"> that names its lines

function drawNotes() {
  for (const figure of document.querySelectorAll('.notes')) {
    figure.querySelector('code').dataset.lines = ''
    highlight(figure)
    const items = [...figure.querySelectorAll('li')]
    const spans = (li) => { const [from, to = from] = li.querySelector('[data-at]').dataset.at.split('-').map(Number); return [...figure.querySelectorAll('.ln')].slice(from - 1, to) }
    const show = (li) => { for (const each of items) { each.classList.toggle('on', each === li); for (const ln of spans(each)) ln.classList.remove('lit') } if (li) for (const ln of spans(li)) ln.classList.add('lit') }
    items.forEach((li, i) => {
      spans(li)[0].dataset.note = i + 1
      li.tabIndex = 0
      li.addEventListener('pointerenter', () => show(li))
      li.addEventListener('focus', () => show(li))
      li.addEventListener('click', () => show(li))
    })
    figure.addEventListener('pointerleave', () => show(null))
  }
}

drawSizes()
drawRace()
drawStages()
drawMachines()
drawWarm()
drawNotes()
