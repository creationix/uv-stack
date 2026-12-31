# Optimization and simplification notes

Findings from a review of the Zig VM and of the bytecode it executes. Part 1 is done and measured.
Part 2 lists changes to the bytecode itself: what became UVSB 0.2, what became UVSB 0.3, and what is
still open.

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
* **An incremental collector.** In the broker benchmark, with 10,000 connections open, a collection
  stopped everything for 31 ms: 12 ms walking every object to find the few pinned ones, 4.5 ms marking
  and 11 to 14 ms sweeping. Pinned objects now have their own list, and the sweep runs a batch per turn,
  which left 10 ms, and 76 ms with 100,000 connections. Marking then went incremental: new objects are
  marked, the few places that store a reference into an existing object (map and set inserts, event
  posts, a handle's fields, pins, closes) mark it, and a task that runs after marking has traced it is
  traced again in one short pause at the end. Lists, records, variants and blobs never change once filled, so
  they need no barrier. (An `Array` and an `object`, which came later, do change, and have one.) Marking is paced by allocation, stops a slice after 0.5 ms once it has kept up,
  and traces large maps 64 entries at a time. The longest slice is now 0.67 ms at 10,000 connections
  and 1.1 ms at 100,000, and the pause 36 µs. Under `UVSTACK_GC_STRESS=1` two checks run: between
  turns, nothing traced may refer to anything unmarked, except a task waiting to be traced again; and
  when marking ends, everything reachable must be marked. To see whether the suite notices a mistake,
  pieces were removed one at a time. A test that moves values between maps and stacks while marking is
  under way fails without the map barrier, without the re-trace, and without the fix to a map's
  position when it loses an entry marking has passed. Without the barrier on event posts nothing
  fails: a payload is either made as it is posted, so already marked, or a finished task's result,
  and a task that ran is traced again. That barrier stays for payloads that may come later. The
  barriers on a handle's close, its final read result and pins were not tried this way.
* **Lists in maps, and counting what maps take.** The compiler written in UVStack used 460 MB to compile
  itself, of which 12 MB was in use. Growing a map was not counted as allocation, and whatever was allocated
  while a collection marked was taken for memory in use, which raised the threshold for the next one, and so
  on. Counting both properly fixed that, but meant far more collections and took about half as long again,
  until the threshold went from one to three times what is in use, with a limit on the extra: 127 MB, and a
  little faster than before. Three quarters of the map entries were in maps with the keys 0, 1, 2 and so on,
  used to build lists: those are now an array of values, with no keys, hashes or index. A sweep that fetched
  the next object ahead of time made no difference and was dropped. About half of what is left goes to
  marking and sweeping.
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

* **One-shot request sources.** Every write, send or file operation allocates a source with two or three
  event queues. A source with an inline single-event slot would be cheaper. The `requests` benchmark
  spends its time in the thread pool round trip, so it would not show.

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

### Applied in UVSB 0.3

* **Two operand stacks, scalars and references.** Unit, Bool, Byte and Int live on one stack and
  everything else on the other. Each instruction takes an operand from the stack of its type, and the
  instructions that move a value of any type come in two forms (`GET`/`GETR`, `SET`/`SETR`,
  `DROP`/`DROPR`, `DUP`/`DUPR`, `SWAP`/`SWAPR`, `FIELD`/`FIELDR`, `LIST_AT`/`LIST_ATR`, `RET`/`RETR`).
  A value is now one untagged 8-byte slot instead of a 16-byte tagged union. The collector scans a
  task's reference stack and never looks at the scalar one, so it needs no stack maps. Heap aggregates
  carry a 64-bit mask of their reference fields, which limits a record, tuple or case to 64 fields.
  Locals are split the same way inside the VM: a frame's scalar locals sit at its base on the scalar
  stack and its reference locals at its base on the reference stack, so a call still copies nothing.
* **Empty operand stacks at every suspension.** `WAIT_EVENT`, `AWAIT` and a `CALL` to a task require
  that nothing but their arguments is on the stacks. The compiler spills pending operands to locals
  around a wait that sits inside a larger expression; a wait as a statement produces no extra code.
  A parked task is then its locals and a resume point per frame. In this VM that bought nothing
  measurable once the stacks were split. It is a guarantee for other implementations (heap frames,
  state machines, a JIT) more than a simplification here.
* **`AWAIT import V(target)`.** `let r = op(...)` followed by a wait on every kind of `r`, with `r`
  unused elsewhere, is one instruction with a target per event kind. The request never becomes a value:
  no local, no `SET`/`GET`, no wait table. Semantics are exactly those of `UV` plus `WAIT_EVENT`. The
  VM still allocates the request source internally, so this shrinks code rather than run time.
* **Fused instructions, chosen from n-gram counts over compiler output.** `TEE`/`TEER` (a `SET` followed
  by a `GET`, nearly always of the same local, was the most common pair: 56 of 773 instructions), `IADDI`, `INC local k`, `RET_UNIT`, and six
  compare-and-branch forms `JILT JIGT JILE JIGE JIEQ JINE`. Each is defined as the sequence it replaces.
* **A peephole pass in the compiler** (`src/compiler/peephole.js`): jump threading, removal of values
  pushed only to be dropped across a jump, a conditional branch over a `JMP` becoming the opposite
  branch, and the fusions above.

Static counts over the four examples and the five original benchmarks: 756 instructions in 0.2, 577 in
0.3. The echo task went from 37 instructions to 25, and the inner loop of `loop` from 19 to 13.

Run times, best of five with the two VMs alternating on the same machine (it was slower that day than
for the tables above, so compare columns, not tables):

| Benchmark | 0.2 | 0.3 | Change |
|---|---|---|---|
| `calls` | 445 ms | 341 ms | -23% |
| `loop` | 1360 ms | 925 ms | -32% |
| `lists` | 926 ms | 610 ms | -34% |
| `alloc` | 780 ms | 579 ms | -26% |
| `events` | 111 ms | 110 ms | none |
| `requests` (new: one awaited file write per iteration) | 2865 ms | 2808 ms | none |

Splitting the stacks alone gave `calls` -25%, `lists` -20 to -28%, `alloc` -16 to -19% and `loop` -1%.
The fused instructions and the peephole pass gave `loop` the rest.

### Considered and not applied

* **One index space for functions and imports.** It would merge `UV`, `NATIVE` and `CALL`, and the
  handler would then branch on what the index means. Separate opcodes keep each handler direct.
* **Codecs, refinement and cancel as catalog operations.** Same reasoning. As opcodes they carry their
  type operand and need no import entry.

### Done since

* **Block-scoped defer** (UVSB 0.4). The compiler emits deferred calls inline on normal exits, and
  each body's cleanup ranges send traps and cancellation to a landing pad. The run-time defer stack,
  its captured arguments and both `DEFER` opcodes are gone, at a cost of about 4% in module size.
* **Liveness in the compiler** (`src/compiler/liveness.js`). The verifier computes reference-slot
  liveness for the collector; the compiler now computes it over all locals, with the same rule for a
  trap's edge to its landing pad. The peephole pass removes stores nothing reads (`TEER x` after a
  wait arm that binds a field it uses once was the common case), and locals of one type that are never
  live together share a slot. Over the examples and UVBox applets: 17,120 to 16,806 bytes, 2,955 to
  2,863 instructions, 330 to 209 locals. Run times didn't move beyond noise; the gain is smaller
  frames for parked tasks.

### Still open

* **Unboxed sums.** `Option` of a reference as a null pointer and field-free enums as small integers,
  with `SOME`, `NONE`, `JNONE` and a `TRY` for `?`.
* **A list iteration instruction.** A `for` header is still four instructions and its step two.
* **Fixed-width instructions on disk**, so that a loader verifies in place and decodes nothing.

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
