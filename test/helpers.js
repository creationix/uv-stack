// Test harness: programs are compiled here and run by the native VM
// (native/zig-out/bin/uvstack-vm, or the binary named by UVSTACK_VM_BIN).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { after } from 'node:test';
import { compile, encodeModule, assemble } from '../src/index.js';

// Absolute, since some tests run it from another directory.
export const VM_PATH = path.resolve(process.env.UVSTACK_VM_BIN ?? fileURLToPath(new URL('../native/zig-out/bin/uvstack-vm', import.meta.url)));
if (!fs.existsSync(VM_PATH)) throw new Error(`${VM_PATH} is missing; run "npm run build:native" first`);

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'uvstack-test-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));
let counter = 0;

/** Write bytes to a fresh temporary file and return its path. */
export function tempFile(bytes, ext = 'uvsb') {
  const file = path.join(tmp, `f${counter++}.${ext}`);
  fs.writeFileSync(file, bytes);
  return file;
}

/** Run the VM synchronously: returns { status, stdout, stderr }. */
export function vmSync(args) {
  const r = spawnSync(VM_PATH, args, { encoding: 'utf8', maxBuffer: 64 << 20 });
  return { status: r.status, stdout: r.stdout, stderr: r.stderr };
}

export class VerifyError extends Error {}
export class LoadError extends Error {}

/** Verify module bytes with the VM; throws LoadError or VerifyError with its diagnostic. */
export function check(bytes) {
  const r = vmSync(['--check', tempFile(bytes)]);
  if (r.status === 0) return;
  if (r.status !== 126) throw new Error(`uvstack-vm crashed: ${r.stderr}`);
  throw new (r.stderr.includes('invalid module') ? LoadError : VerifyError)(r.stderr.trim());
}

/** Assemble or compile program text to module bytes. */
export const build = (source) => encodeModule(source.trimStart().startsWith('.module') ? assemble(source) : compile(source));

// A failed test must not leave a server running and the test process waiting on it.
const children = new Set();
after(() => { for (const c of children) c.kill('SIGKILL'); });

const lines = (text) => { const l = text.split('\n'); l.pop(); return l; };

/** Start a program; returns { stop, out, err, done } with captured output lines. */
export function start(source, { args = [], env = {} } = {}) {
  const out = [], err = [];
  let stdout = '', stderr = '';
  const child = spawn(VM_PATH, [tempFile(build(source)), ...args], { stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, ...env } });
  child.stdout.setEncoding('utf8').on('data', (d) => { stdout += d; out.splice(0, out.length, ...lines(stdout)); });
  child.stderr.setEncoding('utf8').on('data', (d) => { stderr += d; err.splice(0, err.length, ...lines(stderr)); });
  children.add(child);
  let stopped = false;
  const done = new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', (status, signal) => {
      children.delete(child);
      // A stop is SIGTERM, which a clean run answers with 128 + 15.
      if (status === 0 || (stopped && status === 143)) return resolve();
      const last = err.pop() ?? `terminated by ${signal}`; // the final stderr line is the run failure
      const e = new Error(last);
      e.code = last.split(':')[0];
      reject(e);
    });
  });
  // SIGTERM asks the VM to cancel every task and exit cleanly.
  return { stop: () => { stopped = true; child.kill('SIGTERM'); }, out, err, done };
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
