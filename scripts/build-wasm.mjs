// Build compiler/uvstack.wasm, the VM for a page (native/src/wasm.zig), which runs compiler/uvstack.uvsb
// there. It is in the repository because the site is served as it is, with no build step. The build is
// reproducible, so CI checks that it is the one its source makes.
//
//   node scripts/build-wasm.mjs     (ZIG=path/to/zig)
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const prefix = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-wasm-'));
try {
  execFileSync(process.env.ZIG ?? 'zig', ['build', 'wasm', '--prefix', prefix], { cwd: path.join(root, 'native'), stdio: 'inherit' });
  const bytes = fs.readFileSync(path.join(prefix, 'bin/uvstack.wasm'));
  fs.writeFileSync(path.join(root, 'compiler/uvstack.wasm'), bytes);
  console.log(`compiler/uvstack.wasm: ${bytes.length} bytes`);
} finally {
  fs.rmSync(prefix, { recursive: true, force: true });
}
