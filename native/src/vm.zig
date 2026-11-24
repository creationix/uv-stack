//! Stack VM: event sources, source-specific waits, tasks, the scheduler and
//! the garbage collector.
const std = @import("std");
const uv = @import("uv");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const cat = @import("catalog.zig");
const verify = @import("verify.zig");
const value = @import("value.zig");
const wire = @import("wire.zig");
const json = @import("json.zig");
const corelib = @import("corelib.zig");
const host = @import("host.zig");

const Ty = types.Ty;
const Value = value.Value;
const Obj = value.Obj;
pub const EventKind = cat.EventKind;

pub const Trap = error{Trap};

const quantum = 10_000; // guest instructions per dispatch
const turn_dispatches = 256; // task dispatches per loop iteration
const validation_fuel = 5_000_000; // instructions per refinement validation
const call_depth = 10_000;
const gc_step = 4 << 20;

pub const TrapInfo = struct { code: []const u8, message: []const u8 };

// ------------------------------------------------------------------ sources

/// What to do with an event's payload when it is consumed or discarded.
pub const Hook = enum { none, close_payload, udp_bytes, observe_failure };

pub const Event = struct {
    seq: u64,
    payload: Value,
    hook: Hook = .none,
    ctx: ?*anyopaque = null,
    n: usize = 0,
};

/// FIFO queue of one event kind on one source.
pub const KindQ = struct {
    kind: EventKind,
    q: util.Fifo(Event) = .{},
    waiter: ?*Wait = null,
    /// No further event of this kind can be published.
    spent: bool = false,
};

pub const Role = enum { plain, task, handle };

/// An identity with per-kind event queues. Tasks and handles embed one.
pub const Source = struct {
    obj: Obj = .{ .kind = .source },
    role: Role = .plain,
    one_shot: bool = false,
    disposed: bool = false,
    kinds: []KindQ = &.{},

    pub fn find(s: *Source, kind: EventKind) ?*KindQ {
        for (s.kinds) |*k| if (k.kind == kind) return k;
        return null;
    }
    pub fn of(v: Value) *Source {
        return @fieldParentPtr("obj", v.obj);
    }
    pub fn val(s: *Source) Value {
        return .{ .obj = &s.obj };
    }
    pub fn setKinds(s: *Source, kinds: []const EventKind) void {
        s.kinds = util.alloc(KindQ, kinds.len);
        for (s.kinds, kinds) |*k, kind| k.* = .{ .kind = kind };
    }
};

pub const Arm = struct { src: *Source, q: *KindQ, target: u32 };
pub const Wait = struct { task: *Task, arms: []Arm };

// -------------------------------------------------------------------- tasks

pub const Defer = struct { kind: u32, index: u32, args: []Value };

pub const Frame = struct {
    func: *const verify.Function,
    pc: u32 = 0,
    locals: []Value,
    stack: []Value,
    sp: usize = 0,
    defers: util.Vec(Defer) = .{},

    fn new(func: *const verify.Function, args: []const Value) *Frame {
        const f = util.create(Frame);
        f.* = .{ .func = func, .locals = util.alloc(Value, func.locals.len), .stack = util.alloc(Value, func.max_stack) };
        @memcpy(f.locals[0..args.len], args);
        @memset(f.locals[args.len..], .unit);
        return f;
    }
    fn free(f: *Frame) void {
        for (f.defers.slice()) |d| util.gpa.free(d.args);
        f.defers.deinit();
        util.gpa.free(f.locals);
        util.gpa.free(f.stack);
        util.gpa.destroy(f);
    }
    inline fn push(f: *Frame, v: Value) void {
        f.stack[f.sp] = v;
        f.sp += 1;
    }
    inline fn pop(f: *Frame) Value {
        f.sp -= 1;
        return f.stack[f.sp];
    }
    inline fn top(f: *Frame, n: usize) []Value {
        return f.stack[f.sp - n .. f.sp];
    }
};

const Failure = struct { trap: TrapInfo, seq: u64, observed: bool = false };

pub const Task = struct {
    src: Source,
    frames: util.Vec(*Frame) = .{},
    state: enum { ready, parked, done } = .ready,
    wait: ?*Wait = null,
    pending: ?TrapInfo = null,
    cancel_requested: bool = false,
    result: Value = .unit,
    prev: ?*Task = null,
    next: ?*Task = null,

    pub fn of(v: Value) *Task {
        return @fieldParentPtr("src", Source.of(v));
    }
};

const Ctx = struct { frames: *util.Vec(*Frame), task: ?*Task, result: Value = .unit };
const Status = enum { yield, done, park, ready };

// ------------------------------------------------------------------ runtime

pub const Runtime = struct {
    prog: *const verify.Program,
    loop: *uv.uv_loop_t,
    args: []const []const u8,
    heap: value.Heap = .{},
    consts: [][]Value = &.{},
    idle: uv.uv_idle_t = undefined,
    scheduled: bool = false,
    seq: u64 = 0,
    ready: util.Fifo(*Task) = .{},
    tasks: ?*Task = null,
    task_count: usize = 0,
    handles: ?*host.Handle = null,
    /// Active host operations and external producers that may still publish.
    producers: usize = 0,
    root: ?*Task = null,
    failure: ?TrapInfo = null,
    failed: util.Vec(*Failure) = .{},
    diagnostics: util.Vec([]const u8) = .{},
    stopped: bool = false,
    finishing: bool = false,
    /// The trap being propagated while `error.Trap` unwinds.
    cur: TrapInfo = .{ .code = "", .message = "" },
    gc_threshold: usize = gc_step,
    gc_stress: bool = false,
    scratch: [65536]u8 = undefined,

    pub fn init(rt: *Runtime, prog: *const verify.Program, loop: *uv.uv_loop_t, args: []const []const u8) void {
        rt.* = .{ .prog = prog, .loop = loop, .args = args };
        _ = uv.uv_idle_init(loop, &rt.idle);
        rt.idle.data = rt;
        // String and byte constants are allocated once and stay pinned.
        rt.consts = util.alloc([]Value, prog.functions.len);
        for (prog.functions, rt.consts) |f, *slots| {
            slots.* = util.alloc(Value, f.code.len);
            for (f.code, slots.*) |ins, *slot| {
                slot.* = .unit;
                if (ins.op == .string or ins.op == .bytes) {
                    slot.* = rt.heap.bytes(ins.data);
                    slot.obj.pins = 1;
                }
            }
        }
    }

    /// Start the entry task. The caller then runs the loop.
    pub fn start(rt: *Runtime) void {
        rt.root = rt.spawn(rt.prog.entry, &.{});
    }

    pub fn trap(rt: *Runtime, code: []const u8, comptime f: []const u8, args: anytype) Trap {
        rt.cur = .{ .code = code, .message = util.fmt(f, args) };
        return error.Trap;
    }

    // -------------------------------------------------------- sources

    pub fn newSource(rt: *Runtime, kinds: []const EventKind, one_shot: bool) *Source {
        const s = util.create(Source);
        s.* = .{ .one_shot = one_shot };
        s.setKinds(kinds);
        rt.heap.track(&s.obj, @sizeOf(Source));
        return s;
    }

    pub fn publish(rt: *Runtime, src: *Source, kind: EventKind, payload: Value) void {
        rt.publishHook(src, kind, payload, .none, null, 0);
    }
    pub fn publishHook(rt: *Runtime, src: *Source, kind: EventKind, payload: Value, hook: Hook, ctx: ?*anyopaque, n: usize) void {
        const ev: Event = .{ .seq = rt.seq, .payload = payload, .hook = hook, .ctx = ctx, .n = n };
        if (src.disposed) return rt.discard(ev);
        rt.seq += 1;
        const k = src.find(kind).?;
        k.q.push(ev);
        if (src.one_shot) rt.spend(src, &.{}) else if (k.waiter) |w| rt.reevaluate(w);
    }

    /// Mark kinds (all when the list is empty) as unable to publish again,
    /// then re-check waiters registered on any kind of the source.
    pub fn spend(rt: *Runtime, src: *Source, kinds: []const EventKind) void {
        for (src.kinds) |*k| {
            if (kinds.len == 0 or std.mem.indexOfScalar(EventKind, kinds, k.kind) != null) k.spent = true;
        }
        for (src.kinds) |*k| if (k.waiter) |w| rt.reevaluate(w);
    }

    pub fn dispose(rt: *Runtime, src: *Source) void {
        if (src.disposed) return;
        src.disposed = true;
        for (src.kinds) |*k| {
            while (k.q.shift()) |ev| rt.discard(ev);
            k.spent = true;
            if (k.waiter) |w| rt.trapWaiter(w, .{ .code = "ClosedSource", .message = "a source in this wait was disposed" });
        }
    }

    /// An event that will never be delivered: release what its payload owns.
    fn discard(rt: *Runtime, ev: Event) void {
        _ = rt;
        if (ev.hook == .close_payload) host.Handle.of(ev.payload).close();
    }

    // ------------------------------------------------------ scheduling

    pub fn spawn(rt: *Runtime, fi: u32, args: []const Value) *Task {
        const task = util.create(Task);
        task.* = .{ .src = .{ .role = .task, .one_shot = true } };
        task.src.setKinds(&.{ .task_done, .task_error });
        rt.heap.track(&task.src.obj, @sizeOf(Task));
        task.frames.push(Frame.new(&rt.prog.functions[fi], args));
        task.next = rt.tasks;
        if (rt.tasks) |head| head.prev = task;
        rt.tasks = task;
        rt.task_count += 1;
        rt.makeReady(task);
        return task;
    }

    fn makeReady(rt: *Runtime, task: *Task) void {
        task.state = .ready;
        rt.ready.push(task);
        rt.schedule();
    }

    fn schedule(rt: *Runtime) void {
        if (rt.scheduled or rt.finishing) return;
        rt.scheduled = true;
        _ = uv.uv_idle_start(&rt.idle, onIdle);
    }
    fn onIdle(h: [*c]uv.uv_idle_t) callconv(.c) void {
        const rt: *Runtime = @ptrCast(@alignCast(h.*.data));
        rt.turn();
    }

    pub fn hold(rt: *Runtime) void {
        rt.producers += 1;
    }
    pub fn release(rt: *Runtime) void {
        rt.producers -= 1;
        if (rt.producers == 0) rt.schedule();
    }

    fn turn(rt: *Runtime) void {
        if (rt.heap.recent > rt.gc_threshold or rt.gc_stress) rt.collect();
        var budget: usize = turn_dispatches;
        while (budget > 0) : (budget -= 1) {
            const task = rt.ready.shift() orelse break;
            rt.dispatch(task);
        }
        if (rt.ready.count() > 0) return; // stay scheduled
        rt.scheduled = false;
        _ = uv.uv_idle_stop(&rt.idle);
        if (rt.task_count == 0) return rt.finish();
        if (rt.producers == 0) {
            // Every live task is parked and nothing can publish another event.
            if (rt.failure == null) rt.failure = .{ .code = "StalledRuntime", .message = util.fmt("{d} task(s) are parked and no event source can wake them", .{rt.task_count}) };
            rt.cancelAll();
        }
    }

    fn dispatch(rt: *Runtime, task: *Task) void {
        if (task.state == .done) return;
        const status = rt.resumeTask(task) catch {
            const info = rt.cur;
            rt.unwind(&task.frames);
            rt.finishTask(task, info, .unit);
            return;
        };
        switch (status) {
            .done => rt.finishTask(task, null, task.result),
            .park => {},
            .yield, .ready => rt.makeReady(task),
        }
    }
    fn resumeTask(rt: *Runtime, task: *Task) Trap!Status {
        if (task.pending) |info| {
            task.pending = null;
            rt.cur = info;
            return error.Trap;
        }
        if (task.cancel_requested) return rt.trap("Cancelled", "task was cancelled", .{});
        var ctx: Ctx = .{ .frames = &task.frames, .task = task };
        const status = try rt.exec(&ctx, quantum);
        if (status == .done) task.result = ctx.result;
        return status;
    }

    /// Run the deferred calls of every remaining frame; their failures are secondary.
    fn unwind(rt: *Runtime, frames: *util.Vec(*Frame)) void {
        while (frames.pop()) |frame| {
            _ = rt.runDefers(frame, true);
            frame.free();
        }
    }
    fn runDefers(rt: *Runtime, frame: *Frame, failing: bool) ?TrapInfo {
        var first: ?TrapInfo = null;
        while (frame.defers.pop()) |d| {
            defer util.gpa.free(d.args);
            const outcome = if (d.kind == 0) rt.callSync(d.index, d.args, std.math.maxInt(u64)) else corelib.call(rt, &rt.prog.imports[d.index], d.args);
            if (outcome) |_| {} else |_| {
                if (first == null and !failing) first = rt.cur else rt.diagnostics.push(util.fmt("secondary failure in deferred call: {s}: {s}", .{ rt.cur.code, rt.cur.message }));
            }
        }
        return first;
    }

    fn finishTask(rt: *Runtime, task: *Task, failed: ?TrapInfo, result: Value) void {
        task.state = .done;
        if (task.prev) |p| p.next = task.next else rt.tasks = task.next;
        if (task.next) |n| n.prev = task.prev;
        rt.task_count -= 1;
        if (failed) |info| {
            const cancelled = task.cancel_requested and std.mem.eql(u8, info.code, "Cancelled");
            const failure = util.create(Failure);
            failure.* = .{ .trap = info, .seq = rt.seq };
            const err = rt.heap.errorValue(info.code, info.message, null);
            rt.publishHook(&task.src, .task_error, err, .observe_failure, failure, 0);
            if (task == rt.root) {
                if (!rt.stopped and rt.failure == null) rt.failure = info;
                rt.cancelAll();
            } else if (!cancelled) rt.failed.push(failure);
        } else rt.publish(&task.src, .task_done, result);
        rt.schedule();
    }

    pub fn cancel(rt: *Runtime, task: *Task) void {
        if (task.state == .done or task.cancel_requested) return;
        task.cancel_requested = true;
        if (task.state == .parked) {
            rt.detach(task.wait.?);
            rt.makeReady(task);
        }
    }
    fn cancelAll(rt: *Runtime) void {
        var it = rt.tasks;
        while (it) |task| {
            it = task.next;
            rt.cancel(task);
        }
    }
    /// Embedder request (SIGINT / SIGTERM): cancel every task and finish cleanly.
    pub fn stop(rt: *Runtime) void {
        rt.stopped = true;
        rt.cancelAll();
        rt.schedule();
    }

    fn finish(rt: *Runtime) void {
        if (rt.finishing) return;
        rt.finishing = true;
        if (rt.failure == null) {
            var first: ?*Failure = null;
            for (rt.failed.slice()) |f| if (!f.observed and (first == null or f.seq < first.?.seq)) {
                first = f;
            };
            if (first) |f| rt.failure = .{ .code = f.trap.code, .message = util.fmt("unobserved task failure: {s}", .{f.trap.message}) };
        }
        host.closeAll(rt);
        uv.uv_close(@ptrCast(&rt.idle), null);
    }

    // ---------------------------------------------------------- waits

    const Best = struct { arm: *Arm, seq: u64 };
    fn pick(arms: []Arm) ?*Arm {
        var best: ?Best = null;
        for (arms) |*arm| {
            if (arm.q.q.peek()) |head| {
                if (best == null or head.seq < best.?.seq) best = .{ .arm = arm, .seq = head.seq };
            }
        }
        return if (best) |b| b.arm else null;
    }
    fn allSpent(arms: []const Arm) bool {
        for (arms) |arm| if (!arm.q.spent) return false;
        return true;
    }
    fn detach(rt: *Runtime, wait: *Wait) void {
        _ = rt;
        for (wait.arms) |arm| if (arm.q.waiter == wait) {
            arm.q.waiter = null;
        };
        wait.task.wait = null;
        util.gpa.free(wait.arms);
        util.gpa.destroy(wait);
    }
    /// Deliver the head event of `arm` to the frame that is waiting.
    fn consume(rt: *Runtime, frame: *Frame, arm: *const Arm) void {
        const ev = arm.q.q.shift().?;
        switch (ev.hook) {
            .udp_bytes => host.udpConsumed(ev.ctx.?, ev.n),
            .observe_failure => @as(*Failure, @ptrCast(@alignCast(ev.ctx.?))).observed = true,
            else => {},
        }
        _ = rt;
        frame.push(ev.payload);
        frame.pc = arm.target;
    }
    fn reevaluate(rt: *Runtime, wait: *Wait) void {
        const task = wait.task;
        if (pick(wait.arms)) |arm| {
            const chosen = arm.*;
            rt.detach(wait);
            rt.consume(task.frames.slice()[task.frames.len() - 1], &chosen);
            rt.makeReady(task);
        } else if (allSpent(wait.arms)) {
            rt.trapWaiter(wait, .{ .code = "ExhaustedSource", .message = "every arm of this wait is permanently spent" });
        }
    }
    fn trapWaiter(rt: *Runtime, wait: *Wait, info: TrapInfo) void {
        const task = wait.task;
        rt.detach(wait);
        task.pending = info;
        rt.makeReady(task);
    }

    // ---------------------------------------------------- interpreter

    /// Run a non-suspending function to completion (deferred calls, validators).
    pub fn callSync(rt: *Runtime, fi: u32, args: []const Value, fuel: u64) Trap!Value {
        var frames: util.Vec(*Frame) = .{};
        defer frames.deinit();
        frames.push(Frame.new(&rt.prog.functions[fi], args));
        var ctx: Ctx = .{ .frames = &frames, .task = null };
        const status = rt.exec(&ctx, fuel) catch |e| {
            const info = rt.cur;
            rt.unwind(&frames);
            rt.cur = info;
            return e;
        };
        if (status != .done) {
            rt.unwind(&frames);
            return rt.trap("ValidationBudget", "validation work limit exhausted", .{});
        }
        return ctx.result;
    }

    pub fn validate(rt: *Runtime, ty: *const Ty, s: Value) Trap!bool {
        return (try rt.callSync(ty.validator, &.{s}, validation_fuel)).boolean;
    }

    fn exec(rt: *Runtime, ctx: *Ctx, limit: u64) Trap!Status {
        const prog = rt.prog;
        const tys = prog.tys;
        var frame = ctx.frames.slice()[ctx.frames.len() - 1];
        var steps: u64 = 0;
        while (steps < limit) : (steps += 1) {
            const pc = frame.pc;
            const ins = &frame.func.code[pc];
            frame.pc = pc + 1;
            switch (ins.op) {
                .unit => frame.push(.unit),
                .boolean => frame.push(.{ .boolean = ins.a == 1 }),
                .byte => frame.push(.{ .byte = @intCast(ins.a) }),
                .int => frame.push(.{ .int = ins.int }),
                .string, .bytes => {
                    const fi = (@intFromPtr(frame.func) - @intFromPtr(prog.functions.ptr)) / @sizeOf(verify.Function);
                    frame.push(rt.consts[fi][pc]);
                },
                .get => frame.push(frame.locals[ins.a]),
                .set => frame.locals[ins.a] = frame.pop(),
                .drop => frame.sp -= 1,
                .dup => frame.push(frame.stack[frame.sp - 1]),
                .swap => std.mem.swap(Value, &frame.stack[frame.sp - 1], &frame.stack[frame.sp - 2]),
                .iadd, .isub, .imul => {
                    const b = frame.pop().int;
                    const a = frame.pop().int;
                    const r = switch (ins.op) {
                        .iadd => @addWithOverflow(a, b),
                        .isub => @subWithOverflow(a, b),
                        else => @mulWithOverflow(a, b),
                    };
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    frame.push(.{ .int = r[0] });
                },
                .idiv, .irem => {
                    const b = frame.pop().int;
                    const a = frame.pop().int;
                    if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                    if (b == -1) {
                        if (ins.op == .irem) frame.push(.{ .int = 0 }) else {
                            if (a == std.math.minInt(i64)) return rt.trap("Overflow", "integer overflow", .{});
                            frame.push(.{ .int = -a });
                        }
                    } else frame.push(.{ .int = if (ins.op == .idiv) @divTrunc(a, b) else @rem(a, b) });
                },
                .ilt => {
                    const b = frame.pop().int;
                    frame.push(.{ .boolean = frame.pop().int < b });
                },
                .eq => {
                    const b = frame.pop();
                    frame.push(.{ .boolean = value.equal(tys[ins.a], frame.pop(), b) });
                },
                .not => frame.push(.{ .boolean = !frame.pop().boolean }),
                .jmp => frame.pc = ins.a,
                .jtrue => {
                    if (frame.pop().boolean) frame.pc = ins.a;
                },
                .jfalse => {
                    if (!frame.pop().boolean) frame.pc = ins.a;
                },
                .record => {
                    const n = tys[ins.a].items.len;
                    const v = rt.heap.array(frame.top(n));
                    frame.sp -= n;
                    frame.push(v);
                },
                .field => frame.push(frame.pop().array()[ins.b]),
                .case => frame.push(rt.heap.variant(ins.b, frame.pop())),
                .@"switch" => {
                    const v = frame.pop().variant();
                    frame.push(v.val);
                    frame.pc = ins.targets[v.tag];
                },
                .refine => {
                    const s = frame.stack[frame.sp - 1]; // stays on the stack while the validator runs
                    const ok = try rt.validate(tys[ins.a], s);
                    frame.sp -= 1;
                    frame.push(if (ok) rt.heap.some(s) else rt.heap.none());
                },
                .base => {},
                .encode => frame.push(try wire.encode(rt, tys[ins.a], frame.pop())),
                .encode_json => frame.push(try json.encode(rt, tys[ins.a], frame.pop())),
                .decode => frame.push(try wire.decode(rt, tys[ins.a], frame.pop().blob())),
                .decode_json => frame.push(try json.decode(rt, tys[ins.a], frame.pop().blob())),
                .call => {
                    const callee = &prog.functions[ins.a];
                    if (ctx.frames.len() >= call_depth) return rt.trap("StackOverflow", "call depth limit exceeded", .{});
                    const n = callee.params.len;
                    const next = Frame.new(callee, frame.top(n));
                    frame.sp -= n;
                    ctx.frames.push(next);
                    frame = next;
                },
                .spawn => {
                    const n = prog.functions[ins.a].params.len;
                    const task = rt.spawn(ins.a, frame.top(n));
                    frame.sp -= n;
                    frame.push(task.src.val());
                },
                .ret => {
                    const result = frame.pop();
                    _ = ctx.frames.pop();
                    const failed = rt.runDefers(frame, false);
                    frame.free();
                    if (failed) |info| {
                        rt.cur = info;
                        return error.Trap;
                    }
                    if (ctx.frames.len() == 0) {
                        ctx.result = result;
                        return .done;
                    }
                    frame = ctx.frames.slice()[ctx.frames.len() - 1];
                    frame.push(result);
                },
                .fail => return rt.trap("Fail", "{s}", .{frame.pop().blob()}),
                .@"defer" => {
                    const n = if (ins.a == 0) prog.functions[ins.b].params.len else prog.imports[ins.b].params.len;
                    frame.defers.push(.{ .kind = ins.a, .index = ins.b, .args = util.dupe(Value, frame.top(n)) });
                    frame.sp -= n;
                },
                .cancel => {
                    rt.cancel(Task.of(frame.pop()));
                    frame.push(.unit);
                },
                .uv, .native => {
                    const imp = &prog.imports[ins.a];
                    const n = imp.params.len;
                    const result = try corelib.call(rt, imp, frame.top(n));
                    frame.sp -= n;
                    frame.push(result);
                },
                .wait_event => {
                    const task = ctx.task.?;
                    const sources = frame.top(ins.a);
                    const arms = util.alloc(Arm, ins.arms.len);
                    errdefer util.gpa.free(arms);
                    for (ins.arms, 0..) |spec, i| {
                        const src = Source.of(sources[spec.slot]);
                        const def = prog.events[spec.event];
                        if (src.disposed) return rt.trap("ClosedSource", "wait on a disposed source ({s})", .{def.key});
                        const q = src.find(def.kind) orelse return rt.trap("UnsupportedKind", "source does not produce {s}", .{def.key});
                        for (arms[0..i]) |prev| if (prev.q == q) return rt.trap("DuplicateArm", "two arms name the same source and kind ({s})", .{def.key});
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for {s} on this source", .{def.key});
                        arms[i] = .{ .src = src, .q = q, .target = spec.target };
                    }
                    frame.sp -= ins.a;
                    if (pick(arms)) |arm| {
                        // Even an already-ready wait yields before its target runs.
                        rt.consume(frame, arm);
                        util.gpa.free(arms);
                        return .ready;
                    }
                    if (allSpent(arms)) return rt.trap("ExhaustedSource", "every arm of this wait is permanently spent", .{});
                    const wait = util.create(Wait);
                    wait.* = .{ .task = task, .arms = arms };
                    for (arms) |arm| if (!arm.q.spent) {
                        arm.q.waiter = wait;
                    };
                    task.wait = wait;
                    task.state = .parked;
                    return .park;
                },
                _ => unreachable, // rejected by the verifier
            }
        }
        return .yield;
    }

    // ------------------------------------------------------------- GC

    /// Mark-and-sweep over all heap objects. Runs only between dispatches,
    /// when no native code holds an unpinned temporary.
    pub fn collect(rt: *Runtime) void {
        var gray: util.Vec(*Obj) = .{};
        defer gray.deinit();
        var t = rt.tasks;
        while (t) |task| : (t = task.next) mark(&gray, &task.src.obj);
        if (rt.root) |root| mark(&gray, &root.src.obj);
        var h = rt.handles;
        while (h) |handle| : (h = handle.next) mark(&gray, &handle.src.obj);
        var o = rt.heap.head;
        while (o) |obj| : (o = obj.next) if (obj.pins > 0) mark(&gray, obj);

        while (gray.pop()) |obj| switch (obj.kind) {
            .blob => {},
            .array => for (@as(*value.Array, @fieldParentPtr("obj", obj)).items) |v| markValue(&gray, v),
            .variant => markValue(&gray, @as(*value.Variant, @fieldParentPtr("obj", obj)).val),
            .map => for (@as(*value.MapObj, @fieldParentPtr("obj", obj)).entries.values()) |e| {
                markValue(&gray, e.key);
                markValue(&gray, e.val);
            },
            .source => {
                const src: *Source = @fieldParentPtr("obj", obj);
                for (src.kinds) |*k| for (k.q.items()) |ev| markValue(&gray, ev.payload);
                switch (src.role) {
                    .plain => {},
                    .task => {
                        const task: *Task = @fieldParentPtr("src", src);
                        markValue(&gray, task.result);
                        if (task.wait) |w| for (w.arms) |arm| mark(&gray, &arm.src.obj);
                        for (task.frames.slice()) |f| {
                            for (f.locals) |v| markValue(&gray, v);
                            for (f.stack[0..f.sp]) |v| markValue(&gray, v);
                            for (f.defers.slice()) |d| for (d.args) |v| markValue(&gray, v);
                        }
                    },
                    .handle => host.Handle.trace(@fieldParentPtr("src", src), &gray),
                }
            },
        };

        var live: usize = 0;
        var link: *?*Obj = &rt.heap.head;
        while (link.*) |obj| {
            if (obj.marked) {
                obj.marked = false;
                live += sizeOf(obj);
                link = &obj.next;
            } else {
                link.* = obj.next;
                rt.freeObj(obj);
            }
        }
        rt.heap.live = live;
        rt.heap.recent = 0;
        rt.gc_threshold = @max(gc_step, live);
    }

    pub fn mark(gray: *util.Vec(*Obj), obj: *Obj) void {
        if (obj.marked) return;
        obj.marked = true;
        gray.push(obj);
    }
    fn markValue(gray: *util.Vec(*Obj), v: Value) void {
        if (v == .obj) mark(gray, v.obj);
    }
    fn sizeOf(obj: *Obj) usize {
        return switch (obj.kind) {
            .blob => @sizeOf(value.Blob) + @as(*value.Blob, @fieldParentPtr("obj", obj)).data.len,
            .array => @sizeOf(value.Array) + @as(*value.Array, @fieldParentPtr("obj", obj)).items.len * @sizeOf(Value),
            .variant => @sizeOf(value.Variant),
            .map => @sizeOf(value.MapObj) + @as(*value.MapObj, @fieldParentPtr("obj", obj)).entries.count() * 64,
            .source => @sizeOf(Task),
        };
    }
    fn freeObj(rt: *Runtime, obj: *Obj) void {
        _ = rt;
        switch (obj.kind) {
            .blob => {
                const b: *value.Blob = @fieldParentPtr("obj", obj);
                util.gpa.free(b.data);
                util.gpa.destroy(b);
            },
            .array => {
                const a: *value.Array = @fieldParentPtr("obj", obj);
                util.gpa.free(a.items);
                util.gpa.destroy(a);
            },
            .variant => util.gpa.destroy(@as(*value.Variant, @fieldParentPtr("obj", obj))),
            .map => {
                const m: *value.MapObj = @fieldParentPtr("obj", obj);
                for (m.entries.keys()) |k| util.gpa.free(k);
                m.entries.deinit(util.gpa);
                util.gpa.destroy(m);
            },
            .source => {
                const src: *Source = @fieldParentPtr("obj", obj);
                for (src.kinds) |*k| k.q.deinit();
                util.gpa.free(src.kinds);
                switch (src.role) {
                    .plain => util.gpa.destroy(src),
                    .task => {
                        const task: *Task = @fieldParentPtr("src", src);
                        task.frames.deinit();
                        util.gpa.destroy(task);
                    },
                    .handle => host.Handle.destroy(@fieldParentPtr("src", src)),
                }
            },
        }
    }
};
