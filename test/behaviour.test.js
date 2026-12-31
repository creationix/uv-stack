// What compiled programs do, against an interpreter that walks their trees.
// The two compilers are ports of each other and can share a mistake. This one
// shares only the parser with them.
import test from 'node:test';
import assert from 'node:assert/strict';
import { compile, encodeModule, CompileError } from '../src/index.js';
import { parse } from '../src/compiler/parser.js';
import { tempFile, vmSync } from './helpers.js';
import { matches } from './matches.js';

const PROGRAMS = 400;
const MAX_STEPS = 3000; // a program that takes more is only verified

// ---- random programs, heavy on defers, loops, jumps and one array

function generator(seed) {
  const random = (n) => { // mulberry32
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  const pick = (choices) => choices[random(choices.length)];
  const oneOf = (...makers) => pick(makers)();
  const several = (n, make) => Array.from({ length: random(n) }, make).join('; ');
  let names = 0;
  let helper = 3; // which of h0, h1 and h2 is being made, or 3 for the program itself

  const known = (vars, type, otherwise) => {
    const all = vars.filter((v) => v.type === type);
    return all.length ? pick(all).name : otherwise;
  };
  const int = (vars, depth = 0) => {
    const inner = () => int(vars, depth + 1);
    const simple = [() => `${random(4)}`, () => known(vars, 'Int', '1'), () => known(vars, 'Int', '2')];
    if (depth === 3) return oneOf(...simple);
    const call = () => `h${random(helper)}(${inner()}, ${inner()}, ${bool(vars, depth + 1)})`;
    const own = helper < 3 ? [() => `if ${bool(vars, depth + 1)} { ${inner()} } else { return ${inner()} }`] : [
      () => `if ${bool(vars, depth + 1)} { ${inner()} } else { ${pick([inner(), 'return'])} }`,
      () => `w(${inner()})`,
      () => `{ defer u(${inner()}); ${inner()} }`,
      () => `ar[${place(vars, depth)}]`,
      () => `at(ar, ${place(vars, depth)})`,
      () => `[${inner()}, ${inner()}][${place(vars, depth)}]`,
      () => `there([${inner()}, ${inner()}], ${int(vars, 3)})`,
      () => pick(['ar.len()', `grow(ar, ${inner()})`]),
      () => `match maybe(${inner()}) { Some(q) => (q + ${inner()}); None => ${inner()} }`,
    ];
    if (helper > 0) own.push(call, call);
    if (helper < 3) return oneOf(...simple, ...own, () => `(${inner()} ${pick('+-*')} ${inner()})`);
    return oneOf(...simple, ...own,
      () => `(${inner()} ${pick('+-*')} ${inner()})`,
      () => `match o { Some(${random(3)}) => ${inner()}; Some(q) => q; None => ${inner()} }`);
  };
  /** Where to look in a list or an array: mostly there, as a program that stops at once tests little. */
  const place = (vars, depth) => (random(5) ? pick(['0', '1', '(ar.len() - 1)']) : int(vars, depth + 1));
  const bool = (vars, depth = 0) => {
    const inner = () => bool(vars, depth + 1);
    const simple = [() => pick(['true', 'false']), () => known(vars, 'Bool', 'true'),
      () => `${int(vars, 3)} ${pick(['<', '>', '==', '!=', '<=', '>='])} ${int(vars, 3)}`];
    if (depth === 3) return oneOf(...simple);
    return oneOf(...simple, () => `(${inner()} ${pick(['&&', '||'])} ${inner()})`, () => `!(${inner()})`);
  };
  const statement = (vars, depth, inLoop) => {
    const inner = (loops = inLoop) => block(vars, depth + 1, loops);
    const choices = [
      () => {
        const type = pick(['Int', 'Int', 'Bool']), name = `v${names++}`, mutable = random(2) === 1;
        const text = `let ${mutable ? 'mut ' : ''}${name} = ${type === 'Int' ? int(vars) : bool(vars)}`;
        vars.push({ name, type, mutable });
        return text;
      },
      () => {
        const all = vars.filter((v) => v.mutable);
        if (!all.length) return 'u(5)';
        const to = pick(all);
        return `${to.name} = ${to.type === 'Int' ? int(vars) : bool(vars)}`;
      },
      () => `u(${int(vars)})`,
      () => `ar.push(${int(vars)})`,
      () => `ar[${place(vars, 1)}] = ${int(vars)}`,
      () => pick(['ar.pop();', 'match ar.pop() { Some(q) => u(q); None => z() }']),
      () => pick(['p()', '()', 'z()', '1', 'exit(1)']),
      () => `print(either(${bool(vars)}, "x", either(${bool(vars)}, "y\\(${int(vars, 2)})", "z")))`,
      () => `defer ${pick(['u', 'g'])}(${int(vars, 2)})`,
      () => pick(['defer z()', 'defer print("s")']),
      () => (inLoop ? pick(['break', 'continue']) : 'return'),
    ];
    if (inLoop) choices.push(() => `if ${bool(vars)} { ${pick(['break', 'continue', 'return'])} }`);
    if (depth < 3) {
      choices.push(() => `if ${bool(vars)} ${inner()}`, () => `if ${bool(vars)} ${inner()} else ${inner()}`,
        () => `loop ${inner(true)}`, () => inner(), () => `for x${names++} in ${pick(['[1, 2]', '[1, 2, 3]', '3', '4', '0', '-1', 'ar', 'ar'])}${pick(['', '', ' by 2', ' by -1', ' by -2'])} ${inner(true)}`);
    }
    return oneOf(...choices);
  };
  const block = (outer, depth, inLoop) => {
    const vars = [...outer];
    return `{ ${several(depth ? 4 : 7, () => statement(vars, depth, inLoop))} }`;
  };
  // Small enough, often, for the VM to put the body where the call is.
  const small = (n) => {
    helper = n;
    const vars = [{ name: 'a', type: 'Int' }, { name: 'b', type: 'Int' }, { name: 'c', type: 'Bool' }];
    const body = oneOf(() => int(vars, 1), () => int(vars, 2), () => {
      const first = int(vars, 2), more = [...vars, { name: 'm', type: 'Int' }];
      return `let mut m = ${first}; if ${bool(more, 2)} { m = ${int(more, 2)} }; ${int(more, 2)}`;
    });
    return `fn h${n}(a: Int, b: Int, c: Bool) -> Int { ${body} }`;
  };
  return () => {
    names = 0;
    const helpers = [0, 1, 2].map(small);
    helper = 3;
    return `${block([{ name: 'a', type: 'Int' }], 0, false)}\n${helpers.join('\n')}`;
  };
}

const around = (body) => `fn u(a: Int) -> Unit { print("u\\(a)") }
fn z() -> Unit { print("z") }
fn g(a: Int) -> Unit { print("g\\(a)") }
fn either(c: Bool, s: String, t: String) -> String { if c { t } else { s } }
fn maybe(a: Int) -> Option<Int> { if a > 1 { Some(a) } else { None } }
task p() -> Unit { print("p") }
task w(a: Int) -> Int { print("w\\(a)"); a }
task main() -> Unit { f(0, None); print("-"); f(1, Some(0)); print("-"); f(2, Some(1)); print("-"); f(3, Some(2)); print("end") }
fn at(xs: Array<Int>, i: Int) -> Int { xs[i] }
fn there(xs: List<Int>, i: Int) -> Int { if i < xs.len() { if i >= 0 { xs[i] } else { -1 } } else { -2 } }
fn grow(xs: Array<Int>, x: Int) -> Int { xs.push(x); xs.len() }
task f(a: Int, o: Option<Int>) -> Unit { let ar = Array.from_list([a, 5, 6]); run(a, o, ar); for x in ar { u(x) } }
task run(a: Int, o: Option<Int>, ar: Array<Int>) -> Unit ${body}
`;

// ---- the interpreter

class TooLong extends Error {}
/** Thrown by `break`, `continue`, `return`, `exit` and an index that finds nothing. */
class Leave { constructor(how, value) { this.how = how; this.value = value; } }

const BINARY = {
  '+': (a, b) => a + b, '-': (a, b) => a - b, '*': (a, b) => a * b, '==': (a, b) => a === b, '!=': (a, b) => a !== b,
  '<': (a, b) => a < b, '>': (a, b) => a > b, '<=': (a, b) => a <= b, '>=': (a, b) => a >= b,
};

/** The places that a `for` over some items, or up to a number, visits when it moves by `by`. */
function visited(over, by) {
  const length = Array.isArray(over) ? over.length : Math.max(0, Number(over));
  const all = Array.from({ length }, (_, i) => [BigInt(i), over]);
  return (by < 0n ? all.toReversed() : all).filter((_, i) => i % Math.abs(Number(by)) === 0);
}

/** What a program prints, and its exit status. */
function interpret(declarations) {
  const routines = new Map(declarations.map((d) => [d.name, d]));
  const printed = [];
  let steps = 0;
  const step = () => { if (++steps > MAX_STEPS) throw new TooLong(); };
  const scope = (outer) => ({ outer, vars: new Map(), defers: [] });
  const holding = (env, name) => { while (!env.vars.has(name)) env = env.outer; return env.vars; };

  const call = (name, args) => {
    if (name === 'Some') return { some: args[0] };
    if (name === 'print') { printed.push(`${args[0]}\n`); return null; }
    if (name === 'exit') throw new Leave('exit', args[0]);
    const { params, body } = routines.get(name), env = scope(null);
    params.forEach((p, i) => env.vars.set(p.name, args[i]));
    try { return evaluate(body, env); } catch (e) { if (e.how === 'return') return e.value; throw e; }
  };
  /** Run `body` in a scope of its own, and what it deferred however it ends. */
  const scoped = (outer, body) => {
    const env = scope(outer);
    let ended = true;
    try { return body(env); } catch (e) { ended = !(e instanceof TooLong); throw e; } finally {
      if (ended) for (const [name, args] of env.defers.reverse()) call(name, args);
    }
  };
  /** Run a loop's body: false if it is left with `break`. */
  const pass = (body) => {
    try { body(); } catch (e) { if (e.how === 'break') return false; if (e.how !== 'continue') throw e; }
    return true;
  };
  const at = (items, i) => { if (i < 0n || i >= items.length) throw new Leave('exit', 70n); return Number(i); };
  const method = (items, name, given) => {
    switch (name) {
      case 'from_list': return [...given[0]];
      case 'push': items.push(given[0]); return null;
      case 'pop': return items.length ? { some: items.pop() } : {};
      case 'len': return BigInt(items.length);
      default: throw new Error(`method ${name}`);
    }
  };
  const matches = (pattern, value, env) => {
    switch (pattern.k) {
      case 'bind': env.vars.set(pattern.name, value); return true;
      case 'lit': return pattern.v === value;
      case 'case': return pattern.name === 'None' ? !('some' in value) : 'some' in value && matches(pattern.args[0], value.some, env);
      default: throw new Error(`pattern ${pattern.k}`);
    }
  };
  const evaluate = (n, env) => {
    step();
    const value = (x) => evaluate(x, env);
    const args = (c) => c.args.map((a) => value(a.value));
    switch (n.k) {
      case 'int': case 'bool': return n.v;
      case 'unit': return null;
      case 'str': return n.parts.map((part) => (typeof part === 'string' ? part : `${value(part)}`)).join('');
      case 'name': return n.name === 'None' ? {} : holding(env, n.name).get(n.name);
      case 'list': return n.items.map(value);
      case 'block': return scoped(env, (inner) => n.items.reduce((_, item) => evaluate(item, inner), null));
      case 'let': env.vars.set(n.binding, value(n.value)); return null;
      case 'assign': { const v = value(n.value); holding(env, n.name).set(n.name, v); return null; }
      case 'defer': env.defers.push([n.call.callee.name, args(n.call)]); return null;
      case 'index': { const items = value(n.obj); return items[at(items, value(n.at))]; }
      case 'put': { // where it goes is only looked at once the value is known
        const items = value(n.target.obj), i = value(n.target.at), v = value(n.value);
        items[at(items, i)] = v;
        return null;
      }
      case 'call': {
        const { k, name, obj } = n.callee;
        return k === 'member' ? method(obj.name === 'Array' ? null : value(obj), name, args(n)) : call(name, args(n));
      }
      case 'if': return value(n.cond) ? value(n.then) : n.otherwise ? value(n.otherwise) : null;
      case 'loop': while (pass(() => value(n.body))) step(); return null;
      case 'for':
        for (const [i, over] of visited(value(n.iter), n.by?.v ?? 1n)) {
          const x = Array.isArray(over) ? over[at(over, i)] : i;
          if (!pass(() => scoped(env, (inner) => { inner.vars.set(n.name, x); evaluate(n.body, inner); }))) break;
        }
        return null;
      case 'match': {
        const subject = value(n.subject);
        for (const arm of n.arms) {
          const inner = scope(env);
          if (matches(arm.pattern, subject, inner)) return evaluate(arm.body, inner);
        }
        throw new Error('no arm matches');
      }
      case 'unary': return n.op === '!' ? !value(n.value) : -value(n.value);
      case 'binary': {
        const left = value(n.left);
        if (n.op === '&&') return left && value(n.right);
        if (n.op === '||') return left || value(n.right);
        const made = BINARY[n.op](left, value(n.right));
        if (typeof made === 'bigint' && BigInt.asIntN(62, made) !== made) throw new TooLong(); // it could overflow
        return made;
      }
      case 'break': case 'continue': throw new Leave(n.k);
      case 'return': throw new Leave('return', n.value ? value(n.value) : null);
      default: throw new Error(`expression ${n.k}`);
    }
  };
  let status = 0;
  try { call('main', []); } catch (e) { if (e.how !== 'exit') throw e; status = Number(e.value); }
  return { status, stdout: printed.join('') };
}

test('random programs do what an interpreter of their source does', { timeout: 120000 }, () => {
  const seed = +(process.env.UVSTACK_TEST_SEED || 1);
  const next = generator(seed);
  const run = (module, ...options) => vmSync([...options, tempFile(module)]);
  let ran = 0;
  for (let i = 0; i < PROGRAMS; i++) {
    const body = next(), source = around(body), told = `seed ${seed}, program ${i}: ${body}`;
    let module;
    try { module = encodeModule(compile(source)); } catch (e) { if (e instanceof CompileError) continue; throw e; }
    let expected = null;
    try { expected = interpret(parse(source)); } catch (e) { if (!(e instanceof TooLong)) throw e; }
    if (expected) {
      const { status, stdout, stderr } = run(module);
      assert.deepEqual({ status, stdout }, expected, `${told}\n${stderr}`);
      ran++;
    } else {
      const { status, stderr } = run(module, '--check');
      assert.equal(status, 0, `${told}\n${stderr}`);
    }
  }
  assert.ok(ran > PROGRAMS / 2, `only ${ran} of ${PROGRAMS} programs ran`);
});

test('a random match takes the first arm that fits, and binds what it names', { timeout: 120000 }, () => {
  const seed = +(process.env.UVSTACK_TEST_SEED || 1);
  for (let i = 0; i < 6; i++) {
    const { source, expected } = matches(seed * 100 + i, 40);
    const { status, stdout, stderr } = vmSync([tempFile(encodeModule(compile(source)))]);
    assert.equal(status, 0, stderr);
    const got = stdout.split('\n').slice(0, -1);
    const wrong = expected.findIndex((line, k) => line !== got[k]);
    if (wrong >= 0 || got.length !== expected.length) {
      const call = source.slice(source.indexOf('task main')).split('\n')[wrong + 1];
      assert.fail(`seed ${seed}: ${call} gave ${got[wrong]}, not ${expected[wrong]}\n${source.match(new RegExp(`fn ${call?.match(/m\\d+/)?.[0]}\\(.*`))?.[0]}`);
    }
  }
});
