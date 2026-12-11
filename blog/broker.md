---
kind: Story
date: 2026-12-11
description: The same publish/subscribe broker in UVStack, Go and Node, holding 100,000 connections. What the first numbers said, three fixes they led to, and the result that is still behind.
---
# A broker at 100,000 connections

[UVBox](uvbox.md) gave the runtime short-lived work: commands that start, copy and exit. A server is the other kind. It holds many connections that mostly do nothing, and it has to answer the busy ones on time. So the next test was a publish/subscribe broker, [`examples/broker.uvs`](/examples/broker.uvs), written the same way in Go and in Node and measured from outside by one load generator.

The first run said three things. UVStack used 4.4 KB of memory per idle connection, against 10.0 for Go and 2.4 for Node. It delivered a publish to its subscribers as fast as either. And it stopped for 31 ms at a time to collect garbage with 10,000 connections open. This post is about what was done with each of those, and about a fourth finding: the benchmark's churn phase was measuring itself. The numbers, the three programs and the load generator are in [`bench/broker`](/bench/broker/README.md).

## The program

The broker speaks the [UDP example](/examples/)'s protocol over TCP. Each connection is one task. It reads, cuts whole frames out of what has arrived, and handles each command:

```uvs
task session(id: Int, peer: TcpStream, clients: Map<Int, TcpStream>, members: Map<Topic, Set<Int>>) -> Unit {
  defer peer.close()
  let mine = Set<Topic>.new()
  defer leave(id, mine, clients, members)

  let mut pending = b""
  loop {
    let reading = peer.read()
    let chunk = wait {
      reading.Data(chunk) => chunk
      reading.Eof => return
      reading.Error(_) => return
    }
    pending = if pending.is_empty() { chunk } else { Bytes.concat([pending, chunk]) }
    // ...decode each whole frame in `pending` and handle it
  }
}
```

The tasks share two collections: every open connection by id, and the ids subscribed to each topic. There are no locks, because one task runs at a time and a `fn` can't suspend. The deferred `leave` takes a connection out of both however it ends: end of stream, an error, a frame that doesn't decode, or the whole broker shutting down.

The Go broker has a goroutine per connection and a mutex. The Node broker is callbacks on one event loop. All three write a publish to every subscriber at once, without waiting for the writes.

## What was measured

The load generator runs three phases against each broker and reads the broker's memory and CPU time from `/proc`:

1. **Idle.** Open N connections, each subscribed to one of 100 topics, and measure memory once they are quiet.
2. **Fanout.** Publish to one topic at a time and time how long the last subscriber takes to get the message.
3. **Churn.** For 20 seconds, 50 workers each connect, subscribe, ping, wait for the pong and reset the connection, while the idle connections stay open.

Everything ran over loopback on one Linux machine, an AMD Ryzen AI 9 HX 370, with Go 1.26 and Node 22. Each figure is from a single run on a machine that was busy with other work, so read small differences as none.

## Where it ended up

With 100,000 connections:

| | UVStack | Go | Node |
|---|---|---|---|
| Memory before the first connection | 1.7 MB | 5.1 MB | 60 MB |
| Memory with all connections idle | 338 MB | 982 MB | 299 MB |
| Per idle connection | 3.4 KB | 10.0 KB | 2.4 KB |
| Fanout to 1,000 subscribers, median / max | 6.1 / 9.0 ms | 5.5 / 8.9 ms | 6.5 / 10.5 ms |
| Churn cycles in 20 s | 336,000 | 380,000 | 313,000 |
| A churn cycle, median / 99th percentile | 2.8 / 8.4 ms | 2.5 / 6.2 ms | 3.1 / 7.0 ms |
| CPU-seconds used during churn | 8.1 | 17.0 | 10.4 |

With 10,000:

| | UVStack | Go | Node |
|---|---|---|---|
| Memory with all connections idle | 35 MB | 105 MB | 104 MB |
| Per idle connection | 3.5 KB | 10.3 KB | 4.5 KB |
| Fanout to 100 subscribers, median | 0.70 ms | 0.50 ms | 0.80 ms |
| Churn cycles in 20 s | 1,296,000 | 2,769,000 | 1,182,000 |
| A churn cycle, median / 99th percentile | 0.62 / 6.9 ms | 0.33 / 0.93 ms | 0.79 / 1.3 ms |
| CPU-seconds used during churn | 19.7 | 118.1 | 20.0 |

UVStack and Node each run on one core. Go used about six during churn at 10,000 connections, which is how it ran twice the cycles.

What you need on the machine to run each: for UVStack, one static executable of 988,253 bytes, which is the runtime plus 2,654 bytes of bytecode. For Go, a 3.4 MB executable. For Node, as Ubuntu packages it, a launcher and 129 MB of shared libraries, plus the script.

## 4.4 KB for a connection that does nothing

A parked `session` task is waiting on one read. It should cost a socket, a task and a few locals. Counting `malloc` blocks by call site, with 2,000 idle connections and then with 100,000, showed what else it was paying for:

- **Stacks that had grown by doubling.** A coroutine's two operand stacks started small and doubled as needed, so a parked task held whatever its deepest moment had left it. The verifier already walks every function. Now it also bounds each function's stacks and frame depth through its call graph, and `spawn` reserves exactly that, once. Only a task whose call graph recurses still grows.
- **Maps that started at 12 entries.** Each session has a set of its topics, usually holding one. A small map or set now grows to 1, 2, 4 and then 8 entries.
- **Event queues that kept their buffers.** A queue that had held one event kept room for it. It now gives the buffer back when it empties, and the queue itself is 40 bytes instead of 56.
- **Fields every task carried and few used.** A task's trap records moved behind pointers, and its two event queues moved inside it.

That brought 4.4 KB down to 3.5. About 2.2 KB of that is live `malloc`, of which the libuv socket is 250 bytes and the task 264. The rest is garbage waiting for the next collection, because the collector lets the heap grow to twice what is live before it runs.

A compiler change made just before the broker helped here too. It [shares slots between locals that are never live together](/CHANGELOG.md), which took the echo task's frame from 7 slots to 3.

## 31 ms with the world stopped

The collector was a plain mark and sweep that stopped every task until it finished. `UVSTACK_GC_TRACE=1` printed where a collection's time went with 10,000 connections open: 12 ms walking every object to find the few that native code had pinned, 4.5 ms marking, and 11 to 14 ms sweeping.

The first two parts were cheap to fix. Pinned objects got a list of their own, so nothing walks the heap to find them. The sweep moved between scheduler turns, 2,048 objects at a time, which is safe because nothing can reach an object that marking missed. That left a 10 ms stop at 10,000 connections, and 76 ms at 100,000: marking still grows with the heap.

So marking went incremental too, a slice between turns:

- An object made while marking is under way is marked as it is made.
- Arrays, variants and byte strings never change once filled, so they need no write barrier. The few places that store a reference into an existing object do: a map or set insert, an event posted to a queue, a handle's fields.
- A task that runs after marking has traced it is traced again, in one short pause when marking ends. That pause is the only time the world stops.
- Each slice does more the faster the program allocates, so a collection finishes before the program has allocated a heap's worth more, and stops after half a millisecond once it has kept up.
- A large map or list is traced 64 entries at a time. The broker's `clients` map has 100,000.

| The longest stop | 10,000 connections | 100,000 connections |
|---|---|---|
| Before: a whole collection | 31 ms | not measured |
| Pinned list, sweep between turns | 10 ms | 76 ms |
| Now: the longest slice of marking | 0.67 ms | 1.1 ms |
| Now: the pause that ends marking | 6 µs | 36 µs |

An incremental collector is easy to get subtly wrong, and the failure is a freed object that something still points to, some time later. Under `UVSTACK_GC_STRESS=1` a collection marks one object per turn, and the VM checks between turns that nothing marking has traced refers to anything unmarked. To see whether the tests would notice a mistake, pieces were taken out one at a time. A test that moves values between maps and stacks while marking runs fails without the map barrier, without the second trace of a task, and without a fix to a map's position when it loses an entry marking has already passed. It does not fail without the barrier on event posts. As far as we can tell that barrier is not needed today, since a payload is either made as it is posted or belongs to a task that gets traced again. It stays, for payloads that may come later, and it is the one part the tests don't hold up.

## The benchmark was measuring itself

The first churn numbers had UVStack last, at about half of Node's cycles, and the collector's pauses looked like the reason. With the pauses gone, churn barely moved. Worse, every broker was idle for most of the run.

The kernel's counters explained it. The load generator reset each connection without waiting for the broker to answer, so 50 workers outran every broker's `accept` and overflowed the listen queue. A client whose handshake is dropped waits a second before trying again. There were hundreds of those waits per run, for Node as much as for UVStack. The benchmark was counting one-second timeouts.

Waiting for the pong before the reset ended the overflows, but not the waits. Each worker had been bound to a loopback address of its own, and the kernel dropped a worker's handshakes for about a second at a time. With every worker on 127.0.0.1 it drops none. We don't know why the per-address version behaves that way.

Now a churn cycle is closed-loop: connect, subscribe, ping, wait for the pong, reset. A handshake that takes more than 100 ms is abandoned, dialed again and counted. None were in the published runs. Every churn number above is from this version, for all three brokers.

The lesson is an old one. When all three brokers show the same odd thing, look at what they have in common.

## Still behind

At 10,000 connections UVStack's median churn cycle, 0.62 ms, sits between Go's and Node's. Its 99th percentile does not: 6.9 ms, against 1.3 for Node and 0.93 for Go. One cycle in a hundred takes ten times the usual. This hasn't been investigated. The collector's slices during churn, each up to a millisecond with more work added as allocation speeds up, are the first suspect, and that is the next thing to measure.

Two smaller things are open. At 100,000 connections a cycle takes 2.5 to 3 ms in all three brokers and none of them keeps a core busy, so the limit is somewhere outside them, probably in the kernel with that many sockets open. That hasn't been checked. And Node holds an idle connection in 2.4 KB at 100,000, a kilobyte less than UVStack, most of which is the collector's slack.

## What this says about the design

None of the three fixes changed the language or the bytecode. The stack bound came from the verifier, which already had to walk every function's call graph and stack depths to check types. The barrier-free objects came from values that can't be changed once built. The short final pause came from tasks that park with empty stacks, so tracing one again is a walk over its locals.

A broker in 180 lines, in a 988 KB executable with nothing else to install, that holds 100,000 connections in a third of Go's memory and stops for 36 microseconds: that's where the runtime is this week. The slow hundredth cycle is where it goes next.
