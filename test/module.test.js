// Binary module format, assembler and verifier.
import test from 'node:test';
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { assemble, disassemble, encodeModule, decodeModule, compile, FormatError } from '../src/index.js';
import { hex, runSource, tempFile, vmSync, check as checkBytes, VerifyError, LoadError, VM_PATH } from './helpers.js';

const MINIMAL = hex(`55 56 53 42 00 05  01 06 01 04 6D 61 69 6E  02 01 00  03 01 00
  04 06 01 00 01 00 00 00  05 06 01 02 00 42 00 00  06 01 00`);
const asm = (body, meta = '') => `.module 0.5\n${meta}\n${body}\n.entry main`;
const check = (text) => checkBytes(encodeModule(assemble(text)));

test('minimal module from the specification', () => {
  const mod = decodeModule(MINIMAL);
  assert.deepEqual(mod.functions[0].code, [['UNIT'], ['RET']]);
  checkBytes(MINIMAL);
  assert.deepEqual(encodeModule(mod), MINIMAL);
});

test('hello assembly runs; INT -1 encodes as 03 7f', async () => {
  const text = asm('.func task main [] -> 0 locals []\n CONST "hello"\n NATIVE core.print\n RET\n.end', '.import [0,"core.print",[4],0,0]');
  assert.deepEqual(await runSource(text), ['hello']);
  const bytes = encodeModule(assemble(asm('.func task main [] -> 0 locals []\n INT -1\n DROP\n UNIT\n RET\n.end')));
  assert.ok(Buffer.from(bytes).includes(Buffer.from([0x03, 0x7f, 0x08])));
  assert.equal(decodeModule(bytes).functions[0].code[0][1], -1n);
});

/** MINIMAL with another body section payload. */
const withBody = (payload) => {
  const body = hex(payload);
  return Uint8Array.from([...MINIMAL.slice(0, 28), 0x05, body.length, ...body, ...MINIMAL.slice(MINIMAL.length - 3)]);
};

test('malformed binaries are rejected', () => {
  const mutate = (fn) => { const b = MINIMAL.slice(); return fn(b) ?? b; };
  const bad = [
    mutate((b) => { b[5] = 2; }),                                  // a 0.2 module
    mutate((b) => Uint8Array.from([...b, 0])),                     // trailing byte
    mutate((b) => { b[b.length - 6] = 0x3f; }),                    // unknown opcode
    mutate((b) => b.slice(0, b.length - 3)),                       // missing entry section
    mutate((b) => { b[7] = 0x86; return Uint8Array.from([...b.slice(0, 8), 0x00, ...b.slice(8)]); }), // overlong length
    mutate((b) => { b[9] = 5; }),                                  // string length past the section
    withBody('01 02 00 42 01 00 01 00 00'),                        // a cleanup handler inside its own range
    withBody('01 02 00 42 01 00 01 02 00'),                        // a cleanup handler past the end
    withBody('01 02 00 42 00 02 00 01 00 01'),                     // overlapping masked ranges
    withBody('01 02 00 42 00 01 01 01'),                           // an empty masked range
  ];
  for (const b of bad) assert.throws(() => checkBytes(b), LoadError);
  for (const b of bad) assert.throws(() => decodeModule(b), FormatError); // the disassembler's reader agrees
  // a reserved type tag
  const withType = Uint8Array.from([...MINIMAL.slice(0, 14), 0x02, 0x02, 0x01, 0x1e, ...MINIMAL.slice(17)]);
  assert.throws(() => decodeModule(withType), /reserved type tag/);
  assert.throws(() => checkBytes(withType), LoadError);
});

test('wait tables name locals and event kinds', () => {
  const text = asm(`.func task main [] -> 0 locals [["interval",6],["deadline",6],["expired",1]]
  INT 50
  INT 50
  UV timer.start
  SETR interval
  INT 1
  INT 0
  UV timer.start
  SETR deadline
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
  UNIT
  RET
.end`, '.type [19,"uv.Timer"]\n.import [1,"timer.start",[3,3],6,0]');
  const mod = assemble(text);
  const code = mod.functions[0].code;
  assert.deepEqual(code[8], ['WAIT_EVENT', [[0, 0, 9], [1, 0, 11]]]);
  checkBytes(encodeModule(mod));
  // the one-line form, with a kind given by name or by ordinal
  const compact = text.replace(/WAIT_EVENT \[[^\]]*\]/, 'WAIT_EVENT interval:Tick:tick deadline:0:expired_tick');
  assert.deepEqual(assemble(compact).functions[0].code, code);
  assert.deepEqual(assemble(disassemble(mod)), mod);
  assert.throws(() => assemble(text.replace('interval Tick', 'interval Exit')), /no event kind Exit/);
});

test('hand-written bytecode: cases with fields, list access, comparisons, deferred calls', async () => {
  const program = (tail) => asm(`.func fn show [["n",3]] -> 0 locals []
  GET n
  CONST "between"
  DROPR
  NATIVE core.int.to_string
  NATIVE core.print
  RET
.end
.func task main [] -> 0 locals [["w",3],["h",3],["d",3]]
  INT 99
  SET d
guarded:
  INT 4
  CONST "a reference between two scalars does not separate them"
  INT 5
  CASE 6 1
  SWAPR
  DROPR
  SWITCH 6 dot rect
dot:
  UNIT
  RET
rect:
  SET h
  SET w
  GET w
  GET h
  IMUL
  CALL show
  DROP
  INT 10
  INT 20
  INT 30
  NATIVE core.list.new
  DUPR
  LIST_LEN
  CALL show
  DROP
${tail}
unguarded:
  GET d
  CALL show
  DROP
  RESUME
  .cleanup guarded unguarded unguarded
.end`, '.type [17,"app.Shape",0,[["Dot",0,[]],["Rect",1,[3,3]]]]\n.type [22,3]\n' +
    '.import [0,"core.int.to_string",[3],4,1]\n.import [0,"core.print",[4],0,0]\n.import [0,"core.list.new",[3,3,3],7,1]');
  const out = await runSource(program(`  INT 2
  LIST_AT
  CALL show
  DROP
  BYTE 3
  BYTE 7
  BLE
  INT 2
  INT 2
  IGE
  EQ
  JFALSE bad
  CONST "a"
  CONST "a"
  EQ_BYTES
  JFALSE bad
  GET d
  CALL show
  DROP
  UNIT
  RET
bad:
  CONST "bad"
  FAIL`));
  // Rect(4, 5) arrives at its SWITCH target as two fields; the deferred call runs last,
  // inline on the way out, or from the landing pad when a trap unwinds the frame.
  assert.deepEqual(out, ['20', '3', '30', '99']);
  await assert.rejects(runSource(program('  INT 3\n  LIST_AT\n  CALL show\n  RET')), (e) => e.code === 'IndexOutOfRange');
});

test('fused instructions behave like the sequences they replace', async () => {
  const meta = '.import [0,"core.int.to_string",[3],4,1]\n.import [0,"core.print",[4],0,0]';
  const program = (body) => asm(`.func fn show [["n",3]] -> 0 locals []
  GET n
  NATIVE core.int.to_string
  NATIVE core.print
  RET
.end
.func task main [] -> 0 locals [["i",3],["sum",3],["s",4]]
${body}
.end`, meta);
  // sum of 0..4 with INC and a compare-and-branch; TEE and TEER keep the value they store
  const out = await runSource(program(`  INT 0
  TEE i
  SET sum
loop:
  GET i
  INT 5
  JIGE done
  GET sum
  GET i
  IADD
  SET sum
  INC i 1
  JMP loop
done:
  GET sum
  IADDI -3
  CALL show
  DROP
  CONST "kept"
  TEER s
  NATIVE core.print
  DROP
  GETR s
  NATIVE core.print
  DROP
  INT 2
  INT 2
  JNE bad
  INT 3
  INT 2
  JILE bad
  INT 2
  INT 3
  JIGT bad
  INT 1
  INT 1
  JILT bad
  INT 7
  INT 7
  JEQ good
bad:
  CONST "bad"
  FAIL
good:
  RET_UNIT`));
  assert.deepEqual(out, ['7', 'kept', 'kept']);
  const overflow = (ins) => program(`  INT 9223372036854775807\n  SET i\n${ins}\n  RET_UNIT`);
  await assert.rejects(runSource(overflow('  INC i 1')), (e) => e.code === 'Overflow');
  await assert.rejects(runSource(overflow('  GET i\n  IADDI 1\n  DROP')), (e) => e.code === 'Overflow');
  for (const [name, body] of Object.entries({
    'INC of a local that is not an Int': '  CONST "s"\n  SETR s\n  INC s 1\n  RET_UNIT',
    'INC of an uninitialized local': '  INC i 1\n  RET_UNIT',
    'TEE of a reference': '  CONST "s"\n  TEE s\n  DROPR\n  RET_UNIT',
    'TEER without a value': '  TEER s\n  DROPR\n  RET_UNIT',
    'RET_UNIT with a value left over': '  INT 1\n  RET_UNIT',
    'compare-and-branch on a Bool and an Int': '  BOOL 1\n  INT 1\n  JEQ 0\n  RET_UNIT',
  })) assert.throws(() => check(program(body)), VerifyError, name);
  assert.throws(() => check(asm('.func task main [] -> 0 locals []\n UNIT\n RET\n.end\n.func fn f [] -> 3 locals []\n RET_UNIT\n.end')), VerifyError);
});

test('the benchmarks compile', () => {
  const dir = new URL('../bench/', import.meta.url);
  for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.uvs'))) compile(fs.readFileSync(new URL(f, dir), 'utf8'));
});

test('the peephole pass threads jumps and fuses pairs without changing behavior', async () => {
  const src = `task main() -> Unit {
  let mut i = 0
  let mut acc = 0
  loop {
    if i == 5 { break }
    if i % 2 == 0 { acc = acc + i } else { acc = i - 1 }
    i = i + 1
  }
  print("\\(acc) \\(i)")
}`;
  const mod = compile(src), ops = mod.functions[0].code.map((ins) => ins[0]);
  for (const op of ['INC', 'JEQ', 'IADDI']) assert.ok(ops.includes(op), op);
  assert.ok(!ops.includes('UNIT'), 'no value is pushed just to be dropped');
  assert.deepEqual(await runSource(src), ['6 5']);
});

test('the compiler drops stores nothing reads and lets dead locals share a slot', async () => {
  // a and b are each read twice, so each needs a slot, but never both at once;
  // the same goes for x and y. Nothing reads err, and c is read once, straight
  // from the stack, so neither gets a slot. t and the copy its defer keeps are
  // live together, and done is a source.
  const src = `task main() -> Unit {
  let a = "one"
  print(a)
  print(a)
  let b = "two"
  print(b)
  print(b)
  let x = 3
  let y = x * x
  print("\\(y) \\(y)")
  let c = "three"
  print(c)
  let t = timer.start(1, 0)
  defer t.close()
  let done = t.released()
  wait { t.Tick => print("tick") }
  t.close()
  wait {
    done.Done => print("released")
    done.Error(err) => print("error")
  }
}`;
  const fn = compile(src).functions[0];
  const names = { 4: 'String', 3: 'Int' };
  assert.deepEqual(fn.locals.map((t) => names[t] ?? 'handle or source').sort(),
    ['Int', 'String', 'handle or source', 'handle or source', 'handle or source']);
  assert.deepEqual(await runSource(src), ['one', 'one', 'two', 'two', '9 9', 'three', 'tick', 'released']);

  // what a defer captured stays in its own slot until the block ends, though its name is dead
  assert.deepEqual(await runSource(`task main() -> Unit {
  let a = "first"
  defer print(a)
  let b = "second"
  print(b)
  print(b)
  let c = "third"
  print(c)
  print(c)
}`), ['second', 'second', 'third', 'third', 'first']);

  // a loop that only a trap leaves: the copy is read by the landing pad alone
  assert.deepEqual(await runSource(`task spin(n: Int) -> Unit {
  let a = "cleanup"
  defer print(a)
  let mut i = n
  loop {
    let b = "pass \\(i)"
    print(b)
    print(b)
    i = i - 1
    print("\\(10 / i)")
  }
}
task main() -> Unit {
  let s = spawn spin(1)
  wait {
    s.Done => print("done")
    s.Error(e) => print(e.code)
  }
}`), ['pass 1', 'pass 1', 'cleanup', 'DivideByZero']);
});

const RELEASE = ['.type [19,"uv.Timer"]', '.type [20,3]', '.type [16,"core.Error",0,[["code",4],["message",4],["native",7]]]',
  '.type [17,"uv.ReleaseEvent",0,[["Done",0,[]],["Error",1,[8]]]]', '.type [26,9]',
  '.import [1,"timer.start",[3,3],6,0]', '.import [1,"handle.released",[6],10,0]', '.import [1,"handle.close",[6],0,0]',
  '.import [0,"core.print",[4],0,0]'].join('\n');

test('AWAIT submits an operation and branches on the event of its request', async () => {
  const program = (tail) => asm(`.func task main [] -> 0 locals [["t",6]]
  INT 1000
  INT 0
  UV timer.start
  SETR t
  GETR t
  UV handle.close
  DROP
  GETR t
${tail}
done:
  CONST "released"
  NATIVE core.print
  RET
failed:
  DROPR
  UNIT
  RET
.end`, RELEASE);
  assert.deepEqual(await runSource(program('  AWAIT handle.released done failed')), ['released']);
  const mod = assemble(program('  AWAIT handle.released done failed'));
  assert.deepEqual(mod.functions[0].code[8], ['AWAIT', 1, [9, 12]]);
  assert.deepEqual(assemble(disassemble(mod)), mod);
  for (const [name, tail] of Object.entries({
    'a target per event kind': '  AWAIT handle.released done',
    'the Error target must take the error': '  AWAIT handle.released done done',
    'an operation that returns a Source': '  AWAIT handle.close done failed',
    'nothing beneath the arguments': '  INT 1\n  SET n\n  AWAIT handle.released done failed'.replace('INT 1\n  SET n\n', 'DROPR\n  INT 1\n  GETR t\n'),
  })) assert.throws(() => check(program(tail)), VerifyError, name);
});

test('the compiler turns a request and the wait on it into AWAIT', () => {
  const ops = (body) => compile(`task main() -> Unit {\n let t = timer.start(1, 0)\n defer t.close()\n${body}\n}`).functions[0].code.map((i) => i[0]);
  const both = 'wait { r.Done => {}\n r.Error(e) => log(e) }';
  assert.ok(ops(` let r = t.released()\n ${both}`).includes('AWAIT'));
  assert.ok(ops(` let r = t.released()\n let n = ${both.replace('{}', '1').replace('log(e)', '2')}`).includes('AWAIT'));
  // not when the request is used again, the wait is partial, or something comes between
  assert.ok(!ops(` let r = t.released()\n ${both}\n r.dispose()`).includes('AWAIT'));
  assert.ok(!ops(` let r = t.released()\n wait { r.Done => {} }`).includes('AWAIT'));
  assert.ok(!ops(` let r = t.released()\n t.close()\n ${both}`).includes('AWAIT'));
  assert.ok(!ops(` let r = t.released()\n wait { r.Done => {}\n r.Error(e) => log(e)\n t.Tick => {} }`).includes('AWAIT'));
});

test('verifier rejects invalid modules before execution', () => {
  const timer = '.type [19,"uv.Timer"]\n.import [1,"timer.start",[3,3],6,0]';
  const object = '.type [29,"app.O",[["n",3,1],["m",3,0]]]';
  const plain = '.type [17,"app.Lamp",0,[["On",0,[]],["Off",1,[]]]]';
  const main = (body, locals = '[]') => `.func task main [] -> 0 locals ${locals}\n${body}\n.end`;
  const start = ' INT 1\n INT 0\n UV timer.start\n SETR t\n';
  const cases = {
    'branch into another procedure': asm(`.func fn other [] -> 0 locals []\n UNIT\n UNIT\n DROP\n RET\n.end\n${main(' JMP 3')}`),
    'jump past the final instruction': asm(main(' BOOL 1\n JFALSE 4\n UNIT\n RET')),
    'fallthrough past the end': asm(main(' UNIT\n DROP')),
    'uninitialized local at a join': asm(main(' BOOL 1\n JFALSE skip\n INT 1\n SET x\nskip:\n GET x\n DROP\n UNIT\n RET', '[["x",3]]')),
    'wait for a process event on a timer': asm(main(`${start} WAIT_EVENT t:1:done\ndone:\n UNIT\n RET`, '[["t",6]]'), timer),
    'wait on a local that is not a source': asm(main(' INT 1\n SET n\n WAIT_EVENT n:0:done\ndone:\n UNIT\n RET', '[["n",3]]')),
    'wait on an uninitialized local': asm(main(' WAIT_EVENT t:0:done\ndone:\n UNIT\n RET', '[["t",6]]'), timer),
    'the same arm twice': asm(main(`${start} WAIT_EVENT t:0:done t:0:done\ndone:\n UNIT\n RET`, '[["t",6]]'), timer),
    'wait target expecting a field the kind lacks': asm(main(`${start} WAIT_EVENT t:0:done\ndone:\n DROP\n UNIT\n RET`, '[["t",6]]'), timer),
    'join with mismatched types': asm(main(' BOOL 1\n JFALSE b\n INT 1\n JMP j\nb:\n CONST "s"\nj:\n DROP\n UNIT\n RET')),
    'RESUME in ordinary code': asm(main(' RESUME')),
    'a landing pad that returns': asm(main('a:\n UNIT\n DROP\n UNIT\n RET\npad:\n UNIT\n RET\n .cleanup a pad pad')),
    'a landing pad that waits': asm(main(`${start}a:\n UNIT\n DROP\n UNIT\n RET\npad:\n WAIT_EVENT t:0:done\ndone:\n RESUME\n .cleanup a pad pad`, '[["t",6]]'), timer),
    'a landing pad that spawns': asm(`.func task t [] -> 0 locals []\n UNIT\n RET\n.end\n${main('a:\n UNIT\n RET\npad:\n SPAWN t\n DROPR\n RESUME\n .cleanup a pad pad')}`),
    'ordinary code joining a landing pad': asm(main('a:\n UNIT\n DROP\n JMP pad\npad:\n RESUME\n .cleanup a pad pad')),
    'a landing pad reading a local set inside its range': asm(main('a:\n INT 1\n SET x\n UNIT\n RET\npad:\n GET x\n DROP\n RESUME\n .cleanup a pad pad', '[["x",3]]')),
    'a landing pad with values on the stack at RESUME': asm(main('a:\n UNIT\n RET\npad:\n UNIT\n RESUME\n .cleanup a pad pad')),
    'a wait in a masked range': asm(main(`${start}a:\n WAIT_EVENT t:0:done\ndone:\n UNIT\n RET\n .masked a done`, '[["t",6]]'), timer),
    'unreachable instruction': asm(main(' UNIT\n RET\n UNIT\n RET')),
    'stack underflow': asm(main(' DROP\n UNIT\n RET')),
    'RET with extra values': asm(main(' UNIT\n UNIT\n RET')),
    'wait in a fn': asm(`.func fn f [["t",6]] -> 0 locals []\n WAIT_EVENT t:0:d\nd:\n UNIT\n RET\n.end\n${main(' UNIT\n RET')}`, timer),
    'CASE without its fields': asm(main(' CASE 6 1\n DROPR\n UNIT\n RET'), '.type [20,3]'),
    'CASE with a field of the wrong type': asm(main(' CONST "x"\n CASE 6 1\n DROPR\n UNIT\n RET'), '.type [20,3]'),
    'SWITCH with too few targets': asm(main(' CASE 6 0\n SWITCH 6 a\na:\n UNIT\n RET'), '.type [20,3]'),
    'SWITCH target ignoring the fields': asm(main(' INT 1\n CASE 6 1\n SWITCH 6 a a\na:\n UNIT\n RET'), '.type [20,3]'),
    'SWITCH on a plain enum with too few targets': asm(main(' CASE 6 1\n SWITCH 6 a\na:\n UNIT\n RET'), plain),
    'SELECT of every case': asm(main(' CASE 6 1\n SELECT 6 a 0:a 1:a\na:\n UNIT\n RET'), plain),
    'SELECT of a case twice': asm(main(' CASE 6 1\n SELECT 6 a 0:a 0:a\na:\n UNIT\n RET'), plain.replace('["Off"', '["Dim",1,[]],["Off"').replace('["Off",1', '["Off",2')),
    'SELECT of cases out of order': asm(main(' CASE 6 1\n SELECT 6 a 1:a 0:a\na:\n UNIT\n RET'), plain.replace('["Off"', '["Dim",1,[]],["Off"').replace('["Off",1', '["Off",2')),
    'SELECT of a case that is not there': asm(main(' CASE 6 1\n SELECT 6 a 2:a\na:\n UNIT\n RET'), plain),
    'SELECT ignoring the fields': asm(main(' INT 1\n CASE 6 1\n SELECT 6 a 1:a\na:\n UNIT\n RET'), '.type [20,3]'),
    'SELECT with fields for the other cases': asm(main(' INT 1\n CASE 6 1\n SELECT 6 b 0:a\nb:\n DROP\na:\n UNIT\n RET'), '.type [20,3]'),
    'PUT to a record': asm(main(' INT 1\n RECORD 6\n INT 2\n PUT 6 0\n UNIT\n RET'), '.type [16,"app.R",0,[["n",3]]]'),
    'PUT to a field that cannot change': asm(main(' INT 1\n INT 1\n RECORD 6\n INT 2\n PUT 6 1\n UNIT\n RET'), object),
    'PUT to a field that is not there': asm(main(' INT 1\n INT 1\n RECORD 6\n INT 2\n PUT 6 2\n UNIT\n RET'), object),
    'PUT of another type': asm(main(' INT 1\n INT 1\n RECORD 6\n BOOL 1\n PUT 6 0\n UNIT\n RET'), object),
    'PUTR to a scalar field': asm(main(' INT 1\n INT 1\n RECORD 6\n CONST "x"\n PUTR 6 0\n UNIT\n RET'), object),
    'PUT to a reference field': asm(main(' CONST "a"\n RECORD 6\n INT 1\n PUT 6 0\n UNIT\n RET'), '.type [29,"app.O",[["s",4,1]]]'),
    'PUT without the object': asm(main(' INT 2\n PUT 6 0\n UNIT\n RET'), object),
    'an object as a key': asm(main(' UNIT\n RET'), `${object}\n.type [24,6]`),
    'an object in a wire type': asm(main(' UNIT\n RET'), `${object}\n.type [16,"app.W",1,[["o",6]]]`),
    'an object with one field twice': asm(main(' UNIT\n RET'), '.type [29,"app.O",[["n",3,1],["n",3,0]]]'),
    'an object in a pure function': asm(`.func pure f [["s",4]] -> 1 locals []\n INT 1\n INT 1\n RECORD 6\n FIELD 6 0\n INT 1\n EQ\n RET\n.end\n${main(' UNIT\n RET')}`, object),
    'EQ on references': asm(main(' CONST "a"\n CONST "a"\n EQ\n DROP\n UNIT\n RET')),
    'EQ on Units': asm(main(' UNIT\n UNIT\n EQ\n DROP\n UNIT\n RET')),
    'EQ on a plain enum and an Int': asm(main(' CASE 6 1\n INT 1\n EQ\n DROP\n UNIT\n RET'), plain),
    'JNE on two plain enums': asm(main(' CASE 6 1\n CASE 7 1\n JNE a\na:\n UNIT\n RET'), `${plain}\n${plain.replace('Lamp', 'Tap')}`),
    'IS of a type with no cases': asm(main(' INT 1\n IS 3 0\n DROP\n UNIT\n RET')),
    'IS of a case that is not there': asm(main(' CASE 6 1\n IS 6 2\n DROP\n UNIT\n RET'), plain),
    'IS of another type': asm(main(' INT 1\n IS 6 1\n DROP\n UNIT\n RET'), plain),
    'a plain enum on the reference stack': asm(main(' CASE 6 1\n DROPR\n UNIT\n RET'), plain),
    'SETR of a plain enum': asm(main(' CASE 6 1\n SETR x\n UNIT\n RET', '[["x",6]]'), plain),
    'SWITCH on an Int in place of a plain enum': asm(main(' INT 0\n SWITCH 6 a a\na:\n UNIT\n RET'), plain),
    'EQ_BYTES on integers': asm(main(' INT 1\n INT 2\n EQ_BYTES\n DROP\n UNIT\n RET')),
    'EQ_BYTES on a string and bytes': asm(main(' CONST "a"\n CONST b"a"\n EQ_BYTES\n DROP\n UNIT\n RET')),
    'ordering an Int against a Byte': asm(main(' INT 1\n BYTE 2\n ILT\n DROP\n UNIT\n RET')),
    'LIST_AT without a list': asm(main(' INT 0\n INT 0\n LIST_AT\n DROP\n UNIT\n RET')),
    'GET of a reference local': asm(main(' CONST "s"\n SETR x\n GET x\n DROP\n UNIT\n RET', '[["x",4]]')),
    'SETR of a scalar local': asm(main(' INT 1\n SETR x\n UNIT\n RET', '[["x",3]]')),
    'DROP of a reference': asm(main(' CONST "s"\n DROP\n UNIT\n RET')),
    'DUPR of a scalar': asm(main(' INT 1\n DUPR\n DROP\n DROP\n UNIT\n RET')),
    'FIELD of a reference field': asm(main(' INT 1\n CONST "s"\n RECORD 6\n FIELD 6 1\n DROP\n UNIT\n RET'), '.type [27,[3,4]]'),
    'LIST_AT of a reference element': asm(main(' CONST "s"\n NATIVE 0\n INT 0\n LIST_AT\n DROP\n UNIT\n RET'), '.type [22,4]\n.import [0,"core.list.new",[4],6,1]'),
    'RET of a reference result': asm(`.func fn f [] -> 4 locals []\n CONST "s"\n RET\n.end\n${main(' UNIT\n RET')}`),
    'RETR of a scalar result': asm(main(' UNIT\n RETR')),
    'wait with an operand on the stack': asm(main(`${start} INT 1\n WAIT_EVENT t:0:done\ndone:\n DROP\n UNIT\n RET`, '[["t",6]]'), timer),
    'task call with an operand beneath its arguments': asm(`.func task t [["n",3]] -> 3 locals []\n GET n\n RET\n.end\n${main(' INT 1\n INT 2\n CALL t\n IADD\n DROP\n UNIT\n RET')}`),
    'AWAIT in a fn': asm(`.func fn f [["t",6]] -> 0 locals []\n GETR t\n AWAIT 1 d d\nd:\n UNIT\n RET\n.end\n${main(' UNIT\n RET')}`, RELEASE),
    'unknown import': asm(main(' UNIT\n RET'), '.import [0,"core.nope",[],0,1]'),
    'wrong import signature': asm(main(' UNIT\n RET'), '.import [0,"core.print",[3],0,0]'),
    'wrong purity': asm(main(' UNIT\n RET'), '.import [0,"core.print",[4],0,1]'),
    'altered event set': asm(main(' UNIT\n RET'), '.type [17,"uv.TimerEvent",0,[["Tock",0,[]]]]'),
    'redefined host type': asm(main(' UNIT\n RET'), '.type [16,"uv.Timer",0,[]]'),
    'a type that contains itself with no record or enum between': asm(main(' UNIT\n RET'), '.type [20,7]\n.type [22,6]'),
    'a wire record that contains itself and a map': asm(main(' UNIT\n RET'), '.type [16,"app.R",1,[["next",7],["m",8]]]\n.type [20,6]\n.type [23,3,3]'),
    'wire records that contain each other, one holding a record that is not wire': asm(main(' UNIT\n RET'), '.type [16,"app.A",1,[["b",9]]]\n.type [16,"app.B",1,[["a",10],["c",8]]]\n.type [16,"app.C",0,[["n",3]]]\n.type [20,7]\n.type [20,6]'),
    'a wire record holding a recursive one': asm(main(' UNIT\n RET'), '.type [16,"app.R",0,[["next",7]]]\n.type [20,6]\n.type [16,"app.W",1,[["r",6]]]'),
    'a recursive type as its own set key': asm(main(' UNIT\n RET'), '.type [16,"app.R",0,[["kids",7]]]\n.type [24,6]'),
    'a recursive type as a map key': asm(main(' UNIT\n RET'), '.type [16,"app.R",0,[["next",7]]]\n.type [20,6]\n.type [23,6,3]'),
    'a tuple holding a recursive type as a map key': asm(main(' UNIT\n RET'), '.type [17,"app.A",0,[["One",0,[7]]]]\n.type [17,"app.B",0,[["End",0,[]],["More",1,[6]]]]\n.type [27,[3,7]]\n.type [23,8,3]'),
    // D (9) reaches itself only through C, A and B, which are numbered before it.
    'a map key that reaches itself through types settled earlier': asm(main(' UNIT\n RET'), '.type [16,"app.A",0,[["b",7]]]\n.type [16,"app.B",0,[["c",10],["d",11]]]\n.type [16,"app.C",0,[["a",12]]]\n.type [16,"app.D",0,[["c",10]]]\n.type [20,8]\n.type [20,9]\n.type [20,6]\n.type [23,9,3]'),
    'a reserved record declared with itself inside': asm(main(' UNIT\n RET'), '.type [16,"core.Error",0,[["code",4],["message",4],["native",7]]]\n.type [20,6]'),
    'unhashable map key': asm(main(' UNIT\n RET'), '.type [22,3]\n.type [23,6,3]'),
    'ordinary enum with wire tags': asm(main(' UNIT\n RET'), '.type [17,"app.E",0,[["A",5,[]]]]'),
    'non-task entry': asm('.func fn main [] -> 0 locals []\n UNIT\n RET\n.end'),
    'impure call in a validator': asm(`.func pure v [["s",4]] -> 1 locals []\n GETR s\n NATIVE 0\n BOOL 1\n RET\n.end\n${main(' UNIT\n RET')}`, '.import [0,"core.print",[4],0,0]'),
  };
  for (const [name, text] of Object.entries(cases)) {
    assert.throws(() => check(text), VerifyError, name);
  }
  // A record or an enum may contain itself, directly or through other types, declared in any order.
  check(asm(main(' UNIT\n RET'), '.type [16,"app.R",0,[["next",7]]]\n.type [20,6]'));
  check(asm(main(' UNIT\n RET'), '.type [22,7]\n.type [17,"app.A",0,[["One",0,[8]],["Many",1,[6]]]]\n.type [17,"app.B",0,[["End",0,[]],["More",1,[7]]]]'));
  // Such a type may be @wire when everything it holds is, itself included.
  check(asm(main(' UNIT\n RET'), '.type [16,"app.R",1,[["next",7]]]\n.type [20,6]'));
  check(asm(main(' UNIT\n RET'), '.type [22,7]\n.type [17,"app.A",1,[["One",1,[8]],["Many",2,[6]]]]\n.type [17,"app.B",1,[["End",0,[]],["More",1,[7]]]]'));
  // A tuple of two of the tuple before it, sixty times over, is sixty types. Written out the
  // last is 2^61 Ints, so a message that names it stops spelling it out.
  const pairs = Array.from({ length: 60 }, (_, i) => `.type [27,[${i ? i + 5 : 3},${i ? i + 5 : 3}]]`).join('\n');
  check(asm(main(' UNIT\n RET'), pairs));
  assert.throws(() => check(asm(main(' INT 1\n SET x\n UNIT\n RET', '[["x",65]]'), pairs)),
    (e) => e instanceof VerifyError && e.message.length < 400 && /has type \(+Int,Int\)\S*\.\.\.: scalars use SET/.test(e.message));
  // sanity: the shared prefix itself is valid, so each case fails for its own reason
  check(asm(main(`${start} WAIT_EVENT t:0:done\ndone:\n UNIT\n RET`, '[["t",6]]'), timer));
});

test('the verifier follows a chain as long as the module without recursing', { timeout: 60000 }, () => {
  // A module can build each type from the next, or have each function call the next, as many
  // times as it has bytes. Followed on the native stack, such a chain overflows it.
  const base = () => assemble(asm('.func pure valid [["s",4]] -> 1 locals [["deep",6]]\n BOOL 1\n RET\n.end\n.func task main [] -> 0 locals []\n UNIT\n RET\n.end'));
  const OPTION = 0x14, MAP = 0x17, RECORD = 0x10, n = 100000;

  // Each type is an Option of the one after it. The pure function's local asks whether the
  // first can hold a reference, and the map whether it can be a key.
  const options = base();
  options.types = Array.from({ length: n }, (_, i) => ({ tag: OPTION, args: [i + 1 < n ? i + 7 : 3] }));
  options.types.push({ tag: MAP, args: [6, 3] });
  checkBytes(encodeModule(options));

  // Each @wire record holds the one after it. Asking each in turn whether everything it
  // holds has a wire schema must not walk the rest of the chain every time.
  const records = base();
  records.types = Array.from({ length: n }, (_, i) => ({ tag: RECORD, key: `app.R${i}`, flags: 1, fields: [{ name: 'next', type: i + 1 < n ? i + 7 : 3 }] }));
  checkBytes(encodeModule(records));
  records.types[n - 1].fields[0].type = n + 6;
  records.types.push({ tag: MAP, args: [3, 3] });
  assert.throws(() => checkBytes(encodeModule(records)), (e) => e instanceof VerifyError && /@wire type app\.R\d+ has a component without a wire schema/.test(e.message));

  // Each function calls the one after it.
  const calls = base();
  calls.types = [{ tag: OPTION, args: [3] }];
  calls.functions = Array.from({ length: n }, (_, i) => ({
    name: `f${i}`, mode: i ? 0 : 1, params: [], result: 0, locals: [], code: i + 1 < n ? [['CALL', i + 1], ['RET']] : [['UNIT'], ['RET']], cleanups: [], masked: [],
  }));
  calls.entry = 0;
  checkBytes(encodeModule(calls));
});

test('verifying a module costs in proportion to its size', { timeout: 60000 }, () => {
  // Each of these was small for what it asked of the verifier: memory or time that grew
  // with the square of its size.
  const base = () => assemble(asm('.func pure valid [["s",4]] -> 1 locals []\n BOOL 1\n RET\n.end\n.func task main [] -> 0 locals [["x",4]]\n CONST "s"\n SETR x\n UNIT\n DROP\n UNIT\n RET\n.end'));
  const [push, set, unit, drop, , ret] = base().functions[1].code;
  const OPTION = 0x14, LIST = 0x16, ENUM = 0x11, n = 50000;
  const verifies = (change) => { const mod = base(); change(mod, mod.functions[1]); checkBytes(encodeModule(mod)); };

  // Operands pushed one after another, as a list literal pushes its items.
  verifies((mod, main) => { main.code = [...Array(n).fill(unit), ...Array(n).fill(drop), unit, ret]; });
  // As many imports of one operation as there are types to make a list of.
  verifies((mod) => {
    mod.types = [];
    for (let i = 0; i < n; i++) mod.types.push({ tag: OPTION, args: [i ? 4 + 2 * i : 3] }, { tag: LIST, args: [6 + 2 * i] });
    mod.imports = Array.from({ length: n }, (_, i) => ({ kind: 0, key: 'core.list.new', params: [], result: 7 + 2 * i, pure: 1 }));
  });
  // One enum with that many cases.
  verifies((mod) => { mod.types = [{ tag: ENUM, key: 'app.E', flags: 0, cases: Array.from({ length: 2 * n }, (_, i) => ({ name: `C${i}`, wireTag: i, fields: [] })) }]; });
  // A pure function whose every local is of a type that deep.
  verifies((mod) => {
    mod.types = Array.from({ length: n }, (_, i) => ({ tag: OPTION, args: [i ? i + 5 : 3] }));
    mod.functions[0].locals = Array(n).fill(n + 5);
  });
  // Blocks laid out backwards: each jumps to the one before it, and the first reads a local.
  const blocks = ['.func task main [] -> 0 locals [["x",4]]', ' CONST "s"', ' SETR x', ` JMP b${n - 1}`, 'b0:', ' GETR x', ' DROPR', ' UNIT', ' RET'];
  for (let i = 1; i < n; i++) blocks.push(`b${i}:`, ` JMP b${i - 1}`);
  check(asm(`${blocks.join('\n')}\n.end`));

  // What does grow with the square is a function's locals times its length. A function may
  // have thousands of locals; one with so many that checking it would take more than the
  // module's size allows is refused.
  const locals = (count) => (mod, main) => {
    main.locals = Array(count).fill(4);
    main.code = [];
    for (let i = 0; i < count; i++) main.code.push(push, [set[0], i]);
    main.code.push(unit, ret);
  };
  verifies(locals(5000));
  assert.throws(() => verifies(locals(40000)), (e) => e instanceof VerifyError && /too many locals for a module of this size/.test(e.message));
});

test('every example verifies and survives an assembly round trip', async () => {
  const fs = await import('node:fs');
  const dir = new URL('../examples/', import.meta.url);
  for (const name of fs.readdirSync(dir).filter((n) => /\.uv[sa]$/.test(n))) {
    const text = fs.readFileSync(new URL(name, dir), 'utf8');
    const bytes = encodeModule(name.endsWith('.uva') ? assemble(text) : compile(text));
    checkBytes(bytes);
    assert.deepEqual(encodeModule(assemble(disassemble(decodeModule(bytes)))), bytes, name);
  }
});

test('the command line refuses a source that is not UTF-8', () => {
  const cli = fileURLToPath(new URL('../bin/uvstack.js', import.meta.url));
  const main = 'task main() -> Unit { print("caf\u00e9") }';
  const run = (encoding, ext) => spawnSync(process.execPath, [cli, 'dis', tempFile(Buffer.from(main, encoding), ext)], { encoding: 'utf8' });
  assert.equal(run('utf8', 'uvs').status, 0);
  for (const ext of ['uvs', 'uva']) assert.match(run('latin1', ext).stderr, /^uvstack: .*: not UTF-8\n$/);
});

test('a module after a #! line is a command', { skip: process.platform === 'win32' }, () => {
  const cli = fileURLToPath(new URL('../bin/uvstack.js', import.meta.url));
  const tool = (...args) => spawnSync(process.execPath, [cli, ...args], { encoding: 'utf8' });
  const source = tempFile('task main() -> Unit { for a in args() { print(a) }\n print(program_name())\n exit(7) }', 'uvs');
  const command = source.slice(0, -4), name = path.basename(command);
  assert.equal(tool('build', '--exec', source).status, 0);
  // It is run by name, by an `env` that finds the VM on the PATH.
  const bin = path.join(path.dirname(source), `bin-${name}`);
  fs.mkdirSync(bin);
  fs.symlinkSync(VM_PATH, path.join(bin, 'uvstack-vm'));
  const ran = spawnSync(command, ['two  words', '-x'], { encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.deepEqual([ran.status, ran.stdout, ran.stderr], [7, `two  words\n-x\n${name}\n`, '']);
  // The line is no part of the module: the tools and the VM see what they would without it.
  const plain = `${command}.uvsb`;
  assert.equal(tool('build', source).status, 0);
  const line = '#!/usr/bin/env uvstack-vm\n';
  assert.deepEqual(fs.readFileSync(command), Buffer.concat([Buffer.from(line), fs.readFileSync(plain)]));
  assert.equal(tool('dis', command).stdout, tool('dis', plain).stdout);
  assert.equal(tool('check', command).status, 0);
  assert.equal(vmSync(['--check', command]).status, 0);
  // Only the first line, and only when a module follows.
  for (const text of ['#!', '#!/usr/bin/env uvstack-vm', line, line + line + fs.readFileSync(plain, 'latin1'), '\n' + line]) {
    const bad = vmSync([tempFile(Buffer.from(text, 'latin1'), 'bad')]);
    assert.equal(bad.status, 126, text);
    assert.match(bad.stderr, /invalid module/);
  }
});
