# UVBox — a BusyBox-inspired toolbox in UVStack

**Status:** proposed example project; not yet implemented.

UVBox is a collection of small Unix utilities written in UVStack, distributed as a single native executable with a shared UVSB interpreter. It is a substantial end-to-end example of UVStack rather than an attempt to reimplement all of BusyBox. The point is to discover what a small, typed, event-driven language actually needs by writing useful programs in it.

## What success looks like

On Linux, a user can download one static executable, copy it to a machine of the matching architecture, and run commands without Node.js, Zig, libuv packages, an installed UVStack interpreter, or a separate bytecode file.

```sh
./uvbox --list
./uvbox echo hello world
./uvbox cat README.md | ./uvbox wc -c
./uvbox sleep 1
./uvbox timeout 2 sleep 10
ln -s uvbox cat
./cat README.md
```

The commands above describe the intended interface, not currently implemented behavior. Each applet should also run independently with the ordinary UVStack toolchain, e.g. `uvstack run examples/uvbox/applets/cat.uvs README.md`.

## First-class goal: build your own toolbox

UVBox is not just a fixed collection of applets. It must also demonstrate that **any user can create a custom static executable by writing UVStack source, choosing existing applets, and packaging them with a prebuilt runtime — without installing Zig, a C compiler, libuv headers, or any native linker.** The bundled applets are ordinary guest programs, not privileged or hard-coded commands.

A developer might make a tiny personal toolbox with only the commands they need, add an application-specific utility, or distribute one standalone program. Building this custom toolbox must use the same public toolchain as building the reference UVBox distribution.

For example, a user creates a file named hello.uvs:

```rust
task main() -> Unit {
  print("Hello from my own toolbox!")
}
```

Then, with the prebuilt runtime and the source compiler/packager available (proposed syntax):

```sh
uvstack pack --runtime uvstack-vm-x86_64-linux-musl \
  --applet cat=examples/uvbox/applets/cat.uvs \
  --applet hello=hello.uvs \
  -o mybox

./mybox --list
./mybox hello
./mybox cat hello.uvs
ln -s mybox hello
./hello
```

No changes to the native runtime or its dispatcher should be necessary to add, rename, remove, or replace an applet using the existing host ABI. Support user-authored manifests (or equivalent CLI inputs) so selection and composition are reproducible. Adding an entirely new native capability may still require a new runtime build; do not imply arbitrary native extension support without recompilation.

### Distribution and browser-based construction

Publish or produce reproducible, stripped, **unpacked** runtime artifacts for each supported Linux target, along with a small compatibility manifest (target, UVSB version, archive format version, host catalog version or fingerprint, and content digest). The packager should reject known incompatible combinations and the target runtime must always verify and link the selected module before execution.

Keep compilation and archive construction independent of Node's filesystem, subprocess APIs, and native toolchain. Export a platform-neutral JavaScript API accepting source text or module bytes, applet names, runtime bytes, and packaging options, returning executable bytes as a Uint8Array. The CLI should be a thin I/O and validation wrapper around it. A browser should be able to use the same implementation, not a second packager.

An eventual browser experience is especially compelling: select a Linux architecture, pick bundled applets, edit or add your own UVStack source, and download a single executable, all without a backend compile service. Include a minimal browser-only proof of concept as a deliverable once the CLI works (an ordinary static HTML page is sufficient; no elaborate website or editor required). It should load a matching prebuilt runtime, compile at least one custom applet locally, package it alongside a selected bundled applet, and let the user save the result. Linux execution permission can be set after download with chmod +x. Browser compilation need not execute the Linux program.

The existing JavaScript compiler is already largely platform-neutral, but check the complete browser import graph for Node-specific dependencies. For example, the 0.3 compiler uses Buffer for a byte-literal pattern key in compile.js. Replace such small dependencies with portable equivalents, without introducing a large polyfill bundle.

The native verifier currently runs in the executable, not in browser JavaScript. Keep CLI-side native verification where it is available; the portable packager must enforce archive/format compatibility and compile-time diagnostics, but must not claim to perform full native verification unless it actually does. Browser-produced modules remain subject to mandatory native verification/linking on launch. A portable/Wasm verifier can be considered later if immediate verification in the browser proves valuable.

The reference toolbox and user-created toolboxes should share one archive format and one runtime. Do not introduce per-applet native registration, native code generation, or a server-side build dependency as a shortcut.

## Scope and principles

- Write applet behavior in UVStack source. Zig supplies small, reusable host operations, bytecode loading, and dispatch; it must not secretly implement each command. Do not shell out to the system's equivalent utility to implement an applet. Process-oriented applets may naturally launch user-supplied commands.
- Select applets that are trivial to implement **or** demonstrate typed waits, concurrency, process lifecycle, cancellation, backpressure, or byte-oriented processing particularly well.
- Implement documented useful subsets of familiar BusyBox commands. This is not a drop-in replacement for a full POSIX userspace. Reject unsupported options rather than silently pretending to support them.
- Prefer general-purpose primitives to applet-specific host imports. Add the minimum language and VM features necessary for clean guest implementations, with specification, catalog, compiler, verifier, and tests kept in sync.
- Keep programs readable. A small applet should be a compelling example someone can understand without reading VM internals.
- Write original implementations. BusyBox is inspiration and a behavioral reference, not a source-code dependency. Keep attribution and licensing clear; do not claim compatibility or affiliation.
- Start with Linux; keep the unpackaged source programs portable where the underlying host facilities permit it. No shell interpreter, package manager, privileged system administration, init system, or comprehensive GNU option compatibility in this project.

## Architecture

```mermaid
flowchart TD
    A["Applet sources (.uvs)"] --> B["UVStack compiler"]
    B --> C["Independently verified UVSB modules"]
    D["Static Zig + libuv + musl runtime"] --> E["Packager"]
    C --> E
    E --> F["uvbox — single executable"]
    F --> G["Select applet by argv[0] or subcommand"]
    G --> H["Load, verify and link selected module"]
    H --> I["Execute applet on libuv event loop"]
```

Every applet is an ordinary module with its own entry task. A packed program runs one selected module in one VM instance; no cross-module calls or persistent daemon are required. A pipeline launches separate OS processes as usual.

### Executable packaging

Add a reusable toolchain feature (not a UVBox-specific packer), with a CLI along these lines:

```sh
uvstack pack --runtime path/to/uvstack-vm-static --applet cat=cat.uvs --applet echo=echo.uvs -o uvbox
uvstack pack --runtime path/to/uvstack-vm-static relay.uvs -o relay
```

These command spellings are proposals. Accept source or already-built UVSB modules, validate each module before packaging, and use a prebuilt runtime so packing itself needs no native compiler. Support the single-module case as well as multicall archives. The JavaScript compiler and packager should remain usable without pulling in native build tools.

A simple Linux design is an ELF overlay:

```text
+-----------------------------------+
| Fully static native VM executable |
+-----------------------------------+
| UVSB module 1                     |
| UVSB module 2                     |
| ...                               |
+-----------------------------------+
| Archive manifest: names, offsets, |
| lengths, entry mode, version      |
+-----------------------------------+
| Fixed-size footer: magic, version,|
| manifest offset/length            |
+-----------------------------------+
```

Keep the archive deterministic, versioned independently of UVSB, bounded, and straightforward to parse. Define byte order, integer widths, the name encoding and permitted names, and whether offsets are absolute or relative. Reject invalid bounds, overlapping ranges, duplicate names, unsupported versions, and truncated archives cleanly. Avoid allocating or reading the entire native ELF just to load one module. Verify the selected module at runtime even though the packager also checks it. Do not execute invalid modules or treat a recognized malformed archive as a normal unpacked VM.

The runtime can open the actual executing file via Linux's /proc/self/exe rather than trusting argv[0] or resolving a symlink manually. Document that this overlay approach requires access to procfs, and consider an alternative only if deployment without procfs becomes a real requirement. The ELF loader itself need not understand the overlay. Strip the runtime **before** packing. Do not rely on packing surviving subsequent binary-rewriting tools.

Build a static Linux runtime using Zig's target support and musl, initially x86_64-linux-musl; add aarch64-linux-musl if practical. The existing build already compiles libuv from source, but does not yet establish a fully static executable. Keep ReleaseSafe as the default unless measurements justify a different choice. Confirm there is no ELF interpreter or dynamically required shared library. Report stripped size for the empty runtime, each module, and the complete archive; aim for under 1 MiB for the initial toolbox, but treat that as a goal, not a correctness requirement.

### Dispatch and argument contract

- In multicall mode, `uvbox APPLET [ARGS...]` and a symlink/hardlink named APPLET select the same module. Match the basename of argv[0] against known applet names; otherwise recognize the explicit subcommand. The archive's dispatcher owns `--list` and its own help.
- In single-module mode, all arguments are guest arguments, even those beginning with a dash. No dispatcher flags should swallow applet arguments.
- The applet sees its arguments without the runtime path or dispatcher subcommand. If an applet needs its invocation name, provide that through a separate API.
- Preserve the unpacked VM's current run/check/codec modes when no archive is present.
- Normal completion defaults to status 0; support an explicit guest-selected status and distinguish usage errors, operation failures, and VM failures. A guest exit must unwind and release resources, not call C exit directly.
- Invalid command names yield a useful diagnostic on stderr and nonzero status. Treat applet names as identifiers, not paths.

## Applet roadmap

### Milestone A — small, complete everyday commands

These are the baseline, not an exhaustive utility list.

| Applet | Required behavior | What it exercises |
|---|---|---|
| true, false | Exit 0 or 1; no output | Guest exit status |
| echo | Join positional arguments with spaces, newline; support -n, document no escape processing | Argument handling and byte output |
| pwd | Print the current working directory | Small host API |
| basename, dirname | Basic single-path lexical behavior, including root and trailing separators | Strings and simple control flow |
| sleep | One nonnegative integer number of seconds; clean signal handling | Timers and waits |
| cat | Multiple paths in order, no paths means stdin, "-" means stdin, binary-safe | Existing file-copy example, stdio, EOF |
| tee | Copy stdin to stdout and named files, optional -a, bounded streaming | Concurrent or sequential fan-out, backpressure |
| wc | -c only initially, bytes from stdin or a single file | Incremental processing, checked counters |
| head | -c N, stdin or one file, zero bytes allowed | Bounded reads and byte slicing |

The existing [cat example](../cat.uvs) is a useful starting point. Keep it working or share its implementation without introducing unnecessary module-system work.

### Milestone B — applets that demonstrate the runtime

| Applet | Required useful subset | Why it belongs |
|---|---|---|
| timeout | Run a user-supplied command with an integer-second deadline; preserve normal child status; signal and reap on timeout; return 124 for a timeout | Select between timer and child exit; cancellation and cleanup |
| nc | TCP client with stdin/stdout, a numeric address and port initially; add hostname resolution when available | Two independent directions, read credit, half-close, concurrent tasks |
| tail | Follow a regular file by descriptor with -f; a documented starting position and behavior on truncation | File growth, timers or fs events, incremental reads |
| watch | Run a user-supplied executable at intervals, print clearly separated output; no shell expansion or fullscreen TTY requirement initially | Child lifecycle, timers, Ctrl-C, nonoverlapping runs |

Implement timeout and nc first among these. They offer more interesting demos than dozens of trivial string commands. For timeout, start with a direct child and document that managing an entire descendant process group is outside the initial scope; do not claim equivalent behavior to GNU timeout. If the initial termination signal is ignored, support a documented bounded grace period followed by a forced termination and reap, or explicitly expose an equivalent kill-after option. Map signaled exit statuses consistently, e.g. 128 plus signal number where supported.

For nc, stdin EOF should half-close the TCP write direction and allow the peer's remaining output to drain. On peer EOF or a fatal error, ensure the other direction is brought to a well-defined terminal state without leaking a parked task. Keep outstanding data bounded rather than buffering whole streams.

For tail, polling with an explicit interval is a perfectly acceptable first implementation; adopt filesystem notifications later if they simplify the example. For watch, avoid spawning a new child while the previous invocation is still running. Do not leave children running after a normal supervisor shutdown.

### Optional extensions (only after the baseline works)

- `yes`, `seq`, and simple `env`: small additional examples of argument parsing, output backpressure, arithmetic, and environment access.
- `wc -l`, `head -n`, `tail -n`: when incremental delimiter handling is convenient.
- `cmp` or a literal-line filter: useful byte processing; don't build a regex engine just for this.
- `nc -l` or a separate small TCP relay demonstration: connection acceptance and stream forwarding. Prefer local integration tests.
- A small HTTP server or UDP-to-JSON gateway if the protocol tooling becomes useful enough. The existing [TCP echo](../tcp-echo.uvs) and [UDP pub/sub](../udp-pubsub.uvs) examples already offer a starting point. TLS, full HTTP clients, and a general socat clone are separate follow-on projects, not milestone requirements.

## Runtime work exposed by the applets

Read [the UVStack specification](../../docs/UVStack-0.3.md) and inspect the current host catalog before adding anything. UVStack 0.3 already has typed source-specific waits, TCP/UDP, timers, asynchronous basic file operations, subprocess pipes, args(), and fs.stdout(). Do not duplicate those operations.

| Capability | Needed for | Design intent |
|---|---|---|
| Guest-controlled exit status | true/false, errors, timeout | Unwind normally; avoid bypassing deferred cleanup |
| Stdin and stderr | cat, tee, wc, nc | Owned/borrowed descriptor semantics explicitly documented; binary-safe output distinct from line printing |
| Uniform stream adapters | cat, tee, nc | Correct handling of regular files, pipes and terminal descriptors; avoid blocking the libuv loop |
| String splitting/slicing and integer parsing | CLI flags, path applets, sleep | Checked, typed parsing; reject malformed and out-of-range arguments |
| Byte slice and delimiter search | head, wc, tail | Immutable byte primitives; avoid copying unnecessarily |
| Current directory | pwd | Report OS failure explicitly |
| File metadata/offset or follow support | tail | Prefer small reusable filesystem primitives, explicit truncation semantics |
| Process stdio inheritance | timeout, watch | Retain existing piped-process APIs; add configurable inheritance where necessary |
| Signal/shutdown handling | sleep, timeout, nc | Predictable guest cleanup and OS status mapping |
| DNS | nc with hostnames | Typed completion source, separate from numeric endpoint parsing |

For terminal I/O, note that using blocking filesystem operations on pipes via a thread pool is not the same as cancellable libuv stream I/O. Choose appropriate descriptor adapters and prove the shutdown behavior with tests. Keep stdout reserved for data and stderr for diagnostics. Define handling of broken pipes, short writes, and interrupted operations, and do not silently report success on failed writes.

Prefer the current language where possible. UVSB module composition and reusable source-library support may become useful for common argument parsing, but a few repeated lines in independent applets are acceptable initially. Don't introduce a large framework or redesign the type system for this example.

One correctness concern from the current runtime is the distinction between live native handles and guest-reachable owners. Long-lived utilities need predictable release; verify explicit closure, cancellation during I/O, and bounded retained references. Address any observed gaps in the runtime with targeted regression tests.

## Suggested repository layout

```text
examples/uvbox/
  README.md              # this project brief; evolve into user documentation
  applets/
    true.uvs
    false.uvs
    echo.uvs
    pwd.uvs
    ...
  manifest.json          # applet names and source paths
  build.mjs              # use the general packager and manifest
  uvbox.test.js          # end-to-end applet integration tests
```

Keep generic packer/archive implementation in the existing toolchain and runtime directories, not under examples. Wire tests into the existing test runner (currently test/*.test.js); don't leave tests unexecuted because they live in a nested example directory. Add generated executables to ignored build output, not version control.

## Verification and demonstrations

The project is done when the selected applets actually work, not when the archive can be produced.

- **Independent modules:** compile, verify, and run each applet both through the unpacked VM and the packed binary. Compare output bytes, stderr, and exit status.
- **Multicall:** exercise explicit subcommands, symlinks, hardlinks, arbitrary invocation directories, names containing spaces in paths, argument preservation, unknown applets, and --list. Also test a standalone single-module executable.
- **Custom toolbox:** using only a prebuilt runtime and the public JS toolchain, compile an original user applet, combine it with one existing applet, run both from the resulting binary, and verify that removed applets are absent. Test from an environment with no native toolchain. Repeat with the browser-only proof of concept, then execute the downloaded artifact on compatible Linux. The portable pack API should produce the same archive bytes for the same inputs in Node and a browser.
- **Packaging:** determinism, malformed/truncated archive rejection, module verification, architecture compatibility, and a minimal Linux environment with no installed toolchain or shared-library dependencies. Verify the packaged executable works when moved or renamed.
- **I/O:** empty input, NUL bytes, non-UTF-8 file contents, large streams (larger than pipe buffers), slow readers, downstream early close, missing files, and usage errors. Distinguish raw bytes from UTF-8 strings; document limitations for non-UTF-8 OS paths and arguments if the current String model cannot express them.
- **Concurrency:** run a local loopback server for nc with delayed responses and half-closes; cover slow consumers and both directions. Test timeout before and after the deadline, child exit near the deadline, normal failure status, ignored initial termination, and child reaping. Put outer deadlines on integration tests so regressions fail rather than hanging CI.
- **Resource behavior:** run both regular and GC-stress integration tests; show that streaming memory is bounded as input grows and that cancelled tasks and abandoned operations do not hold the process open.
- **Portability:** keep macOS tests for unpacked applets where feasible. Exercise the static packaging target in Linux CI.

Publish a short table of actual stripped runtime size, full toolbox size, representative module sizes, process startup time, and maximum RSS for a large streaming copy. Compare to the locally available BusyBox build if useful, noting options, architecture, and linkage. No need to win every benchmark; demonstrating useful programs with a small shared runtime is the goal.

## Implementation order

1. Establish fully static Linux runtime builds and a reusable single-module packer; test a tiny executable end to end.
2. Add multicall archive dispatch, manifest support, and the smallest applets (true, false, echo, sleep). Resolve exit-status and argument semantics at this stage.
3. Complete stdio and incremental I/O primitives, then implement cat, tee, wc -c, head -c, and the remaining simple path applets.
4. Implement timeout and nc as the signature examples; add tail and watch once their host APIs are ready. Document explicitly any options or applets deferred from the proposal.
5. Make the compiler and packager platform-neutral, provide reusable prebuilt runtime artifacts and custom manifest support, and demonstrate a custom toolbox built without Zig or C. Add the minimal browser-only builder and exercise the resulting binary on Linux.
6. Make the build reproducible, integrate CI, measure actual size/startup/memory, and turn this README into a concise getting-started guide plus applet reference.

The deliverable is **one useful, self-contained Linux binary, a small corpus of idiomatic UVStack programs, and a general-purpose, browser-capable way for anyone to build their own toolbox from a prebuilt runtime**. If a proposed applet starts requiring disproportionately complex runtime or compatibility work, narrow or defer it. The applets should drive UVStack toward a better event-driven runtime, not drive it toward a reimplementation of every Unix tool.
