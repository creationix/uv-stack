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
const K = cat.K;

pub const Trap = error{Trap};

const quantum = 10_000; // guest instructions per dispatch
const turn_dispatches = 256; // task dispatches per loop iteration
const validation_fuel = 5_000_000; // instructions per refinement validation
const call_depth = 10_000;
/// Collect after allocating three times what the last collection found in use:
/// at least `gc_step`, and at most `gc_extra` more than was in use, so that a
/// large heap does not fill several times its size with garbage.
const gc_step = 4 << 20;
const gc_extra = 32 << 20;
/// Objects swept, and objects or list entries marked, per turn: each well
/// under a millisecond, though marking does more when allocation calls for it.
const sweep_step = 2048;
const collect_step = 2048;
/// A slice stops after this long, once it has done what allocation calls for.
const slice_ns = 500_000;
/// A map or array with more references than this is traced this many at a
/// time, each counted as one object, so that no slice traces a large one
/// whole; under stress, 4, so that maps change while marking is part way through.
const trace_chunk = 64;
const stress_chunk = 4;
/// Collect after this many new handles (or as many as are open, if more):
/// a dropped handle holds a descriptor, which costs far more than its bytes.
const handle_step = 64;
/// After this long with every task parked, collect once: a dropped handle
/// may be the only producer left, and closing it lets the run stall or end.
const quiet_ms = 1000;
/// While `Runtime.checkMarks` or `checkEdges` runs, `mark` checks instead of marking.
var checking: enum { off, reachable, edges } = .off;

pub const TrapInfo = struct { code: []const u8, message: []const u8 };

fn boxed(info: TrapInfo) *TrapInfo {
    const p = util.create(TrapInfo);
    p.* = info;
    return p;
}

// ------------------------------------------------------------------ sources

/// What to do with an event's payload when it is consumed or discarded.
pub const Hook = enum { none, close_payload, udp_bytes, observe_failure };

pub const Event = struct {
    seq: u64,
    /// The kind's single field, or null for a kind that carries nothing.
    payload: ?Value,
    /// The field is a scalar rather than a reference.
    scalar: bool = false,
    hook: Hook = .none,
    ctx: ?*anyopaque = null,
    n: usize = 0,
};

/// FIFO queue of one event kind on one source.
pub const KindQ = struct {
    q: util.SmallFifo(Event) = .{},
    waiter: ?*Wait = null,
    /// No further event of this kind can be published.
    spent: bool = false,
};

pub const Role = enum { plain, task, handle };

/// An identity with one event queue per kind of its event set, indexed by the
/// kind's case ordinal. Tasks and handles embed one.
pub const Source = struct {
    obj: Obj = .{ .kind = .source },
    role: Role = .plain,
    one_shot: bool = false,
    disposed: bool = false,
    kinds: []KindQ = &.{},
    /// The handle a request or read source belongs to: while the program can
    /// reach the source, or native work holds it, the handle stays open.
    owner: ?*Obj = null,

    pub fn of(v: Value) *Source {
        return @fieldParentPtr("obj", v.obj);
    }
    pub fn val(s: *Source) Value {
        return .{ .obj = &s.obj };
    }
    pub fn setKinds(s: *Source, count: usize) void {
        s.kinds = util.alloc(KindQ, count);
        for (s.kinds) |*k| k.* = .{};
    }
};

pub const Arm = struct { q: *KindQ, target: u32 };
pub const Wait = struct { task: *Task, arms: []Arm };

// -------------------------------------------------------------------- tasks

fn truth(b: bool) Value {
    return .{ .int = @intFromBool(b) };
}

pub const Frame = struct {
    func: *const verify.Function,
    pc: u32 = 0,
    /// This frame's first scalar local and first reference local.
    sbase: usize,
    rbase: usize,
};

/// A guest call stack: one array of scalars and one of references. Each
/// frame's locals sit at its base on the array of their kind and its operands
/// follow them. Arguments are pushed where the callee's parameters live, so a
/// call copies nothing. The collector scans the reference array and never
/// looks at the scalar one.
pub const Stack = struct {
    frames: util.Vec(Frame) = .{},
    s: []Value = &.{},
    r: []Value = &.{},
    /// One past the top scalar and the top reference of the innermost frame
    /// (valid while not executing).
    sp: usize = 0,
    rp: usize = 0,
    /// The failure being unwound, while landing pads run the deferred calls
    /// it skipped. Cancellation is masked meanwhile. Boxed: it is rare, and
    /// every parked task carries the field.
    unwinding: ?*TrapInfo = null,

    /// Both arrays share one allocation: scalars first, references after them.
    fn block(st: *Stack) []Value {
        return st.s.ptr[0 .. st.s.len + st.r.len];
    }
    fn ensure(st: *Stack, need_s: usize, need_r: usize) void {
        if (need_s <= st.s.len and need_r <= st.r.len) return;
        const cap_s = if (need_s > st.s.len) @max(need_s, st.s.len * 2, 16) else st.s.len;
        const cap_r = if (need_r > st.r.len) @max(need_r, st.r.len * 2, 16) else st.r.len;
        st.resize(cap_s, cap_r);
    }
    fn resize(st: *Stack, cap_s: usize, cap_r: usize) void {
        const fresh = util.alloc(Value, cap_s + cap_r);
        @memcpy(fresh[0..st.sp], st.s[0..st.sp]);
        @memcpy(fresh[cap_s..][0..st.rp], st.r[0..st.rp]);
        if (st.block().len > 0) util.gpa.free(st.block());
        st.s = fresh[0..cap_s];
        st.r = fresh[cap_s..];
    }
    /// Room for everything the coroutine will hold, when the verifier could
    /// bound it, so that its stacks never grow: a parked task keeps exactly
    /// what it can use. Otherwise room for the first frame.
    fn reserve(st: *Stack, func: *const verify.Function) void {
        if (func.depth == 0) return st.ensure(func.scalar_locals + func.max_s, func.ref_locals + func.max_r);
        st.resize(func.stack_s, func.stack_r);
        st.frames.list.ensureTotalCapacityPrecise(util.gpa, func.depth) catch util.oom();
    }
    /// Enter `func`, whose arguments are on top of the two stacks.
    fn enter(st: *Stack, func: *const verify.Function) void {
        const sbase = st.sp - func.scalar_params;
        const rbase = st.rp - func.ref_params;
        const s_operands = sbase + func.scalar_locals;
        const r_operands = rbase + func.ref_locals;
        st.ensure(s_operands + func.max_s, r_operands + func.max_r);
        @memset(st.s[st.sp..s_operands], Value.unit);
        @memset(st.r[st.rp..r_operands], Value.nil);
        st.sp = s_operands;
        st.rp = r_operands;
        st.frames.push(.{ .func = func, .sbase = sbase, .rbase = rbase });
    }
    fn init(func: *const verify.Function, scalars: []const Value, refs: []const Value) Stack {
        var st: Stack = .{};
        st.reserve(func);
        @memcpy(st.s[0..scalars.len], scalars);
        @memcpy(st.r[0..refs.len], refs);
        st.sp = scalars.len;
        st.rp = refs.len;
        st.enter(func);
        return st;
    }
    /// Like `init`, with the arguments in declaration order.
    fn initOrdered(func: *const verify.Function, args: []const Value) Stack {
        var st: Stack = .{};
        st.reserve(func);
        for (func.params, args) |t, v| st.push(v, t.isRef());
        st.enter(func);
        return st;
    }
    fn deinit(st: *Stack) void {
        if (st.unwinding) |info| util.gpa.destroy(info);
        st.frames.deinit();
        if (st.block().len > 0) util.gpa.free(st.block());
        st.* = .{};
    }
    fn push(st: *Stack, v: Value, is_ref: bool) void {
        if (is_ref) {
            st.r[st.rp] = v;
            st.rp += 1;
        } else {
            st.s[st.sp] = v;
            st.sp += 1;
        }
    }
};

/// Pop `dst.len` values, last on top, each from the stack its mask bit names.
fn gather(dst: []Value, mask: u64, sp: *[*]Value, rp: *[*]Value) void {
    var i = dst.len;
    while (i > 0) {
        i -= 1;
        if (value.refAt(mask, i)) {
            rp.* -= 1;
            dst[i] = rp.*[0];
        } else {
            sp.* -= 1;
            dst[i] = sp.*[0];
        }
    }
}
/// Push `src` in order, each value onto the stack its mask bit names.
fn spread(src: []const Value, mask: u64, sp: *[*]Value, rp: *[*]Value) void {
    for (src, 0..) |v, i| {
        if (value.refAt(mask, i)) {
            rp.*[0] = v;
            rp.* += 1;
        } else {
            sp.*[0] = v;
            sp.* += 1;
        }
    }
}
/// Pop the arguments of a call in declaration order.
fn gatherArgs(dst: []Value, params: []const *const Ty, sp: *[*]Value, rp: *[*]Value) void {
    var i = dst.len;
    while (i > 0) {
        i -= 1;
        if (params[i].isRef()) {
            rp.* -= 1;
            dst[i] = rp.*[0];
        } else {
            sp.* -= 1;
            dst[i] = sp.*[0];
        }
    }
}

const Failure = struct { trap: TrapInfo, seq: u64, observed: bool = false };

pub const Task = struct {
    src: Source,
    stack: Stack = .{},
    state: enum { ready, parked, done } = .ready,
    wait: ?*Wait = null,
    /// A trap to raise when the task next runs: its wait was disposed. Boxed,
    /// like `Stack.unwinding`.
    pending: ?*TrapInfo = null,
    cancel_requested: bool = false,
    /// The request an AWAIT is parked on.
    awaiting: ?*Source = null,
    /// The task function returns a reference.
    result_ref: bool = false,
    prev: ?*Task = null,
    next: ?*Task = null,
    /// The queues of `src.kinds`, Done and Error, kept in the task itself.
    queues: [2]KindQ = .{ .{}, .{} },
    /// On `Runtime.retrace`.
    retrace: bool = false,

    pub fn of(v: Value) *Task {
        return @fieldParentPtr("src", Source.of(v));
    }
};

/// How a run of the interpreter ended; `done` carries the function's result.
/// `unwind` is internal to `exec`: RESUME, at the end of a landing pad.
const Status = union(enum) { yield, done: Value, park, ready, unwind };

// ------------------------------------------------------------------ runtime

pub const Runtime = struct {
    prog: *const verify.Program,
    loop: *uv.uv_loop_t,
    args: []const []const u8,
    heap: value.Heap = .{},
    consts: [][]Value = &.{},
    idle: uv.uv_idle_t = undefined,
    quiet: uv.uv_timer_t = undefined,
    scheduled: bool = false,
    seq: u64 = 0,
    ready: util.Fifo(*Task) = .{},
    tasks: ?*Task = null,
    task_count: usize = 0,
    handles: ?*host.Handle = null,
    /// Standard input, output and error, opened on first use (io.stdin() ...).
    stdio: [3]?*host.Handle = .{ null, null, null },
    /// The status passed to exit(), which wins over every other outcome.
    exit_code: ?u8 = null,
    /// How many open signal.watch handles cover each signal: a watched
    /// signal is the program's to handle and no longer stops the runtime.
    watched_signals: [65]u16 = @splat(0),
    /// What program_name() returns: the applet or command name the program was invoked as.
    program_name: []const u8 = "",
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
    /// Handles created since the last collection, and how many trigger the next.
    handles_new: usize = 0,
    handle_threshold: usize = handle_step,
    gc_stress: bool = false,
    gc_trace: bool = false,
    /// The large objects the last collection left to sweep: the marked ones survive.
    sweeping: util.Vec(*Obj) = .{},
    /// The collection under way.
    gc: Cycle = .{},
    /// Where marking's walks of the task and handle lists stand; whatever
    /// unlinks a task or handle moves these past it.
    task_cursor: ?*Task = null,
    handle_cursor: ?*host.Handle = null,
    /// Tasks marking had reached that have run since: traced again when marking ends.
    retrace: util.Vec(*Task) = .{},
    /// How many objects and list entries the last collection went through.
    gc_work: usize = 0,
    scratch: [65536]u8 = undefined,

    pub fn init(rt: *Runtime, prog: *const verify.Program, loop: *uv.uv_loop_t, args: []const []const u8, stress: bool, pooled: bool) void {
        rt.* = .{ .prog = prog, .loop = loop, .args = args, .gc_stress = stress };
        rt.heap.pooled = pooled;
        rt.heap.pages.poison = stress;
        _ = uv.uv_idle_init(loop, &rt.idle);
        rt.idle.data = rt;
        _ = uv.uv_timer_init(loop, &rt.quiet);
        rt.quiet.data = rt;
        uv.uv_unref(@ptrCast(&rt.quiet)); // never keeps the loop alive by itself
        // Constants are materialized once; string and byte constants stay pinned.
        rt.consts = util.alloc([]Value, prog.functions.len);
        for (prog.functions, rt.consts) |f, *slots| {
            slots.* = util.alloc(Value, f.consts.len);
            for (f.consts, slots.*) |c, *slot| switch (c) {
                .int => |n| slot.* = .{ .int = n },
                .string, .bytes => |data| {
                    slot.* = rt.heap.bytes(data);
                    rt.heap.pin(slot.obj);
                },
            };
        }
    }

    /// Start the entry task. The caller then runs the loop.
    pub fn start(rt: *Runtime) void {
        rt.root = rt.spawn(rt.prog.entry, &.{}, &.{});
    }

    pub fn trap(rt: *Runtime, code: []const u8, comptime f: []const u8, args: anytype) Trap {
        rt.cur = .{ .code = code, .message = util.fmt(f, args) };
        return error.Trap;
    }

    // -------------------------------------------------------- sources

    pub fn newSource(rt: *Runtime, kinds: usize, one_shot: bool) *Source {
        const s = util.create(Source);
        s.* = .{ .one_shot = one_shot };
        s.setKinds(kinds);
        rt.heap.track(&s.obj, @sizeOf(Source));
        return s;
    }

    /// Publish an event of `kind`. `payload` is the kind's field when that is
    /// a reference, or null if the kind has no field.
    pub fn publish(rt: *Runtime, src: *Source, kind: u32, payload: ?Value) void {
        rt.post(src, kind, .{ .seq = 0, .payload = payload });
    }
    /// Publish an event whose field is a scalar.
    pub fn publishScalar(rt: *Runtime, src: *Source, kind: u32, payload: Value) void {
        rt.post(src, kind, .{ .seq = 0, .payload = payload, .scalar = true });
    }
    pub fn publishHook(rt: *Runtime, src: *Source, kind: u32, payload: ?Value, hook: Hook, ctx: ?*anyopaque, n: usize) void {
        rt.post(src, kind, .{ .seq = 0, .payload = payload, .hook = hook, .ctx = ctx, .n = n });
    }
    fn post(rt: *Runtime, src: *Source, kind: u32, event: Event) void {
        var ev = event;
        ev.seq = rt.seq;
        if (src.disposed) return rt.discard(ev);
        rt.seq += 1;
        if (ev.payload) |v| if (!ev.scalar) rt.heap.shade(v.obj);
        const k = &src.kinds[kind];
        k.q.push(ev);
        if (src.one_shot) rt.spend(src, &.{}) else if (k.waiter) |w| rt.reevaluate(w);
    }

    /// Mark kinds (all when the list is empty) as unable to publish again,
    /// then re-check waiters registered on any kind of the source.
    pub fn spend(rt: *Runtime, src: *Source, kinds: []const u32) void {
        if (kinds.len == 0) {
            for (src.kinds) |*k| k.spent = true;
        } else for (kinds) |kind| {
            src.kinds[kind].spent = true;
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
        if (ev.hook == .close_payload) host.Handle.of(ev.payload.?).close();
    }

    // ------------------------------------------------------ scheduling

    pub fn spawn(rt: *Runtime, fi: u32, scalars: []const Value, refs: []const Value) *Task {
        const task = util.create(Task);
        const func = &rt.prog.functions[fi];
        task.* = .{ .src = .{ .role = .task, .one_shot = true }, .result_ref = func.result.isRef() };
        task.src.kinds = &task.queues; // Done, Error
        rt.heap.track(&task.src.obj, @sizeOf(Task));
        task.stack = Stack.init(func, scalars, refs);
        task.next = rt.tasks;
        if (rt.tasks) |head| head.prev = task;
        rt.tasks = task;
        rt.task_count += 1;
        rt.makeReady(task);
        return task;
    }

    fn makeReady(rt: *Runtime, task: *Task) void {
        rt.touch(task);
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
        // Whatever is new while a collection runs survives it, so one
        // finishes at once if the program, between its slices, allocates
        // another threshold of bytes, or half a threshold of handles: a
        // dropped handle holds a descriptor until a collection closes it.
        const g = &rt.gc;
        if (g.phase == .idle) {
            const due = rt.heap.recent > rt.gc_threshold or rt.handles_new > rt.handle_threshold;
            if (due or (rt.gc_stress and rt.ready.count() > 0)) rt.startCycle();
        } else if (rt.heap.recent - g.recent0 > rt.gc_threshold or rt.handles_new - g.handles0 > rt.handle_threshold / 2) {
            g.forced = true;
            rt.collect();
        }
        if (rt.gc_stress and g.phase == .marking) rt.checkEdges();
        // Under stress, mark one object or list entry per turn, besides what
        // allocation calls for, and sweep 16, so the program runs against a
        // collection and a sweep half done.
        const owed = rt.assist();
        rt.collectStep((if (rt.gc_stress) @as(usize, 1) else collect_step) + owed, owed);
        rt.sweep(if (rt.gc_stress) 16 else sweep_step);
        // The turn ends early once it has allocated a quarter of what makes
        // a collection due, however few instructions that took: a loop that
        // copies a long list allocates the list's size on every pass.
        rt.heap.pause_at = rt.heap.recent + rt.gc_threshold / 4;
        var budget: usize = turn_dispatches;
        while (budget > 0) : (budget -= 1) {
            const task = rt.ready.shift() orelse break;
            rt.dispatch(task);
            if (rt.heap.recent > rt.heap.pause_at) break;
        }
        if (rt.ready.count() > 0) return; // stay scheduled
        // Stay scheduled until the collection and sweep are done.
        if ((rt.gc.phase != .idle or rt.unswept()) and rt.task_count > 0) return;
        rt.scheduled = false;
        _ = uv.uv_idle_stop(&rt.idle);
        if (rt.task_count == 0) return rt.finish();
        if (rt.producers == 0) {
            // Every live task is parked and nothing can publish another event.
            if (rt.failure == null) rt.failure = .{ .code = "StalledRuntime", .message = util.fmt("{d} task(s) are parked and no event source can wake them", .{rt.task_count}) };
            rt.cancelAll();
        } else if (rt.heap.recent > 0 or rt.handles_new > 0) {
            // Restarted on every idle turn, so it fires only after a quiet spell.
            _ = uv.uv_timer_start(&rt.quiet, onQuiet, quiet_ms, 0);
        }
    }
    fn onQuiet(t: [*c]uv.uv_timer_t) callconv(.c) void {
        const rt: *Runtime = @ptrCast(@alignCast(t.*.data));
        if (rt.scheduled or rt.gc.phase != .idle) return;
        rt.startCycle();
        rt.gc.quiet = true;
        rt.schedule(); // turns run its slices

    }

    fn dispatch(rt: *Runtime, task: *Task) void {
        if (task.state == .done) return;
        rt.touch(task);
        const status = rt.resumeTask(task) catch {
            const info = rt.cur;
            rt.unwind(&task.stack);
            rt.finishTask(task, info, .unit);
            return;
        };
        switch (status) {
            .done => |result| {
                task.stack.deinit();
                rt.finishTask(task, null, result);
            },
            .park => {},
            .yield, .ready => rt.makeReady(task),
            .unwind => unreachable,
        }
    }
    fn resumeTask(rt: *Runtime, task: *Task) Trap!Status {
        const st = &task.stack;
        if (task.pending) |boxed_info| {
            const info = boxed_info.*;
            util.gpa.destroy(boxed_info);
            task.pending = null;
            if (!rt.raise(st, info)) return error.Trap;
        } else if (task.cancel_requested and !masked(st)) {
            if (!rt.raise(st, .{ .code = "Cancelled", .message = "task was cancelled" })) return error.Trap;
        }
        return rt.exec(st, task, quantum);
    }

    /// Free a stack whose frames are done with: unwinding has already run
    /// every landing pad, and a validator has none.
    fn unwind(_: *Runtime, stack: *Stack) void {
        stack.deinit();
    }

    /// A trap or cancellation: unwind to the nearest landing pad. The first
    /// failure is the stack's; one raised while it unwinds (a deferred call
    /// that fails) is a secondary diagnostic. False when no frame has a pad
    /// left: every frame is gone and `rt.cur` is the failure.
    fn raise(rt: *Runtime, st: *Stack, info: TrapInfo) bool {
        if (st.unwinding == null) {
            st.unwinding = boxed(info);
        } else {
            rt.diagnostics.push(util.fmt("secondary failure in deferred call: {s}: {s}", .{ info.code, info.message }));
        }
        return rt.unwindFrames(st);
    }
    /// Continue unwinding from where the innermost frame stopped: its pc is
    /// the instruction that trapped, RESUME, the wait a parked task is at, or
    /// the next instruction of a preempted one. A caller is stopped at its call.
    fn unwindFrames(rt: *Runtime, st: *Stack) bool {
        var innermost = true;
        while (st.frames.len() > 0) : (innermost = false) {
            const frame = &st.frames.slice()[st.frames.len() - 1];
            const at = if (innermost) frame.pc else frame.pc - 1;
            if (verify.handlerAt(frame.func.cleanups, at)) |handler| {
                frame.pc = handler;
                st.sp = frame.sbase + frame.func.scalar_locals;
                st.rp = frame.rbase + frame.func.ref_locals;
                return true;
            }
            st.sp = frame.sbase;
            st.rp = frame.rbase;
            _ = st.frames.pop();
        }
        const info = st.unwinding.?;
        rt.cur = info.*;
        util.gpa.destroy(info);
        st.unwinding = null;
        return false;
    }
    /// Cancellation waits while a stack unwinds, or while any frame is in a
    /// masked range, running deferred calls inline.
    fn masked(st: *Stack) bool {
        if (st.unwinding != null) return true;
        const frames = st.frames.slice();
        for (frames, 0..) |f, i| {
            const at = if (i == frames.len - 1) f.pc else f.pc - 1;
            if (verify.inRange(f.func.masked, at)) return true;
        }
        return false;
    }

    fn finishTask(rt: *Runtime, task: *Task, failed: ?TrapInfo, result: Value) void {
        task.state = .done;
        if (rt.task_cursor == task) rt.task_cursor = task.next;
        if (task.prev) |p| p.next = task.next else rt.tasks = task.next;
        if (task.next) |n| n.prev = task.prev;
        rt.task_count -= 1;
        if (failed) |info| {
            const cancelled = task.cancel_requested and std.mem.eql(u8, info.code, "Cancelled");
            const failure = util.create(Failure);
            failure.* = .{ .trap = info, .seq = rt.seq };
            const err = rt.heap.errorValue(info.code, info.message, null);
            rt.publishHook(&task.src, K.task_error, err, .observe_failure, failure, 0);
            if (task == rt.root) {
                if (!rt.stopped and rt.failure == null) rt.failure = info;
                rt.cancelAll();
            } else if (!cancelled) rt.failed.push(failure);
        } else if (task.result_ref) rt.publish(&task.src, K.task_done, result) else rt.publishScalar(&task.src, K.task_done, result);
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
        if (rt.failure == null and rt.exit_code == null) {
            var first: ?*Failure = null;
            for (rt.failed.slice()) |f| if (!f.observed and (first == null or f.seq < first.?.seq)) {
                first = f;
            };
            if (first) |f| rt.failure = .{ .code = f.trap.code, .message = util.fmt("unobserved task failure: {s}", .{f.trap.message}) };
        }
        host.closeAll(rt);
        uv.uv_close(@ptrCast(&rt.idle), null);
        uv.uv_close(@ptrCast(&rt.quiet), null);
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
        wait.task.awaiting = null;
        util.gpa.free(wait.arms);
        util.gpa.destroy(wait);
    }
    /// Take the head event of `arm`, running its consumption hook. A queue
    /// left empty gives its buffer back: most hold one event at a time, and a
    /// connection that goes quiet should not keep room for the next.
    fn take(arm: *const Arm) Event {
        const ev = arm.q.q.shift().?;
        if (arm.q.q.count() == 0) arm.q.q.deinit();
        switch (ev.hook) {
            .udp_bytes => host.udpConsumed(ev.ctx.?, ev.n),
            .observe_failure => @as(*Failure, @ptrCast(@alignCast(ev.ctx.?))).observed = true,
            else => {},
        }
        return ev;
    }
    fn reevaluate(rt: *Runtime, wait: *Wait) void {
        const task = wait.task;
        if (pick(wait.arms)) |arm| {
            const chosen = arm.*;
            rt.detach(wait);
            // The parked frame resumes at the arm's target with the payload on top.
            const frames = task.stack.frames.slice();
            frames[frames.len - 1].pc = chosen.target;
            const ev = take(&chosen);
            if (ev.payload) |payload| task.stack.push(payload, !ev.scalar);
            rt.makeReady(task);
        } else if (allSpent(wait.arms)) {
            rt.trapWaiter(wait, .{ .code = "ExhaustedSource", .message = "every arm of this wait is permanently spent" });
        }
    }
    /// Take an event that is already queued for one of `arms`, or park
    /// `task` until one is published. The caller has written the stack tops
    /// back; `arms` now belongs to the wait.
    fn waitOn(rt: *Runtime, st: *Stack, task: *Task, arms: []Arm) Trap!Status {
        errdefer task.awaiting = null;
        // A cancellation that arrived while cleanup ran inline is delivered
        // here, before the task can park: nothing else would wake it.
        if (task.cancel_requested) return rt.trap("Cancelled", "task was cancelled", .{});
        if (pick(arms)) |arm| {
            // Even an already-ready wait yields before its target runs.
            const ev = take(arm);
            if (ev.payload) |payload| st.push(payload, !ev.scalar);
            st.frames.slice()[st.frames.len() - 1].pc = arm.target;
            util.gpa.free(arms);
            task.awaiting = null;
            return .ready;
        }
        if (allSpent(arms)) return rt.trap("ExhaustedSource", "every arm of this wait is permanently spent", .{});
        const wait = util.create(Wait);
        wait.* = .{ .task = task, .arms = arms };
        for (arms) |arm| {
            if (!arm.q.spent) arm.q.waiter = wait;
        }
        task.wait = wait;
        task.state = .parked;
        return .park; // the chosen arm's field, if any, is pushed on wake-up
    }
    fn trapWaiter(rt: *Runtime, wait: *Wait, info: TrapInfo) void {
        const task = wait.task;
        rt.detach(wait);
        if (task.pending) |old| util.gpa.destroy(old);
        task.pending = boxed(info);
        rt.makeReady(task);
    }

    // ---------------------------------------------------- interpreter

    /// Run a non-suspending function to completion (deferred calls, validators).
    /// `args` are in declaration order.
    pub fn callSync(rt: *Runtime, fi: u32, args: []const Value, fuel: u64) Trap!Value {
        var stack = Stack.initOrdered(&rt.prog.functions[fi], args);
        const status = rt.exec(&stack, null, fuel) catch |e| {
            const info = rt.cur;
            rt.unwind(&stack);
            rt.cur = info;
            return e;
        };
        switch (status) {
            .done => |result| {
                stack.deinit();
                return result;
            },
            else => {
                rt.unwind(&stack);
                return rt.trap("ValidationBudget", "validation work limit exhausted", .{});
            },
        }
    }

    pub fn validate(rt: *Runtime, ty: *const Ty, s: Value) Trap!bool {
        return (try rt.callSync(ty.validator, &.{s}, validation_fuel)).boolean;
    }

    fn constsOf(rt: *const Runtime, func: *const verify.Function) [*]const Value {
        const index = (@intFromPtr(func) - @intFromPtr(rt.prog.functions.ptr)) / @sizeOf(verify.Function);
        return rt.consts[index].ptr;
    }

    /// The interpreter loop. The verifier has already proved operand types,
    /// stack depths and branch targets, so no handler inspects a value to
    /// find out what it is. The innermost frame's state is kept in locals
    /// (`pc`, the two stack pointers, the two local bases, `code`) and written
    /// back only when control leaves the frame.
    ///
    /// `sp` and `sl` are the scalar stack and this frame's scalar locals;
    /// `rp` and `rl` are the same for references.
    fn exec(rt: *Runtime, st: *Stack, running: ?*Task, limit: u64) Trap!Status {
        var fuel = limit;
        // Only a task's slice may be cut short: a validator's fuel is its limit.
        const outer = rt.heap.fuel;
        rt.heap.fuel = if (running != null) &fuel else null;
        defer rt.heap.fuel = outer;
        while (true) {
            const status = rt.run(st, running, &fuel) catch {
                if (rt.raise(st, rt.cur)) continue;
                return error.Trap;
            };
            switch (status) {
                .unwind => if (!rt.unwindFrames(st)) return error.Trap,
                else => return status,
            }
        }
    }

    fn run(rt: *Runtime, st: *Stack, running: ?*Task, fuel: *u64) Trap!Status {
        const prog = rt.prog;
        const tys = prog.tys;

        var frame: *Frame = &st.frames.slice()[st.frames.len() - 1];
        var code: [*]const module.Instr = frame.func.code.ptr;
        var consts = rt.constsOf(frame.func);
        var sl: [*]Value = st.s.ptr + frame.sbase;
        var rl: [*]Value = st.r.ptr + frame.rbase;
        var sp: [*]Value = st.s.ptr + st.sp; // one past the top scalar
        var rp: [*]Value = st.r.ptr + st.rp; // one past the top reference
        var pc: u32 = frame.pc;
        // A trap leaves the innermost frame at the instruction that raised it.
        errdefer frame.pc = pc - 1;

        while (fuel.* > 0) : (fuel.* -= 1) {
            const ins = code[pc];
            pc += 1;
            switch (ins.op) {
                // ---- constants
                .unit => {
                    sp[0] = .unit;
                    sp += 1;
                },
                .boolean => {
                    sp[0] = .{ .int = ins.a };
                    sp += 1;
                },
                .byte => {
                    sp[0] = .{ .int = ins.a };
                    sp += 1;
                },
                .int => {
                    sp[0] = consts[ins.a];
                    sp += 1;
                },
                .string, .bytes => {
                    rp[0] = consts[ins.a];
                    rp += 1;
                },

                // ---- the scalar stack
                .get => {
                    sp[0] = sl[ins.a];
                    sp += 1;
                },
                .set => {
                    sp -= 1;
                    sl[ins.a] = sp[0];
                },
                .drop => sp -= 1,
                .dup => {
                    sp[0] = (sp - 1)[0];
                    sp += 1;
                },
                .swap => std.mem.swap(Value, &(sp - 1)[0], &(sp - 2)[0]),

                // ---- the reference stack
                .getr => {
                    rp[0] = rl[ins.a];
                    rp += 1;
                },
                .setr => {
                    rp -= 1;
                    rl[ins.a] = rp[0];
                },
                .dropr => rp -= 1,
                .dupr => {
                    rp[0] = (rp - 1)[0];
                    rp += 1;
                },
                .swapr => std.mem.swap(Value, &(rp - 1)[0], &(rp - 2)[0]),

                // ---- fused forms: each does what the sequence in its comment does
                .tee => sl[ins.a] = (sp - 1)[0], // SET a; GET a
                .teer => rl[ins.a] = (rp - 1)[0], // SETR a; GETR a
                .iaddi => { // INT k; IADD
                    const r = @addWithOverflow((sp - 1)[0].int, consts[ins.a].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0].int = r[0];
                },
                .inc => { // GET a; INT k; IADD; SET a
                    const r = @addWithOverflow(sl[ins.a].int, consts[ins.b].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    sl[ins.a].int = r[0];
                },
                .jilt => { // ILT; JTRUE
                    sp -= 2;
                    if (sp[0].int < sp[1].int) pc = ins.a;
                },
                .jigt => {
                    sp -= 2;
                    if (sp[0].int > sp[1].int) pc = ins.a;
                },
                .jile => {
                    sp -= 2;
                    if (sp[0].int <= sp[1].int) pc = ins.a;
                },
                .jige => {
                    sp -= 2;
                    if (sp[0].int >= sp[1].int) pc = ins.a;
                },
                .jieq => {
                    sp -= 2;
                    if (sp[0].int == sp[1].int) pc = ins.a;
                },
                .jine => {
                    sp -= 2;
                    if (sp[0].int != sp[1].int) pc = ins.a;
                },

                // ---- Int arithmetic and Bool negation
                .iadd => {
                    sp -= 1;
                    const r = @addWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0].int = r[0];
                },
                .isub => {
                    sp -= 1;
                    const r = @subWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0].int = r[0];
                },
                .imul => {
                    sp -= 1;
                    const r = @mulWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0].int = r[0];
                },
                .idiv => {
                    sp -= 1;
                    const a = (sp - 1)[0].int;
                    const b = sp[0].int;
                    if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                    if (b == -1 and a == std.math.minInt(i64)) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0].int = @divTrunc(a, b);
                },
                .irem => {
                    sp -= 1;
                    const a = (sp - 1)[0].int;
                    const b = sp[0].int;
                    if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                    (sp - 1)[0].int = if (b == -1) 0 else @rem(a, b);
                },
                .not => (sp - 1)[0] = truth(!(sp - 1)[0].boolean),

                // ---- ordered comparison
                .ilt => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].int < sp[0].int);
                },
                .igt => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].int > sp[0].int);
                },
                .ile => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].int <= sp[0].int);
                },
                .ige => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].int >= sp[0].int);
                },
                .blt => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].byte < sp[0].byte);
                },
                .bgt => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].byte > sp[0].byte);
                },
                .ble => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].byte <= sp[0].byte);
                },
                .bge => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].byte >= sp[0].byte);
                },

                // ---- equality
                .eq_int => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].int == sp[0].int);
                },
                .eq_bool => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].boolean == sp[0].boolean);
                },
                .eq_byte => {
                    sp -= 1;
                    (sp - 1)[0] = truth((sp - 1)[0].byte == sp[0].byte);
                },
                .eq_bytes => {
                    rp -= 2;
                    sp[0] = truth(std.mem.eql(u8, rp[0].blob(), rp[1].blob()));
                    sp += 1;
                },

                // ---- control
                .jmp => pc = ins.a,
                .jtrue => {
                    sp -= 1;
                    if (sp[0].boolean) pc = ins.a;
                },
                .jfalse => {
                    sp -= 1;
                    if (!sp[0].boolean) pc = ins.a;
                },
                .@"switch" => {
                    // Replace the value with its case's fields and branch on the case.
                    rp -= 1;
                    const v = rp[0].variant();
                    spread(v.fields(), v.mask, &sp, &rp);
                    pc = frame.func.tables[ins.b][v.tag];
                },

                // ---- aggregates
                .record => {
                    const t = tys[ins.a];
                    const made = rt.heap.newArray(t.items.len, t.mask);
                    gather(made.items(), t.mask, &sp, &rp);
                    rp[0] = .{ .obj = &made.obj };
                    rp += 1;
                },
                .field => {
                    rp -= 1;
                    sp[0] = rp[0].array()[ins.b];
                    sp += 1;
                },
                .fieldr => {
                    const item = (rp - 1)[0].array()[ins.b];
                    (rp - 1)[0] = item;
                },
                .case => {
                    const c = &tys[ins.a].cases[ins.b];
                    const made = rt.heap.newVariant(ins.b, c.fields.len);
                    if (c.fields.len > 0) {
                        gather(made.fields(), c.mask, &sp, &rp);
                        made.mask = c.mask;
                    }
                    rp[0] = .{ .obj = &made.obj };
                    rp += 1;
                },
                .list_len => {
                    rp -= 1;
                    sp[0] = .{ .int = @intCast(rp[0].array().len) };
                    sp += 1;
                },
                .list_at => {
                    rp -= 1;
                    const items = rp[0].array();
                    const index = (sp - 1)[0].int;
                    if (index < 0 or index >= items.len) return rt.trap("IndexOutOfRange", "list index {d} is out of range for length {d}", .{ index, items.len });
                    (sp - 1)[0] = items[@intCast(index)];
                },
                .list_atr => {
                    sp -= 1;
                    const items = (rp - 1)[0].array();
                    const index = sp[0].int;
                    if (index < 0 or index >= items.len) return rt.trap("IndexOutOfRange", "list index {d} is out of range for length {d}", .{ index, items.len });
                    (rp - 1)[0] = items[@intCast(index)];
                },

                // ---- refinements and codecs
                .refine => {
                    const s = (rp - 1)[0]; // stays on the stack while the validator runs
                    const refined = if (try rt.validate(tys[ins.a], s)) rt.heap.some(s, true) else rt.heap.none();
                    (rp - 1)[0] = refined;
                },
                .base => {}, // a refinement is represented by its base string
                .encode, .encode_json => {
                    // The root is usually a reference; a scalar root moves from one stack to the other.
                    const t = tys[ins.a];
                    if (!t.isRef()) {
                        sp -= 1;
                        rp[0] = sp[0];
                        rp += 1;
                    }
                    const packet = if (ins.op == .encode) try wire.encode(rt, t, (rp - 1)[0]) else try json.encode(rt, t, (rp - 1)[0]);
                    (rp - 1)[0] = packet;
                },
                .decode => {
                    const result = try wire.decode(rt, tys[ins.a], (rp - 1)[0].blob());
                    (rp - 1)[0] = result;
                },
                .decode_json => {
                    const result = try json.decode(rt, tys[ins.a], (rp - 1)[0].blob());
                    (rp - 1)[0] = result;
                },

                // ---- calls, tasks and waits
                .call => {
                    if (st.frames.len() >= call_depth) return rt.trap("StackOverflow", "call depth limit exceeded", .{});
                    frame.pc = pc;
                    st.sp = sp - st.s.ptr;
                    st.rp = rp - st.r.ptr;
                    st.enter(&prog.functions[ins.a]); // may move the frame list and both value arrays
                    frame = &st.frames.slice()[st.frames.len() - 1];
                    code = frame.func.code.ptr;
                    consts = rt.constsOf(frame.func);
                    sl = st.s.ptr + frame.sbase;
                    rl = st.r.ptr + frame.rbase;
                    sp = st.s.ptr + st.sp;
                    rp = st.r.ptr + st.rp;
                    pc = 0;
                },
                .spawn => {
                    const callee = &prog.functions[ins.a];
                    sp -= callee.scalar_params;
                    rp -= callee.ref_params;
                    const task = rt.spawn(ins.a, sp[0..callee.scalar_params], rp[0..callee.ref_params]);
                    rp[0] = task.src.val();
                    rp += 1;
                },
                .ret, .retr, .ret_unit => {
                    const result = switch (ins.op) {
                        .ret => (sp - 1)[0],
                        .retr => (rp - 1)[0],
                        else => Value.unit,
                    };
                    const finished = st.frames.pop().?;
                    st.sp = finished.sbase;
                    st.rp = finished.rbase;
                    if (st.frames.len() == 0) return .{ .done = result };
                    // The result lands where the callee's arguments began.
                    frame = &st.frames.slice()[st.frames.len() - 1];
                    code = frame.func.code.ptr;
                    consts = rt.constsOf(frame.func);
                    sl = st.s.ptr + frame.sbase;
                    rl = st.r.ptr + frame.rbase;
                    sp = st.s.ptr + st.sp;
                    rp = st.r.ptr + st.rp;
                    pc = frame.pc;
                    if (ins.op == .retr) {
                        rp[0] = result;
                        rp += 1;
                    } else {
                        sp[0] = result;
                        sp += 1;
                    }
                },
                .fail => return rt.trap("Fail", "{s}", .{(rp - 1)[0].blob()}),
                .@"resume" => {
                    frame.pc = pc - 1;
                    st.sp = sp - st.s.ptr;
                    st.rp = rp - st.r.ptr;
                    return .unwind;
                },
                .cancel => {
                    rp -= 1;
                    rt.cancel(Task.of(rp[0]));
                    sp[0] = .unit;
                    sp += 1;
                },
                .uv, .native => {
                    // Imports take their arguments in declaration order.
                    const imp = &prog.imports[ins.a];
                    var few: [8]Value = undefined;
                    const args = if (imp.params.len <= few.len) few[0..imp.params.len] else util.alloc(Value, imp.params.len);
                    defer if (imp.params.len > few.len) util.gpa.free(args);
                    gatherArgs(args, imp.params, &sp, &rp);
                    const result = try corelib.call(rt, imp, args);
                    if (imp.result.isRef()) {
                        rp[0] = result;
                        rp += 1;
                    } else {
                        sp[0] = result;
                        sp += 1;
                    }
                },
                .wait_event => {
                    const task = running.?;
                    const specs = frame.func.waits[ins.a];
                    const arms = util.alloc(Arm, specs.len);
                    errdefer util.gpa.free(arms);
                    // Validate every arm before touching any queue or registration.
                    for (specs, 0..) |spec, i| {
                        const src = Source.of(rl[spec.local]);
                        if (src.disposed) return rt.trap("ClosedSource", "wait on a disposed source", .{});
                        const q = &src.kinds[spec.kind];
                        for (arms[0..i]) |prev| if (prev.q == q) return rt.trap("DuplicateArm", "two arms name the same source and kind", .{});
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for this kind on the same source", .{});
                        arms[i] = .{ .q = q, .target = spec.target };
                    }
                    st.sp = sp - st.s.ptr;
                    st.rp = rp - st.r.ptr;
                    frame.pc = pc - 1; // parked at the wait itself, for unwinding
                    return rt.waitOn(st, task, arms);
                },
                .await => {
                    // Submit a UV operation and wait for whichever event its request publishes.
                    const task = running.?;
                    const imp = &prog.imports[ins.a];
                    var few: [8]Value = undefined;
                    const args = if (imp.params.len <= few.len) few[0..imp.params.len] else util.alloc(Value, imp.params.len);
                    defer if (imp.params.len > few.len) util.gpa.free(args);
                    gatherArgs(args, imp.params, &sp, &rp);
                    const src = Source.of(try corelib.call(rt, imp, args));
                    const targets = frame.func.tables[ins.b];
                    const arms = util.alloc(Arm, targets.len);
                    errdefer util.gpa.free(arms);
                    for (targets, arms, src.kinds) |target, *arm, *q| {
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for this kind on the same source", .{});
                        arm.* = .{ .q = q, .target = target };
                    }
                    st.sp = sp - st.s.ptr;
                    st.rp = rp - st.r.ptr;
                    task.awaiting = src; // no local holds the request, so the task keeps it alive
                    frame.pc = pc - 1; // parked at the wait itself, for unwinding
                    return rt.waitOn(st, task, arms);
                },
                _ => unreachable, // rejected by the verifier
            }
        }
        frame.pc = pc;
        st.sp = sp - st.s.ptr;
        st.rp = rp - st.r.ptr;
        return .yield;
    }

    // ------------------------------------------------------------- GC

    /// Incremental mark-and-sweep. A collection marks a slice at the start
    /// of each turn, between dispatches, when no native code holds an
    /// unpinned temporary; the program runs between slices:
    ///
    /// - New objects are marked and queued for tracing (`Heap.color`).
    /// - Arrays, variants and blobs never change once filled. A reference
    ///   stored later, in a map, a source's queue or a handle, or pinned,
    ///   passes through `Heap.shade`, which queues it.
    /// - A stack changes only when its task runs or is made ready: a task
    ///   that marking has reached and that then runs is traced again in
    ///   the one pause, when marking ends (`retrace`).
    ///
    /// Then the handles nothing reached are closed, a slice at a time, and
    /// the objects that existed when marking ended are swept, a slice at a
    /// time; nothing can reach an object marking missed again.
    ///
    /// An open handle is not a root: the program keeps it alive by reaching
    /// it, and native work by pinning a request that names it as owner. One
    /// that nothing reaches is closed, exactly as `close()` would, and kept
    /// until libuv has released it. A closed handle stays a root until then.
    fn startCycle(rt: *Runtime) void {
        rt.sweep(std.math.maxInt(usize));
        const g = &rt.gc;
        g.* = .{
            .phase = .marking,
            .recent0 = rt.heap.recent,
            .handles0 = rt.handles_new,
            .recent_seen = rt.heap.recent,
            .handles_seen = rt.handles_new,
            .started = uv.uv_hrtime(),
        };
        rt.heap.color = .gray;
        for (rt.stdio) |s| if (s) |handle| rt.heap.shade(&handle.src.obj);
        // Drop what native code has since unpinned, and mark the rest.
        const pinned = rt.heap.pinned.slice();
        var still: usize = 0;
        for (pinned) |obj| if (obj.pins > 0) {
            rt.heap.shade(obj);
            pinned[still] = obj;
            still += 1;
        } else {
            obj.flags.listed = false;
        };
        rt.heap.pinned.list.shrinkRetainingCapacity(still);
        // Last, so traced first: the root task then runs against a marking
        // that has already traced it, which is when a missing barrier shows.
        if (rt.root) |root| rt.heap.shade(&root.src.obj);
        // Every task is a root, as is every closed handle: both lists are
        // walked a slice at a time.
        rt.task_cursor = rt.tasks;
        rt.handle_cursor = rt.handles;
    }

    /// Extra marking for a turn, in proportion to what the program has
    /// allocated since the last: enough, at twice the pace the last
    /// collection's work needs, to finish before it has allocated another
    /// threshold of bytes or half a threshold of handles.
    fn assist(rt: *Runtime) usize {
        const g = &rt.gc;
        if (g.phase == .idle) return 0;
        const bytes = rt.heap.recent - g.recent_seen;
        const handles = rt.handles_new - g.handles_seen;
        g.recent_seen = rt.heap.recent;
        g.handles_seen = rt.handles_new;
        return 2 * rt.gc_work * bytes / rt.gc_threshold + 2 * rt.gc_work * handles / @max(1, rt.handle_threshold / 2);
    }

    /// Run a whole collection now, finishing the one under way if any.
    pub fn collect(rt: *Runtime) void {
        if (rt.gc.phase == .idle) rt.startCycle();
        rt.collectStep(std.math.maxInt(usize), std.math.maxInt(usize));
    }

    /// Advance the collection under way by up to `budget` objects or list
    /// entries: past the first `owed`, only for about `slice_ns`.
    fn collectStep(rt: *Runtime, budget: usize, owed: usize) void {
        if (rt.gc.phase == .idle) return;
        const t0 = uv.uv_hrtime();
        rt.gc.slices += 1;
        defer rt.gc.longest = @max(rt.gc.longest, uv.uv_hrtime() - t0);
        const gray = &rt.heap.gray;
        var n = budget;
        while (n > 0) : ({
            n -= 1;
            rt.gc.work += 1;
            const done = budget - n;
            if (done > owed and done % 128 == 0 and uv.uv_hrtime() - t0 > slice_ns) return;
        }) switch (rt.gc.phase) {
            .idle => return,
            .marking => if (rt.gc.big) |obj| {
                rt.traceChunk(obj);
            } else if (gray.pop()) |obj| {
                rt.gc.live.add(obj);
                if (refCount(obj) > rt.chunk()) {
                    rt.gc.big = obj;
                    rt.gc.big_at = 0;
                } else trace(gray, obj);
            } else if (rt.task_cursor) |task| {
                rt.task_cursor = task.next;
                rt.heap.shade(&task.src.obj);
            } else if (rt.handle_cursor) |handle| {
                rt.handle_cursor = handle.next;
                if (handle.closed) rt.heap.shade(&handle.src.obj);
            } else rt.finishMarking(),
            .closing => if (rt.handle_cursor) |handle| {
                rt.handle_cursor = handle.next;
                if (!handle.src.obj.marked()) {
                    // Nothing reached it: keep it, and what it holds, for its close.
                    mark(gray, &handle.src.obj);
                    rt.gc.live.add_all(gray);
                    handle.close();
                } else if (!handle.closed) rt.gc.open += 1;
            } else rt.finishCycle(),
        };
    }

    /// How many references a map or array holds.
    fn refCount(obj: *Obj) usize {
        return switch (obj.kind) {
            .array => {
                const a: *value.Array = @fieldParentPtr("obj", obj);
                return if (a.mask != 0) a.len else 0;
            },
            .map => {
                const m: *value.MapObj = @fieldParentPtr("obj", obj);
                return if (m.key_ref or m.val_ref) m.count() else 0;
            },
            else => 0,
        };
    }
    fn chunk(rt: *const Runtime) usize {
        return if (rt.gc_stress) stress_chunk else trace_chunk;
    }
    /// Trace the next chunk of the large map or array under way.
    fn traceChunk(rt: *Runtime, obj: *Obj) void {
        const g = &rt.gc;
        const gray = &rt.heap.gray;
        const from = g.big_at;
        const step = rt.chunk();
        var len: usize = 0;
        switch (obj.kind) {
            .array => {
                const a: *value.Array = @fieldParentPtr("obj", obj);
                const items = a.items();
                len = items.len;
                const to = @min(len, from + step);
                for (items[from..to], from..) |v, i| if (value.refAt(a.mask, i)) mark(gray, v.obj);
            },
            .map => {
                const m: *value.MapObj = @fieldParentPtr("obj", obj);
                len = m.count();
                const to = @min(len, from + step);
                if (m.list.len() > 0) {
                    for (m.list.slice()[from..to]) |v| mark(gray, v.obj);
                } else for (m.entries.values()[from..to]) |e| {
                    if (m.key_ref) mark(gray, e.key.obj);
                    if (m.val_ref) mark(gray, e.val.obj);
                }
            },
            else => unreachable,
        }
        g.big_at = @min(len, from + step);
        if (g.big_at == len) g.big = null;
    }
    /// A map is about to remove entry `i`: if marking is part way through
    /// it, the entries after `i` move back one, and so must its place.
    pub fn mapRemoving(rt: *Runtime, m: *value.MapObj, i: usize) void {
        if (rt.gc.big == &m.obj and i < rt.gc.big_at) rt.gc.big_at -= 1;
    }

    /// The pause that ends marking: trace again every task that ran since
    /// marking reached it.
    fn finishMarking(rt: *Runtime) void {
        const t0 = uv.uv_hrtime();
        const gray = &rt.heap.gray;
        for (rt.retrace.slice()) |task| {
            task.retrace = false;
            gray.push(&task.src.obj); // marked already: queue it directly
        }
        rt.gc.retraced = rt.retrace.len();
        rt.retrace.clear();
        rt.gc.live.add_all(gray);
        if (rt.gc_stress) rt.checkMarks();
        rt.gc.born = rt.heap.recent - rt.gc.recent0;
        rt.gc.phase = .closing;
        rt.heap.color = .black;
        rt.handle_cursor = rt.handles;
        rt.gc.pause = uv.uv_hrtime() - t0;
    }

    fn finishCycle(rt: *Runtime) void {
        const g = &rt.gc;
        std.debug.assert(!rt.unswept());
        std.mem.swap(util.Vec(*Obj), &rt.sweeping, &rt.heap.large);
        rt.heap.pages.flip();
        rt.heap.color = .white;
        rt.heap.live = g.live.bytes;
        // What was allocated while this collection ran survived it unexamined:
        // it counts toward the next, and keeps the quiet-spell collection due.
        // It is no measure of what the program keeps, so it does not put the
        // next one off: that would let more survive that one, and so on.
        rt.heap.recent -= g.recent0;
        const kept = g.live.bytes -| g.born;
        rt.gc_threshold = @max(gc_step, kept + @min(2 * kept, gc_extra));
        rt.handles_new -= g.handles0;
        rt.handle_threshold = @max(handle_step, g.open);
        rt.gc_work = g.work;
        g.phase = .idle;
        if (rt.gc_trace) std.debug.print("gc: live {d} objects, {d}KB | {d} slices over {d}us, longest {d}us | pause {d}us retracing {d} tasks{s}{s}\n", .{
            g.live.objects,
            g.live.bytes / 1024,
            g.slices,
            (uv.uv_hrtime() - g.started) / 1000,
            g.longest / 1000,
            g.pause / 1000,
            g.retraced,
            if (g.quiet) " | quiet" else "",
            if (g.forced) " | finished at once" else "",
        });
    }

    /// Under stress, when marking ends: walk everything the roots reach, and
    /// stop if marking missed any of it, which a missing barrier would cause.
    fn checkMarks(rt: *Runtime) void {
        checking = .reachable;
        defer checking = .off;
        var gray: util.Vec(*Obj) = .{};
        defer gray.deinit();
        var seen: util.Vec(*Obj) = .{};
        defer seen.deinit();
        var t = rt.tasks;
        while (t) |task| : (t = task.next) mark(&gray, &task.src.obj);
        if (rt.root) |root| mark(&gray, &root.src.obj);
        for (rt.stdio) |s| if (s) |handle| mark(&gray, &handle.src.obj);
        var h = rt.handles;
        while (h) |handle| : (h = handle.next) if (handle.closed) mark(&gray, &handle.src.obj);
        for (rt.heap.pinned.slice()) |obj| if (obj.pins > 0) mark(&gray, obj);
        while (gray.pop()) |obj| {
            seen.push(obj);
            trace(&gray, obj);
        }
        for (seen.slice()) |obj| obj.flags.seen = false;
    }

    /// Under stress, between slices of marking: no object marking has
    /// traced may refer to one it has not marked, except a task whose stack
    /// will be traced again. A missing barrier breaks this at once, though
    /// it may lose an object only rarely.
    fn checkEdges(rt: *Runtime) void {
        const gray = &rt.heap.gray;
        for (gray.slice()) |obj| obj.flags.seen = true; // still to trace
        defer for (gray.slice()) |obj| {
            obj.flags.seen = false;
        };
        checking = .edges;
        defer checking = .off;
        for (rt.heap.large.slice()) |obj| if (obj.marked()) rt.checkEdgesOf(obj);
        rt.heap.pages.forMarked(rt, struct {
            fn each(self: *Runtime, cell: *anyopaque) void {
                // Every kind that lives in a page begins with its header.
                self.checkEdgesOf(@ptrCast(@alignCast(cell)));
            }
        }.each);
    }
    fn checkEdgesOf(rt: *Runtime, obj: *Obj) void {
        if (obj.flags.seen or obj == rt.gc.big) return;
        if (obj.kind == .source) {
            const src: *Source = @fieldParentPtr("obj", obj);
            if (src.role == .task and @as(*Task, @fieldParentPtr("src", src)).retrace) return;
        }
        var none: util.Vec(*Obj) = .{};
        trace(&none, obj);
    }

    /// A task's stack is about to change: if marking has traced it, trace it again when marking ends.
    fn touch(rt: *Runtime, task: *Task) void {
        if (rt.gc.phase != .marking or !task.src.obj.marked() or task.retrace) return;
        task.retrace = true;
        rt.retrace.push(task);
    }

    /// Whether the last collection left anything to sweep.
    fn unswept(rt: *const Runtime) bool {
        return rt.sweeping.len() > 0 or rt.heap.pages.unswept > 0;
    }
    /// Sweep up to `budget` pages, and as many large objects: survivors go
    /// back on the heap's list, unmarked.
    fn sweep(rt: *Runtime, budget: usize) void {
        rt.heap.pages.sweep(budget);
        for (0..@min(budget, rt.sweeping.len())) |_| {
            const obj = rt.sweeping.pop().?;
            if (obj.flags.marked) {
                obj.flags.marked = false;
                rt.heap.large.push(obj);
            } else rt.freeObj(obj);
        }
    }

    const Cycle = struct {
        phase: enum { idle, marking, closing } = .idle,
        live: Live = .{},
        /// Open handles found reachable.
        open: usize = 0,
        /// Bytes and handles allocated before the collection started, and
        /// as of its last slice.
        recent0: usize = 0,
        handles0: usize = 0,
        recent_seen: usize = 0,
        handles_seen: usize = 0,
        /// Bytes allocated while it marked: all of them count as live.
        born: usize = 0,
        /// Objects and list entries this collection has gone through.
        work: usize = 0,
        /// A large map or array marking is part way through, and how far.
        big: ?*Obj = null,
        big_at: usize = 0,
        // For UVSTACK_GC_TRACE: started by a quiet spell, or finished at once.
        quiet: bool = false,
        forced: bool = false,
        // For UVSTACK_GC_TRACE.
        started: u64 = 0,
        slices: usize = 0,
        longest: u64 = 0,
        pause: u64 = 0,
        retraced: usize = 0,
    };

    const Live = struct {
        objects: usize = 0,
        bytes: usize = 0,
        fn add(l: *Live, obj: *Obj) void {
            l.objects += 1;
            l.bytes += sizeOf(obj);
        }
        /// Trace everything queued, now.
        fn add_all(l: *Live, gray: *util.Vec(*Obj)) void {
            while (gray.pop()) |obj| {
                l.add(obj);
                trace(gray, obj);
            }
        }
    };

    /// Queue what `obj` refers to.
    fn trace(gray: *util.Vec(*Obj), obj: *Obj) void {
        switch (obj.kind) {
            .blob => {},
            .array => {
                const a: *value.Array = @fieldParentPtr("obj", obj);
                if (a.mask != 0) for (a.items(), 0..) |v, i| if (value.refAt(a.mask, i)) mark(gray, v.obj);
            },
            .variant => {
                const v: *value.Variant = @fieldParentPtr("obj", obj);
                for (v.fields(), 0..) |f, i| if (value.refAt(v.mask, i)) mark(gray, f.obj);
            },
            .map => {
                const m: *value.MapObj = @fieldParentPtr("obj", obj);
                if (m.val_ref) for (m.list.slice()) |v| mark(gray, v.obj);
                if (m.key_ref or m.val_ref) for (m.entries.values()) |e| {
                    if (m.key_ref) mark(gray, e.key.obj);
                    if (m.val_ref) mark(gray, e.val.obj);
                };
            },
            .source => {
                const src: *Source = @fieldParentPtr("obj", obj);
                for (src.kinds) |*k| for (k.q.items()) |ev| if (ev.payload) |v| if (!ev.scalar) mark(gray, v.obj);
                if (src.owner) |owner| mark(gray, owner);
                switch (src.role) {
                    .plain => {},
                    .task => {
                        const task: *Task = @fieldParentPtr("src", src);
                        if (task.awaiting) |awaited| mark(gray, &awaited.obj);
                        traceStack(gray, &task.stack);
                    },
                    .handle => host.Handle.trace(@fieldParentPtr("src", src), gray),
                }
            },
        }
    }

    /// Every reference a task can still use is on its reference stack: each
    /// frame's live reference locals, including the arguments its defers
    /// captured, and all of its operands. A local the body will not read
    /// again is cleared instead, so what it held can be collected, and a
    /// liveness mistake reads nil rather than freed memory.
    fn traceStack(gray: *util.Vec(*Obj), st: *Stack) void {
        const frames = st.frames.slice();
        for (frames, 0..) |fr, k| {
            const f = fr.func;
            const caller = k + 1 < frames.len;
            // A caller stands at its call; the innermost frame at the
            // instruction it runs next, or the wait it is parked on.
            const live = if (f.live_words == 0) &[_]u64{} else f.liveAt(if (caller) fr.pc - 1 else fr.pc);
            for (st.r[fr.rbase..][0..f.ref_locals], 0..) |*slot, i| {
                if ((live[i / 64] >> @intCast(i % 64)) & 1 == 1) {
                    if (slot.ref()) |held| mark(gray, held);
                } else slot.* = Value.nil;
            }
            const end = if (caller) frames[k + 1].rbase else st.rp;
            for (st.r[fr.rbase + f.ref_locals .. end]) |v| if (v.ref()) |held| mark(gray, held);
        }
    }

    pub fn mark(gray: *util.Vec(*Obj), obj: *Obj) void {
        switch (checking) {
            .off => {},
            .reachable => {
                if (obj.flags.seen) return;
                obj.flags.seen = true;
                if (!obj.marked()) std.debug.panic("the collector missed a reachable {s}", .{@tagName(obj.kind)});
                return gray.push(obj);
            },
            .edges => {
                if (!obj.marked()) std.debug.panic("a traced object refers to an unmarked {s}: a write barrier is missing", .{@tagName(obj.kind)});
                return;
            },
        }
        if (obj.mark()) gray.push(obj);
    }
    fn sizeOf(obj: *Obj) usize {
        return switch (obj.kind) {
            .blob => value.Heap.blobSize(@as(*value.Blob, @fieldParentPtr("obj", obj)).len),
            .array => value.Heap.arraySize(@as(*value.Array, @fieldParentPtr("obj", obj)).len),
            .variant => value.Heap.variantSize(@as(*value.Variant, @fieldParentPtr("obj", obj)).len),
            .map => @as(*value.MapObj, @fieldParentPtr("obj", obj)).size(),
            .source => @sizeOf(Task),
        };
    }
    fn freeObj(_: *Runtime, obj: *Obj) void {
        switch (obj.kind) {
            .blob => std.c.free(@as(*value.Blob, @fieldParentPtr("obj", obj))),
            .array => std.c.free(@as(*value.Array, @fieldParentPtr("obj", obj))),
            .variant => std.c.free(@as(*value.Variant, @fieldParentPtr("obj", obj))),
            .map => {
                const m: *value.MapObj = @fieldParentPtr("obj", obj);
                for (m.entries.keys()) |k| util.gpa.free(k);
                m.entries.deinit(util.gpa);
                m.list.deinit();
                util.gpa.destroy(m);
            },
            .source => {
                const src: *Source = @fieldParentPtr("obj", obj);
                for (src.kinds) |*k| k.q.deinit();
                if (src.role != .task) util.gpa.free(src.kinds);
                switch (src.role) {
                    .plain => util.gpa.destroy(src),
                    .task => {
                        const task: *Task = @fieldParentPtr("src", src);
                        if (task.pending) |info| util.gpa.destroy(info);
                        task.stack.deinit();
                        util.gpa.destroy(task);
                    },
                    .handle => host.Handle.destroy(@fieldParentPtr("src", src)),
                }
            },
        }
    }
};
