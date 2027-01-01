---
kind: Deep dive
date: 2026-12-31
description: The UVStack compiler, written in UVStack, against the same compiler in JavaScript under Bun and Node. Where an interpreter beats a JIT, how, where it stops, and what a JIT of its own adds.
---
# Racing two JITs with an interpreter

<link rel="stylesheet" href="/site/compiler.css">
<script type="module" src="/site/compiler.js"></script>

*Update, 2027-01-01: the JavaScript compiler has done its job and is gone. Since [0.8](/CHANGELOG.md) the compiler in this article is the only one, and it has grown into the whole `uvstack` command. The race below is from when there were two.*

There are two UVStack compilers. One is JavaScript. The other is a port of it to UVStack, 6,292 lines long, and it compiles itself. Given the same source they write the same module, byte for byte, which makes them a rare thing: one real program in two languages, doing exactly the same work.

So they can race. The JavaScript one runs under Bun and Node, on two of the best just-in-time compilers there are. The UVStack one runs on a bytecode interpreter, with no JIT at all.

UVStack has since got a JIT, and [the last part](#a-jit-of-its-own) races it. Until there, every UVStack time is the interpreter's, which `UVSTACK_JIT=0` still runs.

<figure class="fig">
<div class="bar-row" id="race-bar"><strong>Lines to compile</strong></div>
<div class="lanes" id="lanes"></div>
<figcaption>One compile, from starting the process to its end, <span id="slow">at another speed</span>. The bars are the medians in the table further down.</figcaption>
</figure>

For a program of 1,995 lines or fewer, the interpreter finishes first. At 6,292 lines, compiling the compiler itself, Bun finishes first, and UVStack is usually ahead of Node but not always. Past about 12,000 lines both JITs win, and the lead keeps growing.

This article is about both halves of that: why an interpreter can win at all, and why it stops.

## The whole result

<figure class="fig">
<div class="bar-row" id="size-bar"></div>
<div class="plot" id="size-plot" data-label="Time to compile against lines of source, for UVStack, Bun and Node"></div>
<details><summary>The numbers</summary>
<table id="sizes">
<thead><tr><th>Lines</th><th>UVStack</th><th>Bun</th><th>Node</th><th>UVStack CPU</th><th>Bun CPU</th><th>Node CPU</th></tr></thead>
<tbody>
<tr><td>19</td><td>11 ms</td><td>17 ms</td><td>96 ms</td><td>11 ms</td><td>23 ms</td><td>101 ms</td></tr>
<tr><td>180</td><td>14 ms</td><td>27 ms</td><td>107 ms</td><td>14 ms</td><td>49 ms</td><td>118 ms</td></tr>
<tr><td>675</td><td>27 ms</td><td>38 ms</td><td>147 ms</td><td>26 ms</td><td>96 ms</td><td>223 ms</td></tr>
<tr><td>1,995</td><td>54 ms</td><td>62 ms</td><td>165 ms</td><td>54 ms</td><td>179 ms</td><td>316 ms</td></tr>
<tr><td>6,292</td><td>230 ms</td><td>159 ms</td><td>309 ms</td><td>230 ms</td><td>502 ms</td><td>775 ms</td></tr>
<tr><td>12,307</td><td>516 ms</td><td>290 ms</td><td>497 ms</td><td>511 ms</td><td>886 ms</td><td>1,366 ms</td></tr>
<tr><td>24,337</td><td>972 ms</td><td>400 ms</td><td>695 ms</td><td>969 ms</td><td>1,185 ms</td><td>2,056 ms</td></tr>
<tr><td>48,397</td><td>1,976 ms</td><td>657 ms</td><td>1,124 ms</td><td>1,975 ms</td><td>1,957 ms</td><td>2,854 ms</td></tr>
</tbody>
</table>
</details>
<figcaption>Medians of 5 to 11 runs of each, taken in turn. Lower is better. Switch to CPU time to count the work of every thread.</figcaption>
</figure>

The two views tell different stories. UVStack runs on one thread, so its two times are the same. The JavaScript engines compile hot code and collect garbage on other threads while the program runs. When Bun compiles the compiler it finishes in 159 ms, but spends 502 ms of processor time to do it.

Counting CPU time, the interpreter does the job for less at every size up to about 48,000 lines, where it and Bun are level. Counting the time you wait, Bun passes it somewhere between 2,000 and 6,000 lines.

With their JITs turned off, both engines take longer than UVStack to compile the compiler. In a separate set of runs, UVStack took 0.22 s, Bun without its JIT 0.37 s and Node without its JIT 0.44 s.

## Six lines, all the way down

Here is one small function of the compiler at every stage of compiling it. The lexer calls it for every name and keyword.

<figure class="fig">
<div class="bar-row" id="stage-bar"></div>
<div class="stage" id="stage"></div>
<figcaption id="stage-words" aria-live="polite">The stages need JavaScript to be shown.</figcaption>
</figure>

The compiler does all but the last step. Its stack code is what a module holds: it is small, it has no registers to allocate, and the VM can check it in one pass. But stack code is slow to interpret, because most of it only moves values to where the next instruction wants them. So the VM turns each function into register code the first time it's called, and puts small functions in place of their calls.

This is both of them at work, a step at a time, finding the end of `counter`:

<figure class="fig">
<div class="bar-row" id="machine-bar"><strong>Finding the end of a word</strong></div>
<div class="word" id="word"></div>
<div class="machines"><div class="machine" id="stack-machine"><h4>Stack code: </h4></div><div class="machine" id="register-machine"><h4>Register code: </h4></div></div>
<figcaption>Each step is one instruction, and one jump that the processor has to predict. Stack code takes 22 steps for each letter and register code takes 10. The amber line under the word is where the stack code has got to. The blue line above it is the register code.</figcaption>
</figure>

A call costs little here. `is_word` finds its argument already in place, because its registers begin at the caller's `s1`.

## Reading the compiler

These are pieces of [`compiler/uvstack.uvs`](https://github.com/creationix/uv-stack/blob/main/compiler/uvstack.uvs) as they stand, with the parts left out marked `// ...`. Point at a note, or tap it, to see its lines.

### An instruction is an enum

<figure class="fig notes">

```uvs
enum Ins {
  Unit
  // ...
  Number(Int)
  // ...
  Get(Half, Int)
  Set(Half, Int)
  Tee(Half, Int) // a SET that keeps the value
  // ...
  JumpIf(Bool, Int)
  JumpWhen(Cond, Int) // a comparison and a jump
  // ...
}
// ...
enum Half { Scalar; Reference }
// ...
enum Cond { Less; Greater; AtMost; AtLeast; Equal; NotEqual }
```

1. <b data-at="2-12">A case carries its own fields.</b> The JavaScript compiler writes these as arrays that begin with a string, such as `['JTRUE', 9]`, and compares strings to tell them apart. Here the VM reads the number of the case and jumps through a table.
2. <b data-at="15-17">An enum without fields is a number.</b> `Cond.Less` is a 0 in a register. It used to be a reference to an object, and changing that was one of the largest gains of all.

</figure>

### The parser is an object with one field that changes

<figure class="fig notes">

```uvs
object Parser { toks: List<Token>; mut next: Int }
// ...
fn skip(p: Parser) -> Unit { p.next = p.next + 1 }
// ...
fn eat(p: Parser, tok: Tok) -> Bool {
  let found = peek(p, 0).tok == tok
  if found { skip(p) }
  found
}
```

1. <b data-at="1">Only `next` can change.</b> Records never do, so an `object` is how several functions share a place in the token list. The language got this type because the compiler needed it.
2. <b data-at="3">Three instructions.</b> `p.next = p.next + 1` runs as `field`, `addi` and `put`. The VM's verifier has already proved that `p` is a `Parser` and that `next` is an `Int` in its second slot, so none of the three asks.
3. <b data-at="5-9">Small functions cost nothing to write.</b> `peek` and `skip` are both put in place here, so `eat` makes no calls to other UVStack functions.

</figure>

### The lexer looks at bytes

<figure class="fig notes">

```uvs
fn scan(src: Bytes, here: Place, words: Set<String>) -> Result<Scan, CompileError> {
  let from = here.offset
  let c = byte(src, from)
  if c == 32 || c == 9 || c == 13 { return Ok(Scan(tok = None, end = from + 1)) }
  // ...
  if is_digit(c) { return number(src, here) }
  if is_word(c) {
    let end = word_end(src, from)
    let word = text(src.slice(from, end))
    let tok = if words.contains(word) { Tok.Keyword(word) } else { Tok.Id(word) }
    return Ok(Scan(tok = Some(tok), end = end))
  }
```

1. <b data-at="3">A byte or −1.</b> `byte` is a `match` on the `Option` that `src.get` returns. Written out it looks like an allocation for each character. The VM sees the two together and makes no `Option`.
2. <b data-at="8-9">A word is a small copy.</b> The VM copies its few bytes into a new object. Most allocations only move a pointer along a run of free cells of the right size, so many small objects are cheap to make.
3. <b data-at="11">The result says what can go wrong.</b> There are no exceptions. A function that can fail returns a `Result`, and `?` after a call passes an error up.

</figure>

### Precedence in one loop

<figure class="fig notes">

```uvs
fn binary(p: Parser, lowest: Int) -> Result<Expr, CompileError> {
  let mut left = unary(p)?
  loop {
    let at = peek(p, 0)
    let level = precedence(at.tok)
    if level == 0 || level < lowest { break }
    let op = match at.tok {
      Op(op) => op
      _ => break
    }
    skip(p)
    newlines(p)
    left = Expr(node = Node.Binary(op, left, binary(p, level + 1)?), pos = at.pos)
```

1. <b data-at="4-6">One loop for six levels.</b> The JavaScript compiler had a function for each level, so every number and name went down through all of them. Moving it to this shape was one of the changes that made the race fair.
2. <b data-at="13">The tree is built from the bottom.</b> A tighter operator on the right is parsed by the inner call and comes back as one node. `Expr` holds a `Node`, and a `Node` holds more of them.

</figure>

### The optimiser matches pairs

<figure class="fig notes">

```uvs
  match (a, b) {
    (Set(half, slot), Get(other, read)) => slot == read && half == other && fuse(code, i, 2, Ins.Tee(half, slot))
    (Number(value), Math(Add)) => fuse(code, i, 2, Ins.AddNumber(value))
    (Number(value), Math(Subtract)) => value >= -0x7fff_ffff_ffff_ffff && fuse(code, i, 2, Ins.AddNumber(-value))
    (Get(Scalar, slot), AddNumber(value)) => match instruction_at(code, i + 2) {
      Set(Scalar, to) => to == slot && !targeted[i + 2] && fuse(code, i, 3, Ins.Increase(slot, value))
      _ => false
    }
    (Not, JumpIf(when, to)) => fuse(code, i, 2, Ins.JumpIf(!when, to))
    (Compare(cond), JumpIf(when, to)) => fuse(code, i, 2, Ins.JumpWhen(if when { cond } else { opposite(cond) }, to))
    (Unit, Return(_)) => fuse(code, i, 2, Ins.ReturnUnit)
    _ => false
  }
```

1. <b data-at="1">No pair is made.</b> `match (a, b)` looks at the two values where they are.
2. <b data-at="2-11">Each arm is a rewrite.</b> `a` and `b` are an instruction and the one after it. The compiler turns the arms into a decision that tests each part once, however many arms ask about it.
3. <b data-at="5-8">How `end = end + 1` becomes `INC`.</b> The line above made `IADDI` out of a number and an `IADD`. In the next round this arm finds it between a `GET` and a `SET` of one local.

</figure>

This pass takes the compiler's own code from 26,940 instructions to 23,690.

## What the interpreter doesn't have to do

A JavaScript engine meets `p.next = p.next + 1` knowing nothing about `p`. It has to find out what `p` is, where `next` is in it, and whether that is a small integer, and it has to notice if any of that changes. Its interpreter does the work each time. Its JIT compiles code that assumes the answers, with checks to fall back on when an assumption is wrong.

That machinery is remarkable, but it answers questions that UVStack never asks:

| | JavaScript | UVStack |
|---|---|---|
| What type is this? | Watched while running, then checked in compiled code | Proved once, before the module runs |
| Is it a number or a reference? | Marked in the value | Known by which stack it's on |
| Which case is this? | A comparison of strings, or of shapes | A number, and a jump through a table |
| Can this call be replaced by the function's body? | Once it is hot, and always the same function | The first time, because a call names its function |
| When is it fast? | After it has run many times | On the first call |

The last row matters most here. Verifying the compiler's module and starting it takes about 9 ms. Each function is made into register code once, when it's first called, and that is the only speed it has. A JIT starts slower and ends faster.

## Where the time goes

Sampling the VM while it compiles the compiler gives this:

| Part of the VM | Share of CPU time |
|---|---|
| Running instructions | 52% |
| Collecting garbage | 15% |
| Allocating | 13% |
| Maps, sets and comparing values | 10% |
| Everything else | 10% |

Only half is the interpreter. A JIT could speed up that half. The rest would be there anyway.

Most of the speed came from the language, not from the VM's loop. The port was slow at first, and each fix began with asking what the language was making the program do: enums without fields became numbers, a `match` stopped testing a value twice, `Array` and `object` took the place of maps that were used as lists and as variables. Compiling the compiler once took 84 million instructions, and now takes 50 million.

## Making it fair

The first version of this race had UVStack finishing just ahead of Bun, and it wasn't fair. The UVStack compiler had just been optimised with care, and the JavaScript one never had been.

So it got the same treatment. It now finds which locals are live for whole blocks and not for each instruction, keeps them as bits, looks an operation up by name and not by searching a list, and reads tokens without copying the rest of the source. Compiling the compiler went from 262 ms to 144 ms under Bun, and from 354 ms to 283 ms under Node. That moved Bun into first place at this size.

## Where it stops

A JIT pays at the start and earns it back later. Here is the JavaScript compiler compiling the UVStack compiler 30 times in one process:

<figure class="fig">
<div class="bar-row" id="warm-bar"></div>
<div class="plot" id="warm-plot" data-label="Time of each of 30 compiles in one process, for Bun and Node" data-bun="111.1 84.5 74.8 70.9 86.0 69.3 70.3 73.2 68.8 56.8 59.6 62.0 66.5 59.5 59.9 58.7 56.9 60.1 64.9 58.1 61.7 68.9 60.0 63.9 60.6 61.4 58.9 62.9 69.2 52.9" data-node="179.2 122.0 118.8 110.0 88.6 80.4 70.2 75.2 66.0 73.3 66.8 83.0 74.3 63.6 64.7 67.5 79.1 74.9 68.0 71.1 74.8 63.5 64.2 62.9 67.4 94.9 86.8 68.4 62.4 62.4"></div>
<details><summary>The numbers, in ms</summary><div id="warm-table"></div></details>
<figcaption>One run of each engine. The time to start the process isn’t in the JavaScript lines, and is in the dashed one.</figcaption>
</figure>

After ten or so compiles both engines settle at about 60 ms, more than three times as fast as the interpreter. In a server that compiles all day, the JITs win easily.

A command-line compiler is the opposite case. It starts, does one job and exits, and so do most of the programs that people run by hand. That is where an interpreter for a language like this one does well: small jobs, short lives, one thread, and about half the memory (52 MB here, against 105 MB for Bun and 123 MB for Node).

## A JIT of its own

The obvious next question was what UVStack would do with a JIT. The register code is already typed, already has its small functions in place, and never needs a check on a guess. That is most of what a simple compiler to machine code wants to be given.

So the VM now has one, in about 1,300 lines, for x86-64 and ARM64. It goes through a function's register code once, the first time the function is called, and writes a few machine instructions for each. It doesn't watch the program first and it doesn't optimise later. Every value is stored in its frame as soon as it is made, and registers only hold copies, so the interpreter can take over at any instruction. It does that for a sum that overflows or an index out of range, and it does the ones that have no machine code. All 249 functions that compiling the compiler calls take 3.3 ms to make.

Here is the race again, with all four taking turns:

| Lines | UVStack, with its JIT | UVStack, interpreted | Bun | Node |
|---|---|---|---|---|
| 19 | 25 ms | 30 ms | 52 ms | 260 ms |
| 180 | 37 ms | 36 ms | 64 ms | 200 ms |
| 675 | 38 ms | 44 ms | 93 ms | 348 ms |
| 1,995 | 65 ms | 89 ms | 172 ms | 426 ms |
| 6,292 | 270 ms | 374 ms | 480 ms | 683 ms |
| 12,307 | 597 ms | 965 ms | 716 ms | 1,117 ms |
| 24,337 | 1,216 ms | 1,790 ms | 959 ms | 1,589 ms |

The machine was much busier than for the first table, so compare across a row and not between the tables. A busy machine also hurts Bun and Node more, since they count on other threads being free: in a set of 40 runs of each at 6,292 lines, UVStack took 0.87 to 0.93 of Bun's time, a smaller lead than this table's.

With its JIT, UVStack finishes first at the size of the compiler, and the point where Bun passes it moves to somewhere between 12,000 and 24,000 lines. It uses the least processor time at every size here.

It is not five times as fast, though the function that finds the end of a word is. The table of where the time goes said so in advance: only half of it was running instructions. What's left is collecting garbage, allocating, and looking things up in maps, and that is where the next gains are.

## How it was measured

Everything ran on one Linux machine, an AMD Ryzen AI 9 HX 370, with Bun 1.4.5 and Node 22.22.1. Other work was running on it, so read small differences as none. Every run started a new process, read the source, compiled it and wrote the module, and every module was compared with the others.

The programs of 19 and 180 lines are [examples](/examples/), and the one of 6,292 lines is the compiler. The other sizes are the 180-line broker or the compiler with more copies of its routines under other names, so they are longer but no more varied. [`bench/compiler/race.py`](https://github.com/creationix/uv-stack/blob/main/bench/compiler/race.py) makes them and runs the race. It now takes the JavaScript compiler from the last commit that has it. The UVStack compiler in that commit is longer, at 8,117 lines, because it holds the assembler, the disassembler and the packer too.
