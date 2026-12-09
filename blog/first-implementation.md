---
kind: Story
date: 2026-11-24
description: A specification, and a first implementation of all of it in plain JavaScript: compiler, assembler, verifier, VM and codecs.
---
# A specification that runs

UVStack began as a specification: a statically typed language for event-driven programs, a stack bytecode for it, and a protocol for sending its algebraic data types over a socket. Version 0.1 is the first implementation of the whole of it, in plain JavaScript on Node.js, with no dependencies.

## The idea

Event-driven code usually hides its events behind callbacks or promises, so the runtime only ever sees "something will call this later". UVStack makes the wait itself part of the language. A task waits on a table of **(source, event kind)** pairs, and the arm that receives an event decides what runs next:

```uvs
task main() -> Unit {
  let interval = timer.start(100, 100)
  let deadline = timer.start(550, 0)
  defer interval.close()
  defer deadline.close()

  let mut ticks = 0
  loop {
    let expired = wait {
      interval.Tick => false
      deadline.Tick => true
    }
    if expired { break }
    ticks = ticks + 1
    print("tick \(ticks)")
  }
  print("deadline after \(ticks) ticks")
}
```

Because the VM knows exactly what each parked task is waiting for, it can check every arm's payload type before the program runs, detect a program that can never wake up again, and cancel a task cleanly by detaching its whole wait.

## What's in 0.1

- **A source compiler**: lexer, parser, type and effect checking, exhaustive pattern matching, and lowering to typed stack code.
- **A text assembler** with labels and named wait tables, and a disassembler that prints any module back as assembly.
- **UVSB**, the binary module format, with a reader and a writer.
- **A verifier and linker**: declaration checks, import and event linking, and a forward worklist over every function body.
- **A VM** with source-specific waits, tasks, `defer`, cancellation and stall detection.
- **Host operations** on Node's own libuv loop: timers, TCP, UDP, files and processes.
- **Canonical binary and JSON codecs** for `@wire` types.

The tests cover the specification's codec vectors, its minimal module, its negative verifier cases and its table of behavioral conformance cases, against real sockets and processes.

## Five examples

The examples written for 0.1 are still the ones in the repository: a [TCP echo server](/examples/#tcp-echo), a [UDP publish/subscribe server](/examples/#udp-pubsub), [timers](/examples/#timers), [cat](/examples/#cat) and a [module in assembly](/examples/#hello). The echo and publish/subscribe servers are the worked programs from the specification, and they run unmodified.
