#!/usr/bin/env node
// uvstack: compile, assemble, inspect and run UVStack programs.
// Compilation and assembly happen here; `run` hands the verified module to the
// native VM (native/zig-out/bin/uvstack-vm) when it has been built.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { compile, assemble, disassemble, encodeModule, decodeModule, verify, run } from '../src/index.js';

const USAGE = `usage:
  uvstack run [--js|--native] <file> [args...]
                                     run a program (.uvs source, .uva assembly or .uvsb bytecode)
  uvstack build <file> [-o out.uvsb] compile or assemble to a verified UVSB module
  uvstack dis <file>                 print the module as assembly
  uvstack check <file>               compile/decode and verify without running

run uses the native VM when it is built (cd native && zig build), otherwise the
JavaScript reference VM. --native and --js force one or the other, and
UVSTACK_VM_BIN names a different native binary.`;

const NATIVE_VM = process.env.UVSTACK_VM_BIN ?? fileURLToPath(new URL('../native/zig-out/bin/uvstack-vm', import.meta.url));

/** Load any supported input as an in-memory module. */
function load(file) {
  if (file.endsWith('.uvs')) return compile(fs.readFileSync(file, 'utf8'));
  if (file.endsWith('.uva')) return assemble(fs.readFileSync(file, 'utf8'));
  return decodeModule(new Uint8Array(fs.readFileSync(file)));
}

/** Run module bytes on the native VM, passing stdio and signals through; resolves to its exit code. */
function runNative(bytes, args) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-'));
  const file = path.join(dir, 'module.uvsb');
  fs.writeFileSync(file, bytes);
  return new Promise((resolve, reject) => {
    const child = spawn(NATIVE_VM, [file, ...args], { stdio: 'inherit' });
    const forward = (signal) => child.kill(signal); // the VM cancels its tasks and runs deferred cleanup
    process.on('SIGINT', forward);
    process.on('SIGTERM', forward);
    child.on('error', reject);
    child.on('close', (status, signal) => {
      fs.rmSync(dir, { recursive: true, force: true });
      resolve(status ?? (signal ? 128 : 1));
    });
  });
}

async function main(argv) {
  const cmd = argv.shift();
  let vm = null;
  if (cmd === 'run' && (argv[0] === '--js' || argv[0] === '--native')) vm = argv.shift().slice(2);
  const [file, ...rest] = argv;
  if (!cmd || !file || !['run', 'build', 'dis', 'check'].includes(cmd)) {
    console.error(USAGE);
    return 2;
  }
  const mod = load(file);
  // Always go through the binary format so every command sees what a VM would load.
  const bytes = encodeModule(mod);
  verify(decodeModule(bytes));
  if (cmd === 'run') {
    vm ??= fs.existsSync(NATIVE_VM) ? 'native' : 'js';
    if (vm === 'js') await run(bytes, { args: rest });
    else if (!fs.existsSync(NATIVE_VM)) throw new Error(`native VM not found at ${NATIVE_VM}; build it with "cd native && zig build"`);
    else return runNative(bytes, rest);
  } else if (cmd === 'dis') process.stdout.write(disassemble(decodeModule(bytes)));
  else if (cmd === 'build') {
    const o = rest.indexOf('-o');
    const out = o >= 0 ? rest[o + 1] : file.replace(/\.[^./]+$/, '') + '.uvsb';
    if (!out) { console.error(USAGE); return 2; }
    fs.writeFileSync(out, bytes);
    console.error(`wrote ${out} (${bytes.length} bytes)`);
  }
  return 0;
}

main(process.argv.slice(2)).then(
  (code) => { process.exitCode = code; },
  (e) => {
    console.error(`uvstack: ${e.message}`);
    for (const d of e.diagnostics ?? []) console.error(`  ${d}`);
    process.exitCode = 1;
  },
);
