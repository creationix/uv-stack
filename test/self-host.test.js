// The compiler written in UVStack (compiler/uvstack.uvs) against the one in JS.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { lex, CompileError } from '../src/compiler/lexer.js';
import { parse } from '../src/compiler/parser.js';
import { Compiler } from '../src/compiler/compile.js';
import { show } from '../src/types.js';
import { CATALOG } from '../src/std.js';
import { build, tempFile, vmSync } from './helpers.js';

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

/** Run the UVStack compiler: its lines of output, or its error. */
function inUvs(command, source) {
  const r = vmSync([compiler, command, tempFile(source, 'uvs')]);
  if (r.status === 1) return r.stderr.slice(0, -1);
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.split('\n').slice(0, -1);
}

function sameTokens(source, message) {
  let theirs = inUvs('tokens', source);
  // A number is printed as it was written, since it may not fit an Int.
  if (Array.isArray(theirs)) theirs = theirs.map((line) => JSON.parse(line, (key, v) => (key === 'Number' ? BigInt(v) : v)));
  assert.deepEqual(theirs, orError(() => lex(source).map(printed)), message);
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
      case 'defer': case 'spawn': return node(pos, e.k, expr(e.call));
      case 'if': return node(pos, 'if', expr(e.cond), expr(e.then), expr(e.otherwise));
      case 'loop': return node(pos, 'loop', expr(e.body));
      case 'for': return node(pos, `for ${e.name}`, expr(e.iter), expr(e.body));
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
    else if (d.k === 'newtype') show(0, d.pos, `${head} where ${d.pred}`, type(d.base));
    else show(0, d.pos, head, d.params.map(field), type(d.ret), expr(d.body));
  }
  return out;
}

function sameTree(source, message) {
  let theirs = inUvs('tree', source);
  const plain = (_, before, sign, digits) => `${before}${sign}${BigInt(digits)}`;
  if (Array.isArray(theirs)) theirs = theirs.map((line) => line.replace(/^( *\d+:\d+ (?:int|case \w+ =) )(-?)(\w+)$/, plain));
  assert.deepEqual(theirs, orError(() => treeLines(parse(source))), message);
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
  const line = (d) => {
    const head = `${d.key} ${!!d.flags}`;
    if (d.fields) return `record ${[head, ...d.fields.map((f) => `${f.name}:${f.type}`)].join(' ')}`;
    if (d.cases) return `enum ${[head, ...d.cases.map((v) => `${v.name}=${v.wireTag}(${v.fields})`)].join(' ')}`;
    if (d.args) return `${d.tag} ${d.args}`;
    return 'validator' in d ? `newtype ${head} ${d.validator}` : `opaque ${d.key}`;
  };
  return [...out, ...c.b.mod.types.map((d, i) => `${i + 6} ${line(d)}`)];
}

const sameTypes = (source, message) => assert.deepEqual(inUvs('types', source), orError(() => typeLines(parse(source))), message);

const programs = ['bench', 'compiler', 'examples'].flatMap((dir) =>
  fs.readdirSync(path.join(root, dir), { recursive: true }).filter((f) => f.endsWith('.uvs')).map((f) => path.join(dir, f)));

test('both compilers read every program in the repository alike, their own included', () => {
  assert.ok(programs.length > 20 && programs.includes('compiler/uvstack.uvs'));
  for (const file of programs) {
    const source = fs.readFileSync(path.join(root, file), 'utf8');
    sameTokens(source, file);
    sameTree(source, file);
    sameTypes(source, file);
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
    // errors
    'x', '5', '"s"', 'b"s"', '@', '@x enum A {}', '@wire fn f() -> Unit {}', 'enum {}', 'enum A', 'enum A { 1 }', 'enum A { B = x }', 'enum A { B C }',
    'enum A { B(Int }', 'record R { a }', 'record R { a: 1 }', 'record R { a: (Int) }', 'record R { a: Int, b: Int }', 'newtype N(String)',
    'newtype N String where a', 'newtype N(String) where 1', 'fn', 'fn f', 'fn f()', 'fn f() -> {}', 'fn f(a) -> A {}', 'fn f(a: A b: B) -> A {}',
    'fn f() -> A {} fn g() -> A {}', 'fn f() -> A {', 'enum A {} x',
  ];
  const bodies = [
    '1 + 2 * 3 - 4 % 5 / 6', 'a || b && c == d < e + f', '!a.b(-c)?.d', '- - 1', '!-x()', 'a +\n\nb', 'a\n+ b', '(1, 2)', '((1))', '()', '[]', '[1,\n2,\n]',
    'f(a = 1, b, c = d == e,)', 'f(\n)', 'process.spawn("x").if', 'Map<Int, String>.new()', 'A < B', 'A < B > (c)', 'A<B>(c)', 'A<B, C', 'A<1>.x', 'a<B>.c', 'A<B>', 'f(A<B>)', 'A<B> + c', 'A<B>\n.c()',
    '"a\\(b)c\\("d\\(e)")"', '"\\(a b)"', '"\\()"', '"\\(1 +)"', 'b"x"', '0x10', 'true; false', 'a;', 'a;;', 'a\n;\n', '{ a; }', '{}',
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
