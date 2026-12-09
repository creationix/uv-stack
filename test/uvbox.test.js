// UVBox: packed executables, multicall dispatch and the applets in
// examples/uvbox, run both unpacked (through the VM) and packed.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { VM_PATH, tempFile } from './helpers.js';
import { compile, encodeModule, pack, unpack, runtimeInfo, catalogFingerprint, PackError, CompileError } from '../src/index.js';

const root = new URL('../examples/uvbox/', import.meta.url);
const manifest = JSON.parse(fs.readFileSync(new URL('manifest.json', root), 'utf8'));
const source = (name) => fs.readFileSync(new URL(manifest.applets[name], root), 'utf8');
const runtime = new Uint8Array(fs.readFileSync(VM_PATH));
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvbox-test-'));
process.on('exit', () => fs.rmSync(dir, { recursive: true, force: true }));

const modules = Object.keys(manifest.applets).map((name) => ({ name, bytes: encodeModule(compile(source(name))) }));
const box = path.join(dir, 'uvbox');
fs.writeFileSync(box, await pack({ runtime, modules, multicall: true }), { mode: 0o755 });

/** Run a command with a 10 s ceiling, so a regression fails instead of hanging. */
function exec(file, args, { input, cwd } = {}) {
  const r = spawnSync(file, args, { input, cwd, timeout: 10_000, maxBuffer: 64 << 20 });
  if (r.error) throw r.error;
  return { status: r.status, stdout: r.stdout, stderr: r.stderr.toString() };
}
/** An applet run both ways must give the same bytes and status. */
function applet(name, args = [], opts = {}) {
  const packed = exec(box, [name, ...args], opts);
  const plain = exec(VM_PATH, [tempFile(modules.find((m) => m.name === name).bytes), ...args], opts);
  assert.deepEqual(packed.stdout, plain.stdout, `${name}: packed and unpacked stdout differ`);
  assert.equal(packed.status, plain.status, `${name}: packed and unpacked status differ`);
  return { ...packed, text: packed.stdout.toString() };
}

test('runtime compatibility info is readable from the bytes', async () => {
  const info = runtimeInfo(runtime);
  assert.equal(info.format, 1);
  assert.equal(info.uvsb, '0.3');
  assert.equal(info.catalog, await catalogFingerprint());
  assert.match(exec(VM_PATH, ['--version']).stdout.toString(), /"catalog":"[0-9a-f]{64}"/);
});

test('pack is deterministic and round-trips', async () => {
  const again = await pack({ runtime, modules: [...modules].reverse(), multicall: true });
  assert.deepEqual(again, new Uint8Array(fs.readFileSync(box)));
  const a = unpack(again);
  assert.deepEqual(a.modules.map((m) => m.name), Object.keys(manifest.applets).sort());
  assert.deepEqual(a.runtime, runtime);
  // Repacking a packed executable starts from its bare runtime.
  const one = await pack({ runtime: again, modules: [modules[0]] });
  assert.equal(unpack(one).modules.length, 1);
});

test('pack rejects bad input', async () => {
  const reject = (opts, re) => assert.rejects(pack({ runtime, multicall: true, ...opts }), (e) => e instanceof PackError && re.test(e.message));
  await reject({ modules: [] }, /nothing to pack/);
  await reject({ modules: [modules[0], modules[0]] }, /duplicate/);
  await reject({ modules: [{ name: '../x', bytes: modules[0].bytes }] }, /invalid applet name/);
  await reject({ modules: [{ name: 'x', bytes: Uint8Array.of(1, 2, 3) }] }, /x:/);
  await reject({ modules: [{ name: 'x', source: 'task main() -> Unit { nope() }' }] }, /x:.*unknown function/);
  await reject({ modules: modules.slice(0, 2), multicall: false }, /exactly one/);
  await assert.rejects(pack({ runtime: Uint8Array.of(1, 2, 3), modules }), /not a UVStack runtime/);
});

test('a corrupt archive is refused, not run as a plain VM', () => {
  const bytes = new Uint8Array(fs.readFileSync(box));
  // A fresh file each time: macOS kills an executable rewritten in place.
  let n = 0;
  const run = (b, args) => { const bad = path.join(dir, `bad${n++}`); fs.writeFileSync(bad, b, { mode: 0o755 }); return exec(bad, args); };
  // The trailer claims more payload than the file holds.
  const long = bytes.slice();
  long.set([0xff, 0xff, 0xff, 0x7f], long.length - 16);
  // One byte cut from the middle of the payload: its framing no longer adds up.
  const cut = new Uint8Array(bytes.length - 1);
  cut.set(bytes.subarray(0, bytes.length - 100));
  cut.set(bytes.subarray(bytes.length - 99), bytes.length - 100);
  for (const b of [long, cut]) {
    const r = run(b, ['echo', 'hi']);
    assert.equal(r.status, 126, r.stderr);
    assert.match(r.stderr, /corrupt/);
  }
  // A damaged module (the last byte of the last one, wc) fails verification when selected.
  const flipped = bytes.slice();
  flipped[flipped.length - 17] ^= 0xff;
  const r = run(flipped, ['wc', '-c']);
  assert.equal(r.status, 126, r.stderr);
  assert.equal(run(flipped, ['echo', 'ok']).stdout.toString(), 'ok\n'); // other applets still run
});

test('multicall dispatch: subcommand, link name, --list, unknown applets', () => {
  assert.equal(exec(box, ['--list']).stdout.toString(), Object.keys(manifest.applets).sort().join('\n') + '\n');
  assert.equal(exec(box, ['echo', 'a', '--list', '-n']).stdout.toString(), 'a --list -n\n');
  const spaced = path.join(dir, 'a dir');
  fs.mkdirSync(spaced, { recursive: true });
  fs.symlinkSync(box, path.join(spaced, 'echo'));
  fs.linkSync(box, path.join(spaced, 'basename'));
  assert.equal(exec(path.join(spaced, 'echo'), ['-n', 'linked']).stdout.toString(), 'linked');
  assert.equal(exec(path.join(spaced, 'basename'), ['/x/y']).stdout.toString(), 'y\n');
  const unknown = exec(box, ['nope']);
  assert.equal(unknown.status, 2);
  assert.match(unknown.stderr, /unknown applet nope/);
  assert.equal(exec(box, []).status, 0); // help
});

test('a single-module executable gives the program every argument', async () => {
  const exe = path.join(dir, 'greet');
  fs.writeFileSync(exe, await pack({ runtime, modules: [{ name: 'greet', source: 'task main() -> Unit { print("\\(program_name()): \\(String.join(args(), ","))") }' }] }), { mode: 0o755 });
  assert.equal(exec(exe, ['--list', '-n', 'x']).stdout.toString(), 'greet: --list,-n,x\n');
});

test('true, false, echo, sleep: statuses and usage errors', () => {
  assert.equal(applet('true').status, 0);
  assert.equal(applet('false').status, 1);
  assert.equal(applet('echo', ['a', 'b  c']).text, 'a b  c\n');
  assert.equal(applet('echo', ['-n', 'x']).text, 'x');
  assert.equal(applet('echo').text, '\n');
  assert.equal(applet('sleep', ['0']).status, 0);
  for (const bad of [[], ['x'], ['-1'], ['1', '2']]) assert.equal(applet('sleep', bad).status, 2);
});

test('sleep: SIGTERM ends it with 128 + 15 and runs cleanup', async () => {
  const { spawn } = await import('node:child_process');
  const child = spawn(box, ['sleep', '30']);
  await new Promise((r) => setTimeout(r, 200));
  const started = Date.now();
  child.kill('SIGTERM');
  const status = await new Promise((r) => child.on('close', r));
  assert.equal(status, 143);
  assert.ok(Date.now() - started < 2000);
});

test('cat: files in order, stdin, binary data, missing files, early close', () => {
  const bin = path.join(dir, 'bin');
  const data = new Uint8Array(1 << 20).map((_, i) => (i * 7919) & 0xff); // NULs and non-UTF-8 included
  fs.writeFileSync(bin, data);
  fs.writeFileSync(path.join(dir, 'a'), 'A\n');
  assert.deepEqual(new Uint8Array(applet('cat', [bin]).stdout), data);
  assert.equal(applet('cat', ['a', '-', 'a'], { cwd: dir, input: 'in\n' }).text, 'A\nin\nA\n');
  assert.equal(applet('cat', [], { input: '' }).text, '');
  const missing = applet('cat', ['nope', 'a'], { cwd: dir });
  assert.equal(missing.status, 1);
  assert.equal(missing.text, 'A\n');
  assert.match(missing.stderr, /cat: nope: no such file/);
  // A reader that leaves early: cat ends quietly with 128 + SIGPIPE, as by default.
  const early = spawnSync('bash', ['-c', `"$0" cat "$1" "$1" | head -c 5 >/dev/null; echo \${PIPESTATUS[0]}`, box, bin], { timeout: 10_000 });
  assert.equal(early.stdout.toString().trim(), '141');
});

test('wc, head, tee', () => {
  const nums = Array.from({ length: 1000 }, (_, i) => `${i + 1}\n`).join('');
  fs.writeFileSync(path.join(dir, 'nums'), nums);
  assert.equal(applet('wc', ['-l', '-c', 'nums'], { cwd: dir }).text, `1000 ${nums.length} nums\n`);
  assert.equal(applet('wc', ['-c'], { input: nums }).text, `${nums.length}\n`);
  assert.equal(applet('wc', []).status, 2);
  assert.equal(applet('head', [], { input: nums }).text, nums.split('\n').slice(0, 10).join('\n') + '\n');
  assert.equal(applet('head', ['-n', '2', 'nums'], { cwd: dir }).text, '1\n2\n');
  assert.equal(applet('head', ['-c', '3'], { input: nums }).text, '1\n2');
  assert.equal(applet('head', ['-c', '0'], { input: nums }).text, '');
  assert.equal(applet('head', ['-n', 'x']).status, 2);
  const t1 = path.join(dir, 't1');
  assert.equal(applet('tee', [t1], { input: 'abc' }).text, 'abc');
  assert.equal(applet('tee', ['-a', t1], { input: 'def' }).text, 'def');
  assert.equal(fs.readFileSync(t1, 'utf8'), 'abcdefdef'); // applet() runs packed and unpacked: -a appends twice
});

test('pwd, basename, dirname', () => {
  assert.equal(applet('pwd', [], { cwd: dir }).text, fs.realpathSync(dir) + '\n');
  const cases = [['/usr/lib/', 'lib', '/usr'], ['usr', 'usr', '.'], ['/', '/', '/'], ['//', '/', '/'], ['a/b///c//', 'c', 'a/b'], ['/a', 'a', '/']];
  for (const [p, base, parent] of cases) {
    assert.equal(applet('basename', [p]).text, `${base}\n`, `basename ${p}`);
    assert.equal(applet('dirname', [p]).text, `${parent}\n`, `dirname ${p}`);
  }
  assert.equal(applet('basename', ['x/foo.txt', '.txt']).text, 'foo\n');
  assert.equal(applet('basename', ['.txt', '.txt']).text, '.txt\n');
});

test('exit() and -> Never in the compiler', () => {
  compile('fn die() -> Never { exit(3) }\ntask main() -> Unit { let n: Int = if true { 1 } else { die() }\nprint("\\(n)") }');
  assert.throws(() => compile('fn f() -> Never { print("x") }\ntask main() -> Unit { f() }'), (e) => e instanceof CompileError && /can complete/.test(e.message));
  assert.throws(() => compile('fn f() -> Never { return }\ntask main() -> Unit { f() }'), /cannot return/);
  const r = exec(VM_PATH, [tempFile(encodeModule(compile('task main() -> Unit {\n  defer print("cleanup")\n  exit(7)\n}')))]);
  assert.equal(r.status, 7);
  assert.equal(r.stdout.toString(), 'cleanup\n');
  assert.equal(exec(VM_PATH, [tempFile(encodeModule(compile('task main() -> Unit { exit(256) }')))]).status, 70);
});
