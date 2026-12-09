---
description: Every version of the UVStack language, bytecode and VM. Breaking changes are marked.
---
# Changelog

Each version of the specification, the UVSB bytecode and the tools that implement them. **Breaking** marks a change that makes existing modules or source stop working: a VM rejects a module whose version it doesn't implement. The [blog](/blog/) explains the reasoning behind the bigger changes.

## Unreleased

### Project

- The website, served from this repository by revision: an animated trace of a running program on the home page, a codec playground that passes all 50 golden vectors for `Command`, the examples, this changelog, and a [blog](/blog/).
- `test/site.test.js` compiles every complete program shown on the site and checks the playground's codec against the golden vectors.

## 0.3 · 2026-11-25

[Two stacks and an AWAIT](/blog/two-stacks.md) explains why.

### Bytecode

- **Breaking:** scalars (Unit, Bool, Byte, Int) and references live on separate operand stacks. Every instruction that moves a value of any type has two forms: `GET`/`GETR`, `SET`/`SETR`, `DROP`/`DROPR`, `DUP`/`DUPR`, `SWAP`/`SWAPR`, `FIELD`/`FIELDR`, `LIST_AT`/`LIST_ATR`, `RET`/`RETR`.
- **Breaking:** `WAIT_EVENT`, `AWAIT` and a `CALL` to a task require empty operand stacks, apart from their own arguments.
- `AWAIT import targets…`: submit an operation and branch on its event, in place of `UV`, a local and a wait table.
- Fused instructions: `TEE`, `TEER`, `IADDI`, `INC`, `RET_UNIT`, and the compare-and-branch forms `JILT JIGT JILE JIGE JIEQ JINE`. Each one is defined as the sequence it replaces.
- A record, tuple or enum case has at most 64 fields.

### Compiler

- Spills pending operands to locals around a wait inside a larger expression.
- Emits `AWAIT` for a request that is only waited on.
- A peephole pass: jump threading, removal of values pushed only to be dropped, inverted branches over a `JMP`, and the fused instructions.

### VM

- Values are untagged 8-byte slots, down from 16-byte tagged unions. The collector scans only reference stacks and needs no stack maps.
- Calls −23%, arithmetic loop −32%, list operations −34%, allocation −26% compared with 0.2.

### Fixes

- `examples/hello.uva` declared `.module 0.1`. Every example file is now compiled and verified by the tests.

## 0.2 · 2026-11-25

[Less indirection](/blog/less-indirection.md) explains why, and [Moving the VM to Zig](/blog/zig.md) covers the new VM.

### Bytecode

- **Breaking:** enum cases carry their fields directly: `CASE` pops them and `SWITCH` pushes them, with no payload tuple and no `Unit` for an empty case.
- **Breaking:** `WAIT_EVENT` arms are `(local, kind, target)` and leave the stack alone. A kind is a case ordinal in the source's event type, so the module's event section is gone.
- **Breaking:** split opcodes: `ILT IGT ILE IGE` and `BLT BGT BLE BGE` for comparison, `EQ_INT EQ_BOOL EQ_BYTE EQ_BYTES` for equality, `DEFER_FN` and `DEFER_IMPORT` for defer.
- `LIST_LEN` and `LIST_AT` replace the list-length import and the `Option` per element in `for`.

### VM

- **New:** `uvstack-vm`, in Zig, running directly on libuv. `zig build` compiles libuv from source. CI builds and tests it on Linux and macOS, including a collector stress pass.
- **Removed:** the JavaScript VM, host adapters, core library, verifier and codecs. `uvstack run`, `build` and `check` go through `uvstack-vm`.
- One contiguous value stack per task, so calls don't allocate. 12-byte instructions, down from 72. Size-class free lists for small objects. No allocation on map and set lookups.
- SIGINT and SIGTERM cancel every task, so deferred cleanup runs before the VM exits.

### Tests

- The JavaScript codec's answers are kept as 581 golden vectors in `test/fixtures/codec-vectors.json`.

## 0.1 · 2026-11-24

The first implementation of the whole specification, in plain JavaScript with no dependencies. [A specification that runs](/blog/first-implementation.md) tells the story.

- A source compiler: type and effect checking, exhaustive pattern matching, lowering to typed stack code.
- A text assembler with labels and named wait tables, and a disassembler.
- The UVSB 0.1 module format, a verifier and a linker.
- A VM with source-specific waits, tasks, `defer`, cancellation and stall detection, hosted on Node's libuv loop.
- Canonical binary and JSON codecs for `@wire` types.
- Tests for the specification's codec vectors, minimal module, negative verifier cases and behavioral conformance table.
