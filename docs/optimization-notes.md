# Optimization and simplification notes

Findings from a review of the Zig VM and of the bytecode it executes. Part 1 is done and measured.
Part 2 lists changes to UVSB 0.1 itself; they alter the specification, so none of them is applied.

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
* **Integer fast path for `EQ`.**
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

## 2. Proposed changes to the bytecode

Counts below are static instruction counts over the two worked programs, `cat.uvs` and two benchmarks:
682 instructions, of which `DROP` is 69 and `JMP` is 79.

### A. Enum cases carry their fields directly (recommended)

Today a case has one payload value. A case with several fields wraps them in a synthetic tuple, and a
case with none carries `Unit`. `CASE` could instead pop the case's fields and `SWITCH` push them.

* Removes: the `field_count` plus payload-type pair in a case declaration, the implicit tuple types, one
  tuple allocation per multi-field construction, the `SET tmp; GET tmp; FIELD` sequence on every
  multi-field match, and the `DROP` that follows every `SWITCH` to a payload-free case. 36 of the 69
  `DROP`s are exactly that.
* The codecs already walk declared fields rather than the payload, so they get simpler too.

### B. Wait arms name locals, not stack slots (recommended)

`WAIT_EVENT` pops n sources and each arm names a slot. If an arm named a local instead, the n `GET`s,
the slot count, and the rule that every slot needs an arm all disappear. The assembler's named form
already is this. It also removes a subtle requirement on the runtime: a source that lives only on the
operand stack is unreachable once popped, so the VM has to keep the parked wait's sources alive itself.

### C. Event kinds are cases of a declared event set (recommended)

The event section stores `(key, owner type, payload type)`, and the linker then checks all three against
its own catalog. `Source<E>` already has an enum `E` whose cases are the kinds. If handle types got the
same treatment (`Timer` has event set `{ Tick }`, `Task<T>` has `{ Done(T), Error(Error) }`), a wait arm
would be `(local, case ordinal, target)`. The event section, the string keys such as `STREAM.DATA`, and
the forged-event checks all go away.

### D. One index space for functions and imports (recommended)

`UV` and `NATIVE` differ only by a kind byte that the import entry already carries, and `DEFER` needs a
kind operand to say which table its index means. With imports numbered before functions, as in
WebAssembly, `CALL`, `SPAWN` and `DEFER` take one callable index. That removes two opcodes and one
operand, and the verifier's kind checks. The purity byte is also derivable by the linker, which already
recomputes it and rejects a mismatch.

### E. Codecs, refinement and cancel as catalog operations (worth considering)

`ENCODE`, `DECODE`, `ENCODE_JSON`, `DECODE_JSON`, `REFINE`, `BASE` and `CANCEL` each take a type operand
that an import signature already expresses (`core.decode: (Bytes) -> Result<$T, DecodeError>`). As
imports they need no opcodes, no verifier rules, and no "implicit types must be declared" rule, because
the import's signature names the result type. With D this takes the instruction set from 41 opcodes
to 32. The cost is that the validator-reentry rule becomes a purity rule on those imports, which it
nearly is already.

### F. An in-range list read (worth considering)

`for` lowers to `list.get`, which allocates an `Option` per element, then a `SWITCH` and a dead `None`
landing. A `core.list.at(List<T>, Int) -> T` that traps out of range removes all three. The catch is
that validators may not call a partial operation, so validator loops would keep the checked form unless
the verifier learns the bounded-loop idiom.

### G. One equality mechanism (small)

`EQ T` covers primitives and newtypes while `core.equal` covers everything else. Either let `EQ` take
any equality type or drop it in favour of the import. The compiler currently picks between them.

### H. A ready wait may continue within its quantum (small, semantic)

A wait that finds an event already queued still yields to the back of the ready queue. Fairness is
already bounded by the quantum, so continuing inline would save a scheduler round trip per consumed
event on busy sources. It does change observable interleaving.

## 3. Outside the VM

* **Match compilation.** Arms are tested in order, each with its own `SWITCH` and a `DROP; JMP` landing
  per other case, which is where most of the 79 `JMP`s come from. Switching once on the subject and
  testing only the arms for that case would cut the code for `match` roughly in half.
* **One catalog.** `src/std.js` and `native/src/catalog.zig` describe the same types, events and imports
  by hand. `uvstack-vm --catalog` could emit JSON for the compiler to load, with a test that the
  checked-in copy is current.
