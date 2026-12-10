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
3. **Churn.** For 20 seconds, 50 workers connect, subscribe and reset the connection without reading, while the idle connections stay open. Sample memory every second.

## Results

Measured 2026-12-09 on an AMD Ryzen AI 9 HX 370 (24 threads) running Linux 7.0, with Go 1.26 and Node 22. Everything ran over loopback. Each figure is from a single run, on a machine that was busy with other work. Churn is the noisiest: the same broker's count varied by up to 60% between sessions, so compare churn only within a table.

### 100,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory before the first connection | 1.7 MB | 5.1 MB | 60 MB |
| Memory with all connections idle | 335 MB | 982 MB | 299 MB |
| Per idle connection | 3.4 KB | 10.0 KB | 2.4 KB |
| Fanout to 1,000 subscribers, median / max | 7.9 / 8.7 ms | 5.5 / 7.4 ms | 6.1 / 10.5 ms |
| Churn cycles in 20 s | 654,000 | 959,000 | 672,000 |
| CPU-seconds used during churn | 6.7 | 27.3 | 10.9 |
| Memory after churn | 514 MB | 1,621 MB | 799 MB |

UVStack's fanout median was 5.9 to 6.3 ms in four other runs the same day.

### 10,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory with all connections idle | 35 MB | 106 MB | 104 MB |
| Per idle connection | 3.4 KB | 10.3 KB | 4.5 KB |
| Fanout to 100 subscribers, median | 0.53 ms | 0.53 ms | 0.64 ms |
| Churn cycles in 20 s | 507,000 | 1,252,000 | 735,000 |
| CPU-seconds used during churn | 5.3 | 33.2 | 9.8 |
| Memory: before churn, then its highest | 36 → 55 MB | 106 → 183 MB | 106 → 130 MB |

The first runs, before the VM's per-connection allocations were cut, measured UVStack at 4.4 KB per idle connection and 430 MB for 100,000 connections. See [What this shows](#what-this-shows).

### UVStack's collector

The longest time the broker spent in its collector at once, from `UVSTACK_GC_TRACE=1` over the same three phases with 10 seconds of churn:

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
- **The collector no longer stops the broker.** It used to stop the world for a whole collection: 31 ms with 10,000 connections open, of which 12 went on walking every object to find the few that native code had pinned, 4.5 on marking and 11 to 14 on sweeping. While it stopped, clients overflowed the kernel's accept queue, so their connection attempts were retried a second later. Now pinned objects have their own list, and marking and sweeping run a slice at a time between turns. Marking does more in each slice the faster the program allocates, so that a collection ends before the program has allocated a heap's worth more, and a slice stops after half a millisecond once it has done that much. Large maps are marked 64 entries at a time. The one pause left traces again the tasks that ran while marking was under way.
- **Churn is on par with Node at 100,000 connections, on less CPU, but not yet at 10,000.** At 100,000 connections UVStack churned as many connections as Node on 60% of its CPU. At 10,000 it churns the fewest, though at about 96,000 cycles per CPU-second, against 75,000 for Node and 38,000 for Go, it does the least work for each. It is busy only a quarter of the time, so something other than its CPU or its collector holds it back, and that is not yet found. With only 100 idle connections, before these changes, it churned faster than Node: 583,000 cycles against 425,000 in 10 seconds.
- **No leak under churn.** In a 60-second churn with 10,000 connections idle, the UVStack broker's memory rose to 75 MB in the first five seconds and then stayed within 0.5 MB of that. Memory after churn is the heap's high-water mark, which the allocator keeps.
