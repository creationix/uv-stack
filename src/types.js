// Structural description of UVStack types ("Ty"), shared by the compiler,
// verifier, linker, codecs and VM. Two types are the same when their `sig`
// strings are equal; nominal types compare by stable key.

const prim = (n) => Object.freeze({ k: n, sig: n });
export const Unit = prim('Unit');
export const Bool = prim('Bool');
export const Byte = prim('Byte');
export const Int = prim('Int');
export const Str = prim('String');
export const Bytes = prim('Bytes');
export const PRIMS = [Unit, Bool, Byte, Int, Str, Bytes];
export const Never = Object.freeze({ k: 'Never', sig: '!' });

const gen = (k, a, b) => ({ k, a, b, sig: `${k}<${a.sig}${b ? ',' + b.sig : ''}>` });
export const Option = (a) => gen('Option', a);
export const Result = (a, b) => gen('Result', a, b);
export const List = (a) => gen('List', a);
export const MapT = (a, b) => gen('Map', a, b);
export const SetT = (a) => gen('Set', a);
export const Task = (a) => gen('Task', a);
export const Source = (a) => gen('Source', a);
export const Tuple = (items) => ({ k: 'Tuple', items, sig: `(${items.map((t) => t.sig).join(',')})` });
export const Var = (n) => ({ k: 'var', n, sig: '$' + n });
export const GENERICS = { Option, Result, List, Map: MapT, Set: SetT, Task, Source };
export const GENERIC_ARITY = { Option: 1, Result: 2, List: 1, Map: 2, Set: 1, Task: 1, Source: 1 };

export const payloadOf = (fields) => (fields.length === 0 ? Unit : fields.length === 1 ? fields[0] : Tuple(fields));

/** fields: [[name, Ty]] */
export const record = (key, wire, fields) => ({ k: 'record', key, wire: !!wire, fields, sig: key });
/** cases: [[name, [Ty], wireTag?]] */
export const enumT = (key, wire, cases) => ({
  k: 'enum', key, wire: !!wire, sig: key,
  cases: cases.map(([name, fields, tag], i) => ({ name, fields, tag: tag ?? i, payload: payloadOf(fields) })),
});
export const newtype = (key, wire, base, validator) => ({ k: 'newtype', key, wire: !!wire, base, validator, sig: key });
export const opaque = (key) => ({ k: 'opaque', key, sig: key });

const caseCache = new WeakMap();
/** Uniform view of sum types: [{name, fields, payload, tag}] or null. */
export function casesOf(ty) {
  if (ty.k === 'enum') return ty.cases;
  if (ty.k !== 'Option' && ty.k !== 'Result') return null;
  let c = caseCache.get(ty);
  if (!c) {
    c = ty.k === 'Option'
      ? [{ name: 'None', fields: [], payload: Unit, tag: 0 }, { name: 'Some', fields: [ty.a], payload: ty.a, tag: 1 }]
      : [{ name: 'Ok', fields: [ty.a], payload: ty.a, tag: 0 }, { name: 'Err', fields: [ty.b], payload: ty.b, tag: 1 }];
    caseCache.set(ty, c);
  }
  return c;
}

export function children(ty) {
  switch (ty.k) {
    case 'Option': case 'List': case 'Set': case 'Task': case 'Source': return [ty.a];
    case 'Result': case 'Map': return [ty.a, ty.b];
    case 'Tuple': return ty.items;
    case 'record': return ty.fields.map((f) => f[1]);
    case 'enum': return ty.cases.flatMap((c) => c.fields);
    case 'newtype': return [ty.base];
    default: return [];
  }
}

const isPrim = (ty) => PRIMS.includes(ty);
export function isWire(ty) {
  if (isPrim(ty)) return true;
  switch (ty.k) {
    case 'Option': case 'Result': case 'List': case 'Tuple': return children(ty).every(isWire);
    case 'record': case 'enum': case 'newtype': return ty.wire && children(ty).every(isWire);
    default: return false;
  }
}
export function isHashable(ty) {
  if (isPrim(ty)) return true;
  switch (ty.k) {
    case 'Option': case 'Result': case 'Tuple': case 'record': case 'enum': case 'newtype':
      return children(ty).every(isHashable);
    default: return false;
  }
}
/** True when a value of this type can contain a handle, task, source or mutable collection. */
export function hasRef(ty) {
  switch (ty.k) {
    case 'Map': case 'Set': case 'Task': case 'Source': case 'opaque': return true;
    default: return children(ty).some(hasRef);
  }
}

/** Layout string of a nominal declaration, used to compare against reserved descriptors. */
export function descr(ty) {
  const w = ty.wire ? 1 : 0;
  switch (ty.k) {
    case 'record': return `record ${ty.key} ${w} {${ty.fields.map(([n, t]) => `${n}:${t.sig}`).join(',')}}`;
    case 'enum': return `enum ${ty.key} ${w} {${ty.cases.map((c) => `${c.name}=${c.tag}(${c.fields.map((t) => t.sig).join(',')})`).join(',')}}`;
    case 'newtype': return `newtype ${ty.key} ${w} ${ty.base.sig}`;
    case 'opaque': return `opaque ${ty.key}`;
    default: return ty.sig;
  }
}

/** Match a pattern (a Ty that may contain Var) against a concrete Ty. */
export function unify(pat, ty, binds) {
  if (pat.k === 'var') {
    const b = binds[pat.n];
    if (b) return b.sig === ty.sig;
    binds[pat.n] = ty;
    return true;
  }
  if (pat.k !== ty.k) return false;
  switch (pat.k) {
    case 'record': case 'enum': case 'newtype': case 'opaque': return pat.key === ty.key;
    case 'Tuple': return pat.items.length === ty.items.length && pat.items.every((p, i) => unify(p, ty.items[i], binds));
    case 'Option': case 'List': case 'Set': case 'Task': case 'Source': return unify(pat.a, ty.a, binds);
    case 'Result': case 'Map': return unify(pat.a, ty.a, binds) && unify(pat.b, ty.b, binds);
    default: return true;
  }
}

/** Substitute bound variables; returns null when a variable is unbound. */
export function subst(pat, binds) {
  switch (pat.k) {
    case 'var': return binds[pat.n] ?? null;
    case 'Tuple': { const items = pat.items.map((p) => subst(p, binds)); return items.includes(null) ? null : Tuple(items); }
    case 'Option': case 'List': case 'Set': case 'Task': case 'Source': { const a = subst(pat.a, binds); return a && GENERICS[pat.k](a); }
    case 'Result': case 'Map': { const a = subst(pat.a, binds), b = subst(pat.b, binds); return a && b && GENERICS[pat.k](a, b); }
    default: return pat;
  }
}
