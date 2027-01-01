// UVStack's tools for a JavaScript program, in Node or in a page. They are `uvstack` itself
// (compiler/uvstack.uvs), on the VM built for WebAssembly, so they do what the command does. What they
// make runs on the native VM.
import { loadProgram } from './wasm.js';

async function bytesOf(name) {
  const url = new URL(`../compiler/${name}`, import.meta.url);
  if (url.protocol === 'file:') return new Uint8Array(await (await import('node:fs/promises')).readFile(url));
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url}: ${response.status}`);
  return new Uint8Array(await response.arrayBuffer());
}
const [vm, program] = await Promise.all([bytesOf('uvstack.wasm').then((bytes) => WebAssembly.compile(bytes)), bytesOf('uvstack.uvsb')]);

/**
 * Run `uvstack` with these arguments on `files`, { name: bytes or text }, and nothing else.
 * Returns { status, stdout, stderr, file }, where `file(name)` is the bytes of a file, or null.
 */
export const uvstack = loadProgram(vm, program);

/** Something is wrong with what the tools were given. */
export class UvstackError extends Error {}

/** Run `uvstack`, or throw what it says is wrong, without the `name` that its input has here. */
function made(args, files, name) {
  const r = uvstack(args, files);
  if (r.status === 0) return r;
  const text = r.stderr.replace(/\n$/, ''), prefix = `${name}:`;
  throw new UvstackError(text.startsWith(prefix) ? text.slice(prefix.length).replace(/^ /, '') : text);
}

/** Compile a program to a module, as UVSB bytes. An error starts with its line and column. */
export const compile = (source) => made(['emit', 'main.uvs', 'out'], { 'main.uvs': source }, 'main.uvs').file('out');

/** Assemble a module to UVSB bytes from the text that `disassemble` writes. */
export const assemble = (text) => made(['emit', 'main.uva', 'out'], { 'main.uva': text }, 'main.uva').file('out');

/** The assembly text of a module. */
export const disassemble = (bytes) => made(['dis', 'main.uvsb'], { 'main.uvsb': bytes }, 'main.uvsb').stdout;

/**
 * Make an executable: `runtime`, the bytes of a runtime, with modules appended. `modules` is
 * [{ name, bytes }] or [{ name, source }]. With `multicall` the executable's name or its first argument
 * selects one, and otherwise there is exactly one, which gets every argument. The runtime's catalog must
 * be this compiler's, unless `allowCatalogMismatch` is set. With `withVm`, the executable is also the
 * plain runtime, by the name `uvstack-vm` or with `--vm` as its first argument.
 */
export function pack({ runtime, modules, multicall = false, withVm = false, allowCatalogMismatch = false }) {
  if (!modules.length) throw new UvstackError('nothing to pack');
  const files = { runtime }, args = ['pack', '--runtime', 'runtime', '-o', 'out'];
  if (multicall) args.push('--multicall');
  if (withVm) args.push('--with-vm');
  if (allowCatalogMismatch) args.push('--allow-catalog-mismatch');
  for (const [i, { name, bytes, source }] of modules.entries()) {
    const file = `${i}/${name}.${bytes ? 'uvsb' : 'uvs'}`; // a module is called what its file is
    files[file] = bytes ?? source;
    args.push(...(multicall ? ['--applet', `${name}=${file}`] : [file]));
  }
  try { return made(args, files).file('out'); } catch (e) {
    if (e instanceof UvstackError) e.message = e.message.replace(/^\d+\/(.*?)\.uvsb?:/, '$1:');
    throw e;
  }
}
