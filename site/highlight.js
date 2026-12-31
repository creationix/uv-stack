// Syntax highlighting for the site's code: UVStack source (language-uvs) and its text
// assembly (language-uva). It colours the tokens of the text already in each block, so a
// page without JavaScript shows the same code, uncoloured. The examples page calls
// highlight() again after it puts fetched source in place.
//
// Two attributes on a <code> add to that:
//   data-channels="interval:1 deadline:2"  colours those names as sources, channel 1 and 2
//   data-lines                              wraps each line in <span class="ln" data-line="n">,
//                                           so a script can light it up

const KEYWORDS = new Set(('fn task enum record object newtype where let mut if else loop for in match wait ' +
  'spawn defer return break continue true false').split(' '))

// One alternative per kind of token, in the order they are tried.
const UVS = new RegExp([
  String.raw`(\/\/[^\n]*|\/\*[\s\S]*?\*\/)`, // 1 comment
  String.raw`(b?"(?:[^"\\\n]|\\.)*")`, // 2 string or bytes
  String.raw`(\b(?:0x[0-9a-fA-F_]+|\d[\d_]*)\b)`, // 3 number
  String.raw`(@[A-Za-z_]\w*)`, // 4 attribute
  String.raw`((?<=\.)[A-Z]\w*)`, // 5 an event kind or case after a dot: read.Data, Reply.Message
  String.raw`(\bby(?=\s+-?\d))`, // 6 the step of a for: by is a name anywhere else
  String.raw`([A-Za-z_]\w*)(?=\s*\()`, // 7 a name that is called or declared
  String.raw`([A-Za-z_]\w*)`, // 8 any other word
].join('|'), 'g')

const UVA = new RegExp([
  String.raw`(#[^\n]*)`, // 1 comment
  String.raw`("(?:[^"\\\n]|\\.)*")`, // 2 string
  String.raw`(\b-?\d+\b)`, // 3 number
  String.raw`(^\s*\.[a-z]+)`, // 4 a directive at the start of a line
  String.raw`(\b[A-Za-z_][\w.]*(?=:)|\bL\d+\b|(?<=\.[a-z]+ (?:task |fn )?)[a-z_]\w*)`, // 5 a label, or the name a directive declares
  String.raw`(\b[A-Z][A-Z0-9_]+\b)`, // 6 an opcode
  String.raw`([a-z_]\w*)`, // 7 any other word, such as a local
].join('|'), 'gm')

const escapeHtml = (text) => text.replace(/[&<>]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c])
const span = (cls, text) => `<span class="${cls}">${escapeHtml(text)}</span>`

function colour(source, pattern, classify) {
  let html = ''
  let at = 0
  for (const m of source.matchAll(pattern)) {
    html += escapeHtml(source.slice(at, m.index))
    at = m.index + m[0].length
    const cls = classify(m)
    html += cls ? span(cls, m[0]) : escapeHtml(m[0])
  }
  return html + escapeHtml(source.slice(at))
}

function uvs(source, channels) {
  return colour(source, UVS, ([, comment, string, number, attribute, event, step, called, other]) => {
    if (comment) return 'c'
    if (string) return 's'
    if (number) return 'n'
    if (attribute) return 'a'
    if (event) return 'e'
    if (step) return 'k'
    const name = called ?? other
    if (channels.has(name)) return `ch ch${channels.get(name)}`
    if (KEYWORDS.has(name)) return 'k'
    if (/^[A-Z]/.test(name)) return 't'
    return called ? 'f' : ''
  })
}

function uva(source, channels) {
  return colour(source, UVA, ([word, comment, string, number, directive, label, opcode]) => {
    if (channels.has(word)) return `ch ch${channels.get(word)}`
    if (comment) return 'c'
    if (string) return 's'
    if (number) return 'n'
    if (directive) return 'k'
    if (label) return 'f'
    return opcode ? 't' : ''
  })
}

// Each line in its own span. Only a block comment's spans cross a line, and these blocks have none.
const lines = (html) => html.split('\n').map((line, i) => `<span class="ln" data-line="${i + 1}">${line}</span>`).join('\n')

export function highlight(root = document) {
  for (const code of root.querySelectorAll('code.language-uvs, code.language-uva')) {
    const channels = new Map((code.dataset.channels ?? '').split(/\s+/).filter(Boolean).map((pair) => pair.split(':')))
    let html = code.classList.contains('language-uvs') ? uvs(code.textContent, channels) : uva(code.textContent, channels)
    if ('lines' in code.dataset) html = lines(html)
    code.innerHTML = html
  }
}

highlight()
