// Reserved standard declarations the compiler resolves names against: nominal
// types, event kinds and the import catalog (signatures only), read from the
// catalog text the VM also embeds (native/src/catalog.txt).
import * as T from './types.js';
import CATALOG_TEXT from './catalog-data.js';

export { CATALOG_TEXT };

export const STD_TYPES = new Map(); // stable key -> Ty

const PRIM_NAMES = Object.fromEntries(T.PRIMS.map((p) => [p.k, p]));
const sigCache = new Map();

/** Parse a signature such as `Option<(Bytes,Bytes)>`, `List<$T>` or `uv.Timer`. */
export function parseSig(s, lookup = (k) => STD_TYPES.get(k)) {
  const toks = s.match(/[$\w.]+|[<>(),]/g);
  let i = 0;
  const list = (close) => {
    const out = [ty()];
    while (toks[i] === ',') { i++; out.push(ty()); }
    if (toks[i++] !== close) throw new Error(`bad type signature ${s}`);
    return out;
  };
  const ty = () => {
    const t = toks[i++];
    if (t === '(') return T.Tuple(list(')'));
    if (t[0] === '$') return T.Var(t.slice(1));
    const args = toks[i] === '<' ? (i++, list('>')) : [];
    if (PRIM_NAMES[t]) return PRIM_NAMES[t];
    if (T.GENERICS[t]) return T.GENERICS[t](...args);
    const n = lookup(t);
    if (!n) throw new Error(`unknown type ${t} in ${s}`);
    return n;
  };
  return ty();
}
const S = (s) => {
  let t = sigCache.get(s);
  if (!t) sigCache.set(s, (t = parseSig(s)));
  return t;
};
const def = (ty) => { STD_TYPES.set(ty.key, ty); return ty; };

/** Split at `sep` outside <> and (); the `>` of `->` does not nest. */
function splitTop(s, sep) {
  const out = [];
  let depth = 0, from = 0;
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (ch === '<' || ch === '(') depth++;
    else if (ch === ')' || (ch === '>' && s[i - 1] !== '-')) depth--;
    else if (ch === sep && depth === 0) { if (i > from) out.push(s.slice(from, i)); from = i + 1; }
  }
  if (s.length > from) out.push(s.slice(from));
  return out;
}

/** The catalog lines that carry declarations, trimmed. */
export const CATALOG_LINES = CATALOG_TEXT.split('\n').map((l) => l.trim()).filter((l) => l && l[0] !== '#');

/** Event sets of the source-capable handle types, by handle key. */
export const HANDLE_EVENTS = new Map();
export const CATALOG = []; // { kind, key, params: [pattern] | (arity) => [pattern], result, pure }

// Handles first: event sets and handles refer to each other.
for (const line of CATALOG_LINES) if (line.startsWith('handle ')) def(T.opaque(splitTop(line, ' ')[1]));
for (const line of CATALOG_LINES) {
  const [what, ...w] = splitTop(line, ' ');
  if (what === 'enum') {
    def(T.enumT(w[0], false, w.slice(1).map((c) => {
      const open = c.indexOf('(');
      return open < 0 ? [c, []] : [c.slice(0, open), [S(c.slice(open + 1, -1))]];
    })));
  } else if (what === 'record') {
    def(T.record(w[0], false, w.slice(1).map((f) => { const i = f.indexOf(':'); return [f.slice(0, i), S(f.slice(i + 1))]; })));
  } else if (what === 'handle') {
    if (w[1]) HANDLE_EVENTS.set(w[0], STD_TYPES.get(w[1]));
  } else if (what === 'import') {
    const kind = w[0] === 'core' ? 0 : 1;
    const pure = w[1] === 'pure';
    const sig = w[pure ? 2 : 1];
    const open = sig.indexOf('(');
    const ps = splitTop(sig.slice(open + 1, -1), ',');
    const variadic = ps.length === 1 && ps[0].endsWith('...');
    const params = variadic ? ((p) => (n) => Array(n).fill(p))(S(ps[0].slice(0, -3))) : ps.map(S);
    CATALOG.push({ kind, key: sig.slice(0, open), params, result: S(w[w.length - 3]), pure, op: w[w.length - 1] });
  } else throw new Error(`catalog: bad line ${line}`);
}

const E = 'core.Error';

/** Event kinds a value of type `owner` can produce, as cases [{ name, fields }]; null if it is not a source. */
export function eventsFor(owner) {
  if (owner.k === 'Task') return [{ name: 'Done', fields: [owner.a] }, { name: 'Error', fields: [S(E)] }];
  if (owner.k === 'Source') return owner.a.cases;
  return HANDLE_EVENTS.get(owner.key)?.cases ?? null;
}

/** Unqualified source-language names of the standard nominal types. */
export const SOURCE_NAMES = new Map([...STD_TYPES].map(([key, ty]) => [key.slice(key.indexOf('.') + 1), ty]));

export const paramsOf = (entry, arity) => (typeof entry.params === 'function' ? entry.params(arity) : entry.params);

/** Purity byte an import instantiation must declare. */
export function purityOf(entry, binds) {
  return entry.kind === 0 && entry.pure && !Object.values(binds).some(T.hasRef) ? 1 : 0;
}
