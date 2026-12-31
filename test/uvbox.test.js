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
  // `head` may stop before it has read all of its input.
  if (r.error && r.error.code !== 'EPIPE') throw r.error;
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
  assert.equal(info.uvsb, '0.5');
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

test('a signal ignored at startup stays ignored', async () => {
  // As after `trap '' TERM` or in a background job of a non-interactive shell.
  const { spawn } = await import('node:child_process');
  const child = spawn('/bin/sh', ['-c', `trap '' TERM INT; exec "$0" sleep 1`, box]);
  await sleep(200);
  child.kill('SIGTERM');
  child.kill('SIGINT');
  assert.equal(await new Promise((r) => child.on('close', r)), 0);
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
  assert.equal(applet('wc', ['-w'], { input: ' one\ttwo\r\n\n three\u00a0still \v\f' }).text, '3\n');
  assert.equal(applet('wc', ['-cw', 'nums'], { cwd: dir }).text, `1000 ${nums.length} nums\n`);
  assert.equal(applet('wc', [], { input: 'a b\nc' }).text, '1 3 5\n');
  // A word may run from one chunk into the next.
  assert.equal(applet('wc', ['-lw'], { input: `${'x'.repeat(300_000)} ${'yz '.repeat(100_000)}` }).text, '0 100001\n');
  for (const bad of [['-m'], ['-lm'], ['a', 'b']]) assert.equal(applet('wc', bad).status, 2);
  assert.equal(applet('head', [], { input: nums }).text, nums.split('\n').slice(0, 10).join('\n') + '\n');
  assert.equal(applet('head', ['-n', '2', 'nums'], { cwd: dir }).text, '1\n2\n');
  assert.equal(applet('head', ['-c', '3'], { input: nums }).text, '1\n2');
  assert.equal(applet('head', ['-c', '0'], { input: nums }).text, '');
  for (const bad of [['-n', 'x'], ['-n'], ['-x'], ['nums', '-n', '1']]) assert.equal(applet('head', bad).status, 2);
  const t1 = path.join(dir, 't1');
  assert.equal(applet('tee', [t1], { input: 'abc' }).text, 'abc');
  assert.equal(applet('tee', ['-a', t1], { input: 'def' }).text, 'def');
  assert.equal(applet('tee', [path.join(dir, 'none', 't'), t1 + 'b'], { input: 'xyz' }).status, 1); // one fails, the other is written
  assert.equal(fs.readFileSync(t1 + 'b', 'utf8'), 'xyz');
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

// ---- milestone B: process supervision, sockets and following files

import { spawn } from 'node:child_process';
import net from 'node:net';

/** Start the packed box with arguments; resolves { status, stdout, stderr } on exit. */
function launch(args, { input } = {}) {
  const child = spawn(box, args, { stdio: ['pipe', 'pipe', 'pipe'] });
  if (input !== undefined) child.stdin.end(input);
  let stdout = '', stderr = '';
  child.stdout.on('data', (d) => { stdout += d; });
  child.stdin.on('error', () => {}); // a child that exits early closes its input
  child.stderr.on('data', (d) => { stderr += d; });
  const killer = setTimeout(() => child.kill('SIGKILL'), 15_000); // an outer deadline: fail, don't hang
  const done = new Promise((resolve) => child.on('close', (status, signal) => { clearTimeout(killer); resolve({ status, signal, stdout, stderr }); }));
  return { child, done, output: () => stdout };
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('timeout: deadlines, child status, signals, kill-after, missing commands', async () => {
  const t0 = Date.now();
  assert.equal(exec(box, ['timeout', '1', 'sleep', '10']).status, 124);
  assert.ok(Date.now() - t0 < 3000);
  assert.equal(exec(box, ['timeout', '5', 'sh', '-c', 'exit 3']).status, 3);
  assert.equal(exec(box, ['timeout', '5', 'sh', '-c', 'kill -KILL $$']).status, 137);
  assert.equal(exec(box, ['timeout', '-k', '1', '1', 'sh', '-c', 'trap "" TERM; exec sleep 10']).status, 137);
  assert.equal(exec(box, ['timeout', '-s', 'INT', '1', 'sleep', '10']).status, 124);
  assert.equal(exec(box, ['timeout', '0', 'true']).status, 0);
  assert.equal(exec(box, ['timeout', '1', 'no-such-command-x']).status, 127);
  assert.equal(exec(box, ['timeout', 'x', 'true']).status, 125);
  assert.equal(exec(box, ['timeout', '-s', 'NOPE', '1', 'true']).status, 125);
  // The child shares our streams.
  assert.equal(exec(box, ['timeout', '5', 'echo', 'through']).stdout.toString(), 'through\n');
  // SIGTERM to timeout is passed on; the child's death by it is reported as 128 + 15.
  const run = launch(['timeout', '30', 'sleep', '30']);
  await sleep(300);
  run.child.kill('SIGTERM');
  assert.equal((await run.done).status, 143);
});

test('nc: a transfer both ways, half-close, peer close with input open, errors', async () => {
  // A server that answers with the byte count only after our side has half-closed.
  const server = net.createServer({ allowHalfOpen: true }, (sock) => {
    let n = 0;
    sock.on('data', (d) => { n += d.length; });
    sock.on('end', () => setTimeout(() => sock.end(`got ${n}\n`), 100));
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = String(server.address().port);
  const big = Buffer.alloc(4 << 20, 'x'); // well past any pipe or socket buffer
  // Spawned asynchronously: the servers run in this process's event loop.
  const r = await launch(['nc', 'localhost', port], { input: big }).done;
  assert.equal(r.stdout, `got ${big.length}\n`);
  assert.equal(r.status, 0);
  server.close();

  // The peer closes while our input stays open: nc exits instead of waiting for input.
  const closer = net.createServer((sock) => sock.end('bye\n'));
  await new Promise((res) => closer.listen(0, '127.0.0.1', res));
  const t0 = Date.now();
  const run = launch(['nc', '127.0.0.1', String(closer.address().port)]);
  const out = await run.done;
  assert.equal(out.stdout, 'bye\n');
  assert.equal(out.status, 0);
  assert.ok(Date.now() - t0 < 3000);
  run.child.stdin.destroy();
  closer.close();

  // Listening mode, fed by our own client.
  const probe = net.createServer(); // finds a port that is free
  await new Promise((res) => probe.listen(0, '127.0.0.1', res));
  const free = String(probe.address().port);
  await new Promise((res) => probe.close(res));
  const listening = launch(['nc', '-l', free]);
  await sleep(300);
  const client = await launch(['nc', '127.0.0.1', free], { input: 'over the wire' }).done;
  assert.equal(client.status, 0);
  listening.child.stdin.end();
  assert.equal((await listening.done).stdout, 'over the wire');

  assert.equal((await launch(['nc', '127.0.0.1', '1']).done).status, 1);
  assert.equal(exec(box, ['nc', 'x']).status, 2);
});

test('tail: last lines, and -f follows growth and truncation', async () => {
  const nums = Array.from({ length: 50 }, (_, i) => `${i + 1}`).join('\n') + '\n';
  assert.equal(applet('tail', ['-n', '2'], { input: nums }).text, '49\n50\n');
  assert.equal(applet('tail', [], { input: 'a\nb' }).text, 'a\nb');
  assert.equal(applet('tail', ['-n', '0'], { input: nums }).text, '');
  for (const [n, input, want] of [[3, '', ''], [1, '\n', '\n'], [2, 'a\n\n\n', '\n\n'], [1, 'a\nb', 'b'], [9, 'a\nb\n', 'a\nb\n']]) assert.equal(applet('tail', ['-n', `${n}`], { input }).text, want);
  // Lines longer than a chunk, and more lines than the last chunk holds.
  const long = `x\n${'y'.repeat(200_000)}\n${'z'.repeat(100_000)}\n`;
  assert.equal(applet('tail', ['-n', '2'], { input: long }).text, long.slice(2));
  const many = 'line\n'.repeat(60_000);
  assert.equal(applet('tail', ['-n', '40000'], { input: many }).text, many.slice(0, 200_000));
  assert.equal(applet('tail', ['-f']).status, 2); // -f needs a file
  const file = path.join(dir, 'grow.log');
  fs.writeFileSync(file, 'one\ntwo\n');
  const run = launch(['tail', '-f', '-s', '1', '-n', '1', file]);
  await sleep(300);
  fs.appendFileSync(file, 'three\n');
  await sleep(1500);
  fs.writeFileSync(file, 'x\n'); // truncated
  await sleep(1500);
  fs.appendFileSync(file, 'four\n');
  await sleep(1500);
  run.child.kill('SIGINT');
  const out = await run.done;
  assert.equal(out.stdout, 'two\nthree\nx\nfour\n');
  assert.match(out.stderr, /file truncated/);
  assert.equal(out.status, 130);
});

test('watch: runs one at a time, then stops its child when stopped', async () => {
  const marker = path.join(dir, 'watch-runs');
  const run = launch(['watch', '-n', '1', 'sh', '-c', `echo run >> "${marker}"; exec sleep 30`]);
  await sleep(700);
  run.child.kill('SIGTERM');
  const out = await run.done;
  assert.equal(out.status, 143);
  assert.match(out.stdout, /^Every 1s: sh -c/);
  assert.equal(fs.readFileSync(marker, 'utf8'), 'run\n'); // the long run was not overlapped
  const runs = launch(['watch', '-n', '1', 'echo', 'tick']);
  await sleep(2500);
  runs.child.kill('SIGTERM');
  const ticks = (await runs.done).stdout.match(/^tick$/gm).length;
  assert.ok(ticks >= 2 && ticks <= 3, `ran ${ticks} times`);
});
