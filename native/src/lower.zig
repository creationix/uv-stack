//! From verified stack code to register code: what the interpreter runs.
//!
//! The verifier has worked out how deep both operand stacks are at every
//! instruction, so an operand's place in the frame is known when the module
//! loads. A frame's scalars are its scalar locals and then its operands, and
//! its references likewise; here both are simply slots, and an instruction
//! names the slots that it reads and writes. A GET then takes no instruction
//! of its own: whatever uses the value reads the local. What a SET would store
//! goes straight to the local, a comparison and the branch on it are one
//! instruction, and an Option that is matched where it is made is never built.
//!
//! An operand waits as a description (`Operand`) until something needs it in
//! its own slot. Every operand is there, and every SET done, wherever control
//! can arrive from elsewhere or leave the frame: at a branch and its target,
//! at a call (whose arguments become the callee's first locals) and at a wait.
//! So the collector finds a frame as the verifier described it.
//!
//! A function is lowered when it first runs.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const verify = @import("verify.zig");
const value = @import("value.zig");
const Value = value.Value;

/// `a`, `b` and `c` are slots unless a comment says otherwise. A name that ends in `r` works on
/// references, one that ends in `i` has a constant for its last operand, and `j...` branches.
pub const Op = enum(u8) {
    /// More operands of the instruction before.
    ext,
    mov, // a = b
    movr,
    loadi, // a = the Int in b and c
    loadr, // a = constant b
    add, // a = b + c
    addi,
    sub,
    mul,
    div,
    rem,
    lowb, // a = the low byte of b
    not, // a = not b
    lt, // a = b < c
    le,
    eq,
    eqs, // the same bytes
    jmp, // to a
    /// To a, which is at or before this; `b` is how much fuel the loop took.
    loop,
    /// The end of a loop that counts: a += constant c, and back to the `ext`'s a, which is the test
    /// that the loop begins with, unless that now fails; then to its c. Its b is the fuel. The test:
    loop_lt, // a < b
    loop_len, // a < the length of list b
    loop_gt, // a > constant b
    jlt, // to c if a < b
    jle,
    jeq,
    jne,
    jlti, // to c if a < constant b
    jlei,
    jgti,
    jgei,
    jeqi,
    jnei,
    jeqs, // to c if a and b are the same bytes
    jnes,
    jeqk, // to c if a has the bytes of constant b
    jnek,
    jgelen, // to c if a >= the length of list b
    jempty, // to c if a has no bytes
    jfull,
    @"switch", // to targets[b + the tag of a]
    part, // a = field c of the case b
    partr,
    record, // a = type b of args[c]
    case, // a = case d of type b, of args[c]
    empty, // a = case c, without fields
    field, // a = field c of b
    fieldr,
    list_len, // a = the length of b
    list_at, // a = b[c]
    list_atr,
    list_new, // a = args[c]; b is the mask to give it
    refine, // a = b as type c, if it is valid
    encode, // a = b, of type c, as bytes; d is 1 for a scalar
    encode_json,
    decode,
    decode_json,
    call, // b = function a; its frame starts at c and at the `ext`'s a
    spawn,
    ret, // a
    retr,
    reti, // constant a
    fail,
    @"resume",
    cancel,
    native, // a = import b of args[c]; d says what it returns: nothing, a scalar or a reference
    wait, // waits[a]
    await, // import a of args[c]; to targets[b + the event's kind]
    bytes_len, // a = the length of b
    map_len,
    map_get, // a = b[c]; d is a `Keyed`
    /// a = b[c], and to the `ext`'s a if there is one, else to its b.
    map_get_to,
    map_set, // a[b] = c
    set_has, // a = whether b has c
    set_add, // a, b
    bytes_get,
    bytes_get_to,
    list_get,
    list_get_to,
};

pub const Ins = extern struct {
    op: Op,
    d: u8 = 0,
    e: u16 = 0,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,

    pub inline fn int(ins: Ins) i64 {
        return @bitCast(@as(u64, ins.c) << 32 | ins.b);
    }
    pub inline fn small(x: u32) i64 {
        return @as(i32, @bitCast(x));
    }
};
/// What `d` says of a map or set: how it finds a key, and whether a value is a reference.
pub const Keyed = packed struct(u8) { string: bool, ref: bool, _: u6 = 0 };

/// In `args`, a slot of references.
pub const ref_bit: u32 = 1 << 31;
const none = std.math.maxInt(u32);

/// A function as the interpreter runs it.
pub const Code = struct {
    func: *const verify.Function,
    /// Empty until the function is lowered.
    ins: []const Ins = &.{},
    consts: []const Value,
    /// How many scalars and references a frame takes.
    scalars: u32,
    refs: u32,
    /// Lists of slots, each after its length.
    args: []const u32 = &.{},
    targets: []const u32 = &.{},
    waits: []const []const module.Arm = &.{},
    /// Where each cleanup's handler is.
    handlers: []const u32 = &.{},
    /// Each instruction's place in the function's body.
    places: []const Place = &.{},

    const Place = struct {
        /// What it does there, for a trap in it.
        at: u32,
        /// If control can arrive here from elsewhere, the place that it arrives at.
        entry: u32,
    };

    /// Where a frame stands that is at `pc`, for the collector: a caller at its
    /// call, any other about to go on.
    pub fn place(c: *const Code, pc: u32, caller: bool) u32 {
        const p = c.places[pc];
        return if (caller or p.entry == none) p.at else p.entry;
    }
};

const Operand = union(enum) { slot: u32, int: i64, constant: u32 };

/// One of the two operand stacks: the first `done` operands are in their own
/// slots, and `rest` describes the others.
const Half = struct {
    ref: bool,
    locals: u32,
    depth: u32 = 0,
    done: u32 = 0,
    rest: [32]Operand = undefined,

    fn own(h: *const Half, i: u32) u32 {
        return h.locals + i;
    }
    fn get(h: *const Half, i: u32) Operand {
        return if (i < h.done) .{ .slot = h.own(i) } else h.rest[i - h.done];
    }
    fn pop(h: *Half) Operand {
        const o = h.get(h.depth - 1);
        h.depth -= 1;
        h.done = @min(h.done, h.depth);
        return o;
    }
    fn enter(h: *Half, depth: u32) void {
        h.depth = depth;
        h.done = depth;
    }
};

/// A comparison's sense, or a branch's. Negating flips the lowest bit.
const Cond = enum(u3) {
    lt,
    ge,
    gt,
    le,
    eq,
    ne,
    fn not(c: Cond) Cond {
        return @enumFromInt(@backingInt(c) ^ 1);
    }
    /// The same with the operands the other way round.
    fn swapped(c: Cond) Cond {
        return switch (c) {
            .lt => .gt,
            .gt => .lt,
            .ge => .le,
            .le => .ge,
            else => c,
        };
    }
};
const Branch = struct { target: u32, when: bool, next: u32 };

/// Loading the fields of a case where its branch of a SWITCH begins.
const Spread = struct { src: u32, fields: usize, mask: u64 };
/// Code out of line: a case's fields, if any, and then on to `target`.
const Stub = struct { from: u32, target: u32, spread: ?Spread };
const stub_bit: u32 = 1 << 31;

const Lowering = struct {
    p: *const verify.Program,
    f: *const verify.Function,
    pc: u32 = 0,
    s: Half,
    r: Half,
    out: util.Vec(Ins) = .{},
    places: util.Vec(Code.Place) = .{},
    args: util.Vec(u32) = .{},
    targets: util.Vec(u32) = .{},
    stubs: util.Vec(Stub) = .{},
    /// Whether control can arrive at each instruction other than from the one before.
    leader: []bool,
    /// Where each leader's code starts.
    starts: []u32,
    spreads: std.AutoHashMapUnmanaged(u32, Spread) = .empty,
    /// Leaders whose first instruction has been done where control came from.
    given: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn half(l: *Lowering, ref: bool) *Half {
        return if (ref) &l.r else &l.s;
    }
    fn emit(l: *Lowering, ins: Ins) void {
        l.out.push(ins);
        l.places.push(.{ .at = l.pc, .entry = none });
    }
    fn load(l: *Lowering, ref: bool, slot: u32, o: Operand) void {
        switch (o) {
            .slot => |from| if (from != slot) l.emit(.{ .op = if (ref) .movr else .mov, .a = slot, .b = from }),
            .int => |n| {
                const bits: u64 = @bitCast(n);
                l.emit(.{ .op = .loadi, .a = slot, .b = @truncate(bits), .c = @intCast(bits >> 32) });
            },
            .constant => |k| l.emit(.{ .op = .loadr, .a = slot, .b = k }),
        }
    }
    /// Put every waiting operand in its own slot.
    fn settle(l: *Lowering, h: *Half) void {
        for (h.done..h.depth) |i| l.load(h.ref, h.own(@intCast(i)), h.rest[i - h.done]);
        h.done = h.depth;
    }
    fn settleAll(l: *Lowering) void {
        l.settle(&l.s);
        l.settle(&l.r);
    }
    fn push(l: *Lowering, ref: bool, o: Operand) void {
        const h = l.half(ref);
        if (h.depth - h.done == h.rest.len) l.settle(h);
        if (h.done == h.depth and o == .slot and o.slot == h.own(h.depth)) h.done += 1 else h.rest[h.depth - h.done] = o;
        h.depth += 1;
    }
    /// Pop an operand into a slot: where it is, or for a constant its own.
    fn pop(l: *Lowering, ref: bool) u32 {
        const h = l.half(ref);
        const o = h.pop();
        return l.slotOf(ref, o);
    }
    /// `o` was just popped, so the slot it had is free.
    fn slotOf(l: *Lowering, ref: bool, o: Operand) u32 {
        if (o == .slot) return o.slot;
        const h = l.half(ref);
        l.load(ref, h.own(h.depth), o);
        return h.own(h.depth);
    }
    /// Local `x` is about to change: save it for the operands that are its old value.
    fn changing(l: *Lowering, ref: bool, x: u32) void {
        const h = l.half(ref);
        for (h.done..h.depth) |i| {
            const o = &h.rest[i - h.done];
            if (o.* != .slot or o.slot != x) continue;
            l.load(ref, h.own(@intCast(i)), o.*);
            o.* = .{ .slot = h.own(@intCast(i)) };
        }
    }
    /// Whether reference local `x` may still be read from `pc` on.
    fn live(l: *const Lowering, pc: u32, x: u32) bool {
        return l.f.liveAt(pc)[x / 64] >> @intCast(x % 64) & 1 != 0;
    }
    /// The next instruction, if control reaches it only from this one.
    fn after(l: *const Lowering, pc: u32) ?module.Instr {
        return if (pc + 1 < l.f.code.len and !l.leader[pc + 1]) l.f.code[pc + 1] else null;
    }
    /// Push a result, and say which slot it goes to. A SET that follows is done with it. Its
    /// operands have been popped, and nothing comes between this and the instruction.
    fn dest(l: *Lowering, ref: bool) u32 {
        const h = l.half(ref);
        if (l.after(l.pc)) |ins| {
            const set = ins.op == if (ref) module.Op.setr else .set;
            const tee = ins.op == if (ref) module.Op.teer else .tee;
            if (set or tee) {
                const wanted = !ref or l.live(l.pc + 2, ins.a);
                if (wanted) l.changing(ref, ins.a);
                l.pc += 1;
                if (wanted) {
                    if (tee) l.push(ref, .{ .slot = ins.a });
                    return ins.a;
                }
                if (set) return h.own(h.depth);
            }
        }
        const slot = h.own(h.depth);
        l.push(ref, .{ .slot = slot });
        return slot;
    }
    /// Emit an instruction whose result is in `a`.
    fn result(l: *Lowering, ref: bool, ins: Ins) void {
        const at = l.pc;
        var made = ins;
        made.a = l.dest(ref);
        const next = l.pc;
        l.pc = at; // a trap is the instruction's own
        l.emit(made);
        l.pc = next;
    }

    /// The branch on a Bool that the instruction at `pc` leaves on the stack, if that comes next.
    fn branch(l: *const Lowering) ?Branch {
        var pc = l.pc;
        var when = true;
        while (l.after(pc)) |ins| {
            pc += 1;
            switch (ins.op) {
                .not => when = !when,
                .jtrue => return .{ .target = ins.a, .when = when, .next = pc },
                .jfalse => return .{ .target = ins.a, .when = !when, .next = pc },
                else => return null,
            }
        }
        return null;
    }
    /// Emit `yes`, which branches to its `c`, or if that is not ahead, `no` around a LOOP.
    fn jump(l: *Lowering, target: u32, yes: Ins, no: Ins) void {
        var ins = if (target > l.pc) yes else no;
        ins.c = if (target > l.pc) target else l.pc + 1;
        l.emit(ins);
        if (target <= l.pc) l.goto(target);
    }
    fn goto(l: *Lowering, target: u32) void {
        if (target > l.pc) return l.emit(.{ .op = .jmp, .a = target });
        const cost = l.pc + 1 - target;
        if (!l.count(target, cost)) l.emit(.{ .op = .loop, .a = target, .b = cost });
    }
    /// End a loop that adds to a local last and tests it first with one instruction. Nothing else
    /// leads here, so the ADD just emitted can become it.
    fn count(l: *Lowering, head: u32, cost: u32) bool {
        const n = l.out.len();
        if (l.leader[l.pc] or l.starts[head] == n or n == 0) return false;
        const add = &l.out.slice()[n - 1];
        const @"test" = l.out.slice()[l.starts[head]];
        if (add.op != .addi or add.a != add.b) return false;
        const i = add.a;
        const op: Op, const over: u32 = switch (@"test".op) {
            .jle => if (@"test".b == i and @"test".a != i) .{ .loop_lt, @"test".a } else return false,
            .jgelen => if (@"test".a == i) .{ .loop_len, @"test".b } else return false,
            .jlei => if (@"test".a == i) .{ .loop_gt, @"test".b } else return false,
            else => return false,
        };
        add.* = .{ .op = op, .a = i, .b = over, .c = add.c };
        l.emit(.{ .op = .ext, .a = head, .b = cost, .c = @"test".c });
        return true;
    }
    fn imm(o: Operand) ?u32 {
        if (o != .int) return null;
        return @bitCast(std.math.cast(i32, o.int) orelse return null);
    }
    /// Compare the top two scalars and branch to `target` if `cond` holds.
    fn compareTo(l: *Lowering, cond0: Cond, target: u32) void {
        var cond = cond0;
        var y = l.s.pop();
        const y_slot = l.s.own(l.s.depth);
        var x = l.s.pop();
        const x_slot = l.s.own(l.s.depth);
        if (imm(x) != null and imm(y) == null) {
            std.mem.swap(Operand, &x, &y);
            cond = cond.swapped();
        }
        if (x != .slot) {
            l.load(false, x_slot, x);
            x = .{ .slot = x_slot };
        }
        if (imm(y)) |n| {
            l.settleAll();
            return l.jump(target, .{ .op = immediate(cond), .a = x.slot, .b = n }, .{ .op = immediate(cond.not()), .a = x.slot, .b = n });
        }
        if (y != .slot) {
            l.load(false, y_slot, y);
            y = .{ .slot = y_slot };
        }
        l.settleAll();
        l.jump(target, slots(cond, x.slot, y.slot), slots(cond.not(), x.slot, y.slot));
    }
    fn immediate(c: Cond) Op {
        return switch (c) {
            .lt => .jlti,
            .le => .jlei,
            .gt => .jgti,
            .ge => .jgei,
            .eq => .jeqi,
            .ne => .jnei,
        };
    }
    fn slots(c: Cond, a: u32, b: u32) Ins {
        return switch (c) {
            .lt => .{ .op = .jlt, .a = a, .b = b },
            .le => .{ .op = .jle, .a = a, .b = b },
            .gt => .{ .op = .jlt, .a = b, .b = a },
            .ge => .{ .op = .jle, .a = b, .b = a },
            .eq => .{ .op = .jeq, .a = a, .b = b },
            .ne => .{ .op = .jne, .a = a, .b = b },
        };
    }
    fn compare(l: *Lowering, cond: Cond) void {
        if (l.branch()) |b| {
            l.pc = b.next;
            return l.compareTo(if (b.when) cond else cond.not(), b.target);
        }
        const y = l.pop(false);
        const x = l.pop(false);
        l.result(false, switch (cond) {
            .lt => .{ .op = .lt, .b = x, .c = y },
            .gt => .{ .op = .lt, .b = y, .c = x },
            .le => .{ .op = .le, .b = x, .c = y },
            .ge => .{ .op = .le, .b = y, .c = x },
            .eq => .{ .op = .eq, .b = x, .c = y },
            .ne => unreachable, // no instruction leaves it as a Bool
        });
    }
    /// Branch on a Bool made by an instruction that has a branch of its own.
    fn test_(l: *Lowering, b: Branch, yes: Op, no: Op, a: u32, y: u32) void {
        l.pc = b.next;
        l.settleAll();
        const one: Ins = .{ .op = yes, .a = a, .b = y };
        const other: Ins = .{ .op = no, .a = a, .b = y };
        if (b.when) l.jump(b.target, one, other) else l.jump(b.target, other, one);
    }
    fn arithmetic(l: *Lowering, op: Op) void {
        const y = l.pop(false);
        const x = l.pop(false);
        l.result(false, .{ .op = op, .b = x, .c = y });
    }
    /// `slot` is a free one, for a constant too long for the instruction.
    fn addConstant(l: *Lowering, x: u32, n: i64, slot: u32) Ins {
        if (imm(.{ .int = n })) |k| return .{ .op = .addi, .b = x, .c = k };
        l.load(false, slot, .{ .int = n });
        return .{ .op = .add, .b = x, .c = slot };
    }

    /// Pop the operands of types `ts`, and list their slots. Returns where the list is.
    fn list(l: *Lowering, ts: []const *const types.Ty) u32 {
        const at = l.args.len();
        l.args.push(@intCast(ts.len));
        for (ts) |_| l.args.push(0);
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            const ref = ts[i].isRef();
            const slot = l.pop(ref);
            l.args.slice()[at + 1 + i] = if (ref) slot | ref_bit else slot;
        }
        return @intCast(at);
    }

    /// Load a case's fields where the branch for it begins: into the locals that the code at `at`
    /// sets, when it may be looked at, and otherwise the operand slots. Returns how many
    /// instructions there that did.
    fn spread(l: *Lowering, sp: Spread, target: u32, at: ?u32) u32 {
        const depth = l.f.depths[target];
        var left: [2]util.Vec(u32) = .{ .{}, .{} };
        defer for (&left) |*v| v.deinit();
        for (0..sp.fields) |i| left[@intFromBool(value.refAt(sp.mask, i))].push(@intCast(i));
        var done: u32 = 0;
        if (at) |first| while (left[0].len() + left[1].len() > 0) {
            const pc = first + done;
            if (done > 0 and l.leader[pc]) break;
            const ins = l.f.code[pc];
            const ref = switch (ins.op) {
                .set, .drop => false,
                .setr, .dropr => true,
                else => break,
            };
            // Setting the local that holds the case would lose the rest.
            if (ins.op == .setr and ins.a == sp.src and left[0].len() + left[1].len() > 1) break;
            const field = left[@intFromBool(ref)].pop() orelse break;
            if (ins.op == .set or (ins.op == .setr and l.live(pc + 1, ins.a))) l.part(ref, ins.a, sp.src, field);
            done += 1;
        };
        const s0 = l.s.own(depth.s - @as(u32, @intCast(fieldsOf(sp, false))));
        for (left[0].slice(), 0..) |field, i| l.part(false, s0 + @as(u32, @intCast(i)), sp.src, field);
        const r0 = l.r.own(depth.r - @as(u32, @intCast(fieldsOf(sp, true))));
        // The case may be in the first one's slot, so that comes last.
        for (left[1].slice(), 0..) |field, i| if (r0 + i != sp.src) l.part(true, r0 + @as(u32, @intCast(i)), sp.src, field);
        for (left[1].slice(), 0..) |field, i| if (r0 + i == sp.src) l.part(true, sp.src, sp.src, field);
        return done;
    }
    fn fieldsOf(sp: Spread, ref: bool) usize {
        var n: usize = 0;
        for (0..sp.fields) |i| if (value.refAt(sp.mask, i) == ref) {
            n += 1;
        };
        return n;
    }
    fn part(l: *Lowering, ref: bool, slot: u32, src: u32, field: u32) void {
        l.emit(.{ .op = if (ref) .partr else .part, .a = slot, .b = src, .c = field });
    }
    /// Only one instruction leads to `target`, which is still to come.
    fn alone(l: *const Lowering, target: u32) bool {
        return target > l.pc and l.f.preds[target] == 1;
    }
    /// Where a branch of a table goes: there, or by way of a stub.
    fn arrive(l: *Lowering, target: u32, sp: ?Spread) u32 {
        if (sp == null and target > l.pc) return target;
        l.stubs.push(.{ .from = l.pc, .target = target, .spread = sp });
        return @as(u32, @intCast(l.stubs.len() - 1)) | stub_bit;
    }

    /// The SWITCH that an Option is made for, if that comes next and is all that reads it.
    fn matched(l: *const Lowering) ?u32 {
        var pc = l.pc;
        while (l.after(pc)) |ins| {
            pc += 1;
            switch (ins.op) {
                .teer => if (l.live(pc + 1, ins.a)) return null,
                .@"switch" => return pc,
                else => return null,
            }
        }
        return null;
    }
    /// An instruction that finds a value or does not: `op` makes an Option, and `to` branches.
    fn find(l: *Lowering, op: Op, to: Op, ref: bool, ins: Ins) void {
        var made = ins;
        const at = l.matched() orelse {
            made.op = op;
            return l.result(true, made);
        };
        l.settleAll();
        made.op = to;
        const trap_at = l.pc;
        l.pc = at;
        const targets = l.f.tables[l.f.code[at].b];
        const h = l.half(ref);
        made.a = h.own(h.depth);
        const some = targets[1];
        if (l.alone(some)) {
            const first = l.f.code[some];
            const set = first.op == if (ref) module.Op.setr else .set;
            if (set and (!ref or l.live(some + 1, first.a))) made.a = first.a;
            if (set or first.op == if (ref) module.Op.dropr else .drop) l.given.put(util.gpa, some, {}) catch util.oom();
        }
        const ext: Ins = .{ .op = .ext, .a = l.arrive(some, null), .b = l.arrive(targets[0], null) };
        l.pc = trap_at;
        l.emit(made);
        l.emit(ext);
        l.pc = at;
    }

    fn native(l: *Lowering, index: u32) void {
        const imp = &l.p.imports[index];
        const T = types.Kind;
        const by_string = struct {
            fn of(k: T) ?bool {
                return switch (k) {
                    .int => false,
                    .string, .bytes, .newtype => true,
                    else => null,
                };
            }
        }.of;
        switch (imp.op) {
            .byte_to_int => return, // the same bits
            .int_low_byte => {
                const x = l.pop(false);
                return l.result(false, .{ .op = .lowb, .b = x });
            },
            .bytes_len => {
                const x = l.pop(true);
                return l.result(false, .{ .op = .bytes_len, .b = x });
            },
            .string_is_empty, .bytes_is_empty => if (l.branch()) |b| {
                const x = l.pop(true);
                return l.test_(b, .jempty, .jfull, x, 0);
            },
            .map_len => {
                const x = l.pop(true);
                return l.result(false, .{ .op = .map_len, .b = x });
            },
            .bytes_get => {
                const i = l.pop(false);
                const x = l.pop(true);
                return l.find(.bytes_get, .bytes_get_to, false, .{ .op = .ext, .b = x, .c = i });
            },
            .list_get => {
                const ref = imp.binds.get('T').isRef();
                const i = l.pop(false);
                const x = l.pop(true);
                return l.find(.list_get, .list_get_to, ref, .{ .op = .ext, .b = x, .c = i, .d = @bitCast(Keyed{ .string = false, .ref = ref }) });
            },
            .map_get => if (by_string(imp.binds.get('K').kind)) |string| {
                const ref = imp.binds.get('V').isRef();
                const k = l.pop(string);
                const m = l.pop(true);
                return l.find(.map_get, .map_get_to, ref, .{ .op = .ext, .b = m, .c = k, .d = @bitCast(Keyed{ .string = string, .ref = ref }) });
            },
            .map_set => if (by_string(imp.binds.get('K').kind)) |string| {
                const ref = imp.binds.get('V').isRef();
                const v = l.pop(ref);
                const k = l.pop(string);
                const m = l.pop(true);
                l.emit(.{ .op = .map_set, .a = m, .b = k, .c = v, .d = @bitCast(Keyed{ .string = string, .ref = ref }) });
                return l.push(false, .{ .int = 0 });
            },
            .set_contains => if (by_string(imp.binds.get('T').kind)) |string| {
                const k = l.pop(string);
                const m = l.pop(true);
                return l.result(false, .{ .op = .set_has, .b = m, .c = k, .d = @bitCast(Keyed{ .string = string, .ref = false }) });
            },
            .set_insert => if (by_string(imp.binds.get('T').kind)) |string| {
                const k = l.pop(string);
                const m = l.pop(true);
                l.emit(.{ .op = .set_add, .a = m, .b = k, .d = @bitCast(Keyed{ .string = string, .ref = false }) });
                return l.push(false, .{ .int = 0 });
            },
            .list_new => {
                const args = l.list(imp.params);
                return l.result(true, .{ .op = .list_new, .b = @intFromBool(imp.binds.get('T').isRef()), .c = args });
            },
            else => {},
        }
        const args = l.list(imp.params);
        if (imp.result.kind == .unit) {
            l.emit(.{ .op = .native, .b = index, .c = args });
            return l.push(false, .{ .int = 0 });
        }
        const ref = imp.result.isRef();
        l.result(ref, .{ .op = .native, .b = index, .c = args, .d = if (ref) 2 else 1 });
    }

    /// Lower the instruction at `pc`, and whichever after it are done with it. Returns
    /// whether control goes on to the next.
    fn step(l: *Lowering) bool {
        const ins = l.f.code[l.pc];
        switch (ins.op) {
            .unit => l.push(false, .{ .int = 0 }),
            .boolean, .byte => l.push(false, .{ .int = ins.a }),
            .int => l.push(false, .{ .int = l.f.consts[ins.a].int }),
            .string, .bytes => l.push(true, .{ .constant = ins.a }),
            .get, .getr => l.push(ins.op == .getr, .{ .slot = ins.a }),
            .set, .setr, .tee, .teer => {
                const ref = ins.op == .setr or ins.op == .teer;
                const o = l.half(ref).pop();
                const keep = ins.op == .tee or ins.op == .teer;
                if (ref and !l.live(l.pc + 1, ins.a)) {
                    if (keep) l.push(ref, o);
                    return true;
                }
                if (o != .slot or o.slot != ins.a) {
                    l.changing(ref, ins.a);
                    l.load(ref, ins.a, o);
                }
                if (keep) l.push(ref, if (o == .slot) .{ .slot = ins.a } else o);
            },
            .drop, .dropr => _ = l.half(ins.op == .dropr).pop(),
            .dup, .dupr => {
                const h = l.half(ins.op == .dupr);
                l.push(h.ref, h.get(h.depth - 1));
            },
            .swap, .swapr => {
                const h = l.half(ins.op == .swapr);
                l.settle(h);
                const top = h.own(h.depth - 1);
                l.load(h.ref, top + 1, .{ .slot = top });
                l.load(h.ref, top, .{ .slot = top - 1 });
                l.load(h.ref, top - 1, .{ .slot = top + 1 });
            },
            .iadd => {
                const y = l.s.get(l.s.depth - 1);
                if (imm(y) == null) l.arithmetic(.add) else {
                    _ = l.s.pop();
                    const x = l.pop(false);
                    l.result(false, l.addConstant(x, y.int, l.s.own(l.s.depth + 1)));
                }
            },
            .iaddi => {
                const x = l.pop(false);
                l.result(false, l.addConstant(x, l.f.consts[ins.a].int, l.s.own(l.s.depth + 1)));
            },
            .inc => {
                l.changing(false, ins.a);
                var add = l.addConstant(ins.a, l.f.consts[ins.b].int, l.s.own(l.s.depth));
                add.a = ins.a;
                l.emit(add);
            },
            .isub => l.arithmetic(.sub),
            .imul => l.arithmetic(.mul),
            .idiv => l.arithmetic(.div),
            .irem => l.arithmetic(.rem),
            .not => {
                const x = l.pop(false);
                l.result(false, .{ .op = .not, .b = x });
            },
            .ilt, .blt => l.compare(.lt),
            .igt, .bgt => l.compare(.gt),
            .ile, .ble => l.compare(.le),
            .ige, .bge => l.compare(.ge),
            .eq_int, .eq_bool, .eq_byte => l.compare(.eq),
            .jilt => l.compareTo(.lt, ins.a),
            .jigt => l.compareTo(.gt, ins.a),
            .jile => l.compareTo(.le, ins.a),
            .jige => l.compareTo(.ge, ins.a),
            .jieq => l.compareTo(.eq, ins.a),
            .jine => l.compareTo(.ne, ins.a),
            .eq_bytes => {
                var y = l.r.pop();
                const y_slot = l.r.own(l.r.depth);
                var x = l.r.pop();
                const b = l.branch() orelse {
                    if (y != .slot) {
                        l.load(true, y_slot, y);
                        y = .{ .slot = y_slot };
                    }
                    const a = l.slotOf(true, x);
                    l.result(false, .{ .op = .eqs, .b = a, .c = y.slot });
                    return true;
                };
                if (x == .constant) std.mem.swap(Operand, &x, &y);
                const a = l.slotOf(true, x);
                if (y == .constant) l.test_(b, .jeqk, .jnek, a, y.constant) else l.test_(b, .jeqs, .jnes, a, y.slot);
            },
            .jmp => {
                l.settleAll();
                l.goto(ins.a);
                return false;
            },
            .jtrue, .jfalse => {
                l.push(false, .{ .int = 0 });
                l.compareTo(if (ins.op == .jtrue) .ne else .eq, ins.a);
            },
            .@"switch" => {
                const src = l.pop(true);
                l.settleAll();
                const table = l.targets.len();
                for (l.p.tys[ins.a].cases, l.f.tables[ins.b]) |c, target| {
                    const sp: Spread = .{ .src = src, .fields = c.fields.len, .mask = c.mask };
                    if (c.fields.len > 0 and l.alone(target)) {
                        l.spreads.put(util.gpa, target, sp) catch util.oom();
                        l.targets.push(target);
                    } else l.targets.push(l.arrive(target, if (c.fields.len > 0) sp else null));
                }
                l.emit(.{ .op = .@"switch", .a = src, .b = @intCast(table) });
                return false;
            },
            .record => {
                const args = l.list(l.p.tys[ins.a].items);
                l.result(true, .{ .op = .record, .b = ins.a, .c = args });
            },
            .case => {
                const fields = l.p.tys[ins.a].cases[ins.b].fields;
                if (fields.len == 0) {
                    l.result(true, .{ .op = .empty, .c = ins.b });
                    return true;
                }
                const args = l.list(fields);
                // The ordinal goes after the slots.
                l.args.push(ins.b);
                l.result(true, .{ .op = .case, .b = ins.a, .c = args });
            },
            .field, .fieldr => {
                const x = l.pop(true);
                l.result(ins.op == .fieldr, .{ .op = if (ins.op == .fieldr) .fieldr else .field, .b = x, .c = ins.b });
            },
            .list_len => {
                const x = l.pop(true);
                if (l.after(l.pc)) |next| if (next.op == .jige) {
                    // A loop over a list: leave it at the end.
                    l.pc += 1;
                    const i = l.pop(false);
                    l.settleAll();
                    if (next.a > l.pc) {
                        l.emit(.{ .op = .jgelen, .a = i, .b = x, .c = next.a });
                        return true;
                    }
                    const slot = l.s.own(l.s.depth + 1);
                    l.emit(.{ .op = .list_len, .a = slot, .b = x });
                    l.jump(next.a, slots(.ge, i, slot), slots(.lt, i, slot));
                    return true;
                };
                l.result(false, .{ .op = .list_len, .b = x });
            },
            .list_at, .list_atr => {
                const i = l.pop(false);
                const x = l.pop(true);
                l.result(ins.op == .list_atr, .{ .op = if (ins.op == .list_atr) .list_atr else .list_at, .b = x, .c = i });
            },
            .refine, .decode, .decode_json => {
                const x = l.pop(true);
                l.result(true, .{ .op = switch (ins.op) {
                    .refine => .refine,
                    .decode => .decode,
                    else => .decode_json,
                }, .b = x, .c = ins.a });
            },
            .base => {}, // a refinement is represented by its base string
            .encode, .encode_json => {
                const ref = l.p.tys[ins.a].isRef();
                const x = l.pop(ref);
                l.result(true, .{ .op = if (ins.op == .encode) .encode else .encode_json, .b = x, .c = ins.a, .d = @intFromBool(!ref) });
            },
            .call, .spawn => {
                const callee = &l.p.functions[ins.a];
                l.settleAll();
                l.s.enter(l.s.depth - callee.scalar_params);
                l.r.enter(l.r.depth - callee.ref_params);
                const s0 = l.s.own(l.s.depth);
                const r0 = l.r.own(l.r.depth);
                const at = l.pc;
                const slot = l.dest(ins.op == .spawn or callee.result.isRef());
                const next = l.pc;
                l.pc = at;
                l.emit(.{ .op = if (ins.op == .call) .call else .spawn, .a = ins.a, .b = slot, .c = s0 });
                l.emit(.{ .op = .ext, .a = r0 });
                l.pc = next;
            },
            .ret => {
                const o = l.s.pop();
                if (imm(o)) |n| l.emit(.{ .op = .reti, .a = n }) else l.emit(.{ .op = .ret, .a = l.slotOf(false, o) });
                return false;
            },
            .ret_unit => {
                l.emit(.{ .op = .reti });
                return false;
            },
            .retr, .fail => {
                const x = l.pop(true);
                l.emit(.{ .op = if (ins.op == .retr) .retr else .fail, .a = x });
                return false;
            },
            .@"resume" => {
                l.emit(.{ .op = .@"resume" });
                return false;
            },
            .cancel => {
                const x = l.pop(true);
                l.emit(.{ .op = .cancel, .a = x });
                l.push(false, .{ .int = 0 });
            },
            .native, .uv => l.native(ins.a),
            .wait_event => {
                l.emit(.{ .op = .wait, .a = ins.a });
                return false;
            },
            .await => {
                const args = l.list(l.p.imports[ins.a].params);
                const table = l.targets.len();
                l.targets.pushSlice(l.f.tables[ins.b]);
                l.emit(.{ .op = .await, .a = ins.a, .b = @intCast(table), .c = args });
                return false;
            },
            _ => unreachable, // rejected by the verifier
        }
        return true;
    }
    fn body(l: *Lowering) void {
        const code = l.f.code;
        var open = false; // control comes from the instruction before
        while (l.pc < code.len) : (l.pc += 1) {
            if (l.leader[l.pc]) {
                if (open) l.settleAll();
                const at = l.pc;
                const depth = l.f.depths[at];
                l.s.enter(depth.s);
                l.r.enter(depth.r);
                l.starts[at] = @intCast(l.out.len());
                var skip: u32 = 0;
                if (l.spreads.get(at)) |sp| skip = l.spread(sp, at, at) else if (l.given.contains(at)) skip = 1;
                if (skip > 0) {
                    l.pc += skip - 1;
                    const now = l.f.depths[at + skip];
                    l.s.enter(now.s);
                    l.r.enter(now.r);
                    open = true;
                    continue;
                }
            }
            open = l.step();
        }
    }
};

/// The instructions that control can reach other than from the one before.
fn leaders(f: *const verify.Function) []bool {
    const leader = util.alloc(bool, f.code.len);
    @memset(leader, false);
    leader[0] = true;
    for (f.code, 0..) |ins, pc| switch (ins.op) {
        .jmp => leader[ins.a] = true,
        .jtrue, .jfalse, .jilt, .jigt, .jile, .jige, .jieq, .jine => {
            leader[ins.a] = true;
            leader[pc + 1] = true;
        },
        .@"switch", .await => for (f.tables[ins.b]) |t| {
            leader[t] = true;
        },
        .wait_event => for (f.waits[ins.a]) |arm| {
            leader[arm.target] = true;
        },
        else => {},
    };
    for (f.cleanups) |c| leader[c.handler] = true;
    return leader;
}

pub fn lower(p: *const verify.Program, c: *Code) void {
    const f = c.func;
    const starts = util.alloc(u32, f.code.len);
    defer util.gpa.free(starts);
    @memset(starts, none);
    var l: Lowering = .{
        .p = p,
        .f = f,
        .s = .{ .ref = false, .locals = f.scalar_locals },
        .r = .{ .ref = true, .locals = f.ref_locals },
        .leader = leaders(f),
        .starts = starts,
    };
    defer {
        util.gpa.free(l.leader);
        l.stubs.deinit();
        l.spreads.deinit(util.gpa);
        l.given.deinit(util.gpa);
    }
    l.body();
    const stubs = util.alloc(u32, l.stubs.len());
    defer util.gpa.free(stubs);
    for (l.stubs.slice(), stubs) |stub, *at| {
        at.* = @intCast(l.out.len());
        l.pc = stub.from;
        if (stub.spread) |sp| _ = l.spread(sp, stub.target, null);
        l.goto(stub.target);
    }
    // Branches named places in the body until all of it had been laid out.
    const laid = util.dupe(Ins, l.out.slice());
    defer util.gpa.free(laid);
    const find = struct {
        out: []const Ins,
        starts: []const u32,
        stubs: []const u32,

        /// A branch to a jump goes where that does.
        fn find(x: @This(), target: *u32) void {
            var to = x.at(target.*);
            for (0..8) |_| {
                if (x.out[to].op != .jmp) break;
                to = x.at(x.out[to].a);
            }
            target.* = to;
        }
        fn at(x: @This(), target: u32) u32 {
            return if (target & stub_bit != 0) x.stubs[target & ~stub_bit] else x.starts[target];
        }
    }{ .out = laid, .starts = starts, .stubs = stubs };
    for (l.out.slice(), 0..) |*ins, i| switch (ins.op) {
        .loop => find.find(&ins.a),
        .loop_lt, .loop_len, .loop_gt => {
            find.find(&l.out.slice()[i + 1].a);
            find.find(&l.out.slice()[i + 1].c);
        },
        .jmp => {
            find.find(&ins.a);
            // To return there is to return here.
            switch (laid[ins.a].op) {
                .ret, .retr, .reti => ins.* = laid[ins.a],
                else => {},
            }
        },
        .jlt, .jle, .jeq, .jne, .jlti, .jlei, .jgti, .jgei, .jeqi, .jnei, .jeqs, .jnes, .jeqk, .jnek, .jgelen, .jempty, .jfull => find.find(&ins.c),
        .map_get_to, .bytes_get_to, .list_get_to => {
            find.find(&l.out.slice()[i + 1].a);
            find.find(&l.out.slice()[i + 1].b);
        },
        else => {},
    };
    for (l.targets.slice()) |*t| find.find(t);
    const waits = util.alloc([]const module.Arm, f.waits.len);
    for (f.waits, waits) |arms, *out| {
        const copy = util.dupe(module.Arm, arms);
        for (copy) |*arm| find.find(&arm.target);
        out.* = copy;
    }
    const handlers = util.alloc(u32, f.cleanups.len);
    for (f.cleanups, handlers) |cleanup, *h| h.* = starts[cleanup.handler];
    // In order, so where two leaders share an instruction the later one, which it belongs to, stays.
    for (starts, 0..) |at, pc| if (at != none and at < l.places.len()) {
        l.places.slice()[at].entry = @intCast(pc);
    };
    c.args = l.args.toOwned();
    c.targets = l.targets.toOwned();
    c.waits = waits;
    c.handlers = handlers;
    c.places = l.places.toOwned();
    c.ins = l.out.toOwned();
}
