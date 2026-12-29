// Wire and JSON codecs, driven through `uvstack-vm --codec`.
//   1. the interoperability vectors from the specification, written out by hand
//   2. test/fixtures/codec-vectors.json: 581 golden vectors (hand-picked edge
//      cases plus mutated packets) recorded from the original reference codec
//   3. size-limit cases that are too large to keep in a fixture
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { hex, toHex, vmSync, tempFile, build } from './helpers.js';

const DEEP = (n) => 'Option<'.repeat(n) + 'Unit' + '>'.repeat(n);
// Declares every type the vectors name; `shapes` exists only to instantiate the structural ones.
const MODULE = tempFile(build(`
fn valid_topic(s: String) -> Bool {
  if s.is_empty() { return false }
  for b in s.bytes().to_list() {
    if !byte.is_ascii_alnum(b) && !b"._-".contains(b) { return false }
  }
  return true
}
@wire newtype Topic(String) where valid_topic
@wire enum Command { Subscribe(Topic) = 1; Publish(Topic, Bytes) = 2; Unsubscribe(Topic) = 3; Ping = 4 }
@wire enum Reply { Message(Topic, Bytes) = 1; Pong = 2 }
@wire record Pair { name: String; size: Int }
@wire record Node { value: Int; next: Option<Node> }
@wire enum Chain { Nil = 0; Cons(Int, Chain) = 1 }
fn shapes(a: List<Unit>, b: Option<Unit>, c: (Int, Int), d: List<Result<(Pair, Option<Unit>), Byte>>,
          e: Option<Int>, f: List<Int>, g: ${DEEP(64)}, h: List<Bool>, i: List<Command>) -> Unit {}
task main() -> Unit {}`));

const text = (s) => new TextEncoder().encode(s);

/**
 * Decode `packet` as `type`. Returns "err <DecodeError>", "trap <code>", or
 * "ok <canonical binary hex> <canonical JSON>" for the decoded value.
 */
function codec(type, format, packet) {
  const r = vmSync(['--codec', MODULE, type, format, `@${tempFile(packet, 'packet')}`]);
  if (r.status === 1) return `trap ${r.stderr.split(':')[0]}`;
  assert.equal(r.status, 0, `uvstack-vm failed: ${r.stderr}`);
  return r.stdout.trimEnd().split('\n').join(' ');
}

test('specification vectors: binary', () => {
  const PUBLISH = 'ok 0203612e620300ff41 {"Publish":["a.b","AP9B"]}';
  assert.equal(codec('app.Command', 'binary', hex('02 03 61 2e 62 03 00 ff 41')), PUBLISH);
  assert.equal(codec('app.Reply', 'binary', hex('01 03 61 2e 62 03 00 ff 41')), 'ok 0103612e620300ff41 {"Message":["a.b","AP9B"]}');
  assert.equal(codec('app.Command', 'binary', hex('04')), 'ok 04 "Ping"');
  assert.equal(codec('app.Reply', 'binary', hex('02')), 'ok 02 "Pong"');
  assert.equal(codec('Int', 'binary', hex('01')), 'ok 01 "-1"');
  assert.equal(codec('Int', 'binary', hex('ff ff ff ff ff ff ff ff ff 01')), 'ok ffffffffffffffffff01 "-9223372036854775808"');
  const errors = [
    ['app.Command', '82 00', 'InvalidVarint'], ['app.Command', '05', 'InvalidTag'], ['app.Command', '02 00 00', 'InvalidValue'],
    ['app.Reply', '01 01 ff 00', 'InvalidUtf8'], ['app.Command', '02 01 61 02 ff', 'UnexpectedEnd'],
    ['List<Unit>', '80 80 40', 'LimitExceeded'], ['app.Command', '01 01 61 00', 'TrailingBytes'],
  ];
  for (const [type, packet, want] of errors) assert.equal(codec(type, 'binary', hex(packet)), `err ${want}`, packet);
});

test('specification vectors: JSON', () => {
  assert.equal(codec('app.Command', 'json', text('{"Publish":["a.b","AP9B"]}')), 'ok 0203612e620300ff41 {"Publish":["a.b","AP9B"]}');
  assert.equal(codec('app.Reply', 'json', text('{"Message":["a.b","AP9B"]}')), 'ok 0103612e620300ff41 {"Message":["a.b","AP9B"]}');
  // Command.Publish(Topic "news", "hi"): encode_json and the wire encoding of the same value
  assert.equal(codec('app.Command', 'binary', hex('02 04 6e 65 77 73 02 68 69')), 'ok 02046e6577730268' + '69 {"Publish":["news","aGk="]}');
  assert.equal(codec('Int', 'json', text('"-9223372036854775808"')), 'ok ffffffffffffffffff01 "-9223372036854775808"');
  assert.equal(codec('Int', 'json', text('"9223372036854775807"')), 'ok feffffffffffffffff01 "9223372036854775807"');
  assert.equal(codec('Byte', 'json', text('1e0')), 'err InvalidValue');
  assert.equal(codec('Bytes', 'json', text('"AR=="')), 'err InvalidBase64');
  assert.equal(codec('Option<Unit>', 'json', text('{ "Some" : null }')), 'ok 01 {"Some":null}');
  assert.equal(codec('Option<Unit>', 'json', text('"None"')), 'ok 00 "None"');
  assert.equal(codec('app.Command', 'json', text('"Ping"')), 'ok 04 "Ping"');
  assert.equal(codec('app.Command', 'json', text('{"Ping":null}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{"Subscribe":""}')), 'err InvalidValue');
  assert.equal(codec('app.Command', 'json', text('{"Subscribe":"a","\\u0053ubscribe":"b"}')), 'err InvalidJson');
  // the case's form follows its field count, and a case is one member
  assert.equal(codec('Option<Unit>', 'json', text('{"None":[]}')), 'err JsonShape');
  assert.equal(codec('Option<Unit>', 'json', text('"Some"')), 'err JsonShape');
  assert.equal(codec('Option<Unit>', 'json', text('{"Some":[null]}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{"Publish":"a.b"}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{"Publish":["a.b"]}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{"Subscribe":"a","Unsubscribe":"b"}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{}')), 'err JsonShape');
  assert.equal(codec('app.Command', 'json', text('{"Nope":"a"}')), 'err InvalidTag');
  assert.equal(codec('app.Command', 'json', text('["Subscribe","a"]')), 'err JsonShape');
  // one field that is itself a tuple is that tuple's array, with no extra wrapping
  const nested = 'List<Result<(app.Pair,Option<Unit>),Byte>>';
  assert.equal(codec(nested, 'json', text('[{"Ok":[{"name":"x","size":"4"},"None"]}]')), 'ok 010001780800 [{"Ok":[{"name":"x","size":"4"},"None"]}]');
  assert.equal(codec(nested, 'json', text('[{"Ok":[[{"name":"x","size":"4"},"None"]]}]')), 'err JsonShape');
});

test('golden vectors', () => {
  const vectors = JSON.parse(fs.readFileSync(new URL('./fixtures/codec-vectors.json', import.meta.url), 'utf8'));
  assert.ok(vectors.length > 500);
  for (const [type, format, packet, want] of vectors) assert.equal(codec(type, format, hex(packet)), want, `${type} ${format} ${packet.slice(0, 80)}`);
});

test('size limits', () => {
  assert.equal(codec('Bytes', 'binary', new Uint8Array(1048577)), 'err PacketTooLarge');
  assert.equal(codec('Unit', 'json', new Uint8Array(1048577).fill(32)), 'err PacketTooLarge');
  // A maximal Bytes payload decodes, but its base64 form no longer fits in a packet.
  const big = new Uint8Array(1048576);
  big.set([0xfd, 0xff, 0x3f]);
  assert.equal(codec('Bytes', 'binary', big), 'trap EncodeLimit');
  const fits = new Uint8Array(700003);
  fits.set([0xe0, 0xdc, 0x2a]); // length prefix for 700000 bytes
  assert.equal(codec('Bytes', 'binary', fits).slice(0, 12), 'ok e0dc2a000');
  assert.equal(codec(DEEP(64), 'binary', hex('01 '.repeat(63) + '00')).slice(0, 5), 'ok 01');
  assert.equal(codec(DEEP(64), 'binary', hex('01 '.repeat(64))), 'err LimitExceeded');
});

test('types that contain themselves', () => {
  const NODES = 'ok 02010400 {"value":"1","next":{"Some":{"value":"2","next":"None"}}}';
  assert.equal(codec('app.Node', 'binary', hex('02 01 04 00')), NODES);
  assert.equal(codec('app.Node', 'json', text('{"next":{"Some":{"next":"None","value":"2"}},"value":"1"}')), NODES);
  const CHAIN = 'ok 0102010400 {"Cons":["1",{"Cons":["2","Nil"]}]}';
  assert.equal(codec('app.Chain', 'binary', hex('01 02 01 04 00')), CHAIN);
  assert.equal(codec('app.Chain', 'json', text('{"Cons":["1",{"Cons":["2","Nil"]}]}')), CHAIN);
  assert.equal(codec('app.Chain', 'binary', hex('00')), 'ok 00 "Nil"');
  assert.equal(codec('app.Node', 'binary', hex('02 01 04')), 'err UnexpectedEnd');
  assert.equal(codec('app.Node', 'binary', hex('02 02')), 'err InvalidTag');
  assert.equal(codec('app.Chain', 'json', text('{"Cons":["1",{"Kons":["2","Nil"]}]}')), 'err InvalidTag');
  assert.equal(codec('app.Chain', 'json', text('{"Cons":["1"]}')), 'err JsonShape');

  // The depth limit is what bounds such a value. A link of Node is a record and an
  // Option, two levels; a Cons is one, with its fields a level below it.
  const nodes = (n) => hex('02 01 '.repeat(n - 1) + '02 00');
  const conses = (n) => hex('01 02 '.repeat(n) + '00');
  const jsonNodes = (n) => text('{"value":"1","next":{"Some":'.repeat(n - 1) + '{"value":"1","next":"None"}' + '}}'.repeat(n - 1));
  const jsonConses = (n) => text('{"Cons":["1",'.repeat(n) + '"Nil"' + ']}'.repeat(n));
  for (const [type, packet, json, most] of [['app.Node', nodes, jsonNodes, 32], ['app.Chain', conses, jsonConses, 63]]) {
    assert.equal(codec(type, 'binary', packet(most)).slice(0, 3), 'ok ', `${type} binary ${most}`);
    assert.equal(codec(type, 'binary', packet(most + 1)), 'err LimitExceeded', `${type} binary ${most + 1}`);
    assert.equal(codec(type, 'json', json(most)).slice(0, 3), 'ok ', `${type} json ${most}`);
    assert.equal(codec(type, 'json', json(most + 1)), 'err LimitExceeded', `${type} json ${most + 1}`);
    // Either form of the longest value decodes to the same one.
    assert.equal(codec(type, 'json', json(most)), codec(type, 'binary', packet(most)));
  }
});
