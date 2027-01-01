# UVBox: a small toolbox written in UVStack

UVBox is a collection of everyday Unix commands written as ordinary UVStack programs and packed into one static Linux executable with the shared runtime. It is an end-to-end example of the language, not a BusyBox replacement: each applet implements a documented subset, rejects options it does not support, and is short enough to read. BusyBox is the inspiration and a behavioural reference only; no code is shared and no compatibility is claimed.

```sh
./uvbox --list
./uvbox echo hello world
./uvbox cat README.md | ./uvbox wc -c
./uvbox timeout 2 ./uvbox sleep 10; echo $?     # 124
ln -s uvbox cat && ./cat README.md
```

## Building it

```sh
npm run build:runtimes                     # once: dist/runtimes/uvstack-vm-<target> (needs Zig)
node examples/uvbox/build.mjs --runtime dist/runtimes/uvstack-vm-x86_64-linux-musl --links
examples/uvbox/out/uvbox --list
```

[build.mjs](build.mjs) compiles the applets listed in [manifest.json](manifest.json) and packs them with the runtime; `--links` adds a symlink per applet. Every applet also runs unpacked: `uvstack run examples/uvbox/applets/cat.uvs README.md`.

## Try it in a container

[sandbox/](https://github.com/creationix/uv-stack/tree/main/examples/uvbox/sandbox) is a BusyBox image with UVBox's applets first on PATH and a login message listing what to try:

```sh
node examples/uvbox/build.mjs --runtime dist/runtimes/uvstack-vm-x86_64-linux-musl -o examples/uvbox/sandbox/uvbox
docker build -t uvbox-sandbox examples/uvbox/sandbox
docker run --rm -it uvbox-sandbox
```

In BusyBox's shell `echo`, `true`, `false` and `pwd` are builtins, so `uvbox echo` runs UVBox's; `type cat` shows which one a name runs.

## Your own toolbox

Packing needs only a prebuilt runtime and `uvstack`: no Zig, C compiler or linker. Write a program:

```uvs
task main() -> Unit {
  print("Hello from my own toolbox!")
}
```

and pack it with any applets you want:

```sh
uvstack pack --runtime uvstack-vm-x86_64-linux-musl \
  --applet cat=examples/uvbox/applets/cat.uvs --applet hello=hello.uvs -o mybox
./mybox --list            # cat hello
./mybox hello
ln -s mybox hello && ./hello
```

Or do it in a browser: [builder.html](builder.html) loads a runtime you choose, compiles your applet in the page, packs it with the bundled applets you tick and downloads the result. It runs `uvstack` itself, on a VM built for WebAssembly, and produces the same bytes as the command line. See [Packaging](../../docs/Packaging.md) for the archive format, dispatch rules and API.

## Applets

Statuses: 0 success, 1 an operation failed, 2 usage error, unless noted. A write to a closed pipe ends an applet quietly with 141, as the default SIGPIPE would. SIGINT or SIGTERM stops any applet with 128 + the signal number after its cleanup runs.

| Applet | Supported | Notes |
|---|---|---|
| `true`, `false` | no arguments | status 0 and 1 |
| `echo [-n] [WORD...]` | `-n` as the first argument | words joined by one space; no escape processing |
| `pwd` | no options | |
| `basename PATH [SUFFIX]` | | lexical; `/` stays `/` |
| `dirname PATH` | | lexical; `.` when there is no directory |
| `sleep SECONDS` | a whole, nonnegative number | no suffixes or fractions |
| `cat [FILE...]` | `-` or no files for standard input | binary-safe; a missing file is reported and skipped (status 1) |
| `tee [-a] [FILE...]` | `-a` to append | a file that fails is dropped (status 1); one chunk in flight to all outputs |
| `wc [-l] [-w] [-c] [FILE]` | newlines, words and bytes; options may be joined | all three without an option; a word ends at ASCII whitespace; no character counts |
| `head [-c N \| -n N] [FILE]` | default `-n 10`; N may be 0 | stops reading as soon as N is reached |
| `tail [-n N] [-f [-s SECONDS]] [FILE]` | default `-n 10`, `-s 1` | `-f` needs a file and polls; on truncation it says so and rereads the file by name from the start |
| `timeout [-s SIG] [-k SECONDS] SECONDS CMD [ARG...]` | integer seconds; 0 disables | the child's own status; 124 at the deadline (137 if it had to be killed); 128+N if the child died of signal N; 125 usage; 126 cannot run; 127 not found. SIGINT/SIGTERM are passed to the child. Only the direct child is managed, not its descendants |
| `nc HOST PORT`, `nc -l PORT` | host names or numeric addresses; listen on all IPv4 addresses for one connection | input EOF half-closes the connection; when the peer closes its side, nc exits. Bounded: one chunk in flight per direction. Some servers (example.com's, for one) drop a client that half-closes before they answer: keep input open, as in `(printf …; sleep 2) \| nc …` |
| `watch [-n SECONDS] CMD [ARG...]` | default 2 s | runs never overlap; the interval counts from each exit; CMD runs without a shell; stopped, it sends the current run SIGTERM |

Not implemented, and rejected rather than ignored: `wc -m`, `tail -c`/`-F`, `head` with several files, `nc -u`/`-z`/`-k`, `timeout` duration suffixes, `watch -d`/`-t`. `echo` prints `-e` and backslashes as they are, as POSIX `echo` does. Process-group management in `timeout` is out of scope.

## What the applets needed from the runtime

Each of these is a general catalog operation, usable by any program, not code for one applet:

| Capability | Used by |
|---|---|
| `exit(status)` and `fn … -> Never` (a call that cannot return) | everything with an error path |
| `io.stdin/stdout/stderr`: stream handles over terminals, pipes, sockets or regular files | cat, tee, wc, head, nc |
| `file.reader()`, `file.writer()`: a File as a stream | cat, tee, wc, head |
| `String.join`, `Int.parse`, `bytes.slice/find/rfind/count`, `list.slice`, `eprint`, `program_name` | argument parsing, path applets, line counting |
| `process.cwd` | pwd |
| `process.spawn_inherit`, `process.signal_number` | timeout, watch |
| `signal.watch` | timeout |
| `dns.resolve` | nc |
| `fs.stat` | tail -f |

In 0.4 the compiler also gained one rule: `defer` inside a loop is an error, because deferred calls ran when the routine returned, and `cat` and `watch` were holding every file and timer open until then. Since then `defer` belongs to its block: `cat`, `tail -f` and `watch` close each file, timer and child as the loop pass that opened it ends.

## Measurements

Static, stripped ReleaseSafe builds of the runtime with all fifteen applets:

| | x86_64 | aarch64 |
|---|---|---|
| Runtime alone | 1,157,376 bytes | 1,002,432 bytes |
| Toolbox | 1,171,855 bytes | 1,016,912 bytes |

The applets themselves are small: `true` 38 bytes, `echo` 416, `cat` 877, `nc` 1,412, `timeout` 1,571, `wc` 1,704 and `tail` 2,115. BusyBox 1.37, static for x86_64 and with about 400 applets, is 2,190,672 bytes.

[`bench/uvbox/run.sh`](https://github.com/creationix/uv-stack/blob/main/bench/uvbox/run.sh) times UVBox, with machine code and without, against BusyBox and Ubuntu's own tools. The input is 64 MB of text, and each figure is the median time and the peak memory, with UVStack 0.7:

| | UVBox | UVBox, interpreted | BusyBox | System |
|---|---|---|---|---|
| `true`: start and exit | 1.9 ms, 1.4 MB | 1.9 ms, 1.4 MB | 0.5 ms, 1.3 MB | 0.7 ms, 1.5 MB |
| `echo hello` | 4.1 ms, 1.5 MB | 4.6 ms, 1.4 MB | 0.4 ms, 1.3 MB | 3.3 ms, 7.6 MB |
| `cat` a file | 23 ms, 6.6 MB | 26 ms, 6.6 MB | 6 ms, 1.3 MB | 7 ms, 7.6 MB |
| `wc -c` | 15 ms, 6.6 MB | 17 ms, 6.6 MB | 380 ms, 1.3 MB | 8 ms, 7.7 MB |
| `wc -l` | 24 ms, 6.6 MB | 22 ms, 6.6 MB | 292 ms, 1.3 MB | 16 ms, 7.8 MB |
| `wc -w` | 367 ms, 6.6 MB | 1,063 ms, 6.6 MB | 266 ms, 1.3 MB | 462 ms, 7.7 MB |
| `tail -n 10` | 27 ms, 7.5 MB | 32 ms, 7.4 MB | 4 ms, 1.3 MB | 6 ms, 8.1 MB |
| `head -n 100000` | 14 ms, 3.6 MB | 11 ms, 3.6 MB | 44 ms, 1.3 MB | 9 ms, 7.9 MB |

The machine, a Ryzen AI 9 HX 370, was busy with other work, so read small differences as none: in shuffled pairs, `cat` and `wc -c` took the same processor time with machine code as without. `wc -w` is the applet that looks at each byte in UVStack code, and there machine code is three times as fast. BusyBox and the system's `cat` are ahead because their bytes never leave the kernel, and both `tail`s because they skip to the end of the file, for which UVStack has no operation.

A file is read and written in place when that is all the program waits for, as it is in `cat`, `wc`, `head` and `tail`. Handing each 64 KB to a worker thread and back used to be most of the time that `cat` took, and a new block of memory for each was most of the rest.

Peak memory does not grow with the input: `cat` stays at 12 MB for 256 MB and for 8 GB, because every applet keeps at most one chunk in flight per direction. Most of that is spent chunks waiting for the collector. The test suite runs every applet packed and unpacked and compares their bytes and statuses, with machine code and without, and under the collector's stress modes.
