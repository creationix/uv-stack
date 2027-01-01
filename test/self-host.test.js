// The compiler written in UVStack (compiler/uvstack.uvs) against the one in JS.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { once } from 'node:events';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { lex, CompileError } from '../src/compiler/lexer.js';
import { parse } from '../src/compiler/parser.js';
import { Compiler, FnGen } from '../src/compiler/compile.js';
import { show } from '../src/types.js';
import { CATALOG } from '../src/std.js';
import { compile, decodeModule, disassemble, encodeModule, pack } from '../src/index.js';
import { build, tempFile, vmSync, VM_PATH } from './helpers.js';
import { matches } from './matches.js';
import { golden } from './golden.js';
const keep = golden('compiler');
const raw = (r) => (Array.isArray(r) ? r.join('\n') : `error: ${r}`);

const root = fileURLToPath(new URL('..', import.meta.url));
const SELF = path.join(root, 'compiler/uvstack.uvs');
const compiler = tempFile(build(fs.readFileSync(SELF, 'utf8')));

const CASE = { id: 'Id', kw: 'Keyword', op: 'Op', nl: 'Newline', eof: 'Eof' };

/** A token of the JS lexer, as the other prints it. */
function printed({ t, v, line, col }) {
  let tok;
  if (t === 'int') tok = { Number: v };
  else if (t === 'bytes') tok = { Data: Buffer.from(v).toString('base64') };
  else if (t === 'str') tok = { Text: v.map((part) => (typeof part === 'string' ? { Chars: part } : { Code: part.map(printed) })) };
  else tok = t === 'nl' || t === 'eof' ? CASE[t] : { [CASE[t]]: v };
  return { tok, pos: { line: String(line), col: String(col) } };
}

/** The result of `make`, or the message of the error it finds in the source. */
function orError(make) {
  try { return make(); } catch (e) {
    if (!(e instanceof CompileError)) throw e;
    return e.message;
  }
}

/** What the compiler says is wrong, without the file's name. */
const refusal = (r) => r.stderr.slice(0, -1).replace(/^.*?\.uvsb?: ?/, '');

/** Run the UVStack compiler: its lines of output, or its error. */
function inUvs(command, source) {
  const r = vmSync([compiler, command, tempFile(source, 'uvs')]);
  if (r.status === 1) return refusal(r);
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.split('\n').slice(0, -1);
}

function sameTokens(source, message) {
  let theirs = inUvs('tokens', source); const was = raw(theirs);
  // A number is printed as it was written, since it may not fit an Int.
  if (Array.isArray(theirs)) theirs = theirs.map((line) => JSON.parse(line, (key, v) => (key === 'Number' ? BigInt(v) : v)));
  assert.deepEqual(theirs, orError(() => lex(source).map(printed)), message); keep('tokens', source, was);
}

/** The JS parser's tree as the other prints it: a node to a line, its parts below it. */
function treeLines(decls) {
  const out = [];
  const show = (depth, pos, what, ...parts) => {
    out.push(`${' '.repeat(depth)}${pos.line}:${pos.col} ${what}`);
    for (const part of parts.flat()) if (part) part(depth + 1);
  };
  const node = (pos, what, ...parts) => (depth) => show(depth, pos, what, ...parts);
  const literal = (kind, v, pos) => node(pos, kind === 'str' ? `chars ${JSON.stringify(v)}` : kind === 'bytes' ? `bytes "${Buffer.from(v).toString('base64')}"` : `${kind} ${v}`);
  const type = (t) => t && (t.k === 'pair' ? node(t.pos, 'type (,)', type(t.a), type(t.b)) : node(t.pos, `type ${t.name}`, t.args.map(type)));
  const field = (f) => node(f.pos, `field ${f.name}`, type(f.type));
  const pattern = (p) => {
    switch (p.k) {
      case 'lit': return literal(p.lit, p.v, p.pos);
      case 'tuple': return node(p.pos, 'pair', p.args.map(pattern));
      case 'case': return node(p.pos, `case ${p.qualifier ? `${p.qualifier}.` : ''}${p.name}`, p.args.map(pattern));
      default: return node(p.pos, p.k === 'bind' ? `bind ${p.name}` : p.k);
    }
  };
  const expr = (e) => {
    if (!e) return null;
    const { pos } = e;
    switch (e.k) {
      case 'int': case 'bytes': case 'bool': return literal(e.k, e.v, pos);
      case 'str': return node(pos, 'string', e.parts.map((part) => (typeof part === 'string' ? literal('str', part, pos) : expr(part))));
      case 'pair': return node(pos, 'pair', expr(e.a), expr(e.b));
      case 'list': return node(pos, 'list', e.items.map(expr));
      case 'name': return node(pos, `name ${e.name}${e.targs ? ' <>' : ''}`, (e.targs ?? []).map(type));
      case 'member': return node(pos, `member ${e.name}`, expr(e.obj));
      case 'call': return node(pos, 'call', expr(e.callee), e.args.map((a) => node(pos, a.name ? `arg ${a.name}` : 'arg', expr(a.value))));
      case 'try': return node(pos, 'try', expr(e.value));
      case 'unary': return node(pos, `unary ${e.op}`, expr(e.value));
      case 'binary': return node(pos, `binary ${e.op}`, expr(e.left), expr(e.right));
      case 'block': return node(pos, e.discard ? 'block discard' : 'block', e.items.map(expr));
      case 'let': return node(pos, `let ${e.mut ? 'mut ' : ''}${e.binding}`, type(e.type), expr(e.value));
      case 'assign': return node(pos, `assign ${e.name}`, expr(e.value));
      case 'index': return node(pos, 'index', expr(e.obj), expr(e.at));
      case 'put': if (e.target.k === 'member') return node(pos, `replace ${e.target.name}`, expr(e.target.obj), expr(e.value));
        return node(pos, 'put', expr(e.target.obj), expr(e.target.at), expr(e.value));
      case 'defer': case 'spawn': return node(pos, e.k, expr(e.call));
      case 'if': return node(pos, 'if', expr(e.cond), expr(e.then), expr(e.otherwise));
      case 'loop': return node(pos, 'loop', expr(e.body));
      case 'for': return node(pos, `for ${e.name}`, expr(e.iter), expr(e.by), expr(e.body));
      case 'match': return node(pos, 'match', expr(e.subject), e.arms.map((a) => node(a.pos, 'arm', pattern(a.pattern), expr(a.body))));
      case 'wait': return node(pos, 'wait', e.arms.map((a) => node(a.pos, `arm ${a.source}.${a.kind}${a.binding ? `(${a.binding})` : ''}`, expr(a.body))));
      case 'return': return node(pos, 'return', expr(e.value));
      case 'unit': case 'break': case 'continue': return node(pos, e.k);
      default: throw new Error(`a node this test does not know: ${e.k}`);
    }
  };
  for (const d of decls) {
    const head = `${d.k === 'routine' ? (d.task ? 'task' : 'fn') : d.k} ${d.name}${d.wire ? ' wire' : ''}`;
    if (d.k === 'enum') show(0, d.pos, head, d.variants.map((v) => node(v.pos, `case ${v.name}${v.tag === null ? '' : ` = ${v.tag}`}`, v.fields.map(type))));
    else if (d.k === 'record') show(0, d.pos, head, d.fields.map(field));
    else if (d.k === 'object') show(0, d.pos, head, d.fields.map((f) => node(f.pos, `${f.mut ? 'mut ' : ''}field ${f.name}`, type(f.type))));
    else if (d.k === 'newtype') show(0, d.pos, `${head} where ${d.pred}`, type(d.base));
    else show(0, d.pos, head, d.params.map(field), type(d.ret), expr(d.body));
  }
  return out;
}

function sameTree(source, message) {
  let theirs = inUvs('tree', source);
  const plain = (_, before, sign, digits) => `${before}${sign}${BigInt(digits)}`;
  if (Array.isArray(theirs)) theirs = theirs.map((line) => line.replace(/^( *\d+:\d+ (?:int|case \w+ =) )(-?)(\w+)$/, plain));
  assert.deepEqual(theirs, orError(() => treeLines(parse(source))), message); keep('tree', source, raw(theirs));
}

/** What the JS compiler resolves a program's declarations to, as the other prints it. */
function typeLines(decls) {
  const c = new Compiler(decls, 'app', CATALOG);
  c.declare();
  const out = [...c.userTypes.values()].map((ty) => `type ${ty.key}${ty.recursive ? ' recursive' : ''}`);
  for (const [name, r] of c.routines) {
    for (const ty of [...r.params, r.ret]) c.b.tid(ty);
    out.push(`${['fn', 'task', 'pure'][r.mode]} ${name}(${r.params.map(show)}) -> ${r.never ? '!' : show(r.ret)}`);
  }
  for (const ty of c.userTypes.values()) c.b.tid(ty);
  return [...out, ...tableLines(c)];
}

/** The type table of the module a compiler has made. */
function tableLines(c) {
  const line = (d) => {
    const head = `${d.key} ${!!d.flags}`;
    if (d.tag === 0x1d) return ['object', d.key, ...d.fields.map((f) => `${f.mut ? 'mut ' : ''}${f.name}:${f.type}`)].join(' ');
    if (d.fields) return `record ${[head, ...d.fields.map((f) => `${f.name}:${f.type}`)].join(' ')}`;
    if (d.cases) return `enum ${[head, ...d.cases.map((v) => `${v.name}=${v.wireTag}(${v.fields})`)].join(' ')}`;
    if (d.args) return `${d.tag} ${d.args}`;
    return 'validator' in d ? `newtype ${head} ${d.validator}` : `opaque ${d.key}`;
  };
  return c.b.mod.types.map((d, i) => `${i + 6} ${line(d)}`);
}

/** The code the JS compiler generates, before its optimising passes. */
function codeLines(decls) {
  const c = new Compiler(decls, 'app', CATALOG);
  c.declare();
  const functions = [...c.routines.values()].map((r) => new FnGen(c, r).lower());
  for (const ty of c.userTypes.values()) c.b.tid(ty);
  const operand = (v) => (v instanceof Uint8Array ? `"${Buffer.from(v).toString('base64')}"` : typeof v === 'string' ? JSON.stringify(v) : `${v}`);
  const text = ([op, ...rest]) => [op, ...(op === 'WAIT_EVENT' ? rest[0].map(([slot, kind, to]) => `${slot}.${kind}:${to}`) : op === 'SELECT' ? [rest[0], rest[1], ...rest[2].map((arm) => arm.join(':'))] : rest.map(operand))].join(' ');
  const out = functions.flatMap((f) => [
    `function ${f.name} ${f.mode} ${f.params} ${f.result} ${f.types}`,
    ...f.cleanups.map((range) => ` cleanup ${range.join(' ')}`), ...f.masked.map((range) => ` masked ${range.join(' ')}`),
    ...f.code.map((ins, i) => ` ${i} ${text(ins)}`),
  ]);
  for (const m of c.b.mod.imports) out.push(`import ${m.kind === 1} ${m.key}(${m.params}) ${m.result} ${!!m.pure}`);
  return [...out, ...tableLines(c)];
}

const sameTypes = (source, message) => { const r = inUvs('types', source); assert.deepEqual(r, orError(() => typeLines(parse(source))), message); keep('types', source, raw(r)); };

const sameCode = (source, message) => { const r = inUvs('code', source); assert.deepEqual(r, orError(() => codeLines(parse(source))), message); keep('code', source, raw(r)); };

/** Both compilers make the same module, byte for byte. */
function sameModule(source, message) {
  const out = tempFile('');
  const r = vmSync([compiler, 'emit', tempFile(source, 'uvs'), out]);
  const [ours, theirs] = [orError(() => encodeModule(compile(source))), r.status === 0 ? fs.readFileSync(out) : refusal(r)];
  if (typeof ours === 'string' || typeof theirs === 'string') { assert.deepEqual(theirs, ours, message); return keep('module', source, `error: ${ours}`); }
  if (!theirs.equals(ours)) assert.deepEqual(decodeModule(new Uint8Array(theirs)), decodeModule(ours), message); // says where they differ
  assert.ok(theirs.equals(ours), message); keep('module', source, theirs.toString('hex'));
}

const programs = ['bench', 'compiler', 'examples'].flatMap((dir) =>
  fs.readdirSync(path.join(root, dir), { recursive: true }).filter((f) => f.endsWith('.uvs')).map((f) => path.join(dir, f)));

test('both compilers read every program in the repository alike, their own included', () => {
  assert.ok(programs.length > 20 && programs.includes('compiler/uvstack.uvs'));
  for (const file of programs) {
    const source = fs.readFileSync(path.join(root, file), 'utf8');
    sameTokens(source, file);
    sameTree(source, file);
    sameTypes(source, file);
    sameCode(source, file);
    sameModule(source, file);
  }
});

test('both lexers read the odd corners alike', () => {
  const sources = [
    '', '\n\n', ' \t\r\n x', '// only a comment', 'a // to the end\nb', 'a\n\n\n// between\n\nb\n',
    // newlines: inside brackets, after an operator, and after `>`
    'f(\n1,\n[\n2\n]\n)\n{\n3\n}\n', 'a +\nb ->\nc >\nd ;\ne ?\nf', '(\n{\n(\n)\n}\n)\n', ')\n]\n}\na',
    // punctuation takes its longest match
    'a->b=>c==d!=e<=f>=g&&h||i', '===', '<=>', '!!=', '--1', '.,:;(){}[]?@',
    // numbers
    '0 007 0x0 0xFf 1_000 0x1_f 9223372036854775808 99999999999999999999999999',
    // words
    '_ _a b b1 fn fnn true Task b"" ab""',
    // strings
    '"" "a" "\\\\ \\" \\n \\r \\t \\0" "\\u{0} \\u{7f} \\u{80} \\u{7ff} \\u{800} \\u{ffff} \\u{10000} \\u{10FFFF}"',
    '"é" x "日本" x "😀" x // 😀\n"\\u{1f600}😀é" y',
    // interpolation, with its positions
    '"\\(a)"', '"x\\(a)y\\(b + 1)z"', '"\\(f("a)", (1)))" x', '"\\("in \\("deeper")")"', '"é😀\\( é )"', '"é😀\\( a )" b',
    '"\\(a // "\n//" )" b', '"\\()"',
    // bytes
    'b"" b"az ~" b"\\x00\\xFf\\\\\\"\\n\\r\\t\\0"',
    // errors
    '&', 'a | b', '#', '\u0001', 'x\n  é', '😀', '\ufeffa', '\u007f', "'a'",
    '1a', '1_', '1__2', '0x', '0xg', '0x_1', '0x1_', '0X1', '12_x', '1.5e3',
    '"', '"abc', '"abc\n"', '"abc\\', '"\\q"', '"\\é"', '  "a\\😀"', '"\\x41"', '"\\\n"',
    '"\\u"', '"\\u{}"', '"\\u{1234567}"', '"\\u{110000}"', '"\\u{d800}"', '"\\u{dfff}"', '"\\u{12"', '"\\u{1g}"', '"\\u1234"',
    '"\\(a', '"\\(a"', '"\\(a\n)"', '"\\("a', '"\\("a\\', '"ab\\(1x)"', '"é\\("\\q")"', '"a\\(b))"',
    'b"', 'b"a\n"', 'b"é"', 'b"a\tb"', 'b"\\u{41}"', 'b"\\x4"', 'b"\\xg0"', 'b"ab\\', 'b"\\(a)"', 'b"\u007f"',
  ];
  for (const source of sources) sameTokens(source, JSON.stringify(source));
});

test('both parsers read the odd corners alike', () => {
  const declarations = [
    '', ';\n;', 'enum A {}', 'enum A { ; B ; C(Int) = 1\n\nD(Int, (A, B)) = 0x1f\n}\n', '@wire\nenum A { B = 1 }', 'record R {}',
    'record R { a: Int; b: List<Map<Int,\n ()>,>\n c: () }', '@wire newtype N(String) where ok', 'fn f() -> Unit {}; task g(a: Int, b: B,) -> (A, B) { a }',
    'object O { mut a: Int; b: O\n mut c: Int }', 'object O {}',
    // errors
    'object', 'object O { mut }', 'object O { mut mut a: Int }', 'object O { let a: Int }', 'record R { a: Int; mut b: Int }', '@wire object O { a: Int }',
    'x', '5', '"s"', 'b"s"', '@', '@x enum A {}', '@wire fn f() -> Unit {}', 'enum {}', 'enum A', 'enum A { 1 }', 'enum A { B = x }', 'enum A { B C }',
    'enum A { B(Int }', 'record R { a }', 'record R { a: 1 }', 'record R { a: (Int) }', 'record R { a: Int, b: Int }', 'newtype N(String)',
    'newtype N String where a', 'newtype N(String) where 1', 'fn', 'fn f', 'fn f()', 'fn f() -> {}', 'fn f(a) -> A {}', 'fn f(a: A b: B) -> A {}',
    'fn f() -> A {} fn g() -> A {}', 'fn f() -> A {', 'enum A {} x',
  ];
  const bodies = [
    '1 + 2 * 3 - 4 % 5 / 6', 'a || b && c == d < e + f', '!a.b(-c)?.d', '- - 1', '!-x()', 'a +\n\nb', 'a\n+ b', '(1, 2)', '((1))', '()', '[]', '[1,\n2,\n]',
    'f(a = 1, b, c = d == e,)', 'f(\n)', 'process.spawn("x").if', 'Map<Int, String>.new()', 'A < B', 'A < B > (c)', 'A<B>(c)', 'A<B, C', 'A<1>.x', 'a<B>.c', 'A<B>', 'f(A<B>)', 'A<B> + c', 'A<B>\n.c()',
    '"a\\(b)c\\("d\\(e)")"', '"\\(a b)"', '"\\()"', '"\\(1 +)"', 'b"x"', '0x10', 'true; false', 'a;', 'a;;', 'a\n;\n', '{ a; }', '{}',
    'a.b = c', 'a.b.c = d.e = f', 'a().b = c', 'a[1].b = c', 'a.b[1] = c', '(a.b) = c', 'a.b() = c', 'a?.b =\nc', 'a.b = ', 'f(a.b = c)', 'match a { x => a.b = c }',
    'let a = 1', 'let mut a: Int = 1', 'let (a, b) = c', 'let (a, b): (A, B) = c', 'a = b', 'a = b = c', 'a == b', 'defer a.close()', 'spawn f(1)?',
    'if a { b }', 'if a { b } else { c }', 'if a { b }\n\nelse if c { d }\nelse { e }', 'if a { b }\n\nc', 'loop { break; continue }', 'for x in xs { x }',
    'return', 'return 1', 'return; 1', 'f(return, [return])', '{ return }', '(return)', 'match a { }', 'match a { A => 1; B.C(x, _,) =>\n 2\n _ => 3 }',
    'match a { () => 1; (1, -2) => 2; -0x10 => 3; "s" => 4; b"s" => 5; true => 6; false => 7; x => 8; ("", _) => 9 }',
    'wait { a.B => 1; c.D(e) => 2; f.G(_) =>\n 3 }',
    // errors
    'a b', '1 +', '+ 1', 'a == b == c', 'a < b >= c', '(a == b) == c', '(1, 2, 3)', '(1', '[1 2]', '[1', 'f(1 2)', 'f(', 'a.', 'a.1', 'a.\nb', '#', 'in', 'else', 'let', 'let 1', 'let a',
    'let (a) = b', 'let (a, 1) = b', 'let mut = 1', 'defer', 'if a', 'if a b', 'if a { b } else c', 'loop', 'for 1 in a {}', 'for a of b {}', 'match', 'match a', 'match a { 1 }',
    'match a { + => 1 }', 'match a { -x => 1 }', 'match a { "\\(b)" => 1 }', 'match a { "a\\(b)" => 1 }', 'match a { a.b => 1 }', 'match a { a.B => 1 }', 'match a { A.1 => 1 }',
    'match a { (b) => 1 }', 'match a { A(b => 1 }', 'match a { fn => 1 }', 'match a { 1 => 2, 3 => 4 }', 'wait {}', 'wait { a => 1 }', 'wait { a.B(1) => 1 }', 'wait { a.B(b, c) => 1 }',
    'wait { a.B }', 'spawn', '1 "s"', '1 b"s"', '1 2', 'x fn', '}',
  ];
  for (const source of [...declarations, ...bodies.map((body) => `fn f() -> Unit { ${body} }`)]) sameTree(source, JSON.stringify(source));
});

test('both compilers resolve and refuse the same declarations', () => {
  const main = 'task main() -> Unit {}\n', ok = 'fn ok(s: String) -> Bool { true }\n';
  const pairs = ['enum P0 { A }', ...Array.from({ length: 12 }, (_, i) => `record P${i + 1} { a: (P${i}, P${i}) }`)].join('\n');
  const nested = Array.from({ length: 9 }).reduce((t) => `(${t}, ${t})`, 'Map<String, List<Int>>');
  const sources = [
    // what a program must have
    '', 'fn main() -> Unit {}', 'task main(a: Int) -> Unit {}', 'task main() -> Int { 1 }', 'task main() -> Never { exit(0) }', 'fn main() -> Never { exit(0) }', main + main, main,
    main + 'record A {}\nenum A { B }', main + 'record main {}', main + 'record List {}', main + 'record Int {}', main + 'record Error {}', main + 'enum TcpStream { A }',
    main + 'record toString { constructor: Int }\nfn valueOf(a: toString) -> Unit {}', main + 'fn f(a: constructor) -> Unit {}', main + 'fn f(a: A<toString>) -> Unit {}',
    // type expressions
    main + `fn f(a: Option<Int>, b: Result<Bytes, Error>, c: Map<(Int, String), Set<Byte>>, d: (Bool, ())) -> List<List<String>> { [] }`,
    main + 'fn f(a: TcpStream, b: Source<ReadEvent>, c: Task<Endpoint>, d: Datagram) -> OpenMode { Read }', main + 'fn f() -> Never { exit(1) }',
    main + 'fn f() -> Never<Int> { 1 }', main + 'fn f(a: Never) -> Unit {}', main + 'fn f(a: Int<Int>) -> Unit {}', main + 'fn f(a: List) -> Unit {}', main + 'fn f(a: List<Int, Int>) -> Unit {}',
    main + 'fn f(a: Map<Nope>) -> Unit {}', main + 'fn f(a: Map<Nope, Int>) -> Unit {}', main + 'fn f(a: Nope<Int>) -> Unit {}', main + 'fn f(a: Source<Int>) -> Unit {}', main + 'fn f(a: Source<Option<Int>>) -> Unit {}',
    main + 'enum E { A }\nfn f(a: Source<E>) -> Unit {}',
    // keys
    main + 'fn f(a: Set<List<Int>>) -> Unit {}', main + 'fn f(a: Map<TcpStream, Int>) -> Unit {}', main + 'fn f(a: Map<Map<Int, Int>, Int>) -> Unit {}', main + 'fn f(a: Set<Option<(Int, Endpoint)>>) -> Unit {}',
    main + 'enum E { A; B(Option<E>) }\nrecord R { a: Int; e: E }\nfn f(a: Set<(Int, R)>) -> Unit {}', main + 'enum E { A; B(Option<E>) }\nfn f(a: Map<E, E>) -> Unit {}',
    main + 'record R { a: List<Int> }\nfn f(a: Set<R>) -> Unit {}', main + `fn f(a: Set<${nested}>) -> Unit {}`,
    // records and enums, and the order their types are numbered in
    main + 'record R { a: Int; a: Int }', main + 'record R { a: B }\nrecord B { c: C; d: D }\nenum C { X }\nrecord D { c: C }', main + 'enum E {}', main + 'enum E { a }', main + 'enum E { A; A }', main + 'enum E { A = 1 }',
    main + 'enum E { A(Nope) = 1 }', main + 'enum E { A(Nope); B; B }', main + 'enum E { A((Int, Bytes), List<E>); B }',
    main + 'record A { b: Option<B> }\nrecord B { a: List<A>; c: C }\nenum C { X(Map<Int, B>); Y(D) }\nrecord D { a: Int }\nfn f(x: List<C>, y: D) -> Option<A> { None }', main + pairs,
    // objects
    main + 'object O { mut a: Int; b: String }\nfn f(o: O) -> Option<O> { None }', main + 'object O { a: Int; mut a: Int }', main + 'object O { a: Nope }',
    main + 'object O { mut next: Option<O>; all: List<O> }\nfn f(o: O) -> Unit {}', main + 'object O { mut next: O }', main + 'object O { r: R }\nrecord R { o: O }',
    main + 'object O { mut r: Option<R> }\nrecord R { o: O }\nfn f(r: R) -> Unit {}', main + 'object O {}\nfn f(a: Set<O>) -> Unit {}', main + 'object O { mut o: Option<O> }\nfn f(a: Map<O, Int>) -> Unit {}',
    main + 'object O {}\nfn f(a: Set<(Int, Option<O>)>) -> Unit {}', main + 'object O {}\n@wire record W { o: O }', main + 'object O {}\nfn f(a: Source<O>) -> Unit {}',
    main + 'newtype N(String) where f\nobject O {}\nfn f(s: String) -> Bool { g(None) }\nfn g(o: Option<O>) -> Bool { true }', main + 'object List {}', main + 'object O {}\nrecord O {}',
    // wire
    main + '@wire enum E { A }', main + '@wire enum E { A = 1; B }', main + '@wire enum E { A = 1; B = 0x1 }', main + '@wire enum E { A = 4294967295; B = 0xffff_fffe }', main + '@wire enum E { A = 4294967296 }',
    main + '@wire enum E { A = 9223372036854775808 }', main + '@wire enum E { A = 0x7fffffffffffffff }', main + '@wire enum E { A = 0x8000000000000000 }', main + '@wire enum E { A = 0x1_0000_0000_0000_0000 }', main + '@wire enum E { A = 007; B = 7 }',
    main + 'record A { a: Int }\n@wire record B { a: A }', main + '@wire record B { a: Map<Int, Int> }', main + '@wire record B { a: Timer }', main + '@wire record B { a: Option<(Int, List<B>)>; c: Result<C, ()> }\n@wire enum C { X(B) = 3 }',
    // types that can and cannot be built
    main + 'record A { a: A }', main + 'enum E { A(E); B(E, Int) }', main + 'enum E { A(E); B }', main + 'record A { b: B }\nrecord B { c: C }\nrecord C { b: B }', main + 'record A { a: Result<A, Int> }', main + 'record A { a: Result<A, A> }',
    main + 'record A { a: (Int, A) }', 'fn f(b: B) -> Unit {}\n' + main + 'record A { a: A }\nrecord B { b: B }', main + 'record A { b: B; c: C }\nrecord B { a: A }\nrecord C { c: C }', main + 'record A { a: List<A>; b: Option<A>; c: Map<Int, A> }',
    // newtypes and their predicates
    main + ok + 'newtype N(String) where ok', main + ok + '@wire newtype N(String) where ok\nfn f(a: Set<N>) -> N { f(a) }', main + ok + 'newtype N(Int) where ok', main + ok + 'newtype N(String<Int>) where ok', main + ok + 'newtype N((Int, Int)) where ok',
    main + 'newtype N(String) where nope', main + 'newtype N(String) where main', main + 'newtype N(String) where f\nfn f(s: Bytes) -> Bool { true }', main + 'newtype N(String) where f\nfn f(s: String) -> Int { 1 }',
    main + 'newtype N(String) where f\nfn f(s: String) -> Never { exit(1) }', main + 'newtype N(String) where f\ntask f(s: String) -> Bool { true }', main + 'newtype N(String) where f\nfn f(s: String) -> Bool { f(s) }',
    main + 'newtype N(String) where f\nfn f(s: String) -> Bool { g(s) }\nfn g(s: String) -> Bool { "\\(h(s))".is_empty() }\nfn h(s: String) -> Bool { let x = [(1, [g(s)])]; true }',
    main + 'newtype N(String) where f\nfn f(s: String) -> Bool { if s == "" { t(s) } else { true } }\ntask t(s: String) -> Bool { true }',
    main + 'newtype N(String) where f\nfn f(s: String) -> Bool { for b in a(b(s)) { c(d(s)) }; match e(s) { x => return !g(s) } }\n' + 'abcdeg'.split('').map((x) => `fn ${x}(s: String) -> Bool { true }\n`).join('') + 'fn unused(s: String) -> Bool { true }',
    main + 'newtype N(String) where f\nfn f(s: String) -> Bool { a(s) && b(s) }\nfn a(s: String) -> Bool { b(s) }\nfn b(s: String) -> Bool { true }',
  ];
  for (const source of sources) sameTypes(source, JSON.stringify(source));
});

test('both compilers generate and refuse the same code', () => {
  const decls = `
record P { x: Int; y: String }
record Empty {}
object Ob { mut n: Int; name: String; mut s: String; mut next: Option<Ob>; mut e: E2; mut p: Shade; mut w: Map<Int, Int> }
enum Shade { Lit; Dark }
@wire record W { a: Int }
@wire enum M { A = 1; B(Int, String) = 2 }
enum E { A; B(Int); C(E2, Bool, Byte) }
enum E2 { X; Y(Int, Int) }
enum T { A; Leaf(Int); Node(List<T>) }
newtype N(String) where ok
fn ok(s: String) -> Bool { s.bytes().len() > 0 && !helper(s) }
fn helper(s: String) -> Bool { s == "x" || s.is_empty() }
fn stop() -> Never { exit(3) }
fn unit(a: Int) -> Unit {}
task work(a: Int) -> Int { a + 1 }
task quiet() -> Unit {}
task main() -> Unit {}
`;
  const fn = (body, sig = '(a: Int, b: String, o: Option<Int>, xs: List<Int>, e: E) -> Unit') => `${decls}fn f${sig} {\n${body}\n}\n`;
  const task = (body, sig = '(a: Int) -> Unit') => `${decls}task f${sig} {\n${body}\n}\n`;
  const pure = (body) => `${decls}newtype V(String) where v\nfn v(s: String) -> Bool {\n${body}\n}\n`;
  const sources = [
    // literals, and numbers that do not fit
    ...['9223372036854775807', '-9223372036854775808', '9223372036854775808', '-9223372036854775809', '0x7fffffffffffffff', '-0x8000000000000000', '0x8000000000000000', '-0x8000000000000001',
      '0x1_0000_0000_0000_0000_0000', '000099999999999999999999', '-0', '- -5', '-(5)', '-a', '-b', '!true', '!a', '()', 'b"\\x00a"', '""', '"a\\(a)\\(true)\\("x")b"', '"\\(xs)"', '"\\(stop())"'].map((e) => fn(`let v = ${e}`)),
    ...['0', '255', '256', '-1', '-0', '0xff', '0x100', '99999999999999999999', 'a', '"s"'].map((e) => fn(`let v: Byte = ${e}`)),
    fn('let v: (Byte, Option<Byte>) = (1, Some(2)); let w: List<Byte> = [1, 2]; let x: (Byte, Int) = (1, 2, )'), fn('let v: (Byte, Int) = (1, 2); let w: Int = (1, 2)'), fn('let v = (1, None)'),
    // names, bindings and assignment
    ...['nope', 'Nope', 'A', 'X', 'E.A', 'E.Nope', 'E', 'P', 'Int', 'None', 'Some(1)', 'Some()', 'Ok(1)', 'Some(1, 2)', 'Leaf(1)', 'Leaf()', 'Leaf(x = 1)', 'Leaf("s")', 'Y(1, 2)', 'Read', 'Tick', 'Done', 'E<Int>.A', 'Option<Int>.None', 'Option<Int>.Some(1)', 'Option.None', 'Nope<Int>.x', 'Map<Int, Int>', 'A<Int>(1)',
      'Result<Int, String>.Ok(1)', 'Result<Int, String>.Err(1)', 'a.x', 'P(x = 1, y = "s").y', 'P(x = 1, y = "s").z', 'P(x = 1)', 'P(y = 1, x = 2)', 'P(1, "s")', 'P(x = "s", y = 1)', 'Empty()', 'P.x', 'Int.x', 'a.b.c', 'toString', 'constructor.x()', 'nope.x', 'nope.x()'].map((e) => fn(`let v = ${e}`)),
    fn('let v: E = A; let w: T = A; let x: Option<E> = Some(A)'), fn('let v: Option<Int> = Some("s")'), fn('let v: Option<Int> = None; let w: Result<Int, String> = Err("x")'), fn('let a = 1; let a = 2'), fn('let a = 1; { let a = "s"; let c = a }'), fn('let A = 1'), fn('let _ = 1; let _ = 2; _'),
    fn('let v: String = 1'), fn('let v: Nope = 1'), fn('let v: Never = 1'), fn('let v: Set<List<Int>> = 1'), fn('let v: (Map<T, Int>, Nope) = 1'), fn('let v: Map<E, Set<E2>> = Map<E, Set<E2>>.new()'), fn('let v: Source<Int> = 1'),
    fn('let (c, d) = (1, "s"); let mut (g, h) = (c, d); g = 2; h = "t"'), fn('let (c, c) = (1, 2)'), fn('let (c, _) = 1'), fn('let (c, D) = (1, 2)'), fn('a = 2'), fn('let mut c = 1; c = "s"'), fn('nope = 1'), fn('let mut c = 1; c = 2; c'), fn('let v = stop()'), fn('let v = if a == 1 { stop() } else { stop() }'),
    fn('let v = loop {}'), fn('let v = loop { break }'), fn('let v = { return; 1 }; let w = v'), fn('let v = return'), fn('return 1'), fn('return'), fn('return', '() -> Int'), fn('return "s"', '() -> Int'), fn('1', '() -> String'), fn('', '() -> Int'), fn('stop()', '() -> Int'), fn('return stop()', '() -> Int'),
    fn('1', '() -> Never'), fn('return', '() -> Never'), fn('loop {}', '() -> Never'), fn('unit(1); stop()', '() -> Never'), fn('', '(A: Int) -> Unit'), fn('', '(a: Int, a: Int) -> Unit'), fn('let a = 1', '(_: Int, _: Int) -> Unit'),
    // operators
    ...['a + 1', 'a + b', 'b + 1', 'a / 2 % 3 - 4 * 5', 'a == 1', 'a == b', 'b != "s"', 'xs == [1]', 'e == E.A', '(1, 2) == (3, 4)', '() == ()', 'true == false', 'a < 1', 'b < b', 'xs >= xs', 'o == None', 'None == o', 'o == Some(1)', 'xs.get(0) == Some(a)', 'a == 1 && b == "s" || !(a > 2)', 'a && true', 'true || a', '1 + stop()', 'stop() + 1', 'stop() == 1', 'true && stop()', 'stop() || true',
      'Map<Int, Int>.new() == Map<Int, Int>.new()', 'b"a" == b"b"', 'N.from("s") == None', 'a <= 2 == true'].map((e) => fn(`let v = ${e}`)),
    fn('let c = b.bytes().get(0)?; let v = c < 5 && c >= 200 && c == 65 && 1 > a', '(a: Int, b: String) -> Option<Int>'), fn('let c: Byte = 1; let v = c < 256'), fn('let c: Byte = 1; let v = 5 < c'),
    // control flow
    fn('if a == 1 { unit(1) }'), fn('if a == 1 { 2 }'), fn('if a { unit(1) }'), fn('let v = if a == 1 { 2 } else { "s" }'), fn('let v = if a == 1 { return } else { 2 }; let w = v + 1'), fn('let v = if a == 1 { None } else { Some(1) }'), fn('let v = if a == 1 { Some(1) } else { None }'), fn('let v: Option<Byte> = if a == 1 { None } else { Some(1) }'),
    fn('if stop() { unit(1) }'), fn('if a == 1 { return }\nif a == 2 { stop() } else { return }\nunit(1)'), fn('loop { if a == 1 { break }; if a == 2 { continue }; unit(1) }'), fn('loop { let v = (1, { break; 2 }) }'), fn('loop { let v = (1, if a == 1 { break } else { 2 }) }'), fn('loop { let v = [1, 2, if a == 1 { continue } else { return }] }'),
    fn('break'), fn('continue'), fn('loop { break; unit(1) }; unit(2)'), fn('loop { stop() }'), fn('loop {}; unit(1)'), fn('loop { break }; unit(1)'), fn('loop { unit(1); break }; unit(2)'), fn('loop { break }', '() -> Int'), fn('loop { break }', '() -> Never'), fn('return; loop { break }; unit(1)'), fn('loop { loop { break }; break }'), fn('unit(loop { break })'),
    fn('for x in xs { unit(x) }'), fn('for x in xs { x }'), fn('for x in a {}'), fn('for X in xs {}'), fn('for _ in xs { break }'), fn('for x in [] {}'), fn('for x in [(1, "s")] { let (c, d) = x; if c == 1 { continue }; if d == "s" { break }; return }'), fn('for x in stop() {}'), fn('let v = for x in xs {}; v'), fn('for x in xs { let x = 1 }'),
    fn('let v = 1 + { let w = o?; w }; Some(v)', '(o: Option<Int>) -> Option<Int>'), fn('let v = (1, (2, o?)); Some(3)', '(o: Option<Int>) -> Option<Int>'), fn('let v = (1, r?); Ok("s")', '(r: Result<Int, E>) -> Result<String, E>'), fn('r?', '(r: Result<Int, E>) -> Result<String, String>'), fn('o?'), fn('a?'), fn('o?', '(o: Option<Int>) -> Result<Int, Int>'), fn('stop()?'), fn('Some(return?)', '() -> Option<Int>'),
    fn('1; "s"; (); a;'), fn('unit(1);'), fn('{ 1 }; { { 2 }; }'), fn('unit(1); ()'), fn('(); ()'), fn('let v = { let c = 1; c; }; v'),
    // patterns
    ...['match a { 1 => 2; _ => 3 }', 'match a { 1 => 2 }', 'match a { 1 => 2; 0x1 => 3; _ => 4 }', 'match a { -0 => 2; 0 => 3; _ => 4 }', 'match a { 99999999999999999999 => 2; _ => 3 }', 'match a { "s" => 2; _ => 3 }', 'match b { "s" => 2; "t" => 3; c => c.bytes().len() }', 'match b { "s" => 2; "s" => 3; _ => 4 }',
      'match b.bytes() { b"s" => 2; b"\\x73" => 3; _ => 4 }', 'match b.bytes() { b"s" => 2; b"t" => 3; _ => 4 }', 'match b.bytes().get(0) { Some(65) => 1; Some(256) => 2; _ => 3 }', 'match b.bytes().get(0) { Some(65) => 1; Some(c) => c.to_int(); None => 3 }', 'match b.bytes().get(0) { Some(-1) => 1; _ => 3 }',
      'match true { true => 1; false => 2 }', 'match true { true => 1 }', 'match true { 1 => 1; _ => 2 }', 'match () { () => 1 }', 'match a { () => 1; _ => 2 }', 'match () { () => 1; _ => 2 }', 'match (a, b) { (1, "s") => 1; (_, "t") => 2; (c, _) => c }', 'match (a, b) { (1, c) => 1; (c, "t") => 2 }', 'match a { (c, d) => 1; _ => 2 }', 'match (a, b) { (c, c) => 1 }',
      'match (o, o) { (Some(c), Some(d)) => c + d; (None, _) => 1; (_, None) => 2 }', 'match (o, o) { (Some(c), Some(d)) => c + d; (None, None) => 1; (_, None) => 2 }', 'match (o, o) { (Some(_), _) => 1; (_, Some(_)) => 2; (None, None) => 3; _ => 4 }',
      'match e { A => 1; B(c) => c; C(X, true, _) => 2; C(Y(c, 1), _, 5) => c; C(_, _, d) => d.to_int() }', 'match e { A => 1; B(c) => c; C(X, _, _) => 2; C(Y(c, d), true, _) => c }', 'match e { E.A => 1; E.B(_) => 2; E.C(E2.X, _, _) => 3; _ => 4 }', 'match e { E2.X => 1; _ => 2 }', 'match e { Nope.A => 1; _ => 2 }', 'match o { Option.Some(c) => c; _ => 2 }',
      'match e { X => 1; _ => 2 }', 'match e { B => 1; _ => 2 }', 'match e { B(c, d) => 1; _ => 2 }', 'match e { A(c) => 1; _ => 2 }', 'match a { A => 1; _ => 2 }', 'match e { c => 1; A => 2 }', 'match e { A => 1; A => 2; _ => 3 }', 'match e { B(A) => 1; _ => 2 }', 'match e { _ => return }', 'match e { A => return; _ => 1 }', 'match e { A => 1; _ => "s" }', 'match e { A => None; _ => Some(1) }', 'match e { A => Some(1); _ => None }',
      'match stop() { _ => 1 }', 'match e {}', 'match a { c => let d = 1 }', 'match a { c => defer unit(c) }', 'match a { c => a = 1 }', 'match e { C(Y(c, c), _, _) => 1; _ => 2 }', 'match e { C(c, c, _) => 1; _ => 2 }', 'match T.Node([]) { Node(ts) => ts.len(); Leaf(1) => 2; Leaf(c) => c; A => 0 }', '1 + match o { Some(1) => 1; Some(c) => c; None => 0 }',
      'match ((1, 2), (3, (4, b))) { ((1, c), (d, (4, "s"))) => c + d; ((_, 2), (_, (c, d))) => c; _ => 0 }'].map((e) => fn(`let v = ${e}`)),
    // calls
    ...['unit(1)', 'unit()', 'unit("s")', 'unit(a = 1)', 'work(1)', 'quiet()', 'f(1)', 'a(1)', 'a.b(1)', '(1)(2)', '"s"(1)', 'nope()', 'Nope()', 'Nope(1)', 'exit(1)', 'exit()', 'exit("s")', 'print("s")', 'print(1)', 'print()', 'print(a = "s")', 'print', 'args()', 'program_name()', 'eprint(b)', 'stop()', 'core.print("s")', 'core.nope()', 'timer.nope()', 'byte.from(1)', 'Byte.from(1)', 'Byte.nope()', 'Int.parse("1")', 'Int.parse(1)',
      'String.join(["a"], ",")', 'String.join(["a"])', 'String.join([], ",")', 'String.from_utf8(b"a")', 'Bytes.concat([])', 'Bool.x()', 'E.A()', 'E.B(1)', 'E.B()', 'E.nope()', 'P.new()', 'Map<Int, String>.new()', 'Map<Int, String>.new(1)', 'Set<E>.new()', 'Set<T>.new()', 'Map.new()', 'List<Int>.new()', 'List<Int>.new(1, 2)', 'Option<Int>.new()',
      '[]', '[1, "s"]', '[1, 2]', '[None, Some(1)]', '[Some(1), None]', 'xs.append(1)', 'xs.append("s")', 'xs.len()', 'xs.len(1)', 'xs.get(1)', 'xs.nope()', 'xs.slice(0)', 'xs.slice(0, 1)', 'xs.slice(0, 1, 2)', 'b.bytes()', 'b.len()', 'a.to_string()', 'a.low_byte()', 'b.bytes().find(b"a")', 'b.bytes().find(b"a", 1)', 'b.bytes().find("a", 1)', 'b.bytes().find(b"a", 1, 2)', 'e.x()', 'o.x()', 'P(x = 1, y = "").x()',
      'N.from("s")', 'N.from()', 'N.from(1)', 'N.from("s", "t")', 'E.from("s")', 'W.decode(b"")', 'W.decode("s")', 'M.decode_json(b"")', 'E.decode(b"")', 'List<W>.decode(b"")', 'W(a = 1).encode()', 'W(a = 1).encode(1)', 'W(a = 1).encode_json()', 'P(x = 1, y = "").encode()', '[M.A].encode()', 'e.encode()', '(1, "s").encode()', 'a.encode_json()', 'Map<Int, Int>.new().encode()'].map((e) => fn(`let v = ${e}`)),
    fn('let mut m = Map<Int, (Int, String)>.new(); m.set(1, (2, "s")); let v = m.get(1); m.remove(1); let k = m.keys(); for x in m.values() { let (c, d) = x }'), fn('let m = Map<Int, Byte>.new(); m.set(1, 2); m.set("s", 2)'), fn('let v: Map<Int, Int> = Map<Int, String>.new()'), fn('match N.from("s") { Some(n) => print(n.base()); None => {} }'), fn('match N.from("s") { Some(n) => { let v = n == n; n.base(1) }; None => {} }'),
    // arrays and indexing
    ...['Array<Int>.new()', 'Array<Int>.new(1)', 'Array.new()', 'Array<Int, Int>.new()', 'Array.from_list([1, 2])', 'Array.from_list([])', 'Array.from_list()', 'Array.from_list(1)', 'Array.from_list([1], 2)', 'Array<Byte>.from_list([1])', 'Array<Int>.from_list(["s"])', 'Array.nope()', 'Array<Array<E>>.new()', 'xs[0]', 'xs[a]', 'xs["s"]', 'xs[0][0]', 'b[0]', 'b.bytes()[0]', 'a[0]', 'o[0]', 'Map<Int, Int>.new()[0]', '(1, 2)[0]', '[[1], [2]][0][0]', 'xs[\n0\n]', 'xs[]', 'xs[0', 'xs[0, 1]', 'xs[0] + 1', '-xs[0]', '!xs[0]', 'xs[0].to_string()', '["a"][0].bytes()[0]', 'xs[return]', '[None, Some(1)][1]', '[unit(1)][0]', 'xs[0] == 1', 'Array<Int>.new() == Array<Int>.new()'].map((e) => fn(`let v = ${e}`)),
    fn('let v: Array<Int> = Array.from_list([])'), fn('let v: Array<Byte> = Array.from_list([1, 2])'), fn('let v: Array<Int> = Array.from_list(["s"])'), fn('let v: Array<Byte> = Array<Byte>.new(); v.push(1); v[0] = 2; v[0] = "s"'),
    ...['v.push(1)', 'v.push("s")', 'v.push()', 'let x = v.pop()', 'let x = v.pop(1)', 'let x = v.get(0)', 'let x = v.len()', 'let x = v.to_list()', 'let x = v.nope()', 'v[0] = 1', 'v[0] = "s"', 'v["s"] = 1', 'v[a] = a', 'v[0] = 1; v[1] = 2; quiet()', 'v = v', 'v[0][0] = 1', 'xs[0] = 1', 'b[0] = 1', 'a[0] = 1', 'v[0] == 1', 'let x = v[0] = 1', 'v[0] = return', 'v[return] = 1', 'v[0]', 'v\n[0]', 'let x = xs\n[0]', 'f() = 1', 'v.len() = 1', 'defer v.push(1)', 'defer v.len()', 'defer Array.from_list([1])', 'defer v[0]',
      'for x in v { a + x }', 'for x in v by -1 { unit(x) }', 'for x in v by 2 { v.push(x) }', 'for x in v by 0 {}', 'for x in v { for y in v { if x == y { break } } }', 'for x in Array.from_list(["s"]) { print(x) }', 'let x = v[0]; let y = v[x]', 'match v[0] { 1 => {}; _ => {} }', 'let s = Set<Array<Int>>.new()', 'let s = Map<Int, Array<Int>>.new(); s.set(1, v)', 'let x = v.encode()', 'let w = Array<Option<Int>>.new(); w.push(None); w[0] = Some(1); w[0] = None'].map((e) => fn(`let v = Array<Int>.new(); ${e}`)),
    task('let v = Array<Timer>.new(); v.push(timer.start(0, 1)); let t = v[0]; wait { t.Tick => {} }; v[0].close()'), task('let v = Array<Int>.new(); v[work(1)] = work(2); let x = v[work(3)] + work(4)'), task('let v = Array<Int>.new(); let r = io.stdin().read(); v[0] = wait { r.Data(b) => b.len(); r.Eof => 0; r.Error(_) => 1 }'),
    decls + 'record R { kids: Array<R> }\nfn f(r: R) -> Int { r.kids[0].kids.len() }', decls + '@wire record R { kids: Array<Int> }', decls + 'record Array { a: Int }', decls + 'fn ok3(s: String) -> Bool { s.bytes()[0] == 65 }\nnewtype N3(String) where ok3', decls + 'fn ok3(s: String) -> Bool { Array.from_list([1]).len() == 1 }\nnewtype N3(String) where ok3', decls + 'fn f(a: Array<Int>, b: (Array<String>, Int)) -> Array<Array<Byte>> { f(a, b) }',
    fn('let v = args().get(0) == Some("s")'), fn('let v: List<Option<Int>> = [None, Some(1)]'), fn('let v: Option<List<Int>> = Some([])'), fn('let v = xs.get(0) == None'),
    // tasks, spills, waits and handles
    task('let v = 1 + work(2)'), task('let v = (a, "s", )'), task('let v = [a, 2, work(work(3)), 4]'), task('let v = ("s", (work(1), quiet()))'), task('quiet(); quiet()'), task('let t = spawn work(1); wait { t.Done(v) => v; t.Error(err) => { log(err); 0 } };'), task('let t = spawn quiet(); t.cancel(); t.cancel(1)'), task('let t = spawn quiet(); t.cancel(); t.nope()'), task('spawn stop()'), task('spawn unit(1)'), task('spawn nope()'), task('spawn 1'), task('spawn (work)(1)'), task('spawn work()'), task('spawn work("s")'),
    fn('spawn work(1)'), fn('wait { a.B => 1 }'), task('wait { nope.Done => 1 }'), task('wait { a.Done => 1 }'), task('let t = spawn work(1); wait { t.Nope => 1 }'), task('let t = spawn work(1); wait { t.Done(_) => 1; t.Done(_) => 2 }'), task('let t = spawn work(1); wait { t.Done(v) => 1; t.Error(_) => "s" }'),
    task('let t = spawn quiet(); wait { t.Done => {} }'), task('let t = timer.start(0, 1); wait { t.Tick(v) => {} }'), task('let t = timer.start(0, 1); defer t.close(); wait { t.Tick => {} }'), task('let t = timer.start(0, 1); wait { t.Tick => {} }'), task('let t = timer.start(0, 1); t.close()'), task('let t = timer.start(0, 1); let u = t'), task('let t = timer.start(0, 1); let u = [t]'), task('let _ = timer.start(0, 1)'), task('let mut t = timer.start(0, 1); t = timer.start(1, 1)'), task('{ let t = timer.start(0, 1) }; quiet()'),
    task('let o = io.stdout(); let i = io.stdin()'), task('let r = io.stdin().read(); wait { r.Data(b) => {}; r.Eof => {}; r.Error(_) => {} }'), task('let r = io.stdin().read(); wait { r.Data(b) => {}; r.Eof => {} }'), task('let r = io.stdin().read(); wait { r.Data(b) => {}; r.Eof => r.dispose(); r.Error(_) => {} }'), task('let r = io.stdin().read(); wait { r.Data(b) => {}; r.Eof => {}; r.Error(_) => {} }; r.dispose()'),
    task('let r = io.stdin().read(); let mut n = 0; wait { r.Data(b) => {}; r.Eof => {}; r.Error(_) => {} }'), task('let mut n = 0; let r = io.stdin().read(); n = wait { r.Error(_) => 1; r.Eof => 2; r.Data(b) => b.len() }; print("\\(n)")'), task('let r = io.stdin().read(); let n = wait { r.Error(_) => return; r.Eof => 2; r.Data(b) => b.len() }; print("\\(n)")'),
    task('let mut r = io.stdin().read(); wait { r.Data(b) => {}; r.Eof => {}; r.Error(_) => {} }'), task('loop { let r = io.stdin().read(); wait { r.Data(b) => continue; r.Eof => break; r.Error(_) => return } }'), task('let r = io.stdin(); let v = (1, { let q = r.read(); wait { q.Data(b) => b.len(); q.Eof => 0; q.Error(_) => 1 } })'), task('let r = io.stdin().read(); let s = io.stdin().read(); wait { r.Data(b) => 1; s.Data(b) => 2 }'),
    task('let v = 1 + { let t = timer.start(0, 1); defer t.close(); wait { t.Tick => 2 } }'), task('let r: Source<ReadEvent> = io.stdin().read(); wait { r.Data(_) => {}; r.Eof => {}; r.Error(_) => {} }'), task('let r = io.stdin().read(); wait { r.Data(b, c) => {} }'), task('let r = io.stdin().read(); wait { r.Data(b) => let c = 1; r.Eof => {}; r.Error(_) => {} }'),
    task('let l = tcp.listen("h", 1); defer l.close(); let k = tcp.listen("h", 1, 2); k.close(); let s = udp.bind("h", 1); s.close(); let q = udp.bind(endpoint.parse("h", 1)); q.close(); wait { l.Connection(c) => c.close(); l.Error(_) => {} }'), task('let endpoint = 1; let s = udp.bind("h", 1); s.close()'), task('tcp.listen("h")'), task('udp.bind(1, "h")'), task('udp.bind(1)'), task('let c = tcp.listen("h", 1).released()'), task('let s = dns.resolve("h", 1); s.dispose()'),
    // defers
    task('defer unit(a); unit(2)'), task('defer unit(a); defer unit(2); if a == 1 { return }; quiet()'), task('loop { defer unit(1); if a == 1 { break }; if a == 2 { continue }; defer unit(2); if a == 3 { return }; quiet() }'), task('defer unit(1); { defer unit(2); let v = work(1); v }; stop()'), task('defer unit(1); return; quiet()'), task('for x in [1] { defer unit(x); { defer print("s"); if x == 1 { break } } }'),
    task('defer { 1 }'), task('defer a'), task('defer work(1)'), task('defer quiet()'), task('defer P(x = 1, y = "s")'), task('defer A'), task('defer E.A()'), task('defer Map<Int, Int>.new()'), task('defer a()'), task('defer (unit)(1)'), task('defer nope()'), task('defer nope.x()'), task('defer ok("s")'), task('defer unit()'), task('defer unit("s")'), task('defer stop()'), task('defer exit(1)'), task('defer print("s")'), task('defer args()'), task('defer [1].len()'), task('defer [1].append(2)'), task('defer a.to_string()'), task('defer a.nope()'),
    task('defer W(a = 1).encode()'), task('let t = spawn quiet(); defer t.cancel()'), task('let t = spawn quiet(); defer t.cancel(1)'), task('defer io.stdin().read()'), task('defer udp.bind("h", 1)'), task('let t = timer.start(0, 1); defer t.close(); defer t.set_repeat(5); wait { t.Tick => {} }'), task('defer print({ return; "s" })'), task('return; defer unit(1)'), task('let v = 1 + if a == 1 { defer unit(1); 2 } else { 3 }'),
    `${decls}fn f() -> Option<Int> { defer unit(1); let v = (1, { defer unit(2); Int.parse("1")? }); Some(2) }`, `${decls}task f() -> Never { defer unit(1); loop { quiet() } }`, `${decls}task f() -> Never { defer unit(1); stop() }`,
    // where an instruction and the one before it look like no code at all, but unwind or are reached differently
    task('unit(1); defer stop(); ()'), task('unit(1); defer stop(); let u = (); quiet()'), fn('unit(1); loop { let u = (); break }'), fn('unit(1); for _ in xs { () }; ()'), fn('if a == 1 { unit(1) }; ()'),
    // a jump to the next instruction, with another label right after it
    fn('for x in xs { if x == 1 { continue } }'), fn('for x in xs { if a == 1 { if x == 1 { continue } } }'), fn('loop { if a == 1 { break } }'),
    // cleanup ranges that lose all their instructions, or keep two apart
    task('defer stop(); let v = 1; defer stop()'), task('unit(2); unit(5); defer stop(); let mut v = a; defer stop(); defer unit(v)'),
    // handles that are used, but not closed or handed on
    task('let t = timer.start(0, 1); t.again()'), task('let t = timer.start(0, 1); t.again(); let u = [t]'), task('let t = timer.start(0, 1); t.again(); wait { t.Tick => {} }'), task('let t = timer.start(0, 1); t.nope()'), task('let t = timer.start(0, 1); timer.again(t)'),
    // overloads that take different types
    task('let r = stream.read(return)'), task('let r = stream.read(None)'), task('let r = stream.read(1)'), task('let r = stream.read(io.stdin()); r.dispose()'), task('handle.close(io.stdin())'), task('let v = (xs.append(1), [None].append(Some(1)))'),
    // one operation at different types
    fn('let m = Map<Int, Int>.new(); let n = Map<Int, String>.new(); let v = [m.get(1) == None, n.get(1) == None]; let w: Map<Int, Int> = Map<Int, Int>.new()'),
    // counting
    task('for i in 3 { unit(i) }; for i in xs.len() { for _ in i { if i == 2 { continue }; break } }'), task('for x in true {}'), task('for x in s {}'), task('for x in -1 { x = 2 }'), task('let v = for x in 2 {}'),
    task('for i in 9 by 2 { unit(i) }; for i in 9 by -1 { for x in xs by -2 { if x == i { continue }; break } }; for x in xs by 0x3 {}; let by = 4; for by in by by 1 { unit(by) }'),
    ...['0', '-0', '9223372036854775807', '9223372036854775808', '-9223372036854775808', '-9223372036854775809', '-0x8000000000000001', 'a', '-', 'true', '1 + 1', '(2)'].map((by) => task(`for x in 3 by ${by} {}`)),
    task('for x in s by 0 {}'), task('for x in xs 2 {}'),
    // what a predicate may do
    ...['true', 'ok(s)', 'main()', 'print(s); true', 'loop {}', '1 / 2 == 3', '1 % 2 == 3', '1 + 2 == 3', 'let t = timer.start(0, 1); true', 'N.from(s) == None', 'W.decode(s.bytes()) == W.decode(b"")', 's.encode() == b""', 'defer print(s); true', 'let m = Map<Int, Int>.new(); true', 'for b in s.bytes().to_list() { if !b.is_ascii_alnum() { return false } }; true', 'for i in 3 {}; true', 'for i in 3 by -1 {}; true', 'for b in s.bytes().to_list() by -1 { if !b.is_ascii_alnum() { return false } }; true', 'match s { "a" => true; "b" => false; _ => s == "c" }', '[1, 2] == [3]', 'args() == []', 'stop()', 'exit(1)', 'log(1); true',
      'match s.bytes().get(0) { Some(65) => true; Some(_) => false; None => true }', '"\\(1)\\(true)" == s', '[Map<Int, Int>.new()] == []', 'let xs: List<Map<Int, Int>> = []; xs == xs', 'spawn quiet(); true', 'wait { s.x => true }', 'xs', 'return "s"'].map(pure),
    // enums with no fields, cases compared by name, and what a match looks at without making it
    ...['E2.X == e', 'e == E2.X', 'e != X', 'k == K.On', 'On == k', 'k == k', 'e == e', 'E.A == E.B(1)', 'o == None', 'None == o', 'o != Some(1)', 'k == E.A', 'o == K.On', 'e == Nope', '[k] == [K.On]', 'k == On && e == X', 'if k == On { true } else { e != E2.X }', 'k < k', '() == ()']
      .map((what) => `${decls}enum K { On; Off }\nfn f(k: K, e: E2, o: Option<Int>) -> Bool { ${what} }`),
    ...['match k { On => 1; Off => 2 }', 'match k { Off => 1; _ => 2 }', 'match (k, o) { (On, Some(n)) => n; (_, None) => 1; (Off, _) => 2 }', 'match (k, o) { p => 1 }', 'match (k, o) { (On, _) => 1; p => 2 }', 'match (k, return 1) { (On, _) => 1; _ => 2 }',
      'match o { Some(0) => 0; None => 5; Some(1) => 1; Some(n) => n }', 'match o { Some(n) => { let mut n2 = n; n2 = 3; n2 }; none => match none { Some(_) => 1; _ => 2 } }', 'let mut m = o; match m { None => 1; other => { m = None; match other { Some(n) => n; None => 0 } } }',
      'match e { Y(1, 2) => 1; Y(a, 2) => a; X => 3; Y(_, b) => b }', 'match e { Y(1, _) => 1; Y(_, 2) => 2; _ => 3 }', 'match (e, (k, o)) { (X, (On, Some(3))) => 1; (Y(a, _), (_, Some(b))) => a + b; (_, (Off, _)) => 3; _ => 4 }', 'match (1, 2) { (1, _) => 1; (_, 2) => 2; (a, b) => a - b }', 'match (k, 1) { (On, 1) => 1 }', 'match k { On => 1; On => 2; Off => 3 }']
      .map((what) => `${decls}enum K { On; Off }\nfn f(k: K, e: E2, o: Option<Int>) -> Int { ${what} }`),
    task('let t = timer.start(0, 1); match t { x => x.close() }'), task('let t = timer.start(0, 1); match t { x => {} }; t.close()'), task('let t = timer.start(0, 1); match t { _ => {} }'),
    // objects
    ...['q.n = 1', 'q.n = q.n + 1; q.n = q.n - 1', 'q.n = "s"', 'q.n = None', 'q.name = "s"', 'q.nope = 1', 'q.nope', 'q.s = "\\(q.name)\\(q.n)"', 'q.next = Some(q)', 'q.next = None', 'q.next = q', 'q.e = X', 'q.e = Y(1, 2)', 'q.e = Nope', 'q.p = Lit; if q.p == Dark { q.p = Shade.Dark }',
      'q.w.set(1, 2); q.w = Map<Int, Int>.new()', 'p.x = 1', '(p.x, 1).x = 1', 'nope.x = 1', 'P.x = 1', 'q = q', 'q.n = return', 'q.n = stop()', 'stop().n = 1', 'let v = { q.n = 1 }', 'let v = { q.n = 1; q.n }', '{ q.n = 1 }; ()',
      'match q.next { Some(r) => { r.n = 1; q.next = r.next; r.next = None }; None => {} }', 'match q { r => { r.n = 1 } }', 'match q.p { Lit => 1; Dark => 2 };', 'let v = q == q; let w = q != q; let x = q.next == Some(q); let y = [q] == [q]', 'let v = q < q', 'let r = q; r.n = 2',
      'for i in 3 { q.n = q.n + i }', 'loop { if q.n > 3 { break }; q.n = q.n + 1 }', 'if q.n = 1 {}', 'unit(q.n = 1)', 'q.w.set(q.n, { q.n = 2; q.n })', 'q.n()', 'Ob()', 'Ob(n = 1)', 'Ob(1, 2, 3, 4, 5, 6, 7)', 'q.next?', 'let v = Set<Ob>.new()', 'let v = Array<Ob>.new(); v.push(q); v[0].n = v[0].n + 1',
      'let r = Ob(n = 1, name = "a", s = "b", next = None, e = X, p = Lit, w = Map<Int, Int>.new()); r.next = Some(r)', 'let r = Ob(n = 1, name = "a", s = "b", next = None, e = X, p = 5, w = Map<Int, Int>.new())', 'let r = Ob(n = 1, s = "a", name = "b", next = None, e = X, p = Lit, w = Map<Int, Int>.new())',
    ].map((what) => fn(what, '(a: Int, q: Ob, p: P) -> Unit')),
    task('let q: Option<Ob> = None; match q { Some(r) => { r.n = work(r.n); r.s = "\\(work(1))" }; None => {} }'), task('defer Ob(n = 1)'), task('let q: Option<Ob> = None; match q { Some(r) => { defer r.w.set(1, r.n); r.n = 2; quiet() }; None => {} }'),
    `${decls}object H { mut t: Timer }\ntask f(h: H) -> Unit { h.t = timer.start(0, 1); let t = h.t; wait { t.Tick => {} }; h.t.close() }`, `${decls}object H { t: Timer }\ntask f() -> Unit { let t = timer.start(0, 1); let h = H(t = t) }`,
    ...['let o = Ob0(n = 1); true', 'Ob0(n = 1).n == 1', 'Ob0(n = 1) == Ob0(n = 1)', 'Ob0(n = 1).n = 2; true', 'Ob0(m = 1).n == 1'].map((what) => pure(what).replace('record Empty {}', 'record Empty {}\nobject Ob0 { mut n: Int }')),
    // declared types that a body is first to use
    `${decls}record A1 { b: Option<A2> }\nrecord A2 { a: List<A1> }\nfn f() -> Unit { let v = [A2(a = [])]; let w = (A1(b = None), v) }`, `${decls}enum Q { A }\nfn f() -> Unit { let v = A }`,
  ];
  for (const source of sources) {
    const message = source.slice(source.startsWith(decls) ? decls.length : 0);
    sameCode(source, message);
    if (typeof orError(() => compile(source)) !== 'string') sameModule(source, message); // else it is the error just compared
  }
});

test('both compilers make the same of random matches', () => {
  const seed = +(process.env.UVSTACK_TEST_SEED || 1);
  for (let i = 0; i < 4; i++) {
    const { source } = matches(seed * 100 + i, 40);
    sameModule(source, `seed ${seed}, program ${i}`);
  }
});

test('the compiler compiles itself, and that copy does it again', () => {
  const [second, third] = [tempFile(''), tempFile('')];
  for (const [by, out] of [[compiler, second], [second, third]]) {
    const r = vmSync([by, 'emit', SELF, out]);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.readFileSync(out).equals(fs.readFileSync(compiler)));
  }
  const hello = tempFile('');
  const r = vmSync([third, 'emit', tempFile('task main() -> Unit { for n in [1, 2] { print("hello \\(n)") } }', 'uvs'), hello]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(vmSync([hello]).stdout, 'hello 1\nhello 2\n');
});

test('the compiled compiler in the repository is up to date', () => {
  assert.ok(fs.readFileSync(path.join(root, 'compiler/uvstack.uvsb')).equals(fs.readFileSync(compiler)), 'run "npm run build:compiler"');
});

// A wrapper that starts the VM some other way is no runtime to pack, and may not be able to start itself.
const wrapped = fs.readFileSync(VM_PATH).subarray(0, 2).toString() === '#!';

test('`uvstack` is one executable, and the same when Node starts it', { skip: wrapped || process.platform === 'win32' }, async () => {
  const dir = fs.mkdtempSync(path.join(path.dirname(compiler), 'cli-'));
  const at = (name, text) => { const file = path.join(dir, name); if (text !== undefined) fs.writeFileSync(file, text); return file; };
  const uvstack = at('uvstack');
  const run = (file, args, options) => { const r = spawnSync(file, args, { encoding: 'utf8', cwd: dir, ...options }); return [r.status, r.stdout, r.stderr]; };
  const node = (...args) => run(process.execPath, [path.join(root, 'bin/uvstack.js'), ...args], { env: { ...process.env, UVSTACK_VM_BIN: VM_PATH } }); // from another directory
  const tmp = at('tmp');
  fs.mkdirSync(tmp);
  const env = { TMPDIR: tmp, PATH: '/nowhere' }; // no Node, nor anything else, to lean on
  const alone = (...args) => run(uvstack, args, { env });

  // It packs itself, and what it packs does too.
  const module = fs.readFileSync(compiler);
  const made = await pack({ runtime: new Uint8Array(fs.readFileSync(VM_PATH)), modules: [{ name: 'uvstack', bytes: new Uint8Array(module) }], withVm: true });
  assert.equal(node('pack', '--with-vm', SELF, '-o', uvstack)[0], 0);
  assert.ok(fs.readFileSync(uvstack).equals(made));
  assert.equal(alone('pack', '--with-vm', SELF, '-o', 'again')[0], 0);
  assert.ok(fs.readFileSync(at('again')).equals(made));
  assert.equal(fs.statSync(uvstack).mode & 0o777, 0o777 & ~process.umask());

  const hello = at('hello.uvs', 'task main() -> Unit { for a in args() { print(a) }\n print(program_name())\n exit(7) }');
  const bytes = Buffer.from(encodeModule(compile(fs.readFileSync(hello, 'utf8')))), listing = disassemble(decodeModule(new Uint8Array(bytes)));
  at('hello.uva', listing);
  for (const tool of [alone, node]) {
    assert.deepEqual(tool('run', 'hello.uvs', 'two  words', '-x'), [7, 'two  words\n-x\nhello\n', '']);
    assert.deepEqual(tool('build', 'hello.uvs'), [0, '', `wrote hello.uvsb (${bytes.length} bytes)\n`]);
    assert.ok(fs.readFileSync(at('hello.uvsb')).equals(bytes));
    assert.equal(tool('build', '-o', 'from-uva.uvsb', 'hello.uva')[0], 0);
    assert.ok(fs.readFileSync(at('from-uva.uvsb')).equals(bytes));
    for (const file of ['hello.uvs', 'hello.uva', 'hello.uvsb']) {
      assert.deepEqual(tool('run', file, 'a'), [7, 'a\nhello\n', '']);
      assert.deepEqual(tool('check', file), [0, '', '']);
      assert.deepEqual(tool('dis', file), [0, listing, '']);
    }
    assert.deepEqual(tool('build', '--exec', 'hello.uvs'), [0, '', `wrote hello (${bytes.length + 26} bytes)\n`]);
    assert.equal(fs.statSync(at('hello')).mode & 0o111, 0o111 & ~process.umask());

    // What is wrong names its file.
    at('bad.uvs', 'task main() -> Unit {\n  prnt(1)\n}');
    for (const command of ['run', 'build', 'check', 'dis', 'pack']) assert.deepEqual(tool(command, 'bad.uvs'), [1, '', 'bad.uvs:2:7: unknown function prnt\n']);
    at('latin1.uvs', Buffer.from('caf\u00e9', 'latin1'));
    assert.deepEqual(tool('run', 'latin1.uvs'), [1, '', 'latin1.uvs: not UTF-8\n']);
    assert.deepEqual(tool('check', 'none.uvs'), [1, '', 'none.uvs: no such file or directory\n']);
    at('unsound.uva', listing.replace(/^ {2}INT 7$/m, '  BOOL 1'));
    assert.match(tool('build', 'unsound.uva')[2], /^unsound: verification failed: /);
    assert.equal(tool('build', 'unsound.uva')[0], 126);
    assert.ok(!fs.existsSync(at('unsound.uvsb')));
    assert.deepEqual(tool('build', '--exec', 'noending'), [1, '', 'noending: use -o to say where the result goes\n']);
    for (const args of [[], ['nope', 'x'], ['build'], ['build', 'a', 'b'], ['run'], ['emit', 'x'], ['pack']]) {
      const r = tool(...args);
      assert.equal(r[0], 2, args.join(' '));
      assert.match(r[2], /^usage:\n/);
    }

    // Packing.
    fs.mkdirSync(at('sub'), { recursive: true });
    at('sub/box.json', `{"name": "box", "n": [1, {}], "applets": { "b": "../hello.uvs", "a": ${JSON.stringify(at('hello.uvsb'))} } }\n`);
    const box = await pack({ runtime: made, modules: ['a', 'b', 'c'].map((name) => ({ name, bytes: new Uint8Array(bytes) })), multicall: true });
    assert.equal(tool('pack', '--manifest', 'sub/box.json', '--applet', 'c=hello.uva', '-o', 'box')[0], 0);
    assert.ok(fs.readFileSync(at('box')).equals(Buffer.from(box)));
    assert.equal(run(at('box'), ['b', 'x'])[1], 'x\nb\n');
    assert.match(tool('unpack', 'box')[1], /^multicall .*\na\t\d+\nb\t\d+\nc\t\d+\n$/);
    assert.deepEqual(tool('pack', '--applet', 'x', '-o', 'y'), [1, '', '--applet needs name=file, not x\n']);
    assert.deepEqual(tool('pack', 'hello.uvs', '-o'), [1, '', '-o needs a value\n']);
    at('bad.json', '{"applets": {"a": 1}}');
    assert.deepEqual(tool('pack', '--manifest', 'bad.json', '-o', 'y'), [1, '', 'bad.json: the file of applet a is not a string\n']);
  }

  // It is the plain runtime too, by option or by name, where another packed program is not.
  assert.deepEqual(run(uvstack, ['--vm', 'hello.uvsb', 'a']), [7, 'a\nhello\n', '']);
  fs.symlinkSync(uvstack, at('uvstack-vm'));
  assert.deepEqual(run(at('uvstack-vm'), ['hello.uvsb', 'a']), [7, 'a\nhello\n', '']);
  assert.deepEqual(run(at('hello'), ['a'], { env: { PATH: `${dir}:/usr/bin:/bin` } }), [7, 'a\nhello\n', '']);
  assert.equal(alone('pack', 'hello.uvs', '-o', 'packed')[0], 0);
  assert.deepEqual(run(at('packed'), ['--vm', 'x']), [7, '--vm\nx\npacked\n', '']);

  // Streams and signals are the program's own, and nothing is left behind.
  assert.equal(run(uvstack, ['run', path.join(root, 'examples/cat.uvs'), hello], { env })[1], fs.readFileSync(hello, 'utf8'));
  at('wait.uvs', 'task main() -> Unit {\n  let t = timer.start(60000, 0)\n  defer t.close()\n  defer print("cleaned up")\n  print("ready")\n  wait { t.Tick => {} }\n}');
  for (const signal of ['SIGTERM', 'SIGINT']) {
    // A terminal sends SIGINT to the whole group, and here SIGTERM goes to `uvstack` alone.
    const child = spawn(uvstack, ['run', 'wait.uvs'], { cwd: dir, env, detached: true, stdio: ['ignore', 'pipe', 'inherit'] });
    let out = '';
    child.stdout.on('data', (data) => { out += data; if (out === 'ready\n') process.kill(signal === 'SIGINT' ? -child.pid : child.pid, signal); });
    const [status] = await once(child, 'close');
    assert.deepEqual([status, out], [signal === 'SIGINT' ? 130 : 143, 'ready\ncleaned up\n']);
  }
  assert.deepEqual(fs.readdirSync(tmp), []);
});
