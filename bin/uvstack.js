#!/usr/bin/env node
// uvstack: compile, assemble and inspect UVStack programs, and run them on the
// native VM (native/zig-out/bin/uvstack-vm, or the binary named by UVSTACK_VM_BIN).
import { isUtf8 } from 'node:buffer';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { compile, assemble, disassemble, encodeModule, decodeModule, pack, unpack } from '../src/index.js';

const USAGE = `usage:
  uvstack run <file> [args...]        run a program (.uvs source, .uva assembly or .uvsb bytecode)
  uvstack build <file> [-o out.uvsb]  compile or assemble to a verified UVSB module
  uvstack build --exec <file> [-o out]
                                      the same, as a command: an executable file that
                                      starts with "#!/usr/bin/env uvstack-vm"
  uvstack dis <file>                  print the module as assembly
  uvstack check <file>                compile or decode, then verify
  uvstack pack <file> [-o out]        make a standalone executable that runs one program
  uvstack pack --applet name=<file>... [--manifest m.json] -o out
                                      make a multicall executable: applets are chosen by
                                      the executable's name (a link) or the first argument
  uvstack unpack <executable>         list the modules packed into an executable

pack options: --runtime <path> (default: the native VM, or UVSTACK_RUNTIME),
--allow-catalog-mismatch. A manifest is {"applets": {"name": "path", ...}} with
paths relative to it. A packed file is executable as is: no compiler,
linker or toolchain is involved, only the prebuilt runtime.

The compiler and the other tools are written in UVStack and run on the native VM, as
programs do: build that with "npm run build:native". UVSTACK_COMPILER=js uses the ones
in JavaScript.`;

const VM = process.env.UVSTACK_VM_BIN ?? fileURLToPath(new URL('../native/zig-out/bin/uvstack-vm', import.meta.url));

const [COMPILER, TOOLS] = ['uvstack', 'tools'].map((name) => fileURLToPath(new URL(`../compiler/${name}.uvsb`, import.meta.url)));
const IN_JS = process.env.UVSTACK_COMPILER === 'js';

/** Read a source file, which must be UTF-8. */
function readText(file) {
  const bytes = fs.readFileSync(file);
  if (!isUtf8(bytes)) throw new Error(`${file}: not UTF-8`);
  return bytes.toString('utf8');
}

/** Run one of the programs in compiler/ and return what it prints, or throw the error it gives. */
function runTool(...args) {
  needVm();
  const r = spawnSync(VM, args, { encoding: 'utf8', maxBuffer: 1 << 30 });
  if (r.error) throw r.error;
  if (r.status !== 0) throw new Error(r.stderr.trimEnd() || `${path.basename(args[0])} ended with status ${r.status ?? r.signal}`);
  return r;
}

/** The module that `args` makes of a source, given a file to write it to. */
const made = (...args) => withDir((dir) => {
  const out = path.join(dir, 'out.uvsb');
  runTool(...args, out);
  return new Uint8Array(fs.readFileSync(out));
});

/** Load any supported input as module bytes. */
function load(file) {
  if (file.endsWith('.uvs')) return IN_JS ? encodeModule(compile(readText(file))) : made(COMPILER, 'build', file);
  if (file.endsWith('.uva')) return IN_JS ? encodeModule(assemble(readText(file))) : made(TOOLS, 'asm', file);
  const bytes = new Uint8Array(fs.readFileSync(file));
  // The line that makes the file a command is not part of the module.
  return bytes[0] === 0x23 && bytes[1] === 0x21 ? bytes.subarray((bytes.indexOf(10) + 1) || bytes.length) : bytes;
}

function needVm() {
  if (!fs.existsSync(VM)) throw new Error(`native VM not found at ${VM}; build it with "npm run build:native"`);
}

/** Run `fn(dir)` with a temporary directory, which lasts until it, or the promise it returns, is done. */
function withDir(fn) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-'));
  const remove = () => fs.rmSync(dir, { recursive: true, force: true });
  let result;
  try { result = fn(dir); } catch (e) { remove(); throw e; }
  if (result instanceof Promise) return result.finally(remove);
  remove();
  return result;
}

/** Run `fn(path)` with the module bytes in a temporary file. */
function withModule(bytes, fn, name = 'module') {
  return withDir((dir) => {
    const file = path.join(dir, `${name}.uvsb`); // the VM names the program after its file
    fs.writeFileSync(file, bytes);
    return fn(file);
  });
}

/** Verify a module with the VM; returns its exit status (diagnostics go to stderr). */
function verify(bytes) {
  needVm();
  return withModule(bytes, (file) => spawnSync(VM, ['--check', file], { stdio: 'inherit' }).status ?? 1);
}

/** Run a module, passing stdio and signals through; resolves to the VM's exit status. */
function run(bytes, args, name) {
  needVm();
  return withModule(bytes, (file) => new Promise((resolve, reject) => {
    const child = spawn(VM, [file, ...args], { stdio: 'inherit' });
    const forward = (signal) => child.kill(signal); // the VM cancels its tasks and runs deferred cleanup
    process.on('SIGINT', forward);
    process.on('SIGTERM', forward);
    child.on('error', reject);
    child.on('close', (status, signal) => resolve(status ?? (signal ? 128 : 1)));
  }), name);
}

/** `uvstack pack`: append modules to a prebuilt runtime. */
async function packCmd(args) {
  const opts = { multicall: false, runtime: process.env.UVSTACK_RUNTIME ?? VM, out: null, allow: false };
  const applets = []; // [name, file]
  const value = (i) => args[i + 1] ?? (() => { throw new Error(`${args[i]} needs a value`); })();
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '--multicall') opts.multicall = true;
    else if (a === '--allow-catalog-mismatch') opts.allow = true;
    else if (a === '-o') opts.out = value(i++);
    else if (a === '--runtime') opts.runtime = value(i++);
    else if (a === '--applet') {
      const spec = value(i++), eq = spec.indexOf('=');
      if (eq <= 0) throw new Error(`--applet needs name=file, not ${spec}`);
      applets.push([spec.slice(0, eq), spec.slice(eq + 1)]);
      opts.multicall = true;
    } else if (a === '--manifest') {
      const file = value(i++);
      const manifest = JSON.parse(fs.readFileSync(file, 'utf8'));
      for (const [name, rel] of Object.entries(manifest.applets ?? {})) applets.push([name, path.resolve(path.dirname(file), rel)]);
      opts.multicall = true;
    } else if (a.startsWith('-')) throw new Error(`unknown pack option ${a}`);
    else applets.push([path.basename(a).replace(/\.[^.]+$/, ''), a]);
  }
  if (!applets.length) { console.error(USAGE); return 2; }
  const modules = applets.map(([name, file]) => ({ name, bytes: load(file) }));
  const out = opts.out ?? (opts.multicall ? null : modules[0].name);
  if (!out) throw new Error('a multicall executable needs -o <out>');
  if (!IN_JS) {
    return withDir((dir) => {
      const files = modules.flatMap(({ name, bytes }, i) => {
        const file = path.join(dir, `${i}.uvsb`);
        fs.writeFileSync(file, bytes);
        return [name, file];
      });
      const r = runTool(TOOLS, 'pack', ...(opts.multicall ? ['--multicall'] : []), ...(opts.allow ? ['--allow-catalog-mismatch'] : []), opts.runtime, out, ...files);
      fs.chmodSync(out, 0o777 & ~process.umask());
      process.stderr.write(r.stderr);
      return 0;
    });
  }
  const runtime = new Uint8Array(fs.readFileSync(opts.runtime));
  const exe = await pack({ runtime, modules, multicall: opts.multicall, allowCatalogMismatch: opts.allow });
  fs.writeFileSync(out, exe, { mode: 0o755 });
  console.error(`wrote ${out}: ${exe.length} bytes (runtime ${runtime.length}; ${modules.map((m) => `${m.name} ${m.bytes.length}`).join(', ')})`);
  return 0;
}

async function main([cmd, ...args]) {
  const exec = cmd === 'build' && args.includes('--exec');
  const [file, ...rest] = exec ? args.filter((a) => a !== '--exec') : args;
  if (cmd === 'pack') return packCmd([file, ...rest].filter((a) => a !== undefined));
  if (cmd === 'unpack' && file) {
    if (!IN_JS) {
      process.stdout.write(runTool(TOOLS, 'unpack', file).stdout);
      return 0;
    }
    const a = unpack(new Uint8Array(fs.readFileSync(file)));
    if (!a) { console.error(`${file} carries no modules`); return 1; }
    console.log(`${a.multicall ? 'multicall' : 'single'} · runtime ${a.runtime.length} bytes · ${a.manifest.runtime.target} · catalog ${a.manifest.runtime.catalog.slice(0, 12)}`);
    for (const m of a.modules) console.log(`${m.name}\t${m.bytes.length}`);
    return 0;
  }
  if (!cmd || !file || !['run', 'build', 'dis', 'check'].includes(cmd)) {
    console.error(USAGE);
    return 2;
  }
  const bytes = load(file);
  if (cmd === 'run') return run(bytes, rest, path.basename(file).replace(/\.[^.]+$/, '')); // the VM verifies before it executes
  if (cmd === 'dis') {
    process.stdout.write(IN_JS ? disassemble(decodeModule(bytes)) : withModule(bytes, (at) => runTool(TOOLS, 'dis', at).stdout));
    return 0;
  }
  const status = await verify(bytes);
  if (cmd === 'build' && status === 0) {
    const o = rest.indexOf('-o');
    const out = o >= 0 ? rest[o + 1] : file.replace(/\.[^./]+$/, '') + (exec ? '' : '.uvsb');
    if (!out) { console.error(USAGE); return 2; }
    const made = exec ? Buffer.concat([Buffer.from('#!/usr/bin/env uvstack-vm\n'), bytes]) : bytes;
    fs.writeFileSync(out, made);
    if (exec) fs.chmodSync(out, 0o777 & ~process.umask());
    console.error(`wrote ${out} (${made.length} bytes)`);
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
