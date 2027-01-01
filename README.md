# UVStack

A statically typed language and stack bytecode for event-driven programs on a libuv loop. A task
suspends on a table of specific **(source identity, event kind)** pairs, and its next instruction
depends on which pair receives an event.

```uvs
let chunk = wait {
  read.Data(bytes) => bytes
  read.Eof         => break
  read.Error(err)  => { log(err); return }
}
```

The website, with examples, the [changelog](CHANGELOG.md) and a blog, is <https://uv-stack.revision.site/>.

This repository implements the [UVStack 0.7 specification](docs/UVStack-0.7.md) in parts that meet at the
UVSB binary module format:

* **The `uvstack` command in UVStack** (`compiler/uvstack.uvs`): the compiler, the assembler and
  disassembler, and the packer.
* **The same in JavaScript** (`src/`, no dependencies), for the browser and to check the other against.
* **The VM in Zig** (`native/`): `uvstack-vm` loads a `.uvsb` module, verifies and links it, and runs it
  directly on libuv, which it builds from source.

| Layer | Where | What it does |
|---|---|---|
| Source compiler | `src/compiler/` | Lexer, parser, type and effect checking, lowering to typed stack code, peephole pass |
| `uvstack`, in UVStack | `compiler/uvstack.uvs` | The command: compiler, assembler, disassembler and packer, run on the VM from `compiler/uvstack.uvsb`. It makes the same modules as the ones in JavaScript, byte for byte, and compiles itself: `npm run build:compiler` after changing it |
| Binary format | `src/module.js`, `native/src/module.zig` | UVSB 0.5 writer and reader |
| Verifier and linker | `native/src/verify.zig`, `catalog.zig` | Declaration checks, import linking, forward-worklist body verification |
| VM | `native/src/vm.zig` | Interpreter, source-specific waits, tasks, `defer`, cancellation, stall detection, garbage collector |
| Host | `native/src/host.zig`, `corelib.zig` | Timers, TCP, UDP, files and processes on libuv, and the `core.*` library |
| Codecs | `native/src/wire.zig`, `json.zig` | Canonical binary and JSON ADT encodings |

The compiler resolves names against `src/std.js`, a signatures-only copy of the VM's catalog
(`native/src/catalog.zig`). The two must stay in step; the VM's linker rejects any mismatch.

## Try it

Requires Node.js 20 or newer and Zig 0.17. libuv is fetched and compiled by `zig build`; Linux and macOS
are supported.

```sh
npm run build:native                            # zig build -Doptimize=ReleaseSafe in native/
npm test                                        # the whole suite, run on uvstack-vm
node bin/uvstack.js run examples/timers.uvs
node bin/uvstack.js run examples/tcp-echo.uvs   # then: nc 127.0.0.1 1337
node bin/uvstack.js run examples/udp-pubsub.uvs # UDP server on 127.0.0.1:9000
node bin/uvstack.js run examples/cat.uvs README.md
node bin/uvstack.js run examples/calc.uvs '2 * (3 + 4)'
```

```text
uvstack run <file> [args...]         run .uvs source, .uva assembly or .uvsb bytecode
uvstack build <file> [-o out.uvsb]   compile or assemble to a verified module
uvstack build --exec <file> [-o out] the same, as a command that runs on the installed VM
uvstack dis <file>                   print a module as assembly
uvstack check <file>                 compile or decode, then verify
uvstack pack <file> [-o out]         make a standalone executable (see docs/Packaging.md)

uvstack-vm <module.uvsb> [args...]   verify and run a module (the VM itself; no Node involved)
uvstack-vm --check <module.uvsb>     verify without running
uvstack-vm --codec <module.uvsb> <type> <binary|json> <hex | @file>
                                     decode a packet and print its canonical encodings
```

`node bin/uvstack.js` starts `uvstack-vm` on the compiled command. To have `uvstack` as one executable,
without Node:

```sh
node bin/uvstack.js pack --with-vm compiler/uvstack.uvsb -o uvstack
```

`uvstack run` starts the program in a process of its own, with the same standard streams. SIGINT
and SIGTERM cancel every task, so deferred cleanup runs before the VM exits. `UVSTACK_VM_BIN` names a
different VM binary.

`examples/tcp-echo.uvs` and `examples/udp-pubsub.uvs` are the worked programs from the specification,
unmodified.

## Library use

The toolchain is importable; it produces module bytes for the VM.

```js
import { compile, assemble, disassemble, encodeModule, decodeModule } from 'uv-stack';

const bytes = encodeModule(compile(`
task main() -> Unit {
  let t = timer.start(100, 0)
  defer t.close()
  wait { t.Tick => print("done") }
}`));
fs.writeFileSync('timer.uvsb', bytes);          // then: uvstack-vm timer.uvsb
console.log(disassemble(decodeModule(bytes)));  // the same module as text assembly
```

## What is covered

* Every instruction in the 0.5 catalog, the module format, and the minimal module fixture.
* All binary and JSON interoperability vectors from the specification, plus 581 golden codec vectors in
  `test/fixtures/codec-vectors.json` (edge cases and mutated packets) covering every `DecodeError`.
* The negative verifier cases and the behavioral conformance table from the specification, including
  the TCP echo, UDP publish/subscribe and draining-child-pipe cases against real sockets and processes.
* Deferred cleanup on return, early return, failure and cancellation, with unobserved child failures
  failing the run and a stalled-runtime diagnostic when nothing can wake a parked task.

## Native VM notes

* Values are untagged 8-byte slots. Unit, Bool, Byte and Int are inline; strings, bytes, aggregates,
  variants, maps, sources, tasks and handles are heap objects under an incremental mark-and-sweep
  collector that marks and sweeps a slice at a time between scheduler turns. Most collections look only
  at what is new or was changed since the last. Requests in flight
  pin their source and their buffer, so a write buffer stays alive even if the guest drops it.
  `UVSTACK_GC_STRESS=1` keeps a collection running whenever a task is ready, marks one object per turn,
  checks that marking has missed nothing, and gives each object its own block, which is the mode to run
  under Valgrind. With 2, small objects stay in pages by size, and what is freed there is overwritten.
  `UVSTACK_GC_TRACE=1` prints each collection's timings.
* A function's verified stack code becomes register code when it is first called (`native/src/lower.zig`),
  with small functions put in place of their calls. The interpreter can run that, and on x86-64 and ARM64
  it becomes machine code at once (`native/src/jit.zig`). Every value is written to its frame as it is
  made, so the interpreter can take over at any instruction, and does for the ones without machine code.
  `UVSTACK_JIT=0` leaves everything to the interpreter, as does a system that forbids making code.
* Each task has two stacks, one of scalars and one of references. A frame's locals begin where its
  arguments were pushed on the stack of their kind, so a call allocates nothing unless a stack grows.
  The collector scans the reference stack and never has to ask what a slot holds.
* `sh bench/run.sh` times a few micro-benchmarks. [docs/optimization-notes.md](docs/optimization-notes.md)
  records what was measured and changed, in the VM and in the bytecode itself.
* Types are interned, so type equality in the verifier and linker is pointer equality.
* Reads follow the credit contract directly: `uv_read_start`, one chunk, `uv_read_stop`.
* `Datagram.truncated` reflects `UV_UDP_PARTIAL`, UDP bind failures trap synchronously, and
  `fs.stdout()` is a real `dup` of descriptor 1.
* File operations on one handle are queued so they start in submission order. One runs on libuv's thread
  pool, unless it is all that the program waits for: then the VM does it in place, which is much faster
  for a file in the page cache. That is for regular files and `/dev/null`, which can't block for good.

## Host notes and known gaps

* Published limits: stream chunks up to 64 KiB, `fs.read` up to 1 MiB, accepted-connection queue of
  `min(backlog, 1024)`, UDP receive queue of 1024 datagrams or 4 MiB per socket, 5,000,000 instructions
  per refinement validation.
* Verifying a module's bodies may take 33,554,432 units of work plus 32 for each byte of the module,
  where a unit is one set of up to 64 locals copied, compared or kept. That allows a function several
  thousand locals; the examples take under 2 units a byte. A module that needs more is refused.
* The VM builds for Linux and macOS. Windows needs the libuv Windows source list in `native/build.zig`
  and has not been tried.
* There is no extension-operation API yet: the VM links only the catalog it ships with.
* The facilities listed under "Other libuv facilities" (DNS, signals, fs events, TTYs and so on) are
  not provided.
* The legacy prototype `.uvm` assembly is not supported.
* The compiler's validator-purity checks are conservative but not complete. The verifier enforces the
  bytecode rules for pure functions in every case.
* After a dot, keywords are ordinary names, which is what lets `process.spawn(...)` parse.

## License

[MIT](LICENSE).
