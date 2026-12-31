//! A prototype: machine code for functions made only of the few operations below, on x86-64 and
//! ARM64, to find out what it is worth. UVSTACK_JIT=1 keeps every scalar in its slot in memory, and
//! 2 keeps each in a machine register for the whole function.
//!
//! Machine code uses the frame that the interpreter would. Where it can't go on (the slice is over,
//! or an addition overflows) it puts every slot back and returns the index of the instruction to
//! resume at, and the interpreter goes on from there. So only the interpreter traps or suspends.
const std = @import("std");
const builtin = @import("builtin");
const lower = @import("lower.zig");
const util = @import("util.zig");
const Value = @import("value.zig").Value;
const Ins = lower.Ins;

/// The result, with `pc` the instruction to resume at, or `done`.
pub const Out = extern struct { value: u64, pc: u64 };
pub const Entry = *const fn (s: [*]Value, r: [*]Value, fuel: *u64) callconv(.c) Out;
pub const done: u32 = 0x7fff_ffff;
/// How much fuel a call takes, as in the interpreter.
const call_cost = 8;

/// What the interpreter calls, and where another function's machine code calls it.
pub const Native = struct { entry: Entry, body: usize };

const Cond = enum { eq, ne, lt, ge, le, gt, below_or_same, above_or_same, overflow };
const arch = builtin.cpu.arch;
pub const supported = arch == .x86_64 or arch == .aarch64;
const Asm = if (arch == .aarch64) Arm64 else X64;

/// A place in the code that waits to be told where a branch goes.
const Fix = struct { at: usize, to: u32, exit: bool };

const Compiler = struct {
    x: Asm = .{},
    /// Where each instruction begins.
    starts: []usize,
    fixes: util.Vec(Fix) = .{},
    /// Whether scalars are in registers, and which.
    cached: bool,
    slots: []const u5,

    /// The register that holds a scalar, which is `scratch` when it had to be loaded.
    fn use(c: *Compiler, slot: u32, scratch: u5) u5 {
        if (c.cached) return c.slots[slot];
        c.x.load(scratch, Asm.s, slot * 8);
        return scratch;
    }
    /// The register to put a scalar's new value in, before `keep`.
    fn def(c: *Compiler, slot: u32) u5 {
        return if (c.cached) c.slots[slot] else Asm.t0;
    }
    fn keep(c: *Compiler, slot: u32) void {
        if (!c.cached) c.x.store(Asm.t0, Asm.s, slot * 8);
    }
    fn branch(c: *Compiler, cond: ?Cond, to: u32, exit: bool) void {
        c.fixes.push(.{ .at = c.x.branch(cond), .to = to, .exit = exit });
    }
    fn compare(c: *Compiler, ins: Ins, cond: Cond) void {
        c.x.compareImm(c.use(ins.a, Asm.t0), @intCast(Ins.small(ins.b)));
        c.branch(cond, ins.c, false);
    }
    fn set(c: *Compiler, ins: Ins, cond: Cond) void {
        c.x.compare(c.use(ins.b, Asm.t0), c.use(ins.c, Asm.t1));
        c.x.set(c.def(ins.a), cond);
        c.keep(ins.a);
    }
};

/// Neither calls, loops nor traps, so that once begun it always ends.
fn isLeaf(code: *const lower.Code) bool {
    for (code.ins) |ins| switch (ins.op) {
        .jmp, .loadi, .mov, .jeqi, .jnei, .jlti, .le, .eq, .ret => {},
        else => return false,
    };
    return true;
}

/// Machine code for `code`, if it has only operations that this knows. `codes` are all lowered that it calls.
pub fn compile(codes: []lower.Code, code: *lower.Code, cached: bool) ?Native {
    if (!supported) return null;
    const leaf = isLeaf(code);
    for (code.ins, 0..) |ins, i| switch (ins.op) {
        .ext, .jmp, .loadi, .mov, .jeqi, .jnei, .jlti, .le, .eq, .ret, .addi, .loop, .bytes_get_to => {},
        .call => {
            const to = &codes[ins.a];
            if (to.native == null or !isLeaf(to)) return null;
            code.scalars = @max(code.scalars, ins.c + to.scalars);
            code.refs = @max(code.refs, code.ins[i + 1].a + to.refs);
        },
        else => return null,
    };
    const slots: []const u5 = if (leaf) &Asm.leaf_slots else &Asm.slots;
    var used: u32 = 0;
    for (code.ins) |ins| used = @max(used, switch (ins.op) {
        .ret, .jeqi, .jnei, .jlti, .loadi => ins.a + 1,
        .mov, .addi => @max(ins.a, ins.b) + 1,
        .le, .eq => @max(ins.a, ins.b, ins.c) + 1,
        .bytes_get_to => @max(ins.a, ins.c) + 1,
        .call => @max(ins.b, ins.c + codes[ins.a].func.scalar_params) + 1,
        else => 0,
    });
    if (cached and used > slots.len) return null;

    var c: Compiler = .{ .starts = util.alloc(usize, code.ins.len), .cached = cached, .slots = slots };
    defer util.gpa.free(c.starts);
    defer c.fixes.deinit();
    defer c.x.out.deinit();
    const x = &c.x;

    // The entry from the interpreter. A leaf's body takes its arguments in their registers.
    const params = code.func.scalar_params;
    x.enter();
    if (cached) for (0..params) |i| x.load(slots[i], Asm.s, @intCast(i * 8));
    var body: usize = 0;
    if (leaf) {
        const at = x.call();
        x.exit(done);
        body = x.here();
        x.patch(at, body);
    }

    var i: usize = 0;
    while (i < code.ins.len) : (i += 1) {
        const ins = code.ins[i];
        c.starts[i] = x.here();
        switch (ins.op) {
            .jmp => c.branch(null, ins.a, false),
            .loadi => {
                x.number(c.def(ins.a), ins.int());
                c.keep(ins.a);
            },
            .mov => {
                const from = c.use(ins.b, Asm.t0);
                x.move(c.def(ins.a), from);
                c.keep(ins.a);
            },
            .jeqi => c.compare(ins, .eq),
            .jnei => c.compare(ins, .ne),
            .jlti => c.compare(ins, .lt),
            .le => c.set(ins, .le),
            .eq => c.set(ins, .eq),
            .addi => {
                // Into a register of its own: if it overflows, the interpreter does it again.
                x.add(Asm.t0, c.use(ins.b, Asm.t0), @intCast(Ins.small(ins.c)));
                c.branch(.overflow, @intCast(i), true);
                if (cached) x.move(slots[ins.a], Asm.t0);
                c.keep(ins.a);
            },
            .loop => {
                x.compareFuel(ins.b);
                c.branch(.below_or_same, ins.a, true);
                x.spend(ins.b);
                c.branch(null, ins.a, false);
            },
            .bytes_get_to => {
                const to = code.ins[i + 1];
                const at = c.use(ins.c, Asm.t1);
                x.load(Asm.t0, Asm.r, ins.b * 8);
                x.compareLength(at);
                c.branch(.above_or_same, to.b, false);
                x.byteAt(c.def(ins.a), at);
                c.keep(ins.a);
                c.branch(null, to.a, false);
                i += 1;
                c.starts[i] = x.here();
            },
            .call => {
                const to = &codes[ins.a];
                const refs = code.ins[i + 1].a * 8;
                x.compareFuel(call_cost);
                c.branch(.below_or_same, @intCast(i), true);
                x.spend(call_cost);
                if (cached) for (0..to.func.scalar_params) |k| x.move(Asm.leaf_slots[k], slots[ins.c + k]);
                x.shift(Asm.s, ins.c * 8, true);
                x.shift(Asm.r, refs, true);
                x.callFar(to.native.?.body);
                x.shift(Asm.s, ins.c * 8, false);
                x.shift(Asm.r, refs, false);
                if (cached) x.move(slots[ins.b], Asm.result);
                if (!cached) x.store(Asm.result, Asm.s, ins.b * 8);
                i += 1;
                c.starts[i] = x.here();
            },
            .ret => {
                x.move(Asm.result, c.use(ins.a, Asm.t0));
                if (leaf) x.back() else x.exit(done);
            },
            else => unreachable,
        }
    }
    for (c.fixes.slice()) |fix| {
        if (fix.exit) {
            x.patch(fix.at, x.here());
            if (cached) for (0..used) |k| x.store(slots[k], Asm.s, @intCast(k * 8));
            x.exit(fix.to);
        } else x.patch(fix.at, c.starts[fix.to]);
    }

    const memory = executable(x.out.slice()) orelse return null;
    return .{ .entry = @ptrFromInt(memory), .body = memory + body };
}

extern "c" fn mmap(at: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
extern "c" fn mprotect(at: *anyopaque, len: usize, prot: c_int) c_int;
extern "c" fn sys_icache_invalidate(at: *anyopaque, len: usize) void;

/// Pages of their own for the code: written first, and only then made executable.
fn executable(bytes: []const u8) ?usize {
    const read_write = 3;
    const read_execute = 5;
    const private_anonymous: c_int = if (builtin.os.tag == .macos) 0x1002 else 0x22;
    const memory = mmap(null, bytes.len, read_write, private_anonymous, -1, 0);
    if (@intFromPtr(memory) == std.math.maxInt(usize)) return null;
    @memcpy(@as([*]u8, @ptrCast(memory)), bytes);
    if (mprotect(memory, bytes.len, read_execute) != 0) return null;
    if (builtin.os.tag == .macos) {
        sys_icache_invalidate(memory, bytes.len);
    } else if (arch == .aarch64) {
        var line = @intFromPtr(memory) & ~@as(usize, 15);
        const end = @intFromPtr(memory) + bytes.len;
        while (line < end) : (line += 16) asm volatile ("dc cvau, %[a]\ndsb ish\nic ivau, %[a]\ndsb ish"
            :
            : [a] "r" (line),
            : .{ .memory = true });
        asm volatile ("isb");
    }
    return @intFromPtr(memory);
}

const X64 = struct {
    out: util.Vec(u8) = .{},

    const rax = 0;
    const s = 7; // rdi
    const r = 6; // rsi
    const fuel = 2; // rdx
    const t0 = rax;
    const t1 = 1; // rcx, which has a slot only where scalars are never loaded
    const result = rax;
    /// Of a function that calls: rbx, rbp and r12 to r15, which a leaf leaves alone.
    const slots = [_]u5{ 3, 5, 12, 13, 14, 15 };
    const leaf_slots = [_]u5{ 8, 9, 10, 11, 1 };

    fn here(x: *X64) usize {
        return x.out.len();
    }
    fn put(x: *X64, bytes: []const u8) void {
        x.out.pushSlice(bytes);
    }
    fn word(x: *X64, n: i32) void {
        x.put(std.mem.asBytes(&n));
    }
    /// REX.W, an opcode and two registers, with `mode` 3 for the register `rm` and 2 for memory at it plus an offset.
    fn op(x: *X64, code: []const u8, reg: u5, rm: u5, mode: u8) void {
        x.put(&.{0x48 | @as(u8, reg >> 3) << 2 | @as(u8, rm >> 3)});
        x.put(code);
        x.put(&.{mode << 6 | @as(u8, reg & 7) << 3 | @as(u8, rm & 7)});
    }
    fn load(x: *X64, to: u5, base: u5, offset: u32) void {
        x.op(&.{0x8b}, to, base, 2);
        x.word(@intCast(offset));
    }
    fn store(x: *X64, from: u5, base: u5, offset: u32) void {
        x.op(&.{0x89}, from, base, 2);
        x.word(@intCast(offset));
    }
    fn move(x: *X64, to: u5, from: u5) void {
        if (to != from) x.op(&.{0x89}, from, to, 3);
    }
    fn number(x: *X64, to: u5, n: i64) void {
        if (std.math.cast(i32, n)) |small| {
            x.op(&.{0xc7}, 0, to, 3);
            return x.word(small);
        }
        x.put(&.{ 0x48 | @as(u8, to >> 3), 0xb8 | @as(u8, to & 7) });
        x.put(std.mem.asBytes(&n));
    }
    fn add(x: *X64, to: u5, from: u5, n: i32) void {
        x.move(to, from);
        x.op(&.{0x81}, 0, to, 3);
        x.word(n);
    }
    fn compareImm(x: *X64, a: u5, n: i32) void {
        x.op(&.{0x81}, 7, a, 3);
        x.word(n);
    }
    fn compare(x: *X64, a: u5, b: u5) void {
        x.op(&.{0x39}, b, a, 3);
    }
    fn number4(cond: Cond) u8 {
        return switch (cond) {
            .eq => 4,
            .ne => 5,
            .lt => 12,
            .ge => 13,
            .le => 14,
            .gt => 15,
            .below_or_same => 6,
            .above_or_same => 3,
            .overflow => 0,
        };
    }
    fn set(x: *X64, to: u5, cond: Cond) void {
        x.op(&.{ 0x0f, 0x90 | number4(cond) }, 0, to, 3);
        x.op(&.{ 0x0f, 0xb6 }, to, to, 3);
    }
    fn branch(x: *X64, cond: ?Cond) usize {
        if (cond) |c| x.put(&.{ 0x0f, 0x80 | number4(c) }) else x.put(&.{0xe9});
        x.word(0);
        return x.here();
    }
    fn call(x: *X64) usize {
        x.put(&.{0xe8});
        x.word(0);
        return x.here();
    }
    fn patch(x: *X64, at: usize, to: usize) void {
        const distance: i32 = @intCast(@as(i64, @intCast(to)) - @as(i64, @intCast(at)));
        @memcpy(x.out.slice()[at - 4 ..][0..4], std.mem.asBytes(&distance));
    }
    fn callFar(x: *X64, to: usize) void {
        x.number(rax, @bitCast(to));
        x.put(&.{ 0xff, 0xd0 });
    }
    fn compareFuel(x: *X64, n: u32) void {
        x.op(&.{0x81}, 7, fuel, 2);
        x.word(0);
        x.word(@intCast(n));
    }
    fn spend(x: *X64, n: u32) void {
        x.op(&.{0x81}, 5, fuel, 2);
        x.word(0);
        x.word(@intCast(n));
    }
    /// Compare an index with the length of the bytes in `t0`.
    fn compareLength(x: *X64, at: u5) void {
        x.op(&.{0x3b}, at, t0, 2);
        x.word(8);
    }
    fn byteAt(x: *X64, to: u5, at: u5) void {
        // movzx to, byte [rax + at + 16]
        x.put(&.{ 0x48 | @as(u8, to >> 3) << 2 | @as(u8, at >> 3) << 1, 0x0f, 0xb6, 0x44 | @as(u8, to & 7) << 3, @as(u8, at & 7) << 3, 16 });
    }
    fn shift(x: *X64, base: u5, by: u32, up: bool) void {
        if (by == 0) return;
        x.op(&.{0x81}, if (up) 0 else 5, base, 3);
        x.word(@intCast(by));
    }
    fn enter(x: *X64) void {
        x.put(&.{ 0x53, 0x55, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57, 0x50 }); // the slots, and 8 bytes to align
    }
    fn exit(x: *X64, pc: u32) void {
        x.number(fuel, pc);
        x.put(&.{ 0x59, 0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5d, 0x5b, 0xc3 });
    }
    fn back(x: *X64) void {
        x.put(&.{0xc3});
    }
};

const Arm64 = struct {
    out: util.Vec(u8) = .{},

    // x0 has to be the first argument and the result, so the slots' base moves out of its way.
    const s = 3;
    const r = 1;
    const fuel = 2;
    const t0 = 16;
    const t1 = 17;
    const result = 0;
    const slots = [_]u5{ 19, 20, 21, 22, 23, 24 };
    const leaf_slots = [_]u5{ 9, 10, 11, 12, 13 };
    const zero = 31;

    fn here(x: *Arm64) usize {
        return x.out.len();
    }
    fn put(x: *Arm64, bits: u32) void {
        x.out.pushSlice(std.mem.asBytes(&bits));
    }
    fn regs(d: u5, n: u5, m: u5) u32 {
        return @as(u32, m) << 16 | @as(u32, n) << 5 | d;
    }
    fn load(x: *Arm64, to: u5, base: u5, offset: u32) void {
        x.put(0xf9400000 | (offset / 8) << 10 | regs(to, base, 0));
    }
    fn store(x: *Arm64, from: u5, base: u5, offset: u32) void {
        x.put(0xf9000000 | (offset / 8) << 10 | regs(from, base, 0));
    }
    fn move(x: *Arm64, to: u5, from: u5) void {
        if (to != from) x.put(0xaa000000 | regs(to, zero, from));
    }
    fn number(x: *Arm64, to: u5, n: i64) void {
        const bits: u64 = @bitCast(if (n < 0) ~n else n);
        x.put(@as(u32, if (n < 0) 0x92800000 else 0xd2800000) | @as(u32, @as(u16, @truncate(bits))) << 5 | to);
        for (1..4) |k| {
            const part: u16 = @truncate(bits >> @intCast(16 * k));
            if (part != 0) x.put(0xf2800000 | @as(u32, @intCast(k)) << 21 | @as(u32, if (n < 0) ~part else part) << 5 | to);
        }
    }
    /// ADDS or SUBS of a small number, or of one in `x8`.
    fn arithmetic(x: *Arm64, to: u5, from: u5, n: i32, subtract: bool) void {
        const down = subtract != (n < 0);
        if (@abs(n) < 4096) return x.put(@as(u32, if (down) 0xf1000000 else 0xb1000000) | @abs(n) << 10 | regs(to, from, 0));
        x.number(8, n);
        x.put(@as(u32, if (subtract) 0xeb000000 else 0xab000000) | regs(to, from, 8));
    }
    fn add(x: *Arm64, to: u5, from: u5, n: i32) void {
        x.arithmetic(to, from, n, false);
    }
    fn compareImm(x: *Arm64, a: u5, n: i32) void {
        x.arithmetic(zero, a, n, true);
    }
    fn compare(x: *Arm64, a: u5, b: u5) void {
        x.put(0xeb000000 | regs(zero, a, b));
    }
    fn number4(cond: Cond) u32 {
        return switch (cond) {
            .eq => 0,
            .ne => 1,
            .above_or_same => 2,
            .overflow => 6,
            .below_or_same => 9,
            .ge => 10,
            .lt => 11,
            .gt => 12,
            .le => 13,
        };
    }
    fn set(x: *Arm64, to: u5, cond: Cond) void {
        x.put(0x9a9f07e0 | (number4(cond) ^ 1) << 12 | to);
    }
    fn branch(x: *Arm64, cond: ?Cond) usize {
        x.put(if (cond) |c| 0x54000000 | number4(c) else 0x14000000);
        return x.here();
    }
    fn call(x: *Arm64) usize {
        x.put(0x94000000);
        return x.here();
    }
    fn patch(x: *Arm64, at: usize, to: usize) void {
        const bytes = x.out.slice()[at - 4 ..][0..4];
        var bits = std.mem.readInt(u32, bytes, .little);
        const distance: i32 = @intCast(@divExact(@as(i64, @intCast(to)) - @as(i64, @intCast(at - 4)), 4));
        const conditional = bits >> 24 == 0x54;
        bits |= if (conditional) (@as(u32, @bitCast(distance)) & 0x7ffff) << 5 else @as(u32, @bitCast(distance)) & 0x3ffffff;
        std.mem.writeInt(u32, bytes, bits, .little);
    }
    fn callFar(x: *Arm64, to: usize) void {
        x.number(t0, @bitCast(to));
        x.put(0xd63f0000 | @as(u32, t0) << 5);
    }
    fn compareFuel(x: *Arm64, n: u32) void {
        x.load(t0, fuel, 0);
        x.compareImm(t0, @intCast(n));
    }
    /// After `compareFuel`, which left what there is in `t0`.
    fn spend(x: *Arm64, n: u32) void {
        x.arithmetic(t0, t0, @intCast(n), true);
        x.store(t0, fuel, 0);
    }
    /// Compare an index with the length of the bytes in `t0`.
    fn compareLength(x: *Arm64, at: u5) void {
        x.load(8, t0, 8);
        x.compare(at, 8);
    }
    fn byteAt(x: *Arm64, to: u5, at: u5) void {
        x.put(0x91000000 | 16 << 10 | regs(t0, t0, 0));
        x.put(0x38606800 | regs(to, t0, at));
    }
    fn shift(x: *Arm64, base: u5, by: u32, up: bool) void {
        if (by > 0) x.put(@as(u32, if (up) 0x91000000 else 0xd1000000) | by << 10 | regs(base, base, 0));
    }
    fn enter(x: *Arm64) void {
        x.put(0xa9bc7bfd); // stp x29, x30, [sp, #-64]!
        x.put(0xa90153f3); // stp x19, x20, [sp, #16]
        x.put(0xa9025bf5); // stp x21, x22, [sp, #32]
        x.put(0xa90363f7); // stp x23, x24, [sp, #48]
        x.move(s, 0);
    }
    fn exit(x: *Arm64, pc: u32) void {
        x.number(1, pc);
        x.put(0xa94153f3);
        x.put(0xa9425bf5);
        x.put(0xa94363f7);
        x.put(0xa8c47bfd); // ldp x29, x30, [sp], #64
        x.back();
    }
    fn back(x: *Arm64) void {
        x.put(0xd65f03c0);
    }
};
