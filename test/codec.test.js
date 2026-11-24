// Interoperability vectors from the specification, plus round trips.
import test from 'node:test';
import assert from 'node:assert/strict';
import * as T from '../src/types.js';
import { encode, decode, DECODE_ERRORS, MAX_PACKET } from '../src/wire.js';
import { encodeJson, decodeJson } from '../src/json.js';
import { hex } from './helpers.js';

const Topic = T.newtype('app.Topic', true, T.Str, 'valid_topic');
const Command = T.enumT('app.Command', true, [['Subscribe', [Topic], 1], ['Publish', [Topic, T.Bytes], 2], ['Unsubscribe', [Topic], 3]]);
const Reply = T.enumT('app.Reply', true, [['Message', [Topic, T.Bytes], 1]]);
const validate = (ty, s) => /^[A-Za-z0-9._-]+$/.test(s);
const text = (s) => new TextEncoder().encode(s);
const errName = (r) => { assert.equal(r.tag, 1, 'expected Err'); return DECODE_ERRORS[r.val.tag]; };
const okVal = (r) => { assert.equal(r.tag, 0, `expected Ok, got ${r.tag === 1 ? DECODE_ERRORS[r.val.tag] : ''}`); return r.val; };

test('binary: valid vectors', () => {
  const pub = okVal(decode(Command, hex('02 03 61 2e 62 03 00 ff 41'), validate));
  assert.deepEqual(pub, { tag: 1, val: ['a.b', hex('00ff41')] });
  assert.deepEqual(encode(Command, pub), hex('02 03 61 2e 62 03 00 ff 41'));
  const msg = okVal(decode(Reply, hex('01 03 61 2e 62 03 00 ff 41'), validate));
  assert.deepEqual(msg, { tag: 0, val: ['a.b', hex('00ff41')] });
  assert.equal(okVal(decode(T.Int, hex('01'))), -1n);
  assert.equal(okVal(decode(T.Int, hex('ff ff ff ff ff ff ff ff ff 01'))), -(2n ** 63n));
  assert.deepEqual(encode(T.Int, -(2n ** 63n)), hex('ff ff ff ff ff ff ff ff ff 01'));
  assert.deepEqual(encode(Command, { tag: 1, val: ['news', text('hi')] }), hex('02 04 6e 65 77 73 02 68 69'));
});

test('binary: error vectors', () => {
  const cases = [
    [Command, '82 00', 'InvalidVarint'],
    [Command, '04', 'InvalidTag'],
    [Command, '02 00 00', 'InvalidValue'],
    [Reply, '01 01 ff 00', 'InvalidUtf8'],
    [Command, '02 01 61 02 ff', 'UnexpectedEnd'],
    [T.List(T.Unit), '80 80 40', 'LimitExceeded'],
    [Command, '01 01 61 00', 'TrailingBytes'],
    [T.Bool, '02', 'InvalidTag'],
    [T.Option(T.Int), '02', 'InvalidTag'],
    [T.Int, 'ff ff ff ff ff ff ff ff ff 02', 'InvalidVarint'],
    [T.Bytes, 'ff ff ff ff 1f', 'InvalidVarint'],
    [T.Bytes, '81 80 40 00', 'LimitExceeded'],
    [T.Int, '', 'UnexpectedEnd'],
  ];
  for (const [ty, bytes, want] of cases) assert.equal(errName(decode(ty, hex(bytes), validate)), want, bytes);
  assert.equal(errName(decode(T.Bytes, new Uint8Array(MAX_PACKET + 1), validate)), 'PacketTooLarge');
});

test('binary: nested round trip and limits', () => {
  const Pair = T.record('app.Pair', true, [['name', T.Str], ['size', T.Int]]);
  const ty = T.List(T.Result(T.Tuple([Pair, T.Option(T.Unit)]), T.Byte));
  const v = [{ tag: 0, val: [['x\u0000y', 4n], { tag: 1, val: null }] }, { tag: 1, val: 255 }, { tag: 0, val: [['', -7n], { tag: 0, val: null }] }];
  assert.deepEqual(okVal(decode(ty, encode(ty, v), validate)), v);
  assert.deepEqual(okVal(decodeJson(ty, encodeJson(ty, v), validate)), v);
  // depth: 64 levels of Option are fine, 65 are not
  let deep = T.Unit, val = null, bytes = [];
  for (let i = 0; i < 64; i++) { deep = T.Option(deep); val = { tag: 1, val }; bytes.push(1); }
  assert.equal(errName(decode(deep, Uint8Array.from(bytes))), 'LimitExceeded');
  assert.throws(() => encode(deep, val), /limits/);
  assert.equal(okVal(decode(deep, Uint8Array.from(bytes.slice(1).concat(0)))).tag, 1);
});

test('json: vectors', () => {
  const pub = okVal(decodeJson(Command, text('{"case":"Publish","fields":["a.b","AP9B"]}'), validate));
  assert.deepEqual(encode(Command, pub), hex('02 03 61 2e 62 03 00 ff 41'));
  const msg = okVal(decodeJson(Reply, text('{"case":"Message","fields":["a.b","AP9B"]}'), validate));
  assert.deepEqual(encode(Reply, msg), hex('01 03 61 2e 62 03 00 ff 41'));
  const news = '{"case":"Publish","fields":["news","aGk="]}';
  assert.deepEqual(okVal(decodeJson(Command, text(news), validate)), { tag: 1, val: ['news', text('hi')] });
  assert.equal(new TextDecoder().decode(encodeJson(Command, { tag: 1, val: ['news', text('hi')] })), news);
  assert.equal(okVal(decodeJson(T.Int, text('"-9223372036854775808"'))), -(2n ** 63n));
  assert.equal(new TextDecoder().decode(encodeJson(T.Int, 2n ** 63n - 1n)), '"9223372036854775807"');
  assert.equal(errName(decodeJson(T.Byte, text('1e0'))), 'InvalidValue');
  assert.equal(errName(decodeJson(T.Bytes, text('"AR=="'))), 'InvalidBase64');
  const someUnit = okVal(decodeJson(T.Option(T.Unit), text('{"fields":[null],"case":"Some"}')));
  assert.deepEqual(someUnit, { tag: 1, val: null });
  assert.equal(new TextDecoder().decode(encodeJson(T.Option(T.Unit), someUnit)), '{"case":"Some","fields":[null]}');
  assert.equal(new TextDecoder().decode(encodeJson(T.Option(T.Unit), { tag: 0, val: null })), '{"case":"None","fields":[]}');
  assert.equal(errName(decodeJson(Command, text('{"case":"Subscribe","fields":[""]}'), validate)), 'InvalidValue');
  assert.equal(errName(decodeJson(Command, text('{"case":"Subscribe","\\u0063ase":"Publish","fields":[]}'), validate)), 'InvalidJson');
});

test('json: accepted input and error classes', () => {
  const Pair = T.record('app.Pair', true, [['name', T.Str], ['size', T.Int]]);
  assert.deepEqual(okVal(decodeJson(Pair, text(' {\n"size" : "4" ,\t"name":"\\ud83d\\ude00\\/\\u0041"}\r\n'))), ['\u{1f600}/A', 4n]);
  assert.equal(new TextDecoder().decode(encodeJson(T.Str, 'a"\\\n\u0001/é')), '"a\\"\\\\\\n\\u0001/é"');
  const cases = [
    [T.Str, '"\\ud83d"', 'InvalidJson'],
    [T.Str, '"\\ude00\\ud83d"', 'InvalidJson'],
    [T.List(T.Int), '["1",]', 'InvalidJson'],
    [T.Unit, '﻿null', 'InvalidJson'],
    [T.Unit, 'null // c', 'TrailingBytes'],
    [T.Unit, 'nul', 'InvalidJson'],
    [T.Int, '5', 'JsonShape'],
    [T.Int, '"05"', 'InvalidValue'],
    [T.Int, '"9223372036854775808"', 'InvalidValue'],
    [T.Byte, '256', 'InvalidValue'],
    [T.Byte, '"1"', 'JsonShape'],
    [T.Bytes, '"aGk"', 'InvalidBase64'],
    [T.Bytes, '"aG k"', 'InvalidBase64'],
    [T.Bytes, '"a=k="', 'InvalidBase64'],
    [Pair, '{"name":"x"}', 'JsonShape'],
    [Pair, '{"name":"x","size":"1","extra":null}', 'JsonShape'],
    [T.Tuple([T.Int, T.Int]), '["1"]', 'JsonShape'],
    [Command, '{"case":"Nope","fields":[]}', 'InvalidTag'],
    [Command, '{"case":"Subscribe","fields":[]}', 'JsonShape'],
    [Command, '{"case":1,"fields":[]}', 'JsonShape'],
    [T.Unit, '['.repeat(129) + ']'.repeat(129), 'LimitExceeded'],
  ];
  for (const [ty, json, want] of cases) assert.equal(errName(decodeJson(ty, text(json), validate)), want, json);
  assert.equal(errName(decodeJson(T.Unit, Uint8Array.from([0x22, 0xff, 0x22]))), 'InvalidUtf8');
  assert.equal(errName(decodeJson(T.Unit, new Uint8Array(MAX_PACKET + 1).fill(32))), 'PacketTooLarge');
  assert.deepEqual(okVal(decodeJson(T.Bytes, text('""'))), new Uint8Array(0));
});
