---
kind: Deep dive
date: 2026-11-25
description: Enum fields go straight onto the stack, wait arms name locals, and every opcode has one handler with no branch on its operand's type.
---
# Less indirection: the bytecode of 0.2

The VM work showed where the bytecode itself made the interpreter do extra work. Version 0.2 changes the format, and follows one rule: remove indirection, and prefer one more opcode to an opcode with a mode. Every opcode now has one handler, with no branch on the type of its operand.

## Enum cases carry their fields

`CASE` pops a case's fields and `SWITCH` pushes them. In 0.1 a case held a synthetic payload tuple, so a match on a two-field case went `SET tmp; GET tmp; FIELD 0; GET tmp; FIELD 1`, and an empty case carried a `Unit` that every `SWITCH` then dropped. All of that is gone.

## Wait arms name locals

`WAIT_EVENT` takes arms of the form `(local, kind, target)` and leaves the stack alone:

```uva
WAIT_EVENT interval:Tick:tick deadline:Tick:expired_tick
```

A kind is the case ordinal in the source's event type: `E` for a `Source<E>`, `Done` and `Error` for a `Task<T>`, and a reserved enum for each kind of handle. So the module's event section, its string keys such as `STREAM.DATA`, and the checks against forged events are no longer needed.

## Split opcodes

- `ILT IGT ILE IGE` and `BLT BGT BLE BGE` replace `ILT` plus `NOT` sequences and a byte-comparison import.
- `EQ_INT EQ_BOOL EQ_BYTE EQ_BYTES` replace a typed `EQ`. Structural equality stays a library call.
- `DEFER_FN` and `DEFER_IMPORT` replace `DEFER kind index`.
- `LIST_LEN` and `LIST_AT` replace a list-length import and the `Option` that `for` used to build for each element.

## What it bought

Over the worked programs, `cat.uvs` and two benchmarks, the static instruction count went from 682 to 621, declared types from 57 to 49 and imports from 60 to 48. Run times on the same machine and build:

| Benchmark | 0.1, optimized | 0.2 |
|---|---|---|
| `calls` | 344 ms | 348 ms |
| `loop` | 1148 ms | 1044 ms |
| `lists` | 1030 ms | 829 ms |
| `alloc` | 1067 ms | 763 ms |
| `events` | 109 ms | 96 ms |

0.1 modules are rejected by the version check. The specification, compiler, assembler, VM and tests all moved together.

Every change in this version, with the breaking ones marked, is in the [changelog](/CHANGELOG.md).
