---
kind: Plan
date: 2026-12-08
description: An outside review of 0.3, checked against the code. What holds up, what doesn't, and the order the work goes in.
---
# What comes after 0.3

*Since this was written, the first three items on the list at the end are done. [Handles that clean up after themselves](handles.md) tells how the first two went, and the [changelog](/CHANGELOG.md) has the rest.*

After 0.3 the project got its first outside review: a static read of the specification, compiler, verifier, scheduler, collector and tests. Its summary was that the execution model is the interesting part. Waits, typed events and resource lifetime belong to the language and the VM, not to a library on top. It also listed problems. Each one below was checked against the code before going on this list.

## Unclosed handles never become garbage

The specification says that dropping the last reference to a resource releases it. The VM doesn't do that yet. Its collector treats every live handle as a root, and a handle comes off that list only after it has been closed and libuv has released it. So a socket, timer or file that becomes unreachable without a `close` lives until the run ends. In a long-running server, one error path that misses a `close` leaks a file descriptor every time it's taken.

The fix is to separate three things that one list currently stands for: the registry of native handles, the references the program holds, and temporary pins held by native work in flight. Only a handle with something outstanding (a pending request, an armed read, a live listener, a running timer, or a close in progress) is a root. When the collector finds an unreachable handle that is still open, it closes it, and keeps the object alive until native release is done.

## defer should belong to its block

Today `defer` is scoped to the function: cleanup registered inside a loop runs when the function returns, not at the end of the iteration. That's surprising in a long-lived loop, and it makes the VM keep a run-time stack of deferred calls and their captured arguments.

```uvs
loop {
  let file = open_next()
  defer file.close()
  // in 0.3 the close waits for the task to return;
  // block-scoped, it runs at the end of each iteration
}
```

With `defer` scoped to its block, as in Zig, the compiler can emit cleanup inline on every normal exit, and a static table of program-counter ranges can cover traps and cancellation. The run-time defer stack and both `DEFER` opcodes go away. This changes the language, so it should happen before anything depends on the current behavior.

## Reference slots outlive their scope

The compiler gives every binding and temporary its own local slot and never reuses one. A reference left in a slot after its scope ends stays reachable for as long as the function runs, which for a task can be days. You can see it in the echo loop from 0.3, where the read's chunk is stored to `l0` and never read from there again:

```uva
L4:
  TEER l0      # stored, never read again
  JMP L9
```

Liveness analysis in the compiler fixes both this and the dead stores the [optimization notes](/docs/optimization-notes.md) already list. Slots can be reused, and a dead reference slot can be cleared. This goes with block-scoped `defer`, since both are about what happens when a scope ends.

## Smaller items

- **One catalog.** The compiler's `src/std.js` and the VM's `catalog.zig` describe the same library by hand. The linker catches any mismatch, but the compiler should read its catalog from the VM.
- **Cleanup has no budget.** Deferred calls run with an unlimited instruction budget, so a cleanup that loops blocks the event loop. Scheduling fairness should cover cleanup and native work too, not only ordinary bytecode.
- **Process-global state.** A scratch buffer for map keys is a global. That's fine for a standalone VM, but it has to move into the runtime before the VM can be embedded more than once in a process.

## In order

1. Resource ownership and collection, with stress tests that drop open sockets, timers and files.
2. Block-scoped `defer` and reference-slot liveness, together.
3. One catalog, generated from the VM.
4. An embedding API and a host-extension ABI, so other programs can add operations.
5. Source modules and stack traces that point at source lines.
6. A real HTTP application, and measurements of what a parked connection costs.

Optimizing individual instructions is on hold until real programs show which ones matter.
