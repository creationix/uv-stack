# UVStack language and bytecode specification

**Version 0.7 · design draft · 1 January 2027** · bytecode UVSB 0.5. The [changelog](../CHANGELOG.md) lists what changed since 0.6.

UVStack is a statically typed language for writing event-driven programs on a libuv loop. A task suspends on a table of specific **(source identity, event kind)** pairs. Its next instruction depends on which pair receives an event. The portable target is a stack machine with typed locals. The protocol for sending an algebraic data type (ADT) over a socket is defined independently of the executable module format.

```uvs
let chunk = wait {
  read.Data(bytes) => bytes
  read.Eof         => break
  read.Error(err)  => { log(err); return }
}
```

Only the first arm produces a value at the assignment. Consequently, `chunk` has type `Bytes`. The other two arms leave the loop or the task. The compiler can verify each payload and every outgoing stack shape before the program runs.

This document defines the proposed language, required core host interface and interoperable bytecode. “Must” denotes a conformance requirement. Code marked as an example is informative. The core target is one event-loop thread per VM instance. Separate instances and concurrent native workers communicate only through host-owned operations. A source compiler may translate directly to bytecode. Assembly is an additional human-readable spelling. A runtime may internally translate verified bytecode to registers or native code.

| Layer | Status of the existing prototype |
|---|---|
| Execution | The Node-hosted prototype runs decoded stack instructions with locals, spawned coroutines and source-specific waits. Its adapters exercise TCP, files, timers and processes. |
| Assembly | The prototype resolves labels and expands named event arms. Its untyped entry convention and its internal opcode numbers belong to the prototype. |
| Design targets | The typed front end, calls with suspended frames, deterministic cleanup and cancellation, UDP interface, schema codecs, binary module format and verifier below are specifications for implementers. The Node prototype implements a subset of these contracts. |

The same declaration can also define a network protocol. For example, a `Publish(Topic, Bytes) = 2` case carrying topic `news` and bytes `hi` has these two encodings:

| Operation | Payload |
|---|---|
| `command.encode()` | `02 04 6e 65 77 73 02 68 69` |
| `command.encode_json()` | `{"case":"Publish","fields":["news","aGk="]}` |

Both decoders reconstruct the same typed value and validate the topic. To run the UDP example with JSON packets, use `Command.decode_json(packet.bytes)` on receipt and `Reply.Message(topic, body).encode_json()` before sending. Each endpoint chooses the codec when it defines its protocol.

**Contents** · [Source language](#source-language) · [Types and execution](#types-and-execution) · [Events and waits](#events-and-waits) · [Host operations](#host-operations) · [Binary ADT encoding](#wire-types-and-canonical-packets) · [JSON ADT encoding](#json-adt-encoding) · [Assembly](#assembly) · [Binary format and instructions](#binary-bytecode) · [Worked programs](#worked-programs) · [Conformance](#conformance)

## Source language

### Files and tokens

One executable module consists of one UTF-8 source unit with module-wide declarations. Declaration order permits forward references. It must define exactly one `task main() -> Unit`. Host libraries are statically named namespaces. Version 0.4 has no dynamic import or function-pointer invocation. External tooling may combine source units before compilation if it preserves declaration identity and source diagnostics.

Identifiers start with an ASCII letter or underscore and continue with ASCII letters, decimal digits or underscores. Names are case-sensitive. A single underscore is reserved as a discarded pattern. The keywords are `fn task enum record object newtype where let mut if else loop for in match wait spawn defer return break continue true false`. `//` starts a comment extending to the end of the line. Comments, spaces and tabs separate tokens. Punctuation takes its longest match, including `->`, `=>`, `==`, `!=`, `<=`, `>=`, `&&` and `||`. Assembly has its own lexical rules below.

An integer literal is decimal digits or `0x` followed by hexadecimal digits. Underscores are allowed between digits. The compiler parses the mathematical value before range checking. A directly negated decimal or hex literal may express the most negative `Int`. A string is delimited by double quotes. Escapes are `\\`, `\"`, `\n`, `\r`, `\t`, `\0` and `\u{H…}` for one Unicode scalar (1–6 hex digits, excluding surrogates). Newlines inside literals must be escaped. In a string, `\(expr)` interpolates an expression of type String, Bool, Byte or Int. Integer interpolation uses decimal digits without leading zeroes, Bool uses `true` or `false`. Evaluation proceeds left to right. In a byte literal `b"..."`, unescaped characters are ASCII, common one-character escapes have their ASCII values, and `\xHH` supplies one arbitrary byte. Unicode and interpolation escapes belong to string literals.

A newline or semicolon separates items in a block, declarations and arms. A separator may follow the last item. Blank lines are ignored. Within parentheses, type arguments and list literals, newlines are whitespace. A newline after an operator, comma, arrow or assignment sign continues the current construct. A closing brace may be followed by `else` across a newline. These rules let each example use a single arm or statement per line. An explicit semicolon immediately following a block's final expression discards its value. A final newline preserves it.

### Grammar

In this EBNF, quoted terminals appear literally, braces denote repetition, brackets denote optional syntax and `sep` is a nonempty sequence of the separators above. Productions for braced bodies also allow leading and trailing separators. Empty comma lists are permitted only where shown.

```ebnf
module       = [sep] declaration { sep declaration } [sep] ;
declaration  = [ "@wire" ] data_decl | routine ;
data_decl    = "enum" id "{" variant { sep variant } "}"
             | "record" id "{" [ field { sep field } ] "}"
             | "object" id "{" [ [ "mut" ] field { sep [ "mut" ] field } ] "}"
             | "newtype" id "(" type ")" "where" id ;
variant      = id [ "(" types ")" ] [ "=" uint ] ;
field        = id ":" type ;
routine      = ("fn" | "task") id "(" [ field { "," field } ] ")" "->" type block ;
type         = id [ "<" types ">" ] | "(" type "," type ")" ;
types        = type { "," type } ;
block        = "{" [ item { sep item } ] "}" ;
item         = "let" [ "mut" ] binding [ ":" type ] "=" expr
             | id "=" expr | postfix "[" expr "]" "=" expr
             | postfix "." id "=" expr | "defer" call | expr ;
binding      = id | "(" id "," id ")" ;
expr         = infix_expr ;
primary      = literal | name | "()" | "(" expr ")" | "(" expr "," expr ")"
             | "[" [ expr { "," expr } ] "]" | block
             | "if" expr block [ "else" ( block | if_expr ) ]
             | "loop" block | "for" id "in" expr ["by" ["-"] integer] block
             | "match" expr "{" match_arm { sep match_arm } "}"
             | "wait" "{" wait_arm { sep wait_arm } "}"
             | "spawn" call | "return" [expr] | "break" | "continue" ;
match_arm    = pattern "=>" expr ;
wait_arm     = id "." id [ "(" binding_or_wild ")" ] "=>" expr ;
binding_or_wild = id | "_" ;
pattern      = "_" | "()" | literal | id | qualified_case [ "(" pattern { "," pattern } ")" ]
             | "(" pattern "," pattern ")" ;
name         = id [ "<" types ">" ] ;
postfix      = primary { "." id | "(" [ argument { "," argument } ] ")" | "[" expr "]" | "?" } ;
argument     = expr | id "=" expr ;
```

`if_expr` is the `if` production in `primary`. A `call` is a postfix expression ending in an argument list whose callee resolves statically. A qualified case is `EnumName.Case`, or `Case` when the expected enum type resolves it uniquely. A literal is a String, Bytes, integer, true or false token. Unit is spelled (). Case names begin with an uppercase letter. Names in binding patterns begin with a lowercase letter or underscore, excluding the discard symbol. A name with type arguments is recognized at a type or constructor site, such as `Set<Endpoint>.new()`. Otherwise `<` starts a comparison. Named arguments denote record construction only. The `[` of an index is on the same line as the end of what it indexes: at the start of a line it begins a list. `infix_expr` applies the following precedence, strongest first: postfix, unary `!` and unary `-`, multiplicative `* / %`, additive `+ -`, ordered comparisons, equality, `&&`, `||`. Binary arithmetic and Boolean operators associate to the left. Comparisons and equality cannot chain without parentheses. Operators never overload for user types.

## Types and execution

### Values and identity

| Type | Representation visible to a program |
|---|---|
| `Unit`, `Bool`, `Byte`, `Int` | One value `()`; two Booleans; unsigned octet; signed 64-bit integer. |
| `String`, `Bytes` | Immutable Unicode scalar sequence and immutable octet sequence. Slicing bytes may share storage. The slice keeps it alive across waits. |
| `(A,B)`, `List<T>` | Immutable ordered pair and finite immutable ordered sequence. An empty list needs an expected element type. |
| `Option<T>`, `Result<T,E>` | Built-in enums with cases `None`, `Some(T)`, and `Ok(T)`, `Err(E)`, respectively. |
| Records, enums, newtypes | Nominal immutable value types. Record fields and enum payloads have declaration order. All components are initialized at construction. An enum none of whose cases has a field is **plain**: its values cost no more than an Int, wherever they are kept. |
| Objects | Nominal values with identity, which are shared like a collection. A field declared `mut` can be given another value; the others keep the one they were made with. |
| `Array<T>`, `Map<K,V>`, `Set<K>` | Mutable reference collections. Copying a reference aliases the same collection. Each operation completes on the owning loop before another task executes. |
| Host handles, request sources, `Task<T>` | Opaque references with stable identity. Copying a reference creates an alias. No byte or pointer representation is exposed. |
| `Error`, `DecodeError` | A runtime/host failure and a wire-decoding failure, respectively. Errors supplied to `log` carry a stable code and a human-readable message. The codec section defines the closed decode-error alternatives. |

There is no null value, implicit truthiness, implicit numeric widening, or implicit conversion between text and bytes. A numeric literal takes the expected scalar type `Byte` or `Int`, defaulting to `Int`. An empty block evaluates to Unit. Loops discard the result of each body iteration. All arithmetic operates on `Int`; use an explicit conversion for a byte. Overflow, division by zero and the unrepresentable quotient of minimum Int divided by −1 trap. Division truncates toward zero. Remainder is `a − trunc(a/b) * b` computed mathematically. `&&` and `||` short-circuit and require Boolean operands. Ordered comparisons are defined on Int and Byte of the same type.

Structural equality compares scalars, immutable bytes, records, enums, pairs, newtypes and lists component by component when their components admit equality. Strings compare exact Unicode scalar sequences. Objects, handles, tasks and mutable collections compare by identity. The hashable key types are Unit, Bool, Byte, Int, String, Bytes, Endpoint, and immutable nominal/product/sum types built entirely of hashable components. List, objects, reference collections and any type that contains itself are excluded as keys. Hash algorithm and memory layout are private. Equal keys in one map must designate the same entry. Mutation of a collection never changes the hash of a key in that collection.

All declarations in a module must have distinct names in their respective type and value namespaces. A newtype base must be String. The optional numeric tags in the grammar are mandatory on @wire enums and omitted on ordinary enums. Source records and enums have unique field or case names within their declaration. Each routine starts a lexical scope with its parameters. A block introduces a child scope; an arm or loop binder is visible only in its body. Same-scope redefinition is a static error. A `let` binding fixes the static type after inference. Only `let mut` bindings accept reassignment. Field access and method calls on a value are distinct operations. Constructing a record or an object uses all fields once in written declaration order, e.g. `PairInfo(name = "x", size = 4)`. `x.f = v` gives a `mut` field of the object `x` another value, which everything that holds the object sees. It is a statement, and evaluates `x` before `v`. Fields of a record never change. Enum construction uses positional arguments. Types of literals, case names and constructor arguments are inferred using the annotated binding, parameter, match subject or result type. Ambiguous expressions require an annotation. Built-in type constructors may be nested. User declarations are monomorphic. A record or an enum may contain itself, directly or through other declarations and built-in types, as in `enum Expr { Num(Int)  Add(Expr, Expr)  Sum(List<Expr>) }` with one case to a line. Such a type is **recursive**. Its values are still immutable and built from their parts, so they form trees and never cycles, and equality compares them part by part however deep they go. A recursive type cannot be a Map or Set key, nor can a type that holds one. It may be `@wire` like any other record or enum. An object may contain itself too, and because its fields change, objects can refer to each other in a cycle. An object cannot be `@wire`, nor can a type that holds one, and validator code cannot make one. Every declared type must have a value that can be built: `record Node { next: Node }` is an error, and `next: Option<Node>` is not. Routine recursion is allowed.

### Calls, branching and suspension

A non-suspending `fn` may call another `fn` or submit native operations. A `task` may also park, spawn, or call a task directly. A direct call to a task uses a new frame in the **same** coroutine; suspension preserves the caller and all values it has already evaluated. `spawn f(args)` evaluates its arguments in the caller, creates a new coroutine with independent frames, and immediately yields a value of type `Task<R>` to the caller. An expression statement may discard that handle. `wait`, `spawn` and task cancellation are statically invalid in a `fn`. All calls, including method receivers, constructor arguments and deferred arguments, evaluate exactly once, left to right. Statement-position values are discarded. A body's final value or an explicit `return value` must have the declared return type. Bare `return` returns Unit. A routine declared `-> Never` cannot complete: every path through its body must end in `exit`, a trap, another `Never` call or an endless loop, and it may not `return`. In bytecode it returns Unit; a call to it is an unconditional transfer, so it can stand in any branch, e.g. `None => usage()`, and the compiler follows the call with an unreachable FAIL.

`if` requires a Bool. Its reachable branches have a common type. An omitted `else` supplies Unit. `loop` repeats until `break` exits it. `continue` starts the nearest loop's next iteration. `for x in xs` evaluates a `List<T>` once and visits its elements from index 0, binding a fresh `x: T` per iteration. `for x in a` over an `Array<T>` does the same, and reads the array's length once, at the start: an item that the loop adds is not visited, and one that is gone by its turn traps with `IndexOutOfRange`. Iteration over other containers uses an explicit snapshot, e.g. `members.values()`. `for x in n` evaluates an Int once and counts: it binds a fresh `x: Int` to each of 0 to `n - 1` in turn, and runs no iteration when `n` is zero or negative. `by k` after either moves `k` places at a time. A positive `k` starts at the first element or 0. A negative one starts at the last element or `n - 1` and goes down, so `for x in 5 by -1` visits 4, 3, 2, 1, 0. `k` is an integer literal other than 0. `by` is not a keyword: it has this meaning only here. A loop expression has type Unit when it can fall through. `break`, `continue`, `return`, and unconditional traps never produce a value on their taken edge. A loop transfer outside a loop is a compile error.

`match` evaluates the subject once, tests arms in order and takes the first matching arm. Patterns may deconstruct cases and pairs, bind fresh names, compare scalar literals or discard with `_`. A bare name resolving to a nullary constructor of the expected type tests that constructor. Bindings must be distinct within a pattern. Type checking requires exhaustive coverage by patterns, including nested cases. For open-ended scalar domains a wildcard or unqualified binding covers remaining values. A fully shadowed arm is an error. The order of the arms decides which one is taken, not what is computed: a compiler tests each part of the subject once, however many arms ask about it, and a pair written as the subject, as in `match (a, b)`, need not be made. A postfix `?` on `Option<T>` returns the Some payload or immediately returns None from the current routine. On `Result<T,E>` it returns the Ok payload or returns the same Err from a routine whose result shares error type E. Ordinary return and cleanup rules apply. The return type must support the corresponding failure constructor.

`wait` takes one or more explicitly listed arms. The left side names a **local**, a supported constructor and an optional payload binding. Omitting the binding or using `_` discards the payload. Literal tests, guards and nested patterns belong in an ordinary `match` after delivery. Arms may select a subset of a source's kinds. Every reachable value-producing arm has the same type. An arm that transfers control imposes no result type on the join. A repeated syntactic local/kind pair is a static error; two distinct local names can still alias at runtime. Falling through an arm completes the expression. To wait again, execute it again.

A declaration `newtype N(B) where p` introduces a nominal wrapper. Only `N.from(b): Option<N>` and checked decoding may introduce an N from B. `n.base()` returns its immutable underlying value. A predicate is a `fn(B) -> Bool` on immutable value input. Its source uses total pure expressions, finite `for` loops over immutable lists and an acyclic call graph of equally restricted functions. It may use local variables, branching and the pure operations on bytes, strings and lists described below. The compiler rejects unbounded loops, counting loops, indexing, shared mutations, host effects, waits, traps and calls with unchecked partial operations in validator code. A validator cannot invoke itself indirectly through newtype construction or decoding. Runtime exhaustion is a resource failure, distinct from the predicate returning false.

### Required library surface

Source names below also specify the portable native import keys: prepend `core.` to the indicated lowercase canonical name. Overloads carry a concrete signature. The host-operation catalog specifies the separate UV import keys. Generic letters in signatures stand for concrete instantiations; they add no runtime type inference.

| Source operation | Canonical name and behavior |
|---|---|
| `print(s: String)`, `log(e: Error)` | `print`, `log` return Unit. Write a line to the host's output or error stream respectively. Log formatting is host-defined. |
| `args() -> List<String>` | `args` returns program arguments in order, excluding the runtime executable and module path. |
| `s.bytes()`, `s.is_empty()` | `string.bytes` returns strict UTF-8; `string.is_empty` returns Bool. |
| `b.len()`, `b.is_empty()`, `b.contains(x: Byte)`, `b.to_list()` | `bytes.len`, `bytes.is_empty`, `bytes.contains`, `bytes.to_list` on Bytes yield Int, Bool, Bool and `List<Byte>`. |
| `b.split_once_byte(x)`, `Bytes.concat(parts)`, `String.from_utf8(b)` | `bytes.split_once_byte` returns `Option<(Bytes,Bytes)>` at the first matching byte, excluding it. `bytes.concat(List<Bytes>) -> Bytes` preserves order. `string.from_utf8(Bytes) -> Option<String>` validates the entire input. |
| `byte.is_ascii_alnum(b)`, `b.to_int()` on Byte | `byte.is_ascii_alnum` tests ASCII A–Z, a–z and 0–9. `byte.to_int` yields Int. |
| `Byte.from(n)`, `n.low_byte()` on Int, `Bytes.from_list(xs)` | `byte.from(Int) -> Option<Byte>` is None outside 0–255. `int.low_byte(Int) -> Byte` yields the low eight bits of the two's-complement value and never fails, so −1 gives 255. `bytes.from_list(List<Byte>) -> Bytes` is the inverse of `bytes.to_list`. |
| `xs.len()`, `xs.get(i)` on `List<T>` | `LIST_LEN` yields Int. `list.get` yields `Option<T>`, with None for a negative or past-end index. |
| `xs[i]` on `List<T>`, `Array<T>`, `Bytes` | Yields the T, or a Byte of Bytes, at an Int index from 0. A negative or past-end index traps with `IndexOutOfRange`; `get` is for an index that may have nothing. A list uses `LIST_AT`, the others `index.array` and `index.bytes`. |
| `a[i] = x` on `Array<T>` | `index.set`. Replaces an item that exists, and traps as `a[i]` does. The array, the index and the value are evaluated in that order. |
| `Array<T>.new()`, `Array.from_list(xs)`, `a.push(x)`, `a.pop()`, `a.get(i)`, `a.len()`, `a.to_list()` | `array.new`, `array.from_list`, `array.push`, `array.pop`, `array.get`, `array.len`, `array.to_list`. A sequence that grows and shrinks at its end, with no gaps. From_list and to_list copy. Push returns Unit. Pop removes the last item and yields it as an `Option<T>`, None when there is none. Get yields `Option<T>`. Len returns Int. |
| `Map<K,V>.new()`, `m.get(k)`, `m.set(k,v)`, `m.remove(k)`, `m.len()`, `m.keys()`, `m.values()` | `map.new`, `map.get`, `map.set`, `map.remove`, `map.len`, `map.keys`, `map.values`. Get yields `Option<V>`. Len yields the number of keys as an Int. Set inserts or replaces, remove tolerates absence, both return Unit. Keys and values return immutable `List<K>` and `List<V>` snapshots, entry for entry, in the order the keys were first set. Replacing a value keeps its place. Removing a key and setting it again appends. |
| `Set<T>.new()`, `s.insert(x)`, `s.remove(x)`, `s.contains(x)`, `s.is_empty()`, `s.values()` | `set.new`, `set.insert`, `set.remove`, `set.contains`, `set.is_empty`, `set.values`. Contains and is_empty return Bool. Mutators are idempotent and return Unit. Values returns an immutable `List<T>` snapshot in first-insertion order. Removing and reinserting appends. |
| `t.cancel()` on `Task<T>` | Lower to the VM cancellation instruction. The result at source level is Unit. |
| `exit(status: Int)`, `eprint(s: String)`, `program_name() -> String` | `exit` ends the program with `status` (0–255; otherwise a trap): every task is cancelled, so deferred cleanup runs, and the calling task unwinds at once. It never returns. `eprint` writes a line to the error stream, like `print`. `program_name` is the name the program was invoked as (see Programs as commands). |
| `String.join(parts, sep)`, `Int.parse(s)` | `string.join(List<String>, String) -> String`. `int.parse(String) -> Option<Int>` accepts decimal digits with an optional sign and nothing else, and None when out of range. |
| `b.get(i)`, `b.slice(from, to)`, `b.find(needle)`, `b.find(needle, from)`, `b.rfind(needle)`, `b.count(x)` | `bytes.get` yields `Option<Byte>`. `bytes.slice` clamps both bounds to the bytes and never traps. `bytes.find` and `bytes.rfind` yield `Option<Int>`, the index of the first or last occurrence (the first at or after `from`). `bytes.count` counts one byte value. |
| `xs.slice(from, to)`, `xs.append(x)` on `List<T>` | `list.slice` clamps like `bytes.slice`. `list.append` returns a new list with `x` after the elements of `xs`, which is unchanged. It copies them, so growing a list one element at a time costs time in the square of its length. |
| `T.decode(bytes)`, `value.encode()`, `T.decode_json(bytes)`, `value.encode_json()` | Compiler intrinsics for a wire-enabled type. Both decoders produce `Result<T,DecodeError>`. Both encoders produce Bytes. The caller selects the codec explicitly. |

For expression lowering the core library additionally provides `core.int.to_string(Int)`, `core.byte.to_string(Byte)`, `core.bool.to_string(Bool)` returning String; `core.string.concat(String,String) -> String`; `core.list.new(T …) -> List<T>` for each finite literal arity including zero; and `core.equal(T,T) -> Bool` for defined equality. A `for` over a finite list uses `LIST_LEN` and `LIST_AT`. Host imports are never allowed to reenter guest code while an instruction is executing.

## Events and waits

A source has a stable identity and a declared set of event kinds with payload types. A wait arm names one source value, one kind supported by that source, and one target in the current function. Aliases of a source have the same identity. Two writes submitted to the same socket return distinct request sources. A wait for completion of the first write can consume only an event from its request.

The loop assigns each event a monotonically increasing sequence number when its adapter publishes it. Each source queues published events first-in, first-out by kind. Sequence numbers are conceptually unbounded; an implementation must preserve their order even if its internal counter wraps. Sequence numbers order publication on this VM loop. Two operations submitted in order can finish in either order, and the OS can merge notifications before the adapter sees them. Each adapter specifies buffering and backpressure. For example, a periodic timer can coalesce additional ticks while a tick is queued, preserving the sequence of the queued tick. Stream byte order must survive buffering, and a zero-length UDP datagram is a valid datagram.

A single `WAIT_EVENT` follows these rules on the owning loop thread.

1. Evaluate its sources once and validate the entire table. An empty table, an unsupported kind, an explicitly disposed source, a repeated identity/kind pair, or a second waiter claiming an already armed pair traps. Validation failure leaves all queues and existing registrations intact. Distinct kinds of one source may have different waiting tasks.
2. Examine the oldest queued event for each named pair. Consume the eligible event with the smallest sequence number. Leave all other events queued, including unlisted kinds on the winning source. If every arm is permanently spent and none has a queued event, trap the task with code `ExhaustedSource`.
3. If no event is eligible, register the table for every arm that can still produce its kind and park the task. Examination and registration are one atomic action with respect to publication and disposal. A native worker must post to the owning loop.
4. When an event wins, detach every registration for that wait before making the task runnable. Install the chosen target and push the kind's fields on the operand stacks, which are empty at a wait. The scheduler dispatches the continuation. A kind without fields supplies no value.

For a one-shot source, publishing a terminal outcome makes other outcomes impossible. The published outcome remains eligible until consumed or explicitly discarded. After consumption it is spent across every alias. A spent arm contributes no registration. A wait containing other live arms remains usable, so code draining a child process can keep its exit arm in the same table while waiting for either pipe. Implementations must re-evaluate affected waiters when a source becomes terminal, including waiters for a different kind. A pending outcome excluded by the table remains available to a later matching wait.

A completion already retained at the time of a wait is consumed by the same selection rule. If a final error is queued but the task names only an impossible success arm, the VM must re-evaluate the table. It cannot wait indefinitely for that success.

Explicit disposal of a source discards its queued events, releases resources owned by those events, and traps each task still registered on that source with code `ClosedSource`. Each failed wait detaches its arms from all other sources. A delivery already committed to a continuation keeps its payload. A completed or spent source differs from an explicitly disposed one. Ordinary protocol events such as stream EOF and process exit follow their declared event contracts. The adapter documents which arms become spent at each terminal transition.

## Tasks and scheduling

A task owns its call frames, locals, operand stacks, and program counter. Spawning enrolls a child in the runtime and returns a `Task<T>` source. After unwinding, the child publishes exactly one terminal result, either `.Done(T)` or `.Error(Error)`. A late consumer may claim that retained result once. Task result events use the qualified keys TASK.DONE and TASK.ERROR. A child failure lets its siblings continue. Consuming the child's error marks it observed. The runtime waits for all live tasks after the root returns. At shutdown, an unobserved child failure fails the run, reporting the earliest such failure by publication sequence. An explicitly requested cancellation alone does not make the run fail. A root failure starts cancellation of all remaining tasks and remains the primary failure.

A run with a successful root finishes once all tasks have reached a terminal state and the VM has released owned sources and drained native cleanup. Open unclaimed results do not require a guest consumer for run termination. Newly runnable tasks join the tail of a ready queue. Execution yields at a parked wait, termination, or a bounded instruction quantum. The loop also bounds guest work per turn so a perpetually runnable program gives native callbacks opportunities to run. Quantum sizes are implementation parameters. A host callback may publish events, commit a wait, and enqueue work. Guest execution resumes only through the dispatcher. A selected wait, even when already ready, yields to the ready queue before the guest executes the target.

## Failure, cancellation, and resource lifetime

The verifier rejects malformed bytecode. A dynamic contract violation, such as using a disposed source, traps the current task. A valid asynchronous submission returns a request even when libuv reports an ordinary operation error immediately. The adapter publishes the request's typed error outcome in that case. This gives a single error arm for immediate submission errors and later callback failures. A resource may report its own errors separately from those of a particular request.

A task cancellation request is idempotent. The loop serializes it with delivery and task completion. It detaches a parked task's wait in full and schedules unwinding. A runnable task checks cancellation before guest dispatch and at scheduling boundaries. A completed task retains its published outcome. If delivery already committed when cancellation wins, unwinding releases the delivered payload with the task's frame. If cancellation detached the waiter first, the event remains under source ownership when it arrives. A cancelled task publishes `.Error(e)` with `e.code == "Cancelled"` after its deferred calls run.

Cancelling a task stops its execution. A submitted write may still produce bytes, and an already launched process may keep running. A host operation that supports native cancellation can request it as a separate best effort. The host retains the native request, pinned buffers, and handle references until the backend has finished with them. An asynchronously closing handle remains allocated through its close callback. During shutdown the runtime drains required native cleanup callbacks.

A pending acquisition owns the file, stream, or other resource it creates until delivery transfers ownership to a managed guest value. If the request has been disposed by the time acquisition succeeds, the adapter releases the acquired resource immediately. Discarding a queued accepted socket closes that socket. A committed continuation owns its payload even before its first guest instruction. Dropping the last managed owner during unwinding releases the resource, subject to outstanding native references. So does dropping it anywhere else: a handle the program can no longer reach is closed by the collector, exactly as `close` would close it. A request or read still in flight on a handle, or one the program can still reach, keeps the handle open. When the collector runs is not specified, so a program closes explicitly, usually with `defer`, whatever must be released at a known point. Shutdown releases remaining resources owned by the runtime. Borrowed process-wide resources, such as inherited standard output, follow the host import's declared ownership.

A `defer` belongs to the block it is written in. It evaluates its non-suspending callee's arguments where it stands and keeps those values; captured references stay live. The call runs when control leaves the block, by any route: the end of the block, `break`, `continue`, `return`, a trap or cancellation. A block runs its deferred calls once each, in reverse registration order, before its enclosing blocks run theirs; a `defer` in a loop body runs at the end of every iteration. A block's value, and a returned value, are preserved across its cleanup. Cancellation is masked while deferred calls run. An existing failure or cancellation stays primary; a deferred call that fails during it is reported as a secondary error. The first cleanup failure converts a pending success to failure. All remaining deferred calls still run. A deferred operation may initiate synchronous disposal that schedules native cleanup. Guest code that needs the outcome of an asynchronous shutdown must submit it and wait for its completion while the block is still executing.

A `let` that binds a host handle owns it, and its block must close it: a `close()` call on the name somewhere in the block, usually `defer name.close()` right after the `let`, or else it is a compile error. One `close` anywhere in the block is enough; this is a check for the forgotten close, not a proof for every path. The check is skipped when the binding hands the handle on: the name is used other than as a method receiver or a wait arm's source, such as passed to a routine, returned, stored, or bound to another name. It is also skipped for `let mut` and `_` bindings, and for a `let` whose value is a view of a handle with another owner: `io.stdin()`, `io.stdout()`, `io.stderr()`, `file.reader()` and `file.writer()`. A plain alias, `let b = a`, borrows. Handles that slip past the check are still closed once unreachable.

If all tasks are parked, the ready queue is empty, no deferred cleanup can wake a task, and no active host operation or registered external producer can publish another event, the run fails with a stalled-runtime diagnostic and unwinds live tasks as on root failure. An active listener with no clients is a valid external producer. A runtime cannot infer a stall solely from elapsed wall time. An open handle the program can no longer reach stops being a producer once the collector closes it. The reference VM collects once every task has been parked for a quiet second, so such a run stalls rather than waiting forever.

## Host operations

A host import declares a name, ordered argument types, and one result type. The signatures below use the public import names. A host call runs to return in the current interpreter turn. An operation requiring I/O can return a handle or a request immediately. Only a wait parks the calling task. The host publishes a completion before scheduling the guest continuation for that event. Guest code can therefore submit an operation and reach its wait after the operation has already finished.

A **handle** controls a resource. A **source** has an identity and a declared set of event kinds. A timer, listener, datagram socket, or child is both a handle and an event source. A request returned as `Source<E>` has its own identity, including when several requests address the same handle. `WriteEvent` and similar names below denote the closed event sets shown alongside their imports. A compiler resolves a source constructor against the static type of the expression before the dot. For example, `sock.Datagram(p)` selects `UDP.DATAGRAM` on that socket and binds its one payload to `p`. A wait on `tick.Tick` consumes a Unit-valued `TIMER.TICK`. Qualified keys identify kinds at link time. A native pointer, file descriptor, signal number, or backend event number never serves as a portable event key.

**Value types.** `Bytes` owns immutable bytes. `Int` is signed 64-bit. `Error` has fields `code: String`, `message: String`, and `native: Option<Int>`. A POSIX-style failure uses its symbolic libuv name such as `ECONNRESET`. Programs can branch on the code. The message and native diagnostic can vary between hosts. An `Endpoint` contains `family: IpFamily`, `address: Bytes`, `port: Int`, and `scope_id: Int`. `V4` and `V6` select exactly four or sixteen network-order address bytes. Ports are in 0…65535. IPv4 scope is zero. IPv6 scope is an unsigned 32-bit value represented as Int. Endpoint equality and hashing use all four fields by value. Two spellings of an IPv6 literal identify the same peer after parsing. IPv4-mapped IPv6 retains its IPv6 family. A `Datagram` contains `from: Endpoint`, `bytes: Bytes`, and `truncated: Bool`. `ExitStatus` is `Exited(Int) | Signaled(String)`, with signal names such as `SIGTERM`.

**Failure and ownership.** Invalid arguments, exhausted submission quota, unsupported use of a closed handle, and failure to allocate an operation trap at the call site. An accepted operation reports its declared asynchronous error on its own source. A backend that obtains the operation outcome during submission can return a source with the outcome already queued. Each one-shot request delivers exactly one success or error unless its observation is disposed. Waiting on a consumed one-shot cannot produce another completion. File-open and connection events own their new handles while queued. Delivery transfers those handles to the guest. Discarding an undelivered owning event releases its handle.

| Lifetime import | Contract |
|---|---|
| `handle.close(H) -> Unit` | For every closeable handle type H, synchronously mark the handle closed to new submissions and initiate native release. Repeated calls succeed. `h.close()` lowers to the specialization for H. |
| `source.dispose(Source<E>) -> Unit` | Retire observation, unregister its waits according to the closed-source rule, and release queued payloads. Repeated disposal succeeds. An in-flight native request and its buffers live through the native completion callback. |
| `handle.released(H) -> Source<ReleaseEvent>` | Obtain a one-shot observer of physical release. It yields `RELEASE.DONE(Unit)` or `RELEASE.ERROR(Error)`. Registration also works after close. It never initiates close. |

A deferred call can be the synchronous close or dispose operation. A close retires events belonging to the handle, including its read view. Independently submitted requests retain their own sources and settle with their actual result or a close/cancellation error. Bytes referenced by a native write stay pinned or copied until the native driver is done. Closing a listener preserves previously delivered client handles. Closing a child handle releases native observation. Child termination requires an explicit signal. Closing a handle can take several loop turns and does not implicitly join a task.

### Portable names and linkage

The core ABI uses the family-qualified operation keys printed in the catalog. On a known receiver type, `peer.read()`, `peer.write(bytes)` and `peer.shutdown()` resolve to the corresponding `stream.*` keys, and `socket.send(to,bytes)` resolves to `udp.send`. A named method on a timer, child or file resolves to the same-named operation in its catalog, with the receiver first. The explicit `fs.close(file)` returns a request. The synchronous `file.close()` is the universal handle close. In signatures using stream capabilities, the linker supplies overloads with the actual concrete owner type, e.g. `stream.read(TcpStream)` or `stream.read(ReadStream)`. No implicit binary cast is needed.

For interoperable module declarations, standard nominal types use the stable key `core.Name` for Error and DecodeError, and `uv.Name` for all host-defined value, handle and event-set types named here. User nominal keys use `app.Name` within a standalone module; a distributed API should supply a stable module-specific prefix when sharing nominal declarations across modules. Each host event set is an ordinary non-wire enum whose variants appear in the order listed for its interface, with one field for non-Unit payloads and zero for Unit. ReadStream, WriteStream, TcpStream, File, Timer, Child, TcpListener, UdpSocket and Signal are opaque host types. The machine-readable list of every reserved type, event set and import signature is [native/src/catalog.txt](../native/src/catalog.txt), which both the VM and the compiler read. Event owners of type `Source<E>` use their concrete E. Types Error, Endpoint, Datagram and FileInfo are records with fields in the order shown above. IpFamily, ExitStatus and OpenMode are non-wire enums with cases in their listed order. IpFamily and OpenMode have only nullary alternatives. An invalid field combination supplied to a host operation traps at its boundary.

### Core host imports

The event notation `K(T)` gives the qualified kind and its field type, with `Unit` marking a kind without fields. In bytecode a kind is the ordinal of its case in the event set of its source. Source constructors use the case names in conventional mixed case, such as `Data`, `Eof`, `Done`, `Exit`, and `Error`. Synchronous setters return Unit.

| Timers and addresses | Result and events |
|---|---|
| `timer.start(Int delay_ms, Int repeat_ms) -> Timer` | Source-capable timer, `TIMER.TICK(Unit)`. Zero repeat selects a one-shot. Zero delay is eligible on a subsequent event-loop turn. |
| `timer.set_repeat(Timer, Int repeat_ms) -> Unit` | Change the interval used by future rearming. An already armed expiration retains its deadline. |
| `timer.again(Timer) -> Unit` | Stop the active timer and rearm using its current repeat interval if positive. Queued ticks retain their delivery order. |
| `endpoint.parse(String ip, Int port) -> Endpoint` | Parse a numeric IP literal, with an optional numeric IPv6 zone. Name resolution is a separate operation. |
| `endpoint.equal(Endpoint, Endpoint) -> Bool` | Same value equality used for endpoint map keys. |

Timers use monotonic elapsed time, coalesce ticks while one is pending, and accept nonnegative milliseconds within the host's published range. At expiration the host rearms a repeating timer before publishing its tick. Consuming a final one-shot tick leaves an inactive timer. Its Tick arm can be armed while the handle is open because another task can call set_repeat and again. Waiting alone does not restart the timer. If no task or external event can rearm it, the stalled-runtime rule applies.

| TCP and streams | Result and events |
|---|---|
| `tcp.listen(String ip, Int port, Int backlog) -> TcpListener` | `LISTENER.READY(Int)` supplies the bound port, `LISTENER.CONNECTION(TcpStream)` supplies an accepted peer, `LISTENER.ERROR(Error)` reports failure. The source spelling with two arguments supplies backlog 128. |
| `tcp.connect(Endpoint) -> Source<ConnectEvent>` | `CONNECT.DONE(TcpStream)`, `CONNECT.ERROR(Error)`. |
| `stream.read(ReadStream) -> Source<ReadEvent>` | Arm one chunk on the stream's stable read source. `STREAM.DATA(Bytes)`, `STREAM.EOF(Unit)`, `STREAM.ERROR(Error)`. |
| `stream.write(WriteStream, Bytes) -> Source<WriteEvent>` | `WRITE.DONE(Unit)`, `WRITE.ERROR(Error)`. Success covers all submitted bytes reaching local write completion. |
| `stream.shutdown(WriteStream) -> Source<ShutdownEvent>` | `SHUTDOWN.DONE(Unit)`, `SHUTDOWN.ERROR(Error)`. Finish previously submitted writes and half-close the output side. |

A TcpStream supplies both ReadStream and WriteStream capabilities. A successful listener publishes Ready before Connection. Ready becomes spent after its single delivery. A startup or fatal listener error ends acceptance; all listener arms become spent as their already published events drain. Its finite accepted queue holds at most the smaller of backlog and the host's accepted-connection limit. When full, the adapter defers accepting where supported or closes the excess accepted socket. Requests for a new TCP connection can consequently fail or see a close. A read arm grants at most one outstanding chunk of credit. Arming again while a chunk is pending or its credit remains outstanding returns the same source without increasing credit. After EOF or terminal read failure, a new stream.read call reproduces that terminal result once if it is not already queued. Merely executing WAIT_EVENT does not grant new credit or replay a terminal result. Data and the opposite terminal kind are permanently spent after earlier queued events drain. A wait for the same terminal kind can remain armed awaiting an explicit read call. Disposing the stable read source revokes observation for that handle; future read calls on it trap. A stream chunk has positive length. A zero-byte native callback indicating no progress consumes no credit. The host pauses reads after one chunk, limits chunk size and outstanding write bytes, and preserves submission order on each output stream. Local write completion makes no delivery guarantee at the peer.

| UDP | Result and events |
|---|---|
| `udp.bind(Endpoint) -> UdpSocket` | Bind and start receiving. Immediate bind failure traps. The bound socket produces `UDP.DATAGRAM(Datagram)`, `UDP.OVERFLOW(Int)`, or `UDP.ERROR(Error)`. `udp.bind(ip, port)` lowers through `endpoint.parse`. |
| `udp.local(UdpSocket) -> Endpoint` | Return the actual bound address and port, including an automatically assigned port. |
| `udp.send(UdpSocket, Endpoint to, Bytes) -> Source<SendEvent>` | Submit one datagram. `SEND.DONE(Unit)` or `SEND.ERROR(Error)` belongs to this submission. |

Each datagram preserves the sender and message boundary. Native receive with zero bytes and a sender produces a valid empty datagram. A no-data notification without a sender produces no event. Native partial-datagram indication sets `truncated`; the discarded tail cannot be read later. UDP has no EOF. A fatal receive error ends reception. All receive arms become spent as any already published packets, overflow reports and the terminal error drain. Each socket has published finite bounds on queued datagram count and bytes. On overflow, drop the newly arrived datagram and coalesce the number dropped into one pending Overflow, saturating at maximum Int. Coalescing keeps the sequence number of the oldest pending overflow report. The count covers loss observed by the adapter. An OS or network drop may be invisible. Separate outstanding-request and pinned-byte limits bound sends even when a program never waits. Hosts publish finite per-source and per-instance limits. Allocation of additional sources remains subject to the per-instance quotas.

| Files and processes | Result and events |
|---|---|
| `fs.open(String path, OpenMode) -> Source<OpenEvent>` | `FS.OPENED(File)`, `FS.ERROR(Error)`. Nullary modes `Read`, `CreateTruncate`, and `CreateAppend` map to read-only, write/create/truncate, and write/create/append. |
| `fs.stdout() -> File` | Obtain an owned duplicate of the process standard-output descriptor for a file-copy program. Its underlying open-file offset is shared. Closing the duplicate preserves standard output. |
| `fs.read(File, Int max_bytes) -> Source<FileReadEvent>` | `FS.DATA(Bytes)`, `FS.EOF(Unit)`, `FS.ERROR(Error)`. The requested length must be positive and within the host limit. |
| `fs.write_all(File, Bytes) -> Source<FileWriteEvent>` | `FS.WRITTEN(Int)` counts all bytes after retrying short writes, or `FS.ERROR(Error)`. A failed write may have committed a prefix. |
| `fs.close(File) -> Source<FileCloseEvent>` | Consume access and observe `FS.CLOSED(Unit)` or `FS.ERROR(Error)` on a distinct request. |
| `process.spawn(String executable, List<String> args) -> Child` | Start with independent piped stdin, stdout and stderr. `PROCESS.EXIT(ExitStatus)` or `PROCESS.ERROR(Error)` is the child's terminal observation. Arguments are literal values. |
| `process.kill(Child, String signal) -> Unit` | Request delivery of a supported signal by name. An immediate failure traps. Observe child exit independently. |
| `process.stdout(Child) -> ReadStream`, `process.stderr(Child) -> ReadStream` | Each returns the same handle on repeated access. The two pipes have distinct identities and independent EOF. |
| `process.end_input(Child, Bytes) -> Source<InputEvent>` | Submit a final write and close stdin. `INPUT.FINISHED(Unit)` or `INPUT.ERROR(Error)`. A second call traps. |

| `process.spawn_inherit(String executable, List<String> args) -> Child` | As `process.spawn`, but the child shares this process's standard input, output and error. Its stdout and stderr cannot be claimed (`process.stdout` traps). |
| `process.signal_number(String) -> Option<Int>` | The host's number for a supported signal name, for statuses such as 128 + N. |
| `process.cwd() -> String` | The current working directory. Failure traps with the libuv error name. |
| `fs.stat(File) -> Source<StatEvent>` | `STAT.DONE(FileInfo)` or `STAT.ERROR(Error)`. `FileInfo` is a record `size: Int, modified_ms: Int, mode: Int`: bytes, milliseconds since the epoch, and libuv's `st_mode`, whose last nine bits (`mode % 512`) are the permissions. Queued in order with the file's other operations. |
| `fs.chmod(File, Int mode) -> Source<FsEvent>` | Set the permissions, from 0 to 4095 (`uv_fs_fchmod`). `FS.DONE(Unit)` or `FS.ERROR(Error)`. Queued in order with the file's other operations. |
| `fs.unlink(String path) -> Source<FsEvent>`, `fs.rmdir(String path) -> Source<FsEvent>` | Remove a file, or an empty directory (`uv_fs_unlink`, `uv_fs_rmdir`). |
| `fs.mkdtemp(String template) -> Source<PathEvent>` | Make a directory that only its owner can use, and that nothing else has made (`uv_fs_mkdtemp`). The template's last six characters are `XXXXXX`, and `PATH.DONE(String)` has the path with others in their place; or `PATH.ERROR(Error)`. A path with a NUL in it traps, here and in `fs.open`. |
| `fs.reader(File) -> ReadStream`, `fs.writer(File) -> WriteStream` | The same handle seen as a stream: `stream.read` takes one chunk of credit at a time and `stream.write` completes whole. Operations stay in order with the file's others. Closing either closes the file. |

File operations in this table use the current offset. A host serializes implicit-offset reads and writes on one File in submission order and queues close after accepted requests. Separate opens have independent offsets. File read EOF corresponds to a zero-byte successful read. Process exit, each pipe's EOF, and stdin completion can arrive in different orders. Retrieving stdout or stderr transfers responsibility for closing that pipe to the guest. Closing the child releases unclaimed pipes. Claimed pipes remain readable after exit and child-handle close.

| Standard streams, signals and names | Result and events |
|---|---|
| `io.stdin() -> ReadStream`, `io.stdout() -> WriteStream`, `io.stderr() -> WriteStream` | The same handle on every call. Each wraps a duplicate of descriptor 0, 1 or 2, so closing it leaves the descriptor open. A terminal or pipe (or socket) is a native stream, whose pending read is abandoned when the program finishes; anything else, such as a regular file or `/dev/null`, uses the ordered file queue. A host restores the descriptors' flags when it exits. Lines from `print` and `eprint` are written synchronously and are not ordered with pending stream writes. |
| `signal.watch(String name) -> Signal` | `SIGNAL.RECEIVED(Unit)`, coalesced while one is queued. While a watch is open the signal is the program's to handle and no longer stops the runtime. SIGKILL and SIGSTOP cannot be watched. Close it to stop watching. |
| `dns.resolve(String host, Int port) -> Source<ResolveEvent>` | `RESOLVE.DONE(List<Endpoint>)`, every IPv4 and IPv6 address for a stream socket in resolver order, each with `port`; or `RESOLVE.ERROR(Error)` with codes such as `EAI_NONAME`. |

### Programs as commands

A program runs until its root task finishes, or until `exit` is called. The process status is then:

| Status | When |
|---|---|
| the argument of `exit` | the program called `exit(status)` |
| 0 | the root task finished and no task failed unobserved |
| 70 | a runtime fault: a trap that reached the root, an unobserved task failure, or a stall |
| 126 | the module (or a packed archive) could not be loaded or verified |
| 128 + N | SIGINT or SIGTERM (number N) stopped the program: every task was cancelled and cleanup ran. A second such signal ends the process at once. A signal that was ignored when the program started (`trap '' TERM`, or SIGINT in a shell's background job) stays ignored |
| 2 | the runtime's own usage error |

A program chooses its own statuses for usage errors (conventionally 2) and failed operations (conventionally 1). `program_name()` is the module's file name without its extension, or in a packed executable the applet that was selected (see [Packaging](Packaging.md)). `args()` never includes the runtime, the module path or a dispatcher's subcommand.

### Other libuv facilities

| Facility | Extension contract |
|---|---|
| DNS, random, filesystem metadata, directory batches, copy, sync, sendfile | Fresh typed success/error request sources. Copy temporary native results into owned values and clean up on every outcome. |
| Signals, fs events, stat polling, poll readiness, repeating timers | Typed notifications from source-capable handles. Publish a finite coalescing/drop policy. Readiness invites a nonblocking operation that may still report would-block. Filesystem change notices can omit a filename. |
| Pipes, TTYs, TCP/UDP configuration | Reuse stream capabilities where supported. IPC handle passing needs a typed transferred-handle event. Bind flags, multicast, terminal modes, socket options, and immediate partial I/O use explicit imports with platform availability. |
| Async wakeups and worker pool | A native async wake can coalesce. Keep message payloads in a separately bounded queue. A worker request accepts a registered native job or isolated worker entry and returns a result on the owning loop. |
| Loop phases, threads, allocator hooks, embedding, metrics, dynamic loading | A later coroutine can observe a phase. Exact prepare/check/idle semantics require a synchronous hook at that phase. Allocator callbacks, native locks, thread entry, loop-driving and embedding functions are privileged host interfaces. A guest cannot park inside a native callback that must return to libuv. |

Native cancellation is operation-specific. Disposing a DNS request or closing a handle drops observation as specified above. Native work may still complete and external side effects may already have occurred. A host that exposes cancellation separately must specify which operations accept it and which final event wins a completion race.

## Wire types and canonical packets

This section defines the default binary codec. A packet contains exactly one value of a schema known to both endpoints. The schema supplies the root type. The encoding has no magic, schema ID, field names, alignment padding, or implicit frame length. A datagram supplies its own boundary. A byte stream requires application framing before decoding.

`ENCODE T` pops one `T` and pushes `Bytes`. `DECODE T` pops one `Bytes` and pushes `Result<T, DecodeError>`. The verifier requires a wire schema for `T`. Decoding a malformed packet always yields `Err`. Encoding a valid value outside the mandatory limits below traps and exposes no partial packet. Implementations may compute the size first or use bounded growth.

### Schema construction

The built-in wire scalars are `Unit`, `Bool`, `Byte`, signed 64-bit `Int`, `String`, and `Bytes`. `Option<T>`, `Result<T,E>`, `List<T>` and positional tuples have wire schemas whenever all their arguments do. User records, enums, and newtypes opt in individually using `@wire`. Every component type must itself have a wire schema. Each enum variant must declare a unique explicit tag in the inclusive range 0 through 4,294,967,295. Variant declaration order has no effect on the tag. Record field order, variant payload field order, and their types are part of the protocol. Changing them requires agreement between endpoints. Maps, sets, handles, tasks, functions, and event sources have no wire schema. A `@wire` record or enum may contain itself when every type it reaches has a wire schema, as in `@wire record Node { value: Int; next: Option<Node> }`. Nothing in such a schema bounds a packet, so the depth limit below does: each `Node` and each `Option` is a level, and the longest chain that encodes is 32 nodes. A long sequence belongs in a `List`.

`@wire newtype Topic(String) where valid_topic` encodes its underlying string directly. The named predicate must be a total, pure, non-suspending function of type `fn(String) -> Bool`. `Topic.from(s)` returns `Some(Topic)` on success and `None` on failure. After decoding the underlying value, the decoder applies the same check before exposing a `Topic`. Failure yields `InvalidValue`. The packet examples below use a nonempty topic consisting of ASCII letters, ASCII digits, dot, underscore, or hyphen.

The `DecodeError` type is a non-wire enum with zero-field cases, in declaration order: `PacketTooLarge`, `UnexpectedEnd`, `InvalidVarint`, `InvalidTag`, `LimitExceeded`, `InvalidUtf8`, `InvalidValue`, `TrailingBytes`, `InvalidJson`, `JsonShape`, `InvalidBase64`. A runtime may attach diagnostic detail outside the enum value. JSON and binary decode calls return the same result type.

### Encodings

Unsigned integers in variable-length fields use canonical unsigned LEB128. Each byte contributes seven payload bits, least significant group first. The high bit announces another group. The shortest possible encoding is mandatory. The fifth byte of a u32 can be at most `0f`, the tenth byte of a u64 at most `01`. These final permitted bytes must terminate the number.

| Type | Octets, in wire order |
|---|---|
| `Unit` | Empty sequence. |
| `Bool` | One byte, `00` for false or `01` for true. |
| `Byte` | One octet of any value. |
| `Int` | Encode mathematical integer `n` as u64 LEB128 of `2*n` for nonnegative values, or `-2*n-1` for negative values. |
| `Bytes` | u32 LEB128 byte length followed by exactly that many octets. |
| `String` | Same length prefix as `Bytes`, then strict UTF-8 encoding of Unicode scalar values. Preserve the exact scalar sequence, including NUL. Apply no normalization. |
| `Option<T>` | One byte, `00` for None, or `01` followed by the Some payload. |
| `Result<T,E>` | One byte, `00` followed by the Ok payload, or `01` followed by the Err payload. |
| `List<T>` | u32 LEB128 element count followed by each element in order. |
| Tuple or record | Concatenate fields in positional or declaration order. |
| Enum | u32 LEB128 variant tag, then the selected variant's fields in declaration order. |
| Newtype | Encoding of its single underlying value. |

### Bounds and error order

The maximum packet size is 1,048,576 bytes. The maximum value depth is 64, counting the root as depth one. The maximum number of value nodes per packet is 1,048,576. Each scalar, container, record, enum, or newtype instance costs one node. Each present payload or field is a child. A string or byte string costs one node regardless of length. An enum tag, length prefix, or absent payload costs no extra nodes. The same bounds apply when encoding.

1. Reject an oversized input packet with `PacketTooLarge` before inspecting its contents.
2. Decode left to right. Reserve the root node, then reserve each aggregate's immediate child count from the remaining node budget before allocating storage or visiting those children. Check the child depth at that point if the count is positive. Exceeding either bound yields `LimitExceeded`. A reserved child is charged exactly once. This also bounds lists containing zero-byte elements.
3. A missing required octet yields `UnexpectedEnd`. For a prefixed byte sequence, check its declared length against the packet size bound first (`LimitExceeded`), then against the remaining input (`UnexpectedEnd`), before allocation. A varint with a redundant final zero group, excess high bits, or a continuation bit in its final permitted byte yields `InvalidVarint` as soon as detected.
4. An unknown enum, Bool, Option, or Result discriminant yields `InvalidTag`. A complete string with invalid UTF-8 yields `InvalidUtf8`. A rejected newtype value yields `InvalidValue`. Emit the first error reached under these rules.
5. After successfully decoding the root, any remaining byte yields `TrailingBytes`.

### Interoperability vectors

Hex groups are octets. For these vectors `Command` has variants `Subscribe(Topic) = 1`, `Publish(Topic,Bytes) = 2`, and `Unsubscribe(Topic) = 3`. `Reply.Message(Topic,Bytes) = 1`. The packet direction determines the root schema.

| Root | Packet in hex | Expected outcome |
|---|---|---|
| Command | `02 03 61 2e 62 03 00 ff 41` | Publish to `a.b` with payload `00 ff 41` (PUB). |
| Reply | `01 03 61 2e 62 03 00 ff 41` | Message on `a.b` carrying those same bytes (MSG). |
| Int | `01` | −1. |
| Int | `ff ff ff ff ff ff ff ff ff 01` | −9,223,372,036,854,775,808. |
| Command | `82 00` | InvalidVarint, overlong encoding of tag 2. |
| Command | `04` | Ping, a case without fields: the tag alone. |
| Command | `05` | InvalidTag. |
| Command | `02 00 00` | InvalidValue, empty topic. |
| Reply | `01 01 ff 00` | InvalidUtf8 in the topic. |
| Command | `02 01 61 02 ff` | UnexpectedEnd in the byte payload. |
| `List<Unit>` | `80 80 40` | LimitExceeded, 1,048,576 elements plus the root. |
| Command | `01 01 61 00` | TrailingBytes after Subscribe to `a`. |
| Node | `02 01 04 00` | `Node` as declared under schema construction: value 1, then a node with value 2 and no next. |
| Node | `02 01` × 32, then `02 00` | LimitExceeded: the 33rd node would be at depth 65. |

## JSON ADT encoding

The same `@wire` schema supports two explicit representations. `value.encode()` and `T.decode(bytes)` use the compact binary format. `value.encode_json() -> Bytes` emits UTF-8 JSON. `T.decode_json(bytes) -> Result<T,DecodeError>` reads one JSON packet of known root type. Selection is explicit at both endpoints. There is no content sniffing. The corresponding bytecodes are `ENCODE_JSON T` (0x2B, T → Bytes) and `DECODE_JSON T` (0x2C, Bytes → `Result<T,DecodeError>`). Their wire eligibility and verifier requirements match the binary instructions.

### Type mapping

| Type | JSON representation |
|---|---|
| Unit, Bool | `null`, or a JSON boolean, respectively. |
| Byte | A JSON number token containing `0` or a nonzero ASCII digit followed by zero or more ASCII digits. Require value at most 255. |
| Int | A JSON **string** containing `0` or an optional minus sign followed by a nonzero ASCII digit and zero or more ASCII digits. Require signed 64-bit range. This retains exact values in JSON implementations using floating-point numbers. |
| String | A string of Unicode scalar values. Preserve the exact sequence without normalization. |
| Bytes | A string containing standard RFC 4648 base64, using `A–Z a–z 0–9 + /` and required terminal `=` padding. The empty string represents empty bytes. |
| List, tuple | An array in element order. A wire tuple requires exactly its declared arity. |
| Record | An object with exactly the declared field names. Emit keys in declaration order. |
| Enum | Named by its case, the case-sensitive ASCII identifier; the case's field count decides the form. A case without fields is a JSON string of its name: `"Red"`. A case with one field is an object with one member, named for the case, whose value is the field itself: `{"Circle":"2"}`, even when that field is a record, tuple or Unit. A case with several fields is an object with one member whose value is an array of the fields in order: `{"Rect":["4","5"]}`. This is serde's externally tagged form. |
| Option, Result | Enums like any other. `None` is `"None"`; `Some`, `Ok` and `Err` have one field each. Thus `Some(())` is `{"Some":null}`, `Ok((a, b))` is `{"Ok":[a,b]}`, and `Some(Some(1))` is `{"Some":{"Some":"1"}}`. |
| Checked newtype | Encode the base value directly. Decode the base first, then apply the declared constructor predicate. Rejection yields `InvalidValue`. |

JSON refers to case and record-field names. Renaming a case breaks JSON compatibility even when its binary tag stays the same. Changing its numeric tag breaks compact binary compatibility even when its JSON name stays the same. Receivers accept record members in any order. Both representations depend on the order of variant payload fields. Adding an enum variant lets a newer decoder accept older packets; an older decoder returns InvalidTag if it receives the new case. Trailing binary fields and unexpected JSON members are errors. Peers that evolve an incompatible payload should introduce a new variant or negotiate a schema version.

### Canonical output and accepted input

Emit one UTF-8 JSON value without a BOM, whitespace between tokens, or a trailing newline. In strings escape quotation mark and backslash as `\"` and `\\`. Use `\b`, `\t`, `\n`, `\f`, and `\r` for their five control characters. For other scalars below U+0020 emit `\u00hh` with lowercase hex digits. Emit every other scalar directly, including slash. Use shortest unsigned decimal for Byte and the specified signed decimal string for Int.

A decoder accepts standard JSON whitespace (space, tab, CR, LF), object keys in any order, and equivalent legal escapes, including escaped slash. Combine an escaped high/low surrogate pair into one scalar. Reject lone or misordered surrogates. Compare member names after unescaping. Reject duplicate keys in every object, including escaped equivalents. Reject comments, BOM, trailing commas, and non-JSON literals. For base64, require length divisible by four, correct alphabet, exact padding, and zero unused pad bits. Reject whitespace inside the decoded base64 string.

### Limits and errors

Apply the compact codec's 1,048,576-byte packet limit, 64-level value depth and 1,048,576 value-node budget. Charge semantic nodes for the decoded type. Synthetic JSON wrapper objects, member names, field arrays and base64 characters consume packet bytes but do not add semantic nodes. Additionally cap JSON syntax at 128 nested open objects or arrays, charging one level before entering each container. Check the input byte bound before parsing, check syntax depth before pushing a parser frame, and enforce byte and node bounds before growing decoded collections. An encoder that exceeds a limit traps before exposing output.

Check packet size first (`PacketTooLarge`), then UTF-8 over the whole packet (`InvalidUtf8`). Scan the first JSON value left to right. Exceeding syntax depth yields `LimitExceeded`. Syntax errors, truncation, duplicate keys and invalid surrogate escapes yield `InvalidJson`. Non-whitespace after the complete value yields `TrailingBytes`. Then check the schema, applying semantic limits before allocating children. Wrong JSON kinds, wrong field sets and wrong arity yield `JsonShape`. For an enum, require a string or an object with exactly one member (`JsonShape`), then a known case name (`InvalidTag`), then the form the case's field count requires: no payload for a case without fields, a payload for one field, and an array of exactly the field count for several (`JsonShape`). Then decode the payload. Check record children in declaration order and array elements in index order. Out-of-range or disallowed numeric forms yield `InvalidValue`. Malformed base64 yields `InvalidBase64`. Numeric fields never require conversion through floating point.

### Vectors

| Root | JSON packet | Expected outcome |
|---|---|---|
| Command | `{"Publish":["a.b","AP9B"]}` | Same PUB as compact hex `02 03 61 2e 62 03 00 ff 41`. |
| Reply | `{"Message":["a.b","AP9B"]}` | Same MSG as compact hex `01 03 61 2e 62 03 00 ff 41`. |
| Command | `{"Publish":["news","aGk="]}` | Publish the two ASCII bytes of `hi` to topic `news`. |
| Int | `"-9223372036854775808"` | Minimum signed Int. |
| Byte | `1e0` | InvalidValue. |
| Bytes | `"AR=="` | InvalidBase64 due to nonzero pad bits. |
| `Option<Unit>` | `{ "Some" : null }` | Some(()). Re-encoding writes `{"Some":null}`. |
| `Option<Unit>` | `"None"` | None. |
| Command | `"Ping"` | Same Ping as compact hex `04`. |
| `Option<Unit>` | `{"None":[]}` | JsonShape: a case without fields is a bare string. |
| Command | `{"Publish":["a.b"]}` | JsonShape: Publish has two fields. |
| Command | `{"Subscribe":"a","Unsubscribe":"b"}` | JsonShape: a case is one member. |
| Node | `{"value":"1","next":{"Some":{"value":"2","next":"None"}}}` | Same two nodes as compact hex `02 01 04 00`. |
| Command | `{"Subscribe":""}` | InvalidValue from the Topic predicate. |
| Command | `{"Subscribe":"a","\u0053ubscribe":"b"}` | InvalidJson due to duplicate key. |

## Assembly

The assembler accepts one UTF-8 module. Each declaration, instruction or label occupies one line. Trim surrounding whitespace. Empty lines and lines whose first non-space character is `#` are comments. Identifiers used as symbolic locals, labels and function names follow the source identifier rule. Targets and locals can have the same spelling. Labels are scoped to one function.

### Module and symbol declarations

The following canonical text form can express every required section of a UVSB module. The headings and instruction syntax below suffice to assemble the examples independently of a particular source compiler.

* Begin with `.module 0.5`. Zero or more metadata lines follow, then function declarations and bodies, then exactly one `.entry name`. Metadata line order within each kind assigns indices in that section. Type declarations start at ID 6. References can point forward.
* `.type JSON-array` and `.import JSON-array` each define one entry of the corresponding binary section. Use the fields of that entry in binary order. A `V(X)` field is a JSON array, a tuple of fields is a JSON array, and an integer is a nonnegative decimal JSON integer. Write type tags as decimal integers in metadata. Write a type reference as its numeric ID. Write string-pool keys and names as JSON strings. Write a validator-function reference as its function name. The assembler interns strings, including instruction String constants, when building section 01. String-pool ordering does not affect program behavior.
* `.func mode name JSON-params -> R locals JSON-locals` opens a function. The mode is `fn`, `task` or `pure`. Params and locals are ordered arrays of `["name", typeID]` pairs. R is the numeric result type ID. Names are unique within that function. Parameters use the first local slots. End the body with `.end`. Function order assigns section 04/05 indices.
* There is exactly one definition per function name. `.entry` refers to the zero-argument Unit task. Public assembly uses symbolic labels ending with a colon on a line by themselves. The assembler resolves a label to the next emitted instruction. A referenced label at the end of a body is invalid.
* Instruction mnemonics are those in the binary catalog. Operand order is the binary order. Plain integer operands are decimal. Local, function and jump references also accept their corresponding symbols. `STRING` takes a JSON string literal, `BYTES` takes a quoted even-length hexadecimal string, and `BOOL` takes 0 or 1. `CONST` with a scalar source literal is an alias for the Unit, Bool, Int, String or Bytes load of the corresponding type; spell an explicit Byte as `BYTE n`. `SWITCH typeID target0 target1 …` supplies one label per case. `SELECT typeID other case:target …` supplies a label for the cases it does not list, and then each case it does with its label. `AWAIT import target0 target1 …` supplies one label per event kind of the request. `IADDI n` and `INC local n` take a decimal integer. A vector operand's count is inferred from its entries.
* `UV i`, `NATIVE i` and `AWAIT i` use an import index. A unique import of the correct kind may be written by its key. When a key is overloaded, use its index. Inside a function, `.cleanup START END HANDLER` and `.masked START END` add an entry to its cleanup or masked ranges, by label; `END` may label the end of the body. `FIELD` and `CASE` use numeric field and variant ordinals.

For example, this complete module prints one line. In its import declaration the values are import kind, stable key, parameter type IDs, result type ID and purity flag. String has ID 4 and Unit has ID 0.

```uva
.module 0.5
.import [0,"core.print",[4],0,0]
.func task main [] -> 0 locals []
  CONST "hello"
  NATIVE core.print
  RET
.end
.entry main
```

### Wait tables and expression lowering

The canonical form is `WAIT_EVENT local:kind:target …`. Local is a slot number or a symbolic local. Kind is either the case ordinal in the source's event set or its case name, resolved with the declared type of that local. Surround a multi-line table with `WAIT_EVENT [` and a separate closing `]`. A named arm is `local Kind -> target`. There is one named arm per line. A single arm can also appear directly after `WAIT_EVENT`.

Both spellings assemble to the same instruction. A wait reads its sources from locals. Both operand stacks are empty when it runs. A jump back to the table reads all current sources again. Empty tables, malformed arms, duplicate labels and unknown kinds are errors. Static checks on local types may be completed by the bytecode verifier.

A compiler assigns stack temporaries or local slots before introducing control flow. It picks each stack instruction by the type of the value: `GET`, `SET`, `DROP`, `DUP`, `FIELD`, `LIST_AT` and `RET` for a scalar, and their `R` forms for a reference. A value-producing wait has one landing block per arm; each bound field starts with `SET`, each discarded field with `DROP`. Each value-producing arm branches to a join with the same result type and stack prefix. A wait or a call to a task that sits inside a larger expression first moves the operands already pushed into locals, and pushes them back afterwards. A wait as a statement needs none of this. A return, break or continue in an expression discards any temporaries down to the destination's stack height. A source `defer` compiles to its evaluated arguments stored in fresh locals. Each normal exit from the block (its end, `break`, `continue` or `return`) is preceded by the pending calls, innermost block first, loading those locals; the instructions that run them are a masked range. Each block with defers also has a landing pad that runs them in reverse order and ends in `RESUME`. Every instruction after a registration, up to where the block's calls have run, is in a cleanup range whose handler is the pad entry for the calls still pending, and the pad's own calls are covered by the entries for the calls after them, so that a failing deferred call runs no call twice. A source call in statement position discards its result, including a spawned task handle. Literal array construction, collection methods and pure predicates use the linked core operations. Algebraic pattern matching tests cases with `SWITCH`, or `SELECT` where the arms name only some, which leaves the selected case's fields on the stack. A comparison with a case that has no fields, such as `x == None`, compiles to `IS`, which makes no value to compare with. A request bound by `let` and followed directly by a wait on every one of its event kinds, with no other use of the binding, compiles to one `AWAIT`. A compiler may emit the fused instructions in place of the sequences they stand for.

### Compatibility with prototype programs

The existing `.uvm` scripts use an inferred single program with shared labels, dynamically typed locals and a shorter instruction vocabulary. Prototype `SPAWN label` transfers one stack value to the child and pushes no task handle. Prototype `RET` ends that coroutine. They are **legacy assembly**, and their files can be executed with the prototype runner. Migration gives each spawned body its own typed signature, stores parameters in locals, emits `SPAWN function` followed by `DROP` where appropriate, supplies a typed result at every `RET`, and declares the imports. Instructions such as prototype `PRINT`, `ARG` and arithmetic with JavaScript values require explicit typed lowering. Named and numbered wait tables keep the selection behavior described above.

## Binary bytecode

### UVSB 0.5 module format

A module contains one typed stack program. Its first six bytes are `55 56 53 42 00 05` (ASCII `UVSB`, major 0, minor 5). A 0.5 reader requires this exact version. A file may hold one line that starts with `#!` before the module, so that a system can run it as a command. The line ends at the first newline, is not part of the module, and is skipped by whatever opens the file. The executable module format, the compact wire packet format, and JSON have independent framing rules. The assembly in the prototype is a separate input format. An implementation can translate verified instructions into register operations internally.

`b` is an unsigned octet, `u` is unsigned LEB128 of a u32, and `i` is signed LEB128 of an i64. For unsigned LEB128, accumulate the low seven bits of each octet in successive seven-bit groups until the continuation bit clears. For signed LEB128, sign-extend from bit 6 of the final group. Use the shortest representation. For example, module instruction `INT -1` has bytes `03 7f`; the compact wire value −1 has bytes `01`. Reject overflow, stray high bits, truncation and overlong encodings. `V(X)` is a `u` count followed by that many X values. `blob` is `V(b)`. Each table index, count, length, local slot, field ordinal, case ordinal, event kind and branch target below is a `u`. Indices and ordinals start at zero. All byte lengths exclude their own encoding. Check all additions, allocations and spans before use.

The header is followed by these sections, once each, in this order. A section is its one-byte ID, a `u` byte length, and exactly that many payload bytes. References can point forward. Reject unknown or duplicate sections, trailing bytes, bad references and unconsumed section bytes. Reject reserved type tags, unknown opcodes, invalid flags, out-of-range or wrongly typed operands, and invalid definition modes. Diagnostic text is implementation-defined. A host may refuse an otherwise valid module exceeding a documented memory or execution limit.

| ID | Payload | Meaning |
|---|---|---|
| 01 | `V(blob)` | String pool. Each blob must be well-formed UTF-8. Values preserve their Unicode scalar sequences. |
| 02 | `V(type_def)` | Concrete types in addition to the six implicit primitive IDs. |
| 03 | `V(import)` | Concrete native and UV operation imports. |
| 04 | `V(function)` | Function/task declarations, signatures and additional local types. |
| 05 | `V(body)` | One instruction block per declaration, in declaration order. |
| 06 | `function_index` | Entry task. Its signature must be `() -> Unit`. |

In the following encodings, `name` and `key` reference the string pool, and `T` references the concrete type table. Names and linkage keys must be nonempty. Record field and enum case names use the source identifier grammar, with case names starting with an uppercase ASCII letter. The reserved module keys have their prescribed layouts, including names, arity and declaration order. Keys compare by exact UTF-8 bytes, case sensitively. Nominal definitions use qualified stable keys to distinguish independently declared types. The compiler resolves source names, import aliases, labels and overloads before emission. There are no dynamically looked-up field names, instructions or function names in a body.

### Concrete types

IDs 0 through 5 permanently denote `Unit, Bool, Byte, Int, String, Bytes`, respectively. Entry `n` of section 02 has ID `6+n`. `Byte` is 0 through 255. `Int` is signed 64-bit. `Bytes` is an immutable octet sequence. The first byte of a type definition selects the following payload. Binary section IDs, type tags and opcodes in tables are hexadecimal. Assembly numeric IDs and metadata integers are decimal.

| Tag | Payload | Meaning |
|---|---|---|
| 10 | `key flags:b V(field)` | Nominal record. `field = name T`. Field order is declaration order. |
| 11 | `key flags:b V(case)` | Nominal enum. `case = name wire_tag:u V(field:T)`. Case order is declaration order. |
| 12 | `key flags:b base:T validator:function_index` | Nominal refinement over String, with a checked constructor. |
| 13 | `key` | Opaque nominal host type, for example a timer or a TCP stream. |
| 14 | `T` | `Option<T>`. |
| 15 | `T T` | `Result<Ok,Err>`. |
| 16 | `T` | `List<T>`. |
| 17 | `T T` | `Map<K,V>`. |
| 18 | `T` | `Set<T>`. |
| 19 | `T` | `Task<T>`. |
| 1A | `T` | `Source<E>`, with E the concrete event enum for this source. |
| 1B | `V(T)` | Structural immutable tuple, at least two fields. Field names are implicit positional ordinals. |
| 1C | `T` | `Array<T>`. |
| 1D | `key V(field)` | Nominal object. `field = name T mut:b`, where `mut` is 1 for a field that `PUT` may change and 0 for one it may not. Field order is declaration order. |

Bit 0 of `flags` requests `@wire`. All other bits must be zero. Apply the wire eligibility rules to the entire transitive schema. Require a distinct explicit wire tag for each case of a wire enum, subject to the wire profile's bounds. For an ordinary enum without wire tags, the compiler writes declaration ordinals as its tags. Reject a module declaring an ordinary enum with other tag values. Bytecode `CASE` and `SWITCH` always use declaration ordinals. Reordering enum declarations can change switch tables while a schema retains the same explicit wire tags.

The verifier enforces key eligibility for Map/Set, wire eligibility for all four codec instructions, and a source enum as E for `Source<E>`. Validate type declarations even when they are unused. All standard types named in an instruction, including the host event sets, must match their reserved descriptors. Primitive ID 4 is the only valid base ID for a refinement. Require unique nominal keys within the module across definition kinds, unique names within each record, object and enum, and at least one case per enum. A record, an object, a tuple or a case has at most 64 fields. A record, an object or an enum may refer to itself, directly or through other entries, and an entry may refer to a later one. Every cycle of references in the type table must pass through a record, an object or an enum; reject one that does not, such as an `Option` of itself. A record, object or enum on such a cycle is recursive: treat it, and any type holding it, as ineligible as a Map or Set key. It is eligible for a wire schema when it requests `@wire` and every type it reaches is eligible, counting a recursive type met again inside itself as eligible. A reserved host type is never recursive. `core.equal` on a recursive type must not use native stack in proportion to the depth of its operands. Intern concrete structural types by constructor and operand types, including tuple order. Emit each distinct structural type once. A nominal type compares by its key; linking also checks the associated kind and declaration against any manifest using that key. A module cannot redefine an imported host handle as an ordinary record. Record layout, case names/order, wire tags, fields, refinement base and trusted refinement identity must agree where declarations cross a host boundary. A host requiring a refinement may accept a trusted module validator or supply its own checked conversion at the boundary.

Every enum case lists its field types in source order. `CASE` pops exactly those values, and `SWITCH` and `SELECT` push them, so no tuple or Unit is introduced to carry them. A case with zero fields carries nothing. A field can itself be Unit or a pair; a pair such as `(Bytes, Bytes)` is one field holding a two-field tuple and uses ordinals 0 and 1. Codecs see the declared fields directly. `Option<T>` has cases `None, Some(T)`. `Result<T,E>` has cases `Ok(T), Err(E)`, in that order. Include instantiated types referenced implicitly by an instruction, including `Task<T>` for SPAWN, `Option<R>` for REFINE and `Result<T,DecodeError>` for either decoder.

### Linking

An `import` is `kind:b key V(T) result:T pure:b`. Kind 0 is a synchronous native operation, including standard imports with stable keys such as `core.list.get`. Kind 1 is a UV operation, with keys such as `tcp.listen` and `stream.read`. The purity byte is 0 or 1. It must match the host declaration. A UV import has purity 0. The core observation operations `core.print`, `core.log` and `core.args`, all Array, Map and Set operations, indexing Bytes, and `core.equal` on types containing references have purity 0. Other required core imports on immutable data have purity 1. Allocating an immutable result is permitted in a pure import. Overload purity is fixed at link time. A validator may never acquire shared mutable state. An operation returns one value, which can be Unit, a typed request source or a typed result. UV invocation returns after submitting work or performing its immediate operation. A later completion is delivered through the specific source and event in the operation catalog. Submitting an operation twice creates two requests if its catalog entry specifies request identity.

A linker resolves by kind, exact stable key and the entire concrete signature. It may instantiate a documented host overload or generic, such as `stream.read` for each supported concrete stream type. The exported contract determines which instantiations exist. Resolve each entry before running guest code. Reject a missing operation, mismatched purity or duplicate identical import. The host checks values it produces against its linked contract. Opaque handle tags and layout remain private to the host.

Events need no table of their own. The event set of a source follows from its type, and a kind is a case ordinal in that set. `Source<E>` uses the cases of E. `Task<T>` has the kinds `Done(T)` and `Error(Error)`, in that order. The source-capable opaque handles use the reserved enums `uv.TimerEvent` for Timer, `uv.ListenerEvent` for TcpListener, `uv.UdpEvent` for UdpSocket and `uv.ProcessEvent` for Child, with cases in the order listed for their interfaces. An event is selected by both source identity and kind.

A `function` is `name mode:b V(param:T) result:T V(extra_local:T)`. Mode 0 is an ordinary fn, mode 1 a task, mode 2 a pure validator/helper fn. A `body` is `V(instruction) V(cleanup) V(masked)` with a positive instruction count. A `cleanup` is `start end handler`, instruction ordinals: a trap or cancellation at an instruction from `start` up to but not including `end` continues at `handler`. A `masked` range is `start end`: cancellation waits while the frame is at one of those instructions. Each list is ordered, its ranges nonempty and disjoint, and a handler follows its range (`end ≤ handler`), so unwinding only moves forward through a body. A mode-2 function has no cleanup ranges. The function index refers to the corresponding body. The first instruction is ordinal 0. Parameters occupy the first local slots, in declaration order. Additional locals start uninitialized. Every call has new locals and initially empty operand stacks. Names are diagnostic and are never used for overload resolution inside the VM.

### Instruction encoding

An instruction starts with its one-byte opcode, followed by exactly the operands listed. Each frame has **two operand stacks**. Unit, Bool, Byte, Int and every plain enum, one none of whose cases has a field, are *scalars* and live on the scalar stack. A plain enum's value is the ordinal of its case, and not a wire tag. Every other value is a *reference* to a heap value or a host object and lives on the reference stack. String and Bytes are scalars of the wire format but references here. An instruction takes each operand from the stack of its type and pushes each result on the stack of its type. The order between a scalar and a reference is therefore never observable; only the order within one stack is. No run-time value carries a type tag, and a collector finds every live reference of a frame on its reference stack and in its reference locals. A reference local is live at a frame's position only if some path from there, including a trap's path to its cleanup handler, reads it before writing it. A collector must not treat a dead local as a root, so a value a body is done with does not outlive its last use: a handle held only by a dead local is closed like any other unreachable handle.

`S · a · b` denotes the operands of an instruction with b pushed last. Arguments are pushed left to right. Unless otherwise stated, an instruction pops its inputs, pushes its outputs and advances to the next ordinal. Instructions preserve everything beneath their operands, except RET/FAIL on termination. A void result is the value Unit. The VM checks that its runnable coroutines, call frames, cleanup arguments and pending operation payloads retain all live references.

| Code | Instruction and encoded operands | Typed effect or behavior |
|---|---|---|
| 00 | `UNIT` | Push Unit. |
| 01 | `BOOL b` | Push false (0) or true (1); reject other bytes. |
| 02 | `BYTE b` | Push a Byte. |
| 03 | `INT i` | Push an Int. |
| 04, 05 | `STRING name`, `BYTES blob` | Push a pool string (empty allowed here) or literal immutable Bytes. |
| 06, 07 | `GET local`, `SET local` | Copy an initialized scalar local to the stack, or pop its declared type and assign it. |
| 08, 09, 0A | `DROP`, `DUP`, `SWAP` | Discard the top scalar, copy it, or exchange the top two scalars. |
| 0B–0F | `GETR local`, `SETR local`, `DROPR`, `DUPR`, `SWAPR` | The same five for a reference local and the reference stack. Copying a handle preserves its identity. |
| 10–14 | `IADD, ISUB, IMUL, IDIV, IREM` | Pop Int a, Int b, push Int. Compute in mathematical integers and trap on an out-of-range result or zero divisor. Division truncates toward zero. Remainder is `a − trunc(a/b) × b`, so `MIN % -1` is zero. |
| 15 | `NOT` | Bool → Bool. |
| 18–1B | `ILT, IGT, ILE, IGE` | Int a, Int b → Bool for `a < b`, `a > b`, `a <= b` and `a >= b`. |
| 1C–1F | `BLT, BGT, BLE, BGE` | The same four comparisons on Byte. |
| 20 | `EQ` | T, T → Bool for one scalar type T other than Unit. |
| 23 | `EQ_BYTES` | T, T → Bool where both operands are String, both are Bytes or both are the same String refinement. Compare the bytes. Unit and structural equality use `core.equal`. |
| 28–2A | `JMP target`, `JTRUE target`, `JFALSE target` | Jump unconditionally, or consume a Bool and jump on the named condition, otherwise fall through. |
| 2B | `SWITCH T V(target)` | Pop T (enum/Option/Result), select target at its case ordinal and push that case's fields there in declaration order. Exactly one target per case; no fallthrough. |
| 2C | `SELECT T target V(arm)` | An arm is `case target`. Pop T (enum/Option/Result). For a listed case, push its fields there as SWITCH does. For any other, continue at the first target and push nothing. The arms list some of the cases, but not all, in ascending order. |
| 30 | `RECORD T` | Pop all field values in declaration order (last on top) and push one new record, object or tuple of type T. |
| 31 | `FIELD T ordinal` | Pop a T record, object or tuple and push its scalar field. |
| 32 | `CASE T ordinal` | Pop the case's fields in declaration order (last on top) and push its tagged enum/Option/Result value, on the scalar stack for a plain enum. An empty case pops nothing. |
| 33 | `LIST_LEN` | `List<T>` → Int. |
| 34 | `LIST_AT` | `List<T>`, Int → T for a scalar T. Trap with `IndexOutOfRange` on a negative or past-end index. |
| 35, 36 | `FIELDR T ordinal`, `LIST_ATR` | FIELD and LIST_AT for a reference field or element. |
| 37 | `IS T ordinal` | Pop T (enum/Option/Result) → Bool: whether it holds that case, whatever its fields. |
| 38, 39 | `REFINE R`, `BASE R` | For refinement R, validate the base String and push `Some(R)` or `None`; erase R to its base String, respectively. |
| 3A, 3B | `ENCODE T`, `DECODE T` | For a permitted wire root T, T → Bytes or Bytes → `Result<T,DecodeError>`, using the versioned wire rules. DECODE requires one complete value and verifies refinements before constructing it. |
| 3C, 3D | `ENCODE_JSON T`, `DECODE_JSON T` | T → Bytes or Bytes → `Result<T,DecodeError>` using the JSON codec and the same eligible schema. |
| 3E, 3F | `PUT T ordinal`, `PUTR T ordinal` | Pop a value, then an object of type T, and give that field of the object the value. The field must be declared `mut`. PUT is for a scalar field, PUTR for a reference. |
| 40 | `CALL f` | Pop f's arguments, run f on this coroutine, and push its declared return value. A task may CALL another task; nothing but the arguments may be on the stacks, and suspension preserves both frames. |
| 41 | `SPAWN f` | Pop task f's arguments, start a new runnable coroutine with initialized parameters, and push its `Task<result>` handle. |
| 42 | `RET` | The operand stacks must contain exactly one value, a scalar of this frame's result type, including Unit. Return the value. |
| 43 | `FAIL` | Pop a String diagnostic and raise a task trap. |
| 44 | `RESUME` | End a landing pad: continue unwinding the failure that entered it, at this instruction's own cleanup handler if it has one, otherwise in the caller. Valid only in cleanup code, with empty stacks. |
| 46 | `CANCEL` | Consume a `Task<T>`, request cancellation and push Unit. Task terminal behavior follows the scheduler contract. |
| 47, 48 | `UV import`, `NATIVE import` | Pop concrete arguments and push the one declared result. Require import kind 1 or 0, respectively. |
| 49 | `WAIT_EVENT V(arm)` | An arm is `local kind target`. Each local holds an event source and kind is a case ordinal in its event set. The operand stacks must be empty. Take exactly one selected edge, carrying exactly the fields of its kind. |
| 4A | `RETR` | RET for a reference result. |
| 4B | `AWAIT import V(target)` | For a UV import that returns `Source<E>`, with one target per case of E. Pop the arguments, which must be all that the stacks hold, submit the operation and wait for the event of its request. Continue at the target of that kind with its fields. This is `UV` followed by a WAIT_EVENT on every kind of the result, without the result becoming a value. |
| 50, 51 | `TEE local`, `TEER local` | Assign the top scalar or reference to the local and leave it on the stack: `SET x`, `GET x`. |
| 52 | `IADDI i` | Int → Int, adding the constant: `INT i`, `IADD`. |
| 53 | `INC local i` | Add the constant to an initialized Int local: `GET x`, `INT i`, `IADD`, `SET x`. |
| 54 | `RET_UNIT` | `UNIT`, `RET` with empty stacks. |
| 58–5D | `JILT, JIGT, JILE, JIGE, JEQ, JNE target` | Pop a, b and jump when `a < b`, `a > b`, `a <= b`, `a >= b`, `a == b` or `a != b`; otherwise fall through. The first four take Ints. The last two take what `EQ` does. |

Codes 50 and above are fused forms. Each behaves exactly like the sequence in its row, including traps, so a compiler may use either spelling and a VM implements one handler per code.

Standard native functions cover operations such as list construction and indexing, map/set operations, string/byte operations and Byte/Int conversion. Their signatures, mutability and failure modes are fixed by the standard library catalog. Each use assembles to NATIVE with an explicitly instantiated section 03 entry. For an empty list literal, source type inference or a local annotation must supply its element type before emission.

For WAIT_EVENT, require empty operand stacks, a nonempty arm table, every named local initialized and of a source type, every kind in range for its local's event set, and distinct encoded (local,kind) pairs. The instruction reads its sources from the locals. The edge for arm a carries exactly `fields(a)`. Each target is an instruction ordinal in the same body. Distinct locals can alias at run time. Check actual (source identity, kind) pairs for duplicates and registration conflicts before committing a wait; registration failure removes only arms installed by this attempt. The same holds for AWAIT and for a CALL to a task once their arguments are popped, so a task only ever suspends with empty operand stacks in every one of its frames: a parked continuation is its frames' locals and resume points, all armed sources and the wait registration, retained until resolution or cancellation. Delivery pushes the fields, sets the PC to the selected target and schedules the coroutine. Selection, close, cancellation and observation of terminal tasks follow the scheduler rules.

### Verification and execution constraints

First decode all sections and instruction operands, validate all declarations, and resolve all referenced concrete types, functions and imports. Validate even a branch target that a constant condition could make unreachable. Local, function and import arities are exact. No instruction can synthesize a host handle, refine a value by a cast, or unwrap a sum payload without selecting its tag. Conditional fallthrough is an edge. Reachable fallthrough beyond the last instruction is invalid.

Verify each body with a forward worklist from `(entry, empty stacks, parameters initialized)`. Track the exact ordered types of both stacks and a bitset of definitely initialized locals. Every instruction with a scalar and a reference form must be the form its operand type calls for. Each instruction checks its local preconditions and propagates its output state. All predecessors of a target must agree on stack height and every stack type. Intersect their initialized bitsets and revisit successors whenever an intersection shrinks. SWITCH, SELECT, WAIT_EVENT and AWAIT propagate per-edge field types. Two arms with different fields need distinct landing blocks, which can consume the fields and jump to a common continuation. Require every body instruction to be reachable under these rules. The resulting maximum stack depth per frame is known before execution.

Tracking a set of locals for each instruction costs a function's length times the number of its locals, so a VM may refuse a module whose bodies would cost more to verify than a limit it documents. Nothing else about verifying a module should cost more than in proportion to its size: a verifier should keep one copy of an operand stack's contents however many instructions share them, and should follow a chain of types or of calls without recursing along it.

Only task bodies may issue WAIT_EVENT, AWAIT, SPAWN, CANCEL or CALL a task. A non-task fn can call other non-task fns and perform synchronous imports, including UV submission returning a source.

When an instruction traps, or a task is cancelled, the VM looks up the frame's position in its cleanup ranges: the instruction that trapped; for a parked task, its wait; for a preempted one, the instruction it would run next; for a caller, its CALL. If a range covers it, the frame's operand stacks are emptied and execution continues at the handler, with the failure held. Otherwise the frame is discarded and its caller is examined in the same way. The first failure is the task's; one raised by cleanup code while it unwinds is a secondary diagnostic, and unwinding continues from where it was raised. The verifier treats each handler as a branch target reached from every instruction its range covers, with empty stacks and the locals defined at all of them, and marks the code reachable from handlers as **cleanup code**, which must not join ordinary code. Cleanup code may not RET, WAIT_EVENT, AWAIT, SPAWN, CANCEL or CALL a task, and only cleanup code may RESUME. A masked range may not suspend. Cancellation is masked while a task is unwinding or any of its frames is in a masked range; a cancellation that arrives meanwhile is delivered at the task's next scheduling boundary or wait. A deferred call can synchronously initiate handle close; the host retains underlying storage through native completion.

A refinement validator must have mode 2 with signature `(String) -> Bool`. Its transitive guest calls must form an acyclic graph of mode-2 functions with immutable value arguments/results/locals; native calls require linker-certified pure, total imports on immutable values. Source validators use finite iteration over immutable inputs. A mode-2 body can call only other mode-2 functions and certified pure imports. Disallow UV, impure imports, SPAWN, CANCEL, WAIT_EVENT, AWAIT, RESUME, cleanup ranges, FAIL and codec/refinement reentry in mode 2. A pure computation can use local variables, loops and checked arithmetic. A VM loading externally supplied bytecode must enforce a finite validation work limit or prove that all validator loops and their callees terminate within a configured bound. Meter backedges, nested calls and the work of pure native operations, including validator invocations by either decoder. Exhaustion unwinds cleanly. A budget is a VM resource bound. It cannot change whether a successfully evaluated wire value is valid. Validator false means a value failed refinement. Exhausting the validation budget or trapping is a VM failure, distinct from returning false. Implementations must account for allocations and execution limits without accepting truncated or unverified values.

A complete minimal module follows. Each row below is hexadecimal and comments begin with a hash. Its entry task pushes Unit and returns it.

```text
55 56 53 42 00 05                 # UVSB, version 0.5
01 06 01 04 6D 61 69 6E           # one pool string "main"
02 01 00                          # no additional types
03 01 00                          # no imports
04 06 01 00 01 00 00 00           # main, task, (), Unit, no extra locals
05 06 01 02 00 42 00 00           # one body: UNIT RET, no cleanup or masked ranges
06 01 00                          # entry function 0
```

## Worked programs

Each program below is a separate source module. Their `main` tasks are independent entry points. Local types follow from the function signatures, event payloads, and enum constructors.

### TCP echo

```uvs
task main() -> Unit {
  let listener = tcp.listen("127.0.0.1", 1337, 128)
  defer listener.close()

  wait {
    listener.Ready => {}
    listener.Error(err) => { log(err); return }
  }
  loop {
    let peer = wait {
      listener.Connection(client) => client
      listener.Error(err) => { log(err); return }
    }
    spawn echo(peer)
  }
}

task echo(peer: TcpStream) -> Unit {
  defer peer.close()
  loop {
    let read = peer.read()
    let bytes = wait {
      read.Data(chunk) => chunk
      read.Eof => break
      read.Error(err) => { log(err); return }
    }
    let write = peer.write(bytes)
    wait {
      write.Done => {}
      write.Error(err) => { log(err); return }
    }
  }

  let shutdown = peer.shutdown()
  wait {
    shutdown.Done => {}
    shutdown.Error(err) => { log(err) }
  }
}
```

The listener retains ownership of each queued connection until an accept arm receives it. The spawned task then keeps the peer alive. Each peer waits for write completion before requesting its next chunk. On EOF it half-closes its write side and waits for that operation. Its deferred close also runs on read errors, write errors, or task cancellation.

### UDP publish/subscribe

The server keys subscriptions by topic and sending endpoint. Repeated Subscribe packets from the same endpoint are idempotent. A Publish forwards the original payload bytes to each endpoint in the topic's membership snapshot, including the sender if subscribed. A send failure affects only that destination. UDP delivery remains best effort.

```uvs
fn valid_topic(s: String) -> Bool {
  if s.is_empty() { return false }
  for b in s.bytes().to_list() {
    if !byte.is_ascii_alnum(b) && !b"._-".contains(b) { return false }
  }
  true
}

@wire newtype Topic(String) where valid_topic

@wire enum Command {
  Subscribe(Topic) = 1
  Publish(Topic, Bytes) = 2
  Unsubscribe(Topic) = 3
  Ping = 4
}

@wire enum Reply {
  Message(Topic, Bytes) = 1
  Pong = 2
}

task main() -> Unit {
  let socket = udp.bind(endpoint.parse("127.0.0.1", 9000))
  defer socket.close()
  let members = Map<Topic, Set<Endpoint>>.new()

  loop {
    let packet = wait {
      socket.Datagram(packet) => packet
      socket.Overflow => continue
      socket.Error(err) => { log(err); return }
    }
    if packet.truncated { continue }

    match Command.decode(packet.bytes) {
      Err(_) => continue
      Ok(Subscribe(topic)) => {
        match members.get(topic) {
          Some(group) => { group.insert(packet.from) }
          None => {
            let group = Set<Endpoint>.new()
            group.insert(packet.from)
            members.set(topic, group)
          }
        }
      }
      Ok(Unsubscribe(topic)) => {
        match members.get(topic) {
          None => {}
          Some(group) => {
            group.remove(packet.from)
            if group.is_empty() { members.remove(topic) }
          }
        }
      }
      Ok(Ping) => {
        let send = socket.send(packet.from, Reply.Pong.encode())
        wait {
          send.Done => {}
          send.Error(err) => { log(err) }
        }
      }
      Ok(Publish(topic, body)) => {
        match members.get(topic) {
          None => {}
          Some(group) => {
            let message = Reply.Message(topic, body).encode()
            for destination in group.values() {
              let send = socket.send(destination, message)
              wait {
                send.Done => {}
                send.Error(err) => { log(err) }
              }
            }
          }
        }
      }
    }
  }
}
```

A `Ping` from any client is answered with a `Pong`. One task owns the membership map. It processes packets in delivery order, encoding each outgoing message once and sharing the immutable bytes across send requests. While a send is pending, the receive adapter applies its documented queue and overflow policy. The topic predicate runs on both construction and decoding. A malformed or truncated packet cannot change membership.

### Reading a wait at each level

In a task with locals `interval` and `deadline`, both of type `Timer`, this expression produces a `Bool`.

```uvs
let expired = wait {
  interval.Tick => false
  deadline.Tick => true
}
```

The assembler version names the locals. `Tick` has no fields, so both targets enter with nothing to discard and push their result.

```uva
WAIT_EVENT [
  interval Tick -> tick
  deadline Tick -> expired_tick
]
tick:
  CONST false
  JMP save
expired_tick:
  CONST true
save:
  SET expired
```

The table is one instruction, which can also be written on one line. A wait runs with empty operand stacks. Either target enters with nothing on them, the join point receives one `Bool`, and assigning the result leaves them empty again.

```uva
WAIT_EVENT interval:Tick:tick deadline:Tick:expired_tick
```

### Behavioral conformance cases

| Setup | Required observation |
|---|---|
| Arm a wait for `(A, Data)` and `(B, Eof)`. Publish `(A, Eof)`, then `(B, Data)`. | The task remains parked. Publishing `(B, Eof)` resumes it exactly once. The unlisted events remain eligible for matching consumers. |
| Queue a tick on the deadline, then one on the interval. Execute the two-timer table above. | `expired` becomes true on the first wait. The queued interval tick is still available when the table executes again. |
| Leave one TCP client idle while a second sends binary data and half-closes its write side. | The second client receives the same octets in order followed by EOF. The first can subsequently send and receive an independent echo. |
| A subscribes to topic `a.b` twice, B subscribes once, and C publishes payload `00 ff 41`. | With successful local delivery, A and B each receive one Reply.Message carrying those three bytes. C receives none. After A unsubscribes, another publish schedules a send only to B. |
| Deliver a truncated datagram containing a syntactically valid Subscribe prefix. Deliver a second packet with trailing bytes, then an unknown command tag. | All are discarded. A later publish behaves as it would with the preexisting membership. |
| A parent exits while its descendant still holds the parent's stderr pipe. | A wait that continues to list the consumed exit arm can still receive data and EOF on the pipe. Collecting both observations does not require a prescribed exit/EOF ordering. |

## Conformance

A conforming **source compiler** accepts the grammar and type/effect rules and emits modules that pass verification. A conforming **VM** rejects a malformed or unlinked module before executing its entry task. It implements the instruction, scheduling, cleanup and event contracts. A **core runtime** supplies the required host operations on supported platforms and documents limits. Extension operations are linked by signature and require an explicit provider. Protocol interoperability can be tested independently of either a compiler or a libuv backend.

Useful negative tests include a branch into another procedure, a jump past the final instruction, an uninitialized local at a control-flow join, a bytecode wait for a process event on a timer, a branch join with mismatched payload types, a wait in cleanup code, RESUME in ordinary code, and a landing pad that reads a local not defined throughout its range. All must be rejected before execution. A table whose differently named source locals alias the same source and kind must fail at runtime without consuming the queued payload. A deferred close must run once on each of normal return, early return, task failure, and cancellation while parked. Closing or cancelling during a write must leave its native buffer live until the backend releases it.

Use the minimal module and codec vectors in this document as independent conformance fixtures. An implementation should also round-trip nested wire values and assert rejection of unknown tags, invalid validated values, excessive lengths and trailing input. Decode limits apply before allocation proportional to an untrusted declared length. For JSON, additionally test key reordering, an escaped duplicate key, Some(()) versus None, full-range signed integers, malformed base64 padding and equivalent Unicode escapes. Wire encoders can run without a libuv loop.

### Reference material

The normative guest and module contracts above are specific to UVStack. The upstream references describe the underlying operations and the Lua programs that motivated the examples.

* [libuv design and event-loop lifetime](https://docs.libuv.org/en/v1.x/design.html) · [Handles](https://docs.libuv.org/en/v1.x/handle.html) · [Requests](https://docs.libuv.org/en/v1.x/request.html)
* [Streams](https://docs.libuv.org/en/v1.x/stream.html) · [UDP datagrams](https://docs.libuv.org/en/v1.x/udp.html) · [Processes](https://docs.libuv.org/en/v1.x/process.html)
* [Lua luv example programs](https://github.com/luvit/luv/tree/master/examples) · [TCP echo server](https://github.com/luvit/luv/blob/master/examples/uvbook/tcp-echo-server.lua) · [Subprocess pipes](https://github.com/luvit/luv/blob/master/examples/talking-to-children.lua)
* [JSON syntax, RFC 8259](https://www.rfc-editor.org/rfc/rfc8259) · [Base64, RFC 4648](https://www.rfc-editor.org/rfc/rfc4648)
