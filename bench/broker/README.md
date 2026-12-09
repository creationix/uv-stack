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

Measured 2026-12-09 on an AMD Ryzen AI 9 HX 370 (24 threads) running Linux 7.0, with Go 1.26 and Node 22. Everything ran over loopback. Each figure is from a single run, on a machine that was busy with other work, so treat differences under about 20% as noise.

### 100,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory before the first connection | 1.7 MB | 5.1 MB | 60 MB |
| Memory with all connections idle | 430 MB | 982 MB | 299 MB |
| Per idle connection | 4.4 KB | 10.0 KB | 2.4 KB |
| Fanout to 1,000 subscribers, median / max | 6.3 / 8.8 ms | 5.6 / 8.0 ms | 6.3 / 9.6 ms |
| Churn cycles in 20 s | 331,000 | 891,000 | 522,000 |
| CPU-seconds used during churn | 4.3 | 24.1 | 8.3 |
| Memory after churn | 733 MB | 1,582 MB | 796 MB |

### 10,000 connections

| | UVStack | Go | Node |
|---|---|---|---|
| Memory with all connections idle | 45 MB | 105 MB | 104 MB |
| Per idle connection | 4.5 KB | 10.2 KB | 4.5 KB |
| Fanout to 100 subscribers, median | 0.70 ms | 0.65 ms | 0.79 ms |
| Churn cycles in 20 s | 549,000 | 1,165,000 | 1,121,000 |
| CPU-seconds used during churn | 6.0 | 32.8 | 13.8 |
| Memory: before churn, then its highest | 46 → 78 MB | 105 → 187 MB | 106 → 135 MB |

### What you need to run each

- **UVStack:** one static executable of 980,573 bytes, which is the runtime plus 2,654 bytes of bytecode.
- **Go:** a 3.4 MB executable.
- **Node:** a 27 KB launcher and 129 MB of shared libraries, as Ubuntu packages Node 22, plus the script.

## What this shows

- **Memory per connection is in Node's range, not below it.** UVStack uses less than half Go's memory per connection, and is far smaller at rest and on disk. Node packs connections tighter once there are 100,000 of them. Only about 1 KB of each UVStack connection is in the collected heap. The rest is non-collected allocations through musl's `malloc`: the libuv socket, each source's event queues, and the task's stacks, frames and wait record. That is where to look first.
- **Fanout costs the same in all three.** With one subscriber per connection and writes that aren't awaited, the work is in the kernel.
- **The collector's pauses limit churn.** UVStack churns the fewest connections yet uses the least CPU per cycle: about 91,000 cycles per CPU-second at 10,000 connections, against 81,000 for Node and 35,000 for Go. Its collector stops the world and visits every live object. A VM instrumented to time its collections (not committed) showed 14 to 27 ms pauses with 10,000 connections open, walking up to 234,000 objects. During a pause, the clients overflow the kernel's accept queue, so their connection attempts are retried a second later, and the broker sits idle in the meantime. With only 100 idle connections, UVStack churned faster than Node: 583,000 cycles against 425,000 in 10 seconds.
- **No leak under churn.** In a 60-second churn with 10,000 connections idle, the UVStack broker's memory rose to 75 MB in the first five seconds and then stayed within 0.5 MB of that. Memory after churn is the heap's high-water mark, which the allocator keeps.
