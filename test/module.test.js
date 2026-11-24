// Binary module format, assembler and verifier.
import test from 'node:test';
import assert from 'node:assert/strict';
import { assemble, disassemble, encodeModule, decodeModule, verify, compile, FormatError, VerifyError } from '../src/index.js';
import { hex, runSource, NATIVE, nativeSync, moduleFile } from './helpers.js';

const MINIMAL = hex(`55 56 53 42 00 01  01 06 01 04 6D 61 69 6E  02 01 00  03 01 00  04 01 00
  05 06 01 00 01 00 00 00  06 04 01 02 00 32  07 01 00`);
const asm = (body, meta = '') => `.module 0.1\n${meta}\n${body}\n.entry main`;
/** Verify with the VM under test; the native VM reports failures through its exit status. */
function checkBytes(bytes) {
  if (!NATIVE) return verify(decodeModule(bytes));
  const r = nativeSync(['--check', moduleFile(bytes)]);
  if (r.status === 0) return null;
  if (r.status !== 1) throw new Error(`uvstack-vm crashed: ${r.stderr}`);
  throw new (r.stderr.includes('invalid module') ? FormatError : VerifyError)(r.stderr.trim());
}
const check = (text) => checkBytes(encodeModule(assemble(text)));

test('minimal module from the specification', () => {
  const mod = decodeModule(MINIMAL);
  assert.deepEqual(mod.functions[0].code, [['UNIT'], ['RET']]);
  verify(mod);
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
    mutate((b) => { b[5] = 2; }),                                  // wrong version
    mutate((b) => Uint8Array.from([...b, 0])),                     // trailing byte
    mutate((b) => { b[b.length - 5] = 0x3f; }),                    // unknown opcode
    mutate((b) => b.slice(0, b.length - 3)),                       // missing entry section
    mutate((b) => { b[7] = 0x86; return Uint8Array.from([...b.slice(0, 8), 0x00, ...b.slice(8)]); }), // overlong length
    mutate((b) => { b[9] = 5; }),                                  // string length past the section
  ];
  for (const b of bad) assert.throws(() => decodeModule(b), FormatError);
  for (const b of bad) assert.throws(() => checkBytes(b), FormatError);
  checkBytes(MINIMAL);
  // a reserved type tag
  const withType = Uint8Array.from([...MINIMAL.slice(0, 14), 0x02, 0x02, 0x01, 0x1c, ...MINIMAL.slice(17)]);
  assert.throws(() => decodeModule(withType), /reserved type tag/);
  assert.throws(() => checkBytes(withType), /reserved type tag/);
});

test('named wait tables expand to GETs plus a numbered wait', () => {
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
    interval TIMER.TICK -> tick
    deadline TIMER.TICK -> expired_tick
  ]
tick:
  DROP
  CONST false
  JMP save
expired_tick:
  DROP
  CONST true
save:
  SET expired
  UNIT
  RET
.end`, '.type [19,"uv.Timer"]\n.import [1,"timer.start",[3,3],6,0]\n.event ["TIMER.TICK",6,0]');
  const mod = assemble(text);
  const code = mod.functions[0].code;
  assert.deepEqual(code.slice(8, 11), [['GET', 0], ['GET', 1], ['WAIT_EVENT', 2, [[0, 0, 11], [1, 0, 14]]]]);
  checkBytes(encodeModule(mod));
  const numbered = text.replace(/WAIT_EVENT \[[^\]]*\]/, 'GET interval\n GET deadline\n WAIT_EVENT 0:TIMER.TICK:tick 1:TIMER.TICK:expired_tick');
  assert.deepEqual(assemble(numbered).functions[0].code, code);
  assert.deepEqual(assemble(disassemble(mod)), mod);
});

test('verifier rejects invalid modules before execution', () => {
  const timer = '.type [19,"uv.Timer"]\n.type [19,"uv.Child"]\n.type [16,"core.Error",0,[["code",4],["message",4],["native",9]]]\n.type [20,3]\n' +
    '.import [1,"timer.start",[3,3],6,0]\n.event ["TIMER.TICK",6,0]';
  const main = (body, locals = '[]') => `.func task main [] -> 0 locals ${locals}\n${body}\n.end`;
  const cases = {
    'branch into another procedure': asm(`.func fn other [] -> 0 locals []\n UNIT\n UNIT\n DROP\n RET\n.end\n${main(' JMP 3')}`),
    'jump past the final instruction': asm(main(' BOOL 1\n JFALSE 4\n UNIT\n RET')),
    'fallthrough past the end': asm(main(' UNIT\n DROP')),
    'uninitialized local at a join': asm(main(' BOOL 1\n JFALSE skip\n INT 1\n SET x\nskip:\n GET x\n DROP\n UNIT\n RET', '[["x",3]]')),
    'wait for a process event on a timer': asm(main(' INT 1\n INT 0\n UV timer.start\n WAIT_EVENT 0:1:done\ndone:\n DROP\n UNIT\n RET'),
      `${timer}\n.type [17,"uv.ExitStatus",0,[["Exited",0,1,3],["Signaled",1,1,4]]]\n.event ["PROCESS.EXIT",7,10]`),
    'join with mismatched payload types': asm(main(' BOOL 1\n JFALSE b\n INT 1\n JMP j\nb:\n CONST "s"\nj:\n DROP\n UNIT\n RET')),
    'suspending call from a deferred fn': asm(`.func fn helper [] -> 0 locals []\n CALL main\n RET\n.end\n${main(' DEFER 0 helper\n UNIT\n RET')}`),
    'deferring a task': asm(`.func task t [] -> 0 locals []\n UNIT\n RET\n.end\n${main(' DEFER 0 t\n UNIT\n RET')}`),
    'unreachable instruction': asm(main(' UNIT\n RET\n UNIT\n RET')),
    'stack underflow': asm(main(' DROP\n UNIT\n RET')),
    'RET with extra values': asm(main(' UNIT\n UNIT\n RET')),
    'wait in a fn': asm(`.func fn f [["t",6]] -> 0 locals []\n GET t\n WAIT_EVENT 0:0:d\nd:\n RET\n.end\n${main(' UNIT\n RET')}`, timer),
    'unknown import': asm(main(' UNIT\n RET'), '.import [0,"core.nope",[],0,1]'),
    'wrong import signature': asm(main(' UNIT\n RET'), '.import [0,"core.print",[3],0,0]'),
    'wrong purity': asm(main(' UNIT\n RET'), '.import [0,"core.print",[4],0,1]'),
    'forged event': asm(main(' UNIT\n RET'), '.type [19,"uv.Timer"]\n.event ["TIMER.TICK",6,3]'),
    'redefined host type': asm(main(' UNIT\n RET'), '.type [16,"uv.Timer",0,[]]'),
    'recursive type': asm(main(' UNIT\n RET'), '.type [20,7]\n.type [22,6]'),
    'unhashable map key': asm(main(' UNIT\n RET'), '.type [22,3]\n.type [23,6,3]'),
    'ordinary enum with wire tags': asm(main(' UNIT\n RET'), '.type [17,"app.E",0,[["A",5,0,0]]]'),
    'non-task entry': asm('.func fn main [] -> 0 locals []\n UNIT\n RET\n.end'),
    'impure call in a validator': asm(`.func pure v [["s",4]] -> 1 locals []\n GET s\n NATIVE 0\n BOOL 1\n RET\n.end\n${main(' UNIT\n RET')}`, '.import [0,"core.print",[4],0,0]'),
  };
  for (const [name, text] of Object.entries(cases)) {
    assert.throws(() => check(text), (e) => e instanceof VerifyError || e instanceof FormatError, name);
  }
});

test('compiled worked programs verify and survive an assembly round trip', async () => {
  const fs = await import('node:fs');
  for (const name of ['tcp-echo', 'udp-pubsub']) {
    const bytes = encodeModule(compile(fs.readFileSync(new URL(`../examples/${name}.uvs`, import.meta.url), 'utf8')));
    checkBytes(bytes);
    assert.deepEqual(encodeModule(assemble(disassemble(decodeModule(bytes)))), bytes, name);
  }
});
