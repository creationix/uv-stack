//! Machine code for a function's register code (see lower.zig), on x86-64 and ARM64.
//!
//! It works in the frame that the interpreter would. Every write goes to its slot at once, so the
//! interpreter can take over at any instruction, and the collector finds what it expects; registers
//! only remember what slots hold (`Known`), so that most reads need no load.
//!
//! A call between two compiled functions is a machine call, and the machine's stack then holds only
//! return addresses. Machine code comes back to the VM when a slice is over, at a wait, for a trap,
//! and for a callee that has no code yet: `rebuild` then makes the VM's frames of the return
//! addresses. What an instruction does beyond simple loads, sums and branches is a call to the same
//! function that the interpreter uses (`perform` in vm.zig).
const std = @import("std");
const builtin = @import("builtin");
const lower = @import("lower.zig");
const util = @import("util.zig");
const value = @import("value.zig");
const pages = @import("pages.zig");
const verify = @import("verify.zig");
const map = @import("map.zig");
const vm = @import("vm.zig");
const Value = value.Value;
const Ins = lower.Ins;

const arch = builtin.cpu.arch;
pub const supported = (arch == .x86_64 or arch == .aarch64) and (builtin.os.tag == .linux or builtin.os.tag == .macos);
const Asm = if (arch == .aarch64) Arm64 else X64;

/// What a call takes of the fuel.
pub const call_cost = 8;

/// Why machine code came back. All but `returned` leave the innermost frame at an instruction.
pub const Status = enum(u4) {
    returned,
    /// For the interpreter to run that instruction.
    go,
    trap,
    /// The slice is over.
    yield,
    /// The function has no machine code yet, or no room for its frame.
    enter,
};

/// An instruction and a status, as `Rebuild` takes them.
fn whyOf(pc: u32, status: Status) u32 {
    return pc | @as(u32, @backingInt(status)) << 28;
}

/// What machine code and the VM share while it runs.
pub const Context = extern struct {
    /// The machine's stack where machine code began, and where it left off.
    sp0: usize = 0,
    sp: usize = 0,
    /// Below which there may be no more calls; set as a distance from `sp0`.
    limit: usize,
    s_end: usize,
    r_end: usize,
    result: Value = .unit,
    rt: *anyopaque,
    st: *anyopaque,
    heap: *value.Heap,
};
/// Does what one instruction does. 0 or 1, for a branch whether it is taken, or 2 for a trap.
pub const Helper = *const fn (cx: *Context, s: [*]Value, r: [*]Value, ip: [*]const Ins, code: *const lower.Code) callconv(.c) u64;
const Rebuild = *const fn (cx: *Context, why: u64) callconv(.c) u64;
const Trampoline = *const fn (cx: *Context, s: [*]Value, r: [*]Value, fuel: *u64, to: usize, table: [*]const usize, framed: u64) callconv(.c) u64;

/// A function's machine code.
pub const Native = struct {
    /// Where it is in the region.
    base: u32,
    /// Where each instruction's code starts, after `base`.
    starts: []const u32,
    /// Where to come in at an instruction with everything in its slot; 0 where that can't be.
    entries: []const u32,
    /// Whether it keeps its return address on the stack, which on x86-64 all do.
    framed: bool,

    /// The call that a return address comes after.
    pub fn callAt(n: *const Native, offset: usize) u32 {
        var from: usize = 0;
        var to = n.starts.len;
        while (from < to) {
            const mid = from + (to - from) / 2;
            if (n.starts[mid] < offset) from = mid + 1 else to = mid;
        }
        return @intCast(from - 1);
    }
};

/// All the machine code of a runtime, in one region of memory.
pub const Machine = struct {
    memory: []align(std.heap.page_size_min) u8,
    used: usize = 0,
    /// Where each function begins: `enter_stub` until it has code.
    table: []usize,
    x: Asm = .{},
    trampoline: Trampoline = undefined,
    exit: usize = 0,

    const region = 64 << 20;
    /// How many bytes a return address takes on the machine's stack.
    pub const step = Asm.step;

    pub fn create(functions: usize, rebuild: Rebuild) ?*Machine {
        if (!supported) return null;
        const at = mmap(null, region, read_write, private_anonymous, -1, 0);
        if (@intFromPtr(at) == std.math.maxInt(usize)) return null;
        const m = util.create(Machine);
        m.* = .{ .memory = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(at)))[0..region], .table = util.alloc(usize, functions) };
        m.exit = m.x.trampoline(@intFromPtr(rebuild));
        const stub = m.x.here();
        m.x.enter(true);
        m.x.leaveFor(whyOf(0, .enter));
        m.x.jumpBy(@as(i64, @intCast(m.exit)) - @as(i64, @intCast(m.x.here())));
        const base = m.add() orelse {
            m.destroy();
            return null;
        };
        m.trampoline = @ptrFromInt(@intFromPtr(m.memory.ptr) + base);
        @memset(m.table, @intFromPtr(m.memory.ptr) + base + stub);
        return m;
    }
    pub fn destroy(m: *Machine) void {
        _ = munmap(m.memory.ptr, m.memory.len);
        m.x.out.deinit();
        util.gpa.free(m.table);
        util.gpa.destroy(m);
    }
    /// Put what `x` has made into the region: written first, and only then executable.
    fn add(m: *Machine) ?usize {
        const bytes = m.x.out.slice();
        const base = m.used;
        if (base + bytes.len > m.memory.len) return null;
        const page = std.heap.pageSize();
        const from = base & ~(page - 1);
        const first: *anyopaque = m.memory.ptr + from;
        const len = std.mem.alignForward(usize, base + bytes.len, page) - from;
        if (mprotect(first, len, read_write) != 0) return null;
        @memcpy(m.memory[base..][0..bytes.len], bytes);
        if (mprotect(first, len, read_execute) != 0) {
            // A system that doesn't allow this says so the first time, and the VM then does without.
            if (base == 0) return null;
            @panic("machine code could not be made executable");
        }
        flush(@intFromPtr(m.memory.ptr) + base, bytes.len);
        m.used = std.mem.alignForward(usize, base + bytes.len, 16);
        return base;
    }
};

const read_write = 3;
const read_execute = 5;
const private_anonymous: c_int = if (builtin.os.tag == .macos) 0x1002 else 0x22;
extern "c" fn mmap(at: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
extern "c" fn munmap(at: *anyopaque, len: usize) c_int;
extern "c" fn mprotect(at: *anyopaque, len: usize, prot: c_int) c_int;
extern "c" fn sys_icache_invalidate(at: *anyopaque, len: usize) void;

/// Make instruction fetches see what was written.
fn flush(at: usize, len: usize) void {
    if (arch != .aarch64) return;
    if (builtin.os.tag == .macos) return sys_icache_invalidate(@ptrFromInt(at), len);
    // 16 bytes is the shortest that a cache line may be.
    var line = at & ~@as(usize, 15);
    while (line < at + len) : (line += 16) asm volatile ("dc cvau, %[a]"
        :
        : [a] "r" (line),
        : .{ .memory = true });
    asm volatile ("dsb ish" ::: .{ .memory = true });
    line = at & ~@as(usize, 15);
    while (line < at + len) : (line += 16) asm volatile ("ic ivau, %[a]"
        :
        : [a] "r" (line),
        : .{ .memory = true });
    asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
}

const Cond = enum { eq, ne, lt, ge, le, gt, below_or_same, above_or_same, above, overflow };

/// A slot: twice its index, and one more for a reference.
const Key = u32;
const nothing = std.math.maxInt(u32);
fn scalar(slot: u32) Key {
    return slot * 2;
}
fn ref(slot: u32) Key {
    return slot * 2 + 1;
}

/// Which slots each register of the pool has the value of: up to two, since a move copies.
const Known = struct {
    keys: [Asm.pool.len][2]Key = @splat(.{ nothing, nothing }),
    /// When each was last used.
    stamps: [Asm.pool.len]u32 = @splat(0),
    clock: u32 = 0,

    fn find(k: *Known, key: Key) ?usize {
        for (&k.keys, 0..) |*pair, i| if (pair[0] == key or pair[1] == key) {
            k.touch(i);
            return i;
        };
        return null;
    }
    fn touch(k: *Known, i: usize) void {
        k.clock += 1;
        k.stamps[i] = k.clock;
    }
    /// The slot is about to change.
    fn forget(k: *Known, key: Key) void {
        for (&k.keys) |*pair| for (pair) |*x| {
            if (x.* == key) x.* = nothing;
        };
    }
    /// A register to use for `key`: the one used longest ago, so never an operand of the same instruction.
    fn take(k: *Known, key: Key) usize {
        var best: usize = 0;
        for (0..k.keys.len) |i| {
            if (k.keys[i][0] == nothing and k.keys[i][1] == nothing) {
                // Empty, but an operand of this instruction may just have been forgotten.
                if (k.stamps[i] + 4 < k.clock or k.stamps[i] == 0) {
                    best = i;
                    break;
                }
            }
            if (k.stamps[i] < k.stamps[best]) best = i;
        }
        k.keys[best] = .{ key, nothing };
        k.touch(best);
        return best;
    }
    /// Register `i` now also has the value of `key`.
    fn also(k: *Known, i: usize, key: Key) void {
        k.forget(key);
        k.keys[i][if (k.keys[i][0] == nothing) 0 else 1] = key;
    }
    /// Keep only what both know.
    fn meet(k: *Known, other: *const Known) void {
        for (&k.keys, other.keys) |*pair, o| for (pair) |*x| {
            if (x.* != o[0] and x.* != o[1]) x.* = nothing;
        };
    }
    fn empty(k: *const Known) bool {
        for (k.keys) |pair| if (pair[0] != nothing or pair[1] != nothing) return false;
        return true;
    }
};

const Label = struct {
    /// Control comes back to it from further on, so nothing is known there.
    back: bool = false,
    /// The interpreter may hand over here.
    entry: bool = false,
    /// What the branches seen so far agree on: an index into `states`.
    state: u32 = nothing,
};
/// A branch to instruction `to`, or out to the VM.
const Fix = struct { at: usize, to: u32 };
const Way = struct { at: usize, pc: u32, status: Status };
/// Values from `from` up go to `to`.
const Range = struct { from: u32, to: u32 };

const Compiler = struct {
    x: *Asm,
    m: *Machine,
    code: *const lower.Code,
    /// What the registers know; meaningless when control can't arrive.
    now: Known = .{},
    reached: bool = true,
    labels: []Label,
    starts: []u32,
    entries: []u32,
    states: util.Vec(Known) = .{},
    fixes: util.Vec(Fix) = .{},
    ways: util.Vec(Way) = .{},
    /// Entries that have to load what the code there expects in registers.
    loads: util.Vec(struct { pc: u32, state: Known }) = .{},
    /// Allocations that couldn't be done in place: the branches to them, which are all of `slows` from
    /// `first` on that no later one has, and where they go back to, with what is known there.
    slows: util.Vec(usize) = .{},
    allocs: util.Vec(struct { first: usize, pc: u32, back: usize, state: Known }) = .{},
    ranges: util.Vec(Range) = .{},

    fn base(key: Key) u5 {
        return if (key & 1 != 0) Asm.r else Asm.s;
    }
    /// A register with the slot's value.
    fn get(c: *Compiler, key: Key) u5 {
        if (c.now.find(key)) |i| return Asm.pool[i];
        const reg = Asm.pool[c.now.take(key)];
        c.x.load(reg, base(key), key / 2 * 8);
        return reg;
    }
    /// A register for the slot's new value; `put` stores it. Every operand has been read by then.
    fn def(c: *Compiler, key: Key) u5 {
        c.now.forget(key);
        return Asm.pool[c.now.take(key)];
    }
    fn put(c: *Compiler, key: Key, reg: u5) void {
        c.x.store(reg, base(key), key / 2 * 8);
    }
    fn copy(c: *Compiler, to: Key, from: Key) void {
        const reg = c.get(from);
        c.put(to, reg);
        c.now.also(c.now.find(from).?, to);
    }
    fn constant(c: *Compiler, to: Key, n: i64) void {
        const reg = c.def(to);
        c.x.number(reg, n);
        c.put(to, reg);
    }

    /// Control goes to `to` with what is known now.
    fn edge(c: *Compiler, to: u32) void {
        const label = &c.labels[to];
        if (label.back) return;
        if (label.state == nothing) {
            label.state = @intCast(c.states.len());
            c.states.push(c.now);
        } else c.states.slice()[label.state].meet(&c.now);
    }
    fn branch(c: *Compiler, cond: ?Cond, to: u32) void {
        c.edge(to);
        c.fixes.push(.{ .at = c.x.branch(cond), .to = to });
        if (cond == null) c.reached = false;
    }
    /// Go to `to`, which may be what comes next.
    fn jump(c: *Compiler, to: u32, next: usize) void {
        if (to != next) c.branch(null, to);
    }
    fn leave(c: *Compiler, cond: ?Cond, pc: usize, status: Status) void {
        c.ways.push(.{ .at = c.x.branch(cond), .pc = @intCast(pc), .status = status });
        if (cond == null) c.reached = false;
    }
    fn spend(c: *Compiler, cost: u32, pc: usize) void {
        c.x.compareFuel(cost);
        c.leave(.below_or_same, pc, .yield);
        c.x.spend(cost);
    }
    fn set(c: *Compiler, ins: Ins, cond: Cond) void {
        c.x.compare(c.get(scalar(ins.b)), c.get(scalar(ins.c)));
        const to = c.def(scalar(ins.a));
        c.x.set(to, cond);
        c.put(scalar(ins.a), to);
    }
    /// A 32-bit field of the object in a reference slot, in `t0`.
    fn half(c: *Compiler, slot: u32, offset: u32) void {
        c.x.load32(Asm.t0, c.get(ref(slot)), offset);
    }
    fn word(c: *Compiler, slot: u32, offset: u32) void {
        c.x.load(Asm.t0, c.get(ref(slot)), offset);
    }
    fn read(c: *Compiler, to: Key, slot: u32, offset: u32) void {
        const from = c.get(ref(slot));
        const reg = c.def(to);
        c.x.load(reg, from, offset);
        c.put(to, reg);
    }
    /// What `perform` does in the VM.
    fn help(c: *Compiler, i: usize) void {
        const ip = c.code.ins.ptr + i;
        c.x.helper(@intFromPtr(vm.helper(ip[0].op).?), @intFromPtr(ip), @intFromPtr(c.code));
        c.now = .{};
        if (traps(ip[0].op)) {
            c.x.compareImm(Asm.result, 2);
            c.leave(.eq, i, .trap);
        }
    }
    fn scratch(c: *Compiler) u5 {
        return Asm.pool[c.now.take(nothing)];
    }
    /// Make an object of two or more words, as `Heap.alloc` does: after its header the words of `head`,
    /// then the fields that `args` lists. Where that takes more than moving a pointer, the VM does it.
    fn make(c: *Compiler, i: usize, kind: value.ObjKind, head: [2]u64, args: []const u32) void {
        const x = c.x;
        const Heap = value.Heap;
        const size = 24 + args.len * 8;
        const class = pages.Pages.classOf(size);
        const run: u32 = @intCast(@offsetOf(Heap, "pages") + @offsetOf(pages.Pages, "runs") + class * @sizeOf(pages.Pages.Run));
        const first = c.slows.len();
        const heap = Asm.t1;
        const a = c.scratch();
        const b = c.scratch();
        x.load(heap, Asm.cx, @offsetOf(Context, "heap"));
        x.load(a, heap, @offsetOf(Heap, "color"));
        x.compareImm(a, 0);
        c.slows.push(x.branch(.ne));
        x.load(a, heap, @offsetOf(Heap, "recent"));
        x.offset(a, a, @intCast(size));
        x.load(b, heap, @offsetOf(Heap, "pause_at"));
        x.compare(a, b);
        c.slows.push(x.branch(.above));
        x.load(Asm.t0, heap, run + @offsetOf(pages.Pages.Run, "at"));
        x.load(b, heap, run + @offsetOf(pages.Pages.Run, "end"));
        x.compare(Asm.t0, b);
        c.slows.push(x.branch(.eq));
        x.store(a, heap, @offsetOf(Heap, "recent"));
        x.offset(a, Asm.t0, @intCast(class * pages.granule));
        x.store(a, heap, run + @offsetOf(pages.Pages.Run, "at"));
        for ([_]u64{ @backingInt(kind), head[0], head[1] }, 0..) |word_, k| {
            x.number(Asm.t1, @bitCast(word_));
            x.store(Asm.t1, Asm.t0, @intCast(k * 8));
        }
        for (args, 0..) |slot, k| {
            const key = if (slot & lower.ref_bit != 0) ref(slot & ~lower.ref_bit) else scalar(slot);
            x.store(c.get(key), Asm.t0, @intCast(24 + k * 8));
        }
        const key = ref(c.code.ins[i].a);
        const to = c.def(key);
        x.move(to, Asm.t0);
        c.put(key, to);
        c.allocs.push(.{ .first = first, .pc = @intCast(i), .back = x.here(), .state = c.now });
    }
    fn reload(c: *Compiler, state: *const Known) void {
        for (state.keys, Asm.pool) |pair, reg| {
            const key = if (pair[0] != nothing) pair[0] else pair[1];
            if (key != nothing) c.x.load(reg, base(key), key / 2 * 8);
        }
    }
    /// Branch on which of the ranges `reg` is in.
    fn choose(c: *Compiler, reg: u5, ranges: []const Range) void {
        if (ranges.len == 1) return c.branch(null, ranges[0].to);
        const mid = ranges.len / 2;
        c.x.compareImm(reg, @intCast(ranges[mid].from));
        const at = c.x.branch(.above_or_same);
        c.choose(reg, ranges[0..mid]);
        c.x.patch(at, c.x.here());
        c.choose(reg, ranges[mid..]);
    }
    fn range(c: *Compiler, from: u32, to: u32) void {
        const all = c.ranges.slice();
        if (all.len == 0 or all[all.len - 1].to != to) c.ranges.push(.{ .from = from, .to = to });
    }
    /// Where the list of targets that starts at `from` must have ended.
    fn listEnd(c: *Compiler, from: u32) usize {
        var end = c.code.targets.len;
        for (c.code.ins) |ins| switch (ins.op) {
            .@"switch", .switchi, .search, .await => if (ins.b > from) {
                end = @min(end, ins.b);
            },
            else => {},
        };
        return end;
    }
    fn mark(c: *Compiler, at: usize, to: u32) void {
        if (to <= at) c.labels[to].back = true;
    }
};

fn traps(op: lower.Op) bool {
    return switch (op) {
        .div, .rem, .refine, .encode, .encode_json, .decode, .decode_json, .native, .array_set => true,
        else => false,
    };
}

/// Make machine code for function `index`, which has been lowered.
pub fn compile(m: *Machine, prog: *const verify.Program, heap: *value.Heap, code: *lower.Code, index: usize) void {
    // What every offset below fits in.
    if (code.scalars > 4000 or code.refs > 4000 or code.ins.len > 50_000) return;
    var framed = arch == .x86_64;
    for (code.ins) |ins| switch (ins.op) {
        .field, .fieldr, .part, .partr => if (ins.c > 4000) return,
        .put => if (ins.c > 4000) return,
        .call => framed = true,
        else => if (vm.helper(ins.op) != null) {
            framed = true;
        },
    };

    const x = &m.x;
    x.out.clear();
    const n = code.ins.len;
    var c: Compiler = .{ .x = x, .m = m, .code = code, .labels = util.alloc(Label, n + 1), .starts = util.alloc(u32, n), .entries = util.alloc(u32, n) };
    defer {
        util.gpa.free(c.labels);
        c.states.deinit();
        c.fixes.deinit();
        c.ways.deinit();
        c.loads.deinit();
        c.slows.deinit();
        c.allocs.deinit();
        c.ranges.deinit();
    }
    @memset(c.labels, .{});
    @memset(c.entries, 0);

    c.labels[0].entry = true;
    for (code.handlers) |h| c.labels[h].entry = true;
    for (code.waits) |arms| for (arms) |arm| {
        c.labels[arm.target].entry = true;
    };
    for (code.ins, 0..) |ins, i| switch (ins.op) {
        .jmp => c.mark(i, ins.a),
        .loop => {
            c.labels[ins.a] = .{ .back = true, .entry = true };
        },
        .loop_lt, .loop_len, .loop_gt => {
            const ext = code.ins[i + 1];
            c.labels[ext.a].entry = true;
            c.labels[ext.a + 1].back = true;
            c.mark(i, ext.c);
        },
        .jlt, .jle, .jeq, .jne, .jlti, .jlei, .jgti, .jgei, .jeqi, .jnei, .jeqs, .jnes, .jeqk, .jnek, .jgelen, .jis, .jisnt, .jempty, .jfull => c.mark(i, ins.c),
        .map_get_to, .bytes_get_to, .list_get_to => {
            c.mark(i, code.ins[i + 1].a);
            c.mark(i, code.ins[i + 1].b);
        },
        .@"switch", .switchi, .search => for (code.targets[ins.b..c.listEnd(ins.b)]) |to| c.mark(i, to),
        .await => for (code.targets[ins.b..c.listEnd(ins.b)]) |to| {
            c.labels[to].entry = true;
        },
        .call => c.labels[i + 2].entry = true,
        else => {},
    };

    x.enter(framed);
    inline for (.{ .{ Asm.s, code.scalars, "s_end" }, .{ Asm.r, code.refs, "r_end" } }) |room| if (room[1] > 0) {
        x.offset(Asm.t0, room[0], room[1] * 8);
        x.load(Asm.t1, Asm.cx, @offsetOf(Context, room[2]));
        x.compare(Asm.t0, Asm.t1);
        c.leave(.above, 0, .enter);
    };

    const Array = value.Array;
    const Variant = value.Variant;
    const Blob = value.Blob;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ins = code.ins[i];
        const label = &c.labels[i];
        if (label.back) {
            c.now = .{};
        } else if (label.state != nothing) {
            const known = &c.states.slice()[label.state];
            if (c.reached) c.now.meet(known) else c.now = known.*;
        } else if (!c.reached) c.now = .{};
        c.reached = true;
        c.starts[i] = @intCast(x.here());
        if (label.entry) {
            // Slots that were equal on the way here may not be when the interpreter hands over.
            for (&c.now.keys) |*pair| {
                if (pair[0] == nothing) pair[0] = pair[1];
                pair[1] = nothing;
            }
            if (c.now.empty()) c.entries[i] = c.starts[i] else c.loads.push(.{ .pc = @intCast(i), .state = c.now });
        }
        switch (ins.op) {
            .ext => {},
            .mov => c.copy(scalar(ins.a), scalar(ins.b)),
            .movr => c.copy(ref(ins.a), ref(ins.b)),
            .loadi => c.constant(scalar(ins.a), ins.int()),
            .loadr => c.constant(ref(ins.a), code.consts[ins.b].int),
            .add, .sub, .mul => {
                const a = c.get(scalar(ins.b));
                const b = c.get(scalar(ins.c));
                const to = c.def(scalar(ins.a));
                c.leave(switch (ins.op) {
                    .add => x.add(to, a, b),
                    .sub => x.sub(to, a, b),
                    else => x.mul(to, a, b),
                }, i, .go);
                c.put(scalar(ins.a), to);
            },
            .addi => {
                const a = c.get(scalar(ins.b));
                const to = c.def(scalar(ins.a));
                x.addImm(to, a, @intCast(Ins.small(ins.c)));
                c.leave(.overflow, i, .go);
                c.put(scalar(ins.a), to);
            },
            .lowb, .not => {
                const a = c.get(scalar(ins.b));
                const to = c.def(scalar(ins.a));
                if (ins.op == .not) x.flip(to, a) else x.lowByte(to, a);
                c.put(scalar(ins.a), to);
            },
            .lt => c.set(ins, .lt),
            .le => c.set(ins, .le),
            .eq => c.set(ins, .eq),
            .is => {
                c.half(ins.b, @offsetOf(Variant, "tag"));
                x.compareImm(Asm.t0, @intCast(ins.c));
                const to = c.def(scalar(ins.a));
                x.set(to, .eq);
                c.put(scalar(ins.a), to);
            },
            .jmp => c.jump(ins.a, i + 1),
            .loop => {
                c.spend(ins.b, ins.a);
                c.branch(null, ins.a);
            },
            .loop_lt, .loop_len, .loop_gt => {
                const ext = code.ins[i + 1];
                const from = c.get(scalar(ins.a));
                const limit: u5 = switch (ins.op) {
                    .loop_lt => c.get(scalar(ins.b)),
                    .loop_len => c.get(ref(ins.b)),
                    else => 0,
                };
                const to = c.def(scalar(ins.a));
                x.addImm(to, from, @intCast(Ins.small(ins.c)));
                c.leave(.overflow, i, .go);
                c.put(scalar(ins.a), to);
                switch (ins.op) {
                    // The limit may be what was counted.
                    .loop_lt => x.compare(to, if (ins.a == ins.b) to else limit),
                    .loop_len => {
                        x.load(Asm.t0, limit, @offsetOf(Array, "len"));
                        x.compare(to, Asm.t0);
                    },
                    else => x.compareImm(to, @intCast(Ins.small(ins.b))),
                }
                c.branch(if (ins.op == .loop_gt) .le else .ge, ext.c);
                c.spend(ext.b, ext.a);
                c.branch(null, ext.a + 1);
            },
            .jlt, .jle, .jeq, .jne => {
                x.compare(c.get(scalar(ins.a)), c.get(scalar(ins.b)));
                c.branch(switch (ins.op) {
                    .jlt => .lt,
                    .jle => .le,
                    .jeq => .eq,
                    else => .ne,
                }, ins.c);
            },
            .jlti, .jlei, .jgti, .jgei, .jeqi, .jnei => {
                x.compareImm(c.get(scalar(ins.a)), @intCast(Ins.small(ins.b)));
                c.branch(switch (ins.op) {
                    .jlti => .lt,
                    .jlei => .le,
                    .jgti => .gt,
                    .jgei => .ge,
                    .jeqi => .eq,
                    else => .ne,
                }, ins.c);
            },
            .jeqs, .jnes, .jeqk, .jnek => {
                c.help(i);
                x.compareImm(Asm.result, 0);
                c.branch(.ne, ins.c);
            },
            .jgelen => {
                c.word(ins.b, @offsetOf(Array, "len"));
                x.compare(c.get(scalar(ins.a)), Asm.t0);
                c.branch(.ge, ins.c);
            },
            .jis, .jisnt => {
                c.half(ins.a, @offsetOf(Variant, "tag"));
                x.compareImm(Asm.t0, @intCast(ins.b));
                c.branch(if (ins.op == .jis) .eq else .ne, ins.c);
            },
            .jempty, .jfull => {
                c.word(ins.a, @offsetOf(Blob, "len"));
                x.compareImm(Asm.t0, 0);
                c.branch(if (ins.op == .jempty) .eq else .ne, ins.c);
            },
            .@"switch", .switchi, .search => {
                c.ranges.clear();
                if (ins.op == .search) {
                    const listed = code.args[ins.c + 1 ..][0..code.args[ins.c]];
                    const other = code.targets[ins.b + listed.len];
                    var next: u32 = 0;
                    for (listed, 0..) |case, k| {
                        if (case > next) c.range(next, other);
                        c.range(case, code.targets[ins.b + k]);
                        next = case + 1;
                    }
                    c.range(next, other);
                } else for (code.targets[ins.b..c.listEnd(ins.b)], 0..) |to, k| c.range(@intCast(k), to);
                const by_value = ins.op == .switchi or (ins.op == .search and ins.d != 0);
                const reg = if (by_value) c.get(scalar(ins.a)) else blk: {
                    c.half(ins.a, @offsetOf(Variant, "tag"));
                    break :blk Asm.t0;
                };
                c.choose(reg, c.ranges.slice());
            },
            .part => c.read(scalar(ins.a), ins.b, @sizeOf(Variant) + ins.c * 8),
            .partr => c.read(ref(ins.a), ins.b, @sizeOf(Variant) + ins.c * 8),
            .field => c.read(scalar(ins.a), ins.b, @sizeOf(Array) + ins.c * 8),
            .fieldr => c.read(ref(ins.a), ins.b, @sizeOf(Array) + ins.c * 8),
            .put => x.store(c.get(scalar(ins.b)), c.get(ref(ins.a)), @sizeOf(Array) + ins.c * 8),
            .list_len => c.read(scalar(ins.a), ins.b, @offsetOf(Array, "len")),
            .bytes_len => c.read(scalar(ins.a), ins.b, @offsetOf(Blob, "len")),
            .map_len => {
                const from = c.get(ref(ins.b));
                const to = c.def(scalar(ins.a));
                x.load32(to, from, @offsetOf(map.Map, "len"));
                c.put(scalar(ins.a), to);
            },
            .list_at, .list_atr, .bytes_at => {
                const items = c.get(ref(ins.b));
                const at = c.get(scalar(ins.c));
                x.load(Asm.t0, items, @offsetOf(Array, "len"));
                x.compare(at, Asm.t0);
                c.leave(.above_or_same, i, .go);
                const key = if (ins.op == .list_atr) ref(ins.a) else scalar(ins.a);
                const to = c.def(key);
                if (ins.op == .bytes_at) x.loadByteAt(to, items, at, @sizeOf(Blob)) else x.loadAt(to, items, at, @sizeOf(Array));
                c.put(key, to);
            },
            .array_at, .array_atr => {
                const m_ = c.get(ref(ins.b));
                const at = c.get(scalar(ins.c));
                x.load32(Asm.t0, m_, @offsetOf(map.Map, "len"));
                x.compare(at, Asm.t0);
                c.leave(.above_or_same, i, .go);
                x.load(Asm.t0, m_, @offsetOf(map.Map, "store"));
                const key = if (ins.op == .array_atr) ref(ins.a) else scalar(ins.a);
                const to = c.def(key);
                x.loadAt(to, Asm.t0, at, @sizeOf(map.Store));
                c.put(key, to);
            },
            .bytes_get_to, .list_get_to => {
                const ext = code.ins[i + 1];
                const items = c.get(ref(ins.b));
                const at = c.get(scalar(ins.c));
                x.load(Asm.t0, items, @offsetOf(Array, "len"));
                x.compare(at, Asm.t0);
                c.branch(.above_or_same, ext.b);
                const how: lower.Keyed = @bitCast(ins.d);
                const key = if (ins.op == .list_get_to and how.ref) ref(ins.a) else scalar(ins.a);
                const to = c.def(key);
                if (ins.op == .bytes_get_to) x.loadByteAt(to, items, at, @sizeOf(Blob)) else x.loadAt(to, items, at, @sizeOf(Array));
                c.put(key, to);
                c.jump(ext.a, i + 2);
            },
            .map_get_to => {
                const ext = code.ins[i + 1];
                c.help(i);
                x.compareImm(Asm.result, 0);
                c.branch(.eq, ext.b);
                c.jump(ext.a, i + 2);
            },
            .call => {
                const refs = code.ins[i + 1].a;
                x.compareFuel(call_cost);
                c.leave(.below_or_same, i, .yield);
                x.compareStack();
                c.leave(.below_or_same, i, .go);
                x.spend(call_cost);
                x.offset(Asm.s, Asm.s, ins.c * 8);
                x.offset(Asm.r, Asm.r, refs * 8);
                x.callEntry(ins.a);
                x.offsetBack(Asm.s, ins.c * 8);
                x.offsetBack(Asm.r, refs * 8);
                c.now = .{};
                const key = if (prog.functions[ins.a].result.isRef()) ref(ins.b) else scalar(ins.b);
                const to = c.def(key);
                x.move(to, Asm.result);
                c.put(key, to);
            },
            .ret, .retr, .reti => {
                if (ins.op == .reti) x.number(Asm.result, Ins.small(ins.a)) else x.move(Asm.result, c.get(if (ins.op == .retr) ref(ins.a) else scalar(ins.a)));
                x.back(framed);
                c.reached = false;
            },
            .wait, .await, .fail, .@"resume" => c.leave(null, i, .go),
            .empty => if (ins.c < heap.nullary.len) {
                // Every use shares one object, which is never collected.
                c.constant(ref(ins.a), heap.variant(ins.c, &.{}, 0).int);
            } else c.help(i),
            .record, .list_new, .case => {
                const args = code.args[ins.c + 1 ..][0..code.args[ins.c]];
                if (!heap.pooled or args.len == 0 or 24 + args.len * 8 > pages.small_max) {
                    c.help(i);
                } else switch (ins.op) {
                    .record => c.make(i, .array, .{ args.len, prog.tys[ins.b].mask }, args),
                    .list_new => c.make(i, .array, .{ args.len, if (ins.b != 0) ~@as(u64, 0) else 0 }, args),
                    else => {
                        const tag = code.args[ins.c + 1 + args.len];
                        c.make(i, .variant, .{ @as(u64, args.len) << 32 | tag, prog.tys[ins.b].cases[tag].mask }, args);
                    },
                }
            },
            .div, .rem, .eqs, .putr, .refine, .encode, .encode_json, .decode, .decode_json, .cancel, .native, .map_get, .map_set, .set_has, .set_add, .array_set, .array_push, .bytes_get, .list_get, .spawn => c.help(i),
        }
        // Its operands' `ext` has no code, and nothing branches to it.
        switch (ins.op) {
            .loop_lt, .loop_len, .loop_gt, .bytes_get_to, .list_get_to, .map_get_to, .call, .spawn => {
                i += 1;
                c.starts[i] = @intCast(x.here());
            },
            else => {},
        }
    }

    for (c.loads.slice()) |entry| {
        c.entries[entry.pc] = @intCast(x.here());
        c.reload(&entry.state);
        x.patch(x.branch(null), c.starts[entry.pc]);
    }
    for (c.allocs.slice(), 0..) |alloc, k| {
        const all = c.allocs.slice();
        const end = if (k + 1 < all.len) all[k + 1].first else c.slows.len();
        for (c.slows.slice()[alloc.first..end]) |at| x.patch(at, x.here());
        c.help(alloc.pc);
        c.reload(&alloc.state);
        x.patch(x.branch(null), alloc.back);
    }
    for (c.fixes.slice()) |fix| x.patch(fix.at, c.starts[fix.to]);
    const start = m.used;
    for (c.ways.slice(), 0..) |way, k| {
        x.patch(way.at, x.here());
        // The two checks of a function's room share a way out, and so do others that follow each other.
        const all = c.ways.slice();
        if (k + 1 < all.len and all[k + 1].pc == way.pc and all[k + 1].status == way.status) continue;
        if (!framed) x.enter(true);
        x.leaveFor(whyOf(way.pc, way.status));
        x.jumpBy(@as(i64, @intCast(m.exit)) - @as(i64, @intCast(start + x.here())));
    }

    // An ARM64 conditional branch reaches a megabyte.
    const made = if (x.here() < 1 << 20) m.add() else null;
    const at = made orelse {
        util.gpa.free(c.starts);
        util.gpa.free(c.entries);
        return;
    };
    code.native = .{ .base = @intCast(at), .starts = c.starts, .entries = c.entries, .framed = framed };
    m.table[index] = @intFromPtr(m.memory.ptr) + at;
}

const X64 = struct {
    out: util.Vec(u8) = .{},

    const rax = 0;
    const rcx = 1;
    const rdx = 2;
    const rsp = 4;
    const rsi = 6;
    const rdi = 7;
    // These outlive a call: a function keeps none for itself.
    const s = 3; // rbx
    const table = 5; // rbp
    const saved_sp = 12;
    const fuel = 13;
    const r = 14;
    const cx = 15;
    const t0 = rax;
    const t1 = rcx;
    const result = rax;
    const pool = [_]u5{ rdx, rsi, rdi, 8, 9, 10, 11 };
    const step = 8;

    fn here(x: *X64) usize {
        return x.out.len();
    }
    fn bytes(x: *X64, b: []const u8) void {
        x.out.pushSlice(b);
    }
    fn imm(x: *X64, n: i32) void {
        x.bytes(std.mem.asBytes(&n));
    }
    fn rex(x: *X64, wide: bool, reg: u5, index: u5, rm: u5) void {
        x.out.push(0x40 | @as(u8, @intFromBool(wide)) << 3 | @as(u8, reg >> 3) << 2 | @as(u8, index >> 3) << 1 | @as(u8, rm >> 3));
    }
    /// An operation on two registers, of which `rm` may be written.
    fn regs(x: *X64, code: []const u8, reg: u5, rm: u5) void {
        x.rex(true, reg, 0, rm);
        x.bytes(code);
        x.out.push(0xc0 | @as(u8, reg & 7) << 3 | @as(u8, rm & 7));
    }
    /// An operation on a register and memory.
    fn mem(x: *X64, wide: bool, code: []const u8, reg: u5, base: u5, at: u32) void {
        x.rex(wide, reg, 0, base);
        x.bytes(code);
        x.place(reg, base & 7, null, at);
    }
    fn place(x: *X64, reg: u5, rm: u5, sib: ?u8, at: u32) void {
        const short = at < 128;
        x.out.push(@as(u8, if (short) 0x40 else 0x80) | @as(u8, reg & 7) << 3 | rm);
        if (sib) |b| x.out.push(b);
        if (short) x.out.push(@intCast(at)) else x.imm(@intCast(at));
    }
    fn load(x: *X64, to: u5, base: u5, at: u32) void {
        x.mem(true, &.{0x8b}, to, base, at);
    }
    fn load32(x: *X64, to: u5, base: u5, at: u32) void {
        x.mem(false, &.{0x8b}, to, base, at);
    }
    fn store(x: *X64, from: u5, base: u5, at: u32) void {
        x.mem(true, &.{0x89}, from, base, at);
    }
    fn loadAt(x: *X64, to: u5, base: u5, index: u5, at: u32) void {
        x.rex(true, to, index, base);
        x.out.push(0x8b);
        x.place(to, 4, 0xc0 | @as(u8, index & 7) << 3 | @as(u8, base & 7), at);
    }
    fn loadByteAt(x: *X64, to: u5, base: u5, index: u5, at: u32) void {
        x.rex(true, to, index, base);
        x.bytes(&.{ 0x0f, 0xb6 });
        x.place(to, 4, @as(u8, index & 7) << 3 | @as(u8, base & 7), at);
    }
    fn move(x: *X64, to: u5, from: u5) void {
        if (to != from) x.regs(&.{0x89}, from, to);
    }
    fn number(x: *X64, to: u5, n: i64) void {
        if (n == 0) return x.regs(&.{0x31}, to, to);
        if (std.math.cast(u32, n)) |small| {
            x.rex(false, 0, 0, to);
            x.out.push(0xb8 | @as(u8, to & 7));
            return x.imm(@bitCast(small));
        }
        if (std.math.cast(i32, n)) |small| {
            x.regs(&.{0xc7}, 0, to);
            return x.imm(small);
        }
        x.rex(true, 0, 0, to);
        x.out.push(0xb8 | @as(u8, to & 7));
        x.bytes(std.mem.asBytes(&n));
    }
    /// One of the operations that take a small number: `which` is its place among them.
    fn withImm(x: *X64, which: u5, reg: u5, n: i32) void {
        if (std.math.cast(i8, n)) |short| {
            x.regs(&.{0x83}, which, reg);
            x.out.push(@bitCast(short));
        } else {
            x.regs(&.{0x81}, which, reg);
            x.imm(n);
        }
    }
    fn add(x: *X64, to: u5, a: u5, b: u5) Cond {
        x.move(to, a);
        x.regs(&.{0x01}, b, to);
        return .overflow;
    }
    fn sub(x: *X64, to: u5, a: u5, b: u5) Cond {
        x.move(to, a);
        x.regs(&.{0x29}, b, to);
        return .overflow;
    }
    fn mul(x: *X64, to: u5, a: u5, b: u5) Cond {
        x.move(to, a);
        x.regs(&.{ 0x0f, 0xaf }, to, b);
        return .overflow;
    }
    fn addImm(x: *X64, to: u5, from: u5, n: i32) void {
        x.move(to, from);
        x.withImm(0, to, n);
    }
    fn offset(x: *X64, to: u5, from: u5, by: u32) void {
        x.move(to, from);
        if (by > 0) x.withImm(0, to, @intCast(by));
    }
    fn offsetBack(x: *X64, reg: u5, by: u32) void {
        if (by > 0) x.withImm(5, reg, @intCast(by));
    }
    fn flip(x: *X64, to: u5, from: u5) void {
        x.move(to, from);
        x.withImm(6, to, 1);
    }
    fn lowByte(x: *X64, to: u5, from: u5) void {
        x.regs(&.{ 0x0f, 0xb6 }, to, from);
    }
    fn compareImm(x: *X64, a: u5, n: i32) void {
        if (n == 0) return x.regs(&.{0x85}, a, a);
        x.withImm(7, a, n);
    }
    fn compare(x: *X64, a: u5, b: u5) void {
        x.regs(&.{0x39}, b, a);
    }
    fn bits(cond: Cond) u8 {
        return switch (cond) {
            .overflow => 0,
            .above_or_same => 3,
            .eq => 4,
            .ne => 5,
            .below_or_same => 6,
            .above => 7,
            .lt => 12,
            .ge => 13,
            .le => 14,
            .gt => 15,
        };
    }
    fn set(x: *X64, to: u5, cond: Cond) void {
        x.regs(&.{ 0x0f, 0x90 | bits(cond) }, 0, to);
        x.regs(&.{ 0x0f, 0xb6 }, to, to);
    }
    fn branch(x: *X64, cond: ?Cond) usize {
        if (cond) |k| x.bytes(&.{ 0x0f, 0x80 | bits(k) }) else x.out.push(0xe9);
        x.imm(0);
        return x.here();
    }
    fn patch(x: *X64, at: usize, to: usize) void {
        const by: i32 = @intCast(@as(i64, @intCast(to)) - @as(i64, @intCast(at)));
        @memcpy(x.out.slice()[at - 4 ..][0..4], std.mem.asBytes(&by));
    }
    /// Jump this far from the start of the jump.
    fn jumpBy(x: *X64, by: i64) void {
        x.out.push(0xe9);
        x.imm(@intCast(by - 5));
    }
    fn compareFuel(x: *X64, n: u32) void {
        x.fuelBy(7, n);
    }
    fn spend(x: *X64, n: u32) void {
        x.fuelBy(5, n);
    }
    fn fuelBy(x: *X64, which: u5, n: u32) void {
        if (n < 128) {
            x.mem(true, &.{0x83}, which, fuel, 0);
            x.out.push(@intCast(n));
        } else {
            x.mem(true, &.{0x81}, which, fuel, 0);
            x.imm(@intCast(n));
        }
    }
    fn compareStack(x: *X64) void {
        x.mem(true, &.{0x3b}, rsp, cx, @offsetOf(Context, "limit"));
    }
    fn callEntry(x: *X64, index: u32) void {
        x.mem(false, &.{0xff}, 2, table, index * 8);
    }
    /// The machine wants its stack aligned at a call to the VM; here it holds only return addresses.
    fn callOut(x: *X64, to: usize) void {
        x.move(saved_sp, rsp);
        x.withImm(4, rsp, -16);
        x.number(rax, @bitCast(to));
        x.bytes(&.{ 0xff, 0xd0 });
        x.move(rsp, saved_sp);
    }
    fn helper(x: *X64, to: usize, ip: usize, code: usize) void {
        x.move(rdi, cx);
        x.move(rsi, s);
        x.move(rdx, r);
        x.number(rcx, @bitCast(ip));
        x.number(8, @bitCast(code));
        x.callOut(to);
    }
    fn enter(_: *X64, _: bool) void {}
    fn back(x: *X64, _: bool) void {
        x.out.push(0xc3);
    }
    fn leaveFor(x: *X64, why: u32) void {
        x.number(t0, why);
    }
    /// From C into machine code; then the way out, whose place this returns.
    fn trampoline(x: *X64, rebuild: usize) usize {
        x.bytes(&.{ 0x53, 0x55, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57 }); // push what is kept
        x.withImm(5, rsp, 8);
        x.move(cx, rdi);
        x.move(s, rsi);
        x.move(r, rdx);
        x.move(fuel, rcx);
        x.move(table, 9);
        x.store(rsp, cx, @offsetOf(Context, "sp0"));
        x.mem(true, &.{0x01}, rsp, cx, @offsetOf(Context, "limit"));
        x.bytes(&.{ 0x41, 0xff, 0xd0 }); // call r8
        x.store(rax, cx, @offsetOf(Context, "result"));
        x.number(rax, 0);
        const end = x.here();
        x.withImm(0, rsp, 8);
        x.bytes(&.{ 0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5d, 0x5b, 0xc3 });
        const exit = x.here();
        x.store(rsp, cx, @offsetOf(Context, "sp"));
        x.move(rdi, cx);
        x.move(rsi, rax);
        x.callOut(rebuild);
        x.load(rsp, cx, @offsetOf(Context, "sp0"));
        x.patch(x.branch(null), end);
        return exit;
    }
};

const Arm64 = struct {
    out: util.Vec(u8) = .{},

    const result = 0;
    // These outlive a call: a function keeps none for itself.
    const s = 19;
    const r = 20;
    const cx = 21;
    const fuel = 22;
    const table = 23;
    const t0 = 16;
    const t1 = 17;
    /// For numbers that don't fit an instruction.
    const t2 = 8;
    const link = 30;
    /// The stack pointer or zero, as the instruction has it.
    const zero = 31;
    const pool = [_]u5{ 1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15 };
    const step = 16;

    fn here(x: *Arm64) usize {
        return x.out.len();
    }
    fn put(x: *Arm64, word: u32) void {
        x.out.pushSlice(std.mem.asBytes(&word));
    }
    fn regs(d: u5, n: u5, m: u5) u32 {
        return @as(u32, m) << 16 | @as(u32, n) << 5 | d;
    }
    fn load(x: *Arm64, to: u5, base: u5, at: u32) void {
        x.put(0xf9400000 | (at / 8) << 10 | regs(to, base, 0));
    }
    fn load32(x: *Arm64, to: u5, base: u5, at: u32) void {
        x.put(0xb9400000 | (at / 4) << 10 | regs(to, base, 0));
    }
    fn store(x: *Arm64, from: u5, base: u5, at: u32) void {
        x.put(0xf9000000 | (at / 8) << 10 | regs(from, base, 0));
    }
    fn loadAt(x: *Arm64, to: u5, base: u5, index: u5, at: u32) void {
        x.put(0x91000000 | at << 10 | regs(t0, base, 0));
        x.put(0xf8607800 | regs(to, t0, index));
    }
    fn loadByteAt(x: *Arm64, to: u5, base: u5, index: u5, at: u32) void {
        x.put(0x91000000 | at << 10 | regs(t0, base, 0));
        x.put(0x38606800 | regs(to, t0, index));
    }
    fn move(x: *Arm64, to: u5, from: u5) void {
        if (to != from) x.put(0xaa000000 | regs(to, zero, from));
    }
    fn number(x: *Arm64, to: u5, n: i64) void {
        const whole: u64 = @bitCast(if (n < 0) ~n else n);
        x.put(@as(u32, if (n < 0) 0x92800000 else 0xd2800000) | @as(u32, @as(u16, @truncate(whole))) << 5 | to);
        for (1..4) |k| {
            const part: u16 = @truncate(whole >> @intCast(16 * k));
            if (part != 0) x.put(0xf2800000 | @as(u32, @intCast(k)) << 21 | @as(u32, if (n < 0) ~part else part) << 5 | to);
        }
    }
    /// A sum or a difference that sets the flags.
    fn sum(x: *Arm64, to: u5, from: u5, n: i32, subtract: bool) void {
        const down = subtract != (n < 0);
        if (@abs(n) < 4096) return x.put(@as(u32, if (down) 0xf1000000 else 0xb1000000) | @abs(n) << 10 | regs(to, from, 0));
        x.number(t2, n);
        x.put(@as(u32, if (subtract) 0xeb000000 else 0xab000000) | regs(to, from, t2));
    }
    fn add(x: *Arm64, to: u5, a: u5, b: u5) Cond {
        x.put(0xab000000 | regs(to, a, b));
        return .overflow;
    }
    fn sub(x: *Arm64, to: u5, a: u5, b: u5) Cond {
        x.put(0xeb000000 | regs(to, a, b));
        return .overflow;
    }
    fn mul(x: *Arm64, to: u5, a: u5, b: u5) Cond {
        x.put(0x9b407c00 | regs(t0, a, b)); // smulh: the high half
        x.put(0x9b007c00 | regs(to, a, b));
        x.put(0xeb80fc00 | regs(zero, t0, to)); // is it the sign of the low one?
        return .ne;
    }
    fn addImm(x: *Arm64, to: u5, from: u5, n: i32) void {
        x.sum(to, from, n, false);
    }
    fn offset(x: *Arm64, to: u5, from: u5, by: u32) void {
        if (by == 0) x.move(to, from) else x.sum(to, from, @intCast(by), false);
    }
    fn offsetBack(x: *Arm64, reg: u5, by: u32) void {
        if (by > 0) x.sum(reg, reg, @intCast(by), true);
    }
    fn flip(x: *Arm64, to: u5, from: u5) void {
        x.put(0xd2400000 | regs(to, from, 0)); // eor #1
    }
    fn lowByte(x: *Arm64, to: u5, from: u5) void {
        x.put(0x92401c00 | regs(to, from, 0)); // and #0xff
    }
    fn compareImm(x: *Arm64, a: u5, n: i32) void {
        x.sum(zero, a, n, true);
    }
    fn compare(x: *Arm64, a: u5, b: u5) void {
        x.put(0xeb000000 | regs(zero, a, b));
    }
    fn bits(cond: Cond) u32 {
        return switch (cond) {
            .eq => 0,
            .ne => 1,
            .above_or_same => 2,
            .overflow => 6,
            .above => 8,
            .below_or_same => 9,
            .ge => 10,
            .lt => 11,
            .gt => 12,
            .le => 13,
        };
    }
    fn set(x: *Arm64, to: u5, cond: Cond) void {
        x.put(0x9a9f07e0 | (bits(cond) ^ 1) << 12 | to);
    }
    fn branch(x: *Arm64, cond: ?Cond) usize {
        x.put(if (cond) |k| 0x54000000 | bits(k) else 0x14000000);
        return x.here();
    }
    fn patch(x: *Arm64, at: usize, to: usize) void {
        const bytes = x.out.slice()[at - 4 ..][0..4];
        var word = std.mem.readInt(u32, bytes, .little);
        const by: u32 = @bitCast(@as(i32, @intCast(@divExact(@as(i64, @intCast(to)) - @as(i64, @intCast(at - 4)), 4))));
        word |= if (word >> 24 == 0x54) (by & 0x7ffff) << 5 else by & 0x3ffffff;
        std.mem.writeInt(u32, bytes, word, .little);
    }
    /// Jump this far from the start of the jump.
    fn jumpBy(x: *Arm64, by: i64) void {
        x.put(0x14000000 | (@as(u32, @bitCast(@as(i32, @intCast(@divExact(by, 4))))) & 0x3ffffff));
    }
    fn compareFuel(x: *Arm64, n: u32) void {
        x.load(t0, fuel, 0);
        x.compareImm(t0, @intCast(n));
    }
    /// The fuel may have been read before the stack was compared, so read it again.
    fn spend(x: *Arm64, n: u32) void {
        x.load(t0, fuel, 0);
        x.sum(t0, t0, @intCast(n), true);
        x.store(t0, fuel, 0);
    }
    fn compareStack(x: *Arm64) void {
        x.load(t1, cx, @offsetOf(Context, "limit"));
        x.put(0x91000000 | regs(t0, zero, 0)); // the stack pointer
        x.compare(t0, t1);
    }
    fn callEntry(x: *Arm64, index: u32) void {
        if (index < 4096) x.load(t0, table, index * 8) else {
            x.number(t0, index);
            x.put(0xf8607800 | regs(t0, table, t0));
        }
        x.put(0xd63f0000 | @as(u32, t0) << 5);
    }
    fn helper(x: *Arm64, to: usize, ip: usize, code: usize) void {
        x.move(0, cx);
        x.move(1, s);
        x.move(2, r);
        x.number(3, @bitCast(ip));
        x.number(4, @bitCast(code));
        x.number(t0, @bitCast(to));
        x.put(0xd63f0000 | @as(u32, t0) << 5);
    }
    fn enter(x: *Arm64, framed: bool) void {
        if (framed) x.put(0xf81f0ffe); // str x30, [sp, #-16]!
    }
    fn back(x: *Arm64, framed: bool) void {
        if (framed) x.put(0xf84107fe); // ldr x30, [sp], #16
        x.put(0xd65f03c0);
    }
    fn leaveFor(x: *Arm64, why: u32) void {
        x.number(t0, why);
    }
    /// From C into machine code; then the way out, whose place this returns.
    fn trampoline(x: *Arm64, rebuild: usize) usize {
        x.put(0xa9bc7bfd); // stp x29, x30, [sp, #-64]!
        x.put(0xa90153f3); // stp x19, x20, [sp, #16]
        x.put(0xa9025bf5); // stp x21, x22, [sp, #32]
        x.put(0xf9001bf7); // str x23, [sp, #48]
        x.move(cx, 0);
        x.move(s, 1);
        x.move(r, 2);
        x.move(fuel, 3);
        x.move(table, 5);
        x.put(0x91000000 | regs(t0, zero, 0)); // the stack pointer
        x.store(t0, cx, @offsetOf(Context, "sp0"));
        x.load(t1, cx, @offsetOf(Context, "limit"));
        x.put(0x8b000000 | regs(t1, t1, t0));
        x.store(t1, cx, @offsetOf(Context, "limit"));
        // As a call would, but a framed function that is entered past its start finds its return address saved.
        x.put(0x10000000 | 4 << 5 | link); // adr x30, 4 instructions on
        x.put(0xb4000000 | 2 << 5 | 6); // cbz x6, over the next
        x.enter(true);
        x.put(0xd61f0000 | @as(u32, 4) << 5); // br x4
        x.store(0, cx, @offsetOf(Context, "result"));
        x.number(0, 0);
        const end = x.here();
        x.put(0xa94153f3);
        x.put(0xa9425bf5);
        x.put(0xf9401bf7);
        x.put(0xa8c47bfd); // ldp x29, x30, [sp], #64
        x.back(false);
        const exit = x.here();
        x.move(0, cx);
        x.move(1, t0);
        x.put(0x91000000 | regs(t0, zero, 0));
        x.store(t0, cx, @offsetOf(Context, "sp"));
        x.number(t0, @bitCast(rebuild));
        x.put(0xd63f0000 | @as(u32, t0) << 5);
        x.load(t0, cx, @offsetOf(Context, "sp0"));
        x.put(0x91000000 | regs(zero, t0, 0));
        x.patch(x.branch(null), end);
        return exit;
    }
};

comptime {
    // What `make` and the loads of an index's bound count on.
    for (.{ value.Array, value.Variant }) |T| std.debug.assert(@sizeOf(T) == 24 and @offsetOf(T, "mask") == 16);
    std.debug.assert(@offsetOf(value.Variant, "tag") == 8 and @offsetOf(value.Variant, "len") == 12);
    std.debug.assert(@offsetOf(value.Array, "len") == 8 and @offsetOf(value.Blob, "len") == 8);
    std.debug.assert(builtin.cpu.arch.endian() == .little or !supported);
}
