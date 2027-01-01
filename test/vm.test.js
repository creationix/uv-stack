// Language semantics, scheduling, waits, cleanup and cancellation.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { compile, UvstackError } from '../src/index.js';
import { listing } from './listing.js';
import { runSource, tempFile, vmSync, build } from './helpers.js';

test('expressions, control flow and collections', async () => {
  const out = await runSource(`
record Point { x: Int; y: Int }
enum Shape { Dot; Line(Point, Point); Label(String) }

fn describe(s: Shape) -> String {
  match s {
    Dot => "dot"
    Line(a, b) => "line \\(a.x),\\(a.y) to \\(b.x),\\(b.y)"
    Label("") => "blank"
    Label(text) => text
  }
}
fn first_even(xs: List<Int>) -> Option<Int> {
  for x in xs { if x % 2 == 0 { return Some(x) } }
  None
}
fn double_first(xs: List<Int>) -> Option<Int> {
  let v = first_even(xs)?
  Some(v * 2)
}
fn checked(n: Int) -> Result<Int, String> { if n < 0 { Err("negative") } else { Ok(n) } }
fn sum2(a: Int, b: Int) -> Result<Int, String> { Ok(checked(a)? + checked(b)?) }

task main() -> Unit {
  print(describe(Dot)); print(describe(Shape.Label(""))); print(describe(Label("hi")))
  print(describe(Line(Point(x = 1, y = 2), Point(x = 3, y = 4))))
  match double_first([3, 5, 8, 10]) { Some(v) => print("\\(v)")
    None => print("none") }
  match double_first([1]) { Some(v) => print("\\(v)")
    None => print("none") }
  match sum2(2, -1) { Ok(v) => print("\\(v)")
    Err(e) => print(e) }
  let (q, r) = (17 / 5, -17 % 5)
  print("\\(q) \\(r) \\(0x10 + 1_000) \\(-9223372036854775808 < 0)")
  print("\\(1 < 2 && 2 >= 2) \\(1 > 2 || !(3 <= 2)) \\(1 != 1)")
  let mut n = 0
  loop {
    n = n + 1
    if n == 2 { continue }
    if n > 4 { break }
    print("n=\\(n)")
  }
  let bytes = "a-b".bytes()
  let low: Byte = 98
  print("\\(bytes.len()) \\(bytes.contains(45)) \\(bytes.to_list().len()) \\(low > 97)")
  match bytes.split_once_byte(45) {
    Some((head, tail)) => print("\\(head == b"a") \\(tail == b"\\x62")")
    None => print("no dash")
  }
  let counts = Map<String, Int>.new()
  counts.set("a", 1); counts.set("a", 2); counts.set("b", 3); counts.remove("b")
  match counts.get("a") { Some(v) => print("a=\\(v)")
    None => print("missing") }
  let seen = Set<(Int, Bool)>.new()
  seen.insert((1, true)); seen.insert((2, false)); seen.insert((1, true))
  seen.remove((1, true)); seen.insert((1, true))
  for pair in seen.values() { let (i, b) = pair; print("\\(i) \\(b)") }
  let empty: List<Bytes> = []
  print("\\(Bytes.concat(empty).is_empty()) \\([[1], [2, 3]] == [[1], [2, 3]]) \\(Some(()) == None)")
  print("tab\\there \\u{1F600} \\(args().len())")
}`, { args: ['x', 'y'] });
  assert.deepEqual(out, ['dot', 'blank', 'hi', 'line 1,2 to 3,4', '16', 'none', 'negative', '3 -2 1016 true', 'true true false',
    'n=1', 'n=3', 'n=4', '3 true 3 true', 'true true', 'a=2', '2 false', '1 true', 'true true false', 'tab\there \u{1F600} 2']);
});

test('a task suspends with empty operand stacks: pending operands are spilled to locals', async () => {
  const src = `
fn add3(a: Int, b: Int, c: Int) -> Int { a + b + c }
fn pick(s: String, n: Int, t: String) -> String { "\\(s)\\(n)\\(t)" }
task slow(n: Int) -> Int {
  let t = timer.start(1, 0)
  defer t.close()
  wait { t.Tick => n * 2 }
}
task label(s: String) -> String {
  let t = timer.start(1, 0)
  defer t.close()
  wait { t.Tick => s }
}
task main() -> Unit {
  let t = timer.start(1, 0)
  defer t.close()
  let x = add3(1, wait { t.Tick => 10 }, slow(50))
  print("\\(x)")
  print("a\\(label("b"))c\\(slow(4))")
  print(pick("p", slow(1), label("q")))
  let mut i = 0
  loop {
    let u = timer.start(1, 0)
    defer u.close()
    i = i + add3(i, wait { u.Tick => { if i > 5 { break }; 1 } }, 0)
  }
  print("\\(i)")
}
`;
  assert.deepEqual(await runSource(src), ['111', 'abc8', 'p2q', '7']);
  // statement-level waits and task calls need no spill code at all
  const plain = listing(compile('task t() -> Int { 1 }\ntask main() -> Unit { let a = t(); let u = timer.start(1, 0); defer u.close(); wait { u.Tick => print("\\(a)") } }'));
  assert.equal(plain.functions[1].locals.length, 3); // a, u and the close's captured u
});

test('wire codecs and refinements from source', async () => {
  const out = await runSource(`
fn valid_topic(s: String) -> Bool {
  if s.is_empty() { return false }
  for b in s.bytes().to_list() {
    if !byte.is_ascii_alnum(b) && !b"._-".contains(b) { return false }
  }
  return true
}
@wire newtype Topic(String) where valid_topic
@wire enum Command { Subscribe(Topic) = 1; Publish(Topic, Bytes) = 2
  Unsubscribe(Topic) = 3 }
fn show(r: Result<Command, DecodeError>) -> String {
  match r {
    Ok(Publish(t, body)) => "publish \\(t.base()) \\(body.len())"
    Ok(_) => "other"
    Err(InvalidValue) => "invalid value"
    Err(TrailingBytes) => "trailing"
    Err(_) => "error"
  }
}
task main() -> Unit {
  match Topic.from("bad topic") { Some(_) => print("accepted")
    None => print("rejected") }
  match Topic.from("news") {
    None => print("rejected")
    Some(topic) => {
      let cmd = Command.Publish(topic, b"hi")
      print("\\(cmd.encode() == b"\\x02\\x04news\\x02hi")")
      match String.from_utf8(cmd.encode_json()) { Some(s) => print(s)
        None => {} }
      print(show(Command.decode(cmd.encode())))
      print(show(Command.decode_json(cmd.encode_json())))
    }
  }
  print(show(Command.decode(b"\\x02\\x00\\x00")))
  print(show(Command.decode(b"\\x01\\x01a\\x00")))
  print(show(Command.decode_json("[]".bytes())))
}`);
  assert.deepEqual(out, ['rejected', 'true', '{"Publish":["news","aGk="]}', 'publish news 2', 'publish news 2',
    'invalid value', 'trailing', 'error']);
});

test('the earliest queued event wins; later ones stay queued', async () => {
  const out = await runSource(`
task main() -> Unit {
  let deadline = timer.start(1, 0)
  let interval = timer.start(8, 0)
  let pause = timer.start(40, 0)
  defer deadline.close()
  defer interval.close()
  defer pause.close()
  wait { pause.Tick => {} }
  let first = wait {
    interval.Tick => false
    deadline.Tick => true
  }
  let second = wait {
    interval.Tick => false
    deadline.Tick => true
  }
  print("\\(first) \\(second)")
}`);
  assert.deepEqual(out, ['true false']);
});

test('a wait only consumes the listed (source, kind) pairs', async () => {
  // `early` finishes first, but its Done kind is not listed, so the wait stays
  // parked until `late` finishes. The unlisted event stays queued for a later wait.
  const out = await runSource(`
task after(ms: Int, label: String) -> String {
  let t = timer.start(ms, 0)
  defer t.close()
  wait { t.Tick => {} }
  print("\\(label) finished")
  label
}
task main() -> Unit {
  let early = spawn after(1, "early")
  let late = spawn after(40, "late")
  wait {
    early.Error(e) => print("early failed")
    late.Done(label) => print("woken by \\(label)")
    late.Error(e) => log(e)
  }
  wait {
    early.Done(label) => print("\\(label) was still queued")
    early.Error(e) => log(e)
  }
}`);
  assert.deepEqual(out, ['early finished', 'late finished', 'woken by late', 'early was still queued']);
});

test('aliased arms trap without consuming the queued event', async () => {
  const out = await runSource(`
task confused(t: Timer) -> Unit {
  let alias = t
  wait {
    t.Tick => print("t")
    alias.Tick => print("alias")
  }
}
task main() -> Unit {
  let t = timer.start(1, 0)
  let pause = timer.start(20, 0)
  defer pause.close()
  wait { pause.Tick => {} }
  let child = spawn confused(t)
  wait {
    child.Done => print("done")
    child.Error(e) => print(e.code)
  }
  wait { t.Tick => print("tick still queued") }
}`);
  assert.deepEqual(out, ['DuplicateArm', 'tick still queued']);
});

test('deferred calls run once on return, early return, failure and cancellation', async () => {
  const out = await runSource(`
fn note(s: String) -> Unit { print(s) }
task normal() -> Int { defer note("normal 1"); defer note("normal 2"); 7 }
task early(flag: Bool) -> Unit { defer note("early"); if flag { return }; print("not reached") }
task failing() -> Int { defer note("failing"); let zero = 0; 1 / zero }
task parked(t: Timer) -> Unit {
  defer note("parked")
  defer t.close()
  wait { t.Tick => print("not reached") }
}
task main() -> Unit {
  print("\\(normal())")
  early(true)
  let f = spawn failing()
  wait {
    f.Done(v) => print("done")
    f.Error(e) => print(e.code)
  }
  let p = spawn parked(timer.start(100000, 0))
  let tick = timer.start(5, 0)
  defer tick.close()
  wait { tick.Tick => {} }
  p.cancel(); p.cancel()
  wait {
    p.Done => print("done")
    p.Error(e) => print(e.code)
  }
}`);
  assert.deepEqual(out, ['normal 2', 'normal 1', '7', 'early', 'failing', 'DivideByZero', 'parked', 'Cancelled']);
});

test('defer belongs to its block: loops, branches, break, continue and return', async () => {
  const out = await runSource(`
fn note(s: String) -> Unit { print(s) }
task early() -> Int {
  defer note("outer")
  {
    defer note("inner")
    return 5
  }
}
task main() -> Unit {
  for i in [1, 2] {
    defer note("end \\(i)")
    note("body \\(i)")
  }
  if true {
    defer note("if closed")
    note("in if")
  }
  note("after if")
  let mut i = 1
  {
    defer note("captured \\(i)")
    i = 2
  }
  let v = {
    defer note("value kept")
    41 + 1
  }
  note("v \\(v)")
  let mut n = 0
  loop {
    defer note("loop body closed")
    n = n + 1
    {
      defer note("inner closed")
      if n == 2 { break }
      if n == 1 { continue }
    }
  }
  note("returned \\(early())")
}`);
  assert.deepEqual(out, [
    'body 1', 'end 1', 'body 2', 'end 2',
    'in if', 'if closed', 'after if',
    'captured 1',
    'value kept', 'v 42',
    'inner closed', 'loop body closed', 'inner closed', 'loop body closed',
    'inner', 'outer', 'returned 5',
  ]);
});

test('a trap or a failing deferred call unwinds through every enclosing block once', async () => {
  const out = await runSource(`
fn note(s: String) -> Unit { print(s) }
fn boom(s: String) -> Unit {
  print(s)
  let zero = 0
  print("\\(1 / zero)")
}
task trapped() -> Unit {
  defer note("function closed")
  for i in [1] {
    defer note("loop closed")
    {
      defer note("block closed")
      boom("trap")
    }
  }
}
task cleanup_fails() -> Unit {
  defer note("registered first")
  defer boom("cleanup traps")
  note("body")
}
task both() -> Unit {
  defer boom("second trap")
  boom("first trap")
}
task main() -> Unit {
  for t in [spawn trapped(), spawn cleanup_fails(), spawn both()] {
    wait {
      t.Done => note("done")
      t.Error(e) => note(e.code)
    }
  }
}`);
  assert.deepEqual(out, [
    'trap', 'block closed', 'loop closed', 'function closed',
    'body', 'cleanup traps', 'registered first',
    'first trap', 'second trap',
    'DivideByZero', 'DivideByZero', 'DivideByZero',
  ]);
});

test('cancellation inside a loop runs the defers of the iteration it stopped', async () => {
  const out = await runSource(`
fn note(s: String) -> Unit { print(s) }
task looping() -> Unit {
  for i in [1, 2, 3] {
    defer note("iteration \\(i) closed")
    let t = timer.start(if i == 1 { 1 } else { 100000 }, 0)
    defer t.close()
    wait { t.Tick => note("tick \\(i)") }
  }
}
task main() -> Unit {
  let l = spawn looping()
  let pause = timer.start(50, 0)
  defer pause.close()
  wait { pause.Tick => {} }
  l.cancel()
  wait {
    l.Done => note("done")
    l.Error(e) => note(e.code)
  }
}`);
  assert.deepEqual(out, ['tick 1', 'iteration 1 closed', 'iteration 2 closed', 'Cancelled']);
});

test('a cancellation that arrives during inline cleanup waits for it to finish', async () => {
  // The worker is preempted inside a long deferred call; the cancellation
  // lands after the call returns, at the worker's next wait.
  const out = await runSource(`
fn spin(n: Int) -> Unit {
  let mut k = 0
  loop {
    k = k + 1
    if k == n { break }
  }
}
fn slow_note(s: String) -> Unit {
  spin(300000)
  print(s)
}
task worker(t: Timer) -> Unit {
  {
    defer slow_note("cleanup finished")
    print("body")
  }
  wait { t.Tick => print("not reached") }
}
task main() -> Unit {
  let w = spawn worker(timer.start(100000, 0))
  spin(20000)
  print("cancelling")
  w.cancel()
  wait {
    w.Done => print("done")
    w.Error(e) => print(e.code)
  }
}`);
  assert.deepEqual(out, ['body', 'cancelling', 'cleanup finished', 'Cancelled']);
});

test('task results, direct task calls and suspension inside a call', async () => {
  const out = await runSource(`
task slow(n: Int) -> Int {
  let t = timer.start(n, 0)
  defer t.close()
  wait { t.Tick => {} }
  n * 2
}
task main() -> Unit {
  let a = spawn slow(20)
  let b = spawn slow(1)
  print("direct \\(1 + slow(2))")
  let mut total = 0
  for child in [a, b] {
    wait {
      child.Done(v) => { total = total + v }
      child.Error(e) => log(e)
    }
  }
  print("total \\(total)")
}`);
  assert.deepEqual(out, ['direct 5', 'total 42']);
});

test('the collector marks between turns without losing what the program moves', async () => {
  // Under UVSTACK_GC_STRESS a collection marks one object per turn and
  // checks, between turns, that nothing it traced refers to an object it
  // has not marked. Values that predate a collection leave a map for a
  // stack, wait there, and move on into another map, while tasks hand
  // back results they built before waiting. The first map holds 100
  // entries, more than marking traces at once, and loses its oldest while
  // marking is part way through it.
  const out = await runSource(`
task work(n: Int) -> String {
  let made = "item \\(n)"
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
  made
}
task main() -> Unit {
  let kept = Map<Int, String>.new()
  let moved = Map<Int, String>.new()
  let mut i = 0
  let mut seen = 0
  loop {
    if i == 300 { break }
    kept.set(i, "value \\(i)")
    let a = spawn work(i)
    wait {
      a.Done(v) => { if v == "item \\(i)" { seen = seen + 1 } }
      a.Error(e) => log(e)
    }
    if i >= 100 {
      match kept.get(i - 100) {
        Some(v) => {
          kept.remove(i - 100)
          let p = timer.start(0, 0)
          defer p.close()
          wait { p.Tick => {} }
          if v == "value \\(i - 100)" { seen = seen + 1 }
          moved.set(i - 100, v)
          if i >= 104 { moved.remove(i - 104) }
        }
        None => print("lost \\(i)")
      }
    }
    i = i + 1
  }
  match moved.get(199) {
    Some(v) => print("seen \\(seen), last \\(v)")
    None => print("lost the last")
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.deepEqual(out, ['seen 500, last value 199']);
});

test('the collector keeps up with a list in a map that shrinks while it marks', async () => {
  // Each turn takes ten values off the end of a map while a collection is
  // under way. Every value must survive until then, and so must those of a
  // map small enough to be marked at once, which outlives many collections.
  const out = await runSource(`
fn same(m: Map<Int, String>, i: Int, round: Int) -> Bool { m.get(i) == Some("value \\(round).\\(i)") }
task turn() -> Unit {
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
}
task main() -> Unit {
  let small = Map<Int, String>.new()
  for i in [0, 1, 2] { small.set(i, "value 0.\\(i)") }
  let m = Map<Int, String>.new()
  let mut round = 0
  let mut good = 0
  loop {
    if round == 100 { break }
    loop {
      if m.len() == 200 { break }
      m.set(m.len(), "value \\(round).\\(m.len())")
    }
    loop {
      turn()
      if m.len() == 0 { break }
      let waste = Map<Int, String>.new() // it would take the place of what was freed too soon
      for i in [0, 1, 2] { waste.set(i, "waste 0.\\(i)") }
      let mut k = 0
      loop {
        if k == 10 { break }
        if same(m, m.len() - 1, round) { good = good + 1 }
        m.remove(m.len() - 1)
        k = k + 1
      }
    }
    for i in [0, 1, 2] { if !same(small, i, 0) { print("lost \\(i) of the small map") } }
    round = round + 1
  }
  print("\\(good) good")
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.deepEqual(out, ['20000 good']);
});

test('what an old map comes to hold is kept', async () => {
  // Between turns a minor collection passes over what earlier ones found, so
  // it must be told of a new value or key stored there. Each kind of map
  // outlives many collections while every value and key in it is replaced.
  // Under 1, objects are blocks of their own; under 2 they stay in pages.
  for (const mode of ['1', '2']) {
    const out = await runSource(`
task turn() -> Unit {
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
}
task main() -> Unit {
  let list = Map<Int, String>.new()
  let sparse = Map<Int, String>.new()
  let names = Map<String, String>.new()
  let many = Map<String, Int>.new()
  let set = Set<String>.new()
  let mut i = 0
  loop {
    if i == 6 { break }
    list.set(i, "old")
    sparse.set(i * 7 + 1, "old")
    names.set("name \\(i)", "old")
    i = i + 1
  }
  let mut round = 0
  let mut good = 0
  loop {
    if round == 60 { break }
    turn()
    let k = round % 6
    list.set(k, "list \\(round)")
    turn()
    sparse.set(k * 7 + 1, "sparse \\(round)")
    turn()
    names.set("name \\(k)", "names \\(round)")
    turn()
    many.set("many \\(round)", round)
    if round >= 20 { many.remove("many \\(round - 20)") }
    turn()
    set.insert("set \\(round)")
    if round >= 5 { set.remove("set \\(round - 5)") }
    turn()
    if round >= 20 {
      let then = round - 5
      if list.get(then % 6) == Some("list \\(then)") { good = good + 1 }
      if sparse.get(then % 6 * 7 + 1) == Some("sparse \\(then)") { good = good + 1 }
      if names.get("name \\(then % 6)") == Some("names \\(then)") { good = good + 1 }
      if many.get("many \\(round - 19)") == Some(round - 19) { good = good + 1 }
      if set.contains("set \\(round - 4)") { good = good + 1 }
      for key in many.keys() { if many.get(key) == None { print("lost \\(key)") } }
    }
    round = round + 1
  }
  print("\\(good) good, \\(many.len()) kept")
}`, { env: { UVSTACK_GC_STRESS: mode } });
    assert.deepEqual(out, ['200 good, 20 kept'], `UVSTACK_GC_STRESS=${mode}`);
  }
});

test('a record or an enum may contain itself', async () => {
  // Directly, through a list or an option, and through each other. The
  // collector's stress mode checks every edge of the trees as they are built.
  const out = await runSource(`
enum Expr {
  Num(Int)
  Neg(Expr)
  Add(Expr, Expr)
  Sum(List<Expr>)
  Named(String, Option<Expr>)
}
record Stmt {
  label: String
  body: Block
}
record Block {
  items: List<Stmt>
  env: Map<String, Int>
}
fn eval(e: Expr) -> Int {
  match e {
    Num(n) => n
    Neg(Num(n)) => 0 - n
    Neg(x) => 0 - eval(x)
    Add(a, b) => eval(a) + eval(b)
    Sum(xs) => {
      let mut total = 0
      for x in xs { total = total + eval(x) }
      total
    }
    Named(_, Some(x)) => eval(x)
    Named(_, None) => 0
  }
}
fn depth(s: Stmt) -> Int {
  let mut most = 0
  for inner in s.body.items {
    let d = depth(inner)
    if d > most { most = d }
  }
  most + 1
}
fn tree() -> Expr {
  Expr.Add(Expr.Num(2), Expr.Neg(Expr.Sum([Expr.Num(3), Expr.Neg(Expr.Num(4)), Expr.Named("x", Some(Expr.Num(5)))])))
}
task main() -> Unit {
  let e = tree()
  print("\\(eval(e)) \\(e == tree()) \\(e == Expr.Add(Expr.Num(2), Expr.Num(2))) \\(Expr.Named("y", None) == Expr.Named("y", None))")
  let none: List<Stmt> = []
  let env = Map<String, Int>.new()
  let leaf = Stmt(label = "leaf", body = Block(items = none, env = env))
  let mid = Stmt(label = "mid", body = Block(items = [leaf, leaf], env = env))
  let top = Stmt(label = "top", body = Block(items = none.append(mid).append(leaf), env = env))
  let other = Stmt(label = "leaf", body = Block(items = none, env = Map<String, Int>.new()))
  // Maps compare by identity, so a statement over another map differs.
  print("\\(depth(top)) \\(top == top) \\(mid == leaf) \\(leaf == other)")
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.deepEqual(out, ['-2 true false true', '3 true false false']);
});

test('equality on a recursive type does not depend on how deep its values go', async () => {
  // A million links: a walk that recursed for each would run out of native stack.
  const out = await runSource(`
enum Chain {
  End
  Link(Int, Chain)
}
fn chain(n: Int, last: Int) -> Chain {
  let mut c = Chain.Link(last, Chain.End)
  let mut i = 0
  loop {
    if i == n { break }
    c = Chain.Link(i, c)
    i = i + 1
  }
  c
}
task main() -> Unit {
  let a = chain(1000000, 1)
  print("\\(a == chain(1000000, 1)) \\(a == chain(1000000, 2)) \\(a == chain(999999, 1)) \\(a == a)")
}`);
  assert.deepEqual(out, ['true false false true']);
});

test('an Int becomes a Byte, checked or by its low eight bits, and bytes become Bytes', async () => {
  const out = await runSource(`
fn show(b: Option<Byte>) -> String {
  match b { Some(x) => "\\(x)"
    None => "none" }
}
fn leb128(n: Int) -> Bytes {
  if n < 128 { return Bytes.from_list([n.low_byte()]) }
  Bytes.concat([Bytes.from_list([(n % 128 + 128).low_byte()]), leb128(n / 128)])
}
task main() -> Unit {
  print("\\(show(Byte.from(0))) \\(show(Byte.from(255))) \\(show(Byte.from(256))) \\(show(Byte.from(0 - 1)))")
  let low = [65.low_byte(), 256.low_byte(), 511.low_byte(), (0 - 1).low_byte(), (0 - 256).low_byte(), 0x7fff_ffff_ffff_ff80.low_byte()]
  let mut line = ""
  for b in low { line = "\\(line) \\(b)" }
  print(line)
  let made = Bytes.from_list([104, 105])
  print("\\(made == b"hi") \\(Bytes.from_list(b"round trip".to_list()) == b"round trip") \\(Bytes.from_list([]).len())")
  print("\\(leb128(300) == b"\\xac\\x02") \\(leb128(127).len()) \\(leb128(16384).len())")
}`);
  assert.deepEqual(out, ['0 255 none none', ' 65 0 255 255 0 128', 'true true 0', 'true 1 3']);
});

test('a set says what it holds, and a map how many keys it has', async () => {
  const out = await runSource(`
record Point { x: Int; name: String }
task main() -> Unit {
  let s = Set<Point>.new()
  let p = Point(x = 1, name = "a")
  print("\\(s.contains(p))")
  s.insert(p)
  print("\\(s.contains(Point(x = 1, name = "a"))) \\(s.contains(Point(x = 1, name = "b")))")
  s.remove(p)
  print("\\(s.contains(p))")
  let m = Map<String, Int>.new()
  let before = m.len()
  m.set("a", 1)
  m.set("b", 2)
  m.set("a", 3)
  let full = m.len()
  m.remove("a")
  m.remove("c")
  print("\\(before) \\(full) \\(m.len())")
}`);
  assert.deepEqual(out, ['false', 'true false', 'false', '0 2 1']);
});

test('a map gives its keys and values in the order the keys were first set', async () => {
  const out = await runSource(`
task main() -> Unit {
  let m = Map<String, Int>.new()
  print("\\(m.keys().len()) \\(m.values().len())")
  m.set("one", 1)
  m.set("two", 2)
  m.set("three", 3)
  m.set("one", 10)
  m.remove("two")
  m.set("two", 20)
  let keys = m.keys()
  m.set("four", 4)
  print(String.join(keys, " "))
  let mut sum = ""
  for v in m.values() { sum = "\\(sum) \\(v)" }
  print(sum)
  // A Map<Int, T> filled in order builds a long list without copying it each time.
  let parts = Map<Int, Bytes>.new()
  loop {
    if parts.len() == 50000 { break }
    parts.set(parts.len(), b"ab")
  }
  print("\\(Bytes.concat(parts.values()).len())")
}`);
  assert.deepEqual(out, ['0 0', 'one three two', ' 10 3 20 4', '100000']);
});

test('append returns a new list and leaves the old one as it was', async () => {
  const out = await runSource(`
task main() -> Unit {
  let none: List<Int> = []
  let one = none.append(7)
  let two = one.append(8)
  print("\\(none.len()) \\(one.len()) \\(two.len()) \\(two == [7, 8]) \\(one == [7])")
  let mut words = ["a"]
  let mut i = 0
  loop {
    if i == 3 { break }
    words = words.append("w\\(i)")
    i = i + 1
  }
  print(String.join(words, ","))
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.deepEqual(out, ['0 1 2 true true', 'a,w0,w1,w2']);
});

test('a type that holds a recursive type may be numbered before it', async () => {
  // count's parameter is the first type the compiler numbers, and numbering it leads back to itself.
  const out = await runSource(`
fn count(n: Option<Node>) -> Int {
  match n { Some(x) => 1 + count(x.next)
    None => 0 }
}
record Node { next: Option<Node> }
task main() -> Unit { print("\\(count(Some(Node(next = Some(Node(next = None))))))") }`);
  assert.deepEqual(out, ['2']);
});

test('checking a deeply nested type takes no longer than a shallow one', { timeout: 30000 }, async () => {
  // append is a pure import, so the VM asks whether its item type can hold a reference.
  // A walk that visited an Option's payload twice would take 2^64 steps here.
  const deep = 'Option<'.repeat(64) + 'Unit' + '>'.repeat(64);
  const out = await runSource(`
task main() -> Unit {
  let none: List<${deep}> = []
  print("\\(none.append(None).len())")
}`);
  assert.deepEqual(out, ['1']);
});

test('checking a type built from shared parts takes no longer than its declarations', { timeout: 30000 }, async () => {
  // Each record holds the next one twice, so the last is reached along 2^63 paths. The wire
  // check, the key check and the reference check of a pure import each walk from the first.
  const records = Array.from({ length: 64 }, (_, i) => {
    const next = i < 63 ? `R${i + 1}` : 'Int';
    return `@wire record R${i} { a: ${next}; b: ${next} }`;
  }).join('\n');
  const out = await runSource(`${records}
task main() -> Unit {
  let keyed = Set<R0>.new()
  let none: List<R0> = []
  print("\\(keyed.is_empty()) \\(none.slice(0, 0).len())")
}`);
  assert.deepEqual(out, ['true 0']);
});

test('a pair of the pair before it, sixty times over, is sixty types', { timeout: 30000 }, async () => {
  // Written out, the type of the last pair is 2^61 Ints. Neither the compiler nor the VM's
  // verifier may name a type by a string spelled out from its parts.
  const pairs = Array.from({ length: 60 }, (_, i) => `  let t${i + 1} = (t${i}, t${i})`).join('\n');
  const source = (last) => `
task main() -> Unit {
  let t0 = (1, 2)
${pairs}
  ${last}
}`;
  assert.deepEqual(await runSource(source('print("\\([t60].len())")')), ['1']);
  // A message that names such a type stops spelling it out.
  assert.throws(() => compile(source('let n: Int = t60')),
    (e) => e instanceof UvstackError && e.message.length < 400 && /has type \(+Int,Int\)\S*\.\.\., expected Int/.test(e.message));
});

test('a list literal may have twenty thousand items', { timeout: 30000 }, async () => {
  // The literal pushes every item before it makes the list. A verifier that kept a copy of
  // the operand stack for each instruction needs a gigabyte and a half for this one.
  const items = Array.from({ length: 20000 }, (_, i) => i).join(', ');
  const out = await runSource(`
task main() -> Unit {
  let xs = [${items}]
  match xs.get(19999) { Some(last) => print("\\(xs.len()) \\(last)")
    None => print("short") }
}`);
  assert.deepEqual(out, ['20000 19999']);
});

test('a routine may take a newtype declared with a predicate below it', async () => {
  const out = await runSource(`
fn show(t: Option<Topic>) -> String {
  match t { Some(topic) => topic.base()
    None => "rejected" }
}
fn valid(s: String) -> Bool { !s.is_empty() }
newtype Topic(String) where valid
task main() -> Unit { print(show(Topic.from("news"))); print(show(Topic.from(""))) }`);
  assert.deepEqual(out, ['news', 'rejected']);
});

test('a type that contains itself can be encoded and decoded', async () => {
  const out = await runSource(`
@wire record Node { value: Int; next: Option<Node> }
@wire enum Json {
  Null = 0
  Flag(Bool) = 1
  Num(Int) = 2
  Str(String) = 3
  Arr(List<Json>) = 4
  Obj(List<(String, Json)>) = 5
}
fn chain(n: Int) -> Node {
  let mut c = Node(value = n, next = None)
  let mut i = n - 1
  loop {
    if i == 0 { break }
    c = Node(value = i, next = Some(c))
    i = i - 1
  }
  c
}
fn text(b: Bytes) -> String {
  match String.from_utf8(b) { Some(s) => s
    None => "not text" }
}
fn same_node(r: Result<Node, DecodeError>, n: Node) -> Bool {
  match r { Ok(m) => m == n
    Err(_) => false }
}
fn same_json(r: Result<Json, DecodeError>, j: Json) -> Bool {
  match r { Ok(m) => m == j
    Err(_) => false }
}
// Each link is a record and an Option, so link 33 would sit at depth 65.
task too_deep() -> Unit { let b = chain(33).encode() }
task main() -> Unit {
  let two = chain(2)
  print(text(two.encode_json()))
  print("\\(two.encode() == b"\\x02\\x01\\x04\\x00") \\(same_node(Node.decode(two.encode()), two)) \\(same_node(Node.decode_json(two.encode_json()), two))")
  let doc = Json.Obj([("a", Json.Arr([Json.Num(1), Json.Null])), ("b", Json.Flag(true)), ("c", Json.Str("x"))])
  print(text(doc.encode_json()))
  print("\\(same_json(Json.decode(doc.encode()), doc)) \\(same_json(Json.decode_json(doc.encode_json()), doc))")
  let long = chain(32)
  print("\\(long.encode().len()) \\(same_node(Node.decode(long.encode()), long)) \\(same_node(Node.decode_json(long.encode_json()), long))")
  let t = spawn too_deep()
  wait {
    t.Done => print("encoded")
    t.Error(e) => print(e.code)
  }
}`, { env: { UVSTACK_GC_STRESS: '1' } });
  assert.deepEqual(out, [
    '{"value":"1","next":{"Some":{"value":"2","next":"None"}}}', 'true true true',
    '{"Obj":[["a",{"Arr":[{"Num":"1"},"Null"]}],["b",{"Flag":true}],["c",{"Str":"x"}]]}', 'true true',
    '64 true true', 'EncodeLimit',
  ]);
});

test('run outcome: failures, stalls and exhausted sources', async () => {
  const fails = async (src, code) => assert.rejects(runSource(src), (e) => e.code === code, code);
  await fails('task main() -> Unit { let z = 0; print("\\(1 / z)") }', 'DivideByZero');
  await fails('task main() -> Unit { let big = 9223372036854775807; print("\\(big + 1)") }', 'Overflow');
  await fails(`task boom() -> Unit { let z = 0; print("\\(1 % z)") }
task main() -> Unit { spawn boom(); }`, 'DivideByZero');
  await fails(`task main() -> Unit {
  let t = timer.start(1, 0)
  defer t.close()
  wait { t.Tick => {} }
  wait { t.Tick => {} }
}`, 'StalledRuntime');
  // A dropped repeating timer would keep the run alive forever; once every
  // task has been parked for a quiet second, a collection closes it.
  await fails(`task main() -> Unit {
  timer.start(5, 5)
  let t = timer.start(1, 0)
  defer t.close()
  wait { t.Tick => {} }
  wait { t.Tick => {} }
}`, 'StalledRuntime');
  await fails(`task quick() -> Unit {}
task main() -> Unit {
  let q = spawn quick()
  wait { q.Done => {} }
  wait { q.Done => {} }
}`, 'ExhaustedSource');
  await fails(`task main() -> Unit {
  let t = timer.start(50, 0)
  t.close()
  wait { t.Tick => {} }
}`, 'ClosedSource');
  // an observed child failure, or an explicitly cancelled child, does not fail the run
  assert.deepEqual(await runSource(`task boom() -> Unit { let z = 0; print("\\(1 / z)") }
task forever() -> Unit { let t = timer.start(100000, 0); defer t.close(); wait { t.Tick => {} } }
task main() -> Unit {
  let b = spawn boom()
  wait { b.Done => {}
    b.Error(e) => print(e.code) }
  let f = spawn forever()
  f.cancel()
}`), ['DivideByZero']);
});

test('a loop that always breaks goes on after it', async () => {
  assert.deepEqual(await runSource(`task main() -> Unit {
  loop { break }
  loop { print("in"); break }
  let nothing = loop { loop { break }; break }
  print("after \\(nothing == ())")
}`), ['in', 'after true']);
  const main = 'task main() -> Unit {}\n';
  assert.throws(() => compile(`${main}fn f() -> Int { loop { break } }`), /2:15: function body has type Unit, expected Int$/);
  assert.throws(() => compile(`${main}fn f() -> Never { loop { break } }`), /its body can complete$/);
});

test('a map keeps its order and values whether or not its keys are 0, 1, 2 and so on', async () => {
  // Sets and removals picked at random, mostly of the next key or the last
  // one, against a JavaScript Map. The VM keeps the values of a map in a plain
  // list until a key breaks the sequence.
  let seed = 7;
  const random = (n) => (seed = (seed * 48271) % 2147483647) % n;
  const lines = [], expected = [];
  for (let round = 0; round < 24; round++) {
    const model = new Map();
    lines.push(`  let m${round} = Map<Int, String>.new()`);
    const strays = round % 3 === 0 ? 0 : 6; // of 20 steps
    for (let step = 0; step < 20; step++) {
      const stray = random(20) < strays, n = model.size;
      const key = stray ? random(n + 3) - 1 : n;
      if (random(4) > 0 || n === 0) {
        model.set(key, `${key}.${step}`);
        lines.push(`  m${round}.set(${key}, "${key}.\\(${step})")`); // made as it runs, so it can be collected
      } else {
        const gone = stray ? key : n - 1;
        model.delete(gone);
        lines.push(`  m${round}.remove(${gone})`);
      }
      const probe = random(n + 2) - 1;
      lines.push(`  show(m${round}, ${probe})`);
      expected.push(`${model.size} [${[...model].map(([k, v]) => `${k}=${v}`).join(' ')}] ${[...model.values()].join(' ')} ${model.get(probe) ?? 'none'}`);
    }
  }
  const source = `task show(m: Map<Int, String>, probe: Int) -> Unit {
  let mut pairs = ""
  for k in m.keys() {
    let v = match m.get(k) { Some(v) => v; None => "missing" }
    pairs = if pairs.is_empty() { "\\(k)=\\(v)" } else { "\\(pairs) \\(k)=\\(v)" }
  }
  let mut values = ""
  for v in m.values() { values = if values.is_empty() { v } else { "\\(values) \\(v)" } }
  let at = match m.get(probe) { Some(v) => v; None => "none" }
  print("\\(m.len()) [\\(pairs)] \\(values) \\(at)")
}
task main() -> Unit {
${lines.join('\n')}
}`;
  assert.deepEqual(await runSource(source), expected);
  assert.deepEqual((await runSource(source, { env: { UVSTACK_GC_STRESS: '1' } })), expected);
});

test('for counts from 0 up to an Int', async () => {
  const out = await runSource(`
fn three(m: Map<Int, Int>) -> Int { m.set(m.len(), 0); 3 }
task tick() -> Unit {
  let t = timer.start(0, 0)
  defer t.close()
  wait { t.Tick => {} }
}
task main() -> Unit {
  let asked = Map<Int, Int>.new()
  for x in three(asked) { print("\\(x)") }
  print("asked \\(asked.len())")
  for x in 0 { print("none \\(x)") }
  for x in -5 { print("none \\(x)") }
  let mut n = 3 // changing it does not change how often the loop runs
  let mut sum = 0
  for x in n { n = n + 10; sum = sum + x }
  print("n \\(n), sum \\(sum)")
  let words = ["a", "b", "c", "d", "e"]
  for i in words.len() {
    if i == 1 { continue }
    if i == 4 { break }
    for _ in i { tick() }
    print("\\(i) \\(words.get(i) == Some("d"))")
  }
  for x in 9223372036854775807 { if x == 2 { print("stopped at \\(x)"); break } }
}`);
  assert.deepEqual(out, ['0', '1', '2', 'asked 1', 'n 33, sum 3', '0 false', '2 false', '3 true', 'stopped at 2']);
  const error = (source, message) => assert.throws(() => compile(source), (e) => e.message.includes(message));
  error('task main() -> Unit { for x in true {} }', 'for needs a List, an Array or an Int, found Bool');
  error('fn f(b: Byte) -> Unit { for x in b {} }\ntask main() -> Unit {}', 'for needs a List, an Array or an Int, found Byte');
  // A predicate must end, and a count can be as good as endless.
  error('fn ok(s: String) -> Bool { for x in 3 {}; true }\nnewtype N(String) where ok\ntask main() -> Unit {}', 'counting is not allowed in validator code');
});

test('by sets how far a for moves, and which way', async () => {
  const out = await runSource(`
fn show(label: String, seen: Map<Int, String>) -> Unit { print("\\(label): \\(String.join(seen.values(), " "))") }
task main() -> Unit {
  let seen = Map<Int, String>.new()
  for x in 5 by -1 { seen.set(seen.len(), "\\(x)") }
  for x in 10 by 3 { seen.set(seen.len(), "\\(x)") }
  for x in 9 by 3 { seen.set(seen.len(), "\\(x)") }
  for x in 6 by -2 { seen.set(seen.len(), "\\(x)") }
  for x in 5 by -2 { seen.set(seen.len(), "\\(x)") }
  for x in 2 by 7 { seen.set(seen.len(), "\\(x)") }
  for x in 2 by -7 { seen.set(seen.len(), "\\(x)") }
  show("counts", seen)
  let words = Map<Int, String>.new()
  let list = ["a", "b", "c", "d", "e"]
  for w in list by -1 { words.set(words.len(), w) }
  for w in list by 2 { words.set(words.len(), w) }
  for w in list by -3 { words.set(words.len(), w) }
  show("words", words)
  for x in 0 by -1 { print("none \\(x)") }
  for x in -3 by -1 { print("none \\(x)") }
  for x in -3 by 2 { print("none \\(x)") }
  let by = 3 // a name like any other
  for x in by by -1 { if x == 1 { continue }; print("by \\(x)") }
  // No step may overflow, at either end.
  for x in 9223372036854775807 by 4611686018427387904 { print("up \\(x)") }
  for x in 9223372036854775807 by -9223372036854775808 { print("down \\(x)") }
  for x in -9223372036854775808 by -1 { print("none \\(x)") }
}`);
  assert.deepEqual(out, ['counts: 4 3 2 1 0 0 3 6 9 0 3 6 5 3 1 4 2 0 0 1', 'words: e d c b a a c e e b', 'by 2', 'by 0',
    'up 0', 'up 4611686018427387904', 'down 9223372036854775806']);
  assert.throws(() => compile('task main() -> Unit { for x in 3 by 0 {} }'), /a step of 0 would never end/);
  assert.throws(() => compile('task main() -> Unit { let n = 2; for x in 3 by n {} }'), /expected a whole number to step by but found "n"/);
});

test('an array grows, shrinks and is shared', async () => {
  const out = await runSource(`
record Tree { name: String; kids: Array<Tree> }
fn show(xs: Array<Int>) -> Unit {
  let words = Array<String>.new()
  for x in xs { words.push("\\(x)") }
  print("\\(xs.len()): \\(String.join(words.to_list(), " "))")
}
fn add(xs: Array<Int>, x: Int) -> Unit { xs.push(x) }
fn size(t: Tree) -> Int {
  let mut n = 1
  for kid in t.kids { n = n + size(kid) }
  n
}
task main() -> Unit {
  let xs = Array<Int>.new()
  show(xs)
  for x in 5 { add(xs, x * x) }
  let same = xs
  same[1] = -1
  xs[xs.len() - 1] = xs[2] + xs[3]
  show(xs)
  print("\\(xs == same) \\(xs == Array.from_list(xs.to_list())) \\(xs.get(1) == Some(-1)) \\(xs.get(5) == None) \\(xs.get(-1) == None)")
  let was = xs.to_list()
  loop { match xs.pop() { Some(x) => print("popped \\(x)"); None => break } }
  print("\\(xs.len()) \\(was.len()) \\(xs.pop() == None)")
  xs.push(7)
  show(xs)
  for w in Array.from_list(["a", "b", "c", "d", "e"]) by -2 { print(w) }
  for x in Array.from_list([1, 2, 3]) by 2 { print("\\(x)") }
  let empty: Array<String> = Array.from_list([])
  for w in empty { print(w) }
  for w in empty by -1 { print(w) }
  let bytes = Array<Byte>.from_list([104, 105])
  bytes[1] = 111
  bytes.push(33)
  print(match String.from_utf8(Bytes.from_list(bytes.to_list())) { Some(s) => s; None => "?" })
  // What the loop adds is not visited.
  let growing = Array.from_list([1, 2])
  for x in growing { growing.push(x) }
  show(growing)
  let nested = Array<Array<String>>.new()
  for i in 3 { nested.push(Array<String>.new()); nested[i].push("n\\(i)") }
  nested[2][0] = nested[0][0]
  print("\\(nested[1][0]) \\(nested[2][0])")
  let root = Tree(name = "root", kids = Array<Tree>.new())
  for i in 3 { root.kids.push(Tree(name = "\\(i)", kids = Array<Tree>.new())) }
  root.kids[1].kids.push(Tree(name = "leaf", kids = Array<Tree>.new()))
  print("\\(size(root)) \\(root.kids[1].kids[0].name)")
}`);
  assert.deepEqual(out, ['0: ', '5: 0 -1 4 9 13', 'true false true true true', 'popped 13', 'popped 9', 'popped 4', 'popped -1', 'popped 0',
    '0 5 true', '1: 7', 'e', 'c', 'a', '1', '3', 'ho!', '4: 1 2 1 2', 'n1 n0', '5 leaf']);
});

test('an index reads an item, and stops the program when there is none', async () => {
  assert.deepEqual(await runSource(`
record P { xs: List<Int> }
fn list() -> List<String> { ["a", "b"] }
task main() -> Unit {
  let p = P(xs = [10, 20, 30])
  let az = b"az"
  print("\\(p.xs[0] + p.xs[2]) \\(list()[1]) \\(az[1]) \\([[1], [2, 3]][1][0])")
  let i = 1
  let last = p.xs[
    i + 1
  ]
  print("\\(last)")
  // On a line of its own, a bracket starts a list.
  let all = p.xs
  [i]
  print("\\(all.len())")
}`), ['40 b 122 2', '30', '3']);
  const body = (code) => runSource(`fn at(n: Int) -> Int { n }\ntask main() -> Unit { let xs = Array.from_list(["a", "b"]); let ns = Array.from_list([1, 2]); let l = ["a"]; let ls = [1]; let b = b"ab"\n${code}\nprint("on") }`);
  const none = (i, n) => new RegExp(`IndexOutOfRange: index ${i} is out of range for length ${n}`);
  for (const [code, i, n] of [['print(xs[at(2)])', 2, 2], ['print(xs[at(-1)])', -1, 2], ['print("\\(ns[at(2)])")', 2, 2], ['print("\\(ns[at(-9223372036854775808)])")', '-9223372036854775808', 2],
    ['xs[at(2)] = "c"', 2, 2], ['xs[at(-1)] = "c"', -1, 2], ['ns[ns.len()] = 1', 2, 2], ['Array<Int>.new()[0] = 1', 0, 0], ['let _ = Array<Int>.new()[0]', 0, 0],
    ['print(l[at(1)])', 1, 1], ['print("\\(ls[at(-1)])")', -1, 1], ['print("\\(b[at(2)])")', 2, 2], ['print("\\(b[at(-1)])")', -1, 2],
    ['let _ = xs[at(5)]', 5, 2], // an index that nothing reads is checked too
    ['for x in ns { let _ = ns.pop() }', 1, 1]]) await assert.rejects(body(code), none(i, n), code);
  const bad = (code, why) => assert.throws(() => compile(`task main() -> Unit { let m = Map<Int, Int>.new(); let l = [1]; let a = Array.from_list(l); ${code} }`), why);
  bad('let _ = m[1]', /Map<Int,Int> cannot be indexed; use get, since a key may be missing/);
  bad('let _ = 1[1]', /Int cannot be indexed/);
  bad('let _ = l["s"]', /index has type String, expected Int/);
  bad('l[0] = 1', /only the items of an Array can be replaced, not those of List<Int>/);
  bad('b"a"[0] = 1', /not those of Bytes/);
  bad('a[0] = "s"', /expression has type String, expected Int/);
  bad('let s = Set<Array<Int>>.new()', /Array<Int> cannot be a Set key/);
  bad('let _ = a.encode()', /no method encode/);
  assert.throws(() => compile('fn ok(s: String) -> Bool { s.bytes()[0] == 65 }\nnewtype N(String) where ok\ntask main() -> Unit {}'), /indexing is not allowed in validator code/);
  assert.throws(() => compile('fn ok(s: String) -> Bool { Array.from_list([1]).len() == 1 }\nnewtype N(String) where ok\ntask main() -> Unit {}'), /not allowed in validator code/);
  assert.throws(() => compile('@wire record R { a: Array<Int> }\ntask main() -> Unit {}'), /wire/);
  assert.throws(() => compile('record Array { a: Int }\ntask main() -> Unit {}'), /Array is a built-in type name/);
});

test('what an old array comes to hold is kept, and its order of evaluation', async () => {
  assert.deepEqual(await runSource(`
fn say(s: String, n: Int) -> Int { print(s); n }
task main() -> Unit {
  let rows = Array<Array<String>>.new()
  let words = Array<String>.new()
  for i in 40 { rows.push(Array<String>.new()); words.push("") }
  for round in 60 {
    for i in 40 {
      rows[i].push("\\(round).\\(i)")
      words[i] = "\\(i):\\(round)"
      if round % 3 == 0 { let _ = rows[i].pop() }
      if round % 20 == 19 { rows[i] = Array.from_list(rows[i].to_list()) }
    }
    let tick = timer.start(0, 0)
    defer tick.close()
    wait { tick.Tick => {} }
  }
  let mut right = 0
  for i in 40 {
    if rows[i].len() == 40 && rows[i][39] == "59.\\(i)" && rows[i][0] == "1.\\(i)" && words[i] == "\\(i):59" { right = right + 1 }
  }
  print("\\(right)")
  let ns = Array.from_list([1, 2, 3])
  ns[say("index", 1)] = say("value", 5)
  print("\\(ns[1])")
}`), ['40', 'index', 'value', '5']);
});

test('an enum with no fields is a number wherever a value can be', async () => {
  const out = await runSource(`
enum Color { Red; Green; Blue }
@wire enum Level { Low = 7; High = 300 }
@wire record Reading { level: Level; more: List<Level>; last: Option<Level>; pair: (Level, Int) }
record Car { color: Color; name: String; spare: Option<Color> }
enum Job { Paint(Color, Car, Color); Wait }
fn shown(c: Color) -> String { match c { Red => "red"; Green => "green"; Blue => "blue" } }
fn next(c: Color) -> Color { match c { Red => Green; Green => Blue; Blue => Red } }
fn of(level: Level) -> String { if level == High { "high" } else { "low" } }
fn painted(job: Job) -> Car {
  match job {
    Paint(from, car, to) => Car(color = if car.color == from { to } else { car.color }, name = car.name, spare = Some(from))
    Wait => Car(color = Red, name = "none", spare = None)
  }
}
task later(c: Color) -> Color { next(c) }
task main() -> Unit {
  let car = Car(color = Red, name = "a", spare = None)
  let blue = painted(Job.Paint(Red, car, Blue))
  print("\\(shown(blue.color)) \\(blue.spare == Some(Red)) \\(blue == car) \\(blue == Car(color = Blue, name = "a", spare = Some(Red)))")
  let all = [Color.Red, Green, Blue]
  print("\\(all[1] == Green) \\(all == [Red, Green]) \\(all.append(Red).len()) \\(all.get(5) == None) \\(all.get(2) == Some(Blue))")
  let changing = Array.from_list(all)
  changing[0] = Blue
  changing.push(next(Blue))
  for c in changing { print(shown(c)) }
  let count = Map<Color, Int>.new()
  for c in changing { count.set(c, match count.get(c) { Some(n) => n + 1; None => 1 }) }
  for c in count.keys() { print("\\(shown(c)) \\(count.get(c) == Some(2))") }
  count.remove(Blue)
  let seen = Set<Color>.new()
  seen.insert(Green)
  print("\\(count.len()) \\(count.get(Blue) == None) \\(seen.contains(Green)) \\(seen.contains(Red))")
  let named = Map<Int, Color>.new()
  named.set(4, Blue)
  named.set(9, Green)
  print("\\(named.values() == [Blue, Green]) \\(named.get(4) == Some(Blue)) \\(named.get(5) == None)")
  let pairs = Map<(Color, Bool), String>.new()
  pairs.set((Red, true), "yes")
  print("\\(pairs.get((Red, true)) == Some("yes")) \\(pairs.get((Green, true)) == None) \\(pairs.get((Red, false)) == None)")
  let reading = Reading(level = High, more = [Low, High], last = Some(Low), pair = (High, 5))
  match String.from_utf8(reading.encode_json()) { Some(json) => print(json); None => {} }
  print("\\(reading.encode() == Bytes.from_list([172, 2, 2, 7, 172, 2, 1, 7, 172, 2, 10])) \\(Reading.decode(reading.encode()) == Ok(reading))")
  print("\\(Reading.decode_json(reading.encode_json()) == Ok(reading)) \\(Reading.decode(b"\\x08")  == Err(InvalidTag))")
  match Level.decode(b"") { Ok(level) => print(of(level)); Err(why) => print("\\(why == UnexpectedEnd) \\(why == InvalidTag)") }
  print(shown(later(Green)))
  let task_of = spawn later(Blue)
  wait { task_of.Done(c) => print(shown(c)); task_of.Error(e) => log(e) }
}`);
  assert.deepEqual(out, ['blue true false true', 'true false 4 true true', 'blue', 'green', 'blue', 'red', 'blue true', 'green false', 'red false', '2 true true false', 'true true true', 'true true true',
    '{"level":"High","more":["Low","High"],"last":{"Some":"Low"},"pair":["High","5"]}', 'true true', 'true true', 'true false', 'blue', 'red']);
});

test('a match tests a value once and takes the first arm that fits', async () => {
  const out = await runSource(`
enum Op { Add; Push(Int); Jump(Int, Bool); Call(String, List<Int>); Nop }
fn name(op: Op) -> String {
  match op {
    Jump(0, _) => "start"
    Push(0) => "zero"
    Jump(to, true) => "back \\(to)"
    Push(n) => if n < 0 { "minus" } else { "push" }
    Call("print", args) => "print \\(args.len())"
    Add => "add"
    Jump(_, back) => "on \\(back)"

    other => if other == Op.Nop { "nop" } else { "call" }
  }
}
task main() -> Unit {
  for op in [Op.Add, Op.Push(0), Op.Push(3), Op.Push(-1), Op.Jump(0, true), Op.Jump(2, true), Op.Jump(2, false), Op.Call("print", [1, 2]), Op.Call("f", []), Op.Nop] { print(name(op)) }
}`);
  assert.deepEqual(out, ['add', 'zero', 'push', 'minus', 'start', 'back 2', 'on false', 'print 2', 'call', 'nop']);
  // Sixty arms, and one switch between them.
  const cases = Array.from({ length: 60 }, (_, i) => `C${i}`);
  const module = listing(compile(`enum Big { ${cases.map((c, i) => (i % 2 ? c : `${c}(Int)`)).join('; ')} }
fn at(b: Big) -> Int { match b { ${cases.map((c, i) => (i % 2 ? `${c} => ${i}` : `${c}(n) => n + ${i}`)).join('; ')} } }
task main() -> Unit { print("\\(at(Big.C59)) \\(at(Big.C10(5)))") }`));
  assert.equal(module.functions[0].code.filter((ins) => ins[0] === 'SWITCH').length, 1);
  // A few of very many, by name and with what they hold.
  const many = Array.from({ length: 3000 }, (_, i) => `C${i}`);
  assert.deepEqual(await runSource(`enum Plain { ${many.join('; ')} }
enum Held { ${many.map((c, i) => (i % 3 ? c : `${c}(Int, String)`)).join('; ')} }
fn plain(p: Plain) -> Int { match p { C2999 => 1; C0 => 2; C1500 => 3; _ => 4 } }
fn held(h: Held) -> String { match h { C2997(n, s) => "\\(s)\\(n)"; C1 => "one"; C0(5, _) => "five"; C0(_, s) => s; C1500(n, _) => "\\(n)"; _ => "none" } }
fn only(h: Held) -> Int { match h { C1500(n, _) => n; _ => -1 } }
task main() -> Unit {
  print("\\(plain(C0)) \\(plain(C1)) \\(plain(C1499)) \\(plain(C1500)) \\(plain(C2998)) \\(plain(C2999))")
  for h in [Held.C2997(7, "n"), Held.C2999, Held.C1, Held.C2, Held.C0(5, "a"), Held.C0(6, "b"), Held.C1500(9, "c"), Held.C3(1, "d")] { print("\\(held(h)) \\(only(h))") }
}`.replaceAll(/plain\((C\d+)\)/g, 'plain(Plain.$1)')), ['2 4 4 3 4 1', 'n7 -1', 'none -1', 'one -1', 'none -1', 'five -1', 'b -1', '9 9', 'none -1']);
  // A pair that is only taken apart is never made.
  const pair = listing(compile('fn f(a: Int, b: Option<Int>) -> Int { match (a, b) { (0, Some(n)) => n; (_, None) => 1; (n, _) => n } }\ntask main() -> Unit { f(1, None); }'));
  assert.ok(!pair.functions[0].code.some((ins) => ins[0] === 'RECORD'));
});

test('an object is shared, and only its mut fields change', async () => {
  assert.deepEqual(await runSource(`object Count { mut n: Int; name: String; mut last: String }
object Empty {}
record Held { count: Count }
fn bump(c: Count, by: Int) -> Int { c.n = c.n + by; c.last = "by \\(by)"; c.n }
fn say(what: String) -> Int { print(what); what.bytes().len() }
fn pick(c: Count, what: String) -> Count { print(what); c }
task later(c: Count) -> Unit { let t = timer.start(0, 1); defer t.close(); wait { t.Tick => { c.n = 100 } } }
task main() -> Unit {
  let a = Count(n = 1, name = "a", last = "")
  let b = a
  let held = Held(count = a)
  let all = [a, b, held.count]
  print("\\(bump(b, 2)) \\(bump(held.count, 3)) \\(a.n) \\(all[2].last) \\(all[0].name)")
  // The old value is read before the new one is stored, and the object before the value.
  print("\\(a.n + { a.n = 50; a.n } + a.n)")
  pick(a, "object").n = say("value")
  print("\\(a.n)")
  // Two are equal when they are one.
  let twin = Count(n = a.n, name = a.name, last = a.last)
  print("\\(a == b) \\(a == twin) \\(a != twin) \\(Some(a) == Some(b)) \\([a] == [twin]) \\(held == Held(count = b)) \\(Empty() == Empty())")
  later(a)
  print("\\(b.n)")
}`), ['3 6 6 by 3 a', '106', 'object', 'value', '5', 'true false true true false true false', '100']);
  const error = (src, message) => assert.throws(() => compile(`object O { mut n: Int; m: Int }\nrecord R { n: Int }\ntask main() -> Unit {}\n${src}`), (e) => e instanceof UvstackError && e.message.includes(message), message);
  error('fn f(r: R) -> Unit { r.n = 1 }', 'the fields of a record do not change: declare app.R as an object with `mut n`');
  error('fn f(o: O) -> Unit { o.m = 1 }', 'm is not declared `mut` in app.O');
  error('fn f(o: O) -> Unit { o.x = 1 }', 'app.O has no field x');
  error('fn f(o: O) -> Unit { o.n = "s" }', 'expected Int');
  error('fn f(o: Set<O>) -> Unit {}', 'app.O cannot be a Set key');
  error('@wire record W { o: O }', 'without a wire schema');
  error('@wire object W { n: Int }', '@wire applies to enum, record and newtype declarations');
  error('record Q { mut n: Int }', 'declare it as an object');
  error('object Q { mut next: Q }', 'can never be built');
});

test('objects refer to one another in cycles, and are collected with what they hold', async () => {
  assert.deepEqual(await runSource(`object Node { value: Int; mut prev: Option<Node>; mut next: Option<Node>; mut note: String }
object Ring { mut first: Option<Node>; mut size: Int }
fn add(r: Ring, value: Int) -> Unit {
  let made = Node(value = value, prev = None, next = None, note = "")
  match r.first {
    None => { made.next = Some(made); made.prev = Some(made); r.first = Some(made) }
    Some(first) => match first.prev {
      Some(last) => { made.prev = Some(last); made.next = Some(first); last.next = Some(made); first.prev = Some(made) }
      None => {}
    }
  }
  r.size = r.size + 1
}
fn drop(r: Ring, node: Node) -> Unit {
  match (node.prev, node.next) {
    (Some(p), Some(n)) => { p.next = Some(n); n.prev = Some(p); r.size = r.size - 1; if r.first == Some(node) { r.first = Some(n) } }
    _ => {}
  }
}
fn sum(r: Ring) -> Int {
  let mut total = 0
  let mut at = r.first
  for _ in r.size { match at { Some(n) => { total = total + n.value; n.note = "\\(n.note)."; at = n.next }; None => {} } }
  total
}
task tick() -> Unit { let t = timer.start(0, 1); defer t.close(); wait { t.Tick => {} } }
task main() -> Unit {
  let kept = Ring(first = None, size = 0)
  for i in 300 { add(kept, i) }
  for round in 40 {
    // A ring that nothing keeps, and an old one that comes to hold what is new.
    let lost = Ring(first = None, size = 0)
    for i in 50 { add(lost, i) }
    match kept.first { Some(first) => { drop(kept, first); add(kept, first.value) }; None => {} }
    if round % 8 == 0 { print("\\(sum(kept)) \\(kept.size) \\(sum(lost))"); tick() }
  }
  match kept.first { Some(first) => print("\\(first.value) \\(first.note)"); None => {} }
}`), [...Array(5).fill('44850 300 1225'), '40 .....']);
  // A timer that only a dropped cycle holds is closed, so the program ends.
  assert.deepEqual(await runSource(`object Holder { t: Timer; mut me: Option<Holder> }
fn make() -> Unit { let h = Holder(t = timer.start(3600000, 0), me = None); h.me = Some(h) }
task main() -> Unit { for i in 20 { make() }; print("done") }`), ['done']);
});

test('random changes to objects end as a model of them says', async () => {
  let seed = 7;
  const random = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >> 8) % n; };
  const objects = Array.from({ length: 6 }, (_, i) => ({ id: i, n: i, b: false, s: `s${i}`, xs: [i], next: null, c: 'Red', y: i }));
  const body = [], colors = ['Red', 'Green', 'Blue'];
  const show = (o) => `${o.id} ${o.n} ${o.b} ${o.s} ${o.xs.length} ${o.next ? o.next.n : 'none'} ${colors.indexOf(o.c)} ${o.y}`;
  const out = [];
  for (let i = 0; i < 600; i++) {
    const a = random(6), b = random(6), x = objects[a], y = objects[b], k = random(100);
    switch (random(10)) {
      case 0: body.push(`o${a}.n = o${b}.n + ${k}`); x.n = y.n + k; break;
      case 1: body.push(`o${a}.b = o${b}.n > ${k * 5}`); x.b = y.n > k * 5; break;
      case 2: body.push(`o${a}.s = "\\(o${b}.s.bytes().slice(0, 1).len())-${k}"`); x.s = `1-${k}`; break;
      case 3: body.push(`o${a}.xs = o${b}.xs.append(${k})`); x.xs = [...y.xs, k]; break;
      case 4: body.push(`o${a}.next = ${k % 4 ? `Some(o${b})` : 'None'}`); x.next = k % 4 ? y : null; break;
      case 5: body.push(`match o${a}.next { Some(n) => { n.n = n.n - ${k}; n.y = ${k} }; None => { o${a}.y = ${k * 2} } }`); if (x.next) { x.next.n -= k; x.next.y = k; } else x.y = k * 2; break;
      case 6: body.push(`o${a}.c = ${colors[k % 3]}`); x.c = colors[k % 3]; break;
      case 7: body.push(`o${a}.xs = o${b}.xs`); x.xs = y.xs; break;
      case 8: body.push(`o${a}.y = twice(o${a}, o${b})`); x.n = Math.trunc(x.n / 2); y.n += 1; x.y = x.n + y.n; break;
      default: body.push(`print(show(o${a}))`); out.push(show(x));
    }
  }
  assert.deepEqual(await runSource(`enum Color { Red; Green; Blue }
object O { id: Int; mut n: Int; mut b: Bool; mut s: String; mut xs: List<Int>; mut next: Option<O>; mut c: Color; mut y: Int }
fn twice(p: O, q: O) -> Int { p.n = p.n / 2; q.n = q.n + 1; p.n + q.n }
fn show(o: O) -> String {
  let next = match o.next { Some(n) => "\\(n.n)"; None => "none" }
  let c = match o.c { Red => 0; Green => 1; Blue => 2 }
  "\\(o.id) \\(o.n) \\(o.b) \\(o.s) \\(o.xs.len()) \\(next) \\(c) \\(o.y)"
}
task main() -> Unit {
${objects.map((_, i) => `  let o${i} = O(id = ${i}, n = ${i}, b = false, s = "s${i}", xs = [${i}], next = None, c = Red, y = ${i})`).join('\n')}
  ${body.join('\n  ')}
}`), out);
});

test('continue can be the last thing in a loop', async () => {
  assert.deepEqual(await runSource(`task main() -> Unit {
  for x in [1, 2, 3] { print("\\(x)"); if x == 2 { continue } }
  for x in [4, 5] { if x == 4 { if true { continue } }; print("\\(x)") }
  let mut n = 0
  loop { n = n + 1; if n == 3 { break }; if n == 1 { continue } }
  print("n \\(n)")
}`), ['1', '2', '3', '5', 'n 3']);
});

test('a local called endpoint does not get in the way of udp.bind', () => {
  compile('task main() -> Unit { let endpoint = 1; let s = udp.bind("127.0.0.1", 0); s.close() }');
});

test('a name that JavaScript objects inherit is a name like any other', () => {
  const main = 'task main() -> Unit {}\n';
  compile(`${main}record toString { constructor: Int }\nfn valueOf(a: toString) -> Int { a.constructor }\nfn f(a: toString) -> Int { valueOf(a) }`);
  assert.throws(() => compile(`${main}fn f(a: constructor) -> Unit {}`), /2:9: unknown type constructor$/);
  assert.throws(() => compile(`${main}fn f() -> Unit { toString() }`), /unknown function toString$/);
  assert.throws(() => compile(`${main}fn f() -> Unit { constructor.x() }`), /unknown name constructor$/);
});

test('a predicate is checked once for each function it can reach', { timeout: 10000 }, () => {
  // Each step is called along two paths, so there are 2^60 paths to the last.
  const steps = Array.from({ length: 60 }, (_, i) => `
fn a${i}(s: String) -> Bool { b${i}(s) && c${i}(s) }
fn b${i}(s: String) -> Bool { a${i + 1}(s) }
fn c${i}(s: String) -> Bool { a${i + 1}(s) }`);
  compile(`task main() -> Unit {}\nnewtype N(String) where a0${steps.join('')}\nfn a60(s: String) -> Bool { true }`);
});

test('static errors', () => {
  const rejects = (src, pattern) => assert.throws(() => compile(src), (e) => e instanceof UvstackError && pattern.test(e.message), String(pattern));
  const main = (body) => `task main() -> Unit {\n${body}\n}`;
  rejects('fn f() -> Unit {}', /task main/);
  rejects(main('let x = 1\nx = 2'), /let mut/);
  rejects(main('let x: Byte = 256'), /Byte/);
  rejects(main('let x = 1\nlet x = 2'), /already defined/);
  rejects(main('break'), /outside a loop/);
  rejects(main('let x = if true { 1 } else { "s" }'), /different types/);
  rejects(main('let o: Option<Int> = None\nmatch o { Some(v) => {} }'), /not exhaustive/);
  rejects(main('let o: Option<Int> = None\nmatch o { _ => {}\nNone => {} }'), /never match/);
  rejects(main('let n = 1\nmatch n { 1 => {} }'), /not exhaustive/);
  rejects(main('let t = timer.start(1, 0)\nwait { t.Tick => {}\nt.Tick => {} }'), /twice/);
  rejects(main('let t = timer.start(1, 0)\nwait { t.Exit(s) => {} }'), /no event kind/);
  rejects(`fn f(t: Timer) -> Unit { wait { t.Tick => {} } }\n${main('')}`, /only allowed in a task/);
  rejects(`task t() -> Unit {}\nfn f() -> Unit { t() }\n${main('')}`, /only allowed in a task/);
  rejects(`task t() -> Unit {}\n${main('defer t()')}`, /defer/);
  rejects(`enum E { A = 1 }\n${main('')}`, /@wire/);
  rejects(`@wire enum E { A }\n${main('')}`, /explicit tag/);
  rejects(`fn show(t: T) -> String { t.base() }\nfn valid(s: Int) -> Bool { true }\nnewtype T(String) where valid\n${main('')}`, /predicate valid must be a fn\(String\) -> Bool/);
  rejects(`@wire record R { m: Map<Int, Int> }\n${main('')}`, /wire schema/);
  rejects(`@wire record R { next: Option<R>\n m: Map<Int, Int> }\n${main('')}`, /wire schema/);
  rejects(`@wire record A { b: Option<B> }\n@wire record B { a: Option<A>\n c: C }\nrecord C { n: Int }\n${main('')}`, /wire schema/);
  rejects(`record R { next: Option<R> }\n${main('let b = R(next = None).encode()')}`, /no method encode/);
  rejects(`record R { next: Option<R> }\n@wire record W { r: R }\n${main('')}`, /wire schema/);
  rejects(`record R { next: Option<R> }\n${main('let m = Map<R, Int>.new()')}`, /key: app\.R contains itself/);
  rejects(`@wire record R { next: Option<R> }\n${main('let m = Map<R, Int>.new()')}`, /key: app\.R contains itself/);
  rejects(`record R { next: Option<R> }\n${main('let s = Set<(Int, R)>.new()')}`, /key: app\.R contains itself/);
  rejects(`record R { kids: Set<R> }\n${main('')}`, /key: app\.R contains itself/);
  // D reaches itself only through C, A and B, which are resolved before it.
  rejects(`record A { b: B }\nrecord B { c: Option<C>\n d: Option<D> }\nrecord C { a: Option<A> }\nrecord D { c: Option<C> }\n${main('let m = Map<D, Int>.new()')}`, /key: app\.D contains itself/);
  rejects(`record A { b: B }\nrecord B { c: Option<C>\n d: Option<D>\n m: Map<D, Int> }\nrecord C { a: Option<A> }\nrecord D { c: Option<C> }\n${main('')}`, /key: app\.D contains itself/);
  rejects(`record R { next: R }\n${main('')}`, /R can never be built/);
  rejects(`enum E { A(E)\n B(Int, E) }\n${main('')}`, /E can never be built/);
  rejects(`record A { b: B }\nrecord B { a: A }\n${main('')}`, /can never be built/);
  rejects(`record W { r: R }\nrecord R { next: R }\n${main('')}`, /R can never be built/);
  rejects(`fn p(s: String) -> Bool { true }\nnewtype N(N) where p\n${main('')}`, /must be String/);
  rejects(`fn p(s: String) -> Bool { print(s); true }\nnewtype N(String) where p\n${main('')}`, /validator/);
  rejects(main('let x = 1 < 2 < 3'), /chained/);
  rejects(main('let m = Map<List<Int>, Int>.new()'), /key/);
  rejects(main('print(1)'), /does not accept/);
});

test('a handle a let owns must be closed in its block, unless handed on', () => {
  const rejects = (body, name) => assert.throws(() => compile(`task use(t: Timer) -> Unit {}\ntask main() -> Unit {\n${body}\n}`),
    (e) => e instanceof UvstackError && e.message.includes(`${name} is opened and never closed`), name);
  const accepts = (body) => compile(`task use(t: Timer) -> Unit {}\nfn keep(t: Timer) -> Timer { t }\ntask main() -> Unit {\n${body}\n}`);
  rejects('let t = timer.start(1, 0)', 't');
  rejects('let t = timer.start(1, 0)\nwait { t.Tick => {} }', 't');
  rejects('let g = signal.watch("SIGINT")\ng.released()', 'g');
  rejects('let c = process.spawn("true", [])\nwait { c.Exit(s) => {}\nc.Error(e) => {} }', 'c');
  rejects('if true {\n  let t = timer.start(1, 0)\n}\nprint("x")', 't');
  rejects('loop {\n  let t = timer.start(1, 0)\n  wait { t.Tick => break }\n}', 't');
  rejects('let out = fs.stdout()', 'out'); // a duplicate the program owns
  accepts('let t = timer.start(1, 0)\ndefer t.close()\nwait { t.Tick => {} }');
  accepts('let t = timer.start(1, 0)\nwait { t.Tick => {} }\nt.close()');
  accepts('let t = timer.start(1, 0)\nif false { t.close() }'); // one path is enough
  accepts('let t = timer.start(1, 0)\nuse(t)'); // handed to a routine
  accepts('let t = timer.start(1, 0)\nlet kept = [t]'); // stored
  accepts('let t = keep(timer.start(1, 0))\nlet alias = t\nalias.close()'); // an alias borrows
  accepts('let mut t = timer.start(1, 0)'); // reassignable bindings are not checked
  accepts('let _ = timer.start(1, 0)');
  accepts('let out = io.stdout()\nlet input = io.stdin()'); // views of the runtime's own
  accepts('let t = timer.start(1, 0)\ndefer t.close()\nlet u = t.released()');
});

test('the calculator example', () => {
  const file = tempFile(build(fs.readFileSync(new URL('../examples/calc.uvs', import.meta.url), 'utf8')));
  const calc = (...args) => { const r = vmSync([file, ...args]); return [r.status, r.stdout + r.stderr]; };
  assert.deepEqual(calc('2 * (3 + 4) - 10 / 3'), [0, '((2 * (3 + 4)) - (10 / 3)) = 11\n']);
  assert.deepEqual(calc('8', '-', '3', '-', '2'), [0, '((8 - 3) - 2) = 3\n']);
  assert.deepEqual(calc('-(2+3)*4'), [0, '(-(2 + 3) * 4) = -20\n']);
  for (const [text, error] of [['(1', 'expected )'], ['1 2', 'expected an operator'], ['2*', 'expected a number'],
    ['3 $ 4', 'unexpected character at 3'], ['4/(2-2)', 'division by zero'], ['99999999999999999999', '99999999999999999999 is too large']]) {
    assert.deepEqual(calc(text), [2, `calc: ${error}\n`]);
  }
});
