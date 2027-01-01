// UVSB 0.5 binary module format: in-memory model, reader and writer.
//
// Module model:
//   types:     raw type_defs; entry n has ID 6+n
//              { tag: 0x10, key, flags, fields: [{ name, type }] }
//              { tag: 0x11, key, flags, cases: [{ name, wireTag, fields: [typeId] }] }
//              { tag: 0x12, key, flags, base, validator }
//              { tag: 0x13, key }
//              { tag: 0x14..0x1C, args: [typeId] }
//              { tag: 0x1D, key, fields: [{ name, type, mut }] }
//   imports:   [{ kind, key, params: [typeId], result, pure }]
//   functions: [{ name, mode, params: [typeId], result, locals: [typeId], code: [instr] }]
//   entry:     function index
// An instruction is an array [mnemonic, ...operands]; STRING carries the
// string itself, INT a bigint, BYTES a Uint8Array, SWITCH a list of targets
// and WAIT_EVENT a list of [local, case, target] arms.

export class FormatError extends Error {}

export const MAGIC = [0x55, 0x56, 0x53, 0x42, 0x00, 0x05];
export const MODES = ['fn', 'task', 'pure'];
export const TAG = {
  RECORD: 0x10, ENUM: 0x11, NEWTYPE: 0x12, OPAQUE: 0x13, OPTION: 0x14, RESULT: 0x15,
  LIST: 0x16, MAP: 0x17, SET: 0x18, TASK: 0x19, SOURCE: 0x1a, TUPLE: 0x1b, ARRAY: 0x1c, OBJECT: 0x1d,
};
const TAG_ARITY = { 0x14: 1, 0x15: 2, 0x16: 1, 0x17: 2, 0x18: 1, 0x19: 1, 0x1a: 1, 0x1c: 1 };

// Operand kinds: b byte, bool, i signed LEB, s string-pool ref, blob, u unsigned LEB,
// vu vector of u, arms vector of (slot, event, target), cases vector of (case, target).
export const OPS = {
  // constants and the operand stack
  UNIT: [0x00], BOOL: [0x01, 'bool'], BYTE: [0x02, 'b'], INT: [0x03, 'i'], STRING: [0x04, 's'], BYTES: [0x05, 'blob'],
  GET: [0x06, 'u'], SET: [0x07, 'u'], DROP: [0x08], DUP: [0x09], SWAP: [0x0a],
  // the same five on the reference stack
  GETR: [0x0b, 'u'], SETR: [0x0c, 'u'], DROPR: [0x0d], DUPR: [0x0e], SWAPR: [0x0f],
  // Int arithmetic and Bool negation
  IADD: [0x10], ISUB: [0x11], IMUL: [0x12], IDIV: [0x13], IREM: [0x14], NOT: [0x15],
  // ordered comparison of Int and of Byte
  ILT: [0x18], IGT: [0x19], ILE: [0x1a], IGE: [0x1b], BLT: [0x1c], BGT: [0x1d], BLE: [0x1e], BGE: [0x1f],
  // equality of scalars, and of String, Bytes and refinement values
  EQ: [0x20], EQ_BYTES: [0x23],
  // control
  JMP: [0x28, 'u'], JTRUE: [0x29, 'u'], JFALSE: [0x2a, 'u'], SWITCH: [0x2b, 'u', 'vu'], SELECT: [0x2c, 'u', 'u', 'cases'],
  // aggregates
  RECORD: [0x30, 'u'], FIELD: [0x31, 'u', 'u'], CASE: [0x32, 'u', 'u'], LIST_LEN: [0x33], LIST_AT: [0x34],
  FIELDR: [0x35, 'u', 'u'], LIST_ATR: [0x36], IS: [0x37, 'u', 'u'],
  // refinements and codecs
  REFINE: [0x38, 'u'], BASE: [0x39, 'u'], ENCODE: [0x3a, 'u'], DECODE: [0x3b, 'u'],
  ENCODE_JSON: [0x3c, 'u'], DECODE_JSON: [0x3d, 'u'],
  // replacing a field of an object
  PUT: [0x3e, 'u', 'u'], PUTR: [0x3f, 'u', 'u'],
  // calls, tasks and waits
  CALL: [0x40, 'u'], SPAWN: [0x41, 'u'], RET: [0x42], FAIL: [0x43], RESUME: [0x44],
  CANCEL: [0x46], UV: [0x47, 'u'], NATIVE: [0x48, 'u'], WAIT_EVENT: [0x49, 'arms'], RETR: [0x4a], AWAIT: [0x4b, 'u', 'vu'],
  // fused forms of common sequences
  TEE: [0x50, 'u'], TEER: [0x51, 'u'], IADDI: [0x52, 'i'], INC: [0x53, 'u', 'i'], RET_UNIT: [0x54],
  JILT: [0x58, 'u'], JIGT: [0x59, 'u'], JILE: [0x5a, 'u'], JIGE: [0x5b, 'u'], JEQ: [0x5c, 'u'], JNE: [0x5d, 'u'],
};
const BY_CODE = new Map(Object.entries(OPS).map(([name, [code, ...kinds]]) => [code, { name, kinds }]));

const I64_MIN = -(2n ** 63n), I64_MAX = 2n ** 63n - 1n;
const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const enc8 = new TextEncoder();

// ----------------------------------------------------------------- writer

class Writer {
  constructor() { this.a = []; }
  byte(b) { this.a.push(b); }
  u(n) {
    if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw new FormatError(`value ${n} is not a u32`);
    while (n >= 0x80) { this.a.push((n % 128) | 0x80); n = Math.floor(n / 128); }
    this.a.push(n);
  }
  i(v) {
    for (;;) {
      const b = Number(v & 0x7fn);
      v >>= 7n;
      if ((v === 0n && !(b & 0x40)) || (v === -1n && b & 0x40)) { this.a.push(b); return; }
      this.a.push(b | 0x80);
    }
  }
  blob(bytes) { this.u(bytes.length); for (const b of bytes) this.a.push(b); }
  vec(items, fn) { this.u(items.length); for (const x of items) fn(x); }
}

/** Lowercase hex of a byte array (no Node Buffer: the toolchain runs in browsers too). */
export const toHex = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');

export function encodeModule(mod) {
  const pool = [], poolIndex = new Map();
  const str = (s) => {
    let i = poolIndex.get(s);
    if (i === undefined) { i = pool.length; pool.push(s); poolIndex.set(s, i); }
    return i;
  };
  const section = (fn) => { const w = new Writer(); fn(w); return w.a; };

  const types = section((w) => w.vec(mod.types, (t) => {
    w.byte(t.tag);
    switch (t.tag) {
      case TAG.OBJECT:
        w.u(str(t.key));
        w.vec(t.fields, (f) => { w.u(str(f.name)); w.u(f.type); w.byte(+f.mut); });
        break;
      case TAG.RECORD:
        w.u(str(t.key)); w.byte(t.flags);
        w.vec(t.fields, (f) => { w.u(str(f.name)); w.u(f.type); });
        break;
      case TAG.ENUM:
        w.u(str(t.key)); w.byte(t.flags);
        w.vec(t.cases, (c) => { w.u(str(c.name)); w.u(c.wireTag); w.vec(c.fields, (f) => w.u(f)); });
        break;
      case TAG.NEWTYPE: w.u(str(t.key)); w.byte(t.flags); w.u(t.base); w.u(t.validator); break;
      case TAG.OPAQUE: w.u(str(t.key)); break;
      case TAG.TUPLE: w.vec(t.args, (a) => w.u(a)); break;
      default: for (const a of t.args) w.u(a);
    }
  }));
  const imports = section((w) => w.vec(mod.imports, (m) => {
    w.byte(m.kind); w.u(str(m.key)); w.vec(m.params, (p) => w.u(p)); w.u(m.result); w.byte(m.pure);
  }));
  const functions = section((w) => w.vec(mod.functions, (f) => {
    w.u(str(f.name)); w.byte(f.mode); w.vec(f.params, (p) => w.u(p)); w.u(f.result); w.vec(f.locals, (l) => w.u(l));
  }));
  const bodies = section((w) => w.vec(mod.functions, (f) => { w.vec(f.code, (ins) => {
    const op = OPS[ins[0]];
    if (!op) throw new FormatError(`unknown instruction ${ins[0]}`);
    w.byte(op[0]);
    op.slice(1).forEach((kind, i) => {
      const v = ins[i + 1];
      switch (kind) {
        case 'b': w.byte(v); break;
        case 'bool': w.byte(v ? 1 : 0); break;
        case 'i': w.i(BigInt(v)); break;
        case 's': w.u(str(v)); break;
        case 'blob': w.blob(v); break;
        case 'u': w.u(v); break;
        case 'vu': w.vec(v, (x) => w.u(x)); break;
        case 'cases': w.vec(v, (arm) => { w.u(arm[0]); w.u(arm[1]); }); break;
        case 'arms': w.vec(v, (arm) => { w.u(arm[0]); w.u(arm[1]); w.u(arm[2]); }); break;
      }
    });
  });
  w.vec(f.cleanups ?? [], (c) => { w.u(c[0]); w.u(c[1]); w.u(c[2]); });
  w.vec(f.masked ?? [], (r) => { w.u(r[0]); w.u(r[1]); });
  }));
  const entry = section((w) => w.u(mod.entry));
  const strings = section((w) => w.vec(pool, (s) => w.blob(enc8.encode(s)))); // after all interning

  const out = new Writer();
  for (const b of MAGIC) out.byte(b);
  [strings, types, imports, functions, bodies, entry].forEach((payload, i) => {
    out.byte(i + 1); out.u(payload.length);
    for (const b of payload) out.a.push(b);
  });
  return Uint8Array.from(out.a);
}

// ----------------------------------------------------------------- reader

class Reader {
  constructor(b, p, end) { this.b = b; this.p = p; this.end = end; }
  byte() {
    if (this.p >= this.end) throw new FormatError('unexpected end of module');
    return this.b[this.p++];
  }
  u() {
    let v = 0;
    for (let i = 0; ; i++) {
      const c = this.byte();
      if (i === 4 && c > 0x0f) throw new FormatError('u32 varint overflow');
      v += (c & 0x7f) * 2 ** (7 * i);
      if (!(c & 0x80)) {
        if (i > 0 && c === 0) throw new FormatError('overlong varint');
        return v;
      }
    }
  }
  i() {
    let v = 0n, shift = 0n, n = 0, c;
    do {
      c = this.byte();
      if (++n > 10) throw new FormatError('i64 varint overflow');
      v |= BigInt(c & 0x7f) << shift;
      shift += 7n;
    } while (c & 0x80);
    if (c & 0x40) v -= 1n << shift;
    if (v < I64_MIN || v > I64_MAX) throw new FormatError('i64 varint overflow');
    const w = new Writer();
    w.i(v);
    if (w.a.length !== n) throw new FormatError('overlong signed varint');
    return v;
  }
  blob() {
    const n = this.u();
    if (n > this.end - this.p) throw new FormatError('blob exceeds its section');
    this.p += n;
    return this.b.subarray(this.p - n, this.p);
  }
  vec(fn) {
    const n = this.u();
    if (n > this.end - this.p) throw new FormatError('vector count exceeds its section');
    const out = [];
    for (let i = 0; i < n; i++) out.push(fn());
    return out;
  }
}

export function decodeModule(bytes) {
  if (bytes.length < 6 || MAGIC.some((b, i) => bytes[i] !== b)) throw new FormatError('not a UVSB 0.5 module');
  const top = new Reader(bytes, 6, bytes.length);
  const sections = [];
  for (let id = 1; id <= 6; id++) {
    if (top.byte() !== id) throw new FormatError(`expected section ${id}`);
    const len = top.u();
    if (len > top.end - top.p) throw new FormatError(`section ${id} exceeds the module`);
    sections.push(new Reader(bytes, top.p, top.p + len));
    top.p += len;
  }
  if (top.p !== bytes.length) throw new FormatError('trailing bytes after the last section');
  const [rs, rt, ri, rf, rb, rent] = sections;
  const done = (r, id) => { if (r.p !== r.end) throw new FormatError(`unconsumed bytes in section ${id}`); };

  const pool = rs.vec(() => {
    const chars = rs.blob();
    try { return utf8.decode(chars); } catch { throw new FormatError('string pool entry is not UTF-8'); }
  });
  done(rs, 1);
  const str = (r, allowEmpty) => {
    const i = r.u();
    if (i >= pool.length) throw new FormatError('string index out of range');
    if (!allowEmpty && pool[i] === '') throw new FormatError('names and keys must be nonempty');
    return pool[i];
  };
  const bit = (r, what) => { const b = r.byte(); if (b > 1) throw new FormatError(`invalid ${what}`); return b; };
  const flags = (r) => bit(r, 'type flags');

  const types = rt.vec(() => {
    const tag = rt.byte();
    switch (tag) {
      case TAG.OBJECT: return { tag, key: str(rt), fields: rt.vec(() => ({ name: str(rt), type: rt.u(), mut: !!bit(rt, 'field mutability') })) };
      case TAG.RECORD: return { tag, key: str(rt), flags: flags(rt), fields: rt.vec(() => ({ name: str(rt), type: rt.u() })) };
      case TAG.ENUM: return {
        tag, key: str(rt), flags: flags(rt),
        cases: rt.vec(() => ({ name: str(rt), wireTag: rt.u(), fields: rt.vec(() => rt.u()) })),
      };
      case TAG.NEWTYPE: return { tag, key: str(rt), flags: flags(rt), base: rt.u(), validator: rt.u() };
      case TAG.OPAQUE: return { tag, key: str(rt) };
      case TAG.TUPLE: return { tag, args: rt.vec(() => rt.u()) };
      default: {
        const n = TAG_ARITY[tag];
        if (!n) throw new FormatError(`reserved type tag 0x${tag.toString(16)}`);
        return { tag, args: Array.from({ length: n }, () => rt.u()) };
      }
    }
  });
  done(rt, 2);

  const imports = ri.vec(() => ({
    kind: bit(ri, 'import kind'), key: str(ri), params: ri.vec(() => ri.u()), result: ri.u(), pure: bit(ri, 'purity flag'),
  }));
  done(ri, 3);
  const functions = rf.vec(() => {
    const name = str(rf), mode = rf.byte();
    if (mode > 2) throw new FormatError('invalid definition mode');
    return { name, mode, params: rf.vec(() => rf.u()), result: rf.u(), locals: rf.vec(() => rf.u()), code: null };
  });
  done(rf, 4);

  const bodies = rb.vec(() => {
    const code = rb.vec(() => {
      const code = rb.byte(), op = BY_CODE.get(code);
      if (!op) throw new FormatError(`unknown opcode 0x${code.toString(16)}`);
      const ins = [op.name];
      for (const kind of op.kinds) {
        switch (kind) {
          case 'b': ins.push(rb.byte()); break;
          case 'bool': ins.push(bit(rb, 'BOOL operand')); break;
          case 'i': ins.push(rb.i()); break;
          case 's': ins.push(str(rb, true)); break;
          case 'blob': ins.push(rb.blob().slice()); break;
          case 'u': ins.push(rb.u()); break;
          case 'vu': ins.push(rb.vec(() => rb.u())); break;
          case 'cases': ins.push(rb.vec(() => [rb.u(), rb.u()])); break;
          case 'arms': ins.push(rb.vec(() => [rb.u(), rb.u(), rb.u()])); break;
        }
      }
      return ins;
    });
    if (code.length === 0) throw new FormatError('a body needs at least one instruction');
    const cleanups = rb.vec(() => [rb.u(), rb.u(), rb.u()]);
    const masked = rb.vec(() => [rb.u(), rb.u()]);
    checkRanges(cleanups, code.length);
    checkRanges(masked, code.length);
    // Unwinding only moves forward through a body, so it ends.
    for (const [, end, handler] of cleanups) if (handler < end || handler >= code.length) throw new FormatError('a cleanup handler must follow its range');
    return { code, cleanups, masked };
  });
  done(rb, 5);
  if (bodies.length !== functions.length) throw new FormatError('body count differs from function count');
  functions.forEach((f, i) => Object.assign(f, bodies[i]));
  const entry = rent.u();
  done(rent, 6);
  return { types, imports, functions, entry };
}

/** Ranges are nonempty, in order, and do not overlap. */
function checkRanges(ranges, n) {
  let after = 0;
  for (const [start, end] of ranges) {
    if (start < after || start >= end || end > n) throw new FormatError('cleanup ranges must be nonempty, ordered and disjoint');
    after = end;
  }
}
