---
kind: Story
date: 2026-12-09
description: The plan after 0.3, two releases later. Block-scoped defer, a close check in the compiler, a collector that closes what nothing reaches, and locals that stop counting after their last use.
---
# Handles that clean up after themselves

[What comes after 0.3](next.md) put two items first: handles that never become garbage, and block-scoped `defer` together with reference-slot liveness. Both are done, in 0.5 and 0.6. This post follows one handle through the four layers that now look after it, cheapest first, and then says where the plan was wrong.

A handle is a timer, socket, listener, file, child process or signal watch. A handle left open costs a file descriptor or a running libuv watcher, not just bytes. In a server that runs for weeks, one error path that misses a `close` leaks one every time it's taken.

## 1. `defer` belongs to its block

The first fix is to make the right code easy to write. Since 0.5, `defer` runs when control leaves the block it's written in: at the block's end, on `break`, `continue` or `return`, or on a trap or cancellation. A `defer` in a loop runs at the end of each pass, as in Zig.

```uvs
loop {
  let file = open_next()
  defer file.close()
  // closed at the end of every pass, not when the task returns
}
```

The compiler emits deferred calls inline at each normal exit from a block. A table of program-counter ranges sends a trap to the block's landing pad, which runs the same calls and ends with `RESUME`. The values a `defer` captures are ordinary locals, so the VM no longer has a run-time stack of deferred calls. Its two opcodes are gone too. Modules grew by about 4%.

## 2. The compiler asks for the close

A `let` that owns a handle must close it in its block, unless it hands the handle on by passing, returning, storing or aliasing it. Otherwise compiling fails:

```
file is opened and never closed: add `defer file.close()` after it
```

The check is cheap and doesn't follow paths: a `close` on one branch satisfies it. Views of handles owned elsewhere, such as `io.stdout()` or `file.reader()`, aren't checked. The examples, the UVBox applets and every program on this site already passed. Programs in eight of our own tests didn't: they left a pause timer, a child or a pipe open.

We considered linear handles, closed exactly once on every path and checked at compile time, after [Encantis](https://github.com/creationix/encantis), and decided against them. Handles here are shared between tasks, stored in maps and delivered in events. Checking that statically needs a per-path analysis and a new qualifier, to catch what the other three layers already catch.

## 3. The collector closes what nothing reaches

Before 0.5, every open handle was a root, so a dropped socket stayed open until the run ended. Now an open handle is a root only while the runtime owns it (the standard streams), while native work it started is in flight, or while its close is in progress. Anything else keeps a handle alive only by reaching it. When the collector finds an open handle that nothing reaches, it closes it, exactly as `close()` would.

Two details made this work:

- **Owner links.** A read or request made on a handle names the handle as its owner, and marking the source marks the handle. A pending read on a dropped child's pipe still completes.
- **Two extra triggers.** A dropped descriptor costs far more than its heap bytes, so every 64 new handles also trigger a collection. A program whose tasks are all parked never collects between turns, so after a quiet second the VM collects once. Without that, a dropped repeating timer would keep the run alive forever.

The test opens and drops 2,000 files under a limit of 128 descriptors. Without this layer it fails with `EMFILE` after 119.

## 4. Locals stop counting after their last use

The third layer has a gap: "nothing reaches it" meant nothing on the task's reference stack, and that stack holds every local the function ever wrote. Here is the echo task from the [TCP echo example](/examples/tcp-echo.uvs), as the compiler still emits it:

```uva
L2:
  GETR p0
  AWAIT 4 L4 L22 L6    # peer.read(): parked here between chunks
L4:
  TEER l1              # the chunk: stored, never read again
  JMP L12
L12:
  SETR l3              # bytes
  GETR p0
  GETR l3              # the last read of bytes
  AWAIT 5 L2 L16       # peer.write(bytes)
```

Through 0.5, a connection parked at `L2` waiting for its next chunk kept its last chunk alive through `l1` and `l3`, up to 64 KiB. On an idle connection that could mean hours. The same gap kept a handle alive after it was passed on, for as long as the function ran.

Since 0.6, the verifier works out which reference locals may still be read before each instruction. It already walks every path through a body to check types, so it records each instruction's successors as it goes and then runs a backward pass. A trap's path to its landing pad counts. That keeps `l0`, the copy of `peer` that the `defer` will close, live across the whole loop, while `l1` and `l3` are dead at `L2`. The collector then marks only the live locals at each frame's position and clears the dead ones it skips. If the analysis were ever wrong, the VM would stop on an empty slot rather than read freed memory and carry on.

The new test hands a repeating timer to a function and never reads the local again. The collector closes the timer while `main` carries on waiting, and the timer's `released()` source reports it.

## Where the plan was wrong

- **Liveness went in the verifier, not the compiler.** The plan put it in the compiler, together with slot reuse. But the VM checks every module it loads rather than trusting the compiler, so the verifier is where liveness belongs. Bytecode doesn't change, assembly written by hand gets it too, and a module built by 0.5 benefits unchanged. The compiler still emits the dead `TEER l1` above. Dropping that store and reusing slots are left in the [optimization notes](/docs/optimization-notes.md). (Update, later the same day: the compiler now does both. See the [changelog](/CHANGELOG.md).)
- **Not every running handle is a root.** The plan counted a live listener and a running timer as roots. Then a dropped repeating timer could never be collected, so they aren't roots, and the quiet-second collection exists for idle programs instead.
- **"Together" turned out to be one release apart.** Block-scoped `defer` changed the language and the bytecode. Liveness changed neither, so it could wait for 0.6.

0.6 also made the JSON encoding of enums shorter; the [changelog](/CHANGELOG.md) has that. The single host catalog that the plan asked for is in place too: the VM reads [catalog.txt](/native/src/catalog.txt), and the compiler's copy is generated from it. Next come an embedding API, stack traces that point at source lines, and a real HTTP application.
