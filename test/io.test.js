// Host operations end to end: the worked programs and the behavioral
// conformance cases that need real sockets, files and processes.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import dgram from 'node:dgram';
import { once } from 'node:events';
import { spawn, spawnSync } from 'node:child_process';
import { runSource, start, until, sleep, hex, tempFile, build, vmSync, VM_PATH } from './helpers.js';

const example = (name) => fs.readFileSync(new URL(`../examples/${name}.uvs`, import.meta.url), 'utf8');
const swap = (text, from, to) => { assert.ok(text.includes(from), `example no longer contains ${from}`); return text.replace(from, to); };

test('TCP echo: an idle client does not block a busy one', async () => {
  // The spec program, bound to an ephemeral port that it reports.
  let src = swap(example('tcp-echo'), '1337', '0');
  src = swap(src, 'listener.Ready => {}', 'listener.Ready(port) => print("\\(port)")');
  const { stop, out, done } = start(src);
  const port = +(await until(() => out[0], 'listening port'));

  const idle = net.connect({ port, host: '127.0.0.1' });
  await once(idle, 'connect');
  const busy = net.connect({ port, host: '127.0.0.1', allowHalfOpen: true });
  const payload = Buffer.from([0, 255, 65, 10, 13, 0, 128, 200]);
  const chunks = [];
  busy.on('data', (c) => chunks.push(c));
  busy.end(payload); // send binary data, then half-close
  await once(busy, 'end');
  assert.deepEqual(Buffer.concat(chunks), payload);

  const big = Buffer.alloc(300_000, 7);
  let got = 0;
  idle.on('data', (c) => { got += c.length; });
  idle.write(big);
  await until(() => got === big.length, 'independent echo');
  idle.destroy();
  stop();
  await done;
});

test('UDP publish/subscribe conformance', async () => {
  let src = swap(example('udp-pubsub'), '9000', '0');
  src = swap(src, 'defer socket.close()', 'defer socket.close()\n  print("\\(udp.local(socket).port)")');
  const { stop, out, err, done } = start(src);
  const port = +(await until(() => out[0], 'bound port'));

  const client = async () => {
    const sock = dgram.createSocket('udp4');
    sock.bind(0, '127.0.0.1');
    await once(sock, 'listening');
    const inbox = [];
    sock.on('message', (m) => inbox.push(m.toString('hex')));
    return { inbox, send: (h) => new Promise((r) => sock.send(Buffer.from(hex(h)), port, '127.0.0.1', r)), close: () => sock.close() };
  };
  const [a, b, c] = [await client(), await client(), await client()];
  const SUB = '01 03 61 2e 62', UNSUB = '03 03 61 2e 62', PUB = '02 03 61 2e 62 03 00 ff 41', MSG = '0103612e620300ff41';

  await a.send(SUB); await a.send(SUB); await b.send(SUB);
  await c.send(PUB);
  await until(() => a.inbox.length && b.inbox.length, 'first delivery');
  await sleep(30);
  assert.deepEqual([a.inbox, b.inbox, c.inbox], [[MSG], [MSG], []], 'one message each for A and B, none for C');

  // Malformed packets are discarded and cannot change membership.
  await c.send('01 03 61 2e 62 00');  // trailing bytes
  await c.send('05 03 61 2e 62');     // unknown command tag
  await c.send('04 00');              // a Ping with trailing bytes
  await c.send('01 00');              // topic rejected by the predicate
  await c.send('01 03 61');           // truncated
  await a.send(UNSUB);
  await c.send(PUB);
  await until(() => b.inbox.length === 2, 'second delivery');
  await sleep(30);
  assert.deepEqual([a.inbox.length, b.inbox.length, c.inbox.length], [1, 2, 0], 'after A unsubscribes only B receives');

  // A Ping, a case without fields, is answered with a Pong.
  await c.send('04');
  await until(() => c.inbox.length === 1, 'pong');
  assert.deepEqual(c.inbox, ['02']);

  for (const x of [a, b, c]) x.close();
  stop();
  await done;
  assert.deepEqual(err, []);
});

test('TCP broker: fanout, framing across chunks, ping, and departures', async () => {
  let src = swap(example('broker'), 'None => 9000', 'None => 0');
  src = swap(src, 'listener.Ready(_) => continue', 'listener.Ready(port) => { print("\\(port)"); continue }');
  const { stop, out, err, done } = start(src);
  const port = +(await until(() => out[0], 'listening port'));

  // A frame is a packet encoded as wire Bytes: its length, then the packet.
  const frame = (h) => { const p = Buffer.from(hex(h)); return Buffer.concat([Buffer.from([p.length]), p]); };
  const client = async () => {
    const sock = net.connect({ port, host: '127.0.0.1' });
    await once(sock, 'connect');
    const state = { inbox: Buffer.alloc(0), closed: false };
    sock.on('data', (d) => { state.inbox = Buffer.concat([state.inbox, d]); });
    sock.on('close', () => { state.closed = true; });
    sock.on('error', () => {});
    return Object.assign(state, { sock, send: (b) => sock.write(b) });
  };
  const SUB = '01 03 61 2e 62', UNSUB = '03 03 61 2e 62', PUB = '02 03 61 2e 62 03 00 ff 41';
  const MSG = frame('01 03 61 2e 62 03 00 ff 41').toString('hex'), PONG = '0102';
  const [a, b, c] = [await client(), await client(), await client()];

  // A subscribes with two frames in one write; B's frame arrives in two pieces.
  a.send(Buffer.concat([frame(SUB), frame('04')]));
  const sub = frame(SUB);
  b.send(sub.subarray(0, 3));
  await sleep(20);
  b.send(Buffer.concat([sub.subarray(3), frame('04')]));
  await until(() => a.inbox.length === 2 && b.inbox.length === 2, 'pongs');
  assert.deepEqual([a.inbox.toString('hex'), b.inbox.toString('hex')], [PONG, PONG]);

  c.send(frame(PUB));
  await until(() => a.inbox.length > 2 && b.inbox.length > 2, 'first delivery');
  await sleep(30);
  assert.deepEqual([a.inbox.toString('hex'), b.inbox.toString('hex'), c.inbox.length], [PONG + MSG, PONG + MSG, 0]);

  // A unsubscribes, B leaves: the next publish reaches no one, and the broker carries on.
  a.send(frame(UNSUB));
  b.sock.destroy();
  await sleep(30);
  c.send(Buffer.concat([frame(PUB), frame('04')]));
  await until(() => c.inbox.length === 2, 'pong after publishing');
  await sleep(30);
  assert.equal(a.inbox.toString('hex'), PONG + MSG, 'nothing more for A');

  // A packet that does not decode ends that connection only.
  c.send(frame('05 00'));
  await until(() => c.closed, 'invalid packet closes the connection');
  a.send(frame('04'));
  await until(() => a.inbox.toString('hex') === PONG + MSG + PONG, 'A still served');

  a.sock.destroy();
  stop();
  await done;
  assert.deepEqual(err, []);
});

test('TCP client: connect, write, read back, connection errors', async () => {
  const server = net.createServer((sock) => sock.on('data', (d) => sock.end(d.toString().toUpperCase())));
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const src = (port) => `
task main() -> Unit {
  let connecting = tcp.connect(endpoint.parse("127.0.0.1", ${port}))
  let peer = wait {
    connecting.Done(stream) => stream
    connecting.Error(e) => { print("connect failed: \\(e.code)"); return }
  }
  defer peer.close()
  let sent = peer.write(b"shout")
  wait { sent.Done => {}
    sent.Error(e) => log(e) }
  loop {
    let read = peer.read()
    wait {
      read.Data(chunk) => match String.from_utf8(chunk) { Some(s) => print(s)
        None => print("binary") }
      read.Eof => break
      read.Error(e) => { log(e); break }
    }
  }
  let closed = peer.released()
  peer.close()
  wait { closed.Done => print("released")
    closed.Error(e) => log(e) }
}`;
  assert.deepEqual(await runSource(src(server.address().port)), ['SHOUT', 'released']);
  const port = server.address().port;
  server.close();
  await once(server, 'close');
  assert.deepEqual(await runSource(src(port)), ['connect failed: ECONNREFUSED']);
});

test('files: write, close, reopen, read to EOF, missing file', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-'));
  const file = path.join(dir, 'note.txt');
  const out = await runSource(`
task open(path: String, mode: OpenMode) -> Option<File> {
  let opening = fs.open(path, mode)
  wait {
    opening.Opened(file) => Some(file)
    opening.Error(e) => { print("open failed: \\(e.code)"); None }
  }
}
task write(path: String, mode: OpenMode, text: Bytes) -> Unit {
  match open(path, mode) {
    None => {}
    Some(file) => {
      let writing = file.write_all(text)
      wait { writing.Written(n) => print("wrote \\(n)")
        writing.Error(e) => log(e) }
      let closing = fs.close(file)
      wait { closing.Closed => {}
        closing.Error(e) => log(e) }
    }
  }
}
task main() -> Unit {
  let path = match args().get(0) { Some(p) => p
    None => return }
  write(path, CreateTruncate, b"hello ")
  write(path, OpenMode.CreateAppend, b"files")
  match open(path, Read) {
    None => {}
    Some(file) => {
      defer file.close()
      let mut parts: List<Bytes> = []
      loop {
        let reading = file.read(4)
        wait {
          reading.Data(chunk) => { parts = [Bytes.concat(parts), chunk] }
          reading.Eof => break
          reading.Error(e) => { log(e); break }
        }
      }
      match String.from_utf8(Bytes.concat(parts)) { Some(s) => print(s)
        None => print("not text") }
    }
  }
  open("\\(path).missing", Read);
}`, { args: [file] });
  assert.deepEqual(out, ['wrote 6', 'wrote 5', 'hello files', 'open failed: ENOENT']);
  assert.equal(fs.readFileSync(file, 'utf8'), 'hello files');
  fs.rmSync(dir, { recursive: true });
});

// A file operation that is all a program waits for is done in place, and any other on a worker thread.
test('operations on a file keep their order, wherever each is done', async () => {
  const file = tempFile('', 'txt');
  await runSource(`
task put(file: File, text: String) -> Unit {
  let writing = fs.write_all(file, text.bytes())
  wait { writing.Written(_) => {}; writing.Error(e) => { print(e.message); exit(1) } }
}
task main() -> Unit {
  let opening = fs.open(args()[0], CreateTruncate)
  let file = wait { opening.Opened(f) => f; opening.Error(e) => { print(e.message); exit(1) } }
  defer file.close()
  for i in 50 {
    put(file, "a\\(i) ")
    let one = fs.write_all(file, b"b ")
    let two = fs.write_all(file, b"c ")
    wait { two.Written(_) => {}; two.Error(e) => { print(e.message); exit(1) } }
    wait { one.Written(_) => {}; one.Error(e) => { print(e.message); exit(1) } }
    let tick = timer.start(1, 0)
    defer tick.close()
    put(file, "d ")
    wait { tick.Tick => {} }
    let left = spawn put(file, "e ")
    let right = spawn put(file, "f\\n")
    wait { right.Done(_) => {}; right.Error(_) => {} }
    wait { left.Done(_) => {}; left.Error(_) => {} }
  }
}
`, { args: [file] });
  assert.equal(fs.readFileSync(file, 'utf8'), Array.from({ length: 50 }, (_, i) => `a${i} b c d e f\n`).join(''));
});

test('temporary directories, permissions and removal', { skip: process.platform === 'win32' }, () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-test-'));
  const r = vmSync([tempFile(build(`
task ended(what: String, step: Source<FsEvent>) -> Unit {
  wait {
    step.Done => print("\\(what): done")
    step.Error(err) => print("\\(what): \\(err.code)")
  }
}
task made(template: String) -> Option<String> {
  let making = fs.mkdtemp(template)
  wait {
    making.Done(path) => Some(path)
    making.Error(err) => { print("mkdtemp: \\(err.code)"); None }
  }
}
task main() -> Unit {
  print(os.tmpdir())
  print(process.exepath())
  made("\\(args()[0])/none/x-XXXXXX")
  let dir = match made("\\(args()[0])/x-XXXXXX") { Some(dir) => dir; None => return }
  print(dir)
  let path = "\\(dir)/file"
  let opening = fs.open(path, CreateTruncate)
  let file = wait { opening.Opened(file) => file; opening.Error(err) => exit(1) }
  let writing = file.write_all(b"hi")
  let changing = file.chmod(448)
  let asking = file.stat()
  wait { asking.Done(info) => print("\\(info.size) \\(info.mode % 4096)"); asking.Error(err) => exit(1) }
  ended("chmod", changing)
  let closing = fs.close(file)
  wait { closing.Closed => {}; closing.Error(err) => exit(1) }
  ended("rmdir, not empty", fs.rmdir(dir))
  ended("unlink", fs.unlink(path))
  ended("unlink again", fs.unlink(path))
  ended("rmdir", fs.rmdir(dir))
  fs.unlink("a\\0b").dispose()
}`)), dir]);
  const lines = r.stdout.trimEnd().split('\n');
  assert.equal(lines[0], os.tmpdir());
  assert.equal(lines[2], 'mkdtemp: ENOENT');
  assert.match(lines[3], /x-[A-Za-z0-9]{6}$/);
  assert.equal(path.dirname(lines[3]), dir);
  assert.deepEqual(lines.slice(4), ['2 448', 'chmod: done', 'rmdir, not empty: ENOTEMPTY', 'unlink: done', 'unlink again: ENOENT', 'rmdir: done']);
  assert.match(r.stderr, /a path cannot contain NUL/);
  fs.rmdirSync(dir); // nothing is left in it
});

test('a read of a named pipe with nothing in it can be interrupted', { skip: process.platform === 'win32' }, async () => {
  const pipe = tempFile('', 'pipe');
  fs.rmSync(pipe);
  assert.equal(spawnSync('mkfifo', [pipe]).status, 0);
  const writer = fs.openSync(pipe, 'r+'); // so that opening it to read doesn't wait
  const child = spawn(VM_PATH, [tempFile(build(`
task main() -> Unit {
  let opening = fs.open(args()[0], Read)
  let file = wait { opening.Opened(f) => f; opening.Error(e) => { print(e.message); exit(1) } }
  defer file.close()
  print("reading")
  let reading = fs.read(file, 10)
  wait { reading.Data(b) => print("\\(b.len())"); reading.Eof => print("eof"); reading.Error(e) => print(e.message) }
}
`)), pipe], { stdio: ['ignore', 'pipe', 'inherit'] });
  const closed = once(child, 'close');
  await once(child.stdout, 'data');
  await sleep(100);
  child.kill('SIGINT'); // asks it to stop, which waits for the read
  await sleep(100);
  child.kill('SIGINT'); // stops it
  const late = setTimeout(() => child.kill('SIGKILL'), 5000);
  assert.deepEqual(await closed, [130, null]);
  clearTimeout(late);
  fs.closeSync(writer);
});

test('processes: stdin, stdout, exit status, signals, spawn failure', { skip: process.platform === 'win32' }, async () => {
  const out = await runSource(`
task drain(pipe: ReadStream) -> Bytes {
  let mut parts: List<Bytes> = []
  loop {
    let read = pipe.read()
    wait {
      read.Data(chunk) => { parts = [Bytes.concat(parts), chunk] }
      read.Eof => break
      read.Error(e) => { log(e); break }
    }
  }
  Bytes.concat(parts)
}
task report(child: Child) -> Unit {
  wait {
    child.Exit(status) => match status {
      Exited(code) => print("exited \\(code)")
      Signaled(name) => print("signaled \\(name)")
    }
    child.Error(e) => print("spawn failed: \\(e.code)")
  }
}
task main() -> Unit {
  let cat = process.spawn("cat", [])
  let input = cat.end_input(b"through the pipe")
  wait { input.Finished => {}
    input.Error(e) => log(e) }
  match String.from_utf8(drain(cat.stdout())) { Some(s) => print(s)
    None => {} }
  report(cat)

  let sleeper = process.spawn("sleep", ["30"])
  sleeper.kill("SIGTERM")
  report(sleeper)
  report(process.spawn("sh", ["-c", "exit 3"]))
  report(process.spawn("/definitely/not/a/program", []))
}`);
  assert.deepEqual(out, ['through the pipe', 'exited 0', 'signaled SIGTERM', 'exited 3', 'spawn failed: ENOENT']);
});

test('a consumed exit arm may stay in the table while a pipe drains', { skip: process.platform === 'win32' }, async () => {
  // The parent exits at once; a descendant keeps its stderr open and writes later.
  const out = await runSource(`
task main() -> Unit {
  let child = process.spawn("sh", ["-c", "(sleep 0.2; echo late >&2) & exit 3"])
  defer child.close()
  let pipe = child.stderr()
  defer pipe.close()
  let mut open = true
  loop {
    if !open { break }
    let read = pipe.read()
    wait {
      child.Exit(status) => match status {
        Exited(code) => print("exit \\(code)")
        Signaled(name) => print(name)
      }
      child.Error(e) => log(e)
      read.Data(bytes) => match String.from_utf8(bytes) { Some(s) => print(s)
        None => {} }
      read.Eof => { open = false }
      read.Error(e) => { log(e); open = false }
    }
  }
  print("drained")
}`);
  // "late\n" is printed with its own newline, so it shows up as "late" plus an empty line
  assert.deepEqual([...out].sort(), ['', 'drained', 'exit 3', 'late'].sort());
  assert.equal(out[out.length - 1], 'drained');
});

test('repeating timers coalesce and can be re-armed', async () => {
  const out = await runSource(`
task main() -> Unit {
  let ticker = timer.start(1, 2)
  defer ticker.close()
  let pause = timer.start(30, 0)
  wait { pause.Tick => {} }
  let mut n = 0
  loop {
    wait { ticker.Tick => { n = n + 1 } }
    if n == 3 { break }
  }
  ticker.set_repeat(0)
  pause.set_repeat(5)
  pause.again()
  wait { pause.Tick => print("re-armed after \\(n) ticks") }
  pause.close()
}`);
  assert.deepEqual(out, ['re-armed after 3 ticks']);
});

// ---- handles nothing reaches

/** Run a program to completion with extra environment, through `sh` so a limit can be set first. */
function runShell(source, { env = {}, limit = '' } = {}) {
  const file = tempFile(build(source));
  const r = spawnSync('sh', ['-c', `${limit} exec "$0" "$1"`, VM_PATH, file], { encoding: 'utf8', env: { ...process.env, ...env }, timeout: 20000 });
  return { status: r.status, stdout: r.stdout, stderr: r.stderr, timedOut: r.error?.code === 'ETIMEDOUT' };
}

test('a handle nothing reaches is closed by the collector', { skip: process.platform === 'win32' }, () => {
  // 2000 files opened and dropped, under a limit of 128 descriptors: each
  // collection closes those already dropped.
  const r = runShell(`
task main() -> Unit {
  let mut i = 0
  loop {
    if i == 2000 { break }
    let opening = fs.open("/dev/null", Read)
    wait {
      opening.Opened(file) => {}
      opening.Error(err) => { print("\\(err.code) after \\(i)"); exit(1) }
    }
    i = i + 1
  }
  print("opened \\(i)")
}`, { limit: 'ulimit -n 128;' });
  assert.equal(r.stdout, 'opened 2000\n', r.stderr);

  // A repeating timer dropped without close: its released source reports the
  // close, which would otherwise never come.
  const timer = runShell(`
task main() -> Unit {
  let gone = timer.start(5, 5).released()
  let pause = timer.start(30, 0)
  defer pause.close()
  wait { pause.Tick => {} }
  wait {
    gone.Done => print("released")
    gone.Error(err) => log(err)
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.equal(timer.timedOut, false, 'the dropped timer was never closed');
  assert.equal(timer.stdout, 'released\n', timer.stderr);
});

test('a handle dropped once it is old is closed by the collector', { skip: process.platform === 'win32' }, () => {
  // Each round keeps 20 files while it makes enough garbage for a collection
  // or two, then drops them. Minor collections leave alone what earlier ones
  // found in use, and little is, so only the count of handles calls for a
  // major one.
  const r = runShell(`
task main() -> Unit {
  let mut opened = 0
  loop {
    if opened == 600 { break }
    let files = Map<Int, File>.new()
    loop {
      if files.len() == 20 { break }
      let opening = fs.open("/dev/null", Read)
      wait {
        opening.Opened(file) => files.set(files.len(), file)
        opening.Error(err) => { print("\\(err.code) after \\(opened)"); exit(1) }
      }
      opened = opened + 1
    }
    let mut waste = [0]
    loop {
      if waste.len() == 1500 { break }
      waste = waste.append(opened)
    }
    if files.len() != 20 { print("lost a file") } // so they are in use until here
  }
  print("opened \\(opened)")
}`, { env: { UVSTACK_GC_STRESS: '0' }, limit: 'ulimit -n 128;' });
  assert.equal(r.stdout, 'opened 600\n', r.stderr);
});

test('what native code and old handles come to hold is kept', { skip: process.platform === 'win32', timeout: 60000 }, () => {
  // Files that have outlived a collection get a read source, an observer that
  // only they hold, and data that nobody waits for yet. Writes hold the only
  // reference to their bytes, and tasks run that nothing refers to. Each
  // matters only when it falls between two collections, or while one marks, so
  // it is done many times over.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-old-'));
  const [from, to] = [path.join(dir, 'in.txt'), path.join(dir, 'out.txt')];
  fs.writeFileSync(from, 'hello\n');
  for (const mode of ['1', '2']) {
    const r = runShell(`
task nap(n: Int) -> Unit {
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
  if n > 1 { nap(n - 1) }
}
task open(path: String, mode: OpenMode) -> File {
  let opening = fs.open(path, mode)
  wait {
    opening.Opened(file) => file
    opening.Error(err) => { log(err); exit(1) }
  }
}
task alone(n: Int, done: Map<Int, String>) -> Unit {
  let made = "task \\(n)"
  nap(4)
  done.set(n, made)
}
fn watch(file: File) -> Unit { let gone = file.released() }
task main() -> Unit {
  let out = open("${to}", CreateTruncate)
  defer out.close()
  let done = Map<Int, String>.new()
  let mut read = 0
  let mut round = 0
  loop {
    if round == 150 { break }
    let file = open("${from}", Read)
    spawn alone(2 * round, done)
    spawn alone(2 * round + 1, done)
    nap(1 + round % 7)
    watch(file)
    let reading = file.reader().read()
    nap(3)
    wait {
      reading.Data(bytes) => { if bytes == b"hello\\n" { read = read + 1 } }
      reading.Eof => print("eof")
      reading.Error(err) => log(err)
    }
    file.close()
    let writing = out.write_all("line \\(round)\\n".bytes())
    nap(1)
    wait {
      writing.Written(n) => {}
      writing.Error(err) => log(err)
    }
    round = round + 1
  }
  nap(10)
  let mut kept = 0
  loop {
    if done.get(kept) != Some("task \\(kept)") { break }
    kept = kept + 1
  }
  print("\\(read) read, \\(kept) kept")
}`, { env: { UVSTACK_GC_STRESS: mode } });
    assert.equal(r.stdout, '150 read, 300 kept\n', r.stderr);
    assert.equal(fs.readFileSync(to, 'utf8'), Array.from({ length: 150 }, (_, i) => `line ${i}\n`).join(''));
  }
  fs.rmSync(dir, { recursive: true, force: true });
});

test('bytes that only a write holds are kept until it ends', { skip: process.platform === 'win32', timeout: 60000 }, () => {
  // Tasks make bytes, wait, and write them to a pipe that is not read until
  // later, by when no stack holds them. A collection that began in between
  // may not have reached the task by the time it ran.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-pipe-'));
  const pipe = path.join(dir, 'pipe');
  const r = runShell(`
task nap(n: Int) -> Unit {
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
  if n > 1 { nap(n - 1) }
}
task send(n: Int) -> Unit {
  let mut line = "\\(100 + n)"
  for _ in 12 { line = "\\(line)\\(line)" }
  let made = "\\(line)\\n".bytes()
  nap(1 + n)
  let writing = io.stdout().write(made)
  wait {
    writing.Done => {}
    writing.Error(err) => log(err)
  }
}
task main() -> Unit { for n in 40 { spawn send(n) } }`, { env: { UVSTACK_GC_STRESS: '1' }, limit: `mkfifo "${pipe}"; (exec < "${pipe}"; sleep 0.3; cat) & exec > "${pipe}";` });
  const lines = r.stdout.split('\n').slice(0, -1).sort();
  assert.deepEqual(lines.map((line) => [line.length, line.slice(0, 3)]), Array.from({ length: 40 }, (_, n) => [12288, `${100 + n}`]), r.stderr);
  for (const line of lines) assert.equal(line, line.slice(0, 3).repeat(4096));
  fs.rmSync(dir, { recursive: true, force: true });
});

test('a loop that never waits is collected while it runs', { skip: process.platform === 'win32', timeout: 60000 }, () => {
  // Twenty thousand appends copy 1.6 GB of lists, of which one is in use at
  // a time, and take a quarter of a million instructions: fewer than a turn
  // may run, so the collector used to see none of it.
  const r = runShell(`
task main() -> Unit {
  let mut list = [0]
  let mut i = 0
  loop {
    if i == 20000 { break }
    list = list.append(i)
    i = i + 1
  }
  print("a list of \\(list.len())")
}`, { env: { UVSTACK_GC_TRACE: '1', UVSTACK_GC_STRESS: '0' }, limit: process.platform === 'linux' ? 'ulimit -v 524288;' : '' });
  assert.equal(r.stdout, 'a list of 20001\n', r.stderr);
  const collections = r.stderr.split('\n').filter((line) => line.startsWith('gc: live '));
  assert.ok(collections.length >= 50, `${collections.length} collections`);
  const live = (lines) => Math.max(...lines.map((line) => Number(line.match(/live (\d+)KB/)[1])));
  const major = collections.filter((line) => line.includes('major'));
  assert.ok(major.length >= 3, `${major.length} major collections`);
  assert.ok(live(major) < 1024, `a major collection found ${live(major)} KB in use`);
  // Minor collections keep what has died since it was found in use.
  assert.ok(live(collections) < 16384, `${live(collections)} KB were taken to be in use`);
});

test('what a growing map takes makes a collection due', { skip: process.platform === 'win32', timeout: 60000 }, () => {
  // Each pass drops a map and a set of 1000 entries. All but a few hundred
  // bytes of that is in the entries, which the collector used not to count.
  const r = runShell(`
task main() -> Unit {
  let mut i = 0
  loop {
    if i == 1000 { break }
    let list = Map<Int, Int>.new()
    let set = Set<Int>.new()
    loop {
      if list.len() == 1000 { break }
      set.insert(list.len() * i)
      list.set(list.len(), i)
    }
    i = i + 1
  }
  print("done")
}`, { env: { UVSTACK_GC_TRACE: '1', UVSTACK_GC_STRESS: '0' }, limit: process.platform === 'linux' ? 'ulimit -v 524288;' : '' });
  assert.equal(r.stdout, 'done\n', r.stderr);
  const collections = r.stderr.split('\n').filter((line) => line.startsWith('gc: live '));
  assert.ok(collections.length >= 10, `${collections.length} collections`);
});

test('a local the body will not read again does not keep its handle open', () => {
  // t is handed to keep() and never read after that, though main runs on:
  // the collector no longer counts its slot, so the timer is closed and its
  // released source reports it before the deadline. The other timers are
  // opened first, so that no later local can share t's slot and overwrite it.
  const r = runShell(`
fn keep(t: Timer) -> Unit {}
task main() -> Unit {
  let pause = timer.start(20, 0)
  defer pause.close()
  let deadline = timer.start(2000, 0)
  defer deadline.close()
  let t = timer.start(5, 5)
  let gone = t.released()
  keep(t)
  wait { pause.Tick => {} }
  wait {
    gone.Done => print("released")
    gone.Error(err) => log(err)
    deadline.Tick => print("still open")
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.equal(r.stdout, 'released\n', r.stderr);
});

test('what a stream reads is collected once the program is done with it', { skip: process.platform === 'win32' }, () => {
  // Chunks come through a source that is soon old. One in every 64 is kept, and has to stay as it was read.
  const input = tempFile(Buffer.concat(Array.from({ length: 512 }, (_, i) => Buffer.alloc(65536, i))), 'bin');
  const r = runShell(`
task main() -> Unit {
  let input = io.stdin()
  let kept = Array<Bytes>.new()
  let mut n = 0
  loop {
    let reading = input.read()
    wait {
      reading.Data(chunk) => { if n % 64 == 0 { kept.push(chunk) } }
      reading.Eof => break
      reading.Error(err) => { log(err); exit(1) }
    }
    n = n + 1
  }
  for chunk in kept { print("\\(chunk.len()) \\(chunk.count(chunk[0])) \\(chunk[0].to_int())") }
}`, { limit: `exec <"${input}";`, env: { UVSTACK_GC_TRACE: '1' } });
  assert.equal(r.stdout, Array.from({ length: 8 }, (_, i) => `65536 65536 ${(i * 64) % 256}\n`).join(''), r.stderr);
  if (+process.env.UVSTACK_GC_STRESS) return; // which marks more slowly than this reads
  const live = [...r.stderr.matchAll(/^gc: live (\d+)KB/gm)].map((m) => +m[1]);
  assert.ok(live.length > 2 && Math.max(...live) < 6000, `in use after each collection, in KB: ${live}`);
});

test('a request or read in flight keeps its handle open', { skip: process.platform === 'win32' }, () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-handles-'));
  const file = path.join(dir, 'out.txt');
  // The file is reachable only through the write request, and then only
  // through the read source.
  const r = runShell(`
task open(path: String, mode: OpenMode) -> File {
  let opening = fs.open(path, mode)
  wait {
    opening.Opened(file) => file
    opening.Error(err) => { log(err); exit(1) }
  }
}
task main() -> Unit {
  let writing = open("${file}", CreateTruncate).write_all(b"hello\\n")
  wait {
    writing.Written(n) => print("wrote \\(n)")
    writing.Error(err) => log(err)
  }
  let reading = open("${file}", Read).reader().read()
  wait {
    reading.Data(bytes) => print("read \\(bytes.len())")
    reading.Eof => print("eof")
    reading.Error(err) => log(err)
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.equal(r.stdout, 'wrote 6\nread 6\n', r.stderr);
  assert.equal(fs.readFileSync(file, 'utf8'), 'hello\n');
  fs.rmSync(dir, { recursive: true, force: true });

  // A read pending on a child's pipe while another task drives collections.
  // The child's handle is dropped and closed, and the process keeps running;
  // the pipe is reachable only through its read source.
  const pipe = runShell(`
task output() -> ReadStream {
  process.spawn("/bin/sh", ["-c", "sleep 0.3; echo hi"]).stdout()
}
task ticker() -> Unit {
  let t = timer.start(10, 10)
  defer t.close()
  let mut n = 0
  loop {
    wait { t.Tick => {} }
    n = n + 1
    if n == 50 { break }
  }
}
task main() -> Unit {
  let reading = output().read()
  let ticks = spawn ticker()
  wait {
    reading.Data(bytes) => print("read \\(bytes.len())")
    reading.Eof => print("eof")
    reading.Error(err) => log(err)
  }
  wait {
    ticks.Done => {}
    ticks.Error(err) => log(err)
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.equal(pipe.stdout, 'read 3\n', pipe.stderr);
});
