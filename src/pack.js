// Packed executables: a prebuilt runtime with UVSB modules appended. Pure
// JavaScript over byte arrays, so it runs in Node and in a browser alike:
// packing needs no compiler, linker or native toolchain.
//
//   [runtime executable][payload][trailer]
//
// trailer (16 bytes): payload length (u64 LE), then the magic "UVSTKPK1".
// payload: "UVPK", format (u8 = 1), flags (u8, bit 0 = multicall, bit 1 =
//   also the plain runtime), entry count (u16 LE), manifest length (u32 LE), the manifest (JSON), then per
//   entry: name length (u16 LE), name, module length (u32 LE), module.
//
// native/src/archive.zig reads this layout; the two must agree.
import { decodeModule, encodeModule, toHex } from './module.js';
import { compile } from './compiler/compile.js';
import { CATALOG_LINES } from './std.js';

export const FORMAT = 1;
const TRAILER_MAGIC = 'UVSTKPK1';
const INFO_MARKER = 'UVSTACK-RUNTIME {';
const enc = new TextEncoder();
const dec = new TextDecoder();

export class PackError extends Error {}

function indexOfBytes(hay, needle, from = 0) {
  const first = needle[0];
  outer: for (let i = hay.indexOf(first, from); i >= 0 && i <= hay.length - needle.length; i = hay.indexOf(first, i + 1)) {
    for (let j = 1; j < needle.length; j++) if (hay[i + j] !== needle[j]) continue outer;
    return i;
  }
  return -1;
}

/** SHA-256 (hex) of the canonical catalog text this toolchain compiles against. */
export async function catalogFingerprint() {
  const digest = await globalThis.crypto.subtle.digest('SHA-256', enc.encode(CATALOG_LINES.join('\n')));
  return toHex(new Uint8Array(digest));
}

/**
 * The compatibility information a runtime embeds, read from its bytes without
 * running it: { format, uvsb, catalog, target }. Throws if it has none.
 */
export function runtimeInfo(runtime) {
  const { base } = split(runtime);
  const at = indexOfBytes(base, enc.encode(INFO_MARKER));
  if (at < 0) throw new PackError('not a UVStack runtime: it has no compatibility information');
  const start = at + INFO_MARKER.length - 1;
  const end = base.indexOf(0, start);
  return JSON.parse(dec.decode(base.subarray(start, end)));
}

/** Split an executable into its runtime and its appended payload (or null). */
function split(bytes) {
  const n = bytes.length;
  if (n < 16 || dec.decode(bytes.subarray(n - 8)) !== TRAILER_MAGIC) return { base: bytes, payload: null };
  const len = Number(new DataView(bytes.buffer, bytes.byteOffset + n - 16, 8).getBigUint64(0, true));
  if (len > n - 16) throw new PackError('corrupt archive: payload length exceeds the file');
  return { base: bytes.subarray(0, n - 16 - len), payload: bytes.subarray(n - 16 - len, n - 16) };
}

const NAME = /^[A-Za-z0-9_][A-Za-z0-9._+-]*$/;

/**
 * Append modules to a runtime. `modules` is [{ name, bytes }] or
 * [{ name, source }] (UVStack source text, compiled here); `multicall`
 * selects by executable name or first argument, otherwise exactly one module
 * runs with every argument. A runtime that already carries modules is
 * repacked from its bare runtime. Modules must be valid UVSB and the runtime's
 * catalog must match this toolchain's, unless `allowCatalogMismatch` is set.
 * With `withVm`, the executable is also the plain runtime, under the name
 * `uvstack-vm` or with `--vm` as its first argument.
 * Entries are sorted by name and nothing time-dependent is written, so the
 * output is a pure function of the inputs.
 */
export async function pack({ runtime, modules, multicall = false, withVm = false, allowCatalogMismatch = false }) {
  const base = split(runtime).base;
  const info = runtimeInfo(base);
  if (info.format !== FORMAT) throw new PackError(`runtime archive format ${info.format} is not supported (expected ${FORMAT})`);
  if (!allowCatalogMismatch && info.catalog !== (await catalogFingerprint())) {
    throw new PackError(`runtime catalog ${info.catalog.slice(0, 12)}… does not match this compiler's ${(await catalogFingerprint()).slice(0, 12)}…: use a runtime built from the same catalog`);
  }
  if (!modules.length) throw new PackError('nothing to pack');
  if (!multicall && modules.length !== 1) throw new PackError('a single-module executable takes exactly one module; use multicall');
  const built = modules.map((m) => {
    if (m.bytes) return m;
    try { return { name: m.name, bytes: encodeModule(compile(m.source)) }; } catch (e) { throw new PackError(`${m.name}: ${e.message}`); }
  });
  const entries = built.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  for (const [i, m] of entries.entries()) {
    if (!NAME.test(m.name)) throw new PackError(`invalid applet name ${JSON.stringify(m.name)}`);
    if (i > 0 && entries[i - 1].name === m.name) throw new PackError(`duplicate applet ${m.name}`);
    try { decodeModule(m.bytes); } catch (e) { throw new PackError(`${m.name}: ${e.message}`); }
  }
  const manifest = enc.encode(JSON.stringify({
    format: FORMAT, multicall, ...(withVm && { vm: true }), runtime: info,
    applets: entries.map((m) => ({ name: m.name, bytes: m.bytes.length })),
  }));
  const parts = [enc.encode('UVPK'), Uint8Array.of(FORMAT, (multicall ? 1 : 0) | (withVm ? 2 : 0)), u16(entries.length), u32(manifest.length), manifest];
  for (const m of entries) {
    const name = enc.encode(m.name);
    parts.push(u16(name.length), name, u32(m.bytes.length), m.bytes);
  }
  const payloadLen = parts.reduce((n, p) => n + p.length, 0);
  const trailer = new Uint8Array(16);
  new DataView(trailer.buffer).setBigUint64(0, BigInt(payloadLen), true);
  trailer.set(enc.encode(TRAILER_MAGIC), 8);
  return concat([base, ...parts, trailer]);
}

/** Read a packed executable: { runtime, multicall, manifest, modules: [{ name, bytes }] }, or null if it has none. */
export function unpack(bytes) {
  const { base, payload } = split(bytes);
  if (!payload) return null;
  const view = new DataView(payload.buffer, payload.byteOffset, payload.length);
  let pos = 0;
  const take = (n) => {
    if (pos + n > payload.length) throw new PackError('corrupt archive: truncated payload');
    pos += n;
    return payload.subarray(pos - n, pos);
  };
  if (dec.decode(take(4)) !== 'UVPK' || take(1)[0] !== FORMAT) throw new PackError('corrupt archive: unknown payload format');
  const multicall = (take(1)[0] & 1) !== 0;
  const count = view.getUint16(pos, true); pos += 2;
  const mlen = view.getUint32(pos, true); pos += 4;
  const manifest = JSON.parse(dec.decode(take(mlen)));
  const modules = [];
  for (let i = 0; i < count; i++) {
    const nlen = view.getUint16(pos, true); pos += 2;
    const name = dec.decode(take(nlen));
    const blen = view.getUint32(pos, true); pos += 4;
    modules.push({ name, bytes: take(blen) });
  }
  return { runtime: base, multicall, manifest, modules };
}

function u16(n) { const b = new Uint8Array(2); new DataView(b.buffer).setUint16(0, n, true); return b; }
function u32(n) { const b = new Uint8Array(4); new DataView(b.buffer).setUint32(0, n, true); return b; }
function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}
