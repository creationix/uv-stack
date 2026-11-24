// Test harness. By default programs run on the JavaScript reference VM; with
// UVSTACK_VM=native they are compiled to .uvsb and run by native/zig-out/bin/uvstack-vm.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { after } from 'node:test';
import { compile, encodeModule, assemble, Runtime } from '../src/index.js';

export const NATIVE = process.env.UVSTACK_VM === 'native';
export const VM_PATH = process.env.UVSTACK_VM_BIN ?? fileURLToPath(new URL('../native/zig-out/bin/uvstack-vm', import.meta.url));
if (NATIVE && !fs.existsSync(VM_PATH)) throw new Error(`UVSTACK_VM=native but ${VM_PATH} is missing; run "zig build" in native/`);

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-test-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));
let counter = 0;

/** Write module bytes to a temporary .uvsb file. */
export function moduleFile(bytes) {
  const file = path.join(tmp, `m${counter++}.uvsb`);
  fs.writeFileSync(file, bytes);
  return file;
}

/** Run the native VM synchronously: returns { status, stdout, stderr }. */
export function nativeSync(args) {
  const r = spawnSync(VM_PATH, args, { encoding: 'utf8' });
  return { status: r.status, stdout: r.stdout, stderr: r.stderr };
}

// A failed test must not leave a server running and the test process waiting on it.
const children = new Set();
after(() => { for (const c of children) c.kill('SIGKILL'); });

const lines = (text) => { const l = text.split('\n'); l.pop(); return l; };

function startNative(bytes, { args = [] } = {}) {
  const out = [], err = [];
  let stdout = '', stderr = '';
  const child = spawn(VM_PATH, [moduleFile(bytes), ...args], { stdio: ['ignore', 'pipe', 'pipe'] });
  child.stdout.setEncoding('utf8').on('data', (d) => { stdout += d; out.splice(0, out.length, ...lines(stdout)); });
  child.stderr.setEncoding('utf8').on('data', (d) => { stderr += d; err.splice(0, err.length, ...lines(stderr)); });
  children.add(child);
  const done = new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', (status, signal) => {
      children.delete(child);
      if (status === 0) return resolve();
      const last = err.pop() ?? `terminated by ${signal}`; // the final stderr line is the run failure
      const e = new Error(last);
      e.code = last.split(':')[0];
      reject(e);
    });
  });
  return { rt: { stop: () => child.kill('SIGTERM') }, out, err, done };
}

/** Compile and start a program; returns { rt, out, err, done } with captured output lines. */
export function start(source, options = {}) {
  const mod = source.trimStart().startsWith('.module') ? assemble(source) : compile(source);
  const bytes = encodeModule(mod);
  if (NATIVE) return startNative(bytes, options);
  const out = [], err = [];
  const rt = new Runtime(bytes, { out: (s) => out.push(...s.split('\n')), errOut: (s) => err.push(s), ...options });
  return { rt, out, err, done: rt.run() };
}

/** Run a program to completion; returns captured stdout lines. */
export async function runSource(source, options) {
  const p = start(source, options);
  await p.done;
  return p.out;
}

export const hex = (s) => Uint8Array.from(s.replace(/\s/g, '').match(/../g) ?? [], (h) => parseInt(h, 16));
export const toHex = (bytes) => Buffer.from(bytes).toString('hex');
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
/** Wait until `fn()` is truthy. UVSTACK_TEST_SCALE stretches the deadline for slow runs (Valgrind). */
export async function until(fn, what = 'condition') {
  for (let i = 0; i < 400 * (+process.env.UVSTACK_TEST_SCALE || 1); i++) { const v = fn(); if (v) return v; await sleep(5); }
  throw new Error(`timed out waiting for ${what}`);
}
