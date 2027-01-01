// Build compiler/uvstack.uvsb, the module that `uvstack` is, from its source.
//
//   node scripts/build-compiler.mjs     (the VM: UVSTACK_VM_BIN, or native/zig-out/bin/uvstack-vm)
//
// The compiler in the repository compiles its source, and what that makes compiles it again, until a
// compiler makes itself. So a change to the code it generates takes one round more. To start over
// without the module, `--js` has the JavaScript compiler make the first one.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { compile, encodeModule } from '../src/index.js';

const at = (name) => fileURLToPath(new URL(`../${name}`, import.meta.url));
const VM = process.env.UVSTACK_VM_BIN ?? at('native/zig-out/bin/uvstack-vm');
const source = at('compiler/uvstack.uvs'), module = at('compiler/uvstack.uvsb');

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-compiler-'));
try {
  let by = module;
  if (process.argv.includes('--js')) {
    by = path.join(dir, '0.uvsb');
    fs.writeFileSync(by, encodeModule(compile(fs.readFileSync(source, 'utf8'))));
  }
  for (let round = 1; ; round++) {
    if (round > 4) throw new Error('the compiler does not come to make itself');
    const made = path.join(dir, `${round}.uvsb`);
    execFileSync(VM, [by, 'emit', source, made], { stdio: 'inherit' });
    if (fs.readFileSync(made).equals(fs.readFileSync(by))) break;
    by = made;
  }
  const changed = by !== module && !(fs.existsSync(module) && fs.readFileSync(module).equals(fs.readFileSync(by)));
  if (changed) fs.copyFileSync(by, module);
  console.log(`compiler/uvstack.uvsb: ${fs.statSync(module).size} bytes, ${changed ? 'rebuilt' : 'up to date'}`);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
