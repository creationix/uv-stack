// Regenerate src/catalog-data.js from native/src/catalog.txt, the catalog
// the VM embeds. `node scripts/gen-catalog.mjs --check` fails if it is stale.
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('..', import.meta.url);
const text = readFileSync(new URL('native/src/catalog.txt', root), 'utf8');
const out = `// Generated from native/src/catalog.txt by scripts/gen-catalog.mjs: do not edit.\nexport default ${JSON.stringify(text)};\n`;
const target = new URL('src/catalog-data.js', root);
if (process.argv.includes('--check')) {
  if (readFileSync(target, 'utf8') !== out) { console.error('src/catalog-data.js is stale: run npm run gen:catalog'); process.exit(1); }
} else writeFileSync(target, out);
