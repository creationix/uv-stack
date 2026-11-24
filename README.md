# UVStack

A statically typed language and stack bytecode for event-driven programs on a libuv loop. A task
suspends on a table of specific **(source identity, event kind)** pairs, and its next instruction
depends on which pair receives an event.

```text
let chunk = wait {
  read.Data(bytes) => bytes
  read.Eof         => break
  read.Error(err)  => { log(err); return }
}
```

This repository implements the [UVStack 0.1 specification](docs/UVStack-0.1.md) in two halves that meet
at the UVSB binary module format:

* **Tooling in JavaScript** (`src/`, no dependencies): the source compiler, the assembler and
  disassembler, and the module writer.
* **The VM in Zig** (`native/`): `uvstack-vm` loads a `.uvsb` module, verifies and links it, and runs it
  directly on libuv, which it builds from source.

| Layer | Where | What it does |
|---|---|---|
| Source compiler | `src/compiler/` | Lexer, parser, type and effect checking, lowering to typed stack code |
| Assembler | `src/asm.js` | Text assembly with labels and named wait tables, plus a disassembler |
| Binary format | `src/module.js`, `native/src/module.zig` | UVSB 0.1 writer and readers |
| Verifier and linker | `native/src/verify.zig`, `catalog.zig` | Declaration checks, import and event linking, forward-worklist body verification |
| VM | `native/src/vm.zig` | Interpreter, source-specific waits, tasks, `defer`, cancellation, stall detection, garbage collector |
| Host | `native/src/host.zig`, `corelib.zig` | Timers, TCP, UDP, files and processes on libuv, and the `core.*` library |
| Codecs | `native/src/wire.zig`, `json.zig` | Canonical binary and JSON ADT encodings |

The JavaScript side also keeps a complete reference VM (`src/vm.js`, `src/verify.js`, `src/host.js`,
`src/wire.js`, `src/json.js`). It runs the same test suite, serves as the oracle for differential tests
of the native codecs, and is what `uvstack run` falls back to when the native VM has not been built.

## Try it

Requires Node.js 20 or newer, and Zig 0.17 for the native VM. libuv is fetched and compiled by
`zig build`; Linux and macOS are supported.

```sh
npm run build:native                            # zig build -Doptimize=ReleaseSafe in native/
npm test                                        # the suite on the JavaScript reference VM
npm run test:native                             # the same suite on uvstack-vm, plus differential codec tests
node bin/uvstack.js run examples/timers.uvs
node bin/uvstack.js run examples/tcp-echo.uvs   # then: nc 127.0.0.1 1337
node bin/uvstack.js run examples/udp-pubsub.uvs # UDP server on 127.0.0.1:9000
node bin/uvstack.js run examples/cat.uvs README.md
```

```text
uvstack run [--js|--native] <file> [args...]   run .uvs source, .uva assembly or .uvsb bytecode
uvstack build <file> [-o out.uvsb]             compile or assemble to a verified module
uvstack dis <file>                             print a module as assembly
uvstack check <file>                           compile or decode, then verify

uvstack-vm <module.uvsb> [args...]             verify and run a module (the native VM itself)
uvstack-vm --check <module.uvsb>               verify without running
```

`uvstack run` compiles in Node and executes on `uvstack-vm` when it is built, passing stdio and signals
through. SIGINT and SIGTERM cancel every task, so deferred cleanup runs before the VM exits.

`examples/tcp-echo.uvs` and `examples/udp-pubsub.uvs` are the worked programs from the specification,
unmodified.

## Library use

The tooling and the reference VM are importable:

```js
import { compile, encodeModule, run } from 'uv-stack';

const bytes = encodeModule(compile(`
task main() -> Unit {
  let t = timer.start(100, 0)
  defer t.close()
  wait { t.Tick => print("done") }
}`));
await run(bytes, { args: [] });   // reference VM: verifies, links, then runs the entry task
```

The codecs work on their own. Types are described with the constructors in `src/types.js`:

```js
import { types as T, encode, decode, encodeJson } from 'uv-stack';

const Topic = T.newtype('app.Topic', true, T.Str, 'valid_topic');
const Command = T.enumT('app.Command', true, [['Publish', [Topic, T.Bytes], 2]]);
const value = { tag: 0, val: ['news', new TextEncoder().encode('hi')] };

encode(Command, value);       // 02 04 6e 65 77 73 02 68 69
encodeJson(Command, value);   // {"case":"Publish","fields":["news","aGk="]}
decode(Command, bytes, (ty, s) => /^[\w.-]+$/.test(s));  // Result<Command, DecodeError>
```

Extension operations are linked by signature. Pass extra catalog entries to `compile` and to the
JavaScript runtime together with a provider; `test/vm.test.js` has a small example (`test.source`).

## What is covered

* Every instruction in the 0.1 catalog, the module format, and the minimal module fixture.
* All binary and JSON interoperability vectors, limits and error ordering.
* The negative verifier cases and the behavioral conformance table from the specification, including
  the TCP echo, UDP publish/subscribe and draining-child-pipe cases against real sockets and processes.
* Deferred cleanup on return, early return, failure and cancellation, with unobserved child failures
  failing the run and a stalled-runtime diagnostic when nothing can wake a parked task.

## Native VM notes

* Values: scalars are inline; strings, bytes, aggregates, variants, maps, sources, tasks and handles are
  heap objects under a mark-and-sweep collector that runs between task dispatches. Requests in flight
  pin their source and their buffer, so a write buffer stays alive even if the guest drops it.
  `UVSTACK_GC_STRESS=1` collects before every scheduler turn.
* Types are interned, so type equality in the verifier and linker is pointer equality.
* Reads follow the credit contract directly: `uv_read_start`, one chunk, `uv_read_stop`.
* `Datagram.truncated` reflects `UV_UDP_PARTIAL`, UDP bind failures trap synchronously, and
  `fs.stdout()` is a real `dup` of descriptor 1.
* File operations on one handle are queued so they reach the thread pool in submission order.

## Host notes and known gaps

* Published limits: stream chunks up to 64 KiB, `fs.read` up to 1 MiB, accepted-connection queue of
  `min(backlog, 1024)`, UDP receive queue of 1024 datagrams or 4 MiB per socket, 5,000,000 instructions
  per refinement validation.
* The native VM builds for Linux and macOS. Windows needs the libuv Windows source list in
  `native/build.zig` and has not been tried.
* The native VM has no extension-operation API yet; only the JavaScript reference VM can link extra
  providers.
* The JavaScript reference VM runs on Node's streams, so there `Datagram.truncated` is always false and
  `fs.stdout()` wraps descriptor 1 directly.
* The facilities listed under "Other libuv facilities" (DNS, signals, fs events, TTYs and so on) are
  not provided.
* The legacy prototype `.uvm` assembly is not supported.
* The compiler's validator-purity checks are conservative but not complete. The verifier enforces the
  bytecode rules for pure functions in every case.
* After a dot, keywords are ordinary names, which is what lets `process.spawn(...)` parse.
