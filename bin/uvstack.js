#!/usr/bin/env node
// uvstack for who has it from npm: starts the native VM (native/zig-out/bin/uvstack-vm, or the binary
// named by UVSTACK_VM_BIN) on compiler/uvstack.uvsb, which does everything. An executable that
// `uvstack pack --with-vm` makes of that module needs no Node.
import fs from 'node:fs';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const at = (name) => fileURLToPath(new URL(`../${name}`, import.meta.url));
const VM = process.env.UVSTACK_VM_BIN ?? at('native/zig-out/bin/uvstack-vm');
const args = process.argv.slice(2);
if (args[0] === 'pack' && process.env.UVSTACK_RUNTIME) args.splice(1, 0, '--runtime', process.env.UVSTACK_RUNTIME);

if (!fs.existsSync(VM)) {
  console.error(`uvstack: native VM not found at ${VM}; build it with "npm run build:native"`);
  process.exit(1);
}
const child = spawn(VM, [at('compiler/uvstack.uvsb'), ...args], { stdio: 'inherit' });
process.on('SIGINT', () => {}); // a terminal sends it to the child as well
process.on('SIGTERM', () => child.kill('SIGTERM'));
child.on('error', (e) => { console.error(`uvstack: ${e.message}`); process.exitCode = 1; });
child.on('exit', (status, signal) => { process.exitCode = status ?? (signal ? 128 : 1); });
