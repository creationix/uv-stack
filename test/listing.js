// What the tests look at inside the tools' work, read from what `uvstack` prints.
import { disassemble, uvstack, UvstackError } from '../src/index.js';

/**
 * A module's functions, from its assembly: { name, params, locals, code }, where an instruction is
 * [op, ...operands] as text, with labels and slots by number. `imports` are its operations' keys.
 */
export function listing(bytes) {
  const imports = [], functions = [];
  let fn = null;
  for (const line of disassemble(bytes).split('\n').map((l) => l.trim())) {
    const head = line.match(/^\.func (?:fn|task|pure) (\S+) (\[.*\]) -> \d+ locals (\[.*\])$/);
    if (line.startsWith('.import ')) imports.push(JSON.parse(line.slice(8))[1]);
    else if (head) {
      const [params, locals] = [head[2], head[3]].map((text) => JSON.parse(text));
      functions.push(fn = { name: head[1], params: params.map(([, type]) => type), locals: locals.map(([, type]) => type), code: [], names: new Map([...params, ...locals].map(([name], i) => [name, `${i}`])) });
    } else if (fn && /^\w+:$/.test(line)) fn.names.set(line.slice(0, -1), `${fn.code.length}`);
    else if (/^[A-Z]/.test(line)) fn.code.push(line.match(/"(?:[^"\\]|\\.)*"|\S+/g));
  }
  for (const f of functions) {
    const number = (word) => (word[0] === '"' ? word : word.split(':').map((part) => f.names.get(part) ?? part).join(':'));
    f.code = f.code.map(([op, ...operands]) => [op, ...operands.map(number)]);
    delete f.names;
  }
  return { imports, functions };
}

/** What a stage of the compiler (`tokens`, `tree`, `types` or `code`) prints for a source, in lines. */
export function stage(name, source) {
  const r = uvstack([name, 'main.uvs'], { 'main.uvs': source });
  if (r.status !== 0) throw new UvstackError(r.stderr);
  return r.stdout.split('\n').slice(0, -1);
}

/** The routines of a program, as the trees that behaviour.test.js walks: of the nodes, those it needs. */
export function routines(source) {
  const root = { depth: -1, parts: [] }, open = [root];
  for (const line of stage('tree', source)) {
    const [, indent, text] = line.match(/^( *)\d+:\d+ (.*)$/), node = { depth: indent.length, text, parts: [] };
    while (open.at(-1).depth >= node.depth) open.pop();
    open.at(-1).parts.push(node);
    open.push(node);
  }
  const isType = (n) => n.text.startsWith('type ');
  const pattern = ({ text, parts }) => {
    const [k, v] = text.split(' ');
    if (k === 'bind') return { k, name: v };
    if (k === 'case') return { k, name: v.split('.').at(-1), args: parts.map(pattern) };
    return { k: 'lit', v: expr({ text, parts }).v };
  };
  const call = ([callee, ...args]) => ({ k: 'call', callee: expr(callee), args: args.map((a) => ({ value: expr(a.parts[0]) })) });
  const expr = ({ text, parts }) => {
    const [, k, rest = ''] = text.match(/^(\S+) ?(.*)$/s), all = () => parts.map(expr);
    switch (k) {
      case 'int': return { k, v: BigInt(rest) };
      case 'bool': return { k, v: rest === 'true' };
      case 'chars': return JSON.parse(rest);
      case 'string': return { k: 'str', parts: all() };
      case 'name': return { k, name: rest };
      case 'unit': case 'break': case 'continue': return { k };
      case 'list': case 'block': return { k, items: all() };
      case 'let': return { k, binding: rest.replace(/^mut /, ''), value: expr(parts.find((p) => !isType(p))) };
      case 'assign': return { k, name: rest, value: expr(parts[0]) };
      case 'defer': return { k, call: expr(parts[0]) };
      case 'index': { const [obj, at] = all(); return { k, obj, at }; }
      case 'put': { const [obj, at, value] = all(); return { k, target: { obj, at }, value }; }
      case 'call': return call(parts);
      case 'member': return { k, name: rest, obj: expr(parts[0]) };
      case 'if': { const [cond, then, otherwise] = all(); return { k, cond, then, otherwise }; }
      case 'loop': return { k, body: expr(parts[0]) };
      case 'for': { const made = all(); return { k, name: rest, iter: made[0], by: made.length > 2 ? made[1] : null, body: made.at(-1) }; }
      case 'match': return { k, subject: expr(parts[0]), arms: parts.slice(1).map((arm) => ({ pattern: pattern(arm.parts[0]), body: expr(arm.parts[1]) })) };
      case 'unary': return { k, op: rest, value: expr(parts[0]) };
      case 'binary': { const [left, right] = all(); return { k, op: rest, left, right }; }
      case 'return': return { k, value: parts.length ? expr(parts[0]) : null };
      default: throw new Error(`a node this reader does not know: ${text}`);
    }
  };
  return root.parts.map(({ text, parts }) => ({ name: text.split(' ')[1], params: parts.filter((p) => p.text.startsWith('field ')).map((p) => ({ name: p.text.slice(6) })), body: expr(parts.at(-1)) }));
}
