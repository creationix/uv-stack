// The binary and JSON codecs of the specification, for one schema: the Command enum of the
// UDP publish/subscribe example. It powers the home page's codec playground, and
// test/site.test.js checks it against the golden vectors the VM is tested with.
//
//   @wire newtype Topic(String) where valid_topic
//   @wire enum Command { Subscribe(Topic) = 1  Publish(Topic, Bytes) = 2  Unsubscribe(Topic) = 3  Ping = 4 }

export const CASES = { Subscribe: 1, Publish: 2, Unsubscribe: 3, Ping: 4 }
const NAMES = { 1: 'Subscribe', 2: 'Publish', 3: 'Unsubscribe', 4: 'Ping' }
const MAX_PACKET = 1048576

// valid_topic: nonempty, and only ASCII letters, digits, dot, underscore or hyphen
export const validTopic = (s) => s.length > 0 && /^[A-Za-z0-9._-]+$/.test(s)

const utf8 = new TextEncoder()
const strict = new TextDecoder('utf-8', { fatal: true })

function leb128(n) {
  const out = []
  do {
    let b = n & 0x7f
    n = Math.floor(n / 128)
    if (n) b |= 0x80
    out.push(b)
  } while (n)
  return out
}

export const hex = (bytes) => [...bytes].map((b) => b.toString(16).padStart(2, '0')).join(' ')
export const base64 = (bytes) => btoa(String.fromCharCode(...bytes))

/** Encodes a Command. Returns its bytes as labelled segments, or throws when the topic is invalid. */
export function encode(name, topic, body = new Uint8Array()) {
  const tag = { label: `tag ${CASES[name]}`, part: 'tag', bytes: leb128(CASES[name]) }
  if (name === 'Ping') return [tag]
  if (!validTopic(topic)) throw new Error('topic fails valid_topic')
  const t = utf8.encode(topic)
  const segments = [
    tag,
    { label: `length ${t.length}`, part: 'len', bytes: leb128(t.length) },
    { label: 'topic', part: 'topic', bytes: [...t] },
  ]
  if (name === 'Publish') {
    segments.push({ label: `length ${body.length}`, part: 'len', bytes: leb128(body.length) })
    segments.push({ label: 'body', part: 'body', bytes: [...body] })
  }
  return segments
}

/** Canonical JSON for a decoded or constructed Command */
export function json(name, topic, body) {
  if (name === 'Ping') return JSON.stringify(name) // a case without fields is its name
  return JSON.stringify({ [name]: name === 'Publish' ? [topic, base64(body)] : topic })
}

class DecodeError extends Error {}
const fail = (code) => { throw new DecodeError(code) }

/** Decodes a packet. Returns { ok: { name, topic, body } } or { err: 'DecodeErrorCase' }. */
export function decode(bytes) {
  let at = 0
  const byte = () => (at < bytes.length ? bytes[at++] : fail('UnexpectedEnd'))
  // Canonical unsigned LEB128 of a u32: at most five bytes, the fifth at most 0f, no redundant zero group
  const varint = () => {
    let n = 0
    for (let i = 0; i < 5; i++) {
      const b = byte()
      if (i === 4 && b > 0x0f) fail('InvalidVarint')
      if (i > 0 && b === 0) fail('InvalidVarint')
      n += (b & 0x7f) * 2 ** (7 * i)
      if (!(b & 0x80)) return n
    }
  }
  const sized = () => {
    const n = varint()
    if (n > MAX_PACKET) fail('LimitExceeded')
    if (at + n > bytes.length) fail('UnexpectedEnd')
    at += n
    return bytes.subarray(at - n, at)
  }
  const topic = () => {
    let s
    try {
      s = strict.decode(sized())
    } catch (e) {
      if (e instanceof DecodeError) throw e
      fail('InvalidUtf8')
    }
    return validTopic(s) ? s : fail('InvalidValue')
  }
  try {
    if (bytes.length > MAX_PACKET) fail('PacketTooLarge')
    const name = NAMES[varint()] ?? fail('InvalidTag')
    const value = { name }
    if (name !== 'Ping') value.topic = topic()
    if (name === 'Publish') value.body = sized()
    if (at < bytes.length) fail('TrailingBytes')
    return { ok: value }
  } catch (e) {
    if (e instanceof DecodeError) return { err: e.message }
    throw e
  }
}

/** Reads "02 03 61", "020361" or "0x02,0x03" as bytes; null when it isn't hex */
export function parseHex(text) {
  const digits = text.replace(/0x/gi, '').replace(/[\s,]/g, '')
  if (!/^(?:[0-9a-fA-F]{2})*$/.test(digits)) return null
  return Uint8Array.from(digits.match(/../g) ?? [], (h) => parseInt(h, 16))
}
