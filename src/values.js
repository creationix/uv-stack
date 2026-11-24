// Runtime value representation.
//
//   Unit -> null            Bool -> boolean        Byte -> number
//   Int -> bigint           String -> string       Bytes -> Uint8Array
//   record / tuple -> array of fields
//   enum / Option / Result -> { tag: caseOrdinal, val: payload }
//   newtype -> its base string        List -> array
//   Map -> Map(key string -> [k, v])  Set -> Map(key string -> value)
//   handles, sources, tasks -> objects compared by identity

export class Trap extends Error {
  constructor(code, message) { super(message ?? code); this.code = code; this.name = 'Trap'; }
}

export const NONE = Object.freeze({ tag: 0, val: null });
export const some = (v) => ({ tag: 1, val: v });
export const ok = (v) => ({ tag: 0, val: v });
export const err = (e) => ({ tag: 1, val: e });

export const INT_MIN = -(2n ** 63n);
export const INT_MAX = 2n ** 63n - 1n;

/** Build a core.Error record: (code, message, native: Option<Int>). */
export function errorValue(code, message, native) {
  return [String(code), String(message), Number.isInteger(native) ? some(BigInt(native)) : NONE];
}

export function bytesEqual(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

export function equal(ty, a, b) {
  switch (ty.k) {
    case 'Unit': return true;
    case 'Bytes': return bytesEqual(a, b);
    case 'record': return ty.fields.every((f, i) => equal(f[1], a[i], b[i]));
    case 'Tuple': return ty.items.every((t, i) => equal(t, a[i], b[i]));
    case 'enum': return a.tag === b.tag && equal(ty.cases[a.tag].payload, a.val, b.val);
    case 'Option': return a.tag === b.tag && (a.tag === 0 || equal(ty.a, a.val, b.val));
    case 'Result': return a.tag === b.tag && equal(a.tag === 0 ? ty.a : ty.b, a.val, b.val);
    case 'List': return a.length === b.length && a.every((x, i) => equal(ty.a, x, b[i]));
    default: return a === b;
  }
}

/** Canonical string key for a hashable value; equal values give equal keys. */
export function keyOf(ty, v) {
  const walk = (ty, v) => {
    switch (ty.k) {
      case 'Unit': return 0;
      case 'Bool': case 'Byte': return v;
      case 'Int': return v.toString();
      case 'String': case 'newtype': return 's' + v;
      case 'Bytes': return Buffer.from(v.buffer, v.byteOffset, v.length).toString('hex');
      case 'record': return ty.fields.map((f, i) => walk(f[1], v[i]));
      case 'Tuple': return ty.items.map((t, i) => walk(t, v[i]));
      case 'enum': return [v.tag, walk(ty.cases[v.tag].payload, v.val)];
      case 'Option': return v.tag ? [1, walk(ty.a, v.val)] : [0];
      case 'Result': return [v.tag, walk(v.tag ? ty.b : ty.a, v.val)];
      default: throw new Trap('InvalidArgument', `type ${ty.sig} is not hashable`);
    }
  };
  return JSON.stringify(walk(ty, v));
}
