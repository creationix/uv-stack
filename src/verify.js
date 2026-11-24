// Module verifier and linker ("Verification and execution constraints").
// verify(mod) validates every declaration, links imports and events against
// the catalog, type-checks each body with a forward worklist, and returns the
// resolved view the VM executes from.
import * as T from './types.js';
import { TAG } from './module.js';
import { STD_TYPES, CATALOG, eventsFor, resolveImport, purityOf } from './std.js';

export class VerifyError extends Error {}
const bad = (msg) => { throw new VerifyError(msg); };

const IDENT = /^[A-Za-z_][A-Za-z0-9_]*$/;
const GEN_BY_TAG = {
  [TAG.OPTION]: T.Option, [TAG.RESULT]: T.Result, [TAG.LIST]: T.List, [TAG.MAP]: T.MapT,
  [TAG.SET]: T.SetT, [TAG.TASK]: T.Task, [TAG.SOURCE]: T.Source,
};
const DECODE_ERROR = STD_TYPES.get('core.DecodeError');
const ERROR = STD_TYPES.get('core.Error');

function resolveTypes(mod) {
  const n = mod.types.length;
  const tys = [...T.PRIMS, ...new Array(n).fill(null)];
  const visiting = new Set();
  const get = (id) => {
    if (!Number.isInteger(id) || id < 0 || id >= 6 + n) bad(`type ID ${id} is out of range`);
    if (tys[id]) return tys[id];
    if (visiting.has(id)) bad(`type ${id} is recursive`);
    visiting.add(id);
    const d = mod.types[id - 6];
    let ty;
    switch (d.tag) {
      case TAG.RECORD: {
        const names = new Set();
        for (const f of d.fields) {
          if (!IDENT.test(f.name) || f.name === '_') bad(`invalid field name "${f.name}" in ${d.key}`);
          if (names.has(f.name)) bad(`duplicate field ${f.name} in ${d.key}`);
          names.add(f.name);
        }
        ty = T.record(d.key, d.flags & 1, d.fields.map((f) => [f.name, get(f.type)]));
        break;
      }
      case TAG.ENUM: {
        if (d.cases.length === 0) bad(`enum ${d.key} has no cases`);
        const names = new Set(), tags = new Set();
        const cases = d.cases.map((c, i) => {
          if (!/^[A-Z][A-Za-z0-9_]*$/.test(c.name)) bad(`invalid case name "${c.name}" in ${d.key}`);
          if (names.has(c.name)) bad(`duplicate case ${c.name} in ${d.key}`);
          if (tags.has(c.wireTag)) bad(`duplicate wire tag ${c.wireTag} in ${d.key}`);
          if (!(d.flags & 1) && c.wireTag !== i) bad(`ordinary enum ${d.key} must use declaration ordinals as tags`);
          names.add(c.name); tags.add(c.wireTag);
          const p = get(c.payload);
          let fields;
          if (c.fieldCount === 0) { if (p !== T.Unit) bad(`${d.key}.${c.name}: an empty case needs a Unit payload`); fields = []; }
          else if (c.fieldCount === 1) fields = [p];
          else {
            if (p.k !== 'Tuple' || p.items.length !== c.fieldCount) bad(`${d.key}.${c.name}: payload must be a ${c.fieldCount}-tuple`);
            fields = p.items;
          }
          return [c.name, fields, c.wireTag];
        });
        ty = T.enumT(d.key, d.flags & 1, cases);
        break;
      }
      case TAG.NEWTYPE:
        if (d.base !== 4) bad(`refinement ${d.key} must be based on String`);
        ty = T.newtype(d.key, d.flags & 1, T.Str, d.validator);
        break;
      case TAG.OPAQUE: ty = T.opaque(d.key); break;
      case TAG.TUPLE:
        if (d.args.length < 2) bad('a tuple needs at least two fields');
        ty = T.Tuple(d.args.map(get));
        break;
      default: ty = GEN_BY_TAG[d.tag](...d.args.map(get));
    }
    visiting.delete(id);
    return (tys[id] = ty);
  };
  for (let id = 6; id < 6 + n; id++) get(id);

  const sigIds = new Map();
  tys.forEach((ty, id) => {
    if (sigIds.has(ty.sig)) bad(`type ${ty.sig} is declared more than once`);
    sigIds.set(ty.sig, id);
    if (id < 6) return;
    if (ty.key !== undefined) {
      const reserved = STD_TYPES.get(ty.key);
      if (reserved) { if (T.descr(reserved) !== T.descr(ty)) bad(`${ty.key} does not match its reserved descriptor`); }
      else if (/^(core|uv)\./.test(ty.key)) bad(`unknown reserved type ${ty.key}`);
      else if (ty.k === 'opaque') bad(`opaque host type ${ty.key} has no provider`);
    }
    if (ty.wire && !T.children(ty).every(T.isWire)) bad(`@wire type ${ty.sig} has a component without a wire schema`);
    if ((ty.k === 'Map' || ty.k === 'Set') && !T.isHashable(ty.a)) bad(`${ty.sig}: key type is not hashable`);
    if (ty.k === 'Source' && ty.a.k !== 'enum') bad(`${ty.sig}: event set must be an enum`);
    if (ty.k === 'newtype') {
      const f = mod.functions[ty.validator];
      if (!f || f.mode !== 2 || f.params.length !== 1 || f.params[0] !== 4 || f.result !== 1) {
        bad(`validator of ${ty.key} must be a pure (String) -> Bool function`);
      }
    }
  });
  return { tys, sigIds };
}

export function verify(mod, { catalog = CATALOG } = {}) {
  const { tys, sigIds } = resolveTypes(mod);
  const ty = (id) => {
    if (!Number.isInteger(id) || id < 0 || id >= tys.length) bad(`type ID ${id} is out of range`);
    return tys[id];
  };
  const declared = (t) => {
    const id = sigIds.get(t.sig);
    if (id === undefined) bad(`type ${t.sig} is used implicitly but not declared`);
    return tys[id];
  };

  // ---- imports and events
  const seenImports = new Set();
  const imports = mod.imports.map((m) => {
    if (m.kind === 1 && m.pure) bad(`UV import ${m.key} cannot be pure`);
    const params = m.params.map(ty), result = ty(m.result);
    const id = `${m.kind} ${m.key}(${params.map((p) => p.sig)})${result.sig}`;
    if (seenImports.has(id)) bad(`duplicate import ${m.key}`);
    seenImports.add(id);
    const found = resolveImport(catalog, m.kind, m.key, params, result);
    if (!found) bad(`no host operation matches ${m.kind ? 'UV' : 'NATIVE'} ${m.key}(${params.map((p) => p.sig).join(', ')}) -> ${result.sig}`);
    if (purityOf(found.entry, found.binds) !== m.pure) bad(`import ${m.key} declares the wrong purity`);
    return { ...m, params, result, entry: found.entry, binds: found.binds };
  });
  const seenEvents = new Set();
  const events = mod.events.map((e) => {
    const owner = ty(e.owner), payload = ty(e.payload);
    const std = eventsFor(owner).find((x) => x.key === e.key);
    if (!std) bad(`event ${e.key} is not produced by ${owner.sig}`);
    if (std.payload.sig !== payload.sig) bad(`event ${e.key} on ${owner.sig} carries ${std.payload.sig}, not ${payload.sig}`);
    const id = `${owner.sig} ${e.key}`;
    if (seenEvents.has(id)) bad(`duplicate event ${e.key} for ${owner.sig}`);
    seenEvents.add(id);
    return { key: e.key, owner, payload };
  });

  // ---- functions
  const fns = mod.functions.map((f) => {
    if (f.name === '') bad('function names must be nonempty');
    return { ...f, params: f.params.map(ty), result: ty(f.result), locals: f.locals.map(ty) };
  });
  const entry = fns[mod.entry];
  if (!entry || entry.mode !== 1 || entry.params.length || entry.result !== T.Unit) bad('entry must be a task with signature () -> Unit');
  fns.forEach((f, i) => {
    if (f.mode === 2 && [...f.params, f.result, ...f.locals].some(T.hasRef)) bad(`pure function ${f.name} uses a reference type`);
    verifyBody(f, i);
  });
  // Pure functions must form an acyclic call graph.
  const state = new Map();
  const walk = (i) => {
    if (state.get(i) === 2) return;
    if (state.get(i) === 1) bad(`pure function ${fns[i].name} is recursive`);
    state.set(i, 1);
    for (const ins of fns[i].code) if (ins[0] === 'CALL') walk(ins[1]);
    state.set(i, 2);
  };
  fns.forEach((f, i) => { if (f.mode === 2) walk(i); });

  return { tys, imports, events, functions: fns, entry: mod.entry };

  // ---- body verification
  function verifyBody(fn, index) {
    const code = fn.code, n = code.length;
    const where = (pc) => `${fn.name}@${pc} ${code[pc]?.[0] ?? ''}`;
    const localTys = [...fn.params, ...fn.locals];
    const states = new Array(n);
    const work = [];
    let pc = 0, maxStack = 0;
    const err = (msg) => bad(`${where(pc)}: ${msg}`);
    const flow = (target, stack, init) => {
      if (!Number.isInteger(target) || target >= n) err(target === n ? 'control reaches the end of the body' : `branch target ${target} is outside the body`);
      const s = states[target];
      if (!s) { states[target] = { stack, init }; work.push(target); maxStack = Math.max(maxStack, stack.length); return; }
      if (s.stack.length !== stack.length || s.stack.some((t, i) => t.sig !== stack[i].sig)) {
        err(`stack [${stack.map((t) => t.sig)}] disagrees with [${s.stack.map((t) => t.sig)}] at join ${target}`);
      }
      const merged = s.init & init;
      if (merged !== s.init) { s.init = merged; work.push(target); }
    };
    const pure = fn.mode === 2, task = fn.mode === 1;
    const callee = (i) => fns[i] ?? err(`function index ${i} is out of range`);
    const importAt = (i, kind) => {
      const m = imports[i] ?? err(`import index ${i} is out of range`);
      if (kind !== undefined && m.kind !== kind) err(`import ${m.key} has the wrong kind`);
      if (pure && !m.pure) err(`pure function uses impure import ${m.key}`);
      return m;
    };

    flow(0, [], (1n << BigInt(fn.params.length)) - 1n);
    while (work.length) {
      pc = work.pop();
      const st = states[pc].stack.slice();
      let init = states[pc].init;
      const ins = code[pc], op = ins[0];
      const pop = (want) => {
        if (st.length === 0) err('stack underflow');
        const t = st.pop();
        if (want && t.sig !== want.sig) err(`expected ${want.sig} on the stack, found ${t.sig}`);
        return t;
      };
      const popArgs = (params) => { for (let i = params.length - 1; i >= 0; i--) pop(params[i]); };
      const next = () => flow(pc + 1, st, init);
      const noPure = () => { if (pure) err('not allowed in a pure function'); };
      const taskOnly = () => { if (!task) err('only a task may suspend, spawn or cancel'); };
      const sum = (id) => { const t = ty(id); return T.casesOf(t) ? t : err(`${t.sig} is not a sum type`); };
      const wire = (id) => { noPure(); const t = ty(id); return T.isWire(t) ? t : err(`${t.sig} has no wire schema`); };
      const refinement = (id) => { const t = ty(id); return t.k === 'newtype' ? t : err(`${t.sig} is not a refinement`); };

      switch (op) {
        case 'UNIT': st.push(T.Unit); next(); break;
        case 'BOOL': st.push(T.Bool); next(); break;
        case 'BYTE': st.push(T.Byte); next(); break;
        case 'INT': st.push(T.Int); next(); break;
        case 'STRING': st.push(T.Str); next(); break;
        case 'BYTES': st.push(T.Bytes); next(); break;
        case 'GET': {
          const t = localTys[ins[1]] ?? err(`local ${ins[1]} is out of range`);
          if (!((init >> BigInt(ins[1])) & 1n)) err(`local ${ins[1]} may be uninitialized`);
          st.push(t); next(); break;
        }
        case 'SET': {
          pop(localTys[ins[1]] ?? err(`local ${ins[1]} is out of range`));
          init |= 1n << BigInt(ins[1]); next(); break;
        }
        case 'DROP': pop(); next(); break;
        case 'DUP': { const t = pop(); st.push(t, t); next(); break; }
        case 'SWAP': { const b = pop(), a = pop(); st.push(b, a); next(); break; }
        case 'IADD': case 'ISUB': case 'IMUL': case 'IDIV': case 'IREM': pop(T.Int); pop(T.Int); st.push(T.Int); next(); break;
        case 'ILT': pop(T.Int); pop(T.Int); st.push(T.Bool); next(); break;
        case 'EQ': {
          const t = ty(ins[1]);
          if (ins[1] > 5 && t.k !== 'newtype') err(`EQ is not defined for ${t.sig}`);
          pop(t); pop(t); st.push(T.Bool); next(); break;
        }
        case 'NOT': pop(T.Bool); st.push(T.Bool); next(); break;
        case 'JMP': flow(ins[1], st, init); break;
        case 'JTRUE': case 'JFALSE': pop(T.Bool); flow(ins[1], st, init); next(); break;
        case 'RECORD': {
          const t = ty(ins[1]);
          if (t.k !== 'record' && t.k !== 'Tuple') err(`${t.sig} is not a record or tuple`);
          popArgs(T.children(t)); st.push(t); next(); break;
        }
        case 'FIELD': {
          const t = ty(ins[1]);
          if (t.k !== 'record' && t.k !== 'Tuple') err(`${t.sig} is not a record or tuple`);
          const f = T.children(t)[ins[2]] ?? err(`field ordinal ${ins[2]} is out of range`);
          pop(t); st.push(f); next(); break;
        }
        case 'CASE': {
          const t = sum(ins[1]);
          const c = T.casesOf(t)[ins[2]] ?? err(`case ordinal ${ins[2]} is out of range`);
          pop(c.payload); st.push(t); next(); break;
        }
        case 'SWITCH': {
          const t = sum(ins[1]), cases = T.casesOf(t);
          if (ins[2].length !== cases.length) err('SWITCH needs exactly one target per case');
          pop(t);
          cases.forEach((c, i) => flow(ins[2][i], [...st, c.payload], init));
          break;
        }
        case 'REFINE': { noPure(); const t = refinement(ins[1]); pop(T.Str); st.push(declared(T.Option(t))); next(); break; }
        case 'BASE': pop(refinement(ins[1])); st.push(T.Str); next(); break;
        case 'ENCODE': case 'ENCODE_JSON': pop(wire(ins[1])); st.push(T.Bytes); next(); break;
        case 'DECODE': case 'DECODE_JSON': {
          const t = wire(ins[1]);
          pop(T.Bytes); st.push(declared(T.Result(t, DECODE_ERROR))); next(); break;
        }
        case 'CALL': {
          const f = callee(ins[1]);
          if (f.mode === 1 && !task) err('only a task may call a task');
          if (pure && f.mode !== 2) err('a pure function may call only pure functions');
          popArgs(f.params); st.push(f.result); next(); break;
        }
        case 'SPAWN': {
          taskOnly();
          const f = callee(ins[1]);
          if (f.mode !== 1) err('SPAWN target must be a task');
          popArgs(f.params); st.push(declared(T.Task(f.result))); next(); break;
        }
        case 'RET':
          if (st.length !== 1 || st[0].sig !== fn.result.sig) err(`RET needs exactly [${fn.result.sig}] on the stack, found [${st.map((t) => t.sig)}]`);
          break;
        case 'FAIL': noPure(); pop(T.Str); break;
        case 'DEFER': {
          noPure();
          let target;
          if (ins[1] === 0) { target = callee(ins[2]); if (target.mode === 1) err('a deferred function cannot be a task'); }
          else if (ins[1] === 1) target = importAt(ins[2]);
          else err('invalid DEFER kind');
          if (target.result !== T.Unit) err('a deferred target must return Unit');
          popArgs(target.params); next(); break;
        }
        case 'CANCEL': {
          taskOnly();
          if (pop().k !== 'Task') err('CANCEL needs a Task');
          st.push(T.Unit); next(); break;
        }
        case 'UV': case 'NATIVE': {
          const m = importAt(ins[1], op === 'UV' ? 1 : 0);
          popArgs(m.params); st.push(m.result); next(); break;
        }
        case 'WAIT_EVENT': {
          taskOnly();
          const count = ins[1], arms = ins[2];
          if (count === 0 || arms.length === 0) err('WAIT_EVENT needs at least one source and one arm');
          if (st.length < count) err('stack underflow');
          const sources = st.splice(st.length - count);
          const used = new Set(), pairs = new Set();
          for (const [slot, ev, target] of arms) {
            if (slot >= count) err(`slot ${slot} is out of range`);
            const e = events[ev] ?? err(`event index ${ev} is out of range`);
            if (e.owner.sig !== sources[slot].sig) err(`event ${e.key} belongs to ${e.owner.sig}, not ${sources[slot].sig}`);
            if (pairs.has(`${slot}:${ev}`)) err('duplicate (slot, event) arm');
            pairs.add(`${slot}:${ev}`); used.add(slot);
            flow(target, [...st, e.payload], init);
          }
          if (used.size !== count) err('every slot needs at least one arm');
          break;
        }
        default: err('unknown instruction');
      }
    }
    for (pc = 0; pc < n; pc++) if (!states[pc]) err('unreachable instruction');
    fn.maxStack = maxStack + 1;
    void index;
  }
}

export { ERROR };
