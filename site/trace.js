// The home page's trace: examples/timers.uvs running, drawn as a timing diagram. Two timer
// sources fire on their own lanes, the task runs and parks on its wait, and the line of code
// that is executing lights up in the listing beside it, in the colour of the source whose
// event woke it. Times are the program's own milliseconds, played back ten times slower.

import '/site/highlight.js'

const svgNS = 'http://www.w3.org/2000/svg'
const END = 700 // ms of program time shown
const SLOW = 10 // real ms per program ms
const HOLD = 2500 // real ms to hold the finished trace before playing again

// What runs when: the lines it executes, the channel that woke it, what it prints
const steps = [{ t: 0, lines: [2, 3], run: true }]
for (let k = 1; k <= 5; k++) {
  steps.push({ t: k * 100 - 100 + 15, lines: [9] })
  steps.push({ t: k * 100, lines: [10], ch: 1, run: true, event: 1 })
  steps.push({ t: k * 100 + 10, lines: [13, 14, 15], ch: 1, run: true, out: `tick ${k}` })
}
steps.push({ t: 515, lines: [9] })
steps.push({ t: 550, lines: [11], ch: 2, run: true, event: 2 })
steps.push({ t: 560, lines: [13], ch: 2, run: true })
steps.push({ t: 568, lines: [17], ch: 2, run: true, out: 'deadline after 5 ticks' })
steps.push({ t: 580, lines: [5], run: true, close: 2 })
steps.push({ t: 592, lines: [4], run: true, close: 1 })
steps.push({ t: 605, lines: [] })

const figure = document.querySelector('.scope')
const code = figure.querySelector('code')
const svg = figure.querySelector('svg')
const consoleOut = figure.querySelector('.console')
const button = figure.querySelector('.replay')

const W = 640
const LEFT = 92
const x = (t) => LEFT + (t / END) * (W - LEFT - 12)
const LANES = { 1: 34, 2: 84, task: 134 }

function el(name, attrs, parent = svg) {
  const node = document.createElementNS(svgNS, name)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v)
  parent.append(node)
  return node
}

function draw() {
  svg.setAttribute('viewBox', `0 0 ${W} 180`)
  // Time axis
  for (let t = 0; t <= END; t += 100) {
    el('line', { x1: x(t), x2: x(t), y1: 12, y2: 156, class: 'grid' })
    el('text', { x: x(t), y: 172, class: 'axis', 'text-anchor': 'middle' }).textContent = `${t}ms`
  }
  // Lane labels
  const label = (y, text, cls) => (el('text', { x: 0, y: y + 4, class: `lane ${cls}` }).textContent = text)
  label(LANES[1], 'interval', 'ch1')
  label(LANES[2], 'deadline', 'ch2')
  label(LANES.task, 'task main', '')
  // Each timer is armed from its start until it is closed
  const closes = Object.fromEntries(steps.filter((s) => s.close).map((s) => [s.close, s.t]))
  for (const ch of [1, 2]) {
    el('line', { x1: x(0), x2: x(closes[ch]), y1: LANES[ch], y2: LANES[ch], class: `wire ch${ch}` })
    el('path', { d: `M${x(closes[ch]) - 4} ${LANES[ch] - 4}l8 8m0 -8l-8 8`, class: `closed ch${ch}` })
  }
  // Its events: interval every 100ms, deadline once at 550
  for (const s of steps.filter((s) => s.event)) {
    const y = LANES[s.event]
    el('path', { d: `M${x(s.t)} ${y}V${y - 16}`, class: `pulse ch${s.event}` })
    el('circle', { cx: x(s.t), cy: y - 16, r: 3, class: `pulse ch${s.event}` })
  }
  // The task: a solid block while it runs, a dashed line while it is parked on the wait
  const y = LANES.task
  for (let i = 0; i < steps.length && steps[i].lines.length;) {
    const s = steps[i]
    let j = i
    while (steps[j + 1]?.lines.length && Boolean(steps[j + 1].run) === Boolean(s.run)) j++
    const until = steps[j + 1]?.t ?? END
    if (s.run) el('rect', { x: x(s.t), y: y - 7, width: Math.max(3, x(until) - x(s.t)), height: 14, class: `run ch${s.ch ?? 0}` })
    else el('line', { x1: x(s.t), x2: x(until), y1: y, y2: y, class: 'parked' })
    i = j + 1
  }
  // Everything after the playhead is dimmed
  figure.mask = el('rect', { x: x(0), y: 0, width: W, height: 158, class: 'future' })
  figure.head = el('line', { x1: x(0), x2: x(0), y1: 6, y2: 158, class: 'head' })
}

let shown = -1
function show(t) {
  const px = x(Math.min(t, END))
  figure.mask.setAttribute('x', px)
  figure.mask.setAttribute('width', Math.max(0, W - px))
  figure.head.setAttribute('x1', px)
  figure.head.setAttribute('x2', px)
  let current = -1
  for (const [i, s] of steps.entries()) if (s.t <= t) current = i
  if (current === shown) return
  shown = current
  const step = steps[current]
  for (const line of code.querySelectorAll('.ln')) {
    const lit = step?.lines.includes(Number(line.dataset.line))
    line.classList.toggle('lit', lit)
    line.classList.remove('ch1', 'ch2')
    if (lit && step.ch) line.classList.add(`ch${step.ch}`)
  }
  const printed = steps.slice(0, current + 1).filter((s) => s.out)
  consoleOut.replaceChildren(...printed.map((s) => {
    const line = document.createElement('div')
    line.className = s.ch ? `ch${s.ch}` : ''
    line.innerHTML = `<span class="at">${String(s.t).padStart(3, ' ')}ms</span> ${s.out}`
    return line
  }))
  figure.querySelector('.state').textContent = !step?.lines.length ? 'done: both timers closed'
    : step.run ? 'running' : 'parked on interval.Tick, deadline.Tick'
}

draw()
const still = matchMedia('(prefers-reduced-motion: reduce)').matches
let start = performance.now()
let playing = !still
function frame(now) {
  if (!playing) return
  const t = (now - start) / SLOW
  show(t)
  if (t * SLOW > END * SLOW + HOLD) start = now
  requestAnimationFrame(frame)
}
button.addEventListener('click', () => {
  start = performance.now()
  shown = -1
  if (!playing) {
    playing = true
    requestAnimationFrame(frame)
  }
})
if (still) show(END)
else requestAnimationFrame(frame)
