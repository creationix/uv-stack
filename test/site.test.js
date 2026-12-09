// The website's code is the language as it is: every complete program (one with `task main`)
// in a uvs code block on the site's pages must compile and verify.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { compile, encodeModule } from '../src/index.js';

const root = new URL('../', import.meta.url);
const pages = ['index.html', 'README.md', ...['devlog', 'docs'].flatMap((dir) =>
  fs.readdirSync(new URL(`${dir}/`, root)).filter((n) => /\.(md|html)$/.test(n)).map((n) => `${dir}/${n}`))];

const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
const blocks = (text) => [
  ...[...text.matchAll(/```uvs\n([\s\S]*?)```/g)].map((m) => m[1]),
  ...[...text.matchAll(/<code class="language-uvs">([\s\S]*?)<\/code>/g)].map((m) => unescape(m[1])),
];

test('every complete program on the site compiles', () => {
  let count = 0;
  for (const page of pages) {
    for (const source of blocks(fs.readFileSync(new URL(page, root), 'utf8'))) {
      if (!/\btask main\(/.test(source)) continue;
      assert.doesNotThrow(() => encodeModule(compile(source)), `a program in ${page}`);
      count++;
    }
  }
  assert.ok(count >= 2, `found ${count} programs`);
});
