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
const map = @import("map.zig");
const lower = @import("lower.zig");
const jit = @import("jit.zig");
const wire = @import("wire.zig");
const json = @import("json.zig");
const corelib = @import("corelib.zig");
const host = if (@import("builtin").cpu.arch.isWasm()) @import("host_wasm.zig") else @import("host.zig");

const Ty = types.Ty;
const Value = value.Value;
const Obj = value.Obj;
const Ins = lower.Ins;
const K = cat.K;

pub const Trap = error{Trap};

/// For UVSTACK_GC_TRACE. A page has nowhere to print it, and it would bring a good part of the standard library.
fn tell(comptime f: []const u8, args: anytype) void {
    if (!@import("builtin").cpu.arch.isWasm()) std.debug.print(f, args);
}

const quantum = 10_000; // fuel per dispatch: about as many guest instructions
const call_cost = jit.call_cost;
const turn_dispatches = 256; // task dispatches per loop iteration
const validation_fuel = 5_000_000; // fuel per refinement validation
const call_depth = 10_000;
/// A minor collection is due after this many bytes, or a quarter of what is in
/// use if that is more.
const gc_step = 4 << 20;
/// What large blobs take makes one due sooner, since marking goes past them and what they leave is used
/// again at once: few enough to stay in the processor's cache.
const gc_blobs = 1 << 20;
/// The first collection, with nothing to go by, is due after this many.
const gc_first = 16 << 20;
/// Until there has been a collection of its kind, one is taken to mark an object for each of this
/// many bytes that make it due.
const gc_guess = 64;
/// How much faster to mark than would finish just as the next collection is due. What is made while
/// one marks survives it, and has to be marked too, so there is less to do for one that is soon over.
const gc_pace = 4;
/// But never more than this many objects in a turn, which takes a few milliseconds.
const gc_most = 48 << 10;
/// A major one is due once minor ones have found twice as much in use as the
/// last major one did: at least `old_step` more, and at most `gc_extra`, so
/// that a large heap does not fill with old garbage.
const old_step = 8 << 20;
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

pub const Frame = struct {
    code: *const lower.Code,
    pc: u32 = 0,
    /// This frame's first scalar slot and first reference slot.
    sbase: usize,
    rbase: usize,

    inline fn at(frame: *const Frame, ip: [*]const Ins) u32 {
        return @intCast(ip - frame.code.ins.ptr);
    }
    /// The place in the body of what the frame is doing, for cleanup ranges.
    fn place(frame: *const Frame) u32 {
        return frame.code.places[frame.pc].at;
    }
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
    /// Enter `code`, whose arguments are its first slots, at the two bases.
    inline fn enter(st: *Stack, code: *const lower.Code, sbase: usize, rbase: usize) void {
        if (sbase + code.scalars > st.s.len or rbase + code.refs > st.r.len) {
            // What is there to move ends with the arguments.
            st.sp = sbase + code.func.scalar_params;
            st.rp = rbase + code.func.ref_params;
            st.ensure(sbase + code.scalars, rbase + code.refs);
        }
        st.frames.push(.{ .code = code, .sbase = sbase, .rbase = rbase });
    }
    inline fn top(st: *Stack) *Frame {
        const frames = st.frames.slice();
        return &frames.ptr[frames.len - 1];
    }
    /// Say that the innermost frame has nothing but its locals.
    fn settle(st: *Stack, frame: *const Frame) void {
        st.sp = frame.sbase + frame.code.func.scalar_locals;
        st.rp = frame.rbase + frame.code.func.ref_locals;
    }
    /// The task's slice ends with the innermost frame about to run `ip`.
    fn leave(st: *Stack, frame: *Frame, ip: [*]const Ins) Status {
        frame.pc = frame.at(ip);
        st.settle(frame);
        const depth = frame.code.func.depths[frame.code.place(frame.pc, false)];
        st.sp += depth.s;
        st.rp += depth.r;
        return .yield;
    }
    fn init(code: *const lower.Code, scalars: []const Value, refs: []const Value) Stack {
        var st: Stack = .{};
        st.reserve(code.func);
        @memcpy(st.s[0..scalars.len], scalars);
        @memcpy(st.r[0..refs.len], refs);
        st.enter(code, 0, 0);
        st.settle(st.top());
        return st;
    }
    /// Like `init`, with the arguments in declaration order.
    fn initOrdered(code: *const lower.Code, args: []const Value) Stack {
        var st: Stack = .{};
        st.reserve(code.func);
        for (code.func.params, args) |t, v| st.push(v, t.isRef());
        st.enter(code, 0, 0);
        st.settle(st.top());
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

/// Fill `dst` from the slots that an instruction lists.
inline fn gather(dst: []Value, slots: []const u32, s: [*]const Value, r: [*]const Value) void {
    @setRuntimeSafety(false);
    for (dst, slots[0..dst.len]) |*v, slot| v.* = if (slot & lower.ref_bit != 0) r[slot & ~lower.ref_bit] else s[slot];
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
    /// No collection has started since it was made.
    young: bool = true,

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
    /// Each function as it runs, and its constants.
    codes: []lower.Code = &.{},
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
    /// While a turn runs tasks: files with an operation to start once it has.
    turning: bool = false,
    files_due: util.Vec(*host.Handle) = .{},
    root: ?*Task = null,
    failure: ?TrapInfo = null,
    failed: util.Vec(*Failure) = .{},
    diagnostics: util.Vec([]const u8) = .{},
    stopped: bool = false,
    finishing: bool = false,
    /// The trap being propagated while `error.Trap` unwinds.
    cur: TrapInfo = .{ .code = "", .message = "" },
    /// Bytes allocated that make a collection due.
    gc_threshold: usize = gc_first,
    /// How much the last collection left in use, and how much makes a major one due.
    in_use: usize = 0,
    major_at: usize = old_step,
    /// Handles created since the last major collection, and how many trigger the next.
    handles_new: usize = 0,
    handle_threshold: usize = handle_step,
    gc_stress: bool = false,
    /// Machine code, if this runtime makes it.
    jit: ?*jit.Machine = null,
    gc_trace: bool = false,
    /// The large objects the last collection left to sweep: the marked ones survive.
    sweeping: util.Vec(*Obj) = .{},
    /// After a major collection, the old ones too.
    sweeping_old: util.Vec(*Obj) = .{},
    /// The collection under way.
    gc: Cycle = .{},
    /// Where marking's walks of the task and handle lists stand; whatever
    /// unlinks a task or handle moves these past it.
    task_cursor: ?*Task = null,
    handle_cursor: ?*host.Handle = null,
    /// Marked tasks that have run since: traced again when marking ends.
    /// So are, when the next minor collection starts, old sources that have published between collections.
    retrace: util.Vec(*Obj) = .{},
    /// How many objects and list entries the last minor and the last major
    /// collection went through.
    gc_work: [2]usize = .{ 0, 0 },
    cycles: usize = 0,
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
        lower.plan(prog);
        // Constants are materialized once; string and byte constants stay pinned.
        rt.codes = util.alloc(lower.Code, prog.functions.len);
        for (prog.functions, rt.codes) |*f, *code| {
            const consts = util.alloc(Value, f.consts.len);
            for (f.consts, consts) |c, *slot| switch (c) {
                .int => |n| slot.* = .{ .int = n },
                .string, .bytes => |data| {
                    slot.* = rt.heap.bytes(data);
                    rt.heap.pin(slot.obj);
                },
            };
            code.* = .{ .func = f, .consts = consts, .scalars = f.scalar_locals + f.max_s, .refs = f.ref_locals + f.max_r };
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
        // The program soon takes most of what is published, and lets go of it. So between collections it
        // isn't marked: the next one looks at what is still in the queue.
        if (ev.payload) |v| if (!ev.scalar) if (rt.heap.color == .white) rt.lookAgain(&src.obj) else rt.heap.shade(&src.obj, v.obj);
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
        task.stack = Stack.init(rt.codeOf(fi), scalars, refs);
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
        // A minor one also makes way for the major one that handles call for.
        const g = &rt.gc;
        if (g.phase == .idle) {
            // Waiting longer for the first saves marking, and large blobs take next to none.
            const due = rt.heap.recent > rt.gc_threshold or rt.heap.recent_blobs > @max(gc_blobs, @min(rt.in_use / 4, gc_step)) or rt.handles_new > rt.handle_threshold;
            // A dropped handle may be old, so handles call for a major one, and
            // minor ones leave the count alone.
            // The first finds nothing marked, which is what makes one major.
            // Under stress, one in four is.
            const major = rt.cycles == 0 or rt.in_use > rt.major_at or rt.handles_new > rt.handle_threshold or (rt.gc_stress and rt.cycles % 4 == 0);
            if (due or (rt.gc_stress and rt.ready.count() > 0)) {
                rt.heap.recent_blobs = 0;
                rt.startCycle(major);
            }
        } else if (rt.heap.recent - g.recent0 > rt.gc_threshold or rt.handles_new - g.handles0 > rt.handle_threshold / 2 or
            (!g.major and rt.handles_new > rt.handle_threshold))
        {
            g.forced = true;
            rt.collect();
        }
        if (rt.gc_stress and g.phase != .closing) rt.checkEdges();
        // Under stress, mark one object or list entry per turn, besides what
        // allocation calls for, and sweep 16, so the program runs against a
        // collection and a sweep half done.
        const owed = rt.assist();
        // A minor collection has little to do, and what is made before it ends
        // survives it, so it gets all of a slice's time.
        rt.collectStep((if (rt.gc_stress) @as(usize, 1) else if (g.major) collect_step else std.math.maxInt(usize) - owed) + owed, owed);
        rt.sweep(if (rt.gc_stress) 16 else sweep_step);
        // The turn ends early once it has allocated a quarter of what makes
        // a collection due, however few instructions that took: a loop that
        // copies a long list allocates the list's size on every pass.
        // While a collection marks, turns are shorter, and so are its slices.
        rt.heap.pause_at = rt.heap.recent + (if (g.phase == .marking) gc_step else rt.gc_threshold) / 4;
        rt.turning = true;
        var budget: usize = turn_dispatches;
        while (budget > 0) : (budget -= 1) {
            const task = rt.ready.shift() orelse break;
            rt.dispatch(task);
            if (rt.heap.recent > rt.heap.pause_at) break;
        }
        rt.turning = false;
        // If all that the program waits for is one file operation, there's no use in doing it elsewhere.
        const alone = rt.ready.count() == 0 and rt.producers == 1;
        for (rt.files_due.slice()) |file| file.startDue(alone);
        rt.files_due.clear();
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
        rt.startCycle(true);
        rt.gc.quiet = true;
        rt.heap.trimBlocks(0);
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
    /// the next instruction of a preempted one, and a caller's its call.
    fn unwindFrames(rt: *Runtime, st: *Stack) bool {
        while (st.frames.len() > 0) {
            const frame = st.top();
            if (verify.cleanupAt(frame.code.func.cleanups, frame.place())) |i| {
                frame.pc = frame.code.handlers[i];
                st.settle(frame);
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
        for (frames) |*f| if (verify.inRange(f.code.func.masked, f.place())) return true;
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
        var stack = Stack.initOrdered(rt.codeOf(fi), args);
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

    /// The interpreter loop, over the register code that `lower` makes of a
    /// function. The verifier has already proved types, stack depths and
    /// branch targets, so no handler inspects a value to find out what it is.
    ///
    /// `s` and `r` are the scalar and reference slots of the innermost frame,
    /// and `ip` its next instruction: they are written back only when control
    /// leaves the frame. Fuel is spent by loops and calls, so there, and at a
    /// wait, is where a task can be interrupted.
    fn run(rt: *Runtime, st: *Stack, running: ?*Task, fuel: *u64) Trap!Status {
        @setRuntimeSafety(false);

        var frame = st.top();
        var s: [*]Value = undefined;
        var r: [*]Value = undefined;
        var ip: [*]const Ins = undefined;
        // A trap leaves the innermost frame at the instruction that raised it.
        errdefer frame.pc = frame.at(ip);

        // Machine code first, where there is some, for as long as it can go on.
        hop: while (true) {
            const went: Runtime.Went = if (frame.code.native != null) rt.machineCode(st, fuel) else .go;
            if (went == .done) return .{ .done = went.done };
            frame = st.top();
            s = st.s.ptr + frame.sbase;
            r = st.r.ptr + frame.rbase;
            ip = frame.code.ins.ptr + frame.pc;
            switch (went) {
                .trap => return error.Trap,
                .yield => return st.leave(frame, ip),
                else => {},
            }
            sw: switch (ip[0].op) {
                .ext => unreachable,
                .mov => {
                    s[ip[0].a] = s[ip[0].b];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .movr => {
                    r[ip[0].a] = r[ip[0].b];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .loadi => {
                    s[ip[0].a] = .{ .int = ip[0].int() };
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .loadr => {
                    r[ip[0].a] = frame.code.consts[ip[0].b];
                    ip += 1;
                    continue :sw ip[0].op;
                },

                // ---- Int arithmetic and Bool negation
                .add => {
                    const x = @addWithOverflow(s[ip[0].b].int, s[ip[0].c].int);
                    if (x[1] != 0) return rt.overflow();
                    s[ip[0].a].int = x[0];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .addi => {
                    const x = @addWithOverflow(s[ip[0].b].int, Ins.small(ip[0].c));
                    if (x[1] != 0) return rt.overflow();
                    s[ip[0].a].int = x[0];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .sub => {
                    const x = @subWithOverflow(s[ip[0].b].int, s[ip[0].c].int);
                    if (x[1] != 0) return rt.overflow();
                    s[ip[0].a].int = x[0];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .mul => {
                    const x = @mulWithOverflow(s[ip[0].b].int, s[ip[0].c].int);
                    if (x[1] != 0) return rt.overflow();
                    s[ip[0].a].int = x[0];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .lowb => {
                    s[ip[0].a].int = s[ip[0].b].int & 0xff;
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .not => {
                    s[ip[0].a].int = s[ip[0].b].int ^ 1;
                    ip += 1;
                    continue :sw ip[0].op;
                },

                // ---- comparison
                .lt => {
                    s[ip[0].a] = Value.of(s[ip[0].b].int < s[ip[0].c].int);
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .le => {
                    s[ip[0].a] = Value.of(s[ip[0].b].int <= s[ip[0].c].int);
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .eq => {
                    s[ip[0].a] = Value.of(s[ip[0].b].int == s[ip[0].c].int);
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .is => {
                    s[ip[0].a] = Value.of(r[ip[0].b].variant().tag == ip[0].c);
                    ip += 1;
                    continue :sw ip[0].op;
                },

                // ---- control
                .jmp => {
                    ip = frame.code.ins.ptr + ip[0].a;
                    continue :sw ip[0].op;
                },
                inline .loop_lt, .loop_len, .loop_gt => |op| {
                    const x = @addWithOverflow(s[ip[0].a].int, Ins.small(ip[0].c));
                    if (x[1] != 0) return rt.overflow();
                    s[ip[0].a].int = x[0];
                    const more = switch (op) {
                        .loop_lt => x[0] < s[ip[0].b].int,
                        .loop_len => x[0] < r[ip[0].b].array().len,
                        else => x[0] > Ins.small(ip[0].b),
                    };
                    if (!more) {
                        ip = frame.code.ins.ptr + ip[1].c;
                        continue :sw ip[0].op;
                    }
                    const cost = ip[1].b;
                    const head = frame.code.ins.ptr + ip[1].a;
                    if (fuel.* <= cost) return st.leave(frame, head);
                    fuel.* -= cost;
                    ip = head + 1; // the test there has been done
                    continue :sw ip[0].op;
                },
                .loop => {
                    const cost = ip[0].b;
                    ip = frame.code.ins.ptr + ip[0].a;
                    if (fuel.* <= cost) return st.leave(frame, ip);
                    fuel.* -= cost;
                    continue :sw ip[0].op;
                },
                inline .jlt, .jle, .jeq, .jne => |op| {
                    const a = s[ip[0].a].int;
                    const b = s[ip[0].b].int;
                    ip = if (switch (op) {
                        .jlt => a < b,
                        .jle => a <= b,
                        .jeq => a == b,
                        else => a != b,
                    }) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                inline .jlti, .jlei, .jgti, .jgei, .jeqi, .jnei => |op| {
                    const a = s[ip[0].a].int;
                    const b = Ins.small(ip[0].b);
                    ip = if (switch (op) {
                        .jlti => a < b,
                        .jlei => a <= b,
                        .jgti => a > b,
                        .jgei => a >= b,
                        .jeqi => a == b,
                        else => a != b,
                    }) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                .jgelen => {
                    ip = if (s[ip[0].a].int >= r[ip[0].b].array().len) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                inline .jis, .jisnt => |op| {
                    ip = if ((r[ip[0].a].variant().tag == ip[0].b) == (op == .jis)) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                inline .jempty, .jfull => |op| {
                    ip = if ((r[ip[0].a].blob().len == 0) == (op == .jempty)) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                .@"switch" => {
                    ip = frame.code.ins.ptr + frame.code.targets[ip[0].b + r[ip[0].a].variant().tag];
                    continue :sw ip[0].op;
                },
                .switchi => {
                    ip = frame.code.ins.ptr + frame.code.targets[ip[0].b + @as(usize, @intCast(s[ip[0].a].int))];
                    continue :sw ip[0].op;
                },
                .search => {
                    const case: u32 = if (ip[0].d != 0) @intCast(s[ip[0].a].int) else r[ip[0].a].variant().tag;
                    const listed = frame.code.args[ip[0].c + 1 ..][0..frame.code.args[ip[0].c]];
                    ip = frame.code.ins.ptr + frame.code.targets[ip[0].b + lower.search(listed, case)];
                    continue :sw ip[0].op;
                },
                .part => {
                    s[ip[0].a] = r[ip[0].b].variant().fields()[ip[0].c];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .partr => {
                    r[ip[0].a] = r[ip[0].b].variant().fields()[ip[0].c];
                    ip += 1;
                    continue :sw ip[0].op;
                },

                // ---- aggregates
                .field => {
                    s[ip[0].a] = r[ip[0].b].array()[ip[0].c];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .fieldr => {
                    r[ip[0].a] = r[ip[0].b].array()[ip[0].c];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .put => {
                    r[ip[0].a].array()[ip[0].c] = s[ip[0].b];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .list_len => {
                    s[ip[0].a] = .{ .int = @intCast(r[ip[0].b].array().len) };
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .list_at => {
                    const items = r[ip[0].b].array();
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i >= items.len) return rt.outOfRange(@bitCast(i), items.len);
                    s[ip[0].a] = items[@intCast(i)];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .list_atr => {
                    const items = r[ip[0].b].array();
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i >= items.len) return rt.outOfRange(@bitCast(i), items.len);
                    r[ip[0].a] = items[@intCast(i)];
                    ip += 1;
                    continue :sw ip[0].op;
                },

                // ---- refinements and codecs

                // ---- calls, tasks and waits
                .call => {
                    if (fuel.* <= call_cost) return st.leave(frame, ip);
                    fuel.* -= call_cost;
                    if (st.frames.len() >= call_depth) return rt.trap("StackOverflow", "call depth limit exceeded", .{});
                    frame.pc = frame.at(ip); // a caller stands at its call
                    const callee = rt.codeOf(ip[0].a);
                    // Its arguments are in place: they are its first locals.
                    st.enter(callee, frame.sbase + ip[0].c, frame.rbase + ip[1].a);
                    frame = st.top();
                    s = st.s.ptr + frame.sbase;
                    r = st.r.ptr + frame.rbase;
                    ip = callee.ins.ptr;
                    if (callee.native != null) continue :hop;
                    continue :sw ip[0].op;
                },
                inline .ret, .retr, .reti => |op| {
                    const result: Value = switch (op) {
                        .ret => s[ip[0].a],
                        .retr => r[ip[0].a],
                        else => .{ .int = Ins.small(ip[0].a) },
                    };
                    _ = st.frames.pop();
                    if (st.frames.len() == 0) return .{ .done = result };
                    frame = st.top();
                    s = st.s.ptr + frame.sbase;
                    r = st.r.ptr + frame.rbase;
                    ip = frame.code.ins.ptr + frame.pc;
                    (if (op == .retr) r else s)[ip[0].b] = result;
                    ip += 2;
                    if (frame.code.native != null) {
                        frame.pc = frame.at(ip);
                        continue :hop;
                    }
                    continue :sw ip[0].op;
                },
                .fail => return rt.trap("Fail", "{s}", .{r[ip[0].a].blob()}),
                .@"resume" => {
                    frame.pc = frame.at(ip);
                    return .unwind;
                },
                .wait => {
                    const task = running.?;
                    const specs = frame.code.waits[ip[0].a];
                    const arms = util.alloc(Arm, specs.len);
                    errdefer util.gpa.free(arms);
                    // Validate every arm before touching any queue or registration.
                    for (specs, 0..) |spec, i| {
                        const src = Source.of(r[spec.local]);
                        if (src.disposed) return rt.trap("ClosedSource", "wait on a disposed source", .{});
                        const q = &src.kinds[spec.kind];
                        for (arms[0..i]) |prev| if (prev.q == q) return rt.trap("DuplicateArm", "two arms name the same source and kind", .{});
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for this kind on the same source", .{});
                        arms[i] = .{ .q = q, .target = spec.target };
                    }
                    st.settle(frame);
                    frame.pc = frame.at(ip); // parked at the wait itself, for unwinding
                    return rt.waitOn(st, task, arms);
                },
                .await => {
                    // Submit a UV operation and wait for whichever event its request publishes.
                    const task = running.?;
                    const imp = &rt.prog.imports[ip[0].a];
                    const slots = frame.code.args[ip[0].c..];
                    var few: [8]Value = undefined;
                    const args = if (slots[0] <= few.len) few[0..slots[0]] else util.alloc(Value, slots[0]);
                    defer if (args.len > few.len) util.gpa.free(args);
                    gather(args, slots[1..], s, r);
                    const src = Source.of(try corelib.call(rt, imp, args));
                    const targets = frame.code.targets[ip[0].b..][0..src.kinds.len];
                    const arms = util.alloc(Arm, targets.len);
                    errdefer util.gpa.free(arms);
                    for (targets, arms, src.kinds) |target, *arm, *q| {
                        if (q.waiter != null) return rt.trap("WaitConflict", "another task already waits for this kind on the same source", .{});
                        arm.* = .{ .q = q, .target = target };
                    }
                    st.settle(frame);
                    task.awaiting = src; // no local holds the request, so the task keeps it alive
                    frame.pc = frame.at(ip); // parked at the wait itself, for unwinding
                    return rt.waitOn(st, task, arms);
                },

                // ---- the library's most frequent operations
                .bytes_len => {
                    s[ip[0].a] = .{ .int = @intCast(r[ip[0].b].blob().len) };
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .map_len => {
                    s[ip[0].a] = .{ .int = @intCast(r[ip[0].b].map().len) };
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .array_at => {
                    const items = r[ip[0].b].map().items().?;
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i >= items.len) return rt.outOfRange(@bitCast(i), items.len);
                    s[ip[0].a] = items[@intCast(i)];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .array_atr => {
                    const items = r[ip[0].b].map().items().?;
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i >= items.len) return rt.outOfRange(@bitCast(i), items.len);
                    r[ip[0].a] = items[@intCast(i)];
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .bytes_at => {
                    const data = r[ip[0].b].blob();
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i >= data.len) return rt.outOfRange(@bitCast(i), data.len);
                    s[ip[0].a] = Value.of(data[@intCast(i)]);
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .bytes_get_to => {
                    const data = r[ip[0].b].blob();
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i < data.len) {
                        s[ip[0].a] = Value.of(data[@intCast(i)]);
                        ip = frame.code.ins.ptr + ip[1].a;
                    } else ip = frame.code.ins.ptr + ip[1].b;
                    continue :sw ip[0].op;
                },
                .list_get_to => {
                    const how: lower.Keyed = @bitCast(ip[0].d);
                    const items = r[ip[0].b].array();
                    const i: u64 = @bitCast(s[ip[0].c].int);
                    if (i < items.len) {
                        if (how.ref) r[ip[0].a] = items[@intCast(i)] else s[ip[0].a] = items[@intCast(i)];
                        ip = frame.code.ins.ptr + ip[1].a;
                    } else ip = frame.code.ins.ptr + ip[1].b;
                    continue :sw ip[0].op;
                },
                // ---- what `perform` does
                inline .div, .rem, .eqs, .record, .case, .empty, .putr, .list_new, .refine, .encode, .encode_json, .decode, .decode_json, .cancel, .native, .map_get, .map_set, .set_has, .set_add, .array_set, .array_push, .bytes_get, .list_get => |op| {
                    _ = try rt.perform(op, frame.code, s, r, ip);
                    ip += 1;
                    continue :sw ip[0].op;
                },
                .spawn => {
                    _ = try rt.perform(.spawn, frame.code, s, r, ip);
                    ip += 2;
                    continue :sw ip[0].op;
                },
                inline .jeqs, .jnes, .jeqk, .jnek => |op| {
                    ip = if (try rt.perform(op, frame.code, s, r, ip)) frame.code.ins.ptr + ip[0].c else ip + 1;
                    continue :sw ip[0].op;
                },
                .map_get_to => {
                    ip = frame.code.ins.ptr + if (try rt.perform(.map_get_to, frame.code, s, r, ip)) ip[1].a else ip[1].b;
                    continue :sw ip[0].op;
                },
            }
        }
    }
    const Went = union(enum) { go, trap, yield, done: Value };
    /// Run machine code from where the innermost frame is, through every return to a frame that has
    /// some. It ends with the innermost frame at an instruction for the interpreter.
    fn machineCode(rt: *Runtime, st: *Stack, fuel: *u64) Went {
        const m = rt.jit.?;
        while (true) {
            const frame = st.top();
            const code = frame.code;
            const native = if (code.native) |*n| n else return .go;
            const at = native.entries[frame.pc];
            if (at == 0) return .go;
            var cx: jit.Context = .{
                .limit = 0 -% (call_depth - st.frames.len() + 1) * jit.Machine.step,
                .s_end = @intFromPtr(st.s.ptr + st.s.len),
                .r_end = @intFromPtr(st.r.ptr + st.r.len),
                .rt = rt,
                .st = st,
                .heap = &rt.heap,
            };
            const why = m.trampoline(&cx, st.s.ptr + frame.sbase, st.r.ptr + frame.rbase, fuel, @intFromPtr(m.memory.ptr) + native.base + at, m.table.ptr, @intFromBool(native.framed));
            switch (@as(jit.Status, @fromBackingInt(@intCast(why)))) {
                .returned => {
                    _ = st.frames.pop();
                    if (st.frames.len() == 0) return .{ .done = cx.result };
                    const caller = st.top();
                    const to = caller.code.ins[caller.pc].b;
                    if (code.func.result.isRef()) st.r[caller.rbase + to] = cx.result else st.s[caller.sbase + to] = cx.result;
                    caller.pc += 2;
                },
                .go => return .go,
                .trap => return .trap,
                .yield => return .yield,
                .enter => {
                    const callee = st.top();
                    if (callee.code.ins.len == 0) rt.prepare((callee.code - rt.codes.ptr));
                    if (callee.sbase + callee.code.scalars > st.s.len or callee.rbase + callee.code.refs > st.r.len) {
                        st.sp = callee.sbase + callee.code.func.scalar_params;
                        st.rp = callee.rbase + callee.code.func.ref_params;
                        st.ensure(callee.sbase + callee.code.scalars, callee.rbase + callee.code.refs);
                    }
                },
            }
        }
    }
    /// Machine code has left off: make frames of the calls it is in, from the return addresses
    /// on the machine's stack.
    fn rebuild(cx: *jit.Context, why: u64) callconv(.c) u64 {
        const rt: *Runtime = @ptrCast(@alignCast(cx.rt));
        const st: *Stack = @ptrCast(@alignCast(cx.st));
        var frame = st.top().*;
        // The first is the trampoline's.
        var at = cx.sp0 - jit.Machine.step;
        while (at > cx.sp) {
            at -= jit.Machine.step;
            const back = @as(*const usize, @ptrFromInt(at)).*;
            const native = &frame.code.native.?;
            const pc = native.callAt(back - @intFromPtr(rt.jit.?.memory.ptr) - native.base);
            st.top().pc = pc;
            const ip = frame.code.ins.ptr + pc;
            frame = .{ .code = &rt.codes[ip[0].a], .sbase = frame.sbase + ip[0].c, .rbase = frame.rbase + ip[1].a };
            st.frames.push(frame);
        }
        st.top().pc = @intCast(why & 0xfff_ffff);
        return why >> 28;
    }
    /// What an operation does that has nothing to do with frames, for the interpreter and for machine
    /// code. True if it is a branch and is taken, or what it looked for was there.
    inline fn perform(rt: *Runtime, comptime op: lower.Op, code: *const lower.Code, s: [*]Value, r: [*]Value, ip: [*]const Ins) Trap!bool {
        @setRuntimeSafety(false);
        const heap = &rt.heap;
        const tys = rt.prog.tys;
        switch (op) {
            .div => {
                const a = s[ip[0].b].int;
                const b = s[ip[0].c].int;
                if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                if (b == -1 and a == std.math.minInt(i64)) return rt.overflow();
                s[ip[0].a].int = @divTrunc(a, b);
            },
            .rem => {
                const a = s[ip[0].b].int;
                const b = s[ip[0].c].int;
                if (b == 0) return rt.trap("DivideByZero", "division by zero", .{});
                s[ip[0].a].int = if (b == -1) 0 else @rem(a, b);
            },
            .eqs => {
                s[ip[0].a] = Value.of(sameBytes(r[ip[0].b], r[ip[0].c]));
            },
            .record => {
                const mask = tys[ip[0].b].mask;
                const args = code.args[ip[0].c..];
                const made = heap.newArray(args[0], mask);
                gather(made.items(), args[1..], s, r);
                r[ip[0].a] = .{ .obj = &made.obj };
            },
            .case => {
                const args = code.args[ip[0].c..];
                const tag = args[args[0] + 1];
                const made = heap.newVariant(tag, args[0]);
                made.mask = tys[ip[0].b].cases[tag].mask;
                gather(made.fields(), args[1..], s, r);
                r[ip[0].a] = .{ .obj = &made.obj };
            },
            .empty => {
                r[ip[0].a] = heap.variant(ip[0].c, &.{}, 0);
            },
            .putr => {
                const into = r[ip[0].a];
                const v = r[ip[0].b];
                into.array()[ip[0].c] = v;
                heap.shade(into.obj, v.obj);
            },
            .list_new => {
                const args = code.args[ip[0].c..];
                const made = heap.newArray(args[0], if (ip[0].b != 0) ~@as(u64, 0) else 0);
                gather(made.items(), args[1..], s, r);
                r[ip[0].a] = .{ .obj = &made.obj };
            },
            .refine => {
                const x = r[ip[0].b]; // stays in its slot while the validator runs
                r[ip[0].a] = if (try rt.validate(tys[ip[0].c], x)) heap.some(x, true) else heap.none();
            },
            .map_get => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                r[ip[0].a] = if (find(how, r[ip[0].b], s, r, ip[0].c)) |v| heap.some(v, how.ref) else heap.none();
            },
            .map_set => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                const m = r[ip[0].a].map();
                const v = if (how.ref) r[ip[0].c] else s[ip[0].c];
                if (how.string) m.put(heap, map.Bytes, .{}, r[ip[0].b], v) else m.put(heap, map.Int, .{}, s[ip[0].b], v);
            },
            .set_has => {
                s[ip[0].a] = Value.of(find(@bitCast(ip[0].d), r[ip[0].b], s, r, ip[0].c) != null);
            },
            .set_add => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                const m = r[ip[0].a].map();
                if (how.string) m.put(heap, map.Bytes, .{}, r[ip[0].b], .unit) else m.put(heap, map.Int, .{}, s[ip[0].b], .unit);
            },
            .array_set => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                const m = r[ip[0].a].map();
                const at = s[ip[0].b];
                if (@as(u64, @bitCast(at.int)) >= m.len) return rt.outOfRange(at.int, m.len);
                m.put(heap, map.Int, .{}, at, if (how.ref) r[ip[0].c] else s[ip[0].c]);
            },
            .array_push => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                r[ip[0].a].map().push(heap, if (how.ref) r[ip[0].b] else s[ip[0].b]);
            },
            .bytes_get => {
                const data = r[ip[0].b].blob();
                const i: u64 = @bitCast(s[ip[0].c].int);
                r[ip[0].a] = if (i < data.len) heap.some(Value.of(data[@intCast(i)]), false) else heap.none();
            },
            .list_get => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                const items = r[ip[0].b].array();
                const i: u64 = @bitCast(s[ip[0].c].int);
                r[ip[0].a] = if (i < items.len) heap.some(items[@intCast(i)], how.ref) else heap.none();
            },
            .cancel => {
                rt.cancel(Task.of(r[ip[0].a]));
            },
            .native => {
                const imp = &rt.prog.imports[ip[0].b];
                const slots = code.args[ip[0].c..];
                var few: [8]Value = undefined;
                const args = if (slots[0] <= few.len) few[0..slots[0]] else util.alloc(Value, slots[0]);
                defer if (args.len > few.len) util.gpa.free(args);
                gather(args, slots[1..], s, r);
                const result = try corelib.call(rt, imp, args);
                if (ip[0].d == 1) s[ip[0].a] = result;
                if (ip[0].d == 2) r[ip[0].a] = result;
            },
            .encode, .encode_json => {
                const x = if (ip[0].d == 1) s[ip[0].b] else r[ip[0].b];
                const t = tys[ip[0].c];
                r[ip[0].a] = if (op == .encode) try wire.encode(rt, t, x) else try json.encode(rt, t, x);
            },
            .decode, .decode_json => {
                const data = r[ip[0].b].blob();
                const t = tys[ip[0].c];
                r[ip[0].a] = if (op == .decode) try wire.decode(rt, t, data) else try json.decode(rt, t, data);
            },
            .spawn => {
                const callee = &rt.prog.functions[ip[0].a];
                const task = rt.spawn(ip[0].a, (s + ip[0].c)[0..callee.scalar_params], (r + ip[1].a)[0..callee.ref_params]);
                r[ip[0].b] = task.src.val();
            },
            .jeqs, .jnes => return sameBytes(r[ip[0].a], r[ip[0].b]) == (op == .jeqs),
            .jeqk, .jnek => return sameBytes(r[ip[0].a], code.consts[ip[0].b]) == (op == .jeqk),
            .map_get_to => {
                const how: lower.Keyed = @bitCast(ip[0].d);
                const v = find(how, r[ip[0].b], s, r, ip[0].c) orelse return false;
                if (how.ref) r[ip[0].a] = v else s[ip[0].a] = v;
                return true;
            },
            else => comptime unreachable,
        }
        return false;
    }
    fn overflow(rt: *Runtime) Trap {
        @branchHint(.cold);
        return rt.trap("Overflow", "integer overflow", .{});
    }
    pub fn outOfRange(rt: *Runtime, index: i64, len: usize) Trap {
        @branchHint(.cold);
        return rt.trap("IndexOutOfRange", "index {d} is out of range for length {d}", .{ index, len });
    }
    inline fn find(how: lower.Keyed, m: Value, s: [*]const Value, r: [*]const Value, k: u32) ?Value {
        return if (how.string) m.map().find(map.Bytes, .{}, r[k]) else m.map().find(map.Int, .{}, s[k]);
    }
    inline fn sameBytes(a: Value, b: Value) bool {
        const x = a.blob();
        const y = b.blob();
        return x.len == y.len and std.mem.eql(u8, x, y);
    }
    fn prepare(rt: *Runtime, index: usize) void {
        @branchHint(.cold);
        const code = &rt.codes[index];
        lower.lower(rt.prog, rt.codes, code);
        if (!jit.supported) return;
        const m = rt.jit orelse return;
        const from = uv.uv_hrtime();
        jit.compile(m, rt.prog, &rt.heap, code, index);
        if (rt.gc_trace) tell("jit: {s} {d} instructions {s} {d} ns {d} bytes\n", .{ code.func.name, code.ins.len, if (code.native != null) "compiled" else "left", uv.uv_hrtime() - from, m.x.out.len() });
    }
    /// The register code of a function, made when it first runs.
    inline fn codeOf(rt: *Runtime, index: usize) *const lower.Code {
        const code = &rt.codes[index];
        if (code.ins.len == 0) rt.prepare(index);
        return code;
    }

    /// Make machine code from now on, where that is possible.
    pub fn compile(rt: *Runtime) void {
        if (jit.supported) rt.jit = jit.Machine.create(rt.codes.len, rebuild);
    }

    // ------------------------------------------------------------- GC

    /// Incremental mark-and-sweep. A collection marks a slice at the start
    /// of each turn, between dispatches, when no native code holds an
    /// unpinned temporary; the program runs between slices:
    ///
    /// - New objects are marked and queued for tracing (`Heap.color`).
    /// - Arrays, variants and blobs never change once filled. A reference
    ///   stored later, in a map, a source's queue or a handle, passes through
    ///   `Heap.shade`, which queues it.
    /// - A stack changes only when its task runs or is made ready: a marked
    ///   task that does is traced again when marking ends (`retrace`).
    ///
    /// Most collections are minor. What the last one marked is still marked,
    /// and marking passes over it, so the work is in proportion to what is new
    /// and still in use. The same two rules, kept between collections too, see
    /// to what is old and has changed, but for an old source: it is itself
    /// traced again, as a task is, since most of what it publishes is soon gone. A major collection starts with nothing
    /// marked, and finds what was old and has died since.
    ///
    /// Then the handles nothing reached are closed, a slice at a time, and
    /// the objects that existed when marking ended are swept, a slice at a
    /// time; nothing can reach an object marking missed again.
    ///
    /// An open handle is not a root: the program keeps it alive by reaching
    /// it, and native work by pinning a request that names it as owner. One
    /// that nothing reaches is closed, exactly as `close()` would, and kept
    /// until libuv has released it. A closed handle stays a root until then.
    fn startCycle(rt: *Runtime, major: bool) void {
        rt.sweep(std.math.maxInt(usize));
        rt.heap.trimBlocks(rt.heap.spare.len() - rt.heap.spare_least);
        rt.cycles += 1;
        const g = &rt.gc;
        g.* = .{
            .phase = .marking,
            .major = major,
            .recent0 = rt.heap.recent,
            .handles0 = rt.handles_new,
            .recent_seen = rt.heap.recent,
            .handles_seen = rt.handles_new,
            .started = uv.uv_hrtime(),
        };
        rt.heap.color = .gray;
        if (major) {
            rt.heap.pages.restart();
            rt.heap.gray.clear();
        }
        // Tasks that have run are marked, or were: a minor collection traces
        // them again, and once more those that run while it marks.
        for (rt.retrace.slice()) |obj| {
            obj.flags.retrace = false;
            if (!major) rt.heap.gray.push(obj);
        }
        rt.retrace.clear();
        for (rt.stdio) |s| if (s) |handle| rt.heap.root(&handle.src.obj);
        // Drop what native code has since unpinned, and mark the rest.
        const pinned = rt.heap.pinned.slice();
        var still: usize = 0;
        for (pinned) |obj| if (obj.pins > 0) {
            rt.heap.root(obj);
            pinned[still] = obj;
            still += 1;
        } else {
            obj.flags.listed = false;
        };
        rt.heap.pinned.list.shrinkRetainingCapacity(still);
        // Last, so traced first: the root task then runs against a marking
        // that has already traced it, which is when a missing barrier shows.
        if (rt.root) |root| rt.heap.root(&root.src.obj);
        // Every task is a root, as is every closed handle: both lists are
        // walked a slice at a time.
        rt.task_cursor = rt.tasks;
        rt.handle_cursor = rt.handles;
    }

    /// Extra marking for a turn, in proportion to what the program has
    /// allocated since the last: enough, at `gc_pace` times the pace the
    /// last collection's work needs, to finish before it has allocated another
    /// threshold of bytes or half a threshold of handles.
    fn assist(rt: *Runtime) usize {
        const g = &rt.gc;
        if (g.phase == .idle) return 0;
        const bytes = rt.heap.recent - g.recent_seen;
        const handles = rt.handles_new - g.handles_seen;
        g.recent_seen = rt.heap.recent;
        g.handles_seen = rt.handles_new;
        const last = rt.gc_work[@intFromBool(g.major)];
        const work: u64 = if (last == 0) rt.gc_threshold / gc_guess else last; // times bytes, more than 32 bits hold
        return @min(gc_most, gc_pace * work * bytes / rt.gc_threshold + gc_pace * work * handles / @max(1, rt.handle_threshold / 2));
    }

    /// Run a whole collection now, finishing the one under way if any.
    pub fn collect(rt: *Runtime) void {
        if (rt.gc.phase == .idle) rt.startCycle(true);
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
                // New tasks are at the front of the list.
                rt.task_cursor = if (task.young or rt.gc.major) task.next else null;
                task.young = false;
                rt.heap.root(&task.src.obj);
            } else if (rt.handle_cursor) |handle| {
                rt.handle_cursor = handle.next;
                if (handle.closed) rt.heap.root(&handle.src.obj);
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

    /// How many references a store or array holds.
    fn refCount(obj: *Obj) usize {
        return switch (obj.kind) {
            .array => {
                const a: *value.Array = @fieldParentPtr("obj", obj);
                return if (a.mask != 0) a.len else 0;
            },
            .store => @as(*map.Store, @fieldParentPtr("obj", obj)).refCount(),
            else => 0,
        };
    }
    fn chunk(rt: *const Runtime) usize {
        return if (rt.gc_stress) stress_chunk else trace_chunk;
    }
    /// Trace the next chunk of the large store or array under way.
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
                for (items[from..@min(len, from + step)], from..) |v, i| if (value.refAt(a.mask, i)) mark(gray, v.obj);
            },
            .store => {
                const held: *map.Store = @fieldParentPtr("obj", obj);
                len = held.used;
                // A list may have lost its end since the last chunk.
                if (from < len) held.trace(from, @min(len, from + step), gray, mark);
            },
            else => unreachable,
        }
        g.big_at = @min(len, from + step);
        if (g.big_at == len) g.big = null;
    }

    /// The pause that ends marking: trace again every task that ran since
    /// marking reached it.
    fn finishMarking(rt: *Runtime) void {
        const t0 = uv.uv_hrtime();
        const gray = &rt.heap.gray;
        for (rt.retrace.slice()) |obj| {
            obj.flags.retrace = false;
            gray.push(obj); // marked already: queue it directly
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
        if (g.major) std.mem.swap(util.Vec(*Obj), &rt.sweeping_old, &rt.heap.large_old);
        rt.heap.pages.finish();
        rt.heap.color = .white;
        // What was allocated while this collection ran survived it unexamined:
        // it counts toward the next, and keeps the quiet-spell collection due.
        // It is no measure of what the program keeps, so it does not put a
        // major one off: that would let more survive that one, and so on.
        rt.heap.recent -= g.recent0;
        if (g.major) {
            rt.in_use = g.live.bytes;
            const kept = g.live.bytes -| g.born;
            rt.major_at = rt.in_use + std.math.clamp(kept, old_step, gc_extra);
            rt.handles_new -= g.handles0;
            rt.handle_threshold = @max(handle_step, g.open);
        } else rt.in_use += g.live.bytes;
        rt.gc_threshold = @max(gc_step, @min(rt.in_use / 4, gc_extra));
        rt.gc_work[@intFromBool(g.major)] = g.work;
        g.phase = .idle;
        if (rt.gc_trace) tell("gc: live {d}KB | {s}: marked {d} objects, {d}KB | {d} slices over {d}us, longest {d}us | pause {d}us retracing {d} tasks{s}{s}\n", .{
            rt.in_use / 1024,
            if (g.major) "major" else "minor",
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

    /// Under stress, between turns: no object marking has
    /// traced may refer to one it has not marked, except a task or
    /// another source that will be traced again. A missing barrier breaks this at once, though
    /// it may lose an object only rarely.
    fn checkEdges(rt: *Runtime) void {
        const gray = &rt.heap.gray;
        for (gray.slice()) |obj| obj.flags.seen = true; // still to trace
        defer for (gray.slice()) |obj| {
            obj.flags.seen = false;
        };
        checking = .edges;
        defer checking = .off;
        for ([_]*util.Vec(*Obj){ &rt.heap.large, &rt.heap.large_old, &rt.sweeping, &rt.sweeping_old }) |list| {
            for (list.slice()) |obj| if (obj.marked()) rt.checkEdgesOf(obj);
        }
        rt.heap.pages.forMarked(rt, struct {
            fn each(self: *Runtime, cell: *anyopaque) void {
                // Every kind that lives in a page begins with its header.
                self.checkEdgesOf(@ptrCast(@alignCast(cell)));
            }
        }.each);
    }
    fn checkEdgesOf(rt: *Runtime, obj: *Obj) void {
        if (obj.flags.seen or obj.flags.retrace or obj == rt.gc.big) return;
        var none: util.Vec(*Obj) = .{};
        trace(&none, obj);
    }

    /// A task's stack is about to change: if marking has been there, it must look again.
    fn touch(rt: *Runtime, task: *Task) void {
        rt.lookAgain(&task.src.obj);
    }
    fn lookAgain(rt: *Runtime, obj: *Obj) void {
        if (obj.flags.retrace or !obj.marked()) return;
        obj.flags.retrace = true;
        rt.retrace.push(obj);
    }

    /// Whether the last collection left anything to sweep.
    fn unswept(rt: *const Runtime) bool {
        return rt.sweeping.len() + rt.sweeping_old.len() + rt.heap.pages.unswept > 0;
    }
    /// Sweep up to `budget` pages, and as many large objects: what is marked
    /// is old now.
    fn sweep(rt: *Runtime, budget: usize) void {
        rt.heap.pages.sweep(budget);
        for (0..@min(budget, rt.sweeping.len() + rt.sweeping_old.len())) |_| {
            const obj = rt.sweeping.pop() orelse rt.sweeping_old.pop().?;
            if (obj.marked()) rt.heap.large_old.push(obj) else rt.freeObj(obj);
        }
    }

    const Cycle = struct {
        phase: enum { idle, marking, closing } = .idle,
        major: bool = true,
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
        /// A large store or array marking is part way through, and how far.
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
            .map => if (@as(*map.Map, @fieldParentPtr("obj", obj)).store) |held| mark(gray, &held.obj),
            .store => {
                const held: *map.Store = @fieldParentPtr("obj", obj);
                held.trace(0, held.used, gray, mark);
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
            const f = fr.code.func;
            const caller = k + 1 < frames.len;
            const live = if (f.live_words == 0) &[_]u64{} else f.liveAt(fr.code.place(fr.pc, caller));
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
            .map => @sizeOf(map.Map),
            .store => @as(*map.Store, @fieldParentPtr("obj", obj)).size(),
            .source => @sizeOf(Task),
        };
    }
    fn freeObj(rt: *Runtime, obj: *Obj) void {
        switch (obj.kind) {
            .blob => {
                const blob: *value.Blob = @fieldParentPtr("obj", obj);
                if (rt.heap.inBlock(blob.len) and !rt.gc.quiet) rt.heap.giveBlock(blob) else std.c.free(blob);
            },
            .array => std.c.free(@as(*value.Array, @fieldParentPtr("obj", obj))),
            .variant => std.c.free(@as(*value.Variant, @fieldParentPtr("obj", obj))),
            .map => std.c.free(@as(*map.Map, @fieldParentPtr("obj", obj))),
            .store => std.c.free(@as(*map.Store, @fieldParentPtr("obj", obj))),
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

/// What machine code calls for an instruction that it has no code of its own for.
pub fn helper(op: lower.Op) ?jit.Helper {
    return switch (op) {
        inline .div, .rem, .eqs, .record, .case, .empty, .putr, .list_new, .refine, .encode, .encode_json, .decode, .decode_json, .cancel, .native, .map_get, .map_get_to, .map_set, .set_has, .set_add, .array_set, .array_push, .bytes_get, .list_get, .spawn, .jeqs, .jnes, .jeqk, .jnek => |o| &struct {
            fn call(cx: *jit.Context, s: [*]Value, r: [*]Value, ip: [*]const Ins, code: *const lower.Code) callconv(.c) u64 {
                const rt: *Runtime = @ptrCast(@alignCast(cx.rt));
                return @intFromBool(rt.perform(o, code, s, r, ip) catch return 2);
            }
        }.call,
        else => null,
    };
}
