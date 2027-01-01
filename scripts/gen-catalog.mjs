// Regenerate the copies of native/src/catalog.txt, the catalog the VM embeds:
// src/catalog-data.js, catalog() in compiler/uvstack.uvs, and the end of compiler/tools.uvs.
// `node scripts/gen-catalog.mjs --check` fails if one is stale.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('..', import.meta.url);
const read = (path) => readFileSync(new URL(path, root), 'utf8');
const text = read('native/src/catalog.txt');
const lines = text.split('\n').map((l) => l.trim()).filter((l) => l && l[0] !== '#');

/** The text of `path` with `made` between its marks around `what`. */
function between(path, what, made) {
  const text = read(path);
  const from = `// ---- ${what}: generated from native/src/catalog.txt by scripts/gen-catalog.mjs, do not edit\n`, to = `// ---- end of the ${what}\n`;
  const [before, rest] = text.split(from), after = rest?.split(to)[1];
  if (after === undefined) throw new Error(`${path} has lost the marks around its ${what}`);
  return `${before}${from}\n${made}\n${to}${after}`;
}
const list = (items) => `  [\n${items.map((l) => `    ${JSON.stringify(l)}`).join(',\n')}\n  ]\n`;

// Each handle that is a source, with the events it has.
const handles = lines.map((l) => l.split(' ')).filter((w) => w[0] === 'handle' && w[2]).map(([, key, events]) =>
  [key, ...lines.find((l) => l.startsWith(`enum ${events} `)).split(' ').slice(2).map((c) => c.split('(')[0])].join(' '));

const copies = {
  'src/catalog-data.js': `// Generated from native/src/catalog.txt by scripts/gen-catalog.mjs: do not edit.\nexport default ${JSON.stringify(text)};\n`,
  'compiler/uvstack.uvs': between('compiler/uvstack.uvs', 'catalog', `fn catalog() -> List<String> {\n${list(lines)}}\n`),
  'compiler/tools.uvs': between('compiler/tools.uvs', 'catalog', `/// What a runtime with this catalog gives as its hash.\nfn catalog_hash() -> String { "${createHash('sha256').update(lines.join('\n')).digest('hex')}" }\n\n/// The handles that are sources, each with its events.\nfn handles() -> List<String> {\n${list(handles)}}\n`),
};
for (const [path, made] of Object.entries(copies)) {
  if (!process.argv.includes('--check')) writeFileSync(new URL(path, root), made);
  else if (read(path) !== made) { console.error(`${path} is stale: run npm run gen:catalog`); process.exit(1); }
}
