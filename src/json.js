// JSON ADT codec ("JSON ADT encoding"). Uses its own strict parser so that
// duplicate keys, number tokens and nesting depth are handled per the spec.
import { casesOf } from './types.js';
import { Trap, INT_MIN, INT_MAX } from './values.js';
import { MAX_PACKET, MAX_DEPTH, MAX_NODES, fail, guard, budget, utf8, fieldsOf, packFields } from './wire.js';

const MAX_SYNTAX_DEPTH = 128;
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const B64_INDEX = new Map([...B64].map((c, i) => [c, i]));
const enc8 = new TextEncoder();

// ---------------------------------------------------------------- parsing

function parse(s) {
  let p = 0;
  const bad = () => fail('InvalidJson');
  const ws = () => { while (p < s.length && ' \t\r\n'.includes(s[p])) p++; };
  const hex4 = () => {
    const h = s.slice(p, p + 4);
    if (!/^[0-9a-fA-F]{4}$/.test(h)) bad();
    p += 4;
    return parseInt(h, 16);
  };
  const string = () => {
    p++; // opening quote
    let out = '';
    for (;;) {
      if (p >= s.length) bad();
      const c = s[p++];
      if (c === '"') return out;
      if (c < ' ') bad();
      if (c !== '\\') { out += c; continue; }
      const e = s[p++];
      switch (e) {
        case '"': case '\\': case '/': out += e; break;
        case 'b': out += '\b'; break;
        case 'f': out += '\f'; break;
        case 'n': out += '\n'; break;
        case 'r': out += '\r'; break;
        case 't': out += '\t'; break;
        case 'u': {
          const hi = hex4();
          if (hi >= 0xdc00 && hi <= 0xdfff) bad();
          if (hi >= 0xd800 && hi <= 0xdbff) {
            if (s[p] !== '\\' || s[p + 1] !== 'u') bad();
            p += 2;
            const lo = hex4();
            if (lo < 0xdc00 || lo > 0xdfff) bad();
            out += String.fromCharCode(hi, lo);
          } else out += String.fromCharCode(hi);
          break;
        }
        default: bad();
      }
    }
  };
  const value = (depth) => {
    ws();
    const c = s[p];
    if (c === '"') return { t: 's', v: string() };
    if (c === '{' || c === '[') {
      if (depth + 1 > MAX_SYNTAX_DEPTH) fail('LimitExceeded');
      p++;
      const isObj = c === '{', close = isObj ? '}' : ']';
      const node = { t: isObj ? 'o' : 'a', v: isObj ? new Map() : [] };
      ws();
      if (s[p] === close) { p++; return node; }
      for (;;) {
        if (isObj) {
          ws();
          if (s[p] !== '"') bad();
          const k = string();
          if (node.v.has(k)) bad();
          ws();
          if (s[p++] !== ':') bad();
          node.v.set(k, value(depth + 1));
        } else node.v.push(value(depth + 1));
        ws();
        const d = s[p++];
        if (d === close) return node;
        if (d !== ',') bad();
      }
    }
    const m = /^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(s.slice(p, p + 400));
    if (!m) bad();
    let tok = m[0];
    if (tok.length === 400) { // very long number token: scan the rest
      const rest = /^[\d.eE+-]*/.exec(s.slice(p + 400))[0];
      tok += rest;
      if (!/^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(tok)) bad();
    }
    p += tok.length;
    if (tok === 'null') return { t: 'n' };
    if (tok === 'true' || tok === 'false') return { t: 'b', v: tok === 'true' };
    return { t: '#', v: tok };
  };
  const root = value(0);
  ws();
  if (p < s.length) fail('TrailingBytes');
  return root;
}

function unbase64(s) {
  const bad = () => fail('InvalidBase64');
  if (s.length % 4 !== 0) bad();
  const pad = s.endsWith('==') ? 2 : s.endsWith('=') ? 1 : 0;
  const n = s.length - pad;
  const out = new Uint8Array((s.length / 4) * 3 - pad);
  let acc = 0, bits = 0, o = 0;
  for (let i = 0; i < n; i++) {
    const v = B64_INDEX.get(s[i]);
    if (v === undefined) bad();
    acc = (acc << 6) | v;
    bits += 6;
    if (bits >= 8) { bits -= 8; out[o++] = (acc >> bits) & 0xff; acc &= (1 << bits) - 1; }
  }
  if (acc !== 0) bad(); // unused pad bits must be zero
  return out;
}

export function decodeJson(ty, buf, validate) {
  return guard(() => {
    if (buf.length > MAX_PACKET) fail('PacketTooLarge');
    let text;
    try { text = utf8.decode(buf); } catch { fail('InvalidUtf8'); }
    const root = parse(text);
    const reserve = budget();
    const shape = () => fail('JsonShape');
    const want = (n, t) => { if (n.t !== t) shape(); return n.v; };
    const dec = (ty, n, depth) => {
      switch (ty.k) {
        case 'Unit': if (n.t !== 'n') shape(); return null;
        case 'Bool': return want(n, 'b');
        case 'Byte': {
          const raw = want(n, '#');
          if (!/^(0|[1-9]\d{0,2})$/.test(raw) || +raw > 255) fail('InvalidValue');
          return +raw;
        }
        case 'Int': {
          const raw = want(n, 's');
          if (!/^(0|-?[1-9]\d{0,18})$/.test(raw)) fail('InvalidValue');
          const v = BigInt(raw);
          if (v < INT_MIN || v > INT_MAX) fail('InvalidValue');
          return v;
        }
        case 'String': return want(n, 's');
        case 'Bytes': return unbase64(want(n, 's'));
        case 'newtype': {
          reserve(1, depth);
          const s = dec(ty.base, n, depth + 1);
          if (!validate(ty, s)) fail('InvalidValue');
          return s;
        }
        case 'List': {
          const items = want(n, 'a');
          reserve(items.length, depth);
          return items.map((x) => dec(ty.a, x, depth + 1));
        }
        case 'Tuple': {
          const items = want(n, 'a');
          if (items.length !== ty.items.length) shape();
          reserve(items.length, depth);
          return ty.items.map((t, i) => dec(t, items[i], depth + 1));
        }
        case 'record': {
          const obj = want(n, 'o');
          if (obj.size !== ty.fields.length || !ty.fields.every((f) => obj.has(f[0]))) shape();
          reserve(ty.fields.length, depth);
          return ty.fields.map((f) => dec(f[1], obj.get(f[0]), depth + 1));
        }
        case 'Option': case 'Result': case 'enum': {
          const obj = want(n, 'o');
          if (obj.size !== 2 || !obj.has('case') || !obj.has('fields')) shape();
          const name = want(obj.get('case'), 's');
          const items = want(obj.get('fields'), 'a');
          const cases = casesOf(ty);
          const ord = cases.findIndex((c) => c.name === name);
          if (ord < 0) fail('InvalidTag');
          const c = cases[ord];
          if (items.length !== c.fields.length) shape();
          reserve(items.length, depth);
          return { tag: ord, val: packFields(c, c.fields.map((t, i) => dec(t, items[i], depth + 1))) };
        }
        default: throw new Trap('NotWire', `type ${ty.sig} has no wire schema`);
      }
    };
    return dec(ty, root, 1);
  });
}

// --------------------------------------------------------------- encoding

const ESC = { '"': '\\"', '\\': '\\\\', '\b': '\\b', '\t': '\\t', '\n': '\\n', '\f': '\\f', '\r': '\\r' };
const quote = (s) => '"' + s.replace(/["\\\u0000-\u001f]/g, (c) => ESC[c] ?? '\\u00' + c.charCodeAt(0).toString(16).padStart(2, '0')) + '"';

function base64(b) {
  let out = '';
  for (let i = 0; i < b.length; i += 3) {
    const n = (b[i] << 16) | ((b[i + 1] ?? 0) << 8) | (b[i + 2] ?? 0);
    out += B64[n >> 18] + B64[(n >> 12) & 63] + (i + 1 < b.length ? B64[(n >> 6) & 63] : '=') + (i + 2 < b.length ? B64[n & 63] : '=');
  }
  return out;
}

export function encodeJson(ty, value) {
  let nodes = 0, size = 0;
  const limit = () => { throw new Trap('EncodeLimit', 'value exceeds the JSON encoding limits'); };
  const enc = (ty, v, depth) => {
    if (depth > MAX_DEPTH || ++nodes > MAX_NODES || size > MAX_PACKET) limit();
    switch (ty.k) {
      case 'Unit': return 'null';
      case 'Bool': return v ? 'true' : 'false';
      case 'Byte': return String(v);
      case 'Int': return `"${v}"`;
      case 'String': size += v.length; return quote(v);
      case 'Bytes': size += v.length; return `"${base64(v)}"`;
      case 'newtype': return enc(ty.base, v, depth + 1);
      case 'List': return `[${v.map((x) => enc(ty.a, x, depth + 1)).join(',')}]`;
      case 'Tuple': return `[${ty.items.map((t, i) => enc(t, v[i], depth + 1)).join(',')}]`;
      case 'record': return `{${ty.fields.map((f, i) => `${quote(f[0])}:${enc(f[1], v[i], depth + 1)}`).join(',')}}`;
      case 'Option': case 'Result': case 'enum': {
        const c = casesOf(ty)[v.tag];
        const fields = fieldsOf(c, v.val).map((x, i) => enc(c.fields[i], x, depth + 1));
        return `{"case":${quote(c.name)},"fields":[${fields.join(',')}]}`;
      }
      default: throw new Trap('NotWire', `type ${ty.sig} has no wire schema`);
    }
  };
  const out = enc8.encode(enc(ty, value, 1));
  if (out.length > MAX_PACKET) limit();
  return out;
}
