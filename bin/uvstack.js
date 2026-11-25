#!/usr/bin/env node
// uvstack: compile, assemble and inspect UVStack programs, and run them on the
// native VM (native/zig-out/bin/uvstack-vm, or the binary named by UVSTACK_VM_BIN).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { compile, assemble, disassemble, encodeModule, decodeModule } from '../src/index.js';

const USAGE = `usage:
  uvstack run <file> [args...]        run a program (.uvs source, .uva assembly or .uvsb bytecode)
  uvstack build <file> [-o out.uvsb]  compile or assemble to a verified UVSB module
  uvstack dis <file>                  print the module as assembly
  uvstack check <file>                compile or decode, then verify

run, build and check use the native VM: build it with "npm run build:native".`;

const VM = process.env.UVSTACK_VM_BIN ?? fileURLToPath(new URL('../native/zig-out/bin/uvstack-vm', import.meta.url));

/** Load any supported input as module bytes. */
function load(file) {
  if (file.endsWith('.uvs')) return encodeModule(compile(fs.readFileSync(file, 'utf8')));
  if (file.endsWith('.uva')) return encodeModule(assemble(fs.readFileSync(file, 'utf8')));
  return new Uint8Array(fs.readFileSync(file));
}

function needVm() {
  if (!fs.existsSync(VM)) throw new Error(`native VM not found at ${VM}; build it with "npm run build:native"`);
}

/** Run `fn(path)` with the module bytes in a temporary file. */
async function withModule(bytes, fn) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-'));
  const file = path.join(dir, 'module.uvsb');
  fs.writeFileSync(file, bytes);
  try { return await fn(file); } finally { fs.rmSync(dir, { recursive: true, force: true }); }
}

/** Verify a module with the VM; returns its exit status (diagnostics go to stderr). */
function verify(bytes) {
  needVm();
  return withModule(bytes, (file) => spawnSync(VM, ['--check', file], { stdio: 'inherit' }).status ?? 1);
}

/** Run a module, passing stdio and signals through; resolves to the VM's exit status. */
function run(bytes, args) {
  needVm();
  return withModule(bytes, (file) => new Promise((resolve, reject) => {
    const child = spawn(VM, [file, ...args], { stdio: 'inherit' });
    const forward = (signal) => child.kill(signal); // the VM cancels its tasks and runs deferred cleanup
    process.on('SIGINT', forward);
    process.on('SIGTERM', forward);
    child.on('error', reject);
    child.on('close', (status, signal) => resolve(status ?? (signal ? 128 : 1)));
  }));
}

async function main([cmd, file, ...rest]) {
  if (!cmd || !file || !['run', 'build', 'dis', 'check'].includes(cmd)) {
    console.error(USAGE);
    return 2;
  }
  const bytes = load(file);
  if (cmd === 'run') return run(bytes, rest); // the VM verifies before it executes
  if (cmd === 'dis') {
    process.stdout.write(disassemble(decodeModule(bytes)));
    return 0;
  }
  const status = await verify(bytes);
  if (cmd === 'build' && status === 0) {
    const o = rest.indexOf('-o');
    const out = o >= 0 ? rest[o + 1] : file.replace(/\.[^./]+$/, '') + '.uvsb';
    if (!out) { console.error(USAGE); return 2; }
    fs.writeFileSync(out, bytes);
    console.error(`wrote ${out} (${bytes.length} bytes)`);
  }
  return status;
}

main(process.argv.slice(2)).then(
  (code) => { process.exitCode = code; },
  (e) => {
    console.error(`uvstack: ${e.message}`);
    process.exitCode = 1;
  },
);
