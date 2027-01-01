// Build compiler/uvstack.uvsb, the compiled UVStack compiler that `uvstack` runs, from its source.
//
//   node scripts/build-compiler.mjs     (the VM: UVSTACK_VM_BIN, or native/zig-out/bin/uvstack-vm)
//
// The module in the repository compiles the source, and what that makes compiles it again, until a
// compiler makes itself. So a change to the code it generates takes one round more. To start over
// without the module, have the JavaScript compiler make one:
//
//   UVSTACK_COMPILER=js node bin/uvstack.js build compiler/uvstack.uvs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const at = (name) => fileURLToPath(new URL(`../${name}`, import.meta.url));
const VM = process.env.UVSTACK_VM_BIN ?? at('native/zig-out/bin/uvstack-vm');
const source = at('compiler/uvstack.uvs'), module = at('compiler/uvstack.uvsb');

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-compiler-'));
try {
  let by = module;
  for (let round = 1; ; round++) {
    if (round > 4) throw new Error('the compiler does not come to make itself');
    const made = path.join(dir, `${round}.uvsb`);
    execFileSync(VM, [by, 'build', source, made], { stdio: 'inherit' });
    if (fs.readFileSync(made).equals(fs.readFileSync(by))) break;
    by = made;
  }
  const changed = by !== module;
  if (changed) fs.copyFileSync(by, module);
  console.log(`compiler/uvstack.uvsb: ${fs.statSync(module).size} bytes, ${changed ? 'rebuilt' : 'up to date'}`);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
