// The home page's codec playground: build a Command and see both encodings, byte by byte,
// or paste a packet and see what Command.decode returns. The codec is site/codec.js.

import { decode, encode, hex, json, parseHex } from '/site/codec.js'

const root = document.querySelector('.codec')
const form = root.querySelector('form')
const packet = root.querySelector('.packet')
const jsonOut = root.querySelector('.json')
const input = root.querySelector('.decode input')
const result = root.querySelector('.decode output')
const text = new TextEncoder()
const escapeHtml = (s) => s.replace(/[&<>]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c])

function build() {
  const name = form.elements.case.value
  for (const [field, used] of [['topic', name !== 'Ping'], ['body', name === 'Publish']]) {
    form.elements[field].disabled = !used
    form.elements[field].closest('label').classList.toggle('off', !used)
  }
  const topic = form.elements.topic.value
  const body = text.encode(form.elements.body.value)
  let segments
  try {
    segments = encode(name, topic, body)
  } catch {
    packet.innerHTML = `<p class="refused"><b>Topic.from(${escapeHtml(JSON.stringify(topic))})</b> returns <code>None</code>: a topic is nonempty and only letters, digits, <code>.</code> <code>_</code> <code>-</code>. No Command can carry it.</p>`
    jsonOut.textContent = ''
    return
  }
  packet.replaceChildren(...segments.map((s) => {
    const part = document.createElement('span')
    part.className = `seg p-${s.part}`
    part.innerHTML = `<b>${hex(s.bytes) || '&nbsp;'}</b><small>${s.label}</small>`
    return part
  }))
  jsonOut.textContent = json(name, topic, body)
  input.value = hex(segments.flatMap((s) => s.bytes))
  read()
}

const show = (bytes) => [...bytes].every((b) => b >= 0x20 && b < 0x7f) ? `b"${String.fromCharCode(...bytes)}"` : `[${hex(bytes)}]`

function read() {
  const bytes = parseHex(input.value)
  result.className = ''
  if (!bytes) {
    result.textContent = 'not hex'
    return
  }
  const r = decode(bytes)
  if (r.err) {
    result.className = 'err'
    result.textContent = `Err(${r.err})`
    return
  }
  const { name, topic, body } = r.ok
  result.className = 'ok'
  result.textContent = topic === undefined ? `Ok(${name})` : `Ok(${name}(Topic(${JSON.stringify(topic)})${body ? `, ${show(body)}` : ''}))`
}

form.addEventListener('input', build)
input.addEventListener('input', read)
for (const preset of root.querySelectorAll('[data-hex]')) {
  preset.addEventListener('click', () => {
    input.value = preset.dataset.hex
    read()
  })
}
build()
