// Stack VM, event sources and the task scheduler.
import { decodeModule } from './module.js';
import { verify, ERROR } from './verify.js';
import { Trap, NONE, some, equal, errorValue, INT_MIN, INT_MAX } from './values.js';
import { encode, decode } from './wire.js';
import { encodeJson, decodeJson } from './json.js';
import { coreImpls } from './corelib.js';
import { uvImpls } from './host.js';
import { Source } from './source.js';

export { Source };

const QUANTUM = 10_000;        // guest instructions per dispatch
const TURN_DISPATCHES = 256;   // task dispatches per loop turn
const VALIDATION_FUEL = 5_000_000;
const CALL_DEPTH = 10_000;

export class RunError extends Error {
  constructor(code, message, diagnostics = []) { super(`${code}: ${message}`); this.code = code; this.diagnostics = diagnostics; }
}

class TaskState extends Source {
  constructor(rt, id) {
    super(rt, ['TASK.DONE', 'TASK.ERROR'], true);
    this.id = id;
    this.frames = [];
    this.state = 'ready'; // ready | parked | done
    this.wait = null;
    this.pendingTrap = null;
    this.cancelRequested = false;
    this.failure = null;  // { trap, seq, observed }
  }
}

const newFrame = (fn, args) => ({ fn, pc: 0, locals: args, stack: [], defers: [] });

export class Runtime {
  /**
   * options: args, out(line), errOut(line), catalog (extra import signatures),
   * imports ({ key: (rt, info) => fn } providers for extension operations).
   */
  constructor(module, options = {}) {
    const mod = module instanceof Uint8Array ? decodeModule(module) : module;
    const linked = verify(mod, options.catalog ? { catalog: options.catalog } : undefined);
    this.tys = linked.tys;
    this.fns = linked.functions;
    this.events = linked.events.map((e) => e.key);
    this.entry = linked.entry;
    this.args = options.args ?? [];
    this.out = options.out ?? ((s) => process.stdout.write(s + '\n'));
    this.errOut = options.errOut ?? ((s) => process.stderr.write(s + '\n'));
    this.seq = 0;
    this.ready = [];
    this.tasks = new Set();
    this.handles = new Set();
    this.producers = 0;
    this.diagnostics = [];
    this.scheduled = false;
    this.finishing = false;
    this.failure = null;
    this.nextTask = 0;
    const impls = { ...coreImpls, ...uvImpls, ...options.imports };
    this.imports = linked.imports.map((m) => {
      const make = impls[m.key];
      if (!make) throw new RunError('Unlinked', `no provider for import ${m.key}`);
      return { fn: make(this, m), arity: m.params.length };
    });
    this.validate = (ty, s) => this.callSync(ty.validator, [s], VALIDATION_FUEL);
  }

  /** Run the entry task to completion; resolves when the run finishes cleanly. */
  run() {
    return new Promise((resolve, reject) => {
      this.done = { resolve, reject };
      // Safety net: if Node's loop drains while tasks are still parked, report a stall instead of hanging.
      this.onDrain = () => {
        if (this.finishing || this.tasks.size === 0) return;
        this.failure ??= new RunError('StalledRuntime', 'the event loop drained while tasks were still parked');
        for (const t of [...this.tasks]) this.cancel(t);
      };
      process.on('beforeExit', this.onDrain);
      this.root = this.spawn(this.entry, []);
    });
  }

  // ------------------------------------------------------------ scheduling

  spawn(fi, args) {
    const task = new TaskState(this, this.nextTask++);
    task.frames.push(newFrame(this.fns[fi], args));
    this.tasks.add(task);
    this.makeReady(task);
    return task;
  }
  makeReady(task) {
    task.state = 'ready';
    this.ready.push(task);
    this.schedule();
  }
  schedule() {
    if (this.scheduled || this.finishing) return;
    this.scheduled = true;
    setImmediate(() => this.turn());
  }
  /** An active host operation or external producer that may still publish. */
  hold() { this.producers++; }
  release() { if (--this.producers === 0) this.schedule(); }

  turn() {
    this.scheduled = false;
    let budget = TURN_DISPATCHES;
    while (this.ready.length && budget-- > 0) this.dispatch(this.ready.shift());
    if (this.ready.length) return this.schedule();
    if (this.tasks.size === 0) return this.finish();
    if (this.producers === 0) {
      // Every live task is parked and nothing can publish another event.
      this.failure ??= new RunError('StalledRuntime', `${this.tasks.size} task(s) are parked and no event source can wake them`);
      for (const t of [...this.tasks]) this.cancel(t);
    }
  }

  dispatch(task) {
    if (task.state === 'done') return;
    try {
      if (task.pendingTrap) { const t = task.pendingTrap; task.pendingTrap = null; throw t; }
      if (task.cancelRequested) throw new Trap('Cancelled', 'task was cancelled');
      const status = this.exec(task, QUANTUM);
      if (status === 'done') this.finishTask(task, null, task.result);
      else if (status !== 'park') this.makeReady(task);
    } catch (e) {
      const trap = e instanceof Trap ? e : new Trap('InternalError', e?.stack ?? String(e));
      this.unwind(task, trap);
      this.finishTask(task, trap);
    }
  }

  /** Run deferred calls of every remaining frame; their failures are secondary. */
  unwind(ctx) {
    while (ctx.frames.length) this.runDefers(ctx.frames.pop(), true);
  }
  runDefers(frame, failing) {
    let first = null;
    while (frame.defers.length) {
      try { frame.defers.pop()(); } catch (e) {
        const trap = e instanceof Trap ? e : new Trap('InternalError', e?.stack ?? String(e));
        if (!first && !failing) first = trap;
        else this.diagnostics.push(`secondary failure in deferred call: ${trap.code}: ${trap.message}`);
      }
    }
    return first;
  }

  finishTask(task, trap, value) {
    task.state = 'done';
    this.tasks.delete(task);
    if (trap) {
      const failure = { trap, seq: this.seq, observed: false, cancelled: trap.code === 'Cancelled' && task.cancelRequested };
      task.failure = failure;
      task.publish('TASK.ERROR', errorValue(trap.code, trap.message), { consumed: () => { failure.observed = true; } });
      if (task === this.root) {
        if (!this.stopped) this.failure ??= new RunError(trap.code, trap.message);
        for (const t of [...this.tasks]) this.cancel(t);
      } else if (!failure.cancelled) (this.failed ??= []).push(failure);
    } else task.publish('TASK.DONE', value);
    this.schedule();
  }

  /** Embedder request: cancel every task and let the run finish cleanly. */
  stop() {
    this.stopped = true;
    for (const t of [...this.tasks]) this.cancel(t);
  }

  cancel(task) {
    if (task.state === 'done' || task.cancelRequested) return;
    task.cancelRequested = true;
    if (task.state === 'parked') { this.detach(task.wait); this.makeReady(task); }
  }

  finish() {
    if (this.finishing) return;
    this.finishing = true;
    if (!this.failure) {
      const f = (this.failed ?? []).filter((x) => !x.observed).sort((a, b) => a.seq - b.seq)[0];
      if (f) this.failure = new RunError(f.trap.code, `unobserved task failure: ${f.trap.message}`);
    }
    for (const h of [...this.handles]) h.close();
    this.settle();
  }
  /** Called as native handles finish releasing during shutdown. */
  settle() {
    if (!this.finishing || this.handles.size > 0 || !this.done) return;
    const { resolve, reject } = this.done;
    this.done = null;
    process.off('beforeExit', this.onDrain);
    if (this.failure) { this.failure.diagnostics = this.diagnostics; reject(this.failure); } else resolve();
  }

  // ----------------------------------------------------------------- waits

  static pick(arms) {
    let best = null;
    for (const arm of arms) {
      const head = arm.kind.q[0];
      if (head && (!best || head.seq < best.ev.seq)) best = { arm, ev: head };
    }
    return best;
  }
  detach(wait) {
    for (const arm of wait.arms) if (arm.kind.waiter === wait) arm.kind.waiter = null;
    wait.task.wait = null;
  }
  consume(task, { arm, ev }) {
    arm.kind.q.shift();
    ev.consumed?.();
    const frame = task.frames[task.frames.length - 1];
    frame.stack.push(ev.payload);
    frame.pc = arm.target;
  }
  reevaluate(wait) {
    if (wait.task.wait !== wait) return;
    const best = Runtime.pick(wait.arms);
    if (best) {
      this.detach(wait);
      this.consume(wait.task, best);
      this.makeReady(wait.task);
    } else if (wait.arms.every((a) => a.kind.spent)) {
      this.trapWaiter(wait, new Trap('ExhaustedSource', 'every arm of this wait is permanently spent'));
    }
  }
  trapWaiter(wait, trap) {
    if (wait.task.wait !== wait) return;
    this.detach(wait);
    wait.task.pendingTrap = trap;
    this.makeReady(wait.task);
  }

  // ----------------------------------------------------------- interpreter

  /** Run a non-suspending function to completion (deferred calls, validators). */
  callSync(fi, args, fuel = Infinity) {
    const ctx = { frames: [newFrame(this.fns[fi], args)], fuel };
    try {
      this.exec(ctx, fuel);
      if (ctx.frames.length) throw new Trap('ValidationBudget', 'validation work limit exhausted');
      return ctx.result;
    } catch (e) {
      this.unwind(ctx, e);
      throw e;
    }
  }

  exec(ctx, quantum) {
    const frames = ctx.frames, tys = this.tys;
    let frame = frames[frames.length - 1];
    let code = frame.fn.code, stack = frame.stack;
    const int = (v) => {
      if (v < INT_MIN || v > INT_MAX) throw new Trap('Overflow', 'integer overflow');
      return v;
    };
    const takeArgs = (n) => (n === 0 ? [] : stack.splice(stack.length - n, n));

    for (let steps = 0; steps < quantum; steps++) {
      const ins = code[frame.pc++];
      switch (ins[0]) {
        case 'UNIT': stack.push(null); break;
        case 'BOOL': stack.push(ins[1] === 1); break;
        case 'BYTE': case 'INT': case 'STRING': case 'BYTES': stack.push(ins[1]); break;
        case 'GET': stack.push(frame.locals[ins[1]]); break;
        case 'SET': frame.locals[ins[1]] = stack.pop(); break;
        case 'DROP': stack.pop(); break;
        case 'DUP': stack.push(stack[stack.length - 1]); break;
        case 'SWAP': { const b = stack.pop(), a = stack.pop(); stack.push(b, a); break; }
        case 'IADD': { const b = stack.pop(); stack.push(int(stack.pop() + b)); break; }
        case 'ISUB': { const b = stack.pop(); stack.push(int(stack.pop() - b)); break; }
        case 'IMUL': { const b = stack.pop(); stack.push(int(stack.pop() * b)); break; }
        case 'IDIV': case 'IREM': {
          const b = stack.pop(), a = stack.pop();
          if (b === 0n) throw new Trap('DivideByZero', 'division by zero');
          stack.push(ins[0] === 'IDIV' ? int(a / b) : a % b);
          break;
        }
        case 'ILT': { const b = stack.pop(); stack.push(stack.pop() < b); break; }
        case 'EQ': { const b = stack.pop(); stack.push(equal(tys[ins[1]], stack.pop(), b)); break; }
        case 'NOT': stack.push(!stack.pop()); break;
        case 'JMP': frame.pc = ins[1]; break;
        case 'JTRUE': if (stack.pop()) frame.pc = ins[1]; break;
        case 'JFALSE': if (!stack.pop()) frame.pc = ins[1]; break;
        case 'RECORD': {
          const t = tys[ins[1]];
          stack.push(takeArgs(t.k === 'record' ? t.fields.length : t.items.length));
          break;
        }
        case 'FIELD': stack.push(stack.pop()[ins[2]]); break;
        case 'CASE': stack.push({ tag: ins[2], val: stack.pop() }); break;
        case 'SWITCH': { const v = stack.pop(); stack.push(v.val); frame.pc = ins[2][v.tag]; break; }
        case 'REFINE': { const s = stack.pop(); stack.push(this.validate(tys[ins[1]], s) ? some(s) : NONE); break; }
        case 'BASE': break;
        case 'ENCODE': stack.push(encode(tys[ins[1]], stack.pop())); break;
        case 'ENCODE_JSON': stack.push(encodeJson(tys[ins[1]], stack.pop())); break;
        case 'DECODE': stack.push(decode(tys[ins[1]], stack.pop(), this.validate)); break;
        case 'DECODE_JSON': stack.push(decodeJson(tys[ins[1]], stack.pop(), this.validate)); break;
        case 'CALL': {
          const fn = this.fns[ins[1]];
          if (frames.length >= CALL_DEPTH) throw new Trap('StackOverflow', 'call depth limit exceeded');
          frame = newFrame(fn, takeArgs(fn.params.length));
          frames.push(frame);
          code = fn.code; stack = frame.stack;
          break;
        }
        case 'SPAWN': stack.push(this.spawn(ins[1], takeArgs(this.fns[ins[1]].params.length))); break;
        case 'RET': {
          const value = stack.pop();
          frames.pop();
          const failed = this.runDefers(frame, false);
          if (failed) throw failed;
          if (frames.length === 0) { ctx.result = value; return 'done'; }
          frame = frames[frames.length - 1];
          code = frame.fn.code; stack = frame.stack;
          stack.push(value);
          break;
        }
        case 'FAIL': throw new Trap('Fail', stack.pop());
        case 'DEFER': {
          if (ins[1] === 0) {
            const args = takeArgs(this.fns[ins[2]].params.length);
            frame.defers.push(() => this.callSync(ins[2], args));
          } else {
            const m = this.imports[ins[2]], args = takeArgs(m.arity);
            frame.defers.push(() => m.fn(...args));
          }
          break;
        }
        case 'CANCEL': this.cancel(stack.pop()); stack.push(null); break;
        case 'UV': case 'NATIVE': {
          const m = this.imports[ins[1]];
          stack.push(m.fn(...takeArgs(m.arity)));
          break;
        }
        case 'WAIT_EVENT': {
          const sources = takeArgs(ins[1]);
          const arms = [], seen = new Set();
          for (const [slot, ev, target] of ins[2]) {
            const src = sources[slot], key = this.events[ev];
            if (src.disposed) throw new Trap('ClosedSource', `wait on a disposed source (${key})`);
            const kind = src.kinds.get(key);
            if (!kind) throw new Trap('UnsupportedKind', `source does not produce ${key}`);
            if (seen.has(kind)) throw new Trap('DuplicateArm', `two arms name the same source and kind (${key})`);
            if (kind.waiter) throw new Trap('WaitConflict', `another task already waits for ${key} on this source`);
            seen.add(kind);
            arms.push({ kind, target });
          }
          const best = Runtime.pick(arms);
          if (best) { this.consume(ctx, best); return 'ready'; }
          if (arms.every((a) => a.kind.spent)) throw new Trap('ExhaustedSource', 'every arm of this wait is permanently spent');
          const wait = { task: ctx, arms };
          for (const a of arms) if (!a.kind.spent) a.kind.waiter = wait;
          ctx.wait = wait;
          ctx.state = 'parked';
          return 'park';
        }
        default: throw new Trap('InternalError', `unknown instruction ${ins[0]}`);
      }
    }
    return 'yield';
  }
}

/** Convenience: verify, link and run a module (bytes or decoded). */
export function run(module, options) {
  return new Runtime(module, options).run();
}

export { ERROR };
