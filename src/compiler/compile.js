// Source compiler: type checking and lowering to a UVSB module.
import * as T from '../types.js';
import { TAG, toHex } from '../module.js';
import { CATALOG, SOURCE_NAMES, STD_TYPES, eventsFor, paramsOf, purityOf } from '../std.js';
import { parse } from './parser.js';
import { CompileError } from './lexer.js';
import { optimize } from './peephole.js';
import { shareSlots } from './liveness.js';

const { Unit, Bool, Byte, Int, Str, Bytes, Never } = T;
const INT_MIN = -(2n ** 63n), INT_MAX = 2n ** 63n - 1n;
const DECODE_ERROR = STD_TYPES.get('core.DecodeError');
// Looked up by names from a source: with no prototype, `toString` is not in one.
const PRIM_NAMES = { __proto__: null, Unit, Bool, Byte, Int, String: Str, Bytes };
const NAMESPACES = { __proto__: null, tcp: 'tcp', udp: 'udp', timer: 'timer', endpoint: 'endpoint', fs: 'fs', process: 'process', stream: 'stream', handle: 'handle', source: 'source', byte: 'core.byte' };
const BUILTIN_FNS = { __proto__: null, print: 'core.print', log: 'core.log', args: 'core.args', exit: 'core.exit', eprint: 'core.eprint', program_name: 'core.program_name' };
const HANDLE_FAMILY = { 'uv.TcpStream': 'stream', 'uv.ReadStream': 'stream', 'uv.WriteStream': 'stream', 'uv.UdpSocket': 'udp', 'uv.Timer': 'timer', 'uv.Child': 'process', 'uv.File': 'fs', 'uv.Signal': 'signal' };
/** Imports whose handle is a view of one that already has an owner. */
const BORROWS = new Set(['io.stdin', 'io.stdout', 'io.stderr', 'fs.reader', 'fs.writer']);
const VALUE_METHODS = { String: 'core.string', Bytes: 'core.bytes', Byte: 'core.byte', Int: 'core.int', List: 'core.list', Array: 'core.array', Map: 'core.map', Set: 'core.set' };
const TAG_OF = { Option: TAG.OPTION, Result: TAG.RESULT, List: TAG.LIST, Array: TAG.ARRAY, Map: TAG.MAP, Set: TAG.SET, Task: TAG.TASK, Source: TAG.SOURCE };
const PURE_PUSH = new Set(['UNIT', 'BOOL', 'BYTE', 'INT', 'STRING', 'BYTES', 'GET', 'DUP', 'GETR', 'DUPR']);
/** Scalars, plain enums among them, live on the scalar stack; every other value is a reference. */
const isRef = (ty) => !(ty === Unit || ty === Bool || ty === Byte || ty === Int || T.isPlain(ty));
// Instructions with a reference-stack twin. The emitter picks the twin from
// the type on top of the stack, or from the type the instruction pushes.
const TWIN_BY_TOP = new Set(['SET', 'DROP', 'DUP', 'RET', 'PUT']);
const TWIN_BY_PUSH = new Set(['GET', 'FIELD', 'LIST_AT']);
/** Instructions that always push the same type. */
const PUSHES = {
  UNIT: Unit, BOOL: Bool, BYTE: Byte, INT: Int, STRING: Str, BYTES: Bytes,
  IADD: Int, ISUB: Int, IMUL: Int, IDIV: Int, IREM: Int, NOT: Bool, LIST_LEN: Int, CANCEL: Unit,
  ILT: Bool, IGT: Bool, ILE: Bool, IGE: Bool, BLT: Bool, BGT: Bool, BLE: Bool, BGE: Bool,
  EQ: Bool, EQ_BYTES: Bool, IS: Bool, ENCODE: Bytes, ENCODE_JSON: Bytes, BASE: Str,
};
const PUSHES_NOTHING = new Set(['SET', 'DROP', 'PUT', 'RET', 'FAIL', 'RESUME']);
const isUpper = (s) => s >= 'A' && s < '[';
/** The equality opcode for a type, or null when it needs the structural core.equal. */
const eqOp = (ty) => (ty === Str || ty === Bytes || ty.k === 'newtype' ? 'EQ_BYTES' : isRef(ty) || ty === Unit ? null : 'EQ');
const ORDER = { '<': 'LT', '>': 'GT', '<=': 'LE', '>=': 'GE' };
const fail = (msg, node) => { throw new CompileError(msg, node?.pos ?? node); };

/**
 * Compile one source unit into an in-memory module. `prefix` qualifies nominal
 * keys. `catalog` may add extension operations; a key `ns.name` is callable
 * from source as `ns.name(args)`.
 */
export function compile(source, { prefix = 'app', catalog = CATALOG } = {}) {
  return new Compiler(parse(source), prefix, catalog).run();
}

// --------------------------------------------------------- module builder

class Builder {
  constructor() {
    this.mod = { types: [], imports: [], functions: [], entry: 0 };
    this.ids = new Map(T.PRIMS.map((p, i) => [p, i]));
    this.importIds = new Map();
    this.fnIndex = new Map();
  }
  tid(ty) {
    const known = this.ids.get(ty);
    if (known !== undefined) return known;
    // A type that contains itself takes its ID first, so that its fields can
    // name it. Any other follows the types it uses.
    const take = () => { const id = 6 + this.mod.types.length; this.mod.types.push(null); this.ids.set(ty, id); return id; };
    const early = ty.recursive ? take() : undefined;
    let def;
    switch (ty.k) {
      case 'record': def = { tag: TAG.RECORD, key: ty.key, flags: +ty.wire, fields: ty.fields.map(([name, t]) => ({ name, type: this.tid(t) })) }; break;
      case 'object': def = { tag: TAG.OBJECT, key: ty.key, fields: ty.fields.map(([name, t, mut]) => ({ name, type: this.tid(t), mut })) }; break;
      case 'enum': def = {
        tag: TAG.ENUM, key: ty.key, flags: +ty.wire,
        cases: ty.cases.map((c) => ({ name: c.name, wireTag: c.tag, fields: c.fields.map((f) => this.tid(f)) })),
      }; break;
      case 'newtype': def = { tag: TAG.NEWTYPE, key: ty.key, flags: +ty.wire, base: this.tid(ty.base), validator: this.fnIndex.get(ty.validator) }; break;
      case 'opaque': def = { tag: TAG.OPAQUE, key: ty.key }; break;
      case 'Tuple': def = { tag: TAG.TUPLE, args: ty.items.map((t) => this.tid(t)) }; break;
      default: def = { tag: TAG_OF[ty.k], args: T.children(ty).map((t) => this.tid(t)) };
    }
    // Numbering what this type holds can come back round to it, when it holds a type
    // that contains itself and was reached first: then it already has its ID.
    const id = early ?? this.ids.get(ty) ?? take();
    this.mod.types[id - 6] = def;
    return id;
  }
  importId(entry, params, result, binds) {
    // An instantiation is named by the IDs of its types, taken in the order its entry lists them.
    const types = { params: params.map((p) => this.tid(p)), result: this.tid(result) };
    const id = `${entry.kind} ${entry.key}(${types.params})${types.result}`;
    let i = this.importIds.get(id);
    if (i === undefined) {
      i = this.mod.imports.length;
      this.mod.imports.push({ kind: entry.kind, key: entry.key, ...types, pure: purityOf(entry, binds) });
      this.importIds.set(id, i);
    }
    return i;
  }
}

// ------------------------------------------------------------ compilation

export class Compiler {
  constructor(decls, prefix, catalog) {
    this.decls = decls;
    this.prefix = prefix;
    this.catalog = new Map(); // the entries of each key, which may be overloaded
    for (const entry of catalog) { const same = this.catalog.get(entry.key); if (same) same.push(entry); else this.catalog.set(entry.key, [entry]); }
    this.b = new Builder();
    this.typeDecls = new Map();
    this.userTypes = new Map();
    // Until every declared type is resolved it is not known which contain
    // themselves, so the checks that depend on it wait here.
    this.later = [];
    this.routines = new Map();
  }

  run() {
    this.declare();
    const main = this.routines.get('main');
    for (const r of this.routines.values()) this.b.mod.functions[r.index] = new FnGen(this, r).generate();
    for (const ty of this.userTypes.values()) this.b.tid(ty); // validate declarations even when unused
    this.b.mod.entry = main.index;
    return this.b.mod;
  }

  /** Resolve and check every declaration, up to the routines' bodies. */
  declare() {
    for (const d of this.decls) {
      const space = d.k === 'routine' ? this.routines : this.typeDecls;
      if (space.has(d.name)) fail(`${d.name} is declared more than once`, d);
      if (d.k !== 'routine' && (PRIM_NAMES[d.name] || T.GENERICS[d.name] || SOURCE_NAMES.has(d.name))) fail(`${d.name} is a built-in type name`, d);
      if (d.k === 'routine') this.routines.set(d.name, { decl: d, index: this.routines.size, task: d.task, mode: d.task ? 1 : 0 });
      else this.typeDecls.set(d.name, d);
    }
    for (const [name, r] of this.routines) this.b.fnIndex.set(name, r.index);
    for (const r of this.routines.values()) {
      r.params = r.decl.params.map((p) => this.type(p.type));
      // `-> Never` marks a routine that cannot complete (it exits, traps or
      // loops forever). In bytecode it returns Unit; its callers treat the
      // call as an unconditional transfer.
      r.never = r.decl.ret.k !== 'pair' && r.decl.ret.name === 'Never' && !r.decl.ret.args.length;
      r.ret = r.never ? Unit : this.type(r.decl.ret);
    }
    for (const name of this.typeDecls.keys()) this.userType(name);
    this.settle();
    this.markPure();

    const main = this.routines.get('main');
    if (!main || !main.task || main.params.length || main.ret !== Unit) fail('a module must define exactly one `task main() -> Unit`');
  }

  /** Functions reachable from a newtype predicate are compiled in pure mode. */
  markPure() {
    const calls = (node, out) => {
      if (!node || typeof node !== 'object' || ArrayBuffer.isView(node)) return out;
      if (Array.isArray(node)) { for (const x of node) calls(x, out); return out; }
      if (node.k === 'call' && node.callee.k === 'name' && this.routines.has(node.callee.name)) out.add(node.callee.name);
      for (const [k, v] of Object.entries(node)) if (k !== 'pos') calls(v, out);
      return out;
    };
    const visit = (name, trail) => {
      const r = this.routines.get(name);
      if (trail.includes(name)) fail(`validator function ${name} is recursive`, r.decl);
      if (r.mode === 2) return; // visited already, with everything it calls
      if (r.task) fail(`validator code cannot use task ${name}`, r.decl);
      r.mode = 2;
      for (const callee of calls(r.decl.body, new Set())) visit(callee, [...trail, name]);
    };
    for (const ty of this.userTypes.values()) if (ty.k === 'newtype') visit(ty.validator, []);
  }

  /** Once every declared type is resolved: find those that contain themselves, then check what waited for that. */
  settle() {
    for (const ty of this.userTypes.values()) {
      const seen = new Set();
      const reaches = (t) => T.children(t).some((c) => c === ty || (!seen.has(c) && (seen.add(c), reaches(c))));
      ty.recursive = reaches(ty);
    }
    for (const ty of this.userTypes.values()) ty.open = false;
    const later = this.later;
    this.later = null;
    for (const check of later) check();
    this.checkBuildable();
  }
  /** Run a check now, or once it is known which types contain themselves. */
  whenSettled(check) { if (this.later) this.later.push(check); else check(); }

  /**
   * A record, object or enum must have a value that can be built: every value of
   * `record Node { next: Node }` would need another one first.
   */
  checkBuildable() {
    const own = new Set(this.userTypes.values()), ok = new Set();
    const has = (ty) => {
      switch (ty.k) {
        case 'record': case 'object': case 'enum': return !own.has(ty) || ok.has(ty);
        case 'Tuple': return ty.items.every(has);
        case 'Result': return has(ty.a) || has(ty.b);
        default: return true; // an Option can be None, and a list or a collection empty
      }
    };
    const built = (ty) => (ty.fields ? ty.fields.every((f) => has(f[1])) : ty.k !== 'enum' || ty.cases.some((c) => c.fields.every(has)));
    for (let grew = true; grew;) {
      grew = false;
      for (const ty of own) if (!ok.has(ty) && built(ty)) { ok.add(ty); grew = true; }
    }
    const stuck = [...this.userTypes].filter(([, ty]) => !ok.has(ty));
    const [name] = stuck.find(([, ty]) => ty.recursive) ?? stuck[0] ?? [];
    if (name) fail(`type ${name} can never be built: every ${name} needs another one first. Put the recursion in an Option, a List or a case of its own`, this.typeDecls.get(name));
  }

  userType(name) {
    const done = this.userTypes.get(name);
    if (done) return done;
    const d = this.typeDecls.get(name);
    const inner = (t) => this.type(t);
    const key = `${this.prefix}.${name}`;
    // A record or enum is registered before its fields are resolved, so that
    // they can refer to it. It is `open` until `settle`.
    const begin = (ty) => { ty.open = !!this.later; this.userTypes.set(name, ty); return ty; };
    let ty;
    if (d.k === 'record' || d.k === 'object') {
      const seen = new Set();
      for (const f of d.fields) { if (seen.has(f.name)) fail(`duplicate field ${f.name}`, f); seen.add(f.name); }
      ty = begin(d.k === 'record' ? T.record(key, d.wire, []) : T.object(key, []));
      ty.fields = d.fields.map((f) => [f.name, inner(f.type), f.mut]);
    } else if (d.k === 'enum') {
      if (d.variants.length === 0) fail(`enum ${name} needs at least one case`, d);
      const seen = new Set(), tags = new Set();
      ty = begin(T.enumT(key, d.wire, []));
      ty.cases = T.enumT(key, d.wire, d.variants.map((v) => {
        if (!isUpper(v.name)) fail('case names begin with an uppercase letter', v);
        if (seen.has(v.name)) fail(`duplicate case ${v.name}`, v);
        seen.add(v.name);
        if (d.wire) {
          if (v.tag === null) fail(`@wire enum case ${v.name} needs an explicit tag`, v);
          if (v.tag > 0xffffffffn) fail('wire tags are limited to 0..4294967295', v);
          if (tags.has(v.tag)) fail(`duplicate wire tag ${v.tag}`, v);
          tags.add(v.tag);
        } else if (v.tag !== null) fail('numeric tags are only allowed on @wire enums', v);
        return [v.name, v.fields.map(inner), v.tag === null ? undefined : Number(v.tag)];
      })).cases;
    } else {
      if (d.base.k === 'pair' || d.base.name !== 'String' || d.base.args.length) fail('a newtype base must be String', d);
      // A routine above the predicate may take this newtype, and then the predicate's own
      // signature is not resolved yet: check it once every signature is.
      this.whenSettled(() => {
        const pred = this.routines.get(d.pred);
        if (!pred || pred.task || pred.params.length !== 1 || pred.params[0] !== Str || pred.ret !== Bool) {
          fail(`newtype predicate ${d.pred} must be a fn(String) -> Bool`, d);
        }
      });
      ty = T.newtype(key, d.wire, Str, d.pred);
    }
    this.whenSettled(() => {
      if (d.wire && !T.children(ty).every(T.isWire)) fail(`@wire type ${name} has a component without a wire schema`, d);
    });
    this.userTypes.set(name, ty);
    return ty;
  }

  /** Resolve a type AST. */
  type(t) {
    if (t.k === 'pair') return T.Tuple([this.type(t.a), this.type(t.b)]);
    const arity = T.GENERIC_ARITY[t.name];
    if (arity !== undefined) {
      if (t.args.length !== arity) fail(`${t.name} takes ${arity} type argument(s)`, t);
      const args = t.args.map((a) => this.type(a));
      if (t.name === 'Map' || t.name === 'Set') this.whenSettled(() => { if (!T.isHashable(args[0])) fail(`${T.show(args[0])} cannot be a ${t.name} key${keyReason(args[0])}`, t); });
      if (t.name === 'Source' && args[0].k !== 'enum') fail('Source<E> needs an event-set enum', t);
      return T.GENERICS[t.name](...args);
    }
    if (t.args.length) fail(`${t.name} takes no type arguments`, t);
    const ty = PRIM_NAMES[t.name] ?? SOURCE_NAMES.get(t.name) ?? (this.typeDecls.has(t.name) ? this.userType(t.name) : null);
    return ty ?? fail(`unknown type ${t.name}`, t);
  }
  /** A type named by an expression such as `Command` or `Map<K,V>`; null if not a type. */
  typeOfName(node) {
    if (node.k !== 'name' || !isUpper(node.name)) return null;
    const known = PRIM_NAMES[node.name] || T.GENERICS[node.name] || SOURCE_NAMES.has(node.name) || this.typeDecls.has(node.name);
    return known ? this.type({ k: 'named', name: node.name, args: node.targs ?? [], pos: node.pos }) : null;
  }
  /** Every sum type that declares a case with this name. */
  enumsWithCase(name) {
    if (!this.caseOwners) {
      this.caseOwners = new Map();
      for (const ty of [...[...this.typeDecls.keys()].map((n) => this.userType(n)), ...SOURCE_NAMES.values()]) {
        if (ty.k !== 'enum') continue;
        for (const c of ty.cases) { const owners = this.caseOwners.get(c.name); if (owners) owners.push(ty); else this.caseOwners.set(c.name, [ty]); }
      }
    }
    return this.caseOwners.get(name) ?? [];
  }
}

/** Why a type is no key, when the reason is a type that contains itself. */
function keyReason(ty, seen = new Set()) {
  if (seen.has(ty)) return '';
  seen.add(ty);
  if (ty.recursive) return `: ${T.show(ty)} contains itself`;
  return T.children(ty).map((t) => keyReason(t, seen)).find(Boolean) ?? '';
}

// --------------------------------------------------- pattern exhaustiveness

const WILD = { w: true };
const sameLiteral = (a, b) => (a.lit === 'bytes' ? toHex(a.v) === toHex(b.v) : a.v === b.v);
function ctorsOf(ty) {
  const cases = T.casesOf(ty);
  if (cases) return cases.map((c, i) => ({ id: i, tys: c.fields }));
  if (ty === Bool) return [{ id: 'true', tys: [] }, { id: 'false', tys: [] }];
  if (ty === Unit) return [{ id: '()', tys: [] }];
  if (ty.k === 'Tuple') return [{ id: 'tuple', tys: ty.items }];
  return null;
}
/** Is pattern vector `q` matched by some value that no row of `rows` matches? */
function useful(rows, q, tys) {
  if (tys.length === 0) return rows.length === 0;
  const [t, ...rest] = tys, p = q[0];
  const special = (id, argTys) => useful(
    rows.flatMap((r) => (r[0].w ? [[...argTys.map(() => WILD), ...r.slice(1)]] : r[0].id === id ? [[...r[0].args, ...r.slice(1)]] : [])),
    [...(p.w ? argTys.map(() => WILD) : p.args), ...q.slice(1)], [...argTys, ...rest]);
  const all = ctorsOf(t);
  if (!p.w) return special(p.id, all ? all.find((c) => c.id === p.id).tys : []);
  const present = new Set(rows.filter((r) => !r[0].w).map((r) => r[0].id));
  if (all && all.every((c) => present.has(c.id))) return all.some((c) => special(c.id, c.tys));
  return useful(rows.filter((r) => r[0].w).map((r) => r.slice(1)), q.slice(1), rest);
}

// ------------------------------------------------------ function generator

export class FnGen {
  constructor(c, routine) {
    this.c = c;
    this.b = c.b;
    this.r = routine;
    this.code = [];
    this.st = [];        // types on the operand stacks, as one logical stack (the top is last)
    this.unitDrops = new WeakSet(); // DROP instructions whose operand is a Unit
    this.dead = false;   // true after an unconditional transfer until a referenced label
    this.locals = [];    // types of all slots (parameters first)
    this.scopes = [new Map()];
    this.loops = [];
    // One cleanup scope per name scope: the defers registered in it, innermost
    // last. Each defer has the landing-pad label that runs it and those before it.
    this.cscopes = [{ defers: [] }];
    this.override = undefined; // the handler for instructions emitted now, when not the scopes'
    this.masking = false;      // instructions emitted now run deferred calls inline
  }

  generate() {
    const { code, cleanups, masked, types, params, ...fn } = this.lower();
    const opt = optimize(code, cleanups, masked);
    const shared = shareSlots(opt.code, opt.cleanups, types, params);
    return { ...fn, params: types.slice(0, params), locals: shared.types.slice(params), code: shared.code, cleanups: opt.cleanups, masked: opt.masked };
  }

  /** The function as generated, before any optimising pass: `types` are those of all its slots, parameters first. */
  lower() {
    const { decl, params, ret, mode } = this.r;
    decl.params.forEach((p, i) => this.declare(p.name, params[i], false, p));
    const t = this.expr(decl.body, this.r.never ? undefined : ret);
    if (this.r.never && t !== Never) fail(`${decl.name} is declared -> Never but its body can complete`, decl.body);
    if (t !== Never) { this.must(t, ret, decl.body, 'function body'); this.ret(); }
    for (const ins of this.code) {
      const at = (L) => L.pos;
      if (ins[0] === 'JMP' || ins[0] === 'JTRUE' || ins[0] === 'JFALSE') ins[1] = at(ins[1]);
      else if (ins[0] === 'SWITCH' || ins[0] === 'AWAIT') ins[2] = ins[2].map(at);
      else if (ins[0] === 'SELECT') { ins[2] = at(ins[2]); for (const arm of ins[3]) arm[1] = at(arm[1]); }
      else if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) arm[2] = at(arm[2]);
    }
    const types = this.locals.map((ty) => this.b.tid(ty));
    const [cleanups, masked] = this.tables();
    return { name: decl.name, mode, params: params.length, result: this.b.tid(ret), types, code: this.code, cleanups, masked };
  }

  /** Cleanup ranges and masked ranges, from the handler each instruction was emitted under. */
  tables() {
    const cleanups = [], masked = [];
    this.code.forEach((ins, pc) => {
      const h = ins.h ? ins.h.pos : -1;
      const last = cleanups[cleanups.length - 1];
      if (h >= 0) { if (last && last[1] === pc && last[2] === h) last[1]++; else cleanups.push([pc, pc + 1, h]); }
      const m = masked[masked.length - 1];
      if (ins.m) { if (m && m[1] === pc) m[1]++; else masked.push([pc, pc + 1]); }
    });
    return [cleanups, masked];
  }

  // ---- emission

  /**
   * Emit an instruction that changes the stack height by `delta`. `push` is
   * the type it pushes, needed when the instruction does not fix it. The
   * compiler works with one logical stack; each value physically lives on the
   * scalar or the reference stack, so SET, DROP, GET and friends are emitted
   * as their reference twins (SETR, ...) when the value is a reference.
   */
  op(ins, delta, push = PUSHES[ins[0]]) {
    if (this.dead) return;
    const name = ins[0], top = this.st[this.st.length - 1];
    if (name === 'DUP') push = top;
    if (!push && !PUSHES_NOTHING.has(name)) throw new Error(`internal: ${name} needs a result type`);
    if ((TWIN_BY_TOP.has(name) && isRef(top)) || (TWIN_BY_PUSH.has(name) && isRef(push))) ins[0] = name + 'R';
    this.st.length -= (push ? 1 : 0) - delta;
    if (push) this.st.push(push);
    // Peephole: a value pushed without side effects and dropped at once is no code at all
    // (statement blocks produce `UNIT; DROP` constantly). Not across a label on the DROP.
    const prev = this.code[this.code.length - 1];
    // Instructions that unwind differently are never merged: a handler change is like a label.
    const joined = this.labelAt === this.code.length || (prev && (prev.h !== this.handler() || !!prev.m !== this.masking));
    if ((ins[0] === 'DROP' || ins[0] === 'DROPR') && prev && PURE_PUSH.has(prev[0]) && !joined) this.code.pop();
    // Dropping a Unit and pushing a Unit is no code either (`f(); g()` as the value of a Unit block).
    else if (name === 'UNIT' && prev && this.unitDrops.has(prev) && !joined) this.code.pop();
    else {
      if (name === 'DROP' && top === Unit) this.unitDrops.add(ins);
      this.emit(ins);
    }
  }
  /** Append an instruction, tagged with where a trap in it unwinds to. */
  emit(ins) {
    ins.h = this.handler();
    ins.m = this.masking;
    this.code.push(ins);
  }
  label(back = false) { return { refs: 0, pos: -1, st: null, back }; }
  /** Record a jump to `L`, which is entered with the stack `st`. */
  ref(L, st = this.st) { L.refs++; if (L.st === null) L.st = [...st]; return L; }
  jmp(L) { if (!this.dead) { this.emit(['JMP', this.ref(L)]); this.dead = true; } }
  jfalse(L) { if (!this.dead) { this.st.pop(); this.emit(['JFALSE', this.ref(L)]); } }
  place(L) {
    // Peephole: a jump to the very next instruction is no code at all. It stays where
    // another label is placed right after it, which would then be one instruction off.
    const last = this.code[this.code.length - 1];
    if (last && last[0] === 'JMP' && last[1] === L && this.labelAt !== this.code.length) {
      this.code.pop();
      L.refs--;
      this.dead = false;
      this.st = [...L.st];
    }
    if (L.refs > 0) { this.dead = false; this.st = [...L.st]; } else if (!this.dead) L.st = [...this.st];
    L.pos = this.code.length;
    // A label nothing jumps to yet is a jump target only if it is a loop head.
    if (L.refs > 0 || L.back) this.labelAt = L.pos;
  }
  drop(t) { if (t !== Never) this.op(['DROP'], -1); }
  /**
   * A task may suspend only with empty operand stacks. Move every operand
   * below the top `keep` into temporaries and return them for `unspill`.
   * Statements suspend with nothing on the stack, so this is usually no code.
   */
  spill(keep) {
    if (this.dead || this.st.length === keep) return [];
    const all = this.st.map((ty) => ({ ty, tmp: this.temp(ty) }));
    for (let i = all.length - 1; i >= 0; i--) this.op(['SET', all[i].tmp], -1);
    for (const v of all.slice(all.length - keep)) this.op(['GET', v.tmp], 1, v.ty);
    return all.slice(0, all.length - keep);
  }
  /** Push spilled operands back, beneath a result of type `result` if there is one. */
  unspill(saved, result) {
    if (this.dead || saved.length === 0) return;
    const tmp = result ? this.temp(result) : -1;
    if (result) this.op(['SET', tmp], -1);
    for (const v of saved) this.op(['GET', v.tmp], 1, v.ty);
    if (result) this.op(['GET', tmp], 1, result);
  }
  /** Return the value on top of the stack, discarding temporaries beneath it. */
  ret() {
    if (this.dead) return;
    if (this.st.length > 1) {
      const tmp = this.temp(this.r.ret);
      this.op(['SET', tmp], -1);
      while (this.st.length > 0) this.op(['DROP'], -1);
      this.op(['GET', tmp], 1, this.r.ret);
    }
    this.exit(0, () => this.op(['RET'], -1));
    this.dead = true;
  }
  trap(message) {
    if (this.dead) return;
    if (this.r.mode === 2) { const L = this.label(); this.place(L); this.jmp(L); return; } // FAIL is not allowed in pure code
    this.op(['STRING', message], 1);
    this.op(['FAIL'], -1);
    this.dead = true;
  }

  // ---- scopes and locals

  temp(ty) { this.locals.push(ty); return this.locals.length - 1; }
  /** Bind `name` in the innermost scope, to a slot of its own unless it is given one. */
  declare(name, ty, mut, node, slot = this.temp(ty)) {
    if (name === '_') return slot;
    if (isUpper(name)) fail('binding names begin with a lowercase letter or underscore', node);
    const scope = this.scopes[this.scopes.length - 1];
    if (scope.has(name)) fail(`${name} is already defined in this scope`, node);
    scope.set(name, { slot, ty, mut });
    return slot;
  }
  lookup(name) {
    for (let i = this.scopes.length - 1; i >= 0; i--) { const v = this.scopes[i].get(name); if (v) return v; }
    return null;
  }
  scoped(fn) {
    this.scopes.push(new Map());
    this.cscopes.push({ defers: [] });
    try {
      const result = fn();
      this.closedAll(this.scopes[this.scopes.length - 1]);
      return result;
    } finally { this.scopes.pop(); this.cscopes.pop(); }
  }
  /**
   * A handle a `let` owns must be closed in its block, unless it is handed on:
   * used other than as a method receiver or a wait arm's source.
   */
  closedAll(scope) {
    for (const [name, v] of scope) {
      const o = v.owned;
      if (o && !o.closed && o.uses === o.receiver) fail(`${name} is opened and never closed: add \`defer ${name}.close()\` after it`, o.node);
    }
  }

  // ---- deferred calls
  //
  // A defer belongs to its block. Its arguments are evaluated where it stands
  // and kept in hidden locals; the call runs when control leaves the block.
  // On a normal exit (the end of the block, break, continue or return) the
  // compiler emits the pending calls inline, innermost first. A trap or
  // cancellation instead finds the landing pad for the instruction it stopped
  // at in the function's cleanup ranges: each block with defers has one pad,
  // which runs them in reverse order and ends in RESUME, to continue
  // unwinding outward. A failing deferred call continues at the pad entry for
  // the calls still to run, so every call runs once.

  /** The landing pad for a trap here: the innermost pending defer's. */
  handler() {
    if (this.override !== undefined) return this.override;
    return this.handlerBelow(this.cscopes.length);
  }
  /** The landing pad for a trap outside the scopes from `depth` up. */
  handlerBelow(depth) {
    for (let i = depth - 1; i >= 0; i--) {
      const ds = this.cscopes[i].defers;
      if (ds.length) return ds[ds.length - 1].pad;
    }
    return null;
  }
  /** Emit under a given handler (null: none) and masking. */
  under(handler, masking, fn) {
    const was = [this.override, this.masking];
    this.override = handler;
    this.masking = masking;
    try { return fn(); } finally { [this.override, this.masking] = was; }
  }
  /** The call a defer registered, with its captured arguments. */
  deferredCall(d) {
    d.slots.forEach((slot, i) => this.op(['GET', slot], 1, d.target.params[i]));
    this.op([d.target.op, d.target.index], 1 - d.target.params.length, Unit);
    this.op(['DROP'], -1);
  }
  /**
   * Leave every scope from `depth` up: run their pending defers inline,
   * innermost first, then `then` (the jump or return) outside them all.
   * Cancellation waits until the calls are done.
   */
  exit(depth, then) {
    if (this.dead) return;
    for (let i = this.cscopes.length - 1; i >= depth; i--) {
      const ds = this.cscopes[i].defers;
      for (let k = ds.length - 1; k >= 0; k--) {
        const next = k > 0 ? ds[k - 1].pad : this.handlerBelow(i);
        // Not yet called: its own pad. Called (or failing in the call): the rest.
        this.under(ds[k].pad, true, () => ds[k].slots.forEach((slot, j) => this.op(['GET', slot], 1, ds[k].target.params[j])));
        this.under(next, true, () => {
          this.op([ds[k].target.op, ds[k].target.index], 1 - ds[k].target.params.length, Unit);
          this.op(['DROP'], -1);
        });
      }
    }
    this.under(this.handlerBelow(depth), false, then);
  }
  /** The end of a block: run its defers, and emit its landing pad. */
  closeScope() {
    const depth = this.cscopes.length - 1;
    const ds = this.cscopes[depth].defers;
    if (!ds.length) return;
    const after = this.label();
    this.exit(depth, () => this.jmp(after));
    const outside = this.handlerBelow(depth);
    this.dead = false;
    this.st = [];
    for (let k = ds.length - 1; k >= 0; k--) {
      ds[k].pad.pos = this.code.length;
      this.labelAt = this.code.length;
      this.under(k > 0 ? ds[k - 1].pad : outside, false, () => this.deferredCall(ds[k]));
    }
    this.under(outside, false, () => this.op(['RESUME'], 0));
    this.dead = true;
    this.under(outside, false, () => this.place(after));
  }

  // ---- type helpers

  must(t, want, node, what = 'expression') {
    if (t !== Never && t !== want) fail(`${what} has type ${T.show(t)}, expected ${T.show(want)}`, node);
  }
  join(a, b, node) {
    if (a === Never) return b;
    if (b === Never) return a;
    if (a !== b) fail(`branches have different types: ${T.show(a)} and ${T.show(b)}`, node);
    return a;
  }
  taskOnly(node, what) { if (!this.r.task) fail(`${what} is only allowed in a task`, node); }
  impure(node, what) { if (this.r.mode === 2) fail(`${what} is not allowed in validator code`, node); }

  // ---- statements

  /**
   * `let r = operation(...)` directly followed by a wait on every event kind
   * of `r`, when nothing else mentions `r`, is one AWAIT instruction: the
   * request never becomes a value. Returns that wait, or null.
   */
  awaited(n, ty, rest) {
    const name = n.binding, next = rest[0];
    if (this.dead || !this.r.task || n.mut || typeof name !== 'string' || n.value.k !== 'call' || ty.k !== 'Source' || !next) return null;
    const last = this.code[this.code.length - 1];
    if (last?.[0] !== 'UV' || this.labelAt === this.code.length || this.st.length !== 1) return null;
    if (this.scopes[this.scopes.length - 1].has(name)) return null;
    const w = next.k === 'wait' ? next : (next.k === 'let' || next.k === 'assign') && next.value.k === 'wait' ? next.value : null;
    const kinds = eventsFor(ty);
    if (!w || w.arms.length !== kinds.length || !w.arms.every((a) => a.source === name)) return null;
    if (!kinds.every((k) => w.arms.some((a) => a.kind === k.name))) return null;
    const mentions = (node) => {
      if (!node || typeof node !== 'object' || ArrayBuffer.isView(node)) return false;
      if (Array.isArray(node)) return node.some(mentions);
      if ((node.k === 'name' && node.name === name) || node.source === name) return true;
      return Object.entries(node).some(([k, v]) => k !== 'pos' && mentions(v));
    };
    if (mentions(rest.slice(1)) || w.arms.some((a) => mentions(a.body))) return null;
    return w;
  }

  item(n, last, exp, rest = []) {
    switch (n.k) {
      case 'let': {
        const want = n.type ? this.c.type(n.type) : undefined;
        const t = this.gen(n.value, want);
        if (want) this.must(t, want, n.value);
        let ty = want ?? t;
        if (ty === Never) { if (!this.dead) fail('this binding can never receive a value', n); ty = Unit; }
        const w = this.awaited(n, ty, rest);
        if (w) { w.awaitOf = ty; break; } // the wait that follows takes over the UV instruction just emitted
        if (Array.isArray(n.binding)) {
          if (ty.k !== 'Tuple' || ty.items.length !== 2) fail(`cannot destructure ${T.show(ty)} as a pair`, n);
          const id = this.b.tid(ty);
          this.op(['DUP'], 1);
          this.op(['FIELD', id, 0], 0, ty.items[0]);
          this.op(['SET', this.declare(n.binding[0], ty.items[0], n.mut, n)], -1);
          this.op(['FIELD', id, 1], 0, ty.items[1]);
          this.op(['SET', this.declare(n.binding[1], ty.items[1], n.mut, n)], -1);
        } else {
          // An owned handle: not a view of another, and not reassigned later.
          const last = this.lastImport;
          const view = n.value.k === 'call' && last?.at === this.code.length && BORROWS.has(last.key);
          const owned = ty.k === 'opaque' && !n.mut && n.binding !== '_' && n.value.k !== 'name' && n.value.k !== 'index' && !view;
          this.op(['SET', this.declare(n.binding, ty, n.mut, n)], -1);
          if (owned) this.lookup(n.binding).owned = { node: n, uses: 0, receiver: 0, closed: false };
        }
        break;
      }
      case 'assign': {
        const v = this.lookup(n.name) ?? fail(`unknown variable ${n.name}`, n);
        if (!v.mut) fail(`${n.name} is not declared with \`let mut\``, n);
        this.must(this.expr(n.value, v.ty), v.ty, n.value);
        this.op(['SET', v.slot], -1);
        break;
      }
      case 'put': {
        if (n.target.k === 'member') { this.replace(n.target, n); break; }
        const { ty, item } = this.indexed(n.target);
        if (ty.k !== 'Array') fail(`only the items of an Array can be replaced, not those of ${T.show(ty)}`, n);
        this.must(this.value(n.value, item), item, n.value);
        this.drop(this.native('core.index.set', [ty, Int, item], Unit));
        break;
      }
      case 'defer': {
        this.impure(n, 'defer');
        if (n.call.k !== 'call') fail('defer needs a call', n);
        const target = this.call(n.call, undefined, true);
        if (this.dead) break;
        const slots = target.params.map((ty) => this.temp(ty));
        for (let i = slots.length - 1; i >= 0; i--) this.op(['SET', slots[i]], -1);
        this.cscopes[this.cscopes.length - 1].defers.push({ target, slots, pad: this.label() });
        break;
      }
      default: {
        if (last) return this.expr(n, exp);
        this.drop(this.expr(n));
        return null;
      }
    }
    return null;
  }

  block(n, exp) {
    return this.scoped(() => {
      let result = null;
      n.items.forEach((it, i) => {
        const last = i === n.items.length - 1 && !n.discard;
        const t = this.item(it, last, exp, n.items.slice(i + 1));
        if (last) result = t;
        else if (t !== null) this.drop(t);
      });
      if (result === null) { this.op(['UNIT'], 1); result = this.dead ? Never : Unit; }
      this.closeScope();
      return this.dead ? Never : result;
    });
  }

  // ---- expressions

  /** Generate code leaving one value of the returned type on the stack (or Never). */
  expr(n, exp) {
    const t = this.gen(n, exp);
    return this.dead ? Never : t;
  }

  gen(n, exp) {
    switch (n.k) {
      case 'int': return this.intLit(n.v, exp, n);
      case 'bool': this.op(['BOOL', n.v ? 1 : 0], 1); return Bool;
      case 'unit': this.op(['UNIT'], 1); return Unit;
      case 'bytes': this.op(['BYTES', n.v], 1); return Bytes;
      case 'str': return this.string(n);
      case 'name': return this.name(n, exp);
      case 'block': return this.block(n, exp);
      case 'pair': {
        const want = exp?.k === 'Tuple' && exp.items.length === 2 ? exp.items : [];
        const ty = T.Tuple([this.value(n.a, want[0]), this.value(n.b, want[1])]);
        this.op(['RECORD', this.b.tid(ty)], -1, ty);
        return ty;
      }
      case 'list': {
        if (n.items.length === 0 && exp?.k !== 'List') fail('an empty list needs a type annotation', n);
        return this.importCall('core.list.new', n.items, exp, n);
      }
      case 'index': return this.index(n);
      case 'unary': {
        if (n.op === '!') { this.must(this.expr(n.value, Bool), Bool, n.value); this.op(['NOT'], 0); return Bool; }
        if (n.value.k === 'int') return this.intLit(-n.value.v, exp, n);
        this.op(['INT', 0n], 1);
        this.must(this.expr(n.value, Int), Int, n.value);
        this.op(['ISUB'], -1);
        return Int;
      }
      case 'binary': return this.binary(n);
      case 'if': return this.ifExpr(n, exp);
      case 'loop': return this.loop(n);
      case 'for': return this.forLoop(n);
      case 'match': return this.match(n, exp);
      case 'wait': return this.wait(n, exp);
      case 'member': return this.member(n, exp);
      case 'call': return this.call(n, exp, false);
      case 'try': return this.tryOp(n);
      case 'spawn': {
        this.taskOnly(n, 'spawn');
        const callee = n.call.k === 'call' && n.call.callee.k === 'name' ? this.c.routines.get(n.call.callee.name) : null;
        if (!callee?.task) fail('spawn needs a direct call to a task', n);
        this.args(n.call, callee.params);
        const ty = T.Task(callee.ret);
        this.b.tid(ty);
        this.op(['SPAWN', callee.index], 1 - callee.params.length, ty);
        return ty;
      }
      case 'return': {
        if (this.r.never) fail(`${this.r.decl.name} is declared -> Never and cannot return`, n);
        if (n.value) this.must(this.expr(n.value, this.r.ret), this.r.ret, n.value, 'returned value');
        else { if (this.r.ret !== Unit) fail(`a bare return needs the function to return Unit, not ${T.show(this.r.ret)}`, n); this.op(['UNIT'], 1); }
        this.ret();
        return Never;
      }
      case 'break': case 'continue': {
        const loop = this.loops[this.loops.length - 1] ?? fail(`${n.k} outside a loop`, n);
        if (!this.dead) {
          while (this.st.length > loop.depth) this.op(['DROP'], -1);
          this.exit(loop.scopes, () => this.jmp(n.k === 'break' ? loop.brk : loop.cont));
        }
        return Never;
      }
      default: return fail(`${n.k} is not an expression`, n);
    }
  }

  /** An expression that must produce a value. */
  value(n, exp) {
    const t = this.gen(n, exp);
    if (t === Never && !this.dead) fail('expression never produces a value', n);
    return t === Never ? (exp ?? Unit) : t;
  }

  intLit(v, exp, n) {
    if (exp === Byte) {
      if (v < 0n || v > 255n) fail(`${v} does not fit in a Byte`, n);
      this.op(['BYTE', Number(v)], 1);
      return Byte;
    }
    if (v < INT_MIN || v > INT_MAX) fail(`${v} does not fit in an Int`, n);
    this.op(['INT', v], 1);
    return Int;
  }

  string(n) {
    const TO_STRING = { String: null, Int: 'core.int.to_string', Byte: 'core.byte.to_string', Bool: 'core.bool.to_string' };
    let first = true;
    for (const part of n.parts.length ? n.parts : ['']) {
      if (typeof part === 'string') this.op(['STRING', part], 1);
      else {
        const t = this.value(part);
        if (!(t.k in TO_STRING)) fail(`cannot interpolate a value of type ${T.show(t)}`, part);
        if (TO_STRING[t.k]) this.native(TO_STRING[t.k], [t], Str);
      }
      if (!first) this.native('core.string.concat', [Str, Str], Str);
      first = false;
    }
    return Str;
  }

  /** Emit a call to a monomorphic catalog import whose arguments are already on the stack. */
  native(key, params, result) {
    const entry = this.c.catalog.get(key)[0];
    const binds = {};
    paramsOf(entry, params.length).forEach((p, i) => T.unify(p, params[i], binds));
    if (this.r.mode === 2 && !purityOf(entry, binds)) fail(`${key} is not allowed in validator code`);
    this.op([entry.kind ? 'UV' : 'NATIVE', this.b.importId(entry, params, result, binds)], 1 - params.length, result);
    return result;
  }

  name(n, exp) {
    const v = n.targs ? null : this.lookup(n.name);
    if (v) {
      if (v.owned) v.owned.uses++;
      this.op(['GET', v.slot], 1, v.ty);
      return v.ty;
    }
    if (isUpper(n.name) && !n.targs) return this.construct(n.name, null, [], exp, n);
    return fail(`unknown name ${n.name}`, n);
  }

  binary(n) {
    const { op } = n;
    if (op === '&&' || op === '||') {
      const short = this.label(), end = this.label();
      this.must(this.expr(n.left, Bool), Bool, n.left);
      if (op === '&&') this.jfalse(short); else if (!this.dead) { this.st.pop(); this.emit(['JTRUE', this.ref(short)]); }
      this.must(this.expr(n.right, Bool), Bool, n.right);
      this.jmp(end);
      this.place(short);
      this.op(['BOOL', op === '&&' ? 0 : 1], 1);
      this.place(end);
      return Bool;
    }
    if ('+-*/%'.includes(op)) {
      if (this.r.mode === 2 && (op === '/' || op === '%')) fail('division can trap and is not allowed in validator code', n);
      this.must(this.value(n.left, Int), Int, n.left);
      this.must(this.value(n.right, Int), Int, n.right);
      this.op([{ '+': 'IADD', '-': 'ISUB', '*': 'IMUL', '/': 'IDIV', '%': 'IREM' }[op]], -1);
      return Int;
    }
    const lt = this.value(n.left);
    if (op === '==' || op === '!=') {
      // Which case a value holds is asked of the value itself; none is made to compare it with.
      const ord = this.bareCase(n.right, lt);
      if (ord >= 0) {
        this.op(['IS', this.b.tid(lt), ord], 0);
        if (op === '!=') this.op(['NOT'], 0);
        return Bool;
      }
    }
    const rt = this.value(n.right, lt);
    this.must(rt, lt, n.right, 'right operand');
    if (op === '==' || op === '!=') {
      if (eqOp(lt)) this.op([eqOp(lt)], -1);
      else this.native('core.equal', [lt, lt], Bool);
      if (op === '!=') this.op(['NOT'], 0);
      return Bool;
    }
    if (lt !== Int && lt !== Byte) fail(`ordered comparison is not defined for ${T.show(lt)}`, n);
    this.op([(lt === Int ? 'I' : 'B') + ORDER[op]], -1);
    return Bool;
  }

  ifExpr(n, exp) {
    const otherwise = this.label(), end = this.label();
    this.must(this.value(n.cond, Bool), Bool, n.cond, 'condition');
    this.jfalse(otherwise);
    const t1 = this.expr(n.then, n.otherwise ? exp : Unit);
    if (!n.otherwise) this.must(t1, Unit, n.then, 'an `if` without `else`');
    this.jmp(end);
    this.place(otherwise);
    let result;
    if (n.otherwise) result = this.join(t1, this.expr(n.otherwise, exp ?? (t1 === Never ? undefined : t1)), n);
    else { this.op(['UNIT'], 1); result = Unit; }
    this.place(end);
    return result;
  }

  loop(n) {
    if (this.r.mode === 2) fail('unbounded loops are not allowed in validator code', n);
    const head = this.label(true), brk = this.label();
    this.place(head);
    this.loops.push({ brk, cont: head, depth: this.st.length, scopes: this.cscopes.length });
    this.drop(this.expr(n.body));
    this.loops.pop();
    this.jmp(head);
    this.place(brk);
    if (this.dead) return Never; // no break leaves the loop
    this.op(['UNIT'], 1);
    return Unit;
  }

  /** Push what `n` indexes and where. Returns its type, and its items'. */
  indexed(n) {
    this.impure(n, 'indexing');
    const ty = this.value(n.obj);
    const item = ty === Bytes ? Byte : ty.k === 'List' || ty.k === 'Array' ? ty.a : fail(`${T.show(ty)} cannot be indexed${ty.k === 'Map' ? '; use get, since a key may be missing' : ''}`, n);
    this.must(this.value(n.at, Int), Int, n.at, 'index');
    return { ty, item };
  }

  /** `xs[i]`, which traps when there is no item i. */
  index(n) {
    const { ty, item } = this.indexed(n);
    this.itemAt(ty, item);
    return item;
  }
  itemAt(ty, item) {
    if (ty.k === 'List') this.op(['LIST_AT'], -1, item);
    else this.native(ty === Bytes ? 'core.index.bytes' : 'core.index.array', [ty, Int], item);
  }

  /**
   * `for x in xs` visits a list or an array, and `for x in n` counts from 0 up to n, which it
   * leaves out. `by` says how far to move each time: less than 0 starts at the
   * last item or number. Counting down, the index is one more than the position,
   * so the loop goes on while it is over 0. An array's length is read once: what
   * the loop adds is not visited, and an item that is gone by its turn traps.
   */
  forLoop(n) {
    const ty = this.value(n.iter), counts = ty === Int, by = n.by?.v ?? 1n, down = by < 0n;
    if (counts) this.impure(n.iter, 'counting');
    else if (ty.k !== 'List' && ty.k !== 'Array') fail(`for needs a List, an Array or an Int, found ${T.show(ty)}`, n.iter);
    if (by === 0n) fail('a step of 0 would never end', n.by);
    if (by < INT_MIN || by > INT_MAX) fail(`${by} does not fit in an Int`, n.by);
    const over = this.temp(ty), index = this.temp(Int), size = ty.k === 'Array' ? this.temp(Int) : over, item = counts ? Int : ty.a;
    const head = this.label(true), next = this.label(), end = this.label();
    const length = () => {
      this.op(['GET', size], 1, size === over ? ty : Int);
      if (ty.k === 'List') this.op(['LIST_LEN'], 0);
    };
    this.op(['SET', over], -1);
    if (size !== over) {
      this.op(['GET', over], 1, ty);
      this.native('core.array.len', [ty], Int);
      this.op(['SET', size], -1);
    }
    if (down) length(); else this.op(['INT', 0n], 1);
    this.op(['SET', index], -1);
    this.place(head);
    this.op(['GET', index], 1, Int);
    if (down) this.op(['INT', 0n], 1); else length();
    this.op([down ? 'IGT' : 'ILT'], -1);
    this.jfalse(end);
    this.scoped(() => {
      if (counts && !down) this.declare(n.name, item, false, n, index); // the body cannot assign to it
      else {
        if (!counts) this.op(['GET', over], 1, ty);
        this.op(['GET', index], 1, Int);
        if (down) {
          this.op(['INT', 1n], 1);
          this.op(['ISUB'], -1);
        }
        if (!counts) this.itemAt(ty, item); // a list's is in range: the index was just compared with the length
        this.op(['SET', this.declare(n.name, item, false, n)], -1);
      }
      this.loops.push({ brk: end, cont: next, depth: this.st.length, scopes: this.cscopes.length });
      this.drop(this.expr(n.body));
      this.loops.pop();
    });
    this.place(next);
    if (counts && by > 1n) {
      // The next number may not fit an Int: stop if that is as far as n, or further.
      length();
      this.op(['GET', index], 1, Int);
      this.op(['ISUB'], -1);
      this.op(['INT', by], 1);
      this.op(['IGT'], -1);
      this.jfalse(end);
    }
    this.op(['GET', index], 1, Int);
    this.op(['INT', by], 1);
    this.op(['IADD'], -1);
    this.op(['SET', index], -1);
    this.jmp(head);
    this.place(end);
    this.op(['UNIT'], 1);
    return Unit;
  }

  tryOp(n) {
    const t = this.value(n.value), ret = this.r.ret;
    if (t.k !== 'Option' && t.k !== 'Result') fail(`? needs an Option or Result, found ${T.show(t)}`, n);
    if (ret.k !== t.k || (t.k === 'Result' && ret.b !== t.b)) fail(`? on ${T.show(t)} cannot return early from a function returning ${T.show(ret)}`, n);
    const good = this.label(), bad = this.label();
    if (!this.dead) {
      // None arrives with nothing on the stack; Some, Ok and Err arrive with their one field.
      const below = this.st.slice(0, -1);
      const targets = t.k === 'Option' ? [this.ref(bad, below), this.ref(good, [...below, t.a])] : [this.ref(good, [...below, t.a]), this.ref(bad, [...below, t.b])];
      this.emit(['SWITCH', this.b.tid(t), targets]);
      this.dead = true;
    }
    this.place(bad);
    if (t.k === 'Option') this.op(['CASE', this.b.tid(ret), 0], 1, ret);
    else this.op(['CASE', this.b.tid(ret), 1], 0, ret);
    this.ret();
    this.place(good);
    return t.a;
  }

  // ---- match

  /** Check a pattern against a type; returns the form used for exhaustiveness. */
  checkPattern(p, ty, names) {
    switch (p.k) {
      case 'wild': return WILD;
      case 'bind':
        if (names.has(p.name)) fail(`${p.name} is bound twice in this pattern`, p);
        names.add(p.name);
        p.ty = ty;
        return WILD;
      case 'unit': if (ty !== Unit) fail(`() does not match ${T.show(ty)}`, p); return { id: '()', args: [] };
      case 'tuple':
        if (ty.k !== 'Tuple' || ty.items.length !== 2) fail(`a pair pattern does not match ${T.show(ty)}`, p);
        p.ty = ty;
        return { id: 'tuple', args: p.args.map((a, i) => this.checkPattern(a, ty.items[i], names)) };
      case 'lit': {
        const litTy = { int: ty === Byte ? Byte : Int, bool: Bool, str: Str, bytes: Bytes }[p.lit];
        if (litTy !== ty) fail(`this literal does not match ${T.show(ty)}`, p);
        if (ty === Byte && (p.v < 0n || p.v > 255n)) fail(`${p.v} does not fit in a Byte`, p);
        if (ty === Bool) return { id: String(p.v), args: [] };
        return { id: `lit:${p.lit === 'bytes' ? toHex(p.v) : p.v}`, args: [] };
      }
      case 'case': {
        const cases = T.casesOf(ty) ?? fail(`${T.show(ty)} has no cases to match`, p);
        if (p.qualifier && this.c.typeOfName({ k: 'name', name: p.qualifier, pos: p.pos }) !== ty) fail(`${p.qualifier} is not the matched type ${T.show(ty)}`, p);
        const ord = cases.findIndex((c) => c.name === p.name);
        if (ord < 0) fail(`${T.show(ty)} has no case ${p.name}`, p);
        const fields = cases[ord].fields;
        if (p.args.length !== fields.length) fail(`${p.name} has ${fields.length} field(s), the pattern has ${p.args.length}`, p);
        p.ty = ty; p.ord = ord;
        return { id: ord, args: p.args.map((a, i) => this.checkPattern(a, fields[i], names)) };
      }
    }
    return fail('invalid pattern', p);
  }

  // A match runs each test once, however many arms ask it. Its arms become rows, each with
  // the tests its pattern makes, in order, and the names it binds; a test or a name goes with
  // the place whose value it takes: a slot, or an item of a pair in another place. The first
  // row's first test is made for all the rows from there on that make one of the same place:
  // one SWITCH, or one comparison, sends each value on to the rows it leaves. Rows after
  // those are tried when these fail. No row is ever in two groups, so the code is no longer
  // than the patterns, and as each group begins with its first arm, the arms stay in order.

  /** A row for `arm`, from patterns with the places they look at. */
  row(arm, asks) {
    const row = { arm, tests: [], binds: [] };
    const ask = (place, p) => {
      if (p.k === 'bind') row.binds.push([place, p]);
      else if (p.k === 'tuple') p.args.forEach((a, i) => ask(this.itemOf(place, i), a));
      else if (p.k === 'lit' || p.k === 'case') row.tests.push([place, p]);
    };
    for (const [place, p] of asks) ask(place, p);
    return row;
  }
  itemOf(place, i) {
    place.items ??= place.ty.items.map((ty, at) => ({ ty, of: place, at }));
    return place.items[i];
  }
  /** Push the value at a place. */
  look(place) {
    if (!place.of) { this.op(['GET', place.slot], 1, place.ty); return; }
    this.look(place.of);
    this.op(['FIELD', this.b.tid(place.of.ty), place.at], 0, place.ty);
  }
  /**
   * Find the arm that `rows` give for a value, and go to it, or to `miss`. Ends where the
   * first row matches; the groups that begin with a later one are left in `later`, by arm.
   */
  decide(rows, miss, later) {
    while (rows[0].tests.length) {
      const [place, p] = rows[0].tests[0];
      const testOf = (row) => row.tests.find((t) => t[0] === place);
      const without = (row, more = []) => {
        const added = this.row(row.arm, more);
        const at = row.tests.findIndex((t) => t[0] === place);
        return { arm: row.arm, tests: row.tests.toSpliced(at, 1, ...added.tests), binds: [...row.binds, ...added.binds] };
      };
      const group = (its, to, fields = []) => {
        const label = this.label();
        later[its[0].arm] = { rows: its, miss: to, label, fields };
        return label;
      };
      const end = rows.findIndex((row) => !testOf(row));
      if (end >= 0) miss = group(rows.slice(end), miss);
      const own = end >= 0 ? rows.slice(0, end) : rows;

      if (p.k === 'lit') {
        const same = own.filter((row) => sameLiteral(testOf(row)[1], p));
        const others = own.filter((row) => !same.includes(row));
        // A Bool that is not the one is the other.
        const other = others.length ? group(p.lit === 'bool' ? others.map((row) => without(row)) : others, miss) : miss;
        this.look(place);
        if (p.lit === 'bool') { if (!p.v) this.op(['NOT'], 0); } else {
          if (p.lit === 'int') this.intLit(p.v, place.ty, p);
          else this.op([p.lit === 'str' ? 'STRING' : 'BYTES', p.v], 1);
          this.op([eqOp(place.ty)], -1);
        }
        this.jfalse(other);
        rows = same.map((row) => without(row));
        continue;
      }

      const cases = T.casesOf(place.ty);
      this.look(place);
      if (cases[p.ord].fields.length === 0 && own.every((row) => testOf(row)[1].ord === p.ord)) {
        this.op(['IS', this.b.tid(place.ty), p.ord], 0);
        this.jfalse(miss);
        rows = own.map((row) => without(row));
        continue;
      }
      // SWITCH replaces the value with the fields of whichever case it holds. SELECT does for
      // the cases it lists; any other goes to one place, with nothing in its stead.
      const below = this.st.slice(0, -1);
      const byCase = cases.map(() => []);
      for (const row of own) byCase[testOf(row)[1].ord].push(row);
      const arms = [];
      cases.forEach(({ fields: tys }, ord) => {
        const its = byCase[ord];
        if (!its.length) return;
        // A field that some row looks at is stored; the others are dropped.
        const fields = tys.map((ty, i) => (its.some((row) => !['wild', 'unit'].includes(testOf(row)[1].args[i].k)) ? { ty, slot: this.temp(ty) } : null));
        const next = its.map((row) => without(row, testOf(row)[1].args.flatMap((a, i) => (fields[i] ? [[fields[i], a]] : []))));
        arms.push([ord, group(next, miss, fields)]);
      });
      if (!this.dead) {
        for (const [ord, label] of arms) this.ref(label, [...below, ...cases[ord].fields]);
        if (arms.length === cases.length) this.emit(['SWITCH', this.b.tid(place.ty), arms.map((arm) => arm[1])]);
        else this.emit(['SELECT', this.b.tid(place.ty), this.ref(miss, below), arms]);
        this.dead = true;
      }
      ({ rows, miss } = this.arrive(later, rows[0].arm));
    }
    return rows[0];
  }
  /** Begin the group that was left for `arm`, with the fields a SWITCH put on the stack. */
  arrive(later, arm) {
    const { label, fields, ...group } = later[arm];
    this.place(label);
    for (const field of fields.toReversed()) this.op(field ? ['SET', field.slot] : ['DROP'], -1);
    return group;
  }

  match(n, exp) {
    // A pair that is only taken apart is never made.
    const apart = n.subject.k === 'pair' && n.arms.every((arm) => arm.pattern.k !== 'bind');
    const known = n.subject.k === 'name' && !n.subject.targs ? this.lookup(n.subject.name) : null;
    let place;
    if (apart) {
      const items = [this.value(n.subject.a), this.value(n.subject.b)];
      place = { ty: T.Tuple(items), items: items.map((ty) => ({ ty, slot: this.temp(ty) })) };
      for (const item of place.items.toReversed()) this.op(['SET', item.slot], -1);
    } else if (known && !known.mut && !known.owned) {
      place = { ty: known.ty, slot: known.slot };
    } else {
      const ty = this.value(n.subject);
      place = { ty, slot: this.temp(ty) };
      this.op(['SET', place.slot], -1);
    }
    const subject = place.ty;
    const rows = [];
    n.arms.forEach((arm) => {
      const row = [this.checkPattern(arm.pattern, subject, new Set())];
      if (!useful(rows, row, [subject])) fail('this arm can never match; earlier arms cover it', arm);
      rows.push(row);
    });
    if (useful(rows, [WILD], [subject])) fail(`match on ${T.show(subject)} is not exhaustive`, n);

    const miss = this.label(), end = this.label(), later = [];
    later[0] = { rows: n.arms.map((arm, i) => this.row(i, [[place, arm.pattern]])), miss };
    let result = Never;
    n.arms.forEach((arm, i) => {
      const group = i > 0 ? this.arrive(later, i) : later[0];
      const { binds } = this.decide(group.rows, group.miss, later);
      this.scoped(() => {
        for (const [from, p] of binds) {
          // What a slot of the match holds never changes, so the name stands for the slot.
          if (!from.of) { this.declare(p.name, from.ty, false, p, from.slot); continue; }
          this.look(from);
          this.op(['SET', this.declare(p.name, from.ty, false, p)], -1);
        }
        result = this.join(result, this.expr(arm.body, exp ?? (result === Never ? undefined : result)), arm);
      });
      this.jmp(end);
    });
    this.place(miss);
    this.trap('no match arm applies'); // unreachable: the arms are exhaustive
    this.place(end);
    return result;
  }

  wait(n, exp) {
    this.taskOnly(n, 'wait');
    const seen = new Set();
    const arms = n.arms.map((arm) => {
      const v = n.awaitOf ? { ty: n.awaitOf } : this.lookup(arm.source) ?? fail(`wait arms name a local source; ${arm.source} is not a local`, arm);
      const kinds = eventsFor(v.ty) ?? fail(`${arm.source} has type ${T.show(v.ty)}, which is not an event source`, arm);
      const ord = kinds.findIndex((e) => e.name === arm.kind);
      if (ord < 0) fail(`${T.show(v.ty)} has no event kind ${arm.kind}`, arm);
      if (seen.has(`${arm.source}.${arm.kind}`)) fail(`${arm.source}.${arm.kind} appears twice in this wait`, arm);
      seen.add(`${arm.source}.${arm.kind}`);
      return { arm, slot: v.slot, ord, fields: kinds[ord].fields, label: this.label() };
    });
    if (n.awaitOf) {
      // The operation and the wait on its request become one instruction with a target per event kind.
      const submit = this.code.pop();
      this.st.pop();
      const byKind = [...arms].sort((a, b) => a.ord - b.ord);
      this.emit(['AWAIT', submit[1], byKind.map((a) => this.ref(a.label, a.fields))]);
      this.dead = true;
    }
    const saved = this.spill(0);
    if (!this.dead) {
      // Each arm names a local and an event kind; its target starts with exactly that kind's fields on the stack.
      this.emit(['WAIT_EVENT', arms.map((a) => [a.slot, a.ord, this.ref(a.label, a.fields)])]);
      this.dead = true;
    }
    const end = this.label();
    let result = Never;
    for (const { arm, fields, label } of arms) {
      this.place(label);
      this.scoped(() => {
        if (arm.binding) {
          if (fields.length !== 1) fail(`${arm.kind} carries no value to bind`, arm);
          this.op(['SET', this.declare(arm.binding, fields[0], false, arm)], -1);
        } else for (const _ of fields) this.op(['DROP'], -1);
        this.unspill(saved);
        result = this.join(result, this.expr(arm.body, exp ?? (result === Never ? undefined : result)), arm);
      });
      this.jmp(end);
    }
    this.place(end);
    return result;
  }

  // ---- members, constructors and calls

  /** The ordinal of the case of `ty` that `n` names, if that is all it does and the case has no fields, or -1. */
  bareCase(n, ty) {
    if (n.targs || !isUpper(n.name ?? '')) return -1;
    if (n.k === 'member' ? n.obj.k !== 'name' || this.lookup(n.obj.name) || this.c.typeOfName(n.obj) !== ty : n.k !== 'name') return -1;
    return T.casesOf(ty)?.findIndex((c) => c.name === n.name && c.fields.length === 0) ?? -1;
  }

  member(n, exp) {
    const ty = n.obj.k === 'name' && !this.lookup(n.obj.name) ? this.c.typeOfName(n.obj) : null;
    if (ty) return this.construct(n.name, ty, [], exp, n);
    const rec = this.value(n.obj);
    const at = this.fieldAt(rec, n);
    this.op(['FIELD', this.b.tid(rec), at], 0, rec.fields[at][1]);
    return rec.fields[at][1];
  }

  fieldAt(ty, n) {
    const at = ty.fields?.findIndex((f) => f[0] === n.name) ?? -1;
    return at < 0 ? fail(`${T.show(ty)} has no field ${n.name}`, n) : at;
  }

  /** `obj.name = value`: give a field of an object another value. */
  replace(target, n) {
    const ty = this.value(target.obj), at = this.fieldAt(ty, target);
    const [name, item, mut] = ty.fields[at];
    if (ty.k !== 'object') fail(`the fields of a record do not change: declare ${T.show(ty)} as an object with \`mut ${name}\``, target);
    if (!mut) fail(`${name} is not declared \`mut\` in ${T.show(ty)}`, target);
    this.must(this.value(n.value, item), item, n.value);
    this.op(['PUT', this.b.tid(ty), at], -2);
  }

  /** Build an enum, Option or Result case. `ty` is the qualifying type, if written. */
  construct(name, ty, args, exp, node) {
    if (!ty) {
      if (exp && T.casesOf(exp)?.some((c) => c.name === name)) ty = exp;
      else if (name === 'Some' && args.length === 1) {
        const inner = this.value(args[0].value);
        ty = T.Option(inner);
        this.op(['CASE', this.b.tid(ty), 1], 0, ty);
        return ty;
      } else if (['Some', 'None', 'Ok', 'Err'].includes(name)) fail(`cannot infer the type of ${name}; add a type annotation`, node);
      else {
        const found = this.c.enumsWithCase(name);
        if (found.length !== 1) fail(found.length ? `case ${name} is ambiguous; qualify it with its enum` : `unknown case ${name}`, node);
        ty = found[0];
      }
    }
    const cases = T.casesOf(ty) ?? fail(`${T.show(ty)} has no cases`, node);
    const ord = cases.findIndex((c) => c.name === name);
    if (ord < 0) fail(`${T.show(ty)} has no case ${name}`, node);
    const c = cases[ord];
    if (args.length !== c.fields.length) fail(`${name} takes ${c.fields.length} argument(s), found ${args.length}`, node);
    args.forEach((a, i) => {
      if (a.name) fail('enum construction uses positional arguments', node);
      this.must(this.value(a.value, c.fields[i]), c.fields[i], a.value, 'argument');
    });
    this.op(['CASE', this.b.tid(ty), ord], 1 - c.fields.length, ty); // pops the fields, pushes the value
    return ty;
  }

  args(call, params) {
    if (call.args.length !== params.length) fail(`expected ${params.length} argument(s), found ${call.args.length}`, call);
    call.args.forEach((a, i) => {
      if (a.name) fail('named arguments are only for making a record or an object', call);
      this.must(this.value(a.value, params[i]), params[i], a.value, 'argument');
    });
  }

  call(n, exp, defer) {
    const { callee } = n;
    const noDefer = (what) => { if (defer) fail(`defer needs a call to a non-suspending fn or host operation, not ${what}`, n); };
    if (callee.k === 'name' && !this.lookup(callee.name)) {
      const routine = callee.targs ? null : this.c.routines.get(callee.name);
      if (routine) {
        if (routine.task) { noDefer('a task'); this.taskOnly(n, `calling task ${callee.name}`); }
        if (this.r.mode === 2 && routine.mode !== 2) fail(`validator code cannot call ${callee.name}`, n);
        if (defer && routine.ret !== Unit) fail('a deferred function must return Unit', n);
        this.args(n, routine.params);
        if (defer) return { op: 'CALL', index: routine.index, params: routine.params };
        else {
          // A called task may suspend, so only its arguments may be on the stack.
          const saved = routine.task ? this.spill(routine.params.length) : [];
          this.op(['CALL', routine.index], 1 - routine.params.length, routine.ret);
          this.unspill(saved, routine.ret);
          if (routine.never) {
            this.drop(Unit);
            this.trap(`${callee.name} returned`); // unreachable: tells the verifier
            return Never;
          }
        }
        return routine.ret;
      }
      if (callee.name === 'exit' && !defer) {
        // exit(status) never returns: the VM unwinds the task inside the call.
        // The FAIL after it is unreachable and tells the verifier so.
        this.importCall('core.exit', n.args, Unit, n);
        this.drop(Unit);
        this.trap('exit returned');
        return Never;
      }
      if (BUILTIN_FNS[callee.name]) return this.importCall(BUILTIN_FNS[callee.name], n.args, exp, n, null, defer);
      noDefer('a constructor');
      const ty = this.c.typeOfName(callee);
      if (ty?.fields) return this.record(ty, n);
      if (isUpper(callee.name) && !callee.targs) return this.construct(callee.name, null, n.args, exp, n);
      fail(`unknown function ${callee.name}`, n);
    }
    if (callee.k !== 'member') fail('this expression cannot be called', n);
    const { obj, name } = callee;
    if (obj.k === 'name' && !this.lookup(obj.name)) {
      if (obj.name === 'Array' && !obj.targs && name === 'from_list') { // the list says what is in it
        noDefer('a type operation');
        return this.importCall('core.array.from_list', n.args, exp, n);
      }
      const ty = this.c.typeOfName(obj);
      if (ty) { noDefer('a type operation'); return this.staticCall(ty, name, n, exp); }
      const ns = NAMESPACES[obj.name] ?? (this.c.catalog.has(`${obj.name}.${name}`) ? obj.name : fail(`unknown name ${obj.name}`, obj));
      let args = n.args;
      if (ns === 'tcp' && name === 'listen' && args.length === 2) args = [...args, { name: null, value: { k: 'int', v: 128n, pos: n.pos } }];
      if (ns === 'udp' && name === 'bind' && args.length === 2) {
        // `udp.bind(host, port)` is `udp.bind(endpoint.parse(host, port))`.
        const from = this.importCall('endpoint.parse', args, undefined, n);
        return this.importCall('udp.bind', [], exp, n, from, defer);
      }
      return this.importCall(`${ns}.${name}`, args, exp, n, null, defer);
    }
    return this.method(n, exp, defer);
  }

  record(ty, n) {
    if (ty.k === 'object') this.impure(n, 'making an object');
    if (n.args.length !== ty.fields.length) fail(`${T.show(ty)} has ${ty.fields.length} field(s), found ${n.args.length}`, n);
    n.args.forEach((a, i) => {
      const [fname, fty] = ty.fields[i];
      if (a.name !== fname) fail(`fields are written in declaration order as name = value; expected ${fname}`, n);
      this.must(this.value(a.value, fty), fty, a.value, `field ${fname}`);
    });
    this.op(['RECORD', this.b.tid(ty)], 1 - ty.fields.length, ty);
    return ty;
  }

  /** `Type.operation(args)` */
  staticCall(ty, name, n, exp) {
    const one = (want) => { if (n.args.length !== 1) fail(`${name} takes one argument`, n); this.must(this.value(n.args[0].value, want), want, n.args[0].value, 'argument'); };
    if (T.casesOf(ty)?.some((c) => c.name === name)) return this.construct(name, ty, n.args, exp, n);
    if (name === 'from_list' && ty.k === 'Array') return this.importCall('core.array.from_list', n.args, ty, n);
    if (name === 'new' && (ty.k === 'Map' || ty.k === 'Set' || ty.k === 'Array')) return this.importCall(`core.${ty.k.toLowerCase()}.new`, n.args, ty, n);
    if (name === 'decode' || name === 'decode_json') {
      this.impure(n, 'decoding');
      if (!T.isWire(ty)) fail(`${T.show(ty)} has no wire schema`, n);
      one(Bytes);
      const res = T.Result(ty, DECODE_ERROR);
      this.b.tid(res);
      this.op([name === 'decode' ? 'DECODE' : 'DECODE_JSON', this.b.tid(ty)], 0, res);
      return res;
    }
    if (name === 'from' && ty.k === 'newtype') {
      this.impure(n, 'newtype construction');
      one(Str);
      const res = T.Option(ty);
      this.b.tid(res);
      this.op(['REFINE', this.b.tid(ty)], 0, res);
      return res;
    }
    // Type operations on built-in scalars and text, e.g. String.join(parts, sep), Int.parse(s).
    const key = VALUE_METHODS[ty.k] && `${VALUE_METHODS[ty.k]}.${name}`;
    const typeKey = ty === Int ? `core.int.${name}` : key;
    if (typeKey && this.c.catalog.has(typeKey)) return this.importCall(typeKey, n.args, exp, n);
    return fail(`${T.show(ty)} has no operation ${name}`, n);
  }

  /** `value.method(args)` */
  method(n, exp, defer) {
    const { obj, name } = n.callee;
    const owned = obj.k === 'name' ? this.lookup(obj.name)?.owned : null;
    const recv = this.value(obj);
    if (owned) {
      owned.receiver++;
      if (name === 'close') owned.closed = true;
    }
    const none = () => { if (n.args.length) fail(`${name} takes no arguments`, n); };
    const special = (what) => { if (defer) fail(`defer cannot target ${what}`, n); none(); };
    if (recv.k === 'Task' && name === 'cancel') {
      special('cancel'); this.taskOnly(n, 'cancel');
      this.op(['CANCEL'], 0);
      return Unit;
    }
    if (recv.k === 'newtype' && name === 'base') { special('base'); this.op(['BASE', this.b.tid(recv)], 0); return recv.base; }
    if (recv.k === 'List' && name === 'len') { special('len'); this.op(['LIST_LEN'], 0); return Int; }
    if ((name === 'encode' || name === 'encode_json') && T.isWire(recv)) {
      special('an encoder'); this.impure(n, 'encoding');
      this.op([name === 'encode' ? 'ENCODE' : 'ENCODE_JSON', this.b.tid(recv)], 0);
      return Bytes;
    }
    let key;
    if (recv.k === 'opaque') key = name === 'close' || name === 'released' ? `handle.${name}` : `${HANDLE_FAMILY[recv.key] ?? 'handle'}.${name}`;
    else if (recv.k === 'Source' && name === 'dispose') key = 'source.dispose';
    else if (VALUE_METHODS[recv.k]) key = `${VALUE_METHODS[recv.k]}.${name}`;
    if (!key || !this.c.catalog.has(key)) fail(`${T.show(recv)} has no method ${name}`, n);
    return this.importCall(key, n.args, exp, n, recv, defer);
  }

  /**
   * Call a catalog import, resolving overloads from the argument types.
   * `recv` is the type of an already generated first argument.
   */
  importCall(key, argNodes, exp, node, recv = null, defer = false) {
    const total = argNodes.length + (recv ? 1 : 0);
    let cands = (this.c.catalog.get(key) ?? []).map((entry) => ({ entry, params: paramsOf(entry, total), binds: {} }));
    if (cands.length === 0) fail(`unknown operation ${key}`, node);
    cands = cands.filter((c) => c.params.length === total);
    if (cands.length === 0) fail(`${key} does not take ${total} argument(s)`, node);
    if (exp && cands.length === 1 && !T.subst(cands[0].entry.result, {})) {
      // let the expected result type seed inference (empty lists, Map.new, ...)
      const seeded = {};
      if (T.unify(cands[0].entry.result, exp, seeded)) cands[0].binds = seeded;
    }
    for (let i = 0; i < total; i++) {
      let ty = recv;
      if (i > 0 || !recv) {
        const a = argNodes[i - (recv ? 1 : 0)];
        if (!a.k && a.name) fail('named arguments are only for making a record or an object', node);
        const wants = cands.map((c) => T.subst(c.params[i], c.binds));
        ty = this.value(a.k ? a : a.value, wants.every((w) => w && w === wants[0]) ? wants[0] : undefined);
      }
      cands = cands.filter((c) => T.unify(c.params[i], ty, c.binds));
      if (cands.length === 0) fail(`${key} does not accept ${T.show(ty)} as argument ${i + 1}`, node);
    }
    if (cands.length > 1) fail(`call to ${key} is ambiguous`, node);
    const { entry, params: pats, binds } = cands[0];
    let result = T.subst(entry.result, binds);
    if (!result && exp && T.unify(entry.result, exp, binds)) result = T.subst(entry.result, binds);
    if (!result) fail(`cannot infer the result type of ${key}; add a type annotation`, node);
    const params = pats.map((p) => T.subst(p, binds));
    if (entry.kind === 1) this.impure(node, key);
    else if (this.r.mode === 2 && !purityOf(entry, binds)) fail(`${key} is not allowed in validator code`, node);
    const index = this.b.importId(entry, params, result, binds);
    if (defer) {
      if (result !== Unit) fail('a deferred operation must return Unit', node);
      // The arguments stay on the stack: the defer captures them.
      return { op: entry.kind ? 'UV' : 'NATIVE', index, params };
    }
    this.op([entry.kind ? 'UV' : 'NATIVE', index], 1 - total, result);
    this.lastImport = { key, at: this.code.length };
    return result;
  }
}
