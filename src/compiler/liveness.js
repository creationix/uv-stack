// Liveness of locals in one finished function body, where every branch
// target is an instruction index. A local is live before an instruction if
// some path from there reads it before writing it. A trap's path to its
// cleanup handler counts, as it does in the verifier, so the arguments a
// defer captured stay live wherever unwinding could need them.
//
// The peephole pass uses it to remove stores nothing reads, and the compiler
// to let locals of one type share a slot when they are never live together.

/** Instructions after which control never falls through. */
export const ENDS = new Set(['JMP', 'RET', 'RETR', 'RET_UNIT', 'FAIL', 'SWITCH', 'SELECT', 'AWAIT', 'WAIT_EVENT', 'RESUME']);
const JUMPS = new Set(['JMP', 'JTRUE', 'JFALSE', 'JILT', 'JIGE', 'JIGT', 'JILE', 'JEQ', 'JNE']);

export const targetsOf = (ins) => {
  if (JUMPS.has(ins[0])) return [ins[1]];
  if (ins[0] === 'SWITCH' || ins[0] === 'AWAIT') return ins[2];
  if (ins[0] === 'SELECT') return [ins[2], ...ins[3].map((arm) => arm[1])];
  if (ins[0] === 'WAIT_EVENT') return ins[1].map((arm) => arm[2]);
  return [];
};

const STORES = new Set(['SET', 'SETR', 'TEE', 'TEER']);

/** The locals an instruction reads, and the one it writes. */
function access(ins) {
  switch (ins[0]) {
    case 'GET': case 'GETR': return { use: [ins[1]] };
    case 'SET': case 'SETR': case 'TEE': case 'TEER': return { use: [], def: ins[1] };
    case 'INC': return { use: [ins[1]], def: ins[1] }; // can trap on overflow, so it is never removed
    case 'WAIT_EVENT': return { use: ins[1].map((arm) => arm[0]) };
    default: return null;
  }
}

/** Every local an instruction names, rewritten through `fn`. */
function renamed(ins, fn) {
  if (ins[0] === 'WAIT_EVENT') return ['WAIT_EVENT', ins[1].map(([slot, kind, target]) => [fn(slot), kind, target])];
  if (access(ins)) return [ins[0], fn(ins[1]), ...ins.slice(2)];
  return ins;
}

/**
 * Live locals before each instruction, as sets of local indices, and the
 * locals live after each one: on its normal successors (`after`), and also
 * at its cleanup handler (`afterAny`).
 */
export function liveness(code, cleanups) {
  const n = code.length;
  const succ = code.map((ins, i) => {
    const out = [...targetsOf(ins)];
    if (!ENDS.has(ins[0]) && i + 1 < n) out.push(i + 1);
    return out;
  });
  const handler = code.map((_, i) => cleanups.find(([a, b]) => a <= i && i < b)?.[2]);
  const live = code.map(() => new Set());
  const after = (i) => {
    const out = new Set();
    for (const s of succ[i]) for (const x of live[s]) out.add(x);
    return out;
  };
  for (let changed = true; changed;) {
    changed = false;
    for (let i = n - 1; i >= 0; i--) {
      const a = access(code[i]);
      const set = after(i);
      if (a?.def !== undefined) set.delete(a.def);
      if (handler[i] !== undefined) for (const x of live[handler[i]]) set.add(x);
      for (const x of a?.use ?? []) set.add(x);
      if (set.size !== live[i].size) { live[i] = set; changed = true; }
    }
  }
  const afterAny = (i) => {
    const out = after(i);
    if (handler[i] !== undefined) for (const x of live[handler[i]]) out.add(x);
    return out;
  };
  return { live, after, afterAny };
}

/**
 * Stores to a local that nothing reads again: `TEE` and `TEER` go, `SET`
 * and `SETR` become drops. Returns the new code, with removed instructions
 * set to null, or null when every store is read.
 */
export function deadStores(code, cleanups) {
  const { after } = liveness(code, cleanups);
  let out = null;
  code.forEach((ins, i) => {
    if (!STORES.has(ins[0]) || after(i).has(ins[1])) return;
    out ??= [...code];
    out[i] = ins[0] === 'SET' ? ['DROP'] : ins[0] === 'SETR' ? ['DROPR'] : null;
  });
  return out;
}

/**
 * Gives locals of the same type one slot when they are never live at the
 * same time, and drops locals no instruction names. Parameters keep their
 * slots; a later local may share one once the parameter is dead. `types`
 * holds every local's type id, parameters first. Returns the renumbered
 * code and the type of each slot.
 */
export function shareSlots(code, cleanups, types, nparams) {
  const { afterAny } = liveness(code, cleanups);
  // Two locals interfere if one is written while the other is live.
  const clash = types.map(() => new Set());
  const named = new Set();
  code.forEach((ins, i) => {
    const a = access(ins);
    if (!a) return;
    for (const x of a.use) named.add(x);
    if (a.def === undefined) return;
    named.add(a.def);
    for (const y of afterAny(i)) if (y !== a.def) { clash[a.def].add(y); clash[y].add(a.def); }
  });
  const slot = new Array(types.length);
  const members = [];
  for (let p = 0; p < nparams; p++) { slot[p] = p; members.push([p]); }
  for (let x = nparams; x < types.length; x++) {
    if (!named.has(x)) continue;
    let s = members.findIndex((m) => types[m[0]] === types[x] && m.every((y) => !clash[x].has(y)));
    if (s < 0) { s = members.length; members.push([]); }
    members[s].push(x);
    slot[x] = s;
  }
  return { code: code.map((ins) => renamed(ins, (x) => slot[x])), types: members.map((m) => types[m[0]]) };
}
