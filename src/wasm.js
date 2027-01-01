// Runs a UVStack program on the VM built for WebAssembly (native/src/wasm.zig), in a page or in Node:
// one that turns files into files, as `uvstack` does. There is no network, no clock and no process.
const enc = new TextEncoder(), dec = new TextDecoder();

/** What a page does with an instance: put bytes into its memory, and take them out again. */
function handling({ exports: x }) {
  const put = (data) => {
    const bytes = typeof data === 'string' ? enc.encode(data) : data, at = x.room(bytes.length);
    new Uint8Array(x.memory.buffer, at, bytes.length).set(bytes);
    return [at, bytes.length];
  };
  const found = () => new Uint8Array(x.memory.buffer, x.data(), x.size()).slice();
  const printed = (fd) => { x.printed(fd); return dec.decode(found()); };
  const call = (what) => {
    try { return what() & 255; } catch (e) {
      if (!(e instanceof WebAssembly.RuntimeError)) throw e;
      throw new Error(`the VM failed: ${printed(2).trim() || e.message}`);
    }
  };
  return { x, put, found, printed, call };
}

/**
 * Load `program` (UVSB bytes) into `vm`, a WebAssembly.Module, and verify it. Returns a function that
 * runs it with `args` and `files`, { name: bytes or text }, which are all that `fs.open` finds. What it
 * returns is { status, stdout, stderr, file }, where `file(name)` is the bytes of a file as the program
 * left it, or null. Every run starts anew, from a copy of the memory that loading left.
 */
export function loadProgram(vm, program) {
  const first = handling(new WebAssembly.Instance(vm, {}));
  first.x._initialize?.();
  if (first.call(() => first.x.load(...first.put(program))) !== 0) throw new Error(first.printed(2).trim());
  const loaded = new Uint8Array(first.x.memory.buffer).slice();

  return (args = [], files = {}) => {
    const { x, put, found, printed, call } = handling(new WebAssembly.Instance(vm, {}));
    x.memory.grow((loaded.length - x.memory.buffer.byteLength) / 65536);
    new Uint8Array(x.memory.buffer).set(loaded);
    for (const arg of args) x.arg(...put(arg));
    for (const [name, data] of Object.entries(files)) x.put(...put(name), ...put(data));
    const status = call(() => x.run());
    return { status, stdout: printed(1), stderr: printed(2), file: (name) => (x.get(...put(name)) ? found() : null) };
  };
}
