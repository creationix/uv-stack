// Random programs made of matches: nested enums, pairs and literals, with the
// arm that each value should take found by trying the patterns in order.
import { compile, UvstackError } from '../src/index.js';

const ENUMS = {
  Color: { Red: [], Green: [], Blue: [], Gray: [] },
  Flag: { On: [], Off: [] },
  Tree: { Leaf: [], Num: ['Int'], Dyed: ['Color', 'Flag'], Both: ['Tree', 'Tree'], Tagged: ['String', 'Tree'], Bare: [], Lots: ['Int', 'Tree', 'Color', 'String'] },
  'Option<Color>': { None: [], Some: ['Color'] },
  'Option<Tree>': { None: [], Some: ['Tree'] },
  'Result<Int, Color>': { Ok: ['Int'], Err: ['Color'] },
};
const PAIRS = { '(Color, Flag)': ['Color', 'Flag'], '(Tree, Tree)': ['Tree', 'Tree'], '(Bool, (Color, Int))': ['Bool', '(Color, Int)'], '(Color, Int)': ['Color', 'Int'], '(String, Option<Color>)': ['String', 'Option<Color>'] };
const PLAIN = { Int: ['0', '1', '2', '-5'], Bool: ['true', 'false'], String: ['"a"', '"b"', '""'], Byte: ['0', '7', '255'] };
const TYPES = [...Object.keys(ENUMS), ...Object.keys(PAIRS), ...Object.keys(PLAIN)];
const named = (type) => type.replace(/\W+/g, '_');

const DECLARED = `
enum Color { Red; Green; Blue; Gray }
enum Flag { On; Off }
enum Tree { Leaf; Num(Int); Dyed(Color, Flag); Both(Tree, Tree); Tagged(String, Tree); Bare; Lots(Int, Tree, Color, String) }
`;
/** Every type's values as text, made by matching them, and its `==`. */
const PRELUDE = `${DECLARED}${TYPES.map((type) => {
    const shown = (t, x) => `\\(show_${named(t)}(${x}))`;
    const body = ENUMS[type]
      ? `match x { ${Object.entries(ENUMS[type]).map(([name, fields]) => (fields.length
        ? `${name}(${fields.map((_, i) => `x${i}`).join(', ')}) => "${name}(${fields.map((t, i) => shown(t, `x${i}`)).join(', ')})"` : `${name} => "${name}"`)).join('; ')} }`
      : PAIRS[type] ? `let (a, b) = x; "(${shown(PAIRS[type][0], 'a')}, ${shown(PAIRS[type][1], 'b')})"`
        : type === 'String' ? 'x' : type === 'Byte' ? '"\\(x.to_int())"' : '"\\(x)"';
    return `fn show_${named(type)}(x: ${type}) -> String { ${body} }\nfn same_${named(type)}(a: ${type}, b: ${type}) -> Bool { a == b }`;
  }).join('\n')}
`;

/** As much of it as a function needs to be compiled. */
const OUTLINE = `${DECLARED}${TYPES.map((type) => `fn show_${named(type)}(x: ${type}) -> String { "" }`).join('\n')}\n`;

export function matches(seed, count) {
  const random = (n) => { // mulberry32
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  const pick = (choices) => choices[random(choices.length)];

  /** A value: { name, args } of an enum, { pair }, or { lit }. */
  const value = (type, depth = 0) => {
    if (PLAIN[type]) return { lit: pick(PLAIN[type]) };
    if (PAIRS[type]) return { pair: PAIRS[type].map((t) => value(t, depth + 1)) };
    let names = Object.keys(ENUMS[type]);
    if (depth > 2) names = names.filter((name) => !ENUMS[type][name].includes('Tree'));
    const name = pick(names);
    return { type, name, args: ENUMS[type][name].map((t) => value(t, depth + 1)) };
  };
  /** A pattern is a value that can also be { wild } or { bind }. */
  const pattern = (type, names, depth = 0) => {
    const how = random(depth ? 5 : 9);
    if (how === 0) return { wild: true };
    if (how === 1 || depth > 3) { names.push(type); return { bind: `b${names.length - 1}`, type }; }
    if (PLAIN[type]) return { lit: pick(PLAIN[type]) };
    if (PAIRS[type]) return { pair: PAIRS[type].map((t) => pattern(t, names, depth + 1)) };
    const name = pick(Object.keys(ENUMS[type]));
    return { type, name, args: ENUMS[type][name].map((t) => pattern(t, names, depth + 1)) };
  };
  const text = (x, inValue) => {
    if (x.wild) return '_';
    if (x.bind) return x.bind;
    if (x.lit) return x.lit;
    if (x.pair) return `(${x.pair.map((y) => text(y, inValue)).join(', ')})`;
    const of = /^\w+$/.test(x.type) && (inValue || random(2)) ? `${x.type}.` : '';
    return `${of}${x.name}${x.args.length ? `(${x.args.map((y) => text(y, inValue)).join(', ')})` : ''}`;
  };
  const shown = (x) => (x.lit ? x.lit.replaceAll('"', '') : x.pair ? `(${x.pair.map(shown).join(', ')})` : `${x.name}${x.args.length ? `(${x.args.map(shown).join(', ')})` : ''}`);
  /** The values that `p` binds in `x`, or null if it doesn't match. */
  const taken = (p, x) => {
    if (p.wild) return [];
    if (p.bind) return [x];
    if (p.lit) return p.lit === x.lit ? [] : null;
    if (p.name !== x.name) return null;
    const all = (p.pair ?? p.args).map((q, i) => taken(q, (x.pair ?? x.args)[i]));
    return all.includes(null) ? null : all.flat();
  };

  const functions = [], calls = [], expected = [];
  const compiles = (made) => {
    try { compile(`${OUTLINE}${made}\ntask main() -> Unit { }`); return true; } catch (e) { if (e instanceof UvstackError) return false; throw e; }
  };
  while (functions.length < count) {
    const type = pick(TYPES), id = functions.length;
    // The value itself, a name for it that can change, or for a pair its two halves.
    const how = random(3), halves = PAIRS[type];
    const given = halves && how === 0 ? `a: ${halves[0]}, b: ${halves[1]}` : `x: ${type}`;
    const head = halves && how === 0 ? 'match (a, b) {' : how === 1 ? 'let mut y = x; match y {' : 'match x {';
    const written = (arms) => {
      const lines = arms.map(({ p, names, plain }, i) => `${plain} => "${i}${names.map((t, k) => ` \\(show_${named(t)}(b${k}))`).join('')}"`);
      return (last) => `fn m${id}(${given}) -> String { ${head} ${[...lines, ...last].join('; ')} } }`;
    };
    let arms = [], source = null;
    for (let tries = 2 + random(9); tries > 0; tries--) {
      const names = [], p = pattern(type, names);
      const more = [...arms, { p, names, plain: text(p, false) }];
      const made = written(more);
      const good = [made([]), made(['_ => "none"'])].find(compiles);
      if (good) { arms = more; source = good; }
    }
    if (!source) continue;
    functions.push(source);
    for (let i = 0; i < 8; i++) {
      const x = value(type), y = random(2) ? x : value(type);
      const arm = arms.findIndex(({ p }) => taken(p, x));
      const at = arm < 0 ? 'none' : [arm, ...taken(arms[arm].p, x).map(shown)].join(' ');
      calls.push(`print(m${id}(${halves && how === 0 ? x.pair.map((v) => text(v, true)).join(', ') : text(x, true)}))`,
        `print("\\(same_${named(type)}(${text(x, true)}, ${text(y, true)}))")`);
      expected.push(at, `${shown(x) === shown(y)}`);
      if (x.name && !x.args.length && y.name) {
        calls.push(`{ let y: ${type} = ${text(y, true)}; print("\\(y == ${text(x, true)}) \\(y != ${text(x, true)})") }`);
        expected.push(`${x.name === y.name} ${x.name !== y.name}`);
      }
    }
  }
  return { source: `${PRELUDE}${functions.join('\n')}\ntask main() -> Unit {\n${calls.join('\n')}\n}\n`, expected };
}
