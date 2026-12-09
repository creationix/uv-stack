// Build UVBox: compile the applets named in manifest.json and pack them into
// one multicall executable with a prebuilt runtime. No native toolchain is
// involved; this is the same public API a custom toolbox or a browser uses.
//
//   node examples/uvbox/build.mjs [--runtime path] [-o out/uvbox] [--links]
//
// --links also creates a symlink per applet next to the executable.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { pack } from '../../src/index.js';

const here = path.dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback; };
const runtimePath = opt('--runtime', process.env.UVSTACK_RUNTIME ?? path.join(here, '../../native/zig-out/bin/uvstack-vm'));
const out = opt('-o', path.join(here, 'out/uvbox'));

const manifest = JSON.parse(fs.readFileSync(path.join(here, 'manifest.json'), 'utf8'));
const modules = Object.entries(manifest.applets).map(([name, file]) => ({ name, source: fs.readFileSync(path.join(here, file), 'utf8') }));
const exe = await pack({ runtime: new Uint8Array(fs.readFileSync(runtimePath)), modules, multicall: true });

fs.mkdirSync(path.dirname(out), { recursive: true });
fs.writeFileSync(out, exe, { mode: 0o755 });
if (args.includes('--links')) {
  for (const { name } of modules) {
    const link = path.join(path.dirname(out), name);
    fs.rmSync(link, { force: true });
    fs.symlinkSync(path.basename(out), link);
  }
}
console.error(`wrote ${out} (${exe.length} bytes, ${modules.length} applets)`);
