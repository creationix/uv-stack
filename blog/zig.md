---
kind: Story
date: 2026-11-25
description: A native VM in Zig, directly on libuv. The JavaScript runtime is removed, and the first measured speedups go in.
---
# Moving the VM to Zig

The 0.1 VM ran on Node's libuv loop, which meant every UVStack program paid for a JavaScript engine it didn't use. Within a day the interpreter moved to `native/` as `uvstack-vm`: Zig 0.17, running directly on libuv, which `zig build` compiles from source.

## Two halves, one format

The project is now two programs that share no code. They meet at UVSB, the binary module format:

| Half | Language | Does |
|---|---|---|
| Toolchain (`src/`) | JavaScript, no dependencies | Compiles source, assembles and disassembles, writes modules |
| VM (`native/`) | Zig on libuv | Reads, verifies and links a module, then runs it |

Neither side can depend on how the other one works. A different compiler could target the same VM, and a different VM could run the same modules.

*Update:* a different compiler did. Since 0.8 the toolchain is written in UVStack, and the one in JavaScript is gone. [Racing two JITs with an interpreter](compiler.md) is about the time when there were both.

## One implementation

For a short while both VMs existed, and the test suite ran against each, including differential codec tests that compared them packet by packet. Then the JavaScript runtime was removed: its VM, host adapters, core library, verifier and codecs. `uvstack run`, `build` and `check` now all go through `uvstack-vm`.

The JavaScript codec didn't disappear without a trace. Before removing it, its answers were frozen as **581 golden vectors** in `test/fixtures/codec-vectors.json`, covering edge cases, mutated packets and every `DecodeError`. They keep the native codec honest.

## The first measurements

A review of the new VM found its time going where you'd expect: allocating on every call, and copying wide instructions around. Times are the best of three on a ReleaseSafe build:

| Benchmark | Stresses | Before | After | Change |
|---|---|---|---|---|
| `calls` | calls and returns | 564 ms | 344 ms | −39% |
| `loop` | dispatch | 1682 ms | 1148 ms | −32% |
| `lists` | `for`, `Option`, `match` | 1357 ms | 1030 ms | −24% |
| `alloc` | strings, lists, maps, tasks | 1789 ms | 1067 ms | −40% |
| `events` | spawn and wait round trips | 114 ms | 109 ms | none |

What did it:

- **One contiguous value stack per task.** A frame's locals start where its arguments were pushed, so a call copies nothing and allocates nothing unless the stack grows. Before, each call made three allocations.
- **Frame state in registers.** The interpreter keeps the program counter, stack pointer and locals base in local variables, and writes them back only when control leaves the frame.
- **12-byte instructions,** down from 72. Wide operands moved to side tables per function.
- **Size-class free lists.** A profile showed 45% of the `alloc` benchmark inside `malloc` and `free`.

What didn't: threaded dispatch made the interpreter loop three times as long for no measurable gain, and ReleaseFast was only 10 to 20% faster than ReleaseSafe, so the VM keeps its safety checks. The full record is in the [optimization notes](/docs/optimization-notes.md).
