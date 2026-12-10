# Broker comparison

The same publish/subscribe broker three ways, measured from outside by one load generator:

- [`examples/broker.uvs`](/examples/broker.uvs): UVStack, one task per connection, packed into one static executable.
- [`server.go`](server.go): Go, one goroutine per connection.
- [`server.mjs`](server.mjs): Node, callbacks on one event loop.

All three speak the UDP example's protocol (`Command` and `Reply`) over TCP. Each frame is one packet encoded as a wire `Bytes` value: a LEB128 length, then the packet. A publish is written at once to every subscriber of its topic, without waiting for the writes to finish.

## Running it

On Linux, with `go` and `node` on the PATH:

```
uvstack pack --runtime uvstack-vm-x86_64-linux-musl examples/broker.uvs -o broker
sh bench/broker/run.sh ./broker 100000 100 20s
```

[`loadgen.go`](loadgen.go) runs three phases against each broker in turn, reading the broker's resident memory and CPU time from `/proc`:

1. **Idle.** Open N connections. Each subscribes to one of 100 topics, then pings, and counts as open once its pong arrives. Wait three seconds, then measure memory over the broker's baseline.
2. **Fanout.** Publish 50 messages, one at a time and each to a different topic, from a connection that subscribes to nothing. Time how long the last subscriber takes to get each one.
3. **Churn.** For 20 seconds, 50 workers each connect, subscribe and ping, wait for the pong, and reset the connection, while the idle connections stay open. Time each cycle, and sample memory every second. A handshake not done in 100 ms is abandoned and dialed again; none were in these runs.

## Results

Measured 2026-12-09 on an AMD Ryzen AI 9 HX 370 (24 threads) running Linux 7.0, with Go 1.26 and Node 22. Everything ran over loopback. Each figure is from a single run, on a machine that was busy with other work.

### 100,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory before the first connection | 1.7 MB | 5.1 MB | 60 MB |
| Memory with all connections idle | 338 MB | 982 MB | 299 MB |
| Per idle connection | 3.4 KB | 10.0 KB | 2.4 KB |
| Fanout to 1,000 subscribers, median / max | 6.1 / 9.0 ms | 5.5 / 8.9 ms | 6.5 / 10.5 ms |
| Churn cycles in 20 s | 336,000 | 380,000 | 313,000 |
| A churn cycle, median / 99th percentile | 2.8 / 8.4 ms | 2.5 / 6.2 ms | 3.1 / 7.0 ms |
| CPU-seconds used during churn | 8.1 | 17.0 | 10.4 |
| Memory after churn | 511 MB | 1,519 MB | 312 MB |

### 10,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory with all connections idle | 35 MB | 105 MB | 104 MB |
| Per idle connection | 3.5 KB | 10.3 KB | 4.5 KB |
| Fanout to 100 subscribers, median | 0.70 ms | 0.50 ms | 0.80 ms |
| Churn cycles in 20 s | 1,296,000 | 2,769,000 | 1,182,000 |
| A churn cycle, median / 99th percentile | 0.62 / 6.9 ms | 0.33 / 0.93 ms | 0.79 / 1.3 ms |
| CPU-seconds used during churn | 19.7 | 118.1 | 20.0 |
| Memory: before churn, then its highest | 36 → 56 MB | 105 → 184 MB | 106 → 119 MB |

The first runs, before the VM's per-connection allocations were cut, measured UVStack at 4.4 KB per idle connection and 430 MB for 100,000 connections. See [What this shows](#what-this-shows).

### UVStack's collector

The longest time the broker spent in its collector at once, from `UVSTACK_GC_TRACE=1` over the same three phases with 10 seconds of churn, as the load generator's first version ran it:

| | 10,000 connections | 100,000 connections |
|---|---|---|
| Before: a whole collection, the world stopped | 31 ms | not measured |
| With pinned objects listed and the sweep between turns, marking still stopping the world | 10 ms | 76 ms |
| Now: the longest slice of marking | 0.67 ms | 1.1 ms |
| Now: the pause that ends marking | 6 µs | 36 µs |

### What you need to run each

- **UVStack:** one static executable of 988,253 bytes, which is the runtime plus 2,654 bytes of bytecode.
- **Go:** a 3.4 MB executable.
- **Node:** a 27 KB launcher and 129 MB of shared libraries, as Ubuntu packages Node 22, plus the script.

## What this shows

- **Memory per connection is in Node's range, a little above it at scale.** UVStack uses about a third of Go's memory per connection, and is far smaller at rest and on disk. At 10,000 connections it uses the least of the three; at 100,000, Node packs connections tighter, 2.4 KB to 3.4 KB. The first measurement, 4.4 KB, led to cuts in what the VM allocates for each connection, found by counting `malloc` blocks by call site:
  - a coroutine's stack is reserved once, at the size the verifier computes for its call graph, instead of doubling as it grows;
  - a small map or set grows one entry at a time, up to 8, instead of making room for 12 at once;
  - an event queue gives its buffer back when it empties, and is 40 bytes instead of 56;
  - a task keeps its two event queues inside itself, and its rarely used trap records behind pointers.

  What remains is about 2.2 KB of `malloc`, of which the libuv socket is 250 bytes and the task 264. The rest of the 3.4 KB is garbage waiting for the next collection, since the collector lets the heap grow to twice what is live.
- **Fanout costs the same in all three.** With one subscriber per connection and writes that aren't awaited, the work is in the kernel.
- **The collector no longer stops the broker.** It used to stop the world for a whole collection: 31 ms with 10,000 connections open, of which 12 went on walking every object to find the few that native code had pinned, 4.5 on marking and 11 to 14 on sweeping. Now pinned objects have their own list, and marking and sweeping run a slice at a time between turns. Marking does more in each slice the faster the program allocates, so that a collection ends before the program has allocated a heap's worth more, and a slice stops after half a millisecond once it has done that much. Large maps are marked 64 entries at a time. The one pause left traces again the tasks that ran while marking was under way.
- **Churn first measured the load generator.** Its first version reset each connection without waiting for the broker, and bound each churn worker to a loopback address of its own. The clients outran every broker's accepts and overflowed the kernel's listen queue. Even without an overflow, the kernel dropped a worker's handshakes for about a second at a time, a few hundred times a run, for Node as much as for UVStack; with every worker on 127.0.0.1 it drops none. The workers spent most of each run waiting out those seconds, so the brokers sat idle, and churn counted the waits. Now each worker waits for its pong, all connect from 127.0.0.1, and a handshake that takes 100 ms is abandoned and dialed again.
- **On one core, UVStack churns the most.** At 10,000 connections it ran 1.30 million cycles to Node's 1.18 million, each keeping one core busy; Go ran 2.77 million on about six cores. At 100,000 connections the three are close, 313,000 to 380,000 cycles, with UVStack on the least CPU. There a cycle takes 2.5 to 3 ms in all three, against under 1 ms at 10,000, and none keeps a core busy, so the limit is outside the brokers, probably in the kernel with 100,000 sockets open; that has not been checked.
- **UVStack's slowest cycles are slow.** At 10,000 connections its 99th-percentile cycle is 6.9 ms, against 1.3 for Node and 0.93 for Go, though its median is between theirs. This is not yet investigated; the collector's slices, of up to a millisecond each during churn, are the first suspect.
- **No leak under churn.** In a 60-second churn with 10,000 connections idle, the UVStack broker's memory rose to 75 MB in the first five seconds and then stayed within 0.5 MB of that. Memory after churn is the heap's high-water mark, which the allocator keeps.
