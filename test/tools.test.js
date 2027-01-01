// The assembler, the disassembler and the packer of compiler/uvstack.uvs, on input whose results are
// known (golden.js).
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { assemble, compile, disassemble } from '../src/index.js';
import { golden } from './golden.js';
import { takeApart } from './packed.js';
import { build, tempFile, vmSync, VM_PATH } from './helpers.js';

const root = fileURLToPath(new URL('..', import.meta.url));
const tools = tempFile(build(fs.readFileSync(path.join(root, 'compiler/uvstack.uvs'), 'utf8')));
const keep = golden('tools');
const result = (r, out) => (r.status === 0 ? out() : r.status === 1 ? `error: ${r.stderr.trimEnd().replace(/^\/\S*: /, '')}` : `ended with ${r.status}: ${r.stderr}`);

const dis = (bytes) => { const r = vmSync([tools, 'dis', tempFile(bytes)]); return result(r, () => r.stdout); };
function asm(text) {
  const out = tempFile('');
  const r = vmSync([tools, 'emit', tempFile(text, 'uva'), out]);
  return result(r, () => fs.readFileSync(out).toString('hex'));
}
const sameText = (bytes, message) => { const r = dis(bytes); keep('dis', Buffer.from(bytes).toString('hex'), r, message); return r; };
const sameModule = (text, message) => keep('asm', text, asm(text), message);

test('the disassembler prints every module in the repository, and the assembler makes it again', () => {
  const sources = ['bench', 'compiler', 'examples'].flatMap((dir) =>
    fs.readdirSync(path.join(root, dir), { recursive: true }).filter((f) => /\.uv[as]$/.test(f)).map((f) => path.join(dir, f)));
  assert.ok(sources.length > 20);
  for (const name of sources) {
    const text = fs.readFileSync(path.join(root, name), 'utf8');
    if (name.endsWith('.uva')) sameModule(text, name);
    const bytes = name.endsWith('.uva') ? assemble(text) : compile(text);
    const printed = name === 'compiler/uvstack.uvs' ? dis(bytes) : sameText(bytes, name); // it changes with every release
    assert.ok(asm(printed) === Buffer.from(bytes).toString('hex'), name);
  }
});

const PROGRAM = `# Each kind of operand, written each way it can be.
.module 0.5
.type [16,"app.Point",1,[["x",3],["y",3]]]
.type [17,"app.Shape",0,[["Dot",0,[]],["Line",1,[6,6]],["Label",2,[4]]]]
.type [18,"app.Name",1,4,"valid"]
.type [19,"uv.Timer"]
.type [25,3]
.type [26,7]
.type [27,[3,4]]
.type [29,"app.Box",[["n",3,1],["s",4,0]]]
.type [23,4,3]
.type [19,"uv.TcpListener"]
.import [1,"timer.start",[3,3],9,0]
.import [0,"core.print",[4],0,0]
.import [0, "core.int.to_string", [3], 4, 1]
.import [0,"core.equal",[4,4],1,1]
.import [0,"core.equal",[5,5],1,1]
.import [1,"handle.released",[9],11,0]
.func pure valid [["s",4]] -> 1 locals []
  BOOL 1
  RET
.end
.func task main [["a",3], ["b",9]] -> 0 locals [["t",9],["job",10],["shape",11],["door",15],["plain",3]]
  CONST ()
  CONST true
  CONST false
  CONST 42
  CONST -7
  CONST 0xff
  CONST -0x10
  CONST 0x7fffffffffffffff
  CONST -0x8000000000000000
  CONST -9223372036854775808
  CONST "text with \\"quotes\\" and \\u00e9 é 😀 \\n"
  CONST b"bytes \\x00\\xff\\n\\r\\t\\0\\\\ \\" end"
  CONST b""
  INT 64
  INT -64
  INT -65
  INT 9223372036854775807
  BYTE 255
  STRING "two  words"
  BYTES "00ffAB"
  BYTES ""
start:
  GET a
  SET 6
  INC a -3
  IADDI 300
  SELECT 7 start 1:one 2:start
  SWITCH 7 start one start
one:
  NATIVE core.int.to_string
  NATIVE 3
  UV timer.start
  CALL valid
  SPAWN 1
  AWAIT handle.released start one
  WAIT_EVENT t:Tick:start job:Done:one shape:Line:start door:Connection:one b:0:start
  WAIT_EVENT job Error -> one
  WAIT_EVENT [
    t Tick -> start
    door:Error:one
  ]
  FIELD 6 1
  PUT 13 0
  JILT one
  JMP 3
last:
  RET
done:
  .cleanup start one last
  .masked one done
.end
.entry main
`;

test('the assembler reads every kind of operand', () => {
  sameModule(PROGRAM);
  const bytes = assemble(PROGRAM);
  sameText(bytes);
  sameModule(disassemble(bytes));
  assert.deepEqual(assemble(disassemble(bytes)), bytes);
});

test('the assembler says what is wrong', () => {
  const change = (from, to) => { assert.ok(PROGRAM.includes(from), from); return PROGRAM.replace(from, to); };
  for (const [from, to] of [
    ['.module 0.5', '.module 0.4'], ['CALL valid', 'CALL nothing'], ['GET a', 'GET nothing'], ['JMP 3', 'JMP nowhere'], ['JMP 3', 'JMP done'],
    ['one:\n', 'start:\n'], ['t:Tick:start', 't:Tock:start'], ['t:Tick:start', 'plain:Tick:start'], ['t:Tick:start', 't:Tick'], ['INC a -3', 'INC a x'],
    ['INC a -3', 'INC a'], ['IADDI 300', 'IADDI 0x3'], ['BYTE 255', 'BYTE 256'], ['BYTE 255', 'BYTE x'], ['BOOL 1', 'BOOL 2'], ['BYTES "00ffAB"', 'BYTES "00f"'],
    ['BYTES "00ffAB"', 'BYTES "zz"'], ['BYTES "00ffAB"', 'BYTES 12'], ['STRING "two  words"', 'STRING 5'], ['CONST 42', 'CONST forty'], ['CONST 42', 'CONST 4x'],
    ['SWITCH 7 start one start', 'SWITCH 7'], ['SELECT 7 start 1:one 2:start', 'SELECT 7 start'], ['AWAIT handle.released start one', 'AWAIT handle.released'],
    ['WAIT_EVENT job Error -> one', 'WAIT_EVENT'], ['NATIVE 3', 'NATIVE core.equal'], ['NATIVE 3', 'NATIVE core.nothing'], ['NATIVE 3', 'NATIVE timer.start'],
    ['PUT 13 0', 'PUT 13'], ['PUT 13 0', 'PLACE 13 0'], ['.entry main', ''], ['.entry main', '.entry nothing'], ['.entry main', '.entry main\n.entry main'],
    ['.end\n.entry', '.entry'], ['.func pure', '.fun pure'], ['.func pure', 'func pure'], ['["b",9]', '["a",9]'], ['.func task main', '.func task valid'],
    ['.func task main', '.func job main'], ['-> 0 locals', '-> x locals'], ['.func pure valid', '.type [19,"x"]\n.func pure valid'],
    ['.entry main', '.func fn f [] -> 0 locals []\n.end\n.type [19,"late"]\n.entry main'], ['    t Tick -> start\n    door:Error:one\n', ''], ['FIELD 6 1', 'FIELD 6 99999999999'],
    ['"valid"]', '"nothing"]'], ['.type [25,3]', '.type [25,03]'], ['.type [25,3]', '.type [25,3'], ['.type [25,3]', '.type [25,3] 4'], ['.cleanup start one last', '.cleanup start one'], ['.cleanup start one last', '.cleanup start one nowhere'],
  ]) sameModule(change(from, to), `${from} => ${to}`);
  for (const text of ['', '# nothing\n', '.entry main', '.module 0.5']) sameModule(text, text);
});

test('damaged modules are refused, or read as what they still are', () => {
  const whole = assemble(PROGRAM);
  const random = ((state) => (n) => { state = (state * 1103515245 + 12345) % 2147483648; return Math.floor((state / 2147483648) * n); })(7);
  const seen = new Set();
  for (let i = 0; i < 250; i++) {
    const bytes = whole.slice();
    bytes[random(bytes.length)] = [0, 1, 0x7f, 0x80, 0xff, random(256)][random(6)];
    const made = i % 10 === 0 ? bytes.slice(0, random(bytes.length)) : bytes;
    seen.add(sameText(made, `damage ${i}`).replace(/^(?!error: )[^]*/, 'read'));
  }
  assert.ok(seen.size > 12, [...seen].join('\n'));
  // Numbers at the ends of their ranges, and longer than they need to be.
  const at = Buffer.from(whole).indexOf(Buffer.from([0x03, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00]));
  assert.ok(at > 0);
  for (const [i, byte] of [[10, 0x01], [10, 0x7f], [10, 0x80], [9, 0x80], [9, 0xbf]]) { const bytes = whole.slice(); bytes[at + i] = byte; sameText(bytes, `byte ${i} as ${byte}`); }
});

// A wrapper that starts the VM some other way is no runtime to pack.
const wrapped = fs.readFileSync(VM_PATH).subarray(0, 2).toString() === '#!';

test('the packer makes what docs/Packaging.md describes, and refuses the rest', { skip: wrapped }, () => {
  const runtime = new Uint8Array(fs.readFileSync(VM_PATH));
  const info = JSON.parse(vmSync(['--version']).stdout);
  const [hello, calc] = ['bench/calls.uvs', 'examples/calc.uvs'].map((f) => compile(fs.readFileSync(path.join(root, f), 'utf8')));
  const packed = (base, modules, { multicall = false, allow = false } = {}) => {
    const out = tempFile('');
    const r = vmSync([tools, 'pack', ...(multicall ? ['--multicall'] : []), ...(allow ? ['--allow-catalog-mismatch'] : []), '--runtime', tempFile(base), '-o', out, ...modules.flatMap(([name, bytes]) => {
      if (multicall) return ['--applet', `${name}=${tempFile(bytes)}`];
      const file = path.join(path.dirname(out), `${name}.uvsb`); // it is called what its file is
      fs.writeFileSync(file, bytes);
      return [file];
    })]);
    const made = result(r, () => fs.readFileSync(out));
    if (typeof made === 'string') return made;
    // Its parts are what went in, in the order of their names, and nothing else.
    const { runtime: bare, flags, manifest, modules: entries } = takeApart(made);
    const sorted = modules.map(([name, bytes]) => ({ name, bytes })).sort((a, b) => (a.name < b.name ? -1 : 1));
    assert.deepEqual(entries, sorted);
    assert.ok(Buffer.from(takeApart(base)?.runtime ?? base).equals(bare));
    assert.equal(flags, multicall ? 1 : 0);
    assert.deepEqual(manifest, { format: 1, multicall, runtime: allow ? manifest.runtime : info, applets: sorted.map(({ name, bytes }) => ({ name, bytes: bytes.length })) });
    return made;
  };
  const one = packed(runtime, [['calc', calc]]);
  const box = packed(runtime, [['zed', hello], ['calc', calc], ['Zed', hello], ['a', calc], ['ab', calc], ['a-b', hello]], { multicall: true });
  assert.ok(packed(box, [['calc', calc]]).equals(one)); // a packed runtime is packed anew
  const file = tempFile(one);
  fs.chmodSync(file, 0o755);
  assert.equal(spawnSync(file, ['6 * 7'], { encoding: 'utf8' }).stdout, '(6 * 7) = 42\n');

  const other = Buffer.from(runtime), at = other.indexOf('"catalog":"') + 11;
  other.write('0123456789abcdef', at);
  assert.match(packed(other, [['calc', calc]]), /^error: runtime catalog 0123456789ab… does not match this compiler's [0-9a-f]{12}…: use a runtime built from the same catalog$/);
  assert.match(takeApart(packed(other, [['calc', calc]], { allow: true })).manifest.runtime.catalog, /^0123456789abcdef/);
  assert.equal(packed(calc, [['calc', calc]]), 'error: not a UVStack runtime: it has no compatibility information');
  assert.equal(packed(runtime, [['a', calc], ['b', calc]]), 'error: a single-module executable takes exactly one module; use multicall');
  assert.equal(packed(runtime, [['a', calc], ['a', hello]], { multicall: true }), 'error: duplicate applet a');
  for (const name of ['-a', '', 'a/b', '.a', 'a b']) assert.equal(packed(runtime, [[name, calc]], { multicall: true }), `error: invalid applet name ${JSON.stringify(name)}`);
  assert.match(packed(runtime, [['a', calc.slice(0, 50)]]), /^error: a: /);

  for (const exe of [one, box]) {
    const a = takeApart(exe);
    assert.equal(vmSync([tools, 'unpack', tempFile(exe)]).stdout, [
      `${a.flags & 1 ? 'multicall' : 'single'} · runtime ${a.runtime.length} bytes · ${info.target} · catalog ${info.catalog.slice(0, 12)}`,
      ...a.modules.map((m) => `${m.name}\t${m.bytes.length}`), ''].join('\n'));
  }
  assert.match(vmSync([tools, 'unpack', tempFile(runtime)]).stderr, /carries no modules/);
  const torn = Buffer.from(one);
  torn.fill(0xff, torn.length - 16, torn.length - 8);
  assert.match(vmSync([tools, 'unpack', tempFile(torn)]).stderr, /payload length exceeds the file/);
});
