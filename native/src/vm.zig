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
const gc_step = 4 << 20;

pub const TrapInfo = struct { code: []const u8, message: []const u8 };

// ------------------------------------------------------------------ sources

/// What to do with an event's payload when it is consumed or discarded.
pub const Hook = enum { none, close_payload, udp_bytes, observe_failure };

pub const Event = struct {
    seq: u64,
    /// The kind's single field, or null for a kind that carries nothing.
    payload: ?Value,
    hook: Hook = .none,
    ctx: ?*anyopaque = null,
    n: usize = 0,
};

/// FIFO queue of one event kind on one source.
pub const KindQ = struct {
    q: util.Fifo(Event) = .{},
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

/// A deferred call: a function or an import, with its captured arguments.
pub const Defer = struct { import: bool, index: u32, args: []Value };

pub const Frame = struct {
    func: *const verify.Function,
    pc: u32 = 0,
    /// Index of this frame's first local in the stack's value array.
    base: usize,
    defers: util.Vec(Defer) = .{},

    fn deinit(f: *Frame) void {
        for (f.defers.slice()) |d| util.gpa.free(d.args);
        f.defers.deinit();
    }
};

/// A guest call stack. Locals and operands of every frame live in one
/// contiguous array: a frame's locals start where its arguments were pushed,
/// and its operands follow them, so a call copies nothing and allocates
/// nothing unless the array has to grow.
pub const Stack = struct {
    frames: util.Vec(Frame) = .{},
    vals: []Value = &.{},
    /// One past the top operand of the innermost frame (valid while not executing).
    sp: usize = 0,

    fn ensure(s: *Stack, need: usize) void {
        if (need <= s.vals.len) return;
        s.vals = util.gpa.realloc(s.vals, @max(need, s.vals.len * 2, 32)) catch util.oom();
    }
    /// Enter `func`, whose arguments are the top `func.params.len` values.
    fn enter(s: *Stack, func: *const verify.Function) void {
        const base = s.sp - func.params.len;
        const operands = base + func.locals.len;
        s.ensure(operands + func.max_stack);
        @memset(s.vals[s.sp..operands], .unit);
        s.sp = operands;
        s.frames.push(.{ .func = func, .base = base });
    }
    fn init(func: *const verify.Function, args: []const Value) Stack {
        var s: Stack = .{};
        s.ensure(args.len);
        @memcpy(s.vals[0..args.len], args);
        s.sp = args.len;
        s.enter(func);
        return s;
    }
    fn deinit(s: *Stack) void {
        for (s.frames.slice()) |*f| f.deinit();
        s.frames.deinit();
        util.gpa.free(s.vals);
        s.* = .{};
    }
    fn push(s: *Stack, v: Value) void {
        s.vals[s.sp] = v;
        s.sp += 1;
    }
};

const Failure = struct { trap: TrapInfo, seq: u64, observed: bool = false };

pub const Task = struct {
    src: Source,
    stack: Stack = .{},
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

const Ctx = struct { stack: *Stack, task: ?*Task, result: Value = .unit };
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

    pub fn init(rt: *Runtime, prog: *const verify.Program, loop: *uv.uv_loop_t, args: []const []const u8, stress: bool) void {
        rt.* = .{ .prog = prog, .loop = loop, .args = args, .gc_stress = stress };
        rt.heap.pooled = !stress;
        _ = uv.uv_idle_init(loop, &rt.idle);
        rt.idle.data = rt;
        // Constants are materialized once; string and byte constants stay pinned.
        rt.consts = util.alloc([]Value, prog.functions.len);
        for (prog.functions, rt.consts) |f, *slots| {
            slots.* = util.alloc(Value, f.consts.len);
            for (f.consts, slots.*) |c, *slot| switch (c) {
                .int => |n| slot.* = .{ .int = n },
                .string, .bytes => |data| {
                    slot.* = rt.heap.bytes(data);
                    slot.obj.pins = 1;
                },
            };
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

    pub fn newSource(rt: *Runtime, kinds: usize, one_shot: bool) *Source {
        const s = util.create(Source);
        s.* = .{ .one_shot = one_shot };
        s.setKinds(kinds);
        rt.heap.track(&s.obj, @sizeOf(Source));
        return s;
    }

    /// Publish an event of `kind`. `payload` is the kind's field, or null if it has none.
    pub fn publish(rt: *Runtime, src: *Source, kind: u32, payload: ?Value) void {
        rt.publishHook(src, kind, payload, .none, null, 0);
    }
    pub fn publishHook(rt: *Runtime, src: *Source, kind: u32, payload: ?Value, hook: Hook, ctx: ?*anyopaque, n: usize) void {
        const ev: Event = .{ .seq = rt.seq, .payload = payload, .hook = hook, .ctx = ctx, .n = n };
        if (src.disposed) return rt.discard(ev);
        rt.seq += 1;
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

    pub fn spawn(rt: *Runtime, fi: u32, args: []const Value) *Task {
        const task = util.create(Task);
        task.* = .{ .src = .{ .role = .task, .one_shot = true } };
        task.src.setKinds(2); // Done, Error
        rt.heap.track(&task.src.obj, @sizeOf(Task));
        task.stack = Stack.init(&rt.prog.functions[fi], args);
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
            rt.unwind(&task.stack);
            rt.finishTask(task, info, .unit);
            return;
        };
        switch (status) {
            .done => {
                task.stack.deinit();
                rt.finishTask(task, null, task.result);
            },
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
        var ctx: Ctx = .{ .stack = &task.stack, .task = task };
        const status = try rt.exec(&ctx, quantum);
        if (status == .done) task.result = ctx.result;
        return status;
    }

    /// Run the deferred calls of every remaining frame, then free the stack.
    /// Their failures are secondary to the failure that is unwinding.
    fn unwind(rt: *Runtime, stack: *Stack) void {
        while (stack.frames.pop()) |popped| {
            var frame = popped;
            _ = rt.runDefers(&frame, true);
        }
        stack.deinit();
    }
    fn runDefers(rt: *Runtime, frame: *Frame, failing: bool) ?TrapInfo {
        var first: ?TrapInfo = null;
        while (frame.defers.pop()) |d| {
            defer util.gpa.free(d.args);
            const outcome = if (d.import) corelib.call(rt, &rt.prog.imports[d.index], d.args) else rt.callSync(d.index, d.args, std.math.maxInt(u64));
            if (outcome) |_| {} else |_| {
                if (first == null and !failing) first = rt.cur else rt.diagnostics.push(util.fmt("secondary failure in deferred call: {s}: {s}", .{ rt.cur.code, rt.cur.message }));
            }
        }
        frame.defers.deinit();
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
            rt.publishHook(&task.src, K.task_error, err, .observe_failure, failure, 0);
            if (task == rt.root) {
                if (!rt.stopped and rt.failure == null) rt.failure = info;
                rt.cancelAll();
            } else if (!cancelled) rt.failed.push(failure);
        } else rt.publish(&task.src, K.task_done, result);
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
    /// Take the head event of `arm`, running its consumption hook.
    fn take(arm: *const Arm) ?Value {
        const ev = arm.q.q.shift().?;
        switch (ev.hook) {
            .udp_bytes => host.udpConsumed(ev.ctx.?, ev.n),
            .observe_failure => @as(*Failure, @ptrCast(@alignCast(ev.ctx.?))).observed = true,
            else => {},
        }
        return ev.payload;
    }
    fn reevaluate(rt: *Runtime, wait: *Wait) void {
        const task = wait.task;
        if (pick(wait.arms)) |arm| {
            const chosen = arm.*;
            rt.detach(wait);
            // The parked frame resumes at the arm's target with the payload on top.
            const frames = task.stack.frames.slice();
            frames[frames.len - 1].pc = chosen.target;
            if (take(&chosen)) |payload| task.stack.push(payload);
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
        var stack = Stack.init(&rt.prog.functions[fi], args);
        var ctx: Ctx = .{ .stack = &stack, .task = null };
        const status = rt.exec(&ctx, fuel) catch |e| {
            const info = rt.cur;
            rt.unwind(&stack);
            rt.cur = info;
            return e;
        };
        if (status != .done) {
            rt.unwind(&stack);
            return rt.trap("ValidationBudget", "validation work limit exhausted", .{});
        }
        stack.deinit();
        return ctx.result;
    }

    pub fn validate(rt: *Runtime, ty: *const Ty, s: Value) Trap!bool {
        return (try rt.callSync(ty.validator, &.{s}, validation_fuel)).boolean;
    }

    fn constsOf(rt: *const Runtime, func: *const verify.Function) [*]const Value {
        const index = (@intFromPtr(func) - @intFromPtr(rt.prog.functions.ptr)) / @sizeOf(verify.Function);
        return rt.consts[index].ptr;
    }

    /// The interpreter loop. The verifier has already proved operand types,
    /// stack depth and branch targets, so the innermost frame's state is kept
    /// in locals (`pc`, `sp`, `locals`, `code`) and written back only when
    /// control leaves the frame.
    fn exec(rt: *Runtime, ctx: *Ctx, limit: u64) Trap!Status {
        const prog = rt.prog;
        const tys = prog.tys;
        const st = ctx.stack;

        var frame: *Frame = &st.frames.slice()[st.frames.len() - 1];
        var code: [*]const module.Instr = frame.func.code.ptr;
        var consts = rt.constsOf(frame.func);
        var locals: [*]Value = st.vals.ptr + frame.base;
        var sp: [*]Value = st.vals.ptr + st.sp; // one past the top operand
        var pc: u32 = frame.pc;

        // A handler that overwrites a stack slot computes its result into a
        // local first: `slot = .{ .boolean = slot.int < x }` would set the
        // union tag before reading the operand.
        var fuel = limit;
        while (fuel > 0) : (fuel -= 1) {
            const ins = code[pc];
            pc += 1;
            switch (ins.op) {
                // ---- constants and the operand stack
                .unit => {
                    sp[0] = .unit;
                    sp += 1;
                },
                .boolean => {
                    sp[0] = .{ .boolean = ins.a == 1 };
                    sp += 1;
                },
                .byte => {
                    sp[0] = .{ .byte = @intCast(ins.a) };
                    sp += 1;
                },
                .int, .string, .bytes => {
                    sp[0] = consts[ins.a];
                    sp += 1;
                },
                .get => {
                    sp[0] = locals[ins.a];
                    sp += 1;
                },
                .set => {
                    sp -= 1;
                    locals[ins.a] = sp[0];
                },
                .drop => sp -= 1,
                .dup => {
                    sp[0] = (sp - 1)[0];
                    sp += 1;
                },
                .swap => std.mem.swap(Value, &(sp - 1)[0], &(sp - 2)[0]),

                // ---- Int arithmetic and Bool negation
                .iadd => {
                    sp -= 1;
                    const r = @addWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0] = .{ .int = r[0] };
                },
                .isub => {
                    sp -= 1;
                    const r = @subWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0] = .{ .int = r[0] };
                },
                .imul => {
                    sp -= 1;
                    const r = @mulWithOverflow((sp - 1)[0].int, sp[0].int);
                    if (r[1] != 0) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0] = .{ .int = r[0] };
                },
                .idiv => {
                    sp -= 1;
                    const a = (sp - 1)[0].int;
                    const b = sp[0].int;
                    if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                    if (b == -1 and a == std.math.minInt(i64)) return rt.trap("Overflow", "integer overflow", .{});
                    (sp - 1)[0] = .{ .int = @divTrunc(a, b) };
                },
                .irem => {
                    sp -= 1;
                    const a = (sp - 1)[0].int;
                    const b = sp[0].int;
                    if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                    (sp - 1)[0] = .{ .int = if (b == -1) 0 else @rem(a, b) };
                },
                .not => {
                    const r = !(sp - 1)[0].boolean;
                    (sp - 1)[0] = .{ .boolean = r };
                },

                // ---- ordered comparison
                .ilt => {
                    sp -= 1;
                    const r = (sp - 1)[0].int < sp[0].int;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .igt => {
                    sp -= 1;
                    const r = (sp - 1)[0].int > sp[0].int;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .ile => {
                    sp -= 1;
                    const r = (sp - 1)[0].int <= sp[0].int;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .ige => {
                    sp -= 1;
                    const r = (sp - 1)[0].int >= sp[0].int;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .blt => {
                    sp -= 1;
                    const r = (sp - 1)[0].byte < sp[0].byte;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .bgt => {
                    sp -= 1;
                    const r = (sp - 1)[0].byte > sp[0].byte;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .ble => {
                    sp -= 1;
                    const r = (sp - 1)[0].byte <= sp[0].byte;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .bge => {
                    sp -= 1;
                    const r = (sp - 1)[0].byte >= sp[0].byte;
                    (sp - 1)[0] = .{ .boolean = r };
                },

                // ---- equality
                .eq_int => {
                    sp -= 1;
                    const r = (sp - 1)[0].int == sp[0].int;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .eq_bool => {
                    sp -= 1;
                    const r = (sp - 1)[0].boolean == sp[0].boolean;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .eq_byte => {
                    sp -= 1;
                    const r = (sp - 1)[0].byte == sp[0].byte;
                    (sp - 1)[0] = .{ .boolean = r };
                },
                .eq_bytes => {
                    sp -= 1;
                    const r = std.mem.eql(u8, (sp - 1)[0].blob(), sp[0].blob());
                    (sp - 1)[0] = .{ .boolean = r };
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
                    const v = (sp - 1)[0].variant();
                    const fields = v.fields();
                    sp -= 1;
                    @memcpy(sp[0..fields.len], fields);
                    sp += fields.len;
                    pc = frame.func.tables[ins.b][v.tag];
                },

                // ---- aggregates
                .record => {
                    const n = tys[ins.a].items.len;
                    sp -= n;
                    const made = rt.heap.array(sp[0..n]);
                    sp[0] = made;
                    sp += 1;
                },
                .field => {
                    const item = (sp - 1)[0].array()[ins.b];
                    (sp - 1)[0] = item;
                },
                .case => {
                    const n = tys[ins.a].cases[ins.b].fields.len;
                    sp -= n;
                    const made = rt.heap.variant(ins.b, sp[0..n]);
                    sp[0] = made;
                    sp += 1;
                },
                .list_len => {
                    const n = (sp - 1)[0].array().len;
                    (sp - 1)[0] = .{ .int = @intCast(n) };
                },
                .list_at => {
                    sp -= 1;
                    const index = sp[0].int;
                    const items = (sp - 1)[0].array();
                    if (index < 0 or index >= items.len) return rt.trap("IndexOutOfRange", "list index {d} is out of range for length {d}", .{ index, items.len });
                    const item = items[@intCast(index)];
                    (sp - 1)[0] = item;
                },

                // ---- refinements and codecs
                .refine => {
                    const s = (sp - 1)[0]; // stays on the stack while the validator runs
                    const refined = if (try rt.validate(tys[ins.a], s)) rt.heap.some(s) else rt.heap.none();
                    (sp - 1)[0] = refined;
                },
                .base => {}, // a refinement is represented by its base string
                .encode => {
                    const packet = try wire.encode(rt, tys[ins.a], (sp - 1)[0]);
                    (sp - 1)[0] = packet;
                },
                .encode_json => {
                    const packet = try json.encode(rt, tys[ins.a], (sp - 1)[0]);
                    (sp - 1)[0] = packet;
                },
                .decode => {
                    const result = try wire.decode(rt, tys[ins.a], (sp - 1)[0].blob());
                    (sp - 1)[0] = result;
                },
                .decode_json => {
                    const result = try json.decode(rt, tys[ins.a], (sp - 1)[0].blob());
                    (sp - 1)[0] = result;
                },

                // ---- calls, tasks and waits
                .call => {
                    if (st.frames.len() >= call_depth) return rt.trap("StackOverflow", "call depth limit exceeded", .{});
                    frame.pc = pc;
                    st.sp = sp - st.vals.ptr;
                    st.enter(&prog.functions[ins.a]); // may move both the frame list and the value array
                    frame = &st.frames.slice()[st.frames.len() - 1];
                    code = frame.func.code.ptr;
                    consts = rt.constsOf(frame.func);
                    locals = st.vals.ptr + frame.base;
                    sp = st.vals.ptr + st.sp;
                    pc = 0;
                },
                .spawn => {
                    const n = prog.functions[ins.a].params.len;
                    sp -= n;
                    const task = rt.spawn(ins.a, sp[0..n]);
                    sp[0] = task.src.val();
                    sp += 1;
                },
                .ret => {
                    const result = (sp - 1)[0];
                    var finished = st.frames.pop().?;
                    st.sp = finished.base;
                    if (rt.runDefers(&finished, false)) |info| {
                        rt.cur = info;
                        return error.Trap;
                    }
                    if (st.frames.len() == 0) {
                        ctx.result = result;
                        return .done;
                    }
                    // The result lands where the callee's arguments were.
                    frame = &st.frames.slice()[st.frames.len() - 1];
                    code = frame.func.code.ptr;
                    consts = rt.constsOf(frame.func);
                    locals = st.vals.ptr + frame.base;
                    sp = st.vals.ptr + st.sp;
                    pc = frame.pc;
                    sp[0] = result;
                    sp += 1;
                },
                .fail => return rt.trap("Fail", "{s}", .{(sp - 1)[0].blob()}),
                .defer_fn => {
                    const n = prog.functions[ins.a].params.len;
                    sp -= n;
                    frame.defers.push(.{ .import = false, .index = ins.a, .args = util.dupe(Value, sp[0..n]) });
                },
                .defer_import => {
                    const n = prog.imports[ins.a].params.len;
                    sp -= n;
                    frame.defers.push(.{ .import = true, .index = ins.a, .args = util.dupe(Value, sp[0..n]) });
                },
                .cancel => {
                    rt.cancel(Task.of((sp - 1)[0]));
                    (sp - 1)[0] = .unit;
                },
                .uv, .native => {
                    const imp = &prog.imports[ins.a];
                    const n = imp.params.len;
                    sp -= n;
                    const result = try corelib.call(rt, imp, sp[0..n]);
                    sp[0] = result;
                    sp += 1;
                },
                .wait_event => {
                    const task = ctx.task.?;
                    const specs = frame.func.waits[ins.a];
                    const arms = util.alloc(Arm, specs.len);
                    errdefer util.gpa.free(arms);
                    // Validate every arm before touching any queue or registration.
                    for (specs, 0..) |spec, i| {
                        const src = Source.of(locals[spec.local]);
                        if (src.disposed) return rt.trap("ClosedSource", "wait on a disposed source (local {d})", .{spec.local});
                        const q = &src.kinds[spec.kind];
                        for (arms[0..i]) |prev| if (prev.q == q) return rt.trap("DuplicateArm", "two arms name the same source and kind (local {d})", .{spec.local});
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for this kind on the source in local {d}", .{spec.local});
                        arms[i] = .{ .q = q, .target = spec.target };
                    }
                    if (pick(arms)) |arm| {
                        // Even an already-ready wait yields before its target runs.
                        if (take(arm)) |payload| {
                            sp[0] = payload;
                            sp += 1;
                        }
                        frame.pc = arm.target;
                        st.sp = sp - st.vals.ptr;
                        util.gpa.free(arms);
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
                    st.sp = sp - st.vals.ptr; // the chosen arm's field, if any, is pushed here on wake-up
                    return .park;
                },
                _ => unreachable, // rejected by the verifier
            }
        }
        frame.pc = pc;
        st.sp = sp - st.vals.ptr;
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
            .array => for (@as(*value.Array, @fieldParentPtr("obj", obj)).items()) |v| markValue(&gray, v),
            .variant => for (@as(*value.Variant, @fieldParentPtr("obj", obj)).fields()) |v| markValue(&gray, v),
            .map => for (@as(*value.MapObj, @fieldParentPtr("obj", obj)).entries.values()) |e| {
                markValue(&gray, e.key);
                markValue(&gray, e.val);
            },
            .source => {
                const src: *Source = @fieldParentPtr("obj", obj);
                for (src.kinds) |*k| for (k.q.items()) |ev| if (ev.payload) |v| markValue(&gray, v);
                switch (src.role) {
                    .plain => {},
                    .task => {
                        const task: *Task = @fieldParentPtr("src", src);
                        markValue(&gray, task.result);
                        for (task.stack.vals[0..task.stack.sp]) |v| markValue(&gray, v);
                        for (task.stack.frames.slice()) |f| {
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
            .blob => value.Heap.blobSize(@as(*value.Blob, @fieldParentPtr("obj", obj)).len),
            .array => value.Heap.arraySize(@as(*value.Array, @fieldParentPtr("obj", obj)).len),
            .variant => value.Heap.variantSize(@as(*value.Variant, @fieldParentPtr("obj", obj)).len),
            .map => @sizeOf(value.MapObj) + @as(*value.MapObj, @fieldParentPtr("obj", obj)).entries.count() * 64,
            .source => @sizeOf(Task),
        };
    }
    fn freeObj(rt: *Runtime, obj: *Obj) void {
        switch (obj.kind) {
            .blob => rt.heap.free(@as(*value.Blob, @fieldParentPtr("obj", obj)), sizeOf(obj)),
            .array => rt.heap.free(@as(*value.Array, @fieldParentPtr("obj", obj)), sizeOf(obj)),
            .variant => rt.heap.free(@as(*value.Variant, @fieldParentPtr("obj", obj)), sizeOf(obj)),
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
                        task.stack.deinit();
                        util.gpa.destroy(task);
                    },
                    .handle => host.Handle.destroy(@fieldParentPtr("src", src)),
                }
            },
        }
    }
};
