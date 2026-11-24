#!/usr/bin/env node
// uvstack: compile, assemble, inspect and run UVStack programs.
import fs from 'node:fs';
import { compile, assemble, disassemble, encodeModule, decodeModule, verify, run } from '../src/index.js';

const USAGE = `usage:
  uvstack run <file> [args...]       run a program (.uvs source, .uva assembly or .uvsb bytecode)
  uvstack build <file> [-o out.uvsb] compile or assemble to a verified UVSB module
  uvstack dis <file>                 print the module as assembly
  uvstack check <file>               compile/decode and verify without running`;

/** Load any supported input as an in-memory module. */
function load(path) {
  if (path.endsWith('.uvs')) return compile(fs.readFileSync(path, 'utf8'));
  if (path.endsWith('.uva')) return assemble(fs.readFileSync(path, 'utf8'));
  return decodeModule(new Uint8Array(fs.readFileSync(path)));
}

async function main([cmd, file, ...rest]) {
  if (!cmd || !file || !['run', 'build', 'dis', 'check'].includes(cmd)) {
    console.error(USAGE);
    return 2;
  }
  const mod = load(file);
  // Always go through the binary format so every command sees what a VM would load.
  const bytes = encodeModule(mod);
  verify(decodeModule(bytes));
  if (cmd === 'run') await run(bytes, { args: rest });
  else if (cmd === 'dis') process.stdout.write(disassemble(decodeModule(bytes)));
  else if (cmd === 'build') {
    const o = rest.indexOf('-o');
    const out = o >= 0 ? rest[o + 1] : file.replace(/\.[^./]+$/, '') + '.uvsb';
    if (!out) { console.error(USAGE); return 2; }
    fs.writeFileSync(out, bytes);
    console.error(`wrote ${out} (${bytes.length} bytes)`);
  }
  return 0;
}

main(process.argv.slice(2)).then(
  (code) => { process.exitCode = code; },
  (e) => {
    console.error(`uvstack: ${e.message}`);
    for (const d of e.diagnostics ?? []) console.error(`  ${d}`);
    process.exitCode = 1;
  },
);
