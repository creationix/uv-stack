// Syntax highlighting for the site's code: UVStack source (language-uvs) and its text
// assembly (language-uva). It colours the tokens of the text already in each block, so a
// page without JavaScript shows the same code, uncoloured. Examples pages call highlight()
// again after they put fetched source in place.

const KEYWORDS = new Set(('fn task enum record newtype where let mut if else loop for in match wait ' +
  'spawn defer return break continue true false').split(' '))

// One alternative per kind of token, in the order they are tried.
const UVS = new RegExp([
  String.raw`(\/\/[^\n]*|\/\*[\s\S]*?\*\/)`, // 1 comment
  String.raw`(b?"(?:[^"\\\n]|\\.)*")`, // 2 string or bytes
  String.raw`(\b(?:0x[0-9a-fA-F_]+|\d[\d_]*)\b)`, // 3 number
  String.raw`(@[A-Za-z_]\w*)`, // 4 attribute
  String.raw`((?<=\.)[A-Z]\w*)`, // 5 an event kind or case after a dot: read.Data, Reply.Message
  String.raw`([A-Za-z_]\w*)(?=\s*\()`, // 6 a name that is called or declared
  String.raw`([A-Za-z_]\w*)`, // 7 any other word
].join('|'), 'g')

const UVA = new RegExp([
  String.raw`(#[^\n]*)`, // 1 comment
  String.raw`("(?:[^"\\\n]|\\.)*")`, // 2 string
  String.raw`(\b-?\d+\b)`, // 3 number
  String.raw`(^\s*\.[a-z]+)`, // 4 a directive at the start of a line
  String.raw`(\b[A-Za-z_][\w.]*(?=:)|\bL\d+\b|(?<=\.[a-z]+ (?:task |fn )?)[a-z_]\w*)`, // 5 a label, or the name a directive declares
  String.raw`(\b[A-Z][A-Z0-9_]+\b)`, // 6 an opcode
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

function uvs(source) {
  return colour(source, UVS, ([, comment, string, number, attribute, event, called, other]) => {
    if (comment) return 'c'
    if (string) return 's'
    if (number) return 'n'
    if (attribute) return 'a'
    if (event) return 'e'
    const name = called ?? other
    if (KEYWORDS.has(name)) return 'k'
    if (/^[A-Z]/.test(name)) return 't'
    return called ? 'f' : ''
  })
}

function uva(source) {
  return colour(source, UVA, ([, comment, string, number, directive, label]) => {
    if (comment) return 'c'
    if (string) return 's'
    if (number) return 'n'
    if (directive) return 'k'
    return label ? 'f' : 't'
  })
}

export function highlight(root = document) {
  for (const code of root.querySelectorAll('code.language-uvs')) code.innerHTML = uvs(code.textContent)
  for (const code of root.querySelectorAll('code.language-uva')) code.innerHTML = uva(code.textContent)
}

highlight()
