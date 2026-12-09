---
kind: Deep dive
date: 2026-11-25
description: Scalars and references on separate stacks, empty stacks at every suspension, AWAIT, and fused instructions chosen by counting compiler output.
---
# Two stacks and an AWAIT

0.3 is the current version of the [specification](/docs/UVStack-0.4.md). It changes how values are laid out, gives suspension one fixed shape, and makes the commonest sequences single instructions.

## Two operand stacks

Unit, Bool, Byte and Int live on one stack, and everything else on another. Each instruction takes its operands from the stack for their type, and the instructions that move a value of any type come in two forms: `GET`/`GETR`, `SET`/`SETR`, `DROP`/`DROPR`, `DUP`/`DUPR`, `SWAP`/`SWAPR`, `FIELD`/`FIELDR`, `LIST_AT`/`LIST_ATR` and `RET`/`RETR`.

A value is now one untagged 8-byte slot instead of a 16-byte tagged union. The garbage collector scans a task's reference stack and never looks at the scalar one, so it needs no stack maps. The verifier has already proved what each slot holds. Heap aggregates carry a 64-bit mask of their reference fields, which limits a record, tuple or case to 64 fields.

Splitting the stacks alone gave `calls` −25%, `lists` −20 to −28% and `alloc` −16 to −19%.

## Empty stacks at every suspension

`WAIT_EVENT`, `AWAIT` and a `CALL` to a task require that nothing but their own arguments is on the stacks. When a wait sits inside a larger expression, the compiler spills the pending operands to locals around it. A wait used as a statement needs no extra code.

In this VM the rule bought nothing measurable. It matters for other implementations: a parked task is now just its locals and a resume point for each frame, which is the shape a VM with heap frames, a compiler to state machines, or a JIT wants.

## AWAIT

`let r = op(...)` followed directly by a wait on every event kind of `r`, with `r` used nowhere else, compiles to one instruction with a branch target per event kind. Here is the echo loop from the [TCP example](/examples/#tcp-echo), as `uvstack dis` prints it:

```uva
L2:
  GETR p0
  AWAIT 4 L4 L16 L6     # peer.read(): Data, Eof, Error
L4:
  TEER l0
  JMP L9
  ...
L9:
  SETR l2
  GETR p0
  GETR l2
  AWAIT 5 L2 L13        # peer.write(bytes): Done, Error
```

The request never becomes a value: no local, no `SET` and `GET`, no wait table. Its semantics are exactly `UV` followed by `WAIT_EVENT`. The VM still allocates the request internally, so this shrinks code rather than run time.

## Fused instructions

The new instructions were chosen by counting pairs and triples in compiler output. A `SET` followed by a `GET` of the same local was the most common pair, 56 of 773 instructions, and became `TEE`/`TEER`. The others are `IADDI`, `INC local k`, `RET_UNIT` and six compare-and-branch forms, `JILT JIGT JILE JIGE JIEQ JINE`. Each one is defined as the sequence it replaces. A new peephole pass in the compiler threads jumps, removes values that are pushed only to be dropped, and emits the fused forms.

## Measured

Across the examples and the original benchmarks, static instruction count went from 756 to 577. The echo task went from 37 instructions to 25, and the inner loop of `loop` from 19 to 13. Best of five runs, alternating the two VMs on one machine:

| Benchmark | 0.2 | 0.3 | Change |
|---|---|---|---|
| `calls` | 445 ms | 341 ms | −23% |
| `loop` | 1360 ms | 925 ms | −32% |
| `lists` | 926 ms | 610 ms | −34% |
| `alloc` | 780 ms | 579 ms | −26% |
| `events` | 111 ms | 110 ms | none |
| `requests` | 2865 ms | 2808 ms | none |

`events` and `requests` didn't move because their time goes to the scheduler and to libuv's thread pool, not to dispatch.

Every change in this version, with the breaking ones marked, is in the [changelog](/CHANGELOG.md).
