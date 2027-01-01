// Build the distributable runtimes: static, stripped, ReleaseSafe, one per
// Linux target, each with a compatibility manifest beside it.
//
//   node scripts/build-runtimes.mjs [--out dist/runtimes] [target...]   (ZIG=path/to/zig)
//
// dist/runtimes/uvstack-vm-<target>       the unpacked runtime
// dist/runtimes/uvstack-vm-<target>.json  { target, format, uvsb, catalog, bytes, sha256 }
// dist/runtimes/uvstack-<target>          the `uvstack` command: compiler/uvstack.uvsb in that runtime
//
// The build is reproducible: the same sources and Zig version give the same
// bytes, so the sha256 can be checked against a published one.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { pack } from '../src/index.js';

const root = fileURLToPath(new URL('..', import.meta.url));
const args = process.argv.slice(2);
const o = args.indexOf('--out');
const out = path.resolve(o >= 0 ? args.splice(o, 2)[1] : path.join(root, 'dist/runtimes'));
/** What a runtime says of itself, { format, uvsb, catalog, target }, read from its bytes: it may be for another machine. */
function runtimeInfo(bytes) {
  const marker = 'UVSTACK-RUNTIME ', at = bytes.indexOf(`${marker}{`);
  if (at < 0) throw new Error('the runtime has no compatibility information');
  return JSON.parse(bytes.toString('utf8', at + marker.length, bytes.indexOf(0, at)));
}
const targets = args.length ? args : ['x86_64-linux-musl', 'aarch64-linux-musl'];

fs.mkdirSync(out, { recursive: true });
for (const target of targets) {
  const prefix = fs.mkdtempSync(path.join(out, '.build-'));
  try {
    execFileSync(process.env.ZIG ?? 'zig', ['build', `-Dtarget=${target}`, '-Doptimize=ReleaseSafe', '-Dstrip=true', '--prefix', prefix], { cwd: path.join(root, 'native'), stdio: 'inherit' });
    const bytes = fs.readFileSync(path.join(prefix, 'bin/uvstack-vm'));
    const info = runtimeInfo(bytes);
    if (info.target !== target) throw new Error(`built ${info.target}, expected ${target}`);
    const name = `uvstack-vm-${target}`;
    fs.writeFileSync(path.join(out, name), bytes, { mode: 0o755 });
    const manifest = { ...info, bytes: bytes.length, sha256: crypto.createHash('sha256').update(bytes).digest('hex') };
    fs.writeFileSync(path.join(out, `${name}.json`), JSON.stringify(manifest, null, 2) + '\n');
    const command = pack({ runtime: bytes, modules: [{ name: 'uvstack', bytes: fs.readFileSync(path.join(root, 'compiler/uvstack.uvsb')) }], withVm: true });
    fs.writeFileSync(path.join(out, `uvstack-${target}`), command, { mode: 0o755 });
    console.log(`${name}: ${bytes.length} bytes, sha256 ${manifest.sha256}`);
  } finally {
    fs.rmSync(prefix, { recursive: true, force: true });
  }
}
