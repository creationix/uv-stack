import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { CATALOG, CATALOG_LINES, HANDLE_EVENTS, STD_TYPES } from '../src/std.js';
import * as T from '../src/types.js';

test('both copies of the catalog are generated from native/src/catalog.txt', () => {
  execFileSync(process.execPath, [new URL('../scripts/gen-catalog.mjs', import.meta.url).pathname, '--check']);
});

test('the catalog text declares every import, type and handle event set', () => {
  assert.equal(CATALOG.length, CATALOG_LINES.filter((l) => l.startsWith('import ')).length);
  assert.ok(STD_TYPES.get('core.Error') && STD_TYPES.get('uv.ExitStatus'));
  assert.deepEqual([...HANDLE_EVENTS.keys()], ['uv.Timer', 'uv.Child', 'uv.TcpListener', 'uv.UdpSocket', 'uv.Signal']);
  assert.deepEqual(CATALOG.find((e) => e.key === 'core.list.new').params(3).map(T.show), ['$T', '$T', '$T']);
});
