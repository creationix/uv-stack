// The broker of examples/broker.uvs in Node, for comparison: callbacks on
// one event loop, the same frames and packets, and a publish written to
// each subscriber as it arrives.
//
//   node server.mjs [PORT [HOST]]
import net from 'node:net';

const port = Number(process.argv[2] ?? 9000), host = process.argv[3] ?? '127.0.0.1';
const members = new Map(); // topic -> Set of sockets

function uvarint(buf, at) {
  let value = 0, scale = 1;
  for (let i = 0; i < 5; i++) {
    if (at + i >= buf.length) return null;
    const b = buf[at + i];
    value += (b & 0x7f) * scale;
    scale *= 128;
    if (b < 0x80) return [value, at + i + 1];
  }
  return [-1, at];
}
const varint = (n) => {
  const out = [];
  do { let b = n & 0x7f; n >>>= 7; if (n) b |= 0x80; out.push(b); } while (n);
  return Buffer.from(out);
};
const field = (p, at) => {
  const r = uvarint(p, at);
  if (!r || r[0] < 0 || r[1] + r[0] > p.length) return null;
  return [p.subarray(r[1], r[1] + r[0]), r[1] + r[0]];
};
const validTopic = (t) => t.length > 0 && /^[A-Za-z0-9._-]+$/.test(t.toString('latin1'));
const PONG = Buffer.from([1, 2]);

function unsubscribe(topic, socket) {
  const group = members.get(topic);
  if (!group) return;
  group.delete(socket);
  if (group.size === 0) members.delete(topic);
}

/** Handles one packet; false if it is invalid. */
function handle(socket, p, mine) {
  const t = uvarint(p, 0);
  if (!t) return false;
  const [tag, at] = t;
  if (tag === 1 || tag === 3) {
    const f = field(p, at);
    if (!f || f[1] !== p.length || !validTopic(f[0])) return false;
    const topic = f[0].toString();
    if (tag === 1) {
      mine.add(topic);
      if (!members.has(topic)) members.set(topic, new Set());
      members.get(topic).add(socket);
    } else {
      mine.delete(topic);
      unsubscribe(topic, socket);
    }
  } else if (tag === 2) {
    const f = field(p, at);
    if (!f || !validTopic(f[0])) return false;
    const g = field(p, f[1]);
    if (!g || g[1] !== p.length) return false;
    const packet = Buffer.concat([varint(1), p.subarray(at)]);
    const frame = Buffer.concat([varint(packet.length), packet]);
    for (const member of members.get(f[0].toString()) ?? []) member.write(frame);
  } else if (tag === 4) {
    if (at !== p.length) return false;
    socket.write(PONG);
  } else return false;
  return true;
}

net.createServer((socket) => {
  const mine = new Set();
  let pending = Buffer.alloc(0);
  socket.on('data', (chunk) => {
    pending = pending.length ? Buffer.concat([pending, chunk]) : chunk;
    for (;;) {
      const r = uvarint(pending, 0);
      if (!r) break;
      const [size, at] = r;
      if (size < 0 || size > 1 << 20) return socket.destroy();
      if (pending.length < at + size) break;
      const packet = pending.subarray(at, at + size);
      pending = pending.subarray(at + size);
      if (!handle(socket, packet, mine)) return socket.destroy();
    }
  });
  socket.on('error', () => {});
  socket.on('close', () => { for (const topic of mine) unsubscribe(topic, socket); });
}).listen({ port, host, backlog: 4096 });
