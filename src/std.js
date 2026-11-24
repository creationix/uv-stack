// Reserved standard declarations: nominal types, event kinds and the import
// catalog (signatures only). Implementations live in corelib.js and host.js.
import * as T from './types.js';
import { DECODE_ERRORS } from './wire.js';

export const STD_TYPES = new Map(); // stable key -> Ty

const PRIM_NAMES = Object.fromEntries(T.PRIMS.map((p) => [p.k, p]));
const sigCache = new Map();

/** Parse a signature such as `Option<(Bytes,Bytes)>`, `List<$T>` or `uv.Timer`. */
export function parseSig(s, lookup = (k) => STD_TYPES.get(k)) {
  const toks = s.match(/[$\w.]+|[<>(),]/g);
  let i = 0;
  const list = (close) => {
    const out = [ty()];
    while (toks[i] === ',') { i++; out.push(ty()); }
    if (toks[i++] !== close) throw new Error(`bad type signature ${s}`);
    return out;
  };
  const ty = () => {
    const t = toks[i++];
    if (t === '(') return T.Tuple(list(')'));
    if (t[0] === '$') return T.Var(t.slice(1));
    const args = toks[i] === '<' ? (i++, list('>')) : [];
    if (PRIM_NAMES[t]) return PRIM_NAMES[t];
    if (T.GENERICS[t]) return T.GENERICS[t](...args);
    const n = lookup(t);
    if (!n) throw new Error(`unknown type ${t} in ${s}`);
    return n;
  };
  return ty();
}
const S = (s) => {
  let t = sigCache.get(s);
  if (!t) sigCache.set(s, (t = parseSig(s)));
  return t;
};
const def = (ty) => { STD_TYPES.set(ty.key, ty); return ty; };

// ------------------------------------------------------------ value types

def(T.enumT('core.DecodeError', false, DECODE_ERRORS.map((n) => [n, []])));
def(T.record('core.Error', false, [['code', T.Str], ['message', T.Str], ['native', T.Option(T.Int)]]));
def(T.enumT('uv.IpFamily', false, [['V4', []], ['V6', []]]));
def(T.record('uv.Endpoint', false, [['family', S('uv.IpFamily')], ['address', T.Bytes], ['port', T.Int], ['scope_id', T.Int]]));
def(T.record('uv.Datagram', false, [['from', S('uv.Endpoint')], ['bytes', T.Bytes], ['truncated', T.Bool]]));
def(T.enumT('uv.ExitStatus', false, [['Exited', [T.Int]], ['Signaled', [T.Str]]]));
def(T.enumT('uv.OpenMode', false, [['Read', []], ['CreateTruncate', []], ['CreateAppend', []]]));

export const HANDLES = ['ReadStream', 'WriteStream', 'TcpStream', 'File', 'Timer', 'Child', 'TcpListener', 'UdpSocket'];
for (const h of HANDLES) def(T.opaque('uv.' + h));

// ----------------------------------------------------------------- events

export const EVENTS = []; // { key, owner: Ty, payload: Ty, name }
const titled = (k) => k[0] + k.slice(1).toLowerCase();
const events = (owner, family, kinds) => {
  for (const [kind, payload] of kinds) {
    EVENTS.push({ key: `${family}.${kind}`, owner, payload: S(payload), name: titled(kind) });
  }
};
/** A request event set: defines the enum uv.<Name> and the events of Source<uv.Name>. */
const eventSet = (name, family, kinds) => {
  const e = def(T.enumT('uv.' + name, false, kinds.map(([k, p]) => [titled(k), p === 'Unit' ? [] : [S(p)]])));
  events(T.Source(e), family, kinds);
};
const E = 'core.Error';
events(S('uv.Timer'), 'TIMER', [['TICK', 'Unit']]);
events(S('uv.TcpListener'), 'LISTENER', [['READY', 'Int'], ['CONNECTION', 'uv.TcpStream'], ['ERROR', E]]);
events(S('uv.UdpSocket'), 'UDP', [['DATAGRAM', 'uv.Datagram'], ['OVERFLOW', 'Int'], ['ERROR', E]]);
events(S('uv.Child'), 'PROCESS', [['EXIT', 'uv.ExitStatus'], ['ERROR', E]]);
eventSet('ConnectEvent', 'CONNECT', [['DONE', 'uv.TcpStream'], ['ERROR', E]]);
eventSet('ReadEvent', 'STREAM', [['DATA', 'Bytes'], ['EOF', 'Unit'], ['ERROR', E]]);
eventSet('WriteEvent', 'WRITE', [['DONE', 'Unit'], ['ERROR', E]]);
eventSet('ShutdownEvent', 'SHUTDOWN', [['DONE', 'Unit'], ['ERROR', E]]);
eventSet('SendEvent', 'SEND', [['DONE', 'Unit'], ['ERROR', E]]);
eventSet('OpenEvent', 'FS', [['OPENED', 'uv.File'], ['ERROR', E]]);
eventSet('FileReadEvent', 'FS', [['DATA', 'Bytes'], ['EOF', 'Unit'], ['ERROR', E]]);
eventSet('FileWriteEvent', 'FS', [['WRITTEN', 'Int'], ['ERROR', E]]);
eventSet('FileCloseEvent', 'FS', [['CLOSED', 'Unit'], ['ERROR', E]]);
eventSet('InputEvent', 'INPUT', [['FINISHED', 'Unit'], ['ERROR', E]]);
eventSet('ReleaseEvent', 'RELEASE', [['DONE', 'Unit'], ['ERROR', E]]);

/** Event kinds a value of type `owner` can produce: [{ key, payload, name }]. */
export function eventsFor(owner) {
  if (owner.k === 'Task') {
    return [{ key: 'TASK.DONE', payload: owner.a, name: 'Done' }, { key: 'TASK.ERROR', payload: S(E), name: 'Error' }];
  }
  return EVENTS.filter((e) => e.owner.sig === owner.sig);
}

/** Unqualified source-language names of the standard nominal types. */
export const SOURCE_NAMES = new Map([...STD_TYPES].map(([key, ty]) => [key.slice(key.indexOf('.') + 1), ty]));

// ---------------------------------------------------------------- imports

export const CATALOG = []; // { kind, key, params: [pattern] | (arity) => [pattern], result, pure }
const imp = (kind, key, params, result, pure) => {
  CATALOG.push({ kind, key, params: typeof params === 'function' ? params : params.map(S), result: S(result), pure });
};
const core = (name, params, result, pure = true) => imp(0, 'core.' + name, params, result, pure);
const uv = (key, params, result) => imp(1, key, params, result, false);

core('print', ['String'], 'Unit', false);
core('log', [E], 'Unit', false);
core('args', [], 'List<String>', false);
core('string.bytes', ['String'], 'Bytes');
core('string.is_empty', ['String'], 'Bool');
core('string.concat', ['String', 'String'], 'String');
core('string.from_utf8', ['Bytes'], 'Option<String>');
core('bytes.len', ['Bytes'], 'Int');
core('bytes.is_empty', ['Bytes'], 'Bool');
core('bytes.contains', ['Bytes', 'Byte'], 'Bool');
core('bytes.to_list', ['Bytes'], 'List<Byte>');
core('bytes.split_once_byte', ['Bytes', 'Byte'], 'Option<(Bytes,Bytes)>');
core('bytes.concat', ['List<Bytes>'], 'Bytes');
core('byte.is_ascii_alnum', ['Byte'], 'Bool');
core('byte.to_int', ['Byte'], 'Int');
core('byte.lt', ['Byte', 'Byte'], 'Bool');
core('byte.to_string', ['Byte'], 'String');
core('int.to_string', ['Int'], 'String');
core('bool.to_string', ['Bool'], 'String');
core('list.len', ['List<$T>'], 'Int');
core('list.get', ['List<$T>', 'Int'], 'Option<$T>');
core('list.new', (n) => Array(n).fill(T.Var('T')), 'List<$T>');
core('map.new', [], 'Map<$K,$V>', false);
core('map.get', ['Map<$K,$V>', '$K'], 'Option<$V>', false);
core('map.set', ['Map<$K,$V>', '$K', '$V'], 'Unit', false);
core('map.remove', ['Map<$K,$V>', '$K'], 'Unit', false);
core('set.new', [], 'Set<$T>', false);
core('set.insert', ['Set<$T>', '$T'], 'Unit', false);
core('set.remove', ['Set<$T>', '$T'], 'Unit', false);
core('set.is_empty', ['Set<$T>'], 'Bool', false);
core('set.values', ['Set<$T>'], 'List<$T>', false);
core('equal', ['$T', '$T'], 'Bool');

for (const h of HANDLES) {
  uv('handle.close', ['uv.' + h], 'Unit');
  uv('handle.released', ['uv.' + h], 'Source<uv.ReleaseEvent>');
}
uv('source.dispose', ['Source<$E>'], 'Unit');
uv('timer.start', ['Int', 'Int'], 'uv.Timer');
uv('timer.set_repeat', ['uv.Timer', 'Int'], 'Unit');
uv('timer.again', ['uv.Timer'], 'Unit');
uv('endpoint.parse', ['String', 'Int'], 'uv.Endpoint');
uv('endpoint.equal', ['uv.Endpoint', 'uv.Endpoint'], 'Bool');
uv('tcp.listen', ['String', 'Int', 'Int'], 'uv.TcpListener');
uv('tcp.connect', ['uv.Endpoint'], 'Source<uv.ConnectEvent>');
for (const s of ['uv.TcpStream', 'uv.ReadStream']) uv('stream.read', [s], 'Source<uv.ReadEvent>');
for (const s of ['uv.TcpStream', 'uv.WriteStream']) {
  uv('stream.write', [s, 'Bytes'], 'Source<uv.WriteEvent>');
  uv('stream.shutdown', [s], 'Source<uv.ShutdownEvent>');
}
uv('udp.bind', ['uv.Endpoint'], 'uv.UdpSocket');
uv('udp.local', ['uv.UdpSocket'], 'uv.Endpoint');
uv('udp.send', ['uv.UdpSocket', 'uv.Endpoint', 'Bytes'], 'Source<uv.SendEvent>');
uv('fs.open', ['String', 'uv.OpenMode'], 'Source<uv.OpenEvent>');
uv('fs.stdout', [], 'uv.File');
uv('fs.read', ['uv.File', 'Int'], 'Source<uv.FileReadEvent>');
uv('fs.write_all', ['uv.File', 'Bytes'], 'Source<uv.FileWriteEvent>');
uv('fs.close', ['uv.File'], 'Source<uv.FileCloseEvent>');
uv('process.spawn', ['String', 'List<String>'], 'uv.Child');
uv('process.kill', ['uv.Child', 'String'], 'Unit');
uv('process.stdout', ['uv.Child'], 'uv.ReadStream');
uv('process.stderr', ['uv.Child'], 'uv.ReadStream');
uv('process.end_input', ['uv.Child', 'Bytes'], 'Source<uv.InputEvent>');

export const paramsOf = (entry, arity) => (typeof entry.params === 'function' ? entry.params(arity) : entry.params);

/** Purity byte an import instantiation must declare. */
export function purityOf(entry, binds) {
  return entry.kind === 0 && entry.pure && !Object.values(binds).some(T.hasRef) ? 1 : 0;
}

/** Resolve (kind, key, concrete signature) against a catalog; returns { entry, binds } or null. */
export function resolveImport(catalog, kind, key, params, result) {
  for (const entry of catalog) {
    if (entry.kind !== kind || entry.key !== key) continue;
    const pats = paramsOf(entry, params.length);
    if (pats.length !== params.length) continue;
    const binds = {};
    if (pats.every((p, i) => T.unify(p, params[i], binds)) && T.unify(entry.result, result, binds)) return { entry, binds };
  }
  return null;
}
