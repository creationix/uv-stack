// Core host operations on Node's libuv loop: timers, TCP, UDP, files and
// child processes. Each provider is (runtime, linkedImport) => implementation.
//
// Published limits: stream chunk 64 KiB; fs.read up to 1 MiB; accepted-connection
// queue min(backlog, 1024); UDP receive queue 1024 datagrams / 4 MiB per socket.
import net from 'node:net';
import dgram from 'node:dgram';
import fs from 'node:fs';
import { spawn } from 'node:child_process';
import { Source } from './source.js';
import { Trap, errorValue, equal, INT_MAX } from './values.js';
import { STD_TYPES } from './std.js';

const CHUNK = 65536;
const FS_READ_MAX = 1 << 20;
const ACCEPT_MAX = 1024;
const UDP_QUEUE = 1024;
const UDP_BYTES = 4 << 20;
const TIMER_MAX = 2 ** 31 - 1;
const ENDPOINT = STD_TYPES.get('uv.Endpoint');

const invalid = (msg) => { throw new Trap('InvalidArgument', msg); };
const errOf = (e) => errorValue(e.code ?? 'UNKNOWN', String(e.message).replace(`${e.code}: `, ''), e.errno);
const toBuf = (b) => Buffer.from(b.buffer, b.byteOffset, b.length);
const toBytes = (b) => new Uint8Array(b.buffer, b.byteOffset, b.length);
const smallInt = (v, max, what) => (v >= 0n && v <= BigInt(max) ? Number(v) : invalid(`${what} ${v} is out of range`));
const request = (rt, ok, error) => new Source(rt, [ok, error], true);

// -------------------------------------------------------------- endpoints

function parse6(s) {
  const m = /^(.*:)(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(s);
  if (m) s = `${m[1]}${((+m[2] << 8) | +m[3]).toString(16)}:${((+m[4] << 8) | +m[5]).toString(16)}`;
  const [head, tail] = s.split('::');
  const h = head ? head.split(':') : [];
  const groups = tail === undefined ? h : [...h, ...Array(8 - h.length - (tail ? tail.split(':').length : 0)).fill('0'), ...(tail ? tail.split(':') : [])];
  const out = new Uint8Array(16);
  groups.forEach((g, i) => { const v = parseInt(g, 16); out[2 * i] = v >> 8; out[2 * i + 1] = v & 255; });
  return out;
}

export function parseEndpoint(ip, port, lenientZone = false) {
  let host = ip, scope = 0n;
  const pct = ip.indexOf('%');
  if (pct >= 0) {
    const zone = ip.slice(pct + 1);
    host = ip.slice(0, pct);
    if (/^\d{1,10}$/.test(zone) && BigInt(zone) <= 0xffffffffn) scope = BigInt(zone);
    else if (!lenientZone) invalid(`IPv6 zone must be numeric: ${ip}`);
  }
  if (port < 0n || port > 65535n) invalid(`port ${port} is out of range`);
  const family = net.isIP(host);
  if (family === 4 && pct < 0) return [{ tag: 0, val: null }, Uint8Array.from(host.split('.').map(Number)), port, 0n];
  if (family === 6) return [{ tag: 1, val: null }, parse6(host), port, scope];
  return invalid(`not a numeric IP literal: ${ip}`);
}

/** Validate an Endpoint record and convert it for Node. */
function endpointHost(ep) {
  const [family, address, port, scope] = ep;
  const p = smallInt(port, 65535, 'port');
  if (family.tag === 0) {
    if (address.length !== 4 || scope !== 0n) invalid('malformed IPv4 endpoint');
    return { family: 4, host: Array.from(address).join('.'), port: p };
  }
  if (address.length !== 16 || scope < 0n || scope > 0xffffffffn) invalid('malformed IPv6 endpoint');
  const groups = [];
  for (let i = 0; i < 16; i += 2) groups.push(((address[i] << 8) | address[i + 1]).toString(16));
  return { family: 6, host: groups.join(':') + (scope ? `%${scope}` : ''), port: p };
}

// ---------------------------------------------------------------- handles

/** A resource controller. Source-capable handles pass their event kinds. */
class Handle extends Source {
  constructor(rt, kinds = []) {
    super(rt, kinds);
    this.closed = false;
    this.released = false;
    this.observers = [];
    rt.handles.add(this);
  }
  use() { if (this.closed) throw new Trap('ClosedHandle', 'operation on a closed handle'); }
  /** Synchronously refuse new submissions and start native release. Idempotent. */
  close() {
    if (this.closed) return;
    this.closed = true;
    this.dispose();
    if (!this.released) { this.closeHeld = true; this.rt.hold(); } // keep the run alive until native release
    this.onClose();
  }
  didRelease(error) {
    if (this.released) return;
    this.released = true;
    this.releaseError = error;
    for (const s of this.observers) this.notify(s);
    this.rt.handles.delete(this);
    if (this.closeHeld) this.rt.release();
    this.rt.settle();
  }
  notify(src) {
    if (this.releaseError) src.publish('RELEASE.ERROR', errOf(this.releaseError));
    else src.publish('RELEASE.DONE', null);
  }
  releasedSource() {
    const src = request(this.rt, 'RELEASE.DONE', 'RELEASE.ERROR');
    if (this.released) this.notify(src); else this.observers.push(src);
    return src;
  }
}

class Timer extends Handle {
  constructor(rt, delay, repeat) {
    super(rt, ['TIMER.TICK']);
    this.repeat = repeat;
    this.active = false;
    this.arm(delay);
  }
  arm(ms) {
    this.stop();
    this.active = true;
    this.rt.hold();
    this.timeout = setTimeout(() => this.fire(), ms);
  }
  stop() {
    if (!this.active) return;
    clearTimeout(this.timeout);
    this.active = false;
    this.rt.release();
  }
  fire() {
    // Rearm a repeating timer before publishing; coalesce while a tick is queued.
    const again = this.repeat > 0;
    if (again) this.timeout = setTimeout(() => this.fire(), this.repeat);
    else this.active = false;
    if (this.kinds.get('TIMER.TICK').q.length === 0) this.publish('TIMER.TICK', null);
    if (!again) this.rt.release();
  }
  onClose() { this.stop(); this.didRelease(); }
}

class Stream extends Handle {
  /** readable / writable: Node streams (either may be null); raw: the object emitting 'close'. */
  constructor(rt, readable, writable, raw) {
    super(rt);
    this.r = readable; this.w = writable; this.raw = raw;
    this.credit = false;
    this.terminal = null;
    raw.on('error', (e) => this.finishRead('STREAM.ERROR', errOf(e)));
    raw.on('close', () => this.didRelease());
    if (readable) {
      this.reads = new Source(rt, ['STREAM.DATA', 'STREAM.EOF', 'STREAM.ERROR']);
      readable.on('readable', () => this.pump());
      readable.on('end', () => this.finishRead('STREAM.EOF', null));
    }
  }
  read() {
    this.use();
    if (this.reads.disposed) throw new Trap('ClosedSource', 'the read source of this stream was disposed');
    if (this.terminal) {
      // Reproduce the terminal result once per explicit read call.
      if (this.reads.kinds.get(this.terminal[0]).q.length === 0) this.reads.publish(...this.terminal);
    } else if (!this.credit && this.reads.kinds.get('STREAM.DATA').q.length === 0) {
      this.credit = true;
      this.rt.hold();
      this.pump();
    }
    return this.reads;
  }
  pump() {
    if (!this.credit || this.terminal) return;
    const chunk = this.r.read(Math.min(this.r.readableLength, CHUNK) || undefined);
    if (!chunk || chunk.length === 0) return;
    this.credit = false;
    this.reads.publish('STREAM.DATA', toBytes(chunk));
    this.rt.release();
  }
  finishRead(key, payload) {
    if (this.terminal || !this.reads) return;
    this.terminal = [key, payload];
    if (this.credit) {
      this.credit = false;
      this.reads.publish(key, payload);
      this.rt.release();
    }
    this.reads.spend('STREAM.DATA', key === 'STREAM.EOF' ? 'STREAM.ERROR' : 'STREAM.EOF');
  }
  write(bytes) {
    this.use();
    const src = request(this.rt, 'WRITE.DONE', 'WRITE.ERROR');
    this.rt.hold();
    const done = (e) => { if (e) src.publish('WRITE.ERROR', errOf(e)); else src.publish('WRITE.DONE', null); this.rt.release(); };
    try { this.w.write(toBuf(bytes), done); } catch (e) { done(e); }
    return src;
  }
  shutdown() {
    this.use();
    const src = request(this.rt, 'SHUTDOWN.DONE', 'SHUTDOWN.ERROR');
    this.rt.hold();
    let settled = false;
    const done = (e) => {
      if (settled) return;
      settled = true;
      if (e) src.publish('SHUTDOWN.ERROR', errOf(e)); else src.publish('SHUTDOWN.DONE', null);
      this.rt.release();
    };
    this.w.once('finish', () => done());
    this.raw.once('error', done);
    this.raw.once('close', () => done({ code: 'ECANCELED', message: 'stream closed before shutdown completed' }));
    try { this.w.end(); } catch (e) { done(e); }
    return src;
  }
  onClose() {
    if (this.credit) { this.credit = false; this.rt.release(); }
    this.reads?.dispose();
    if (this.raw.closed) this.didRelease(); else this.raw.destroy();
  }
}

const tcpStream = (rt, sock) => new Stream(rt, sock, sock, sock);

class Listener extends Handle {
  constructor(rt, ip, port, backlog) {
    super(rt, ['LISTENER.READY', 'LISTENER.CONNECTION', 'LISTENER.ERROR']);
    if (!net.isIP(ip)) invalid(`not a numeric IP literal: ${ip}`);
    const limit = Math.min(smallInt(backlog, TIMER_MAX, 'backlog') || 1, ACCEPT_MAX);
    this.live = true;
    this.listening = false;
    rt.hold();
    const server = (this.server = net.createServer({ allowHalfOpen: true }));
    server.on('listening', () => {
      this.listening = true;
      this.publish('LISTENER.READY', BigInt(server.address().port));
      this.spend('LISTENER.READY');
    });
    server.on('connection', (sock) => {
      if (this.kinds.get('LISTENER.CONNECTION').q.length >= limit) return sock.destroy();
      const peer = tcpStream(rt, sock);
      this.publish('LISTENER.CONNECTION', peer, { release: (h) => h.close() });
    });
    server.on('error', (e) => {
      this.publish('LISTENER.ERROR', errOf(e));
      this.spend();
      this.end();
    });
    server.on('close', () => this.didRelease());
    server.listen(smallInt(port, 65535, 'port'), ip, limit);
  }
  end() { if (this.live) { this.live = false; this.rt.release(); } }
  onClose() {
    this.end();
    if (this.listening) this.server.close(); else { this.server.close(() => {}); this.didRelease(); }
  }
}

class Udp extends Handle {
  constructor(rt, ep) {
    super(rt, ['UDP.DATAGRAM', 'UDP.OVERFLOW', 'UDP.ERROR']);
    const { family, host, port } = endpointHost(ep);
    // A synchronous lookup makes the bind (and its failure) immediate.
    const lookup = (h, o, cb) => (typeof o === 'function' ? o : cb)(null, h, family);
    const sock = (this.sock = dgram.createSocket({ type: family === 4 ? 'udp4' : 'udp6', lookup }));
    let failed = null;
    const onBindError = (e) => { failed = e; };
    sock.once('error', onBindError);
    sock.bind(port, host);
    sock.off('error', onBindError);
    if (failed) {
      this.closed = this.released = true;
      rt.handles.delete(this);
      try { sock.close(); } catch { /* never bound */ }
      throw new Trap(failed.code ?? 'EBIND', failed.message);
    }
    this.live = true;
    this.queued = 0;
    rt.hold();
    sock.on('message', (msg, rinfo) => {
      const data = this.kinds.get('UDP.DATAGRAM');
      if (data.q.length >= UDP_QUEUE || this.queued + msg.length > UDP_BYTES) {
        const pending = this.kinds.get('UDP.OVERFLOW').q[0];
        if (!pending) this.publish('UDP.OVERFLOW', 1n);
        else if (pending.payload < INT_MAX) pending.payload += 1n;
        return;
      }
      this.queued += msg.length;
      const from = parseEndpoint(rinfo.address, BigInt(rinfo.port), true);
      this.publish('UDP.DATAGRAM', [from, toBytes(msg), false], { consumed: () => { this.queued -= msg.length; } });
    });
    sock.on('error', (e) => {
      this.publish('UDP.ERROR', errOf(e));
      this.spend();
      this.end();
    });
  }
  end() { if (this.live) { this.live = false; this.rt.release(); } }
  local() {
    this.use();
    const a = this.sock.address();
    return parseEndpoint(a.address, BigInt(a.port), true);
  }
  send(to, bytes) {
    this.use();
    const { host, port } = endpointHost(to);
    const src = request(this.rt, 'SEND.DONE', 'SEND.ERROR');
    this.rt.hold();
    const done = (e) => { if (e) src.publish('SEND.ERROR', errOf(e)); else src.publish('SEND.DONE', null); this.rt.release(); };
    try { this.sock.send(toBuf(bytes), port, host, done); } catch (e) { done(e); }
    return src;
  }
  onClose() {
    this.end();
    try { this.sock.close(() => this.didRelease()); } catch { this.didRelease(); }
  }
}

class File extends Handle {
  constructor(rt, fd, borrowed = false) {
    super(rt);
    this.fd = fd;
    this.borrowed = borrowed;
    this.chain = Promise.resolve(); // serializes implicit-offset operations in submission order
  }
  /** Queue one native operation; `work(cb)` reports (err, value). */
  submit(kinds, errKey, work, map) {
    const src = new Source(this.rt, [...kinds, errKey], true);
    this.rt.hold();
    this.chain = this.chain.then(() => new Promise((resolve) => work((e, v) => {
      if (e) src.publish(errKey, errOf(e)); else src.publish(...map(v, src));
      this.rt.release();
      resolve();
    })));
    return src;
  }
  read(max) {
    this.use();
    const n = smallInt(max, FS_READ_MAX, 'read length');
    if (n === 0) invalid('read length must be positive');
    return this.submit(['FS.DATA', 'FS.EOF'], 'FS.ERROR',
      (cb) => fs.read(this.fd, Buffer.alloc(n), 0, n, null, (e, got, buf) => cb(e, buf?.subarray(0, got))),
      (buf) => (buf.length ? ['FS.DATA', toBytes(buf)] : ['FS.EOF', null]));
  }
  writeAll(bytes) {
    this.use();
    const buf = toBuf(bytes);
    const step = (off, cb) => {
      if (off >= buf.length) return cb(null, off);
      fs.write(this.fd, buf, off, buf.length - off, null, (e, n) => (e ? cb(e) : step(off + n, cb)));
    };
    return this.submit(['FS.WRITTEN'], 'FS.ERROR', (cb) => step(0, cb), (n) => ['FS.WRITTEN', BigInt(n)]);
  }
  nativeClose(cb) { if (this.borrowed) cb(null); else fs.close(this.fd, cb); }
  /** fs.close: consume access and observe the close on its own request. */
  closeRequest() {
    this.use();
    this.closed = true;
    this.closeHeld = true;
    this.rt.hold(); // balanced by didRelease
    return this.submit(['FS.CLOSED'], 'FS.ERROR', (cb) => this.nativeClose((e) => { cb(e); this.didRelease(e); }), () => ['FS.CLOSED', null]);
  }
  onClose() { this.chain = this.chain.then(() => new Promise((resolve) => this.nativeClose((e) => { this.didRelease(e); resolve(); }))); }
}

class Child extends Handle {
  constructor(rt, exe, args) {
    super(rt, ['PROCESS.EXIT', 'PROCESS.ERROR']);
    try { this.cp = spawn(exe, args, { stdio: ['pipe', 'pipe', 'pipe'] }); } catch (e) {
      this.closed = this.released = true;
      rt.handles.delete(this);
      throw new Trap(e.code ?? 'ESPAWN', e.message);
    }
    this.live = true;
    this.inputEnded = false;
    // Wrap both pipes immediately: Node discards output of streams nobody is consuming when the child exits.
    this.pipes = {};
    this.claimed = new Set();
    for (const name of ['stdout', 'stderr']) if (this.cp[name]) this.pipes[name] = new Stream(rt, this.cp[name], null, this.cp[name]);
    rt.hold();
    const end = (key, payload) => {
      if (!this.live) return;
      this.live = false;
      this.publish(key, payload);
      this.spend();
      rt.release();
    };
    this.cp.on('error', (e) => end('PROCESS.ERROR', errOf(e)));
    this.cp.on('exit', (code, signal) => end('PROCESS.EXIT', signal ? { tag: 1, val: signal } : { tag: 0, val: BigInt(code ?? 0) }));
    this.cp.stdin?.on('error', () => {});
  }
  pipe(name) {
    this.use();
    this.claimed.add(name); // the guest now owns closing this pipe
    return this.pipes[name] ?? invalid(`child has no ${name} pipe`);
  }
  endInput(bytes) {
    this.use();
    if (this.inputEnded) throw new Trap('InputEnded', 'process.end_input was already called for this child');
    this.inputEnded = true;
    const src = request(this.rt, 'INPUT.FINISHED', 'INPUT.ERROR');
    const stdin = this.cp.stdin;
    this.rt.hold();
    let settled = false;
    const done = (e) => {
      if (settled) return;
      settled = true;
      if (e) src.publish('INPUT.ERROR', errOf(e)); else src.publish('INPUT.FINISHED', null);
      this.rt.release();
    };
    stdin.once('finish', () => done());
    stdin.once('error', done);
    stdin.once('close', () => done({ code: 'EPIPE', message: 'stdin closed before input was finished' }));
    stdin.end(toBuf(bytes));
    return src;
  }
  kill(signal) {
    this.use();
    try { this.cp.kill(signal); } catch (e) { throw new Trap(e.code ?? 'EINVAL', e.message); }
  }
  onClose() {
    if (this.live) { this.live = false; this.rt.release(); }
    // Closing releases native observation and unclaimed pipes; it does not signal the child.
    for (const name of ['stdout', 'stderr']) if (!this.claimed.has(name)) this.pipes[name]?.close();
    this.cp.stdin?.destroy();
    this.cp.unref();
    this.didRelease();
  }
}

// -------------------------------------------------------------- providers

const OPEN_FLAGS = ['r', 'w', 'a'];
const unit = (fn) => (...args) => { fn(...args); return null; };
const simple = (fn) => () => fn;
const ms = (v, what) => smallInt(v, TIMER_MAX, what);

export const uvImpls = {
  'handle.close': simple(unit((h) => h.close())),
  'handle.released': simple((h) => h.releasedSource()),
  'source.dispose': simple(unit((s) => s.dispose())),

  'timer.start': (rt) => (delay, repeat) => new Timer(rt, ms(delay, 'delay'), ms(repeat, 'repeat')),
  'timer.set_repeat': simple(unit((t, repeat) => { t.use(); t.repeat = ms(repeat, 'repeat'); })),
  'timer.again': simple(unit((t) => { t.use(); t.stop(); if (t.repeat > 0) t.arm(t.repeat); })),
  'endpoint.parse': simple((ip, port) => parseEndpoint(ip, port)),
  'endpoint.equal': simple((a, b) => equal(ENDPOINT, a, b)),

  'tcp.listen': (rt) => (ip, port, backlog) => new Listener(rt, ip, port, backlog),
  'tcp.connect': (rt) => (ep) => {
    const { host, port } = endpointHost(ep);
    const src = request(rt, 'CONNECT.DONE', 'CONNECT.ERROR');
    rt.hold();
    const sock = net.connect({ host, port, allowHalfOpen: true });
    const fail = (e) => { src.publish('CONNECT.ERROR', errOf(e)); rt.release(); };
    sock.once('error', fail);
    sock.once('connect', () => {
      sock.off('error', fail);
      src.publish('CONNECT.DONE', tcpStream(rt, sock), { release: (h) => h.close() });
      rt.release();
    });
    return src;
  },
  'stream.read': simple((s) => s.read()),
  'stream.write': simple((s, bytes) => s.write(bytes)),
  'stream.shutdown': simple((s) => s.shutdown()),

  'udp.bind': (rt) => (ep) => new Udp(rt, ep),
  'udp.local': simple((s) => s.local()),
  'udp.send': simple((s, to, bytes) => s.send(to, bytes)),

  'fs.open': (rt) => (path, mode) => {
    const src = request(rt, 'FS.OPENED', 'FS.ERROR');
    rt.hold();
    fs.open(path, OPEN_FLAGS[mode.tag], 0o666, (e, fd) => {
      if (e) src.publish('FS.ERROR', errOf(e));
      else src.publish('FS.OPENED', new File(rt, fd), { release: (h) => h.close() });
      rt.release();
    });
    return src;
  },
  'fs.stdout': (rt) => () => new File(rt, 1, true),
  'fs.read': simple((f, max) => f.read(max)),
  'fs.write_all': simple((f, bytes) => f.writeAll(bytes)),
  'fs.close': simple((f) => f.closeRequest()),

  'process.spawn': (rt) => (exe, args) => new Child(rt, exe, args),
  'process.kill': simple(unit((c, signal) => c.kill(signal))),
  'process.stdout': simple((c) => c.pipe('stdout')),
  'process.stderr': simple((c) => c.pipe('stderr')),
  'process.end_input': simple((c, bytes) => c.endInput(bytes)),
};
