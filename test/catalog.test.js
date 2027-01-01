import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

test("the compiler's copy of the catalog is generated from native/src/catalog.txt", () => {
  execFileSync(process.execPath, [fileURLToPath(new URL('../scripts/gen-catalog.mjs', import.meta.url)), '--check']);
});
