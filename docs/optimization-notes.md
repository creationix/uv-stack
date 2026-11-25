# Optimization and simplification notes

Findings from a review of the Zig VM and of the bytecode it executes. Part 1 is done and measured.
Part 2 lists changes to the bytecode itself. The first group became UVSB 0.2 and is applied. The rest
is still open.

## 1. Done in the VM

Times are the best of three on a ReleaseSafe build (`sh bench/run.sh`), on one machine.

| Benchmark | What it stresses | Before | After | Change |
|---|---|---|---|---|
| `calls` | calls and returns (naive Fibonacci) | 564 ms | 344 ms | -39% |
| `loop` | dispatch (arithmetic in a tight loop) | 1682 ms | 1148 ms | -32% |
| `lists` | `for`, `Option`, `match` on an enum | 1357 ms | 1030 ms | -24% |
| `alloc` | strings, lists, a map, two tasks | 1789 ms | 1067 ms | -40% |
| `events` | spawn and wait round trips | 114 ms | 109 ms | none |

What changed:

* **One contiguous value stack per task.** A frame's locals start where its arguments were pushed and
  its operands follow, so a call copies nothing and allocates nothing unless the array grows. Before, each
  call made three allocations. This also made the code smaller: `Frame` is now four fields.
* **Frame state in registers.** The interpreter keeps `pc`, the stack pointer, the locals base and the
  code pointer in locals and writes them back only when control leaves the frame.
* **12-byte instructions.** Wide operands (integers, strings, switch tables, wait tables) moved to
  per-function side tables. `Instr` was 72 bytes.
* **Single-block strings and arrays, and size-class free lists.** A profile showed 45% of the `alloc`
  benchmark inside `malloc` and `free`. Small objects now come from per-size free lists that the sweep
  refills. Under `UVSTACK_GC_STRESS=1` the pools are bypassed so Valgrind still sees every object.
* **Shared payload-free variants.** `None` and plain enum cases with small tags are one pinned object
  each instead of an allocation per use.
* **No allocation on map and set lookups.** Keys are serialized into a scratch buffer and copied only on
  insert.
* **Compiler peephole.** A side-effect-free push followed at once by `DROP` is deleted. Statement blocks
  produced `UNIT; DROP` pairs constantly.

Tried and dropped:

* **Threaded dispatch** (a labeled `switch` with `continue` in every handler). No measurable gain over
  the plain loop on any benchmark, and it made the loop three times as long.
* **Building with ReleaseFast.** Only 10 to 20% faster than ReleaseSafe before these changes. The checks
  are not where the time goes, so ReleaseSafe stays the default.

Not done, and why:

* **Untagged 8-byte values.** The verifier makes operand types static, so tags are redundant for
  execution. The collector still needs to know which slots hold pointers, which means stack maps per
  safepoint. That is the largest remaining interpreter win and also the largest change.
* **One-shot request sources.** Every write, send or file operation allocates a source with two or three
  event queues. A source with an inline single-event slot would be cheaper. `events` and the echo test
  did not show it mattering yet.

## 2. Changes to the bytecode

### Applied in UVSB 0.2

The rule followed: remove indirection, and prefer one more opcode over an opcode with a mode. Every
opcode has one handler with no branch on an operand type.

* **Enum cases carry their fields directly.** `CASE` pops the fields and `SWITCH` pushes them. Gone are
  the synthetic payload tuples, the `Unit` in empty cases, the `SET tmp; GET tmp; FIELD` sequence on
  every multi-field match and the `DROP` after every `SWITCH` to an empty case.
* **Wait arms name locals.** `WAIT_EVENT` takes `(local, kind, target)` arms and leaves the stack alone.
  The `GET`s, the slot count and the rule that every slot needs an arm are gone.
* **Event kinds are case ordinals.** The event set follows from the type of the source: `E` for
  `Source<E>`, `Done`/`Error` for `Task<T>`, and one reserved enum per handle type. The event section,
  the string keys such as `STREAM.DATA` and the forged-event checks are gone.
* **Split comparisons.** `ILT IGT ILE IGE` and `BLT BGT BLE BGE` replace `ILT`, `NOT` sequences and the
  `core.byte.lt` import.
* **Split equality.** `EQ_INT EQ_BOOL EQ_BYTE EQ_BYTES` replace `EQ T`. `core.equal` remains for
  structural equality.
* **Split defer.** `DEFER_FN` and `DEFER_IMPORT` replace `DEFER kind index`.
* **List opcodes.** `LIST_LEN` and `LIST_AT` (which traps out of range) replace the `core.list.len`
  import and the `Option` per element in `for`.

Over the two worked programs, `cat.uvs` and two benchmarks, the static instruction count went from 682
to 621, declared types from 57 to 49 and imports from 60 to 48. Run times, same machine and build as
the table above:

| Benchmark | 0.1 optimized | 0.2 |
|---|---|---|
| `calls` | 344 ms | 348 ms |
| `loop` | 1148 ms | 1044 ms |
| `lists` | 1030 ms | 829 ms |
| `alloc` | 1067 ms | 763 ms |
| `events` | 109 ms | 96 ms |

### Considered and not applied

* **One index space for functions and imports.** It would merge `UV`, `NATIVE` and `CALL`, and the
  handler would then branch on what the index means. Separate opcodes keep each handler direct.
* **Codecs, refinement and cancel as catalog operations.** Same reasoning. As opcodes they carry their
  type operand and need no import entry.

### Still open

**A ready wait may continue within its quantum** (small, semantic).

A wait that finds an event already queued still yields to the back of the ready queue. Fairness is
already bounded by the quantum, so continuing inline would save a scheduler round trip per consumed
event on busy sources. It does change observable interleaving.

## 3. Outside the VM

* **Match compilation.** Arms are tested in order, each with its own `SWITCH` and a `DROP; JMP` landing
  per other case, which is where most of the 79 `JMP`s come from. Switching once on the subject and
  testing only the arms for that case would cut the code for `match` roughly in half. (Counts are from
  before 0.2.)
* **One catalog.** `src/std.js` and `native/src/catalog.zig` describe the same types, events and imports
  by hand. `uvstack-vm --catalog` could emit JSON for the compiler to load, with a test that the
  checked-in copy is current.
