import { compile, encodeModule, assemble, Runtime } from '../src/index.js';

/** Compile and start a program; returns { rt, out, err, done } with captured output. */
export function start(source, options = {}) {
  const out = [], err = [];
  const mod = source.trimStart().startsWith('.module') ? assemble(source) : compile(source);
  const rt = new Runtime(encodeModule(mod), { out: (s) => out.push(s), errOut: (s) => err.push(s), ...options });
  return { rt, out, err, done: rt.run() };
}

/** Run a program to completion; returns captured stdout lines. */
export async function runSource(source, options) {
  const p = start(source, options);
  await p.done;
  return p.out;
}

export const hex = (s) => Uint8Array.from(s.replace(/\s/g, '').match(/../g) ?? [], (h) => parseInt(h, 16));
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
/** Wait until `fn()` is truthy. */
export async function until(fn, what = 'condition') {
  for (let i = 0; i < 400; i++) { const v = fn(); if (v) return v; await sleep(5); }
  throw new Error(`timed out waiting for ${what}`);
}
