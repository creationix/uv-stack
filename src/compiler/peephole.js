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
  for (let i = 0; i < code.length; i++) {
    const a = code[i], b = code[i + 1], c = code[i + 2];
    if (!a) continue;
    const hit = () => { changed = true; };

    if (a[0] === 'JMP' && a[1] === i + 1) { code[i] = null; hit(); continue; }
    // A conditional branch over a JMP is the opposite branch.
    if (INVERT[a[0]] && a[1] === i + 2 && b?.[0] === 'JMP' && free(i + 1)) { code[i] = [INVERT[a[0]], b[1]]; code[i + 1] = null; hit(); continue; }
    if (a[0] === 'NOT' && INVERT[b?.[0]] && (b[0] === 'JTRUE' || b[0] === 'JFALSE') && free(i + 1)) { code[i] = [INVERT[b[0]], b[1]]; code[i + 1] = null; hit(); continue; }
    if (PURE[a[0]] && b) {
      // A pure push that is dropped at once, or dropped right after a jump, is no code at all.
      if (b[0] === PURE[a[0]]) {
        if (free(i + 1)) { code[i] = code[i + 1] = null; } else { code[i] = ['JMP', i + 2]; target(i + 2); }
        hit(); continue;
      }
      if (b[0] === 'JMP' && free(i + 1) && code[b[1]]?.[0] === PURE[a[0]]) { code[i] = null; code[i + 1] = ['JMP', b[1] + 1]; target(b[1] + 1); hit(); continue; }
    }

    // ---- fused instructions
    if (!b || !free(i + 1)) continue;
    if ((a[0] === 'SET' && b[0] === 'GET' || a[0] === 'SETR' && b[0] === 'GETR') && a[1] === b[1]) {
      code[i] = [a[0] === 'SET' ? 'TEE' : 'TEER', a[1]]; code[i + 1] = null; hit();
    } else if (a[0] === 'INT' && b[0] === 'IADD') {
      code[i] = ['IADDI', a[1]]; code[i + 1] = null; hit();
    } else if (a[0] === 'INT' && b[0] === 'ISUB' && a[1] !== I64_MIN) {
      code[i] = ['IADDI', -a[1]]; code[i + 1] = null; hit();
    } else if (a[0] === 'GET' && b[0] === 'IADDI' && c?.[0] === 'SET' && c[1] === a[1] && free(i + 2)) {
      code[i] = ['INC', a[1], b[1]]; code[i + 1] = code[i + 2] = null; hit();
    } else if (FUSED[a[0]] && (b[0] === 'JTRUE' || b[0] === 'JFALSE')) {
      code[i] = [FUSED[a[0]][b[0] === 'JTRUE' ? 0 : 1], b[1]]; code[i + 1] = null; hit();
    } else if (a[0] === 'UNIT' && b[0] === 'RET') {
      code[i] = ['RET_UNIT']; code[i + 1] = null; hit();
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
