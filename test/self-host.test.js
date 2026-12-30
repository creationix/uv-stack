// The compiler written in UVStack (compiler/uvstack.uvs) against the one in JS.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { lex, CompileError } from '../src/compiler/lexer.js';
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

/** What each lexer makes of a source: its tokens, or its error. */
function inJs(source) {
  try { return lex(source).map(printed); } catch (e) {
    if (!(e instanceof CompileError)) throw e;
    return e.message;
  }
}
function inUvs(source) {
  const r = vmSync([compiler, 'tokens', tempFile(source, 'uvs')]);
  if (r.status === 1) return r.stderr.slice(0, -1);
  assert.equal(r.status, 0, r.stderr);
  // A number is printed as it was written, since it may not fit an Int.
  return r.stdout.split('\n').slice(0, -1).map((line) => JSON.parse(line, (key, v) => (key === 'Number' ? BigInt(v) : v)));
}

const programs = ['bench', 'compiler', 'examples'].flatMap((dir) =>
  fs.readdirSync(path.join(root, dir), { recursive: true }).filter((f) => f.endsWith('.uvs')).map((f) => path.join(dir, f)));

test('both lexers read every program in the repository alike, this compiler included', () => {
  assert.ok(programs.length > 20 && programs.includes('compiler/uvstack.uvs'));
  for (const file of programs) {
    const source = fs.readFileSync(path.join(root, file), 'utf8');
    assert.deepEqual(inUvs(source), inJs(source), file);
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
  for (const source of sources) assert.deepEqual(inUvs(source), inJs(source), JSON.stringify(source));
});
