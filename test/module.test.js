// Binary module format, assembler and verifier.
import test from 'node:test';
import assert from 'node:assert/strict';
import { assemble, disassemble, encodeModule, decodeModule, compile, FormatError } from '../src/index.js';
import { hex, runSource, check as checkBytes, VerifyError, LoadError } from './helpers.js';

const MINIMAL = hex(`55 56 53 42 00 02  01 06 01 04 6D 61 69 6E  02 01 00  03 01 00
  04 06 01 00 01 00 00 00  05 04 01 02 00 42  06 01 00`);
const asm = (body, meta = '') => `.module 0.2\n${meta}\n${body}\n.entry main`;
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

test('malformed binaries are rejected', () => {
  const mutate = (fn) => { const b = MINIMAL.slice(); return fn(b) ?? b; };
  const bad = [
    mutate((b) => { b[5] = 1; }),                                  // a 0.1 module
    mutate((b) => Uint8Array.from([...b, 0])),                     // trailing byte
    mutate((b) => { b[b.length - 4] = 0x3f; }),                    // unknown opcode
    mutate((b) => b.slice(0, b.length - 3)),                       // missing entry section
    mutate((b) => { b[7] = 0x86; return Uint8Array.from([...b.slice(0, 8), 0x00, ...b.slice(8)]); }), // overlong length
    mutate((b) => { b[9] = 5; }),                                  // string length past the section
  ];
  for (const b of bad) assert.throws(() => checkBytes(b), LoadError);
  for (const b of bad) assert.throws(() => decodeModule(b), FormatError); // the disassembler's reader agrees
  // a reserved type tag
  const withType = Uint8Array.from([...MINIMAL.slice(0, 14), 0x02, 0x02, 0x01, 0x1c, ...MINIMAL.slice(17)]);
  assert.throws(() => decodeModule(withType), /reserved type tag/);
  assert.throws(() => checkBytes(withType), LoadError);
});

test('wait tables name locals and event kinds', () => {
  const text = asm(`.func task main [] -> 0 locals [["interval",6],["deadline",6],["expired",1]]
  INT 50
  INT 50
  UV timer.start
  SET interval
  INT 1
  INT 0
  UV timer.start
  SET deadline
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
  NATIVE core.int.to_string
  NATIVE core.print
  RET
.end
.func task main [] -> 0 locals [["w",3],["h",3]]
  INT 99
  DEFER_FN show
  INT 4
  INT 5
  CASE 6 1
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
  DUP
  LIST_LEN
  CALL show
  DROP
${tail}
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
  EQ_BOOL
  JFALSE bad
  CONST "a"
  CONST "a"
  EQ_BYTES
  JFALSE bad
  UNIT
  RET
bad:
  CONST "bad"
  FAIL`));
  // Rect(4, 5) arrives at its SWITCH target as two fields; the deferred call runs last.
  assert.deepEqual(out, ['20', '3', '30', '99']);
  await assert.rejects(runSource(program('  INT 3\n  LIST_AT\n  CALL show\n  RET')), (e) => e.code === 'IndexOutOfRange');
});

test('verifier rejects invalid modules before execution', () => {
  const timer = '.type [19,"uv.Timer"]\n.import [1,"timer.start",[3,3],6,0]';
  const main = (body, locals = '[]') => `.func task main [] -> 0 locals ${locals}\n${body}\n.end`;
  const start = ' INT 1\n INT 0\n UV timer.start\n SET t\n';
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
    'suspending call from a deferred fn': asm(`.func fn helper [] -> 0 locals []\n CALL main\n RET\n.end\n${main(' DEFER_FN helper\n UNIT\n RET')}`),
    'deferring a task': asm(`.func task t [] -> 0 locals []\n UNIT\n RET\n.end\n${main(' DEFER_FN t\n UNIT\n RET')}`),
    'deferring an import that returns a value': asm(main(' INT 1\n INT 0\n DEFER_IMPORT 0\n UNIT\n RET'), timer),
    'unreachable instruction': asm(main(' UNIT\n RET\n UNIT\n RET')),
    'stack underflow': asm(main(' DROP\n UNIT\n RET')),
    'RET with extra values': asm(main(' UNIT\n UNIT\n RET')),
    'wait in a fn': asm(`.func fn f [["t",6]] -> 0 locals []\n WAIT_EVENT t:0:d\nd:\n UNIT\n RET\n.end\n${main(' UNIT\n RET')}`, timer),
    'CASE without its fields': asm(main(' CASE 6 1\n DROP\n UNIT\n RET'), '.type [20,3]'),
    'CASE with a field of the wrong type': asm(main(' CONST "x"\n CASE 6 1\n DROP\n UNIT\n RET'), '.type [20,3]'),
    'SWITCH with too few targets': asm(main(' CASE 6 0\n SWITCH 6 a\na:\n UNIT\n RET'), '.type [20,3]'),
    'SWITCH target ignoring the fields': asm(main(' INT 1\n CASE 6 1\n SWITCH 6 a a\na:\n UNIT\n RET'), '.type [20,3]'),
    'EQ_BYTES on integers': asm(main(' INT 1\n INT 2\n EQ_BYTES\n DROP\n UNIT\n RET')),
    'EQ_BYTES on a string and bytes': asm(main(' CONST "a"\n CONST b"a"\n EQ_BYTES\n DROP\n UNIT\n RET')),
    'ordering an Int against a Byte': asm(main(' INT 1\n BYTE 2\n ILT\n DROP\n UNIT\n RET')),
    'LIST_AT without a list': asm(main(' INT 0\n INT 0\n LIST_AT\n DROP\n UNIT\n RET')),
    'unknown import': asm(main(' UNIT\n RET'), '.import [0,"core.nope",[],0,1]'),
    'wrong import signature': asm(main(' UNIT\n RET'), '.import [0,"core.print",[3],0,0]'),
    'wrong purity': asm(main(' UNIT\n RET'), '.import [0,"core.print",[4],0,1]'),
    'altered event set': asm(main(' UNIT\n RET'), '.type [17,"uv.TimerEvent",0,[["Tock",0,[]]]]'),
    'redefined host type': asm(main(' UNIT\n RET'), '.type [16,"uv.Timer",0,[]]'),
    'recursive type': asm(main(' UNIT\n RET'), '.type [20,7]\n.type [22,6]'),
    'unhashable map key': asm(main(' UNIT\n RET'), '.type [22,3]\n.type [23,6,3]'),
    'ordinary enum with wire tags': asm(main(' UNIT\n RET'), '.type [17,"app.E",0,[["A",5,[]]]]'),
    'non-task entry': asm('.func fn main [] -> 0 locals []\n UNIT\n RET\n.end'),
    'impure call in a validator': asm(`.func pure v [["s",4]] -> 1 locals []\n GET s\n NATIVE 0\n BOOL 1\n RET\n.end\n${main(' UNIT\n RET')}`, '.import [0,"core.print",[4],0,0]'),
  };
  for (const [name, text] of Object.entries(cases)) {
    assert.throws(() => check(text), VerifyError, name);
  }
  // sanity: the shared prefix itself is valid, so each case fails for its own reason
  check(asm(main(`${start} WAIT_EVENT t:0:done\ndone:\n UNIT\n RET`, '[["t",6]]'), timer));
});

test('compiled worked programs verify and survive an assembly round trip', async () => {
  const fs = await import('node:fs');
  for (const name of ['tcp-echo', 'udp-pubsub']) {
    const bytes = encodeModule(compile(fs.readFileSync(new URL(`../examples/${name}.uvs`, import.meta.url), 'utf8')));
    checkBytes(bytes);
    assert.deepEqual(encodeModule(assemble(disassemble(decodeModule(bytes)))), bytes, name);
  }
});
