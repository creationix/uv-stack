// Regenerate the copies of native/src/catalog.txt, the catalog the VM embeds:
// src/catalog-data.js, and catalog() in compiler/uvstack.uvs.
// `node scripts/gen-catalog.mjs --check` fails if one is stale.
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('..', import.meta.url);
const read = (path) => readFileSync(new URL(path, root), 'utf8');
const text = read('native/src/catalog.txt');
const lines = text.split('\n').map((l) => l.trim()).filter((l) => l && l[0] !== '#');

const self = read('compiler/uvstack.uvs');
const FROM = '// ---- catalog: generated from native/src/catalog.txt by scripts/gen-catalog.mjs, do not edit\n';
const TO = '// ---- end of the catalog\n';
const [before, rest] = self.split(FROM), after = rest?.split(TO)[1];
if (after === undefined) throw new Error('compiler/uvstack.uvs has lost the marks around its catalog');
const list = `\nfn catalog() -> List<String> {\n  [\n${lines.map((l) => `    ${JSON.stringify(l)}`).join(',\n')}\n  ]\n}\n\n`;

const copies = {
  'src/catalog-data.js': `// Generated from native/src/catalog.txt by scripts/gen-catalog.mjs: do not edit.\nexport default ${JSON.stringify(text)};\n`,
  'compiler/uvstack.uvs': before + FROM + list + TO + after,
};
for (const [path, made] of Object.entries(copies)) {
  if (!process.argv.includes('--check')) writeFileSync(new URL(path, root), made);
  else if (read(path) !== made) { console.error(`${path} is stale: run npm run gen:catalog`); process.exit(1); }
}
