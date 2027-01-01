---
description: Every version of the UVStack language, bytecode and VM. Breaking changes are marked.
---
# Changelog

Each version of the specification, the UVSB bytecode and the tools that implement them. **Breaking** marks a change that makes existing modules or source stop working: a VM rejects a module whose version it doesn't implement. The [blog](/blog/) explains the reasoning behind the bigger changes.

## 0.8 · 2027-01-01

`uvstack` is one executable, written in UVStack, and the tools in JavaScript are gone. **Modules are still UVSB 0.5:** those made for 0.7 run unless they use `fs.stat`. The language and the wire encodings are unchanged. `uvstack pack` needs a 0.8 runtime.

### The `uvstack` command

- **New:** `uvstack` is one executable of about 1.3 MB that needs neither Node nor anything else. All of it is written in UVStack, in `compiler/uvstack.uvs`: the compiler, the assembler and disassembler, the packer and the command line. `npm run build:runtimes` makes one for each target, beside the runtimes. `bin/uvstack.js` is now only a launcher for who has the package from npm.
- What it makes is the same, byte for byte, as what the JavaScript tools that it replaces made. A small program builds in about a seventh of the time the JavaScript compiler takes under Node. The compiled module, `compiler/uvstack.uvsb`, is in the repository, and `npm run build:compiler` has it make itself again.
- An error in a source names its file, as in `hello.uvs:2:7: unknown function prnt`, and has no `uvstack:` in front.
- `uvstack pack --with-vm` makes an executable that is the plain runtime too, when it is started as `uvstack-vm` or with `--vm`. `uvstack` itself is one, so a link to it by that name runs modules that start with `#!/usr/bin/env uvstack-vm`.
- `uvstack run` leaves SIGINT to the program. It used to pass it on, so that a program in a terminal got Ctrl-C twice and could end before its cleanup.
- The assembler names the right line when `.entry` or a type names a function that doesn't exist. It used to name the last line of the file. A module whose strings run past their section is reported as that, and no longer as one that is not UTF-8.
- The assembler takes time in proportion to its input. It copied the rest of the text for each line, and looked through every function for each name.

### The library and the browser

- **New:** the VM can be built for WebAssembly, in 265 KB, to run programs that turn files into files. With it the [toolbox builder](/examples/uvbox/builder.html) compiles and packs in the page with `uvstack` itself. It has files in memory and no other host operation: it is a way to run the compiler, and not a second host. See [Packaging](/docs/Packaging.md).
- **Breaking:** the compiler, assembler, disassembler and packer in JavaScript are gone. The npm package still has `compile`, `assemble`, `disassemble` and `pack`, which now run `uvstack` through WebAssembly. `compile` and `assemble` return a module's bytes, `disassemble` takes them, and `pack` is no longer a promise. `encodeModule`, `decodeModule`, `unpack`, `runtimeInfo`, `catalogFingerprint`, `types` and `std` have no replacement, and every error is a `UvstackError`.

### Host

- New operations, each a function of libuv: `fs.chmod`, `fs.unlink`, `fs.rmdir`, `fs.mkdtemp`, `os.tmpdir` and `process.exepath`. The catalog is a new one, so `uvstack pack` needs a runtime of this version.
- **Breaking:** `FileInfo` gains `mode`, the file's type and permissions. A module that uses `fs.stat` has to be built again from its source, which needs no change. Other modules made for 0.7 still run.
- `fs.open` traps if the path has a NUL in it. It used to open the file that the part before the NUL names.

## 0.7 · 2027-01-01

Recursive types, arrays, objects and counting loops in the language, machine code in the VM, and a UVStack compiler written in UVStack. **Modules are UVSB 0.5:** a 0.7 runtime rejects UVSB 0.4 modules, so rebuild them from source. The wire encodings are unchanged, so packets from 0.6 still decode.

### Language

- A record or an enum may contain itself, directly or through other types. This is a tree, where before every node had to live in a map and name its children by number:

  ```uvs
  enum Expr {
    Num(Int)
    Add(Expr, Expr)
    Sum(List<Expr>)
  }
  ```

  Values are still immutable and built from their parts, so they are trees, never cycles. Equality compares them however deep they go. A type that contains itself cannot be a map or set key, and one that could never be built, such as `record Node { next: Node }`, is an error.
- A type that contains itself may be `@wire`, in both encodings. This encodes and decodes like any other record:

  ```uvs
  @wire record Node { value: Int; next: Option<Node> }
  ```

  The codec's limit of 64 levels is what bounds such a value, here at 32 nodes, so a long sequence belongs in a `List`.
- `xs.append(x)` returns a new list with `x` at the end, leaving `xs` as it was. It copies the list.
- An `Int` can become a `Byte`, and a list of bytes can become `Bytes`. `Byte.from(n)` is an `Option<Byte>`, `None` outside 0 to 255, like a newtype's `from`. `n.low_byte()` keeps the low eight bits and never fails, for an encoder that means to drop the rest: `(-1).low_byte()` is 255. `Bytes.from_list(xs)` is the inverse of `b.to_list()`. Before, a program could read a byte as a number but not make one.

  ```uvs
  fn leb128(n: Int) -> Bytes {
    if n < 128 { return Bytes.from_list([n.low_byte()]) }
    Bytes.concat([Bytes.from_list([(n % 128 + 128).low_byte()]), leb128(n / 128)])
  }
  ```
- `Array<T>` is a sequence that changes: `push`, `pop`, `get`, `len`, `to_list` and `Array.from_list(xs)`. It is shared like a `Map`, so passing one passes the same array. Before, a program built a list in a `Map<Int, T>`:

  ```uvs
  fn squares(n: Int) -> List<Int> {
    let made = Array<Int>.new()
    for x in n { made.push(x * x) }
    made.to_list()
  }
  ```

  `for x in a` visits an array too. It reads the length once, so what the loop pushes is not visited.
- `xs[i]` reads an item of a `List`, an `Array` or `Bytes`, and stops the program with `IndexOutOfRange` when there is none. `get` still gives an `Option`. `a[i] = x` replaces an item of an `Array`. A `Map` has only `get`, since a missing key is ordinary.
- An `object` is like a record, but it is shared, and its `mut` fields change:

  ```uvs
  object Cursor {
    text: Bytes
    mut at: Int
  }

  fn next(from: Cursor) -> Int {
    from.at = from.at + 1
    from.text[from.at - 1].to_int()
  }
  ```

  Passing an object passes the same object, and `==` asks whether two are the same one. A record is still a value that never changes, and is still what goes in a message or a map's key: an object is neither. Before, state that several functions change had to live in a `Map` or an `Array`, which could only hold one type.
- **Breaking:** `Array` is now a built-in type name, and `object` is a keyword.
- An enum none of whose cases has a field costs no more than an `Int`. Its values are numbers, on the stack, in a record's field, in a list or as a map's key, where each used to be a reference to an object. So a set of names is best written as an enum, not as strings or as numbers with a comment:

  ```uvs
  enum Cond { Less; Greater; Equal }
  enum Step { Load(Int); Compare(Cond); Jump(Cond, Int); Stop }
  ```

  Nothing about how such an enum is written, encoded or compared has changed.
- A `match` tests each part of its subject once, however many arms ask about it. Each arm used to test the value again from the start, so the last of sixty arms cost sixty branches. `match (a, b)` no longer makes the pair, unless an arm names it whole. `x == None`, or a comparison with any case that has no fields, only looks at which case `x` holds.
- `for x in n` counts: `n` is an `Int`, and `x` goes from 0 to `n - 1`. It reads `n` once, and does nothing when `n` is zero or negative. It allocates nothing, and compiles to instructions every VM of this version has. A newtype's predicate can't count, because a predicate has to end.

  ```uvs
  let names = ["ann", "ben", "cat"]
  for i in names.len() {
    match names.get(i) { Some(name) => print("\(i + 1). \(name)"); None => {} }
  }
  ```
- `by` sets how far a `for` moves each time, and which way. `for x in 5 by -1` counts down: 4, 3, 2, 1, 0. `for x in 10 by 3` gives 0, 3, 6, 9. It works on lists too, so `for x in xs by -1` visits a list from its end. The step is a number written in place, and can't be 0.
- `s.contains(x)` asks whether a `Set` holds a value, and `m.len()` counts the keys of a `Map`. So `m.set(m.len(), x)` adds to a map that is used to build a list.
- `m.keys()` and `m.values()` on a `Map` return its keys and its values as lists, in the order the keys were first set. Before, a program could look a key up but not walk a map. A `Map<Int, T>` filled in order also builds a long list in time in proportion to its length, where `append` takes the square:

  ```uvs
  let parts = Map<Int, Bytes>.new()
  parts.set(0, b"UVSB")
  parts.set(1, b"\x00\x05")
  let module = Bytes.concat(parts.values())
  ```
- A line may end in the `>` that closes type arguments, as a record's `items: List<Item>` does. The next field used to be read as part of that line.
- A routine may take a newtype whose predicate is declared below it. The compiler used to stop with an internal error.

### Bytecode

- **Breaking:** UVSB 0.5. A VM of this version refuses older modules, so compile them again.
  - An enum none of whose cases has a field is a scalar: its value is the ordinal of its case, on the scalar stack.
  - `EQ` compares two scalars of one type. It takes the place of `EQ_INT`, `EQ_BOOL` and `EQ_BYTE`. `JEQ` and `JNE` do the same with a jump, in place of `JIEQ` and `JINE`, which took only Ints.
  - **New:** `IS T case` tells whether a value holds a case, and leaves no fields to drop.
  - **New:** `SELECT T other case:target ...` is a `SWITCH` for some of the cases. The others go to one place with nothing on the stack, so a `match` with a `_` arm needs no code to drop the fields of the cases it doesn't name. The UVStack compiler's module went from 108,439 bytes to 86,991 with these, and with its own instructions written as an enum.
  - **New:** the type tag `1D` is an object. `PUT` and `PUTR` change one of its fields; `RECORD`, `FIELD` and `FIELDR` make one and read it as they do a record.

### Examples

- `examples/calc.uvs`: a calculator, with an expression tree that contains itself, an `Array` of tokens, and a parser that is an `object`.
- `examples/broker.uvs`: the publish/subscribe protocol over TCP, with one task per connection, length-prefixed frames, and subscriptions shared between tasks. [`bench/broker`](/bench/broker/README.md) measures it against the same broker in Go and Node, at 10,000 and 100,000 connections: memory per idle connection, fanout time, and connection churn, each connection waiting for its pong before it is reset, with the time of each cycle.

- UVBox's applets are written in today's language: arguments are read through an `object`, a list or bytes are indexed, and a scan from the end is a `for` that counts down. `wc` also counts words, joins its options as in `wc -lw`, and gives all three counts when it is given none. [`bench/uvbox`](https://github.com/creationix/uv-stack/blob/main/bench/uvbox/run.sh) times the applets, with machine code and without, against BusyBox and the system's own tools. Going through 64 MB a byte at a time, `wc -w` takes 0.38 seconds with machine code and 1.15 without.

### Runtime

- **New:** a module can be a command by itself. `uvstack build --exec hello.uvs` writes `hello`, an executable file that starts with `#!/usr/bin/env uvstack-vm`, and the VM and `uvstack` skip such a line. On Linux the kernel can also be told to run every module with the VM. [Modules as commands](/docs/Packaging.md#modules-as-commands) shows both.
- **New:** the VM makes machine code. On x86-64 and ARM64, under Linux and macOS, a function's register code becomes machine code the first time the function is called. There is no warming up, no guess that can turn out wrong, and no second compiler: what the verifier proved about a value's type is what the machine code relies on. An instruction it has no code for, an `Int` that overflows and an index out of range go back to the interpreter, which does that instruction as it always did. A function that finds the end of a word runs five to six times as fast as in the interpreter, and building and adding up small trees four times. The UVStack compiler compiles itself in about 0.7 of the time. `UVSTACK_JIT=0` leaves everything to the interpreter, and so does a system that forbids a program to make code.
- A read or write of a file happens in place when it is all that the program waits for. It used to go to a worker thread every time, and handing it over and waking up again took many times as long as the read itself. In runs taken in turn, `cat` of a 64 MB file went from about 190 ms to 50. With a timer, a socket, a child, a signal watch, another operation or another task to run, it still goes to a thread, so nothing else waits for a disk. So does anything that might block for good, such as a named pipe, and more than 1 MB at once. No program has to change.
- A program that streams takes about half the time: `cat` of a 64 MB file went from about 45 ms to 20, and its peak memory from 14 MB to 7. However much it copies, it stays at 12 MB. What came through an old source, such as a stream's, was kept until the next major collection, however soon the program was done with it. Now a minor one looks at what is still in the source's queue. The 64 KB blocks that chunks were in are used again, instead of each chunk taking a new one from the system, which had to clear it a page at a time, and a file is read straight into them. Chunks make a collection due at 1 MB. Blocks that aren't needed go back to the system, all of them once the program is idle.
- A second Ctrl-C ends a program at once even when a worker thread is stuck, as in a read of a named pipe that nobody writes to. It used to wait for the thread.
- A program's first collection waits for 16 MB, then the next ones for what the program keeps, as before. The first collection used to come at 4 MB, look only at what was new, and be followed at once by a whole one. What a turn allocates makes it mark more, and that is now at most 49,152 objects, so that no turn has to mark everything at once.
- The VM runs register code. It turns each function's stack code into it the first time the function is called: values stay in registers instead of moving through a stack, a comparison and its jump are one instruction, and so are the end of a counting loop and a lookup whose `Option` is taken apart at once, which no longer makes the `Option`. Small functions run in place of the calls to them. A module is still stack code, and is still verified as that. The UVStack compiler, compiling itself, runs in 50 million instructions, and [an article](/blog/compiler.md) shows how.
- Most collections look only at what was allocated since the last one, and what was changed since. Small objects live in pages by size, with their marks at the head of the page, and maps keep their entries in memory that the collector owns. `UVSTACK_GC_STRESS=2` tests the collector as mode 1 does, but keeps small objects in those pages, and overwrites what it frees there.
- An idle connection costs less: 3.5 KB of memory in the broker benchmark, down from 4.4 KB, measured with 100,000 connections on Linux. A coroutine's stacks are reserved once, at the size the verifier computes from its call graph, unless it recurses, and never grow; a parked task keeps only what it can use. A small map or set grows to 1, 2, 4 and then 8 entries instead of 12 at once. An event queue is 40 bytes instead of 56 and gives its buffer back when it empties. A task holds its two event queues itself, and the trap records it rarely needs behind pointers.
- The collector no longer stops the program for a whole collection. In the broker benchmark it used to stop for 31 ms with 10,000 connections open. Now it marks and sweeps a slice at a time between scheduler turns, each slice at most about a millisecond, and stops only to trace again the tasks that ran while it marked: 36 µs with 100,000 connections open. New objects are marked as they are made, and a reference stored into a map, a set, a source's queue or a handle is marked if marking might have passed it by. Marking does more in each slice the faster the program allocates, and marks large maps and lists 64 entries at a time. Pinned objects have their own list, so finding them no longer walks the heap.
- `UVSTACK_GC_TRACE=1` prints how long each collection took, in how many slices, and its longest slice and pause, to standard error. Under `UVSTACK_GC_STRESS=1` a collection marks one object per turn and checks, between turns and when marking ends, that nothing marking has traced refers to anything it has not marked.
- The verifier follows a chain of types or of functions on a list of its own, not on the native stack. A module can build each type from the next, or have each function call the next, as many times as it has bytes: 300,000 such types, or 200,000 such functions, used to crash the VM while it checked the module.
- Verifying a module's types takes time in proportion to their number. Finding a type declared twice compared each type with every other, 19 seconds for 300,000 types, and asking each `@wire` type whether everything it holds has a wire schema walked the same types again for each, 83 seconds for 60,000 records that each hold the next. Both now take under a second.
- A list literal with 20,000 items took 1.6 GB to verify, and now takes 10 MB. The verifier kept a copy of the operand stack for every instruction, and a literal pushes each item before it makes the list. Stacks that hold the same types are now one stack, shared.
- Four more checks take time in proportion to the module, where they took the square of it: finding the same import twice (178 seconds for 100,000 imports), finding the same case or tag twice in an enum (35 seconds for 200,000 cases), asking whether each local of a pure function can hold a reference (141 seconds for 60,000 locals), and working out which locals are still read in a body laid out backwards (11 seconds for 40,000 blocks). Each now takes under a quarter of a second.
- A loop that allocates without waiting is collected while it runs. The collector takes its step between turns, and a turn ran up to 2,560,000 instructions however much they allocated, so a loop that grew a list by 20,000 appends used 1.6 GB and saw no collection at all. A turn now ends once it has allocated a quarter of what makes a collection due, and the same loop uses 8 MB. Collecting sooner costs time where a loop made garbage faster than it was collected: `bench/alloc.uvs` takes 0.67 seconds where it took 0.43, in 16 MB where it used 52 MB. The broker benchmark is unchanged: none of its turns allocates that much.
- A `Map<Int, T>` whose keys are 0, 1, 2 and so on, which is how a program builds a long list, is stored as a plain list of its values. It takes 8 bytes a value, and some room to grow, where an entry took about 100. Setting a key out of order, or removing one that is not the last, turns it into an ordinary map, and nothing else about it changes.
- What a map or set takes as it grows makes a collection due. The collector used to count only the map itself, so a program that filled large maps and dropped them was hardly collected. It also took everything allocated during a collection for memory in use, which put the next one off further each time. It now leaves that out, and waits until a program has allocated three times what it keeps, at least 4 MB and at most 32 MB more than it keeps. The UVStack compiler in UVStack compiles itself in 127 MB where it used 460 MB, and in 1.2 seconds where it took 1.4. The broker benchmark's memory per idle connection is about the same, and its peak while 10,000 connections churn is 47 MB where it was 39 MB.
- **Breaking:** the VM refuses a module whose functions have too many locals for its size. Tracking the locals of each instruction costs a function's length times the number of its locals: 40,000 locals in a 264 KB module took 809 MB. The limit is 33,554,432 units of work plus 32 for each byte of the module, where a unit is a set of up to 64 locals copied, compared or kept. A function with 10,000 locals still verifies, and the examples take under 2 units a byte.

### Compiler

- The JavaScript compiler compiles the UVStack compiler in 144 ms where it took 262, under Bun, and in 283 ms where it took 354, under Node. It finds which locals are live for whole blocks before single instructions, keeps them as bits, looks an import up by its key instead of searching the catalog, and reads a token without copying the rest of the source. Its output is unchanged.
- The compiler works out which locals each instruction may still read, as the verifier does for the collector, including a trap's path to its cleanup handler. A store nothing reads again is removed, such as a wait arm's binding of a field that is used once from the stack, and locals of the same type that are never live together share a slot. Over the examples and the UVBox applets, modules shrink from 17,120 to 16,806 bytes and 2,955 to 2,863 instructions, and the locals they declare from 330 to 209. A parked task's frames are smaller by as much: the echo task's goes from 7 slots to 3. Run times are unchanged within measurement noise. No change to the language or the bytecode.
- Checking whether a type has a wire schema, can be a map or set key, or can hold a reference takes time in proportion to the declarations. It used to double with each declaration that used another one twice, in the compiler and in the VM's verifier, so sixty such declarations never finished.
- A pair of the pair before it, such as `let b = (a, a)`, no longer doubles the cost of every pair after it. The compiler and the VM's verifier named a type by a string spelled out from its parts, twice as long each time: 24 such lines took 471 MB to compile and 197 MB to verify, and 26 stopped the compiler with an internal error. A type is now found by its parts, and sixty such lines verify in 3 MB. Modules compile to the same bytes as before. A message that names a type stops after 200 characters. In the JavaScript API a type from `types` has no `sig`: compare two with `===` and print one with `types.show`.
- **New:** a UVStack compiler written in UVStack, `compiler/uvstack.uvs`. It makes the same modules as the compiler in JavaScript, byte for byte, and gives the same errors. It compiles itself, and the copy that it makes does so again. `uvstack run compiler/uvstack.uvs build FILE OUT` compiles a source to a module, which the VM verifies when it loads it. `tokens`, `tree`, `types` and `code`, each with a FILE, print what the stages along the way make of it. The compiler in JavaScript is still the one that `uvstack` uses. Compiling itself, this one finishes a little ahead of that one under Bun and well ahead of it under Node, in about half the memory: [an article](/blog/compiler.md) races them.
- Code after a loop that ends in a plain `break`, such as `loop { step(); break }`, was left out, and the module failed to load. A function that is declared `-> Int` could end in such a loop without an error. Both are fixed.
- A `for` loop that ends in an `if` with a `continue`, such as `for x in xs { if x == 1 { continue } }`, made a module that the VM refused to load. A jump in it went one instruction too far.
- `udp.bind(host, port)` works where a local is called `endpoint`.
- A name that JavaScript objects inherit, such as `toString` or `constructor`, is a name like any other. A record called `toString` was refused as a built-in type.
- Checking a newtype's predicate visits each function it can reach once. It used to visit one along every path that leads to it: twenty steps with two paths each took 3.7 seconds.
- `uvstack` refuses a source file that is not UTF-8, as the specification asks. It used to compile it with replacement characters in place of the bytes it could not read.
- A syntax error says that it found a number, a string or a byte string. A string used to read as `"string"`, and a byte string as its bytes in decimal.
- An error about an unexpected character or an unknown escape shows the whole character. For an emoji it used to show half of a surrogate pair.

## 0.6 · 2026-12-09

Shorter JSON, and values a function is done with no longer outlive their last use. **The bytecode is unchanged:** modules are still UVSB 0.4, and 0.5 modules run as before. JSON packets from 0.5 do not decode: see Wire types.

### Wire types

- **Breaking:** JSON names an enum's case directly, as serde's externally tagged form does, in place of `{"case":…,"fields":[…]}`. A case without fields is its name as a string, `"None"`; one with one field is a one-member object holding that field, `{"Some":x}`; one with several holds an array of them, `{"Publish":["news","aGk="]}`. The binary encoding and the bytecode are unchanged. The 581 golden vectors were migrated mechanically, keeping every expected result.

### Runtime

- The collector marks only the reference locals a body may still read. The verifier computes, for every instruction, which reference slots some path reads before writing (a trap's path to its cleanup handler included), and a frame contributes only those at its position; its operands are all still marked. A value held only by a local the body is done with, such as a handle passed on or a buffer already written, is collected while the function runs on, and a handle there is closed. Dead slots are cleared as they are skipped. No change to the language or the bytecode.

### Examples

- The UDP publish/subscribe example's `Command` gains `Ping = 4`, answered by `Reply.Pong = 2`: cases without fields, which the home page playground now shows as the bare string `"Ping"`. Tag 4 was the spec's unknown-tag vector; that is now tag 5.

## 0.5 · 2026-12-08

Cleanup belongs to blocks, and handles can no longer leak for the life of a run. [Handle lifetimes](/docs/handle-lifetimes.md) explains the handle changes. **Modules are UVSB 0.4:** a 0.5 runtime rejects UVSB 0.3 modules, so rebuild them from source.

### Language and compiler

- **Breaking:** `defer` belongs to its block. Its call runs when control leaves the block it is written in (its end, `break`, `continue`, `return`, a trap or cancellation), in reverse order, before the enclosing blocks' calls. A `defer` inside an `if`, a `match` arm, a `wait` arm or a plain block used to wait for the routine to return; it now runs at the end of that block. A `defer` in a loop is allowed again and runs at the end of each iteration. Arguments are still evaluated where the `defer` stands.
- **Breaking:** a `let` that owns a handle (a timer, socket, listener, file, child, pipe or signal watch) must close it in its block, usually with `defer name.close()` right after it, unless it hands the handle on: passes it to a routine, returns it, stores it or aliases it. Views of other handles (`io.stdin()`, `io.stdout()`, `io.stderr()`, `file.reader()`, `file.writer()`), `let mut` and `_` bindings are not checked. The examples and UVBox already pass; programs in eight tests that left a timer, child or pipe open did not.
- The compiler emits deferred calls inline at each exit from a block, plus one landing pad per block for traps and cancellation. Modules grow by about 4%; the UVBox applets and examples went from 16,340 to 16,956 bytes.

### Bytecode

- **Breaking:** UVSB 0.4. `DEFER_FN` and `DEFER_IMPORT` are gone. A function body ends with its cleanup ranges (instructions, and the landing pad a trap among them continues at) and its masked ranges (where cancellation waits). `RESUME` ends a landing pad. The verifier checks landing pads like branch targets and rejects returns, waits, spawns, cancellation and task calls in cleanup code.

### Runtime

- No run-time stack of deferred calls: a trap or cancellation looks up the frame's position in its cleanup ranges, and the collector needs no extra roots for captured arguments, which are ordinary locals.
- A deferred function that runs long is no longer exempt from preemption, but cancellation still waits for it to finish, and is delivered at the task's next wait.
- A handle the program can no longer reach is closed by the collector, as `close()` would close it: a socket, file, timer, listener, child or signal watch dropped on an error path no longer stays open until the run ends. A request or read on the handle that is in flight or still reachable keeps it open. Every 64 new handles, or as many as are open if more, trigger a collection, so dropped descriptors are reclaimed before they run out. Once every task has been parked for a quiet second, the VM collects too, so a run kept alive only by a dropped repeating timer stalls instead of hanging. See [handle lifetimes](/docs/handle-lifetimes.md).

## 0.4 · 2026-12-08

[UVBox: a case study in small commands](/blog/uvbox.md) explains why. The bytecode is unchanged: modules are still UVSB 0.3, and 0.3 modules run as before.

### Language and compiler

- **Breaking:** `defer` inside a loop is a compile error. Deferred calls run when the routine returns, so one registered per iteration piled up; move the loop body into its own `fn` or `task`.
- `fn name(…) -> Never` declares a routine that cannot complete; a call to it, like `exit(status)`, is an unconditional transfer and can stand in any branch.
- `Type.op(…)` reaches any core operation of a built-in type, such as `String.join(parts, " ")` and `Int.parse(text)`.
- The compiler and packer use no Node APIs (`Buffer` is gone), so the whole toolchain runs in a browser.

### Runtime and host catalog

- **Breaking:** exit statuses. A runtime fault (a trap at the root, an unobserved failure, a stall) is 70, not 1; an invalid or unverifiable module is 126; a run stopped by SIGINT or SIGTERM is 128 + the signal number, not 0. A second signal ends the process at once, and a signal ignored at startup stays ignored.
- One host catalog, [native/src/catalog.txt](native/src/catalog.txt), read by the VM and (as a generated copy) by the compiler, in place of two hand-kept lists. Its SHA-256 identifies the catalog a runtime implements.
- New operations: `exit`, `eprint`, `program_name`, `String.join`, `Int.parse`, `bytes.get/slice/find/rfind/count`, `list.slice`, `io.stdin/stdout/stderr`, `file.reader/writer`, `fs.stat`, `process.cwd`, `process.spawn_inherit`, `process.signal_number`, `signal.watch` and `dns.resolve`. See [Programs as commands](docs/UVStack-0.8.md#programs-as-commands).

### Packaging

- `uvstack pack` and `unpack`, over a portable `pack()` API: a runtime with modules appended makes a standalone executable, either one program or a multicall toolbox dispatched by link name or subcommand. [Packaging](docs/Packaging.md) defines the archive format.
- Static, reproducible Linux runtimes for x86_64 and aarch64 (`npm run build:runtimes`, about 1 MB), each with a compatibility manifest, and `uvstack-vm --version`.
- [UVBox](examples/uvbox/README.md): 15 applets written in UVStack, packed into one 985 KB static executable, and a browser page that builds your own toolbox.

### Project

- The website, served from this repository by revision: an animated trace of a running program on the home page, a codec playground that passes all 50 golden vectors for `Command`, the examples, this changelog, and a [blog](/blog/).
- `test/site.test.js` compiles every complete program shown on the site and checks the playground's codec against the golden vectors.

## 0.3 · 2026-11-25

[Two stacks and an AWAIT](/blog/two-stacks.md) explains why.

### Bytecode

- **Breaking:** scalars (Unit, Bool, Byte, Int) and references live on separate operand stacks. Every instruction that moves a value of any type has two forms: `GET`/`GETR`, `SET`/`SETR`, `DROP`/`DROPR`, `DUP`/`DUPR`, `SWAP`/`SWAPR`, `FIELD`/`FIELDR`, `LIST_AT`/`LIST_ATR`, `RET`/`RETR`.
- **Breaking:** `WAIT_EVENT`, `AWAIT` and a `CALL` to a task require empty operand stacks, apart from their own arguments.
- `AWAIT import targets…`: submit an operation and branch on its event, in place of `UV`, a local and a wait table.
- Fused instructions: `TEE`, `TEER`, `IADDI`, `INC`, `RET_UNIT`, and the compare-and-branch forms `JILT JIGT JILE JIGE JIEQ JINE`. Each one is defined as the sequence it replaces.
- A record, tuple or enum case has at most 64 fields.

### Compiler

- Spills pending operands to locals around a wait inside a larger expression.
- Emits `AWAIT` for a request that is only waited on.
- A peephole pass: jump threading, removal of values pushed only to be dropped, inverted branches over a `JMP`, and the fused instructions.

### VM

- Values are untagged 8-byte slots, down from 16-byte tagged unions. The collector scans only reference stacks and needs no stack maps.
- Calls −23%, arithmetic loop −32%, list operations −34%, allocation −26% compared with 0.2.

### Fixes

- `examples/hello.uva` declared `.module 0.1`. Every example file is now compiled and verified by the tests.

## 0.2 · 2026-11-25

[Less indirection](/blog/less-indirection.md) explains why, and [Moving the VM to Zig](/blog/zig.md) covers the new VM.

### Bytecode

- **Breaking:** enum cases carry their fields directly: `CASE` pops them and `SWITCH` pushes them, with no payload tuple and no `Unit` for an empty case.
- **Breaking:** `WAIT_EVENT` arms are `(local, kind, target)` and leave the stack alone. A kind is a case ordinal in the source's event type, so the module's event section is gone.
- **Breaking:** split opcodes: `ILT IGT ILE IGE` and `BLT BGT BLE BGE` for comparison, `EQ_INT EQ_BOOL EQ_BYTE EQ_BYTES` for equality, `DEFER_FN` and `DEFER_IMPORT` for defer.
- `LIST_LEN` and `LIST_AT` replace the list-length import and the `Option` per element in `for`.

### VM

- **New:** `uvstack-vm`, in Zig, running directly on libuv. `zig build` compiles libuv from source. CI builds and tests it on Linux and macOS, including a collector stress pass.
- **Removed:** the JavaScript VM, host adapters, core library, verifier and codecs. `uvstack run`, `build` and `check` go through `uvstack-vm`.
- One contiguous value stack per task, so calls don't allocate. 12-byte instructions, down from 72. Size-class free lists for small objects. No allocation on map and set lookups.
- SIGINT and SIGTERM cancel every task, so deferred cleanup runs before the VM exits.

### Tests

- The JavaScript codec's answers are kept as 581 golden vectors in `test/fixtures/codec-vectors.json`.

## 0.1 · 2026-11-24

The first implementation of the whole specification, in plain JavaScript with no dependencies. [A specification that runs](/blog/first-implementation.md) tells the story.

- A source compiler: type and effect checking, exhaustive pattern matching, lowering to typed stack code.
- A text assembler with labels and named wait tables, and a disassembler.
- The UVSB 0.1 module format, a verifier and a linker.
- A VM with source-specific waits, tasks, `defer`, cancellation and stall detection, hosted on Node's libuv loop.
- Canonical binary and JSON codecs for `@wire` types.
- Tests for the specification's codec vectors, minimal module, negative verifier cases and behavioral conformance table.
