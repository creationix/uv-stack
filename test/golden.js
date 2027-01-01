// Results that are known to be right, in test/fixtures/golden-*.json. They were saved when two
// independent implementations, this compiler and the one in JavaScript that came before it, agreed on
// each of them. So a change to one is a change to what the tools do: if it is meant, `npm run golden`
// saves the results anew, and the difference is for the commit to explain.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createHash } from 'node:crypto';

const UPDATE = process.env.UVSTACK_GOLDEN === 'update';
const hash = (text) => createHash('sha256').update(text).digest('hex').slice(0, 24);
/** Short results are saved as they are, and of long ones a hash. */
const brief = (text) => (text.length > 240 ? `sha256 ${hash(text)}` : text);

/** The saved results called `name`: a function that checks one of them, which `what` and `input` name. */
export function golden(name) {
  const file = new URL(`fixtures/golden-${name}.json`, import.meta.url);
  const saved = UPDATE ? {} : JSON.parse(fs.readFileSync(file, 'utf8'));
  if (UPDATE) process.on('exit', (status) => { if (status === 0) fs.writeFileSync(file, `${JSON.stringify(saved, null, 1)}\n`); });
  return (what, input, result, message = input) => {
    const key = `${what} ${hash(input)}`, got = brief(result);
    if (UPDATE) { saved[key] = got; return; }
    assert.ok(key in saved, `no result is saved for ${what} of ${message}: run "npm run golden"`);
    if (got !== saved[key]) assert.equal(result, saved[key], `${what} of ${message}`);
  };
}
