# Design note: handle lifetimes

**Status:** step 1 is built (unreleased); steps 2 and 3 are proposals.

A program leaks a handle when it opens a timer, socket, file, child, listener or signal watch and never closes it. In a long-running server, one error path that misses a `close` leaks a file descriptor every time it's taken. This note fixes that in three steps, simplest first, and stops after any step that turns out to be enough. Steps 1 and 2 are small. Step 3 is listed so it isn't forgotten, not because it's planned.

## What we have today

- **Block-scoped `defer`** (UVSB 0.4). `defer x.close()` right after the open closes `x` on every exit from its block, including traps and cancellation. Most of the leak bugs that matter, an error path that skips a `close`, are gone when code is written this way.
- **Use after close is a trap.** Every operation on a closed handle traps with `ClosedHandle`. It's caught at run time, not compile time, but it's never silent.
- **Unreachable handles lived forever** until step 1. The collector treated every open handle as a root, so a handle the program could no longer reach stayed open until the run ended. An unreachable repeating timer, listener or signal watch also counted as a producer, so the run never stalled.

## Step 1: the collector closes unreachable handles (built)

This is the fix the [review of 0.3](/blog/next.md) asked for, and the specification already promises it: dropping the last reference to a resource releases it. It's a change to the runtime only. Nothing changes in the language or the bytecode.

**The rule.** An open handle is a root only while one of these holds:

- the runtime owns it: the standard streams;
- native work it started is in flight: a write, a read, a file operation, a connect;
- its close has started and libuv hasn't released it yet.

Anything else keeps a handle alive only by being reachable: from a task's stack, from a value, or from a parked wait. When the collector finds an open handle that nothing reaches, it calls `close()` on it. The object stays until native release is done, as it does for an explicit close.

**Collection does exactly what `close()` does,** so there are no new semantics:

- a timer stops;
- a listener stops listening;
- a signal watch ends, and the signal's default action returns;
- a child's handle closes, and the process keeps running, as it does after an explicit `close`.

**How it's built:**

1. `collect` marks only closed handles that libuv hasn't released yet, which native callbacks still use. The `rt.handles` list stays, as the registry that `close` and release use.
2. A request or read source made by an operation on a handle names the handle as its **owner**, and marking the source marks the owner. An in-flight request is pinned, so its handle stays open. A request or read the program can still reach keeps it open too. That covers native work without counting it: a pending read on a pipe whose handle was dropped still completes.
3. A parked wait needs nothing new. A wait arm always names a bound source, so its sources are in the task's locals, which the collector already marks.
4. The open handles left unmarked, and what they hold, are kept through the sweep and then closed.
5. A dropped descriptor costs far more than its bytes on the heap, so heap growth alone would collect too late. Every 64 new handles, or as many as are open if that's more, also trigger a collection.
6. Tests in `test/io.test.js`:
   - 2000 files opened and dropped under a limit of 128 descriptors (without step 1, `EMFILE` after 119);
   - a dropped repeating timer reports its release;
   - a write and a read through dropped files complete;
   - a read pending on a dropped child's pipe completes while another task forces collections (without owner links, `ClosedSource`).

   The full suite also passes under collector stress.

**Open question.** A program whose only remaining producers are unreachable won't notice until something allocates and triggers a collection. Running one collection before the loop decides it's idle would let stall detection see these producers go. That's cheap, but it isn't needed for the leak fix.

## Step 2: the compiler asks for a close it can see is missing

This is a cheap check, not a type system. It catches the plain mistake of opening a handle and never closing it.

**The rule.** A `let` binding is checked when both of these hold:

- **The handle is owned.** The value is a handle and isn't borrowed. Borrowed handles are the values of `io.stdin`, `io.stdout`, `io.stderr`, `fs.stdout`, `fs.reader`, `fs.writer`, `process.stdout` and `process.stderr`. The runtime or the parent handle owns those. Every other handle value is owned: from `timer.start`, `tcp.listen`, `udp.bind`, `process.spawn`, `signal.watch`, an `Opened` or `Connection` event, or a routine that returns one.
- **The handle doesn't escape.** Every use of the binding is a method call on it, `x.read()`, or a wait arm, `x.Tick`. Passing it to a routine, returning it, storing it, or assigning it elsewhere hands it on. The compiler then trusts whoever received it.

Such a binding must be closed somewhere in its block, by `defer x.close()` or `x.close()`. If it isn't, compiling fails with ``x is opened and never closed: add `defer x.close()` after it``.

**What it doesn't do.** It doesn't check every path. A `close` on one branch satisfies it, and step 1 covers whatever slips past. It doesn't follow handles into collections or other tasks. It doesn't catch a use after close.

**The work:**
- a pass over each block's bindings after type checking, with a flag on the borrowing imports in the catalog;
- a negative test for each kind of owned handle, and a test that every example and UVBox applet still compiles. As far as I can see, they all close what they open.

## Step 3, only if 1 and 2 aren't enough: linear handles

[Encantis](https://github.com/creationix/encantis) has minimal linear values: no copying, no discarding, no storing in memory. `linear x` adds the obligation, `consume` removes it, and a flow pass checks every path. Applied here, a `linear` binding of a handle would have to be closed, or handed on, exactly once on every path. A use after close would become a compile error.

It fits block-scoped `defer`, and it needs no change to the bytecode or the VM. It doesn't fit handles as easily as it fits Encantis's allocator marks:

- **Operations borrow.** `read`, `write` and `stat` would have to borrow the handle without consuming it, and only `close` consumes it. Encantis threads the value through instead, which would be noisy here.
- **Handles are shared between tasks.** `nc` gives one connection to a reader task and a writer task.
- **Handles are stored.** They live in maps, records and options, and they arrive in events.

So it would be opt-in per binding, and would refuse storage. It would need the per-path flow analysis that step 2 avoids, over wait arms, match arms, loops, `spawn` and `defer`. Revisit it only if real programs still leak or use handles after close once steps 1 and 2 are in.
