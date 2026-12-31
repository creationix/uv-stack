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

[sandbox/](sandbox/) is a BusyBox image with UVBox's applets first on PATH and a login message listing what to try:

```sh
node examples/uvbox/build.mjs --runtime dist/runtimes/uvstack-vm-x86_64-linux-musl -o examples/uvbox/sandbox/uvbox
docker build -t uvbox-sandbox examples/uvbox/sandbox
docker run --rm -it uvbox-sandbox
```

In BusyBox's shell `echo`, `true`, `false` and `pwd` are builtins, so `uvbox echo` runs UVBox's; `type cat` shows which one a name runs.

## Your own toolbox

Packing needs only a prebuilt runtime and the JavaScript toolchain: no Zig, C compiler or linker. Write a program:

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

Or do it in a browser: [builder.html](builder.html) loads a runtime you choose, compiles your applet in the page, packs it with the bundled applets you tick and downloads the result. It uses the same `pack` function as the command line and produces the same bytes. See [Packaging](../../docs/Packaging.md) for the archive format, dispatch rules and API.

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
| `String.join`, `Int.parse`, `bytes.get/slice/find/rfind/count`, `list.slice`, `eprint`, `program_name` | argument parsing, path applets, line counting |
| `process.cwd` | pwd |
| `process.spawn_inherit`, `process.signal_number` | timeout, watch |
| `signal.watch` | timeout |
| `dns.resolve` | nc |
| `fs.stat` | tail -f |

In 0.4 the compiler also gained one rule: `defer` inside a loop is an error, because deferred calls ran when the routine returned, and `cat` and `watch` were holding every file and timer open until then. Since then `defer` belongs to its block: `cat`, `tail -f` and `watch` close each file, timer and child as the loop pass that opened it ends.

## Measurements

x86_64 Linux (Ubuntu, Ryzen), runtime built ReleaseSafe and stripped, against the system BusyBox 1.37 (static, 2.2 MB, x86_64):

| | UVBox | BusyBox |
|---|---|---|
| Runtime, empty | 971,136 bytes (aarch64: 820,672) | |
| 15-applet toolbox | 985,545 bytes (aarch64: 835,082) | 2,190,672 bytes (≈400 applets) |
| Applet modules | `true` 36 B, `echo` 471 B, `cat` 883 B, `wc` 1,113 B, `nc` 1,514 B, `timeout` 1,619 B, `tail` 2,118 B | |
| Start, run and exit (`true`) | 0.6 ms | 0.3 ms |
| `cat` 1 GiB file to /dev/null | 0.52 s, 5.7 MiB peak RSS | 0.02 s (sendfile), 1.3 MiB |
| `cat` 1 GiB through a pipe | 0.33 s, 5.8 MiB | 0.05 s, 1.3 MiB |
| `wc -c` 1 GiB | 0.47 s, 5.9 MiB | 5.6 s, 1.3 MiB |
| `nc` 1 GiB over loopback | client 6.0 MiB, server 6.3 MiB | |

Peak memory does not grow with the input (64 MiB and 1 GiB copies peak at the same 6 MiB): every applet keeps at most one chunk in flight per direction. The runtime at rest takes 1.3 MiB (`true`); most of the rest while streaming is spent chunks waiting for the collector, and with a collection at every allocation `cat` peaks at 1.5 MiB. The aarch64 runtime passes the same suite, and the sandbox image's examples, under qemu-user on x86_64; it has not yet been timed on arm64 hardware. The test suite runs every applet packed and unpacked and compares their bytes and statuses, and also runs under the collector's stress mode.
