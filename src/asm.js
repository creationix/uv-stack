// Text assembly: assembler and disassembler for UVSB modules.
import { OPS, MODES, TAG, toHex } from './module.js';
import { parseBytesLiteral } from './compiler/lexer.js';
import { HANDLE_EVENTS } from './std.js';

export class AsmError extends Error {
  constructor(message, line) { super(line ? `line ${line}: ${message}` : message); }
}

const JUMPS = new Set(['JMP', 'JTRUE', 'JFALSE', 'JILT', 'JIGT', 'JILE', 'JIGE', 'JEQ', 'JNE']);
const LOCAL_OPS = new Set(['GET', 'SET', 'GETR', 'SETR', 'TEE', 'TEER']);
const TAG_ARITY = { [TAG.OPTION]: 1, [TAG.RESULT]: 2, [TAG.LIST]: 1, [TAG.MAP]: 2, [TAG.SET]: 1, [TAG.TASK]: 1, [TAG.SOURCE]: 1, [TAG.ARRAY]: 1 };

export function assemble(text) {
  const mod = { types: [], imports: [], functions: [], entry: -1 };
  const funcs = []; // { fn, names: Map local -> slot, lines: [{ text, no }] }
  const typeLines = [];
  let current = null, sawModule = false, entryName = null, entryLine = 0, lineNo = 0;
  const err = (msg, no = lineNo) => { throw new AsmError(msg, no); };
  const json = (s) => { try { return JSON.parse(s); } catch { return err(`malformed JSON: ${s}`); } };
  const uint = (v, what) => (Number.isInteger(v) && v >= 0 ? v : err(`${what} must be a nonnegative integer`));

  // ---- pass 1: declarations
  for (const raw of text.split('\n')) {
    lineNo++;
    const line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    if (!sawModule) {
      if (line !== '.module 0.5') err('a module must begin with ".module 0.5"');
      sawModule = true;
      continue;
    }
    if (current) {
      if (line === '.end') current = null; else current.lines.push({ text: line, no: lineNo });
      continue;
    }
    const [, dir, rest = ''] = /^(\.\w+)\s*(.*)$/.exec(line) ?? err(`expected a declaration, found "${line}"`);
    if (entryName !== null) err('nothing may follow .entry');
    if (dir === '.type') {
      if (funcs.length) err('metadata must precede function declarations');
      const a = json(rest), tag = a[0];
      typeLines.push(lineNo);
      if (tag === TAG.OBJECT) mod.types.push({ tag, key: a[1], fields: a[2].map(([name, type, mut]) => ({ name, type, mut: !!mut })) });
      else if (tag === TAG.RECORD) mod.types.push({ tag, key: a[1], flags: a[2], fields: a[3].map(([name, type]) => ({ name, type })) });
      else if (tag === TAG.ENUM) mod.types.push({ tag, key: a[1], flags: a[2], cases: a[3].map(([name, wireTag, fields]) => ({ name, wireTag, fields })) });
      else if (tag === TAG.NEWTYPE) mod.types.push({ tag, key: a[1], flags: a[2], base: a[3], validator: a[4] });
      else if (tag === TAG.OPAQUE) mod.types.push({ tag, key: a[1] });
      else if (tag === TAG.TUPLE) mod.types.push({ tag, args: a[1] });
      else if (TAG_ARITY[tag] === a.length - 1) mod.types.push({ tag, args: a.slice(1) });
      else err(`unknown or malformed type definition ${rest}`);
    } else if (dir === '.import') {
      if (funcs.length) err('metadata must precede function declarations');
      const [kind, key, params, result, pure] = json(rest);
      mod.imports.push({ kind, key, params, result, pure });
    } else if (dir === '.func') {
      const m = /^(fn|task|pure)\s+([A-Za-z_]\w*)\s+(\[.*\])\s*->\s*(\d+)\s+locals\s+(\[.*\])$/.exec(rest) ?? err('malformed .func line');
      const params = json(m[3]), locals = json(m[5]);
      const names = new Map();
      [...params, ...locals].forEach(([name], i) => {
        if (names.has(name)) err(`duplicate local name ${name}`);
        names.set(name, i);
      });
      if (funcs.some((f) => f.fn.name === m[2])) err(`function ${m[2]} is defined twice`);
      const fn = { name: m[2], mode: MODES.indexOf(m[1]), params: params.map((p) => p[1]), result: +m[4], locals: locals.map((l) => l[1]), code: [] };
      current = { fn, names, lines: [], no: lineNo };
      funcs.push(current);
      mod.functions.push(fn);
    } else if (dir === '.entry') { entryName = rest; entryLine = lineNo; }
    else err(`unknown directive ${dir}`);
  }
  if (!sawModule) err('empty module', 0);
  if (current) err(`function ${current.fn.name} is missing .end`);
  if (entryName === null) err('missing .entry', 0);

  const fnIndex = (name) => {
    if (/^\d+$/.test(name)) return +name;
    const i = mod.functions.findIndex((f) => f.name === name);
    return i >= 0 ? i : err(`unknown function ${name}`);
  };
  mod.types.forEach((t, i) => {
    if (t.tag !== TAG.NEWTYPE || typeof t.validator !== 'string') return;
    lineNo = typeLines[i];
    t.validator = fnIndex(t.validator);
  });
  lineNo = entryLine;
  mod.entry = fnIndex(entryName);
  const importIndex = (tok, kind) => {
    if (/^\d+$/.test(tok)) return +tok;
    const hits = mod.imports.map((m, i) => [m, i]).filter(([m]) => m.key === tok && (kind === undefined || m.kind === kind));
    if (hits.length === 1) return hits[0][1];
    return err(hits.length ? `import key ${tok} is overloaded; use its index` : `unknown import ${tok}`);
  };

  // ---- pass 2: bodies
  for (const { fn, names, lines } of funcs) {
    const localTypes = [...fn.params, ...fn.locals];
    const labels = new Map();
    const code = [], cleanups = [], masked = [];
    const local = (tok) => (/^\d+$/.test(tok) ? +tok : names.get(tok) ?? err(`unknown local ${tok}`));
    const target = (tok) => (/^\d+$/.test(tok) ? +tok : { label: tok, no: lineNo });
    /** Ordinal of an event kind (a case name or a number) in the event set of a local's type. */
    const eventCase = (tok, slot) => {
      if (/^\d+$/.test(tok)) return +tok;
      const t = mod.types[localTypes[slot] - 6];
      let names = null;
      if (t?.tag === TAG.TASK) names = ['Done', 'Error'];
      else if (t?.tag === TAG.SOURCE) names = mod.types[t.args[0] - 6]?.cases?.map((c) => c.name);
      else if (t?.tag === TAG.OPAQUE) names = HANDLE_EVENTS.get(t.key)?.cases.map((c) => c.name);
      if (!names) err(`local ${slot} is not an event source`);
      const at = names.indexOf(tok);
      return at >= 0 ? at : err(`this source has no event kind ${tok}; it has ${names.join(', ')}`);
    };
    /** Arms written as `local:Kind:target` or `local Kind -> target`. */
    const waitArms = (texts) => {
      code.push(['WAIT_EVENT', texts.map((t) => {
        const m = /^(\w+):([^:\s]+):(\S+)$/.exec(t) ?? /^(\w+)\s+(\S+)\s*->\s*(\S+)$/.exec(t) ?? err(`malformed wait arm "${t}"`);
        const slot = local(m[1]);
        return [slot, eventCase(m[2], slot), target(m[3])];
      })]);
    };

    for (let li = 0; li < lines.length; li++) {
      const { text: line, no } = lines[li];
      lineNo = no;
      if (line.startsWith('#')) continue;
      const lab = /^([A-Za-z_]\w*):$/.exec(line);
      if (lab) {
        if (labels.has(lab[1])) err(`duplicate label ${lab[1]}`);
        labels.set(lab[1], code.length);
        continue;
      }
      const toks = line.match(/b?"(?:[^"\\]|\\.)*"|\S+/g);
      const op = toks[0], a = toks.slice(1);
      const need = (n) => { if (a.length !== n) err(`${op} takes ${n} operand(s)`); };
      const num = (tok) => (/^\d+$/.test(tok ?? '') ? +tok : err(`${op}: expected a number, found ${tok}`));
      // .cleanup START END HANDLER: a trap from START up to END continues at HANDLER.
      // .masked START END: cancellation waits while those instructions run.
      if (op === '.cleanup') { need(3); cleanups.push(a.map(target)); continue; }
      if (op === '.masked') { need(2); masked.push(a.map(target)); continue; }

      if (op === 'CONST') {
        need(1);
        const v = a[0];
        if (v === '()') code.push(['UNIT']);
        else if (v === 'true' || v === 'false') code.push(['BOOL', v === 'true' ? 1 : 0]);
        else if (v.startsWith('b"')) code.push(['BYTES', parseBytesLiteral(v)]);
        else if (v.startsWith('"')) code.push(['STRING', json(v)]);
        else if (/^-?(0x[0-9a-fA-F]+|\d+)$/.test(v)) code.push(['INT', v.startsWith('-') ? -BigInt(v.slice(1)) : BigInt(v)]);
        else err(`CONST: not a scalar literal: ${v}`);
      } else if (op === 'WAIT_EVENT') {
        if (a.length === 1 && a[0] === '[') {
          const body = [];
          for (li++; li < lines.length && lines[li].text !== ']'; li++) body.push(lines[li].text);
          if (li === lines.length) err('unterminated WAIT_EVENT table');
          if (body.length === 0) err('empty WAIT_EVENT table');
          waitArms(body);
        } else if (a.length === 0) err('empty WAIT_EVENT table');
        else if (a.includes('->')) waitArms([a.join(' ')]);
        else waitArms(a);
      } else if (op === 'STRING') { need(1); const s = json(a[0]); if (typeof s !== 'string') err('STRING needs a JSON string'); code.push(['STRING', s]); }
      else if (op === 'BYTES') {
        need(1);
        const hex = json(a[0]);
        if (typeof hex !== 'string' || hex.length % 2 || /[^0-9a-fA-F]/.test(hex)) err('BYTES needs a quoted even-length hex string');
        code.push(['BYTES', Uint8Array.from(hex.match(/../g) ?? [], (h) => parseInt(h, 16))]);
      } else if (op === 'BOOL') { need(1); if (a[0] !== '0' && a[0] !== '1') err('BOOL takes 0 or 1'); code.push(['BOOL', +a[0]]); }
      else if (op === 'BYTE') { need(1); if (num(a[0]) > 255) err('BYTE is out of range'); code.push(['BYTE', +a[0]]); }
      else if (op === 'INT' || op === 'IADDI') { need(1); if (!/^-?\d+$/.test(a[0])) err(`${op} needs a decimal integer`); code.push([op, BigInt(a[0])]); }
      else if (op === 'INC') { need(2); if (!/^-?\d+$/.test(a[1])) err('INC needs a local and a decimal integer'); code.push([op, local(a[0]), BigInt(a[1])]); }
      else if (LOCAL_OPS.has(op)) { need(1); code.push([op, local(a[0])]); }
      else if (JUMPS.has(op)) { need(1); code.push([op, target(a[0])]); }
      else if (op === 'SWITCH') { if (a.length < 2) err('SWITCH needs a type and targets'); code.push([op, num(a[0]), a.slice(1).map(target)]); }
      else if (op === 'SELECT') { if (a.length < 3) err('SELECT needs a type, a target and cases'); code.push([op, num(a[0]), target(a[1]), a.slice(2).map((c) => { const [ord, to] = c.split(':'); return [num(ord), target(to ?? '')]; })]); }
      else if (op === 'AWAIT') { if (a.length < 2) err('AWAIT needs an import and targets'); code.push([op, importIndex(a[0], 1), a.slice(1).map(target)]); }
      else if (op === 'CALL' || op === 'SPAWN') { need(1); code.push([op, fnIndex(a[0])]); }
      else if (op === 'UV' || op === 'NATIVE') { need(1); code.push([op, importIndex(a[0], op === 'UV' ? 1 : 0)]); }
      else if (OPS[op]) { need(OPS[op].length - 1); code.push([op, ...a.map(num)]); }
      else err(`unknown instruction ${op}`);
    }

    const resolve = (t) => {
      if (typeof t === 'number') return t;
      const at = labels.get(t.label);
      if (at === undefined) err(`unknown label ${t.label}`, t.no);
      if (at >= code.length) err(`label ${t.label} is at the end of the body`, t.no);
      return at;
    };
    const resolveEnd = (t) => (typeof t !== 'number' && labels.get(t.label) === code.length ? code.length : resolve(t));
    fn.cleanups = cleanups.map(([start, end, handler]) => [resolve(start), resolveEnd(end), resolve(handler)]);
    fn.masked = masked.map(([start, end]) => [resolve(start), resolveEnd(end)]);
    for (const ins of code) {
      if (JUMPS.has(ins[0])) ins[1] = resolve(ins[1]);
      else if (ins[0] === 'SWITCH' || ins[0] === 'AWAIT') ins[2] = ins[2].map(resolve);
      else if (ins[0] === 'SELECT') { ins[2] = resolve(ins[2]); for (const arm of ins[3]) arm[1] = resolve(arm[1]); }
      else if (ins[0] === 'WAIT_EVENT') for (const arm of ins[1]) arm[2] = resolve(arm[2]);
    }
    fn.code = code;
  }
  return mod;
}

/** Render a module as assembly that `assemble` accepts. */
export function disassemble(mod) {
  const out = ['.module 0.5'];
  const J = JSON.stringify;
  for (const t of mod.types) {
    let a;
    if (t.tag === TAG.OBJECT) a = [t.tag, t.key, t.fields.map((f) => [f.name, f.type, +f.mut])];
    else if (t.tag === TAG.RECORD) a = [t.tag, t.key, t.flags, t.fields.map((f) => [f.name, f.type])];
    else if (t.tag === TAG.ENUM) a = [t.tag, t.key, t.flags, t.cases.map((c) => [c.name, c.wireTag, c.fields])];
    else if (t.tag === TAG.NEWTYPE) a = [t.tag, t.key, t.flags, t.base, mod.functions[t.validator]?.name ?? t.validator];
    else if (t.tag === TAG.OPAQUE) a = [t.tag, t.key];
    else if (t.tag === TAG.TUPLE) a = [t.tag, t.args];
    else a = [t.tag, ...t.args];
    out.push(`.type ${J(a)}`);
  }
  for (const m of mod.imports) out.push(`.import ${J([m.kind, m.key, m.params, m.result, m.pure])}`);
  for (const f of mod.functions) {
    const params = f.params.map((t, i) => [`p${i}`, t]);
    const locals = f.locals.map((t, i) => [`l${i}`, t]);
    const names = [...params, ...locals].map((x) => x[0]);
    out.push('', `.func ${MODES[f.mode]} ${f.name} ${J(params)} -> ${f.result} locals ${J(locals)}`);
    const targets = new Set();
    for (const ins of f.code) {
      if (JUMPS.has(ins[0])) targets.add(ins[1]);
      else if (ins[0] === 'SWITCH' || ins[0] === 'AWAIT') ins[2].forEach((t) => targets.add(t));
      else if (ins[0] === 'SELECT') { targets.add(ins[2]); ins[3].forEach((arm) => targets.add(arm[1])); }
      else if (ins[0] === 'WAIT_EVENT') ins[1].forEach((arm) => targets.add(arm[2]));
    }
    for (const range of [...(f.cleanups ?? []), ...(f.masked ?? [])]) range.forEach((t) => targets.add(t));
    f.code.forEach((ins, pc) => {
      if (targets.has(pc)) out.push(`L${pc}:`);
      const [op, ...a] = ins;
      let text;
      if (op === 'STRING') text = J(a[0]);
      else if (op === 'BYTES') text = J(toHex(a[0]));
      else if (LOCAL_OPS.has(op)) text = names[a[0]] ?? String(a[0]);
      else if (op === 'INC') text = `${names[a[0]] ?? a[0]} ${a[1]}`;
      else if (JUMPS.has(op)) text = `L${a[0]}`;
      else if (op === 'SWITCH' || op === 'AWAIT') text = `${a[0]} ${a[1].map((t) => `L${t}`).join(' ')}`;
      else if (op === 'SELECT') text = `${a[0]} L${a[1]} ${a[2].map(([ord, t]) => `${ord}:L${t}`).join(' ')}`;
      else if (op === 'CALL' || op === 'SPAWN') text = mod.functions[a[0]]?.name ?? String(a[0]);
      else if (op === 'WAIT_EVENT') text = a[0].map(([slot, kind, t]) => `${names[slot] ?? slot}:${kind}:L${t}`).join(' ');
      else text = a.join(' ');
      out.push(`  ${op}${text ? ' ' + text : ''}`);
    });
    if (targets.has(f.code.length)) out.push(`L${f.code.length}:`);
    for (const [start, end, handler] of f.cleanups ?? []) out.push(`  .cleanup L${start} L${end} L${handler}`);
    for (const [start, end] of f.masked ?? []) out.push(`  .masked L${start} L${end}`);
    out.push('.end');
  }
  out.push('', `.entry ${mod.functions[mod.entry]?.name ?? mod.entry}`, '');
  return out.join('\n');
}
