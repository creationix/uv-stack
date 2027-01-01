---
kind: Story
date: 2026-12-08
description: Fifteen Unix commands written in UVStack and packed into one static 985 KB executable. What the runtime got right, and what it had to learn.
---
# UVBox: a case study in small commands

[UVBox](/examples/uvbox/README.md) is fifteen everyday Unix commands written as ordinary UVStack programs: `cat`, `tee`, `wc`, `head`, `tail -f`, `timeout`, `nc`, `watch` and some smaller ones. They are packed with the runtime into one static Linux executable, BusyBox-style. It isn't trying to replace BusyBox. The point was to give the runtime real work: programs that live in pipelines, get killed by signals, report exit statuses, and stream more data than fits in memory.

The result is a 985,545-byte executable for x86_64, of which the applets are about 14 KB of bytecode (`true` is 36 bytes, `tail` 2,118). It copies a gigabyte through a pipe, or over a socket in both directions, with a peak of about 6 MiB, the same as for 64 MiB. Anyone can build their own toolbox from a prebuilt runtime without a compiler, even [in a browser](/examples/uvbox/builder.html). Getting there took a dozen new host operations, two breaking changes, and three runtime bugs found along the way.

*Since this was written, the applets have been rewritten in the language as it is now, and the runtime has grown. [UVBox's own page](/examples/uvbox/README.md) has today's sizes and times.*

## What worked

### Commands are event programs

Most of these commands wait on more than one thing at once. `timeout` waits on its child, its deadline, and the signals it has to forward. In UVStack that's one `wait`, and each arm says what happens next:

```uvs
wait {
  child.Exit(status) => finish(status, false)
  child.Error(err) => cannot_run(command, err)
  term.Received => child.kill("SIGTERM")
  interrupt.Received => child.kill("SIGINT")
  deadline.Tick => break
}
```

`nc` is two tasks, one copying standard input to the socket and one copying the socket to standard output. When input ends, the first half-closes the connection while the second keeps reading. `tail -f` is a loop of timer ticks and `stat` calls that notices truncation and reopens the file. None of them needed a callback, a promise or a state machine. The scheduler and the typed wait did the bookkeeping, and the source reads in the order things happen.

### Bounded memory comes from the model

A stream read in UVStack is a request for one chunk (64 KiB), and the program waits for it before asking for another. A copy loop therefore has exactly one chunk in flight per direction, and a slow reader slows the writer instead of growing a buffer. Nothing had to be tuned for this:

| UVBox on x86_64 Linux | Time | Peak RSS |
|---|---|---|
| `true` | 0.6 ms | 1.3 MiB |
| `cat` 1 GiB through a pipe | 0.33 s | 5.8 MiB |
| `wc -c` 1 GiB | 0.47 s | 5.9 MiB |
| `tee` 1 GiB to a file and /dev/null | 0.72 s | 6.1 MiB |
| `nc` 1 GiB over loopback | | client 6.0 MiB, server 6.3 MiB |

Peak memory is the same for 64 MiB as for 1 GiB. But the runtime at rest takes 1.3 MiB, the same as BusyBox, so the copy loop isn't what costs the other 4.6 MiB. Each read allocates a fresh 64 KiB `Bytes`, and spent chunks pile up until the heap reaches the collector's threshold. Run with a collection at every allocation, `cat` peaks at 1.5 MiB. The bound holds, but most of it is the collector's slack, and that's a tuning question rather than a design one.

### One catalog, with a fingerprint

Every host operation is a line in [catalog.txt](/native/src/catalog.txt), which the VM embeds and the compiler reads a generated copy of. Adding `dns.resolve` for `nc` meant one line there, one native function, and nothing else for the compiler to learn. The runtime also carries the SHA-256 of its catalog, so a packer can check a module and a runtime against each other from the bytes alone. A mismatch is refused when the executable is built, not discovered later as a link error on someone else's machine.

### Packing is only bytes

A packed executable is the runtime, then the modules, then a 16-byte trailer that says where they start. Building one compiles and appends; it needs no Zig, C compiler or linker. The packer is plain JavaScript with no Node APIs, so the browser builder and the command line run the same function. For the same inputs they produced byte-identical executables. The runtimes are reproducible too: building one twice gives the same bytes, so a published checksum means something.

*Update:* since 0.8 the packer is written in UVStack, like the rest of `uvstack`. The builder page runs that same program, on the VM built for WebAssembly.

### Verification at the boundary

The runtime verifies the selected module every time it starts, exactly as it does a module file. A damaged archive is refused with status 126 instead of being run as a plain VM. A bad applet doesn't stop the others from running, because only the one that was asked for is verified.

## What it had to learn

### A way out

UVStack had no way to end a program with a status. A command needs one on every error path, and an error path usually sits in a branch that otherwise yields a value. So `exit(status)` arrived with a return type of `Never`, and so did user routines declared `-> Never`. A call to one can stand where a value is expected:

```uvs
let first = match given.get(0) {
  Some(a) => a
  None => usage()
}
```

`exit` cancels every task, so deferred cleanup still runs, and the caller unwinds at once. A few smaller gaps showed up the same way: `String.join`, `Int.parse`, byte search and slicing, and `program_name()` for a program that can be invoked under several names.

### defer in a loop

The [review of 0.3](/blog/next.md) predicted that function-scoped `defer` would surprise someone in a loop. It did, twice. `cat` deferred each file's close inside its loop over arguments, and `watch` deferred each run's timer. Both held every resource open until the program ended. The tests didn't catch it, because the programs were correct apart from their resource usage, which was unbounded.

The real fix is still block-scoped `defer`, which needs the compiler changes the review describes. For now `defer` inside a loop is a compile error, and a loop body that owns a resource goes in its own routine. It's a **breaking** change, made on purpose so that code relying on the current behaviour doesn't build up before the fix.

*Update:* `defer` now belongs to its block (see the [changelog](/CHANGELOG.md)), and `cat`, `tail -f` and `watch` use it inside their loops.

### Standard input isn't one thing

Before UVBox, a program could only `print`. Streaming standard input and output meant giving the guest stream handles over descriptors 0, 1 and 2. These turn out to be at least three kinds of thing:

- A terminal, which libuv drives as a TTY.
- A pipe or socket, which is a libuv stream.
- A regular file or `/dev/null`, which can't be a libuv stream at all, so it goes through the runtime's ordered file queue presented as a stream.

Each handle wraps a duplicate of its descriptor, so closing it doesn't close the process's own. A duplicate still shares the open file description, though, so making it non-blocking makes the *shell's* terminal non-blocking too. The runtime now restores descriptor flags and the terminal mode on exit, and its synchronous `print` waits out the `EAGAIN` that it suddenly started getting. One limitation remains: lines from `print` aren't ordered with stream writes still in flight.

### Signals have owners

The runtime's own rule was simple: SIGINT or SIGTERM cancels every task, cleanup runs, and the process exits. That's right for `cat` and wrong for `timeout`, which has to receive SIGTERM and pass it to its child. A program that opens `signal.watch` now owns that signal until it closes the watch.

The sandbox found a subtler mistake. A process that starts with a signal ignored, after `trap '' TERM` or as a background job of a non-interactive shell, is meant to keep ignoring it. The runtime installed its handler anyway, so `timeout -k` reported 124 instead of 137: the child it should have had to kill had died of a SIGTERM it should have ignored. The runtime now leaves a signal alone if it was ignored at startup.

Exit statuses got the same scrutiny, and that is the second **breaking** change. A runtime fault had exited with 1, which a shell can't tell apart from "grep found nothing". A program stopped by SIGTERM had exited with 0. Now a fault is 70, an invalid module is 126, and a stop by signal is 128 plus its number.

### An interpreter is not sendfile

Every chunk `cat` copies goes through the VM: a read completes, a task resumes, a write is submitted. BusyBox hands the whole copy to the kernel:

| | UVBox | BusyBox |
|---|---|---|
| `cat` 1 GiB file to /dev/null | 0.52 s, 5.7 MiB | 0.02 s, 1.3 MiB |
| `cat` 1 GiB through a pipe | 0.33 s, 5.8 MiB | 0.05 s, 1.3 MiB |
| `wc -c` 1 GiB | 0.47 s, 5.9 MiB | 5.6 s, 1.3 MiB |
| start, run and exit `true` | 0.6 ms | 0.3 ms |

The `wc` row says more about BusyBox's `wc`, which looks at every byte even for `-c`, than about the VM. The `cat` rows are the honest comparison. About 3 GB/s is fine for a tool and nowhere near the kernel. A host operation that splices one stream into another would let a copy loop skip the VM entirely, and is worth adding once a real program needs it. Every chunk is also a new allocation, which the collector then has to find (see above): reusing a read buffer once its contents are written out would save both the work and the memory. Startup at twice BusyBox's hasn't been profiled yet.

### Smaller things

- **The info a packer reads has to survive linking.** On macOS the optimized build dead-stripped the exported compatibility record, since nothing referenced it. `--version` now prints from that record, so no linker can remove it.
- **Finding yourself needs `/proc`.** The runtime locates its payload through `uv_exepath`. Without procfs it falls back to `argv[0]`, which only works when that is a path.
- **No file watching.** `tail -f` polls with `stat`, because the catalog has no file-system events.
- **No process groups.** `timeout` manages its direct child only. A child that forks and exits leaves its grandchildren to run past the deadline.

## What comes next

UVBox confirmed the order in the [plan after 0.3](/blog/next.md) and added a few items to it. Block-scoped `defer` comes first, now that the loop case has bitten twice. Then a stream-to-stream copy in the host, file-system events, and process groups for `spawn`. The applets stay in the test suite, packed and unpacked, so each change to the runtime runs against fifteen programs that people actually use.
