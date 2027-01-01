// The VM for WebAssembly (compiler/uvstack.wasm) running `uvstack`, as a page does.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { assemble, compile, disassemble, pack, uvstack, UvstackError } from '../src/index.js';
import { loadProgram } from '../src/wasm.js';
import { build, tempFile, vmSync, VM_PATH } from './helpers.js';
import { matches } from './matches.js';
import { takeApart } from './packed.js';

const at = (name) => fileURLToPath(new URL(`../${name}`, import.meta.url));
const vm = await WebAssembly.compile(fs.readFileSync(at('compiler/uvstack.wasm')));
const PROGRAM = at('compiler/uvstack.uvsb');
/** What the same compiler makes of a source on the native VM. */
function native(source) {
  const out = tempFile(''), r = vmSync([PROGRAM, 'emit', tempFile(source, 'uvs'), out]);
  assert.equal(r.status, 0, r.stderr);
  return fs.readFileSync(out);
}

test('it needs nothing from the page', () => {
  assert.deepEqual(WebAssembly.Module.imports(vm), []);
});

test('it compiles every program in the repository to the module that the native VM does', () => {
  const sources = ['bench', 'compiler', 'examples'].flatMap((dir) => fs.readdirSync(at(dir), { recursive: true }).filter((f) => f.endsWith('.uvs')).map((f) => path.join(dir, f)));
  assert.ok(sources.length > 20 && sources.includes('compiler/uvstack.uvs'));
  for (const name of sources) {
    const source = fs.readFileSync(at(name), 'utf8');
    const r = uvstack(['emit', 'a.uvs', 'a.uvsb'], { 'a.uvs': source });
    assert.deepEqual([r.status, r.stderr], [0, ''], name);
    assert.ok(native(source).equals(r.file('a.uvsb')), name);
  }
  const { source } = matches(+(process.env.UVSTACK_TEST_SEED || 1), 40);
  assert.ok(native(source).equals(compile(source)));
});

test('it packs, unpacks and disassembles, and says what is wrong', () => {
  const hello = 'task main() -> Unit { print("hello") }', listing = disassemble(compile(hello));
  assert.equal((uvstack(['dis', 'a.uvs'], { 'a.uvs': hello })).stdout, listing);
  assert.ok(native(hello).equals((uvstack(['emit', 'a.uva', 'b'], { 'a.uva': listing })).file('b')));
  const wrong = uvstack(['emit', 'a.uvs', 'b'], { 'a.uvs': 'task main() -> Unit {\n  prnt(1)\n}' });
  assert.deepEqual([wrong.status, wrong.stdout, wrong.stderr, wrong.file('b')], [1, '', 'a.uvs:2:7: unknown function prnt\n', null]);
  assert.equal((uvstack(['dis', 'none.uvs'])).stderr, 'none.uvs: no such file or directory\n');
  assert.equal((uvstack([])).status, 2);

  const runtime = new Uint8Array(fs.readFileSync(VM_PATH));
  if (runtime[0] === 35) return; // a wrapper that starts the VM some other way is no runtime to pack
  const box = uvstack(['pack', '--runtime', 'vm', '--applet', 'b=a.uvs', '--applet', 'a=a.uvs', '-o', 'box'], { vm: runtime, 'a.uvs': hello });
  assert.equal(box.status, 0, box.stderr);
  assert.deepEqual(takeApart(box.file('box')).modules, ['a', 'b'].map((name) => ({ name, bytes: compile(hello) })));
  assert.deepEqual(pack({ runtime, modules: ['a', 'b'].map((name) => ({ name, source: hello })), multicall: true }), box.file('box'));
  assert.match((uvstack(['unpack', 'box'], { box: box.file('box') })).stdout, /^multicall .*\na\t\d+\nb\t\d+\n$/);
});

test('the library throws what `uvstack` says is wrong', () => {
  const says = (run, message) => assert.throws(run, (e) => e instanceof UvstackError && (assert.equal(e.message, message), true));
  says(() => compile('task main() -> Unit {\n  prnt(1)\n}'), '2:7: unknown function prnt');
  says(() => compile(''), 'a module must define exactly one `task main() -> Unit`');
  says(() => compile('task main() -> Unit { print("a\\\n") }'), '1:32: unknown escape \\\n'); // it ends with the newline that it quotes
  says(() => assemble('.module 0.4'), 'line 1: a module must begin with ".module 0.5"');
  says(() => pack({ runtime: new Uint8Array(20), modules: [] }), 'nothing to pack');
  assert.throws(() => disassemble(new Uint8Array(3)), UvstackError);
});

test('a program of any kind runs, as far as it needs no more than files', () => {
  const run = (source, args, files) => loadProgram(vm, build(source))(args, files);
  const r = run(`task work(n: Int) -> Int { n * n }
task main() -> Unit {
  let job = spawn work(12)
  wait { job.Done(n) => print("\\(n)"); job.Error(err) => exit(1) }
  let kept = Map<Int, List<String>>.new()
  for i in 60000 { kept.set(i % 500, ["\\(i)", args()[0]]) } // enough to collect a few times
  print("\\(kept.len()) \\(kept.get(499) == Some(["59999", "caf\u00e9"]))")
  let opening = fs.open("out", CreateAppend)
  let file = wait { opening.Opened(file) => file; opening.Error(err) => exit(2) }
  defer file.close()
  let writing = file.write_all(b" more")
  wait { writing.Written(n) => eprint("\\(n)"); writing.Error(err) => exit(3) }
  exit(7)
}`, ['caf\u00e9'], { out: 'some' });
  assert.deepEqual([r.status, r.stdout, r.stderr, Buffer.from(r.file('out')).toString()], [7, '144\n500 true\n', '5\n', 'some more']);

  const cwd = run('task main() -> Unit { print("\\(process.cwd())") }');
  assert.deepEqual([cwd.status, cwd.stderr], [70, 'ENOSYS: process.cwd is not available here\n']);
  assert.match((run('task main() -> Unit { print("\\([1][args().len()])") }', ['x'])).stderr, /out of range/);
  const bad = compile('task main() -> Unit { print("x") }');
  assert.throws(() => loadProgram(vm, bad.slice(0, 40)), /^Error: invalid module: /);
  // A run leaves nothing for the next.
  const count = loadProgram(vm, build(`task main() -> Unit {
  let opening = fs.open("log", Read)
  wait { opening.Opened(file) => { file.close(); print("found") }; opening.Error(err) => print("none") }
}`));
  assert.deepEqual([{ log: '' }, {}, { log: 'x' }, {}].map((files) => count([], files).stdout), ['found\n', 'none\n', 'found\n', 'none\n']);
});
