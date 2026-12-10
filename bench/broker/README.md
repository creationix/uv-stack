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
| Memory with all connections idle | 339 MB | 982 MB | 300 MB |
| Per idle connection | 3.5 KB | 10.0 KB | 2.5 KB |
| Fanout to 1,000 subscribers, median / max | 6.0 / 8.1 ms | 5.5 / 9.0 ms | 6.2 / 10.2 ms |
| Churn cycles in 20 s | 803,000 | 934,000 | 815,000 |
| CPU-seconds used during churn | 8.9 | 26.6 | 10.5 |
| Memory after churn | 514 MB | 1,613 MB | 346 MB |

### 10,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory with all connections idle | 36 MB | 105 MB | 104 MB |
| Per idle connection | 3.5 KB | 10.3 KB | 4.5 KB |
| Fanout to 100 subscribers, median | 0.53 ms | 0.52 ms | 0.79 ms |
| Churn cycles in 20 s | 558,000 | 1,306,000 | 1,058,000 |
| CPU-seconds used during churn | 5.8 | 34.6 | 13.4 |
| Memory: before churn, then its highest | 37 → 57 MB | 105 → 184 MB | 106 → 135 MB |

The first runs, before the VM's per-connection allocations were cut, measured UVStack at 4.4 KB per idle connection and 430 MB for 100,000 connections. See [What this shows](#what-this-shows).

### What you need to run each

- **UVStack:** one static executable of 980,957 bytes, which is the runtime plus 2,654 bytes of bytecode.
- **Go:** a 3.4 MB executable.
- **Node:** a 27 KB launcher and 129 MB of shared libraries, as Ubuntu packages Node 22, plus the script.

## What this shows

- **Memory per connection is in Node's range, a little above it at scale.** UVStack uses about a third of Go's memory per connection, and is far smaller at rest and on disk. At 10,000 connections it uses the least of the three; at 100,000, Node packs connections tighter, 2.5 KB to 3.5 KB. The first measurement, 4.4 KB, led to cuts in what the VM allocates for each connection, found by counting `malloc` blocks by call site:
  - a coroutine's stack is reserved once, at the size the verifier computes for its call graph, instead of doubling as it grows;
  - a small map or set grows one entry at a time, up to 8, instead of making room for 12 at once;
  - an event queue gives its buffer back when it empties, and is 40 bytes instead of 56;
  - a task keeps its two event queues inside itself, and its rarely used trap records behind pointers.

  What remains is about 2.2 KB of `malloc`, of which the libuv socket is 250 bytes and the task 264. The rest of the 3.5 KB is garbage waiting for the next collection, since the collector lets the heap grow to twice what is live.
- **Fanout costs the same in all three.** With one subscriber per connection and writes that aren't awaited, the work is in the kernel.
- **The collector's pauses limit churn.** At 10,000 connections UVStack churns the fewest connections, yet uses the least CPU per cycle: about 96,000 cycles per CPU-second, against 79,000 for Node and 38,000 for Go. Its collector stops the world and visits every live object. Before the allocation cuts, a VM instrumented to time its collections (not committed) showed 14 to 27 ms pauses with 10,000 connections open, walking up to 234,000 objects. During a pause, the clients overflow the kernel's accept queue, so their connection attempts are retried a second later, and the broker sits idle in the meantime. With only 100 idle connections, UVStack churned faster than Node: 583,000 cycles against 425,000 in 10 seconds.
- **No leak under churn.** In a 60-second churn with 10,000 connections idle, the UVStack broker's memory rose to 75 MB in the first five seconds and then stayed within 0.5 MB of that. Memory after churn is the heap's high-water mark, which the allocator keeps.
