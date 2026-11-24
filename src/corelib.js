// Required core library: providers for the `core.*` native imports.
// Each provider is (runtime, linkedImport) => implementation.
import { NONE, some, equal, keyOf } from './values.js';
import { utf8 } from './wire.js';

const enc8 = new TextEncoder();
const alnum = (b) => (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122);
const simple = (fn) => () => fn;

export const coreImpls = {
  'core.print': (rt) => (s) => { rt.out(s); return null; },
  'core.log': (rt) => (e) => { rt.errOut(`${e[0]}: ${e[1]}`); return null; },
  'core.args': (rt) => () => rt.args.slice(),

  'core.string.bytes': simple((s) => enc8.encode(s)),
  'core.string.is_empty': simple((s) => s.length === 0),
  'core.string.concat': simple((a, b) => a + b),
  'core.string.from_utf8': simple((b) => { try { return some(utf8.decode(b)); } catch { return NONE; } }),

  'core.bytes.len': simple((b) => BigInt(b.length)),
  'core.bytes.is_empty': simple((b) => b.length === 0),
  'core.bytes.contains': simple((b, x) => b.includes(x)),
  'core.bytes.to_list': simple((b) => Array.from(b)),
  'core.bytes.split_once_byte': simple((b, x) => {
    const i = b.indexOf(x);
    return i < 0 ? NONE : some([b.subarray(0, i), b.subarray(i + 1)]);
  }),
  'core.bytes.concat': simple((parts) => {
    const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let o = 0;
    for (const p of parts) { out.set(p, o); o += p.length; }
    return out;
  }),

  'core.byte.is_ascii_alnum': simple(alnum),
  'core.byte.to_int': simple((b) => BigInt(b)),
  'core.byte.lt': simple((a, b) => a < b),
  'core.byte.to_string': simple((b) => String(b)),
  'core.int.to_string': simple((n) => n.toString()),
  'core.bool.to_string': simple((b) => (b ? 'true' : 'false')),

  'core.list.len': simple((l) => BigInt(l.length)),
  'core.list.get': simple((l, i) => (i >= 0n && i < BigInt(l.length) ? some(l[Number(i)]) : NONE)),
  'core.list.new': simple((...xs) => xs),

  'core.map.new': simple(() => new Map()),
  'core.map.get': (rt, m) => (map, k) => { const e = map.get(keyOf(m.binds.K, k)); return e ? some(e[1]) : NONE; },
  'core.map.set': (rt, m) => (map, k, v) => { map.set(keyOf(m.binds.K, k), [k, v]); return null; },
  'core.map.remove': (rt, m) => (map, k) => { map.delete(keyOf(m.binds.K, k)); return null; },

  'core.set.new': simple(() => new Map()),
  'core.set.insert': (rt, m) => (set, x) => { const k = keyOf(m.binds.T, x); if (!set.has(k)) set.set(k, x); return null; },
  'core.set.remove': (rt, m) => (set, x) => { set.delete(keyOf(m.binds.T, x)); return null; },
  'core.set.is_empty': simple((set) => set.size === 0),
  'core.set.values': simple((set) => [...set.values()]),

  'core.equal': (rt, m) => (a, b) => equal(m.binds.T, a, b),
};
