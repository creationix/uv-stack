// A packed executable taken apart as docs/Packaging.md describes it, to check what `uvstack pack` makes
// without asking `uvstack`.
import assert from 'node:assert/strict';

/** { runtime, flags, manifest, modules: [{ name, bytes }] }, or null if it has no payload. */
export function takeApart(exe) {
  const all = Buffer.from(exe), at = all.length - 16;
  if (at < 0 || all.toString('latin1', at + 8) !== 'UVSTKPK1') return null;
  const start = at - Number(all.readBigUInt64LE(at));
  let pos = start;
  const take = (n) => { pos += n; assert.ok(pos <= at, 'the payload is cut short'); return all.subarray(pos - n, pos); };
  const text = (n) => take(n).toString(), u16 = () => take(2).readUInt16LE(), u32 = () => take(4).readUInt32LE();
  assert.equal(text(4), 'UVPK');
  assert.equal(take(1)[0], 1);
  const flags = take(1)[0], count = u16(), manifest = JSON.parse(text(u32()));
  const modules = Array.from({ length: count }, () => ({ name: text(u16()), bytes: new Uint8Array(take(u32())) }));
  assert.equal(pos, at, 'the payload ends where its last entry does');
  return { runtime: new Uint8Array(all.subarray(0, start)), flags, manifest, modules };
}
