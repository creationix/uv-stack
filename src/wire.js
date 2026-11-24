// Canonical binary ADT codec ("Wire types and canonical packets").
import { casesOf } from './types.js';
import { Trap, NONE, some, ok, err } from './values.js';

export const MAX_PACKET = 1048576;
export const MAX_DEPTH = 64;
export const MAX_NODES = 1048576;
export const DECODE_ERRORS = ['PacketTooLarge', 'UnexpectedEnd', 'InvalidVarint', 'InvalidTag', 'LimitExceeded',
  'InvalidUtf8', 'InvalidValue', 'TrailingBytes', 'InvalidJson', 'JsonShape', 'InvalidBase64'];

export class DecodeFail { constructor(name) { this.name = name; } }
export const fail = (name) => { throw new DecodeFail(name); };
export const decodeErr = (name) => err({ tag: DECODE_ERRORS.indexOf(name), val: null });
export const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const enc8 = new TextEncoder();

/** Declared fields of an enum case from its single VM payload value, and back. */
export const fieldsOf = (c, val) => (c.fields.length === 0 ? [] : c.fields.length === 1 ? [val] : val);
export const packFields = (c, vals) => (c.fields.length === 0 ? null : c.fields.length === 1 ? vals[0] : vals);

/** Run a decoder body, turning DecodeFail into Err(DecodeError). */
export function guard(fn) {
  try { return ok(fn()); } catch (e) {
    if (e instanceof DecodeFail) return decodeErr(e.name);
    throw e;
  }
}

/** Shared node/depth budget: reserve an aggregate's children before visiting them. */
export function budget() {
  let nodes = MAX_NODES - 1; // the root is reserved up front
  return (count, depth) => {
    if (count === 0) return;
    if (depth + 1 > MAX_DEPTH) fail('LimitExceeded');
    nodes -= count;
    if (nodes < 0) fail('LimitExceeded');
  };
}

const limit = () => { throw new Trap('EncodeLimit', 'value exceeds the wire encoding limits'); };

export function encode(ty, value) {
  const out = [];
  let nodes = 0;
  const uvar = (n) => { while (n >= 0x80) { out.push((n % 128) | 0x80); n = Math.floor(n / 128); } out.push(n); };
  const blob = (b) => {
    if (out.length + b.length > MAX_PACKET) limit();
    uvar(b.length);
    for (let i = 0; i < b.length; i++) out.push(b[i]);
  };
  const enc = (ty, v, depth) => {
    if (depth > MAX_DEPTH || ++nodes > MAX_NODES || out.length > MAX_PACKET) limit();
    switch (ty.k) {
      case 'Unit': return;
      case 'Bool': out.push(v ? 1 : 0); return;
      case 'Byte': out.push(v); return;
      case 'Int': {
        let z = v >= 0n ? v * 2n : -v * 2n - 1n;
        while (z >= 0x80n) { out.push(Number(z & 0x7fn) | 0x80); z >>= 7n; }
        out.push(Number(z));
        return;
      }
      case 'Bytes': blob(v); return;
      case 'String': blob(enc8.encode(v)); return;
      case 'newtype': enc(ty.base, v, depth + 1); return;
      case 'List': uvar(v.length); for (const x of v) enc(ty.a, x, depth + 1); return;
      case 'Tuple': ty.items.forEach((t, i) => enc(t, v[i], depth + 1)); return;
      case 'record': ty.fields.forEach((f, i) => enc(f[1], v[i], depth + 1)); return;
      case 'Option': case 'Result': case 'enum': {
        const c = casesOf(ty)[v.tag];
        uvar(c.tag);
        fieldsOf(c, v.val).forEach((x, i) => enc(c.fields[i], x, depth + 1));
        return;
      }
      default: throw new Trap('NotWire', `type ${ty.sig} has no wire schema`);
    }
  };
  enc(ty, value, 1);
  if (out.length > MAX_PACKET) limit();
  return Uint8Array.from(out);
}

/**
 * Decode one packet of root type `ty`. `validate(newtypeTy, string) -> boolean`
 * runs refinement predicates. Returns a Result<T, DecodeError> value.
 */
export function decode(ty, buf, validate) {
  return guard(() => {
    if (buf.length > MAX_PACKET) fail('PacketTooLarge');
    let p = 0;
    const reserve = budget();
    const byte = () => (p < buf.length ? buf[p++] : fail('UnexpectedEnd'));
    const u32 = () => {
      let v = 0;
      for (let i = 0; ; i++) {
        const c = byte();
        if (i === 4 && c > 0x0f) fail('InvalidVarint');
        v += (c & 0x7f) * 2 ** (7 * i);
        if (!(c & 0x80)) { if (i > 0 && c === 0) fail('InvalidVarint'); return v; }
      }
    };
    const u64 = () => {
      let v = 0n;
      for (let i = 0; ; i++) {
        const c = byte();
        if (i === 9 && c > 0x01) fail('InvalidVarint');
        v |= BigInt(c & 0x7f) << BigInt(7 * i);
        if (!(c & 0x80)) { if (i > 0 && c === 0) fail('InvalidVarint'); return v; }
      }
    };
    const blob = () => {
      const n = u32();
      if (n > MAX_PACKET) fail('LimitExceeded');
      if (n > buf.length - p) fail('UnexpectedEnd');
      p += n;
      return buf.subarray(p - n, p);
    };
    const dec = (ty, depth) => {
      switch (ty.k) {
        case 'Unit': return null;
        case 'Bool': { const b = byte(); if (b > 1) fail('InvalidTag'); return b === 1; }
        case 'Byte': return byte();
        case 'Int': { const z = u64(); return (z >> 1n) ^ -(z & 1n); }
        case 'Bytes': return blob();
        case 'String': { const b = blob(); try { return utf8.decode(b); } catch { return fail('InvalidUtf8'); } }
        case 'newtype': {
          reserve(1, depth);
          const s = dec(ty.base, depth + 1);
          if (!validate(ty, s)) fail('InvalidValue');
          return s;
        }
        case 'Option': {
          const t = byte();
          if (t > 1) fail('InvalidTag');
          if (t === 0) return NONE;
          reserve(1, depth);
          return some(dec(ty.a, depth + 1));
        }
        case 'Result': {
          const t = byte();
          if (t > 1) fail('InvalidTag');
          reserve(1, depth);
          return { tag: t, val: dec(t ? ty.b : ty.a, depth + 1) };
        }
        case 'List': {
          const n = u32();
          reserve(n, depth);
          const out = new Array(n);
          for (let i = 0; i < n; i++) out[i] = dec(ty.a, depth + 1);
          return out;
        }
        case 'Tuple': reserve(ty.items.length, depth); return ty.items.map((t) => dec(t, depth + 1));
        case 'record': reserve(ty.fields.length, depth); return ty.fields.map((f) => dec(f[1], depth + 1));
        case 'enum': {
          const tag = u32();
          const ord = ty.cases.findIndex((c) => c.tag === tag);
          if (ord < 0) fail('InvalidTag');
          const c = ty.cases[ord];
          reserve(c.fields.length, depth);
          return { tag: ord, val: packFields(c, c.fields.map((t) => dec(t, depth + 1))) };
        }
        default: throw new Trap('NotWire', `type ${ty.sig} has no wire schema`);
      }
    };
    const v = dec(ty, 1);
    if (p !== buf.length) fail('TrailingBytes');
    return v;
  });
}
