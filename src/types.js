// Structural description of UVStack types ("Ty") used by the compiler. A type
// is one object, and two types are the same exactly when they are the same
// object. A declaration makes its type once. The constructors of the types
// built from others (Option, a tuple and the like) hand back the object they
// already made for the same parts.
//
// A type is never named by a string spelled out from its parts. A tuple of two
// of the tuple before it, thirty times over, is thirty types, and its written
// form is a billion characters. `show` writes a type out for a message, and
// stops when the message would get that long.

const prim = (n) => Object.freeze({ k: n });
export const Unit = prim('Unit');
export const Bool = prim('Bool');
export const Byte = prim('Byte');
export const Int = prim('Int');
export const Str = prim('String');
export const Bytes = prim('Bytes');
export const PRIMS = [Unit, Bool, Byte, Int, Str, Bytes];
export const Never = Object.freeze({ k: 'Never' });

// The types already made, found by their parts: one step per part, each a
// WeakMap from that part. A type built on a declaration is forgotten along
// with the declaration, once the compile that made it is over.
const made = new Map();
const step = (node, part) => {
  node.next ??= new WeakMap();
  let next = node.next.get(part);
  if (!next) node.next.set(part, next = {});
  return next;
};
/** The one type of this kind with these parts. */
const intern = (k, parts, make) => {
  if (!made.has(k)) made.set(k, {});
  const node = parts.reduce(step, made.get(k));
  return node.ty ??= Object.freeze(make());
};

const gen = (k, a, b) => intern(k, b ? [a, b] : [a], () => ({ k, a, b }));
export const Option = (a) => gen('Option', a);
export const Result = (a, b) => gen('Result', a, b);
export const List = (a) => gen('List', a);
export const ArrayT = (a) => gen('Array', a);
export const MapT = (a, b) => gen('Map', a, b);
export const SetT = (a) => gen('Set', a);
export const Task = (a) => gen('Task', a);
export const Source = (a) => gen('Source', a);
export const Tuple = (items) => intern('Tuple', items, () => ({ k: 'Tuple', items: Object.freeze([...items]) }));
const vars = new Map();
/** A variable of a catalog pattern, such as the T of `List<$T>`. */
export const Var = (n) => vars.get(n) ?? vars.set(n, Object.freeze({ k: 'var', n })).get(n);
// These two are looked up by names from a source: with no prototype, `toString` is not in one.
export const GENERICS = { __proto__: null, Option, Result, List, Array: ArrayT, Map: MapT, Set: SetT, Task, Source };
export const GENERIC_ARITY = { __proto__: null, Option: 1, Result: 2, List: 1, Array: 1, Map: 2, Set: 1, Task: 1, Source: 1 };


// A record, object or enum is `recursive` when it contains itself, directly or through
// other types. Its values nest without bound, so it is no key. While the
// compiler is still resolving declarations that is not yet
// known: the type is `open`, and passes no check.

/** fields: [[name, Ty]] */
export const record = (key, wire, fields) => ({ k: 'record', key, wire: !!wire, fields });
/** A shared value whose `mut` fields change. fields: [[name, Ty, mut]] */
export const object = (key, fields) => ({ k: 'object', key, wire: false, fields });
/** cases: [[name, [Ty], wireTag?]] */
export const enumT = (key, wire, cases) => ({
  k: 'enum', key, wire: !!wire,
  cases: cases.map(([name, fields, tag], i) => ({ name, fields, tag: tag ?? i })),
});
export const newtype = (key, wire, base, validator) => ({ k: 'newtype', key, wire: !!wire, base, validator });
export const opaque = (key) => ({ k: 'opaque', key });

/**
 * An enum none of whose cases has a field. Its values are the cases' ordinals: scalars,
 * compared and matched as numbers, where a value of any other sum type is an object.
 */
export const isPlain = (ty) => ty.k === 'enum' && ty.cases.every((c) => c.fields.length === 0);

const caseCache = new WeakMap();
/** Uniform view of sum types: [{name, fields, tag}] or null. */
export function casesOf(ty) {
  if (ty.k === 'enum') return ty.cases;
  if (ty.k !== 'Option' && ty.k !== 'Result') return null;
  let c = caseCache.get(ty);
  if (!c) {
    c = ty.k === 'Option'
      ? [{ name: 'None', fields: [], tag: 0 }, { name: 'Some', fields: [ty.a], tag: 1 }]
      : [{ name: 'Ok', fields: [ty.a], tag: 0 }, { name: 'Err', fields: [ty.b], tag: 1 }];
    caseCache.set(ty, c);
  }
  return c;
}

export function children(ty) {
  switch (ty.k) {
    case 'Option': case 'List': case 'Array': case 'Set': case 'Task': case 'Source': return [ty.a];
    case 'Result': case 'Map': return [ty.a, ty.b];
    case 'Tuple': return ty.items;
    case 'record': case 'object': return ty.fields.map((f) => f[1]);
    case 'enum': return ty.cases.flatMap((c) => c.fields);
    case 'newtype': return [ty.base];
    default: return [];
  }
}

const isPrim = (ty) => PRIMS.includes(ty);

/** The most characters of a type that a message spells out. */
const SHOWN = 200;
/**
 * A type as it is written in a message: `Map<String,(Int,app.Item)>`. A nominal type is
 * written as its key, so one that contains itself ends there. A type too long to be worth
 * reading is cut short, which also keeps the work in proportion to what is shown.
 */
export function show(ty) {
  let out = '';
  const put = (t) => {
    if (out.length > SHOWN) return;
    if (t.key) out += t.key;
    else if (t.k === 'var') out += '$' + t.n;
    else if (t.k === 'Never') out += '!';
    else if (t.k === 'Tuple') { out += '('; t.items.forEach((item, i) => { if (i) out += ','; put(item); }); out += ')'; }
    else if (t.a) { out += t.k + '<'; put(t.a); if (t.b) { out += ','; put(t.b); } out += '>'; }
    else out += t.k;
  };
  put(ty);
  return out.length > SHOWN ? out.slice(0, SHOWN) + '...' : out;
}

// The three questions below walk everything a type holds. Each walk enters a type once:
// a declared type can be reached along many paths, and one that contains itself along
// a cycle, so a walk that followed every path would take time exponential in the number
// of declarations, or never end. A type met again is skipped as if it had passed: if it
// did not pass the first time, the walk has already stopped.

/** True when a value of this type has a wire encoding. */
export function isWire(ty) {
  const seen = new Set();
  const visit = (t) => {
    if (isPrim(t)) return true;
    switch (t.k) {
      case 'Option': case 'Result': case 'List': case 'Tuple': break;
      case 'record': case 'enum': case 'newtype': if (!t.wire || t.open) return false; break;
      default: return false;
    }
    if (seen.has(t)) return true;
    seen.add(t);
    return children(t).every(visit);
  };
  return visit(ty);
}
/** True when a value of this type can be a Map or Set key. */
export function isHashable(ty) {
  const seen = new Set();
  const visit = (t) => {
    if (isPrim(t)) return true;
    switch (t.k) {
      case 'Option': case 'Result': case 'Tuple': case 'newtype': break;
      case 'record': case 'enum': if (t.open || t.recursive) return false; break;
      default: return false;
    }
    if (seen.has(t)) return true;
    seen.add(t);
    return children(t).every(visit);
  };
  return visit(ty);
}
/** True when a value of this type can contain a handle, task, source or mutable collection. */
export function hasRef(ty) {
  const seen = new Set();
  const visit = (t) => {
    switch (t.k) {
      case 'object': case 'Array': case 'Map': case 'Set': case 'Task': case 'Source': case 'opaque': return true;
    }
    if (seen.has(t)) return false;
    seen.add(t);
    return children(t).some(visit);
  };
  return visit(ty);
}

/** Match a pattern (a Ty that may contain Var) against a concrete Ty. */
export function unify(pat, ty, binds) {
  if (pat.k === 'var') {
    const b = binds[pat.n];
    if (b) return b === ty;
    binds[pat.n] = ty;
    return true;
  }
  if (pat.k !== ty.k) return false;
  switch (pat.k) {
    case 'record': case 'object': case 'enum': case 'newtype': case 'opaque': return pat.key === ty.key;
    case 'Tuple': return pat.items.length === ty.items.length && pat.items.every((p, i) => unify(p, ty.items[i], binds));
    case 'Option': case 'List': case 'Array': case 'Set': case 'Task': case 'Source': return unify(pat.a, ty.a, binds);
    case 'Result': case 'Map': return unify(pat.a, ty.a, binds) && unify(pat.b, ty.b, binds);
    default: return true;
  }
}

/** Substitute bound variables; returns null when a variable is unbound. */
export function subst(pat, binds) {
  switch (pat.k) {
    case 'var': return binds[pat.n] ?? null;
    case 'Tuple': { const items = pat.items.map((p) => subst(p, binds)); return items.includes(null) ? null : Tuple(items); }
    case 'Option': case 'List': case 'Array': case 'Set': case 'Task': case 'Source': { const a = subst(pat.a, binds); return a && GENERICS[pat.k](a); }
    case 'Result': case 'Map': { const a = subst(pat.a, binds), b = subst(pat.b, binds); return a && b && GENERICS[pat.k](a, b); }
    default: return pat;
  }
}
