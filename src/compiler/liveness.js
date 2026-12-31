// Liveness of locals in one finished function body, where every branch
// target is an instruction index. A local is live before an instruction if
// some path from there reads it before writing it. A trap's path to its
// cleanup handler counts, as it does in the verifier, so the arguments a
// defer captured stay live wherever unwinding could need them.
//
// It is found first for whole blocks, runs of instructions that control enters
// only at the start and that unwind to one place, and then for the
// instructions of each. A set of locals is a row of bits.
//
// The peephole pass uses it to remove stores nothing reads, and the compiler
// to let locals of one type share a slot when they are never live together.

/** Instructions after which control never falls through. */
export const ENDS = new Set(['JMP', 'RET', 'RETR', 'RET_UNIT', 'FAIL', 'SWITCH', 'SELECT', 'AWAIT', 'WAIT_EVENT', 'RESUME']);

/** Call `fn` with each place an instruction can jump to. */
export function eachTarget(ins, fn) {
  switch (ins[0]) {
    case 'JMP': case 'JTRUE': case 'JFALSE': case 'JILT': case 'JIGE': case 'JIGT': case 'JILE': case 'JEQ': case 'JNE': fn(ins[1]); break;
    case 'SWITCH': case 'AWAIT': for (const to of ins[2]) fn(to); break;
    case 'SELECT': fn(ins[2]); for (const arm of ins[3]) fn(arm[1]); break;
    case 'WAIT_EVENT': for (const arm of ins[1]) fn(arm[2]); break;
  }
}

/** The local an instruction reads, or -1. A WAIT_EVENT reads the one of each arm instead. */
function readBy(ins) {
  switch (ins[0]) {
    case 'GET': case 'GETR': case 'INC': return ins[1]; // INC can trap on overflow, so it is never removed
    default: return -1;
  }
}
/** The local an instruction writes, or -1. */
function writtenBy(ins) {
  switch (ins[0]) {
    case 'SET': case 'SETR': case 'TEE': case 'TEER': case 'INC': return ins[1];
    default: return -1;
  }
}

const has = (bits, x) => (bits[x >> 5] >>> (x & 31)) & 1;
const add = (bits, x) => { bits[x >> 5] |= 1 << (x & 31); };

/**
 * Call `visit(i, local, live, dead)` for each instruction that writes a local. `live` has a
 * bit for each local that is live after it, on its normal successors and at its cleanup
 * handler, and is good for the length of the call. `dead` says that nothing reads the
 * local it wrote.
 */
function eachWrite(code, cleanups, visit) {
  const n = code.length;
  let locals = 0;
  const starts = new Uint8Array(n + 1);
  starts[0] = 1;
  const start = (at) => { starts[at] = 1; };
  for (const [from, to, handler] of cleanups) { start(from); start(to); start(handler); }
  for (let i = 0; i < n; i++) {
    const ins = code[i];
    locals = Math.max(locals, readBy(ins) + 1, writtenBy(ins) + 1);
    if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) locals = Math.max(locals, arm[0] + 1);
    eachTarget(ins, start);
    if (ENDS.has(ins[0]) || ins[0][0] === 'J') start(i + 1);
  }
  const words = (locals + 31) >> 5;
  if (words === 0) return;

  const first = [], block = new Int32Array(n);
  for (let i = 0; i < n; i++) { if (starts[i]) first.push(i); block[i] = first.length - 1; }
  const blocks = first.length;
  first.push(n);
  // What is live where each block starts begins as what it reads before writing.
  const rows = (count) => Array.from({ length: count }, () => new Uint32Array(words));
  const live = rows(blocks), written = rows(blocks), next = [], unwinds = new Int32Array(blocks).fill(-1);
  for (let b = 0; b < blocks; b++) {
    const reads = live[b], writes = written[b];
    for (let i = first[b]; i < first[b + 1]; i++) {
      const ins = code[i], read = readBy(ins), write = writtenBy(ins);
      if (read >= 0 && !has(writes, read)) add(reads, read);
      if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) if (!has(writes, arm[0])) add(reads, arm[0]);
      if (write >= 0) add(writes, write);
    }
    const last = code[first[b + 1] - 1], to = [];
    eachTarget(last, (at) => to.push(block[at]));
    if (!ENDS.has(last[0]) && b + 1 < blocks) to.push(b + 1);
    next.push(to);
    for (const [from, end, handler] of cleanups) if (from <= first[b] && first[b] < end) { unwinds[b] = block[handler]; break; }
  }
  for (let changed = true; changed;) {
    changed = false;
    for (let b = blocks - 1; b >= 0; b--) {
      const mine = live[b], writes = written[b];
      for (let w = 0; w < words; w++) {
        let after = 0;
        for (const to of next[b]) after |= live[to][w];
        const now = mine[w] | (after & ~writes[w]) | (unwinds[b] < 0 ? 0 : live[unwinds[b]][w]);
        if (now >>> 0 !== mine[w]) { mine[w] = now; changed = true; }
      }
    }
  }

  const now = new Uint32Array(words);
  for (let b = 0; b < blocks; b++) {
    const held = unwinds[b] < 0 ? null : live[unwinds[b]]; // live all through, for the handler
    now.fill(0);
    for (const to of next[b]) for (let w = 0; w < words; w++) now[w] |= live[to][w];
    for (let i = first[b + 1] - 1; i >= first[b]; i--) {
      const ins = code[i], read = readBy(ins), write = writtenBy(ins);
      const dead = write >= 0 && read < 0 && !has(now, write);
      if (held && i === first[b + 1] - 1) for (let w = 0; w < words; w++) now[w] |= held[w];
      if (write >= 0) {
        visit(i, write, now, dead);
        if (!held || !has(held, write)) now[write >> 5] &= ~(1 << (write & 31));
      }
      if (read >= 0) add(now, read);
      if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) add(now, arm[0]);
    }
  }
}

/**
 * Stores to a local that nothing reads again: `TEE` and `TEER` go, `SET`
 * and `SETR` become drops. Returns the new code, with removed instructions
 * set to null, or null when every store is read.
 */
export function deadStores(code, cleanups) {
  let out = null;
  eachWrite(code, cleanups, (i, _local, _live, dead) => {
    if (!dead) return;
    out ??= [...code];
    const op = code[i][0];
    out[i] = op === 'SET' ? ['DROP'] : op === 'SETR' ? ['DROPR'] : null;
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
  // Two locals interfere if one is written while the other is live.
  const words = (types.length + 31) >> 5;
  const clash = types.map(() => new Uint32Array(words));
  const named = new Uint8Array(types.length);
  for (const ins of code) {
    if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) named[arm[0]] = 1;
    else { const local = Math.max(readBy(ins), writtenBy(ins)); if (local >= 0) named[local] = 1; }
  }
  eachWrite(code, cleanups, (_i, local, live) => {
    const mine = clash[local];
    for (let w = 0; w < live.length; w++) {
      mine[w] |= live[w];
      for (let bits = live[w]; bits; bits &= bits - 1) add(clash[(w << 5) + 31 - Math.clz32(bits & -bits)], local);
    }
  });
  const slot = new Array(types.length);
  const members = [];
  for (let p = 0; p < nparams; p++) { slot[p] = p; members.push([p]); }
  for (let x = nparams; x < types.length; x++) {
    if (!named[x]) continue;
    let s = members.findIndex((m) => types[m[0]] === types[x] && m.every((y) => !has(clash[x], y)));
    if (s < 0) { s = members.length; members.push([]); }
    members[s].push(x);
    slot[x] = s;
  }
  const renamed = (ins) => {
    if (ins[0] === 'WAIT_EVENT') return ['WAIT_EVENT', ins[1].map(([local, kind, target]) => [slot[local], kind, target])];
    if (readBy(ins) < 0 && writtenBy(ins) < 0) return ins;
    return ins.length === 2 ? [ins[0], slot[ins[1]]] : [ins[0], slot[ins[1]], ins[2]];
  };
  return { code: code.map(renamed), types: members.map((m) => types[m[0]]) };
}
