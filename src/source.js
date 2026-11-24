import { Trap } from './values.js';

/** An identity with per-kind FIFO queues of published events. */
export class Source {
  constructor(rt, kinds = [], oneShot = false) {
    this.rt = rt;
    this.oneShot = oneShot;
    this.disposed = false;
    this.kinds = new Map(kinds.map((k) => [k, { q: [], waiter: null, spent: false }]));
  }
  /** opts: { release(payload) when discarded unconsumed, consumed() when delivered } */
  publish(key, payload, opts) {
    if (this.disposed) { opts?.release?.(payload); return; }
    const kind = this.kinds.get(key);
    kind.q.push({ seq: this.rt.seq++, payload, ...opts });
    if (this.oneShot) this.spend();
    else if (kind.waiter) this.rt.reevaluate(kind.waiter);
  }
  /** Mark kinds (default: all) as unable to publish again, then re-check waiters on every kind. */
  spend(...keys) {
    for (const [key, kind] of this.kinds) if (keys.length === 0 || keys.includes(key)) kind.spent = true;
    for (const kind of this.kinds.values()) if (kind.waiter) this.rt.reevaluate(kind.waiter);
  }
  dispose() {
    if (this.disposed) return;
    this.disposed = true;
    for (const kind of this.kinds.values()) {
      for (const ev of kind.q) ev.release?.(ev.payload);
      kind.q = [];
      kind.spent = true;
      if (kind.waiter) this.rt.trapWaiter(kind.waiter, new Trap('ClosedSource', 'a source in this wait was disposed'));
    }
  }
}
