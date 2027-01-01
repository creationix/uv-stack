// Runs a UVStack program on the VM built for WebAssembly (native/src/wasm.zig), in a page or in Node:
// one that turns files into files, as `uvstack` does. There is no network, no clock and no process.
//
//   const vm = await WebAssembly.compile(bytes of compiler/uvstack.wasm);
//   const made = await runProgram(vm, bytes of compiler/uvstack.uvsb, ['emit', 'a.uvs', 'a.uvsb'], { 'a.uvs': source });
//   made.status === 0 ? made.file('a.uvsb') : made.stderr
const enc = new TextEncoder(), dec = new TextDecoder();

/**
 * Run `program` (UVSB bytes) with `args` on `vm`, a WebAssembly.Module. `files` is { name: bytes or
 * text }, all that `fs.open` finds. Returns { status, stdout, stderr, file }, where `file(name)` is the
 * bytes of a file as the program left it, or null.
 */
export async function runProgram(vm, program, args = [], files = {}) {
  const { exports: x } = await WebAssembly.instantiate(vm, {});
  x._initialize?.();
  const pass = (data) => {
    const bytes = typeof data === 'string' ? enc.encode(data) : data, at = x.room(bytes.length);
    new Uint8Array(x.memory.buffer, at, bytes.length).set(bytes);
    return [at, bytes.length];
  };
  const found = () => new Uint8Array(x.memory.buffer, x.data(), x.size()).slice();
  for (const arg of args) x.arg(...pass(arg));
  for (const [name, data] of Object.entries(files)) x.put(...pass(name), ...pass(data));
  const print = (fd) => { x.printed(fd); return dec.decode(found()); };
  let status;
  try { status = x.run(...pass(program)) & 255; } catch (e) {
    if (!(e instanceof WebAssembly.RuntimeError)) throw e;
    throw new Error(`the VM failed: ${print(2).trim() || e.message}`);
  }
  return { status, stdout: print(1), stderr: print(2), file: (name) => (x.get(...pass(name)) ? found() : null) };
}
