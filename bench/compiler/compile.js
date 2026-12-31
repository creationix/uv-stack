// The JavaScript compiler doing what `uvstack.uvs build FILE OUT` does, and no more: read a
// source, check that it is UTF-8, compile it, write the module. (`uvstack build` also starts the
// VM to verify what it made.) With a third argument it compiles that many times in one process,
// and prints how long each took in milliseconds, to show a JIT warming up.
import { isUtf8 } from 'node:buffer';
import fs from 'node:fs';
import { compile } from '../../src/compiler/compile.js';
import { encodeModule } from '../../src/module.js';

const [file, out, times] = process.argv.slice(2);
const build = () => {
  const source = fs.readFileSync(file);
  if (!isUtf8(source)) throw new Error(`${file}: not UTF-8`);
  fs.writeFileSync(out, encodeModule(compile(source.toString('utf8'))));
};
if (!times) build();
else {
  const took = [];
  for (let i = 0; i < Number(times); i++) {
    const from = performance.now();
    build();
    took.push((performance.now() - from).toFixed(1));
  }
  console.log(took.join(' '));
}
