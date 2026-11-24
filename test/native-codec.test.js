// Differential codec tests: for every packet, the native VM and the
// JavaScript reference must agree on the decoded value or the DecodeError.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { compile, encodeModule, decodeModule, verify, encode, decode, encodeJson, decodeJson, DECODE_ERRORS } from '../src/index.js';
import { hex, toHex, NATIVE, nativeSync, moduleFile } from './helpers.js';

const DEEP = (n) => 'Option<'.repeat(n) + 'Unit' + '>'.repeat(n);
const SOURCE = `
fn valid_topic(s: String) -> Bool {
  if s.is_empty() { return false }
  for b in s.bytes().to_list() {
    if !byte.is_ascii_alnum(b) && !b"._-".contains(b) { return false }
  }
  return true
}
@wire newtype Topic(String) where valid_topic
@wire enum Command { Subscribe(Topic) = 1; Publish(Topic, Bytes) = 2; Unsubscribe(Topic) = 3 }
@wire enum Reply { Message(Topic, Bytes) = 1 }
@wire record Pair { name: String; size: Int }
fn shapes(a: List<Unit>, b: Option<Unit>, c: (Int, Int), d: List<Result<(Pair, Option<Unit>), Byte>>,
          e: Option<Int>, f: List<Int>, g: ${DEEP(64)}, h: List<Bool>, i: List<Command>) -> Unit {}
task main() -> Unit {}`;

const bytes = encodeModule(compile(SOURCE));
const linked = verify(decodeModule(bytes));
const tyOf = (sig) => linked.tys.find((t) => t.sig === sig) ?? assert.fail(`no type ${sig}`);
const validate = (ty, s) => /^[A-Za-z0-9._-]+$/.test(s);
const text = (s) => new TextEncoder().encode(s);

/** What the reference implementation says about a packet. */
function reference(sig, format, packet) {
  const ty = tyOf(sig);
  const r = format === 'json' ? decodeJson(ty, packet, validate) : decode(ty, packet, validate);
  if (r.tag === 1) return `err ${DECODE_ERRORS[r.val.tag]}\n`;
  try {
    return `ok\n${toHex(encode(ty, r.val))}\n${new TextDecoder().decode(encodeJson(ty, r.val))}\n`;
  } catch (e) {
    return `trap ${e.code}\n`; // re-encoding can exceed a limit, e.g. base64 growth
  }
}
let file;
function native(sig, format, packet) {
  const tmp = `${file}.packet`;
  fs.writeFileSync(tmp, packet);
  const r = nativeSync(['--codec', file, sig, format, `@${tmp}`]);
  if (r.status === 1) return `trap ${r.stderr.split(':')[0]}\n`;
  assert.equal(r.status, 0, `uvstack-vm failed: ${r.stderr}`);
  return r.stdout;
}
const agree = (sig, format, packet) => assert.equal(native(sig, format, packet), reference(sig, format, packet), `${sig} ${format} ${toHex(packet).slice(0, 80)}`);

const BINARY = [
  ['app.Command', '02 03 61 2e 62 03 00 ff 41'], ['app.Reply', '01 03 61 2e 62 03 00 ff 41'], ['Int', '01'],
  ['Int', 'ff ff ff ff ff ff ff ff ff 01'], ['app.Command', '82 00'], ['app.Command', '04'], ['app.Command', '02 00 00'],
  ['app.Reply', '01 01 ff 00'], ['app.Command', '02 01 61 02 ff'], ['List<Unit>', '80 80 40'], ['app.Command', '01 01 61 00'],
  ['Bool', '02'], ['Bool', '01'], ['Option<Int>', '02'], ['Option<Int>', '01 7f'], ['Int', 'ff ff ff ff ff ff ff ff ff 02'],
  ['Bytes', 'ff ff ff ff 1f'], ['Bytes', '81 80 40 00'], ['Int', ''], ['Unit', ''], ['Unit', '00'], ['String', '03 e2 82 ac'],
  ['String', '02 c0 80'], ['(Int,Int)', '02 03'], ['List<Int>', '03 00 01 02'], ['List<Bool>', '02 01 00'],
  ['List<Result<(app.Pair,Option<Unit>),Byte>>', '02 00 01 78 08 01 01 ff'], ['app.Pair', '00 00'],
  [DEEP(64), '01 '.repeat(63) + '00'], [DEEP(64), '01 '.repeat(64)], ['List<app.Command>', '02 01 01 61 03 01 62'],
];
const JSON_CASES = [
  ['app.Command', '{"case":"Publish","fields":["a.b","AP9B"]}'], ['app.Reply', '{"case":"Message","fields":["a.b","AP9B"]}'],
  ['app.Command', '{"case":"Publish","fields":["news","aGk="]}'], ['Int', '"-9223372036854775808"'], ['Int', '"9223372036854775807"'],
  ['Int', '"9223372036854775808"'], ['Int', '"-0"'], ['Int', '"05"'], ['Int', '5'], ['Int', '""'], ['Byte', '1e0'], ['Byte', '255'],
  ['Byte', '256'], ['Byte', '-1'], ['Byte', '01'], ['Byte', '"1"'], ['Bytes', '"AR=="'], ['Bytes', '"aGk"'], ['Bytes', '"aG k"'],
  ['Bytes', '"a=k="'], ['Bytes', '""'], ['Bytes', '"AA=="'], ['Bytes', '"AAA="'], ['Option<Unit>', '{"fields":[null],"case":"Some"}'],
  ['Option<Unit>', '{"case":"None","fields":[]}'], ['app.Command', '{"case":"Subscribe","fields":[""]}'],
  ['app.Command', '{"case":"Subscribe","\\u0063ase":"Publish","fields":[]}'], ['app.Command', '{"case":"Nope","fields":[]}'],
  ['app.Command', '{"case":"Subscribe","fields":[]}'], ['app.Command', '{"case":1,"fields":[]}'],
  ['app.Pair', ' {\n"size" : "4" ,\t"name":"\\ud83d\\ude00\\/\\u0041\\b\\f\\n\\r\\t\\u0001"}\r\n'], ['app.Pair', '{"name":"x"}'],
  ['app.Pair', '{"name":"x","size":"1","extra":null}'], ['(Int,Int)', '["1"]'], ['(Int,Int)', '["1","-2"]'],
  ['String', '"\\ud83d"'], ['String', '"\\ude00\\ud83d"'], ['String', '"a\tb"'], ['String', '"é€"'], ['List<Int>', '["1",]'],
  ['List<Int>', '[]'], ['Unit', '﻿null'], ['Unit', 'null // c'], ['Unit', 'nul'], ['Unit', 'null'], ['List<Bool>', '[true,false]'],
  ['List<Bool>', '[true false]'], ['Unit', '['.repeat(129) + ']'.repeat(129)], ['Unit', '['.repeat(128) + ']'.repeat(128)],
  ['List<Result<(app.Pair,Option<Unit>),Byte>>', '[{"case":"Ok","fields":[[{"name":"x","size":"4"},{"case":"Some","fields":[null]}]]},{"case":"Err","fields":[7]}]'],
];

test('native codecs agree with the reference', { skip: !NATIVE && 'set UVSTACK_VM=native' }, () => {
  file = moduleFile(bytes);
  for (const [sig, packet] of BINARY) agree(sig, 'binary', hex(packet));
  for (const [sig, json] of JSON_CASES) agree(sig, 'json', text(json));
  agree('Bytes', 'binary', new Uint8Array(1048577));
  agree('Unit', 'json', new Uint8Array(1048577).fill(32));
  agree('Unit', 'json', Uint8Array.from([0x22, 0xff, 0x22]));
  const big = new Uint8Array(1048576); // a maximal Bytes payload does not fit once its length prefix is added
  big.set([0xfd, 0xff, 0x3f]);
  agree('Bytes', 'binary', big);
});

test('native codecs agree with the reference on mutated packets', { skip: !NATIVE && 'set UVSTACK_VM=native' }, () => {
  file = moduleFile(bytes);
  let seed = 0x2f6e2b1;
  const rand = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; };
  const mutate = (input, alphabet) => {
    const out = Array.from(input);
    for (let k = rand(3) + 1; k > 0; k--) {
      const at = rand(out.length + 1), what = rand(3);
      if (what === 0) out.splice(at, 1);
      else if (what === 1) out.splice(at, 0, alphabet[rand(alphabet.length)]);
      else if (at < out.length) out[at] = alphabet[rand(alphabet.length)];
    }
    return Uint8Array.from(out);
  };
  const anyByte = Array.from({ length: 256 }, (_, i) => i);
  const jsonBytes = Array.from(text('{}[]",:\\ u0123456789aceflnrstu-+.eE=/Aé'));
  for (let i = 0; i < 250; i++) {
    const [sig, packet] = BINARY[rand(BINARY.length)];
    agree(sig, 'binary', mutate(hex(packet), anyByte));
    const [jsig, json] = JSON_CASES[rand(JSON_CASES.length)];
    agree(jsig, 'json', mutate(text(json), jsonBytes));
  }
});
