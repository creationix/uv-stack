// Peephole optimizer for one function body. It runs on finished code, where
// every branch target is an instruction index, and only makes local rewrites
// that keep the verifier's view of the stacks intact: jump threading, removal
// of values that are pushed only to be dropped, and fusion of common
// instruction pairs into the single-instruction forms of the catalog, and
// removal of stores to locals that nothing reads again.
//
// Cleanup ranges ([start, end) pairs, with a handler for each in `cleanups`)
// are kept in step: a boundary between ranges is treated like a label, so no
// rewrite merges instructions that unwind differently, and a handler, which
// only unwinding reaches, counts as reached.

import { ENDS, eachTarget, deadStores } from './liveness.js';

const INVERT = { JTRUE: 'JFALSE', JFALSE: 'JTRUE', JILT: 'JIGE', JIGE: 'JILT', JIGT: 'JILE', JILE: 'JIGT', JEQ: 'JNE', JNE: 'JEQ' };
const JUMPS = new Set(['JMP', ...Object.keys(INVERT)]);
/** A comparison followed by JTRUE or JFALSE is one compare-and-branch. */
const FUSED = {
  ILT: ['JILT', 'JIGE'], IGT: ['JIGT', 'JILE'], ILE: ['JILE', 'JIGT'], IGE: ['JIGE', 'JILT'], EQ: ['JEQ', 'JNE'],
};
/** Pushes without side effects, and the drop that undoes each. */
const PURE = { UNIT: 'DROP', BOOL: 'DROP', BYTE: 'DROP', INT: 'DROP', GET: 'DROP', STRING: 'DROPR', BYTES: 'DROPR', GETR: 'DROPR' };
const I64_MIN = -(2n ** 63n);

const retarget = (ins, fn) => {
  if (JUMPS.has(ins[0])) ins[1] = fn(ins[1]);
  else if (ins[0] === 'SWITCH' || ins[0] === 'AWAIT') ins[2] = ins[2].map(fn);
  else if (ins[0] === 'SELECT') { ins[2] = fn(ins[2]); for (const arm of ins[3]) arm[1] = fn(arm[1]); }
  else if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) arm[2] = fn(arm[2]);
};

/** Drop the instructions set to null; a branch to one moves to the next survivor. */
function compact(code, tables) {
  const moved = new Array(code.length + 1);
  let n = 0;
  code.forEach((ins, i) => { moved[i] = n; if (ins) n++; });
  moved[code.length] = n;
  const out = code.filter(Boolean);
  for (const ins of out) retarget(ins, (t) => moved[t]);
  // A range that lost all its instructions goes too.
  tables.cleanups = tables.cleanups.map(([a, b, h]) => [moved[a], moved[b], moved[h]]).filter(([a, b]) => a < b);
  tables.masked = tables.masked.map(([a, b]) => [moved[a], moved[b]]).filter(([a, b]) => a < b);
  return out;
}

/** One round of rewrites; returns the new code, or null when nothing applied. */
function round(input, tables) {
  let code = input, changed = false;

  // A branch to an unconditional JMP goes straight to where that JMP goes.
  for (const ins of code) {
    retarget(ins, (t) => {
      let hops = 0;
      while (code[t][0] === 'JMP' && code[t][1] !== t && hops++ < code.length) { t = code[t][1]; changed = true; }
      return t;
    });
  }

  // Instructions nothing reaches are removed (threading leaves some behind).
  const reached = new Uint8Array(code.length);
  const todo = [0, ...tables.cleanups.map((c) => c[2])];
  const visit = (to) => { if (!reached[to]) todo.push(to); };
  while (todo.length) {
    for (let i = todo.pop(); i < code.length && !reached[i]; i++) {
      reached[i] = 1;
      eachTarget(code[i], visit);
      if (ENDS.has(code[i][0])) break;
    }
  }
  if (reached.includes(0)) {
    code = compact(code.map((ins, i) => (reached[i] ? ins : null)), tables);
    changed = true;
  }

  // A store nothing reads again goes; a pushed value it took is dropped.
  const dead = deadStores(code, tables.cleanups);
  if (dead) {
    code = compact(dead, tables);
    changed = true;
  }

  const targeted = new Uint8Array(code.length + 1);
  const target = (at) => { targeted[at] = 1; };
  for (const ins of code) eachTarget(ins, target);
  for (const [a, b, h] of tables.cleanups) { target(a); target(b); target(h); }
  for (const [a, b] of tables.masked) { target(a); target(b); }
  const free = (i) => i < code.length && code[i] && !targeted[i]; // only reached by falling through
  /** Put `ins` in place of instruction `i`, or nothing, and leave out the `more` after it. */
  const put = (i, ins, more) => { code[i] = ins; for (let k = 1; k <= more; k++) code[i + k] = null; changed = true; };
  for (let i = 0; i < code.length; i++) {
    const a = code[i], b = code[i + 1];
    if (!a) continue;
    const op = a[0];
    if (op === 'JMP') { if (a[1] === i + 1) put(i, null, 0); continue; }
    if (!b) continue;
    const next = b[0], fuses = !targeted[i + 1]; // the two can be one: `b` is only reached by falling through
    switch (op) {
      case 'JTRUE': case 'JFALSE': case 'JILT': case 'JIGE': case 'JIGT': case 'JILE': case 'JEQ': case 'JNE':
        // A conditional branch over a JMP is the opposite branch.
        if (next === 'JMP' && a[1] === i + 2 && fuses) put(i, [INVERT[op], b[1]], 1);
        continue;
      case 'NOT':
        if ((next === 'JTRUE' || next === 'JFALSE') && fuses) put(i, [INVERT[next], b[1]], 1);
        continue;
      case 'ILT': case 'IGT': case 'ILE': case 'IGE': case 'EQ':
        if ((next === 'JTRUE' || next === 'JFALSE') && fuses) put(i, [FUSED[op][next === 'JTRUE' ? 0 : 1], b[1]], 1);
        continue;
      case 'SET': case 'SETR':
        if (next === (op === 'SET' ? 'GET' : 'GETR') && a[1] === b[1] && fuses) put(i, [op === 'SET' ? 'TEE' : 'TEER', a[1]], 1);
        continue;
      case 'UNIT': case 'BOOL': case 'BYTE': case 'INT': case 'GET': case 'STRING': case 'BYTES': case 'GETR': {
        // A pure push that is dropped at once, or dropped right after a jump, is no code at all.
        const drop = PURE[op];
        if (next === drop) {
          if (fuses) put(i, null, 1); else { put(i, ['JMP', i + 2], 0); target(i + 2); }
        } else if (next === 'JMP' && fuses && code[b[1]]?.[0] === drop) {
          put(i, null, 0);
          code[i + 1] = ['JMP', b[1] + 1];
          target(b[1] + 1);
        } else if (!fuses) continue;
        else if (op === 'INT') {
          if (next === 'IADD') put(i, ['IADDI', a[1]], 1);
          else if (next === 'ISUB' && a[1] !== I64_MIN) put(i, ['IADDI', -a[1]], 1);
        } else if (op === 'GET') {
          const c = code[i + 2];
          if (next === 'IADDI' && c?.[0] === 'SET' && c[1] === a[1] && free(i + 2)) put(i, ['INC', a[1], b[1]], 2);
        } else if (op === 'UNIT' && next === 'RET') put(i, ['RET_UNIT'], 1);
      }
    }
  }
  return changed ? compact(code, tables) : null;
}

export function optimize(code, cleanups = [], masked = []) {
  const tables = { cleanups, masked };
  for (let i = 0; i < 20; i++) {
    const next = round(code, tables);
    if (!next) break;
    code = next;
  }
  return { code, ...tables };
}
