// The website shows the language as it is: every complete program (one with `task main`) in a
// uvs code block on the site's pages must compile and verify, and the home page's codec
// playground must agree with the golden vectors the VM is tested against.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { compile, encodeModule } from '../src/index.js';
import { decode, encode, hex, json } from '../site/codec.js';
import { RAW, SOURCE, STACK } from '../site/word-end.js';
import { parse } from '../src/compiler/parser.js';
import { Compiler, FnGen } from '../src/compiler/compile.js';
import { CATALOG } from '../src/std.js';

const root = new URL('../', import.meta.url);
const pages = ['index.html', 'README.md', 'CHANGELOG.md', ...['blog', 'docs', 'examples'].flatMap((dir) =>
  fs.readdirSync(new URL(`${dir}/`, root)).filter((n) => /\.(md|html)$/.test(n)).map((n) => `${dir}/${n}`))];

const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
const blocks = (text) => [
  ...[...text.matchAll(/```uvs\n([\s\S]*?)```/g)].map((m) => m[1]),
  ...[...text.matchAll(/<code class="language-uvs"[^>]*>([\s\S]*?)<\/code>/g)].map((m) => unescape(m[1])),
];

test('every complete program on the site compiles', () => {
  let count = 0;
  for (const page of pages) {
    for (const source of blocks(fs.readFileSync(new URL(page, root), 'utf8'))) {
      if (!/\btask main\(/.test(source)) continue;
      assert.doesNotThrow(() => encodeModule(compile(source)), `a program in ${page}`);
      count++;
    }
  }
  assert.ok(count >= 2, `found ${count} programs`);
});

test('the home page trace shows examples/timers.uvs', () => {
  const page = fs.readFileSync(new URL('index.html', root), 'utf8');
  const shown = unescape(page.match(/<code class="language-uvs" data-lines[^>]*>([\s\S]*?)<\/code>/)[1]);
  const file = fs.readFileSync(new URL('examples/timers.uvs', root), 'utf8');
  assert.equal(shown, file.replace(/^\/\/.*\n/, '').trimEnd());
});

test('the article on the compiler shows the compiler as it is', () => {
  const file = fs.readFileSync(new URL('compiler/uvstack.uvs', root), 'utf8');
  const shown = blocks(fs.readFileSync(new URL('blog/compiler.md', root), 'utf8'));
  assert.ok(shown.length >= 5);
  for (const piece of [SOURCE, ...shown.flatMap((block) => block.split(/^ *\/\/ \.\.\.\n/m))]) assert.ok(file.includes(piece), piece);

  // What it shows of `word_end`, as generated and as it is in the module, with the routines it calls
  const compiler = new Compiler(parse(file), 'app', CATALOG);
  const lowered = new FnGen(compiler, (compiler.declare(), compiler.routines.get('word_end'))).lower();
  const names = [...compiler.routines.keys()];
  const written = (code, { mod }) => code.map(([op, ...args]) => {
    if (op === 'CALL') return `CALL ${names[args[0]]}`;
    if (op === 'NATIVE') return `NATIVE ${mod.imports[args[0]].key}`;
    return [op, ...(op === 'SWITCH' ? args[1] : args.map(Number))].join(' ');
  });
  assert.deepEqual(written(lowered.code, compiler.b), RAW);
  const mod = compile(file);
  for (const [name, code] of Object.entries(STACK)) assert.deepEqual(written(mod.functions[names.indexOf(name)].code, { mod }), code, name);
});

test('the playground codec agrees with the golden vectors for Command', () => {
  const vectors = JSON.parse(fs.readFileSync(new URL('test/fixtures/codec-vectors.json', root), 'utf8'))
    .filter(([type, format]) => type === 'app.Command' && format === 'binary');
  assert.ok(vectors.length >= 10);
  for (const [, , input, want] of vectors) {
    const r = decode(Uint8Array.from(Buffer.from(input, 'hex')));
    const got = r.err ? `err ${r.err}` : `ok ${input} ${json(r.ok.name, r.ok.topic, r.ok.body)}`;
    assert.equal(got, want, input);
  }
  const bytes = encode('Publish', 'news', new TextEncoder().encode('hi')).flatMap((s) => s.bytes);
  assert.equal(hex(bytes), '02 04 6e 65 77 73 02 68 69');
});
