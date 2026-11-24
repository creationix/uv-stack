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

This repository is a reference implementation of the [UVStack 0.1 specification](docs/UVStack-0.1.md)
in plain JavaScript on Node.js, with no dependencies. Node's own libuv loop is the host.

| Layer | Where | What it does |
|---|---|---|
| Source compiler | `src/compiler/` | Lexer, parser, type and effect checking, lowering to typed stack code |
| Assembler | `src/asm.js` | Text assembly with labels and named wait tables, plus a disassembler |
| Binary format | `src/module.js` | UVSB 0.1 reader and writer |
| Verifier and linker | `src/verify.js`, `src/std.js` | Declaration checks, import and event linking, forward-worklist body verification |
| VM | `src/vm.js`, `src/source.js` | Interpreter, source-specific waits, tasks, `defer`, cancellation, stall detection |
| Host | `src/host.js`, `src/corelib.js` | Timers, TCP, UDP, files, processes and the `core.*` library |
| Codecs | `src/wire.js`, `src/json.js` | Canonical binary and JSON ADT encodings, usable without a loop |

## Try it

Requires Node.js 20 or newer.

```sh
npm test                                        # spec vectors and conformance cases
node bin/uvstack.js run examples/timers.uvs
node bin/uvstack.js run examples/tcp-echo.uvs   # then: nc 127.0.0.1 1337
node bin/uvstack.js run examples/udp-pubsub.uvs # UDP server on 127.0.0.1:9000
node bin/uvstack.js run examples/cat.uvs README.md
```

```text
uvstack run <file> [args...]        run .uvs source, .uva assembly or .uvsb bytecode
uvstack build <file> [-o out.uvsb]  compile or assemble to a verified module
uvstack dis <file>                  print a module as assembly
uvstack check <file>                compile or decode, then verify
```

`examples/tcp-echo.uvs` and `examples/udp-pubsub.uvs` are the worked programs from the specification,
unmodified.

## Library use

```js
import { compile, encodeModule, run } from 'uv-stack';

const bytes = encodeModule(compile(`
task main() -> Unit {
  let t = timer.start(100, 0)
  defer t.close()
  wait { t.Tick => print("done") }
}`));
await run(bytes, { args: [] });   // verifies, links, then runs the entry task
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
runtime together with a provider; `test/vm.test.js` has a small example (`test.source`).

## What is covered

* Every instruction in the 0.1 catalog, the module format, and the minimal module fixture.
* All binary and JSON interoperability vectors, limits and error ordering.
* The negative verifier cases and the behavioral conformance table from the specification, including
  the TCP echo, UDP publish/subscribe and draining-child-pipe cases against real sockets and processes.
* Deferred cleanup on return, early return, failure and cancellation, with unobserved child failures
  failing the run and a stalled-runtime diagnostic when nothing can wake a parked task.

## Host notes and known gaps

* Published limits: stream chunks up to 64 KiB, `fs.read` up to 1 MiB, accepted-connection queue of
  `min(backlog, 1024)`, UDP receive queue of 1024 datagrams or 4 MiB per socket, 5,000,000 instructions
  per refinement validation.
* Node does not report UDP truncation, so `Datagram.truncated` is always false.
* `fs.stdout()` wraps descriptor 1 directly instead of duplicating it. Closing the handle leaves
  standard output open, as the contract requires.
* The facilities listed under "Other libuv facilities" (DNS, signals, fs events, TTYs and so on) are
  not provided. They can be added as extension operations.
* The legacy prototype `.uvm` assembly is not supported.
* The compiler's validator-purity checks are conservative but not complete. The verifier enforces the
  bytecode rules for pure functions in every case.
* After a dot, keywords are ordinary names, which is what lets `process.spawn(...)` parse.
