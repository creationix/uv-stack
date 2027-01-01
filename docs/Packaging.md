# Packaging: standalone executables

A packed executable is a prebuilt UVStack runtime with one or more UVSB modules appended. Making one compiles and copies bytes; it needs no Zig, C compiler, libuv headers or linker, so it works from the command line, from a script, or in a browser.

```sh
uvstack pack relay.uvs -o relay                           # one program, every argument is its own
uvstack pack --applet cat=cat.uvs --applet hello=hello.uvs -o mybox
uvstack pack --manifest examples/uvbox/manifest.json -o uvbox
uvstack unpack uvbox                                      # list what is inside
```

`--runtime path` picks the runtime to pack into (default: the one that `uvstack` itself runs on). For Linux, use a distributed runtime such as `uvstack-vm-x86_64-linux-musl`. A manifest is `{"applets": {"name": "path", …}}` with paths relative to it. `--applet` and `--manifest` make a multicall executable; a single positional file makes a single-program one.

## Runtimes

`npm run build:runtimes` builds one runtime per Linux target into `dist/runtimes/`, and `uvstack-<target>`, the whole `uvstack` command packed into that runtime. Each runtime has a compatibility manifest:

```json
{ "format": 1, "uvsb": "0.5", "catalog": "dde86806…", "target": "x86_64-linux-musl", "bytes": 1153920, "sha256": "33cc0a20…" }
```

They are ReleaseSafe, stripped, and statically linked against musl, with no ELF interpreter and no shared libraries, so they run on any Linux kernel of the right architecture, even in an empty container. The build is reproducible: the same sources and Zig version give the same bytes.

The same information is embedded in the runtime itself, as `UVSTACK-RUNTIME ` followed by JSON and a NUL. A packer reads it from the bytes without running the runtime (which may be for another architecture), and `uvstack-vm --version` prints it. `catalog` is the SHA-256 of the host catalog the runtime implements, [native/src/catalog.txt](../native/src/catalog.txt) in canonical form (lines trimmed, comments and blank lines dropped, joined with `\n`). The packer refuses a runtime whose catalog differs from the compiler's, unless told `--allow-catalog-mismatch`: a module compiled against one catalog may not link against another.

## Archive format, version 1

```text
[runtime executable][payload][trailer]
```

| Part | Layout (all integers little-endian) |
|---|---|
| trailer | the last 16 bytes: payload length (u64), then the ASCII magic `UVSTKPK1` |
| payload | `UVPK`, format (u8 = 1), flags (u8; bit 0 = multicall, bit 1 = also the plain runtime, others 0), entry count (u16, at least 1), manifest length (u32), manifest, then the entries |
| entry | name length (u16), name, module length (u32), module (UVSB) |

Entries follow one another with no gaps, so ranges cannot overlap, and the payload must end exactly where the last entry does. Names are ASCII matching `[A-Za-z0-9_][A-Za-z0-9._+-]*`, unique, and stored sorted. The manifest is JSON for tools (format, mode, the runtime's compatibility information and each applet's size); the runtime does not read it. Nothing time-dependent is written, so packing the same inputs gives the same bytes, in Node or a browser.

Packing a runtime that already carries a payload replaces it. The runtime must be stripped before packing, and the result must not be rewritten afterwards (`strip`, `upx` and code signing all move or drop the payload).

## Starting a packed executable

The runtime opens its own executable through `uv_exepath` (on Linux, `/proc/self/exe`; without procfs it falls back to `argv[0]` when that contains a slash) and reads only the trailer and payload. Then:

- **No trailer:** it is the plain VM: `uvstack-vm [--check | --codec | --version] <module.uvsb> [args…]`.
- **A trailer, but a payload that does not parse:** it refuses to run, with status 126. A damaged archive is never treated as a plain VM.
- **Also the plain runtime** (packed with `--with-vm`): started under the name `uvstack-vm`, or with `--vm` as the first argument, it is the plain VM with the arguments that are left. Otherwise it goes on as below. `uvstack` is packed so, and runs a program by starting itself (`process.exepath()`) with `--vm` and the module. The plain VM takes and ignores `--vm`.
- **Single program:** the one module runs with every argument, dashes included. `program_name()` is the executable's base name.
- **Multicall:** if the executable's base name is an applet's name (a symlink or hard link), that applet runs with every argument. Otherwise the first argument names the applet and the rest are its arguments. `--list` prints the applet names, and `--help` or no arguments print usage, status 0. An unknown name is reported with status 2. `program_name()` is the applet's name.

The selected module is decoded, verified and linked against the runtime's catalog before anything runs, exactly as for a module file; a module that fails is reported with status 126, and the other applets still run. See [Programs as commands](UVStack-0.7.md#programs-as-commands) for exit statuses.

## The JavaScript API

```js
import { pack, unpack, runtimeInfo, catalogFingerprint } from './src/index.js';

const exe = await pack({
  runtime,                       // Uint8Array: a runtime, bare or already packed
  modules: [                     // UVSB bytes, or source text compiled here
    { name: 'cat', bytes: catModule },
    { name: 'hello', source: 'task main() -> Unit { print("hi") }' },
  ],
  multicall: true,
});                              // Uint8Array: write it out and chmod +x
```

`pack` checks names, decodes every module and compiles sources (reporting compile errors with the applet's name), and checks the runtime's archive format and catalog. It does not run the native verifier; the runtime does that when the module is selected. `unpack(bytes)` returns `{ runtime, multicall, manifest, modules }` or null. `runtimeInfo(bytes)` returns the embedded compatibility information. Nothing in this API uses Node.

## In a page

`compiler/uvstack.wasm` is the VM built for WebAssembly, and `compiler/uvstack.uvsb` is the `uvstack` command, so a page can run the same compiler and packer as the command line. `runProgram` in `src/wasm.js` runs a program on it with arguments and files, which are held in memory:

```js
const vm = await WebAssembly.compile(wasmBytes);
const made = await runProgram(vm, uvsbBytes, ['emit', 'a.uvs', 'a.uvsb'], { 'a.uvs': source });
made.status === 0 ? made.file('a.uvsb') : made.stderr;
```

It is there to run programs that turn files into files. It has no network, timers or processes, and an operation that needs one traps with `ENOSYS`. It interprets, without machine code. [examples/uvbox/builder.html](../examples/uvbox/builder.html) is a static page that builds a toolbox with it. `npm run build:wasm` makes the `.wasm` from `native/`, which needs Zig.

## Modules as commands

Packing puts a whole runtime in each executable. Where the VM is installed, a module can be a command by itself, in a few hundred bytes. Put `uvstack-vm` in a directory on the `PATH`, such as `/usr/local/bin` (a link to `uvstack` by that name will do), and choose one of these.

**A `#!` line**, on Linux and macOS:

```sh
uvstack build --exec hello.uvs     # writes ./hello, an executable file
./hello
```

The file is the line `#!/usr/bin/env uvstack-vm` and then the module. The VM skips a first line that starts with `#!`, and so does `uvstack` wherever it reads a module. The line is not part of the module, and is not packed with it.

**A binary format**, on Linux. The kernel can run every file that starts with `UVSB` with the VM, as it runs programs for other architectures with qemu. Write this line to `/etc/binfmt.d/uvstack.conf`:

```text
:uvstack:M::UVSB::/usr/local/bin/uvstack-vm:F
```

Load it with `sudo systemctl restart systemd-binfmt`, and after that it is loaded at each start. Now any module that is marked executable runs by its name, whatever its extension:

```sh
uvstack build hello.uvs && chmod +x hello.uvsb
./hello.uvsb
```

`F` has the kernel open the VM when the format is loaded, so the VM must be installed first, and after installing another one the service has to be restarted.

Either way the VM verifies the module each time, and a module made for another version of the bytecode is refused with status 126. `program_name()` is the file's name without its extension.

## Limitations

- Linux only for distributed runtimes so far (x86_64 and aarch64). macOS builds pack and run, but are not distributed.
- Locating the payload needs `/proc` (or an absolute `argv[0]`).
- Arguments become Strings without UTF-8 validation, and paths are passed to the OS as given; a program that needs to treat a non-UTF-8 argument as text must check it (`String.from_utf8(arg.bytes())`).
- Adding a native capability means a new runtime build and a new catalog fingerprint; modules are not native extensions.
