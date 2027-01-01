// Build compiler/uvstack.uvsb and compiler/tools.uvsb, the compiled UVStack compiler and module
// tools that `uvstack` runs, from their sources.
//
//   node scripts/build-compiler.mjs     (the VM: UVSTACK_VM_BIN, or native/zig-out/bin/uvstack-vm)
//
// The compiler in the repository compiles its source, and what that makes compiles it again, until a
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

function keep(made, to) {
  const bytes = fs.readFileSync(made), same = fs.existsSync(to) && fs.readFileSync(to).equals(bytes);
  if (!same) fs.writeFileSync(to, bytes);
  console.log(`${path.basename(to)}: ${bytes.length} bytes, ${same ? 'up to date' : 'rebuilt'}`);
}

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
  keep(by, module);
  const tools = path.join(dir, 'tools.uvsb');
  execFileSync(VM, [module, 'build', at('compiler/tools.uvs'), tools], { stdio: 'inherit' });
  keep(tools, at('compiler/tools.uvsb'));
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
