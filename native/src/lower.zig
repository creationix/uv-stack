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
//! A function is lowered when it first runs. A call to a small one that neither
//! loops nor waits (`plan`) is replaced by its body, in the slots the call would
//! have used; an argument that it only reads stays where it was. Nothing can
//! interrupt such a body, so the collector never sees a frame inside one, and a
//! trap there is one at the call.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const verify = @import("verify.zig");
const value = @import("value.zig");
const corelib = @import("corelib.zig");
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
    is, // whether b holds case c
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
    jis, // to c if a holds case b
    jisnt,
    jempty, // to c if a has no bytes
    jfull,
    @"switch", // to targets[b + the tag of a]
    switchi, // to targets[b + a]
    search, // to targets[b + i] if args[c + 1 + i] is the tag of a, or if d is set a itself, and past them if none of args[c] is
    part, // a = field c of the case b
    partr,
    record, // a = type b of args[c]
    case, // a = case d of type b, of args[c]
    empty, // a = case c, without fields
    field, // a = field c of b
    fieldr,
    put, // field c of a = b
    putr,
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
    array_at, // a = b[c]
    array_atr,
    array_set, // a[b] = c
    array_push, // a, b
    bytes_at, // a = b[c]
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
    /// Its machine code, if it has any.
    native: ?@import("jit.zig").Native = null,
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
    /// Where the function's locals start, and where they end.
    base: u32 = 0,
    locals: u32,
    /// Of an inlined function, the parameters that are not in slots of their own.
    params: []const ?Operand = &.{},
    depth: u32 = 0,
    done: u32 = 0,
    rest: [32]Operand = undefined,

    fn own(h: *const Half, i: u32) u32 {
        return h.locals + i;
    }
    fn local(h: *const Half, x: u32) Operand {
        return if (x < h.params.len) h.params[x] orelse .{ .slot = h.base + x } else .{ .slot = h.base + x };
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
const Stub = struct {
    /// The place that a trap here is at.
    at: u32,
    target: u32,
    /// The fuel to go there, if that is back.
    cost: u32,
    spread: ?Spread,
    /// Where the fields go.
    s: u32 = 0,
    r: u32 = 0,
};
const stub_bit: u32 = 1 << 31;

/// What a function's code and that of the functions inlined in it have in common.
/// A place here is an index into `starts`: an instruction of the function itself,
/// or of one inlined, whose places follow those before.
const Output = struct {
    codes: []const Code,
    out: util.Vec(Ins) = .{},
    places: util.Vec(Code.Place) = .{},
    args: util.Vec(u32) = .{},
    targets: util.Vec(u32) = .{},
    stubs: util.Vec(Stub) = .{},
    /// Where each place that control can arrive at starts.
    starts: util.Vec(u32) = .{},
    consts: util.Vec(Value) = .{},
    /// Where the constants of each function inlined start.
    const_bases: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// How many slots the frame needs.
    scalars: u32,
    refs: u32,
    /// Where the last inlined function to return from more than one place ends.
    joined: usize = none,

    fn deinit(x: *Output) void {
        x.stubs.deinit();
        x.starts.deinit();
        x.consts.deinit();
        x.const_bases.deinit(util.gpa);
    }
};

/// The call that a function is inlined for.
const Site = struct {
    /// The place of the call, for a trap.
    at: u32,
    /// Where the result goes, if anywhere.
    to: ?u32,
    ref: bool,
    /// What it returned, if it has only one place to do so and `to` is null.
    value: ?Operand = null,
    /// Whether anything jumps to its end.
    joins: bool = false,
};

const Lowering = struct {
    p: *const verify.Program,
    f: *const verify.Function,
    x: *Output,
    /// Where the function's places start, and its constants.
    base: u32 = 0,
    consts: u32 = 0,
    site: ?*Site = null,
    pc: u32 = 0,
    s: Half,
    r: Half,
    /// Whether control can arrive at each instruction other than from the one before.
    leader: []bool,
    spreads: std.AutoHashMapUnmanaged(u32, Spread) = .empty,
    /// Leaders whose first instruction has been done where control came from.
    given: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn half(l: *Lowering, ref: bool) *Half {
        return if (ref) &l.r else &l.s;
    }
    fn emit(l: *Lowering, ins: Ins) void {
        l.x.out.push(ins);
        l.x.places.push(.{ .at = if (l.site) |site| site.at else l.pc, .entry = none });
    }
    fn localSlot(l: *Lowering, ref: bool, x: u32) u32 {
        return l.half(ref).base + x;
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
                const x = l.localSlot(ref, ins.a);
                if (wanted) l.changing(ref, x);
                l.pc += 1;
                if (wanted) {
                    if (tee) l.push(ref, .{ .slot = x });
                    return x;
                }
                if (set) return h.own(h.depth);
            }
            // What an inlined function returns goes straight to where the call wants it.
            if (l.site) |site| if (site.to) |to| if (ins.op == if (ref) module.Op.retr else .ret) {
                l.push(ref, .{ .slot = to });
                return to;
            };
        }
        const to = h.own(h.depth);
        l.push(ref, .{ .slot = to });
        return to;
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
        ins.c = l.base + if (target > l.pc) target else l.pc + 1;
        l.emit(ins);
        if (target <= l.pc) l.goto(target);
    }
    fn goto(l: *Lowering, target: u32) void {
        if (target > l.pc) return l.emit(.{ .op = .jmp, .a = l.base + target });
        const cost = l.pc + 1 - target;
        if (!l.count(target, cost)) l.emit(.{ .op = .loop, .a = target, .b = cost });
    }
    /// End a loop that adds to a local last and tests it first with one instruction. Nothing else
    /// leads here, so the ADD just emitted can become it.
    fn count(l: *Lowering, head: u32, cost: u32) bool {
        const n = l.x.out.len();
        const start = l.x.starts.slice()[head];
        if (l.leader[l.pc] or start == n or n == 0 or l.x.joined == n) return false;
        const add = &l.x.out.slice()[n - 1];
        const @"test" = l.x.out.slice()[start];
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
        const at = l.x.args.len();
        l.x.args.push(@intCast(ts.len));
        for (ts) |_| l.x.args.push(0);
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            const ref = ts[i].isRef();
            const slot = l.pop(ref);
            l.x.args.slice()[at + 1 + i] = if (ref) slot | ref_bit else slot;
        }
        return @intCast(at);
    }

    /// Load a case's fields where the branch for it begins: into the locals that the code at `at`
    /// sets, when it may be looked at, and otherwise the slots from `s0` and `r0` on. Returns how
    /// many instructions there that did.
    fn spread(l: *Lowering, sp: Spread, s0: u32, r0: u32, at: ?u32) u32 {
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
            if (ins.op == .setr and l.localSlot(true, ins.a) == sp.src and left[0].len() + left[1].len() > 1) break;
            const field = left[@intFromBool(ref)].pop() orelse break;
            if (ins.op == .set or (ins.op == .setr and l.live(pc + 1, ins.a))) l.part(ref, l.localSlot(ref, ins.a), sp.src, field);
            done += 1;
        };
        for (left[0].slice(), 0..) |field, i| l.part(false, s0 + @as(u32, @intCast(i)), sp.src, field);
        // The case may be in the first one's slot, so that comes last.
        for (left[1].slice(), 0..) |field, i| if (r0 + i != sp.src) l.part(true, r0 + @as(u32, @intCast(i)), sp.src, field);
        for (left[1].slice(), 0..) |field, i| if (r0 + i == sp.src) l.part(true, sp.src, sp.src, field);
        return done;
    }
    /// The first operand slot of a case's fields, of one kind, on arrival at `target`.
    fn fieldSlot(l: *Lowering, sp: Spread, ref: bool, target: u32) u32 {
        const depth = l.f.depths[target];
        return l.half(ref).own((if (ref) depth.r else depth.s) - @as(u32, @intCast(fieldsOf(sp, ref))));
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
        if (sp == null and target > l.pc) return l.base + target;
        l.x.stubs.push(.{
            .at = if (l.site) |site| site.at else l.pc,
            .target = l.base + target,
            .cost = if (target > l.pc) 0 else l.pc + 1 - target,
            .spread = sp,
            .s = if (sp) |fields| l.fieldSlot(fields, false, target) else 0,
            .r = if (sp) |fields| l.fieldSlot(fields, true, target) else 0,
        });
        return @as(u32, @intCast(l.x.stubs.len() - 1)) | stub_bit;
    }

    /// Where a branch goes for case `c` of what `src` holds: its fields are loaded on arrival.
    fn arriveWith(l: *Lowering, c: *const types.Case, src: u32, target: u32) u32 {
        if (c.fields.len == 0) return l.arrive(target, null);
        const sp: Spread = .{ .src = src, .fields = c.fields.len, .mask = c.mask };
        if (!l.alone(target)) return l.arrive(target, sp);
        l.spreads.put(util.gpa, target, sp) catch util.oom();
        return l.base + target;
    }

    /// The SWITCH that an Option is made for, if that comes next and is all that reads it.
    fn matched(l: *const Lowering) ?u32 {
        var pc = l.pc;
        while (l.after(pc)) |ins| {
            pc += 1;
            switch (ins.op) {
                .teer => if (l.live(pc + 1, ins.a)) return null,
                .@"switch", .select => return pc,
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
        const branch_at = l.f.code[at];
        // With a SELECT for None alone, what was found goes unused.
        var unused = false;
        const targets: [2]u32 = if (branch_at.op == .select) blk: {
            const sel = l.f.selects[branch_at.b];
            const arm = sel.arms[0];
            unused = arm.case == 0;
            break :blk if (unused) .{ arm.target, sel.other } else .{ sel.other, arm.target };
        } else l.f.tables[branch_at.b][0..2].*;
        const h = l.half(ref);
        made.a = h.own(h.depth);
        const some = targets[1];
        if (!unused and l.alone(some)) {
            const first = l.f.code[some];
            const set = first.op == if (ref) module.Op.setr else .set;
            if (set and (!ref or l.live(some + 1, first.a))) made.a = l.localSlot(ref, first.a);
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
        const by_string = struct {
            fn of(ty: *const types.Ty) ?bool {
                return switch (corelib.keysOf(ty)) {
                    .scalar => false,
                    .bytes => true,
                    .other => null,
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
            .map_len, .array_len => {
                const x = l.pop(true);
                return l.result(false, .{ .op = .map_len, .b = x });
            },
            .index_array => {
                const ref = imp.binds.get('T').isRef();
                const i = l.pop(false);
                const x = l.pop(true);
                return l.result(ref, .{ .op = if (ref) .array_atr else .array_at, .b = x, .c = i });
            },
            .index_bytes => {
                const i = l.pop(false);
                const x = l.pop(true);
                return l.result(false, .{ .op = .bytes_at, .b = x, .c = i });
            },
            .index_set, .array_push => {
                const ref = imp.binds.get('T').isRef();
                const v = l.pop(ref);
                const how: u8 = @bitCast(Keyed{ .string = false, .ref = ref });
                if (imp.op == .index_set) {
                    const i = l.pop(false);
                    l.emit(.{ .op = .array_set, .a = l.pop(true), .b = i, .c = v, .d = how });
                } else l.emit(.{ .op = .array_push, .a = l.pop(true), .b = v, .d = how });
                return l.push(false, .{ .int = 0 });
            },
            // An array is a map whose keys are its places.
            .array_get => {
                const ref = imp.binds.get('T').isRef();
                const i = l.pop(false);
                const x = l.pop(true);
                return l.find(.map_get, .map_get_to, ref, .{ .op = .ext, .b = x, .c = i, .d = @bitCast(Keyed{ .string = false, .ref = ref }) });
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
            .map_get => if (by_string(imp.binds.get('K'))) |string| {
                const ref = imp.binds.get('V').isRef();
                const k = l.pop(string);
                const m = l.pop(true);
                return l.find(.map_get, .map_get_to, ref, .{ .op = .ext, .b = m, .c = k, .d = @bitCast(Keyed{ .string = string, .ref = ref }) });
            },
            .map_set => if (by_string(imp.binds.get('K'))) |string| {
                const ref = imp.binds.get('V').isRef();
                const v = l.pop(ref);
                const k = l.pop(string);
                const m = l.pop(true);
                l.emit(.{ .op = .map_set, .a = m, .b = k, .c = v, .d = @bitCast(Keyed{ .string = string, .ref = ref }) });
                return l.push(false, .{ .int = 0 });
            },
            .set_contains => if (by_string(imp.binds.get('T'))) |string| {
                const k = l.pop(string);
                const m = l.pop(true);
                return l.result(false, .{ .op = .set_has, .b = m, .c = k, .d = @bitCast(Keyed{ .string = string, .ref = false }) });
            },
            .set_insert => if (by_string(imp.binds.get('T'))) |string| {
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
            .string, .bytes => l.push(true, .{ .constant = l.consts + ins.a }),
            .get, .getr => l.push(ins.op == .getr, l.half(ins.op == .getr).local(ins.a)),
            .set, .setr, .tee, .teer => {
                const ref = ins.op == .setr or ins.op == .teer;
                const o = l.half(ref).pop();
                const keep = ins.op == .tee or ins.op == .teer;
                if (ref and !l.live(l.pc + 1, ins.a)) {
                    if (keep) l.push(ref, o);
                    return true;
                }
                const x = l.localSlot(ref, ins.a);
                if (o != .slot or o.slot != x) {
                    l.changing(ref, x);
                    l.load(ref, x, o);
                }
                if (keep) l.push(ref, if (o == .slot) .{ .slot = x } else o);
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
                const x = l.localSlot(false, ins.a);
                l.changing(false, x);
                var add = l.addConstant(x, l.f.consts[ins.b].int, l.s.own(l.s.depth));
                add.a = x;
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
            .eq => l.compare(.eq),
            .jilt => l.compareTo(.lt, ins.a),
            .jigt => l.compareTo(.gt, ins.a),
            .jile => l.compareTo(.le, ins.a),
            .jige => l.compareTo(.ge, ins.a),
            .jeq => l.compareTo(.eq, ins.a),
            .jne => l.compareTo(.ne, ins.a),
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
                const plain = l.p.tys[ins.a].plain;
                const src = l.pop(!plain);
                l.settleAll();
                const table = l.x.targets.len();
                for (l.p.tys[ins.a].cases, l.f.tables[ins.b]) |c, target| l.x.targets.push(l.arriveWith(&c, src, target));
                l.emit(.{ .op = if (plain) .switchi else .@"switch", .a = src, .b = @intCast(table) });
                return false;
            },
            .select => {
                const ty = l.p.tys[ins.a];
                const sel = l.f.selects[ins.b];
                const src = l.pop(!ty.plain);
                l.settleAll();
                if (!ty.plain and sel.arms.len == 1 and sel.arms[0].target == l.pc + 1 and l.alone(l.pc + 1)) {
                    // One case goes on, and the others elsewhere.
                    const k = sel.arms[0].case;
                    _ = l.arriveWith(&ty.cases[k], src, l.pc + 1);
                    l.jump(sel.other, .{ .op = .jisnt, .a = src, .b = k }, .{ .op = .jis, .a = src, .b = k });
                    return true;
                }
                const other = l.arrive(sel.other, null);
                // A table of every case, unless that is much longer than the list.
                if (ty.cases.len <= 64 + 8 * sel.arms.len) {
                    const table = l.x.targets.len();
                    for (ty.cases) |_| l.x.targets.push(other);
                    for (sel.arms) |arm| {
                        const to = l.arriveWith(&ty.cases[arm.case], src, arm.target);
                        l.x.targets.slice()[table + arm.case] = to;
                    }
                    l.emit(.{ .op = if (ty.plain) .switchi else .@"switch", .a = src, .b = @intCast(table) });
                } else {
                    const list_at = l.x.args.len();
                    l.x.args.push(@intCast(sel.arms.len));
                    for (sel.arms) |arm| l.x.args.push(arm.case);
                    const table = l.x.targets.len();
                    for (sel.arms) |arm| l.x.targets.push(l.arriveWith(&ty.cases[arm.case], src, arm.target));
                    l.x.targets.push(other);
                    l.emit(.{ .op = .search, .a = src, .b = @intCast(table), .c = @intCast(list_at), .d = @intFromBool(ty.plain) });
                }
                return false;
            },
            .record => {
                const args = l.list(l.p.tys[ins.a].items);
                l.result(true, .{ .op = .record, .b = ins.a, .c = args });
            },
            .case => {
                const fields = l.p.tys[ins.a].cases[ins.b].fields;
                if (l.p.tys[ins.a].plain) {
                    l.push(false, .{ .int = ins.b });
                    return true;
                }
                if (fields.len == 0) {
                    l.result(true, .{ .op = .empty, .c = ins.b });
                    return true;
                }
                const args = l.list(fields);
                // The ordinal goes after the slots.
                l.x.args.push(ins.b);
                l.result(true, .{ .op = .case, .b = ins.a, .c = args });
            },
            .is => {
                if (l.p.tys[ins.a].plain) {
                    l.push(false, .{ .int = ins.b });
                    l.compare(.eq);
                    return true;
                }
                const x = l.pop(true);
                if (l.branch()) |b| l.test_(b, .jis, .jisnt, x, ins.b) else l.result(false, .{ .op = .is, .b = x, .c = ins.b });
            },
            .field, .fieldr => {
                const x = l.pop(true);
                l.result(ins.op == .fieldr, .{ .op = if (ins.op == .fieldr) .fieldr else .field, .b = x, .c = ins.b });
            },
            .put, .putr => {
                const ref = ins.op == .putr;
                const v = l.pop(ref);
                const x = l.pop(true);
                l.emit(.{ .op = if (ref) .putr else .put, .a = x, .b = v, .c = ins.b });
            },
            .list_len => {
                const x = l.pop(true);
                if (l.after(l.pc)) |next| if (next.op == .jige) {
                    // A loop over a list: leave it at the end.
                    l.pc += 1;
                    const i = l.pop(false);
                    l.settleAll();
                    if (next.a > l.pc) {
                        l.emit(.{ .op = .jgelen, .a = i, .b = x, .c = l.base + next.a });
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
                if (ins.op == .call and callee.inlined > 0 and l.x.out.len() < max_grown) {
                    l.inlineCall(ins.a);
                    return true;
                }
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
            .ret, .retr, .ret_unit => if (l.site != null) {
                l.leaveInlined(if (ins.op == .ret_unit) .{ .int = 0 } else l.half(ins.op == .retr).pop());
                return false;
            } else if (ins.op == .ret) {
                const o = l.s.pop();
                if (imm(o)) |n| l.emit(.{ .op = .reti, .a = n }) else l.emit(.{ .op = .ret, .a = l.slotOf(false, o) });
                return false;
            } else if (ins.op == .retr) {
                const x = l.pop(true);
                l.emit(.{ .op = .retr, .a = x });
                return false;
            } else {
                l.emit(.{ .op = .reti });
                return false;
            },
            .fail => {
                const x = l.pop(true);
                l.emit(.{ .op = .fail, .a = x });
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
                const table = l.x.targets.len();
                l.x.targets.pushSlice(l.f.tables[ins.b]);
                l.emit(.{ .op = .await, .a = ins.a, .b = @intCast(table), .c = args });
                return false;
            },
            _ => unreachable, // rejected by the verifier
        }
        return true;
    }
    /// Lower the body of function `index` in place of a call to it.
    fn inlineCall(l: *Lowering, index: u32) void {
        const f = &l.p.functions[index];
        const at = l.pc;
        // An argument that the body only reads stays where it is, unless that is
        // among the slots the body uses, where it can only be in its own.
        const params = util.alloc(?Operand, f.scalar_params + f.ref_params);
        defer util.gpa.free(params);
        for ([_]bool{ false, true }) |ref| {
            const h = l.half(ref);
            const n = if (ref) f.ref_params else f.scalar_params;
            const own = if (ref) params[f.scalar_params..] else params[0..f.scalar_params];
            const first = h.depth - n;
            for (own, 0..) |*param, i| {
                const x: u32 = @intCast(i);
                const o = h.get(first + x);
                param.* = if (writes(f, ref, x) or (o == .slot and o.slot >= h.own(first))) null else o;
            }
            for (own, 0..) |param, i| if (param == null) l.load(ref, h.own(first) + @as(u32, @intCast(i)), h.get(first + @as(u32, @intCast(i))));
            h.depth = first;
            h.done = @min(h.done, first);
        }
        const ref = f.result.isRef();
        var site: Site = .{ .at = if (l.site) |outer| outer.at else at, .to = null, .ref = ref };
        const s0 = l.s.own(l.s.depth);
        const r0 = l.r.own(l.r.depth);
        const dropped = if (l.after(at)) |next| next.op == if (ref) module.Op.dropr else .drop else false;
        const late = !dropped and f.result.kind != .unit and simple(l.p, f);
        if (dropped) l.pc += 1 else if (f.result.kind == .unit) l.push(false, .{ .int = 0 }) else if (!late) site.to = l.dest(ref);

        const x = l.x;
        const consts = x.const_bases.getOrPut(util.gpa, index) catch util.oom();
        if (!consts.found_existing) {
            consts.value_ptr.* = @intCast(x.consts.len());
            x.consts.pushSlice(x.codes[index].consts);
        }
        var inner: Lowering = .{
            .p = l.p,
            .f = f,
            .x = x,
            .base = @intCast(x.starts.len()),
            .consts = consts.value_ptr.*,
            .site = &site,
            .s = .{ .ref = false, .base = s0, .locals = s0 + f.scalar_locals, .params = params[0..f.scalar_params] },
            .r = .{ .ref = true, .base = r0, .locals = r0 + f.ref_locals, .params = params[f.scalar_params..] },
            .leader = leaders(f),
        };
        defer inner.deinit();
        x.scalars = @max(x.scalars, s0 + f.scalar_locals + f.max_s);
        x.refs = @max(x.refs, r0 + f.ref_locals + f.max_r);
        // A place for each instruction, and one for the end.
        for (0..f.code.len + 1) |_| x.starts.push(none);
        inner.body();
        x.starts.slice()[inner.base + f.code.len] = @intCast(x.out.len());
        if (site.joins) x.joined = x.out.len();

        if (late) {
            const o = site.value.?;
            const inside = o == .slot and o.slot >= if (ref) r0 else s0;
            if (!inside) return l.push(ref, o);
            // `dest` emits what must come before the result is stored.
            l.load(ref, l.dest(ref), o);
        }
    }
    /// An inlined function returns `o`.
    fn leaveInlined(l: *Lowering, o: Operand) void {
        const site = l.site.?;
        if (site.to) |to| l.load(site.ref, to, o) else site.value = o;
        if (l.pc + 1 == l.f.code.len) return; // the end is next
        l.emit(.{ .op = .jmp, .a = l.base + @as(u32, @intCast(l.f.code.len)) });
        site.joins = true;
    }
    fn deinit(l: *Lowering) void {
        util.gpa.free(l.leader);
        l.spreads.deinit(util.gpa);
        l.given.deinit(util.gpa);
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
                l.x.starts.slice()[l.base + at] = @intCast(l.x.out.len());
                var skip: u32 = 0;
                if (l.spreads.get(at)) |sp| skip = l.spread(sp, l.fieldSlot(sp, false, at), l.fieldSlot(sp, true, at), at) else if (l.given.contains(at)) skip = 1;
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

/// The most instructions, of the stack code, that a call can be replaced by.
const max_inlined = 32;
/// A function that has grown to this many gets no more bodies inlined.
const max_grown = 1 << 14;

/// Find the functions to inline, and how long each is with those that it calls.
pub fn plan(p: *const verify.Program) void {
    const seen = util.alloc(bool, p.functions.len);
    defer util.gpa.free(seen);
    @memset(seen, false);
    for (0..p.functions.len) |i| _ = sized(p, seen, @intCast(i), 0);
}
/// How many instructions function `index` is once inlined, or 0 if it can't be. Along a chain of
/// calls each function counts what the next comes to, so no chain that fits is longer than the limit.
fn sized(p: *const verify.Program, seen: []bool, index: u32, depth: u32) u32 {
    const f = &p.functions[index];
    if (seen[index]) return f.inlined; // 0 for one that is being looked at: it calls itself
    if (depth > max_inlined) return 0;
    seen[index] = true;
    if (f.mode == 1 or f.cleanups.len > 0 or f.masked.len > 0 or f.code.len > max_inlined) return 0;
    var n: u32 = @intCast(f.code.len);
    for (f.code, 0..) |ins, pc| switch (ins.op) {
        .jmp, .jtrue, .jfalse, .jilt, .jigt, .jile, .jige, .jeq, .jne => if (ins.a <= pc) return 0,
        .@"switch" => for (f.tables[ins.b]) |t| if (t <= pc) return 0,
        .select => {
            if (f.selects[ins.b].other <= pc) return 0;
            for (f.selects[ins.b].arms) |arm| if (arm.target <= pc) return 0;
        },
        .spawn, .cancel, .wait_event, .await, .uv, .@"resume" => return 0,
        .call => {
            const more = sized(p, seen, ins.a, depth + 1);
            if (more == 0) return 0;
            n += more;
        },
        else => {},
    };
    if (n > max_inlined) return 0;
    f.inlined = n;
    return n;
}
/// The place of `case` in a list in order, or the list's length.
pub fn search(listed: []const u32, case: u32) usize {
    var from: usize = 0;
    var to = listed.len;
    while (from < to) {
        const mid = from + (to - from) / 2;
        if (listed[mid] < case) from = mid + 1 else to = mid;
    }
    return if (from < listed.len and listed[from] == case) from else listed.len;
}
/// Whether `f` stores to its parameter in slot `x`.
fn writes(f: *const verify.Function, ref: bool, x: u32) bool {
    for (f.code) |ins| switch (ins.op) {
        .set, .tee, .inc => if (!ref and ins.a == x) return true,
        .setr, .teer => if (ref and ins.a == x) return true,
        else => {},
    };
    return false;
}
/// Whether all that `f` does last is return a constant or a local, and nowhere else.
fn simple(p: *const verify.Program, f: *const verify.Function) bool {
    const n = f.code.len;
    if (n < 2) return false;
    for (f.code[0 .. n - 1]) |ins| switch (ins.op) {
        .ret, .retr, .ret_unit => return false,
        else => {},
    };
    return switch (f.code[n - 1].op) {
        .ret, .retr => switch (f.code[n - 2].op) {
            .int, .boolean, .byte, .string, .bytes, .get, .getr => true,
            .case => p.tys[f.code[n - 2].a].plain,
            else => false,
        },
        else => false,
    };
}

/// The instructions that control can reach other than from the one before.
fn leaders(f: *const verify.Function) []bool {
    const leader = util.alloc(bool, f.code.len);
    @memset(leader, false);
    leader[0] = true;
    for (f.code, 0..) |ins, pc| switch (ins.op) {
        .jmp => leader[ins.a] = true,
        .jtrue, .jfalse, .jilt, .jigt, .jile, .jige, .jeq, .jne => {
            leader[ins.a] = true;
            leader[pc + 1] = true;
        },
        .@"switch", .await => for (f.tables[ins.b]) |t| {
            leader[t] = true;
        },
        .select => {
            leader[f.selects[ins.b].other] = true;
            for (f.selects[ins.b].arms) |arm| leader[arm.target] = true;
        },
        .wait_event => for (f.waits[ins.a]) |arm| {
            leader[arm.target] = true;
        },
        else => {},
    };
    for (f.cleanups) |c| leader[c.handler] = true;
    return leader;
}

pub fn lower(p: *const verify.Program, codes: []const Code, c: *Code) void {
    const f = c.func;
    var made: Output = .{ .codes = codes, .scalars = c.scalars, .refs = c.refs };
    defer made.deinit();
    made.consts.pushSlice(c.consts);
    for (f.code) |_| made.starts.push(none);
    var l: Lowering = .{
        .p = p,
        .f = f,
        .x = &made,
        .s = .{ .ref = false, .locals = f.scalar_locals },
        .r = .{ .ref = true, .locals = f.ref_locals },
        .leader = leaders(f),
    };
    defer l.deinit();
    l.body();
    const starts = made.starts.slice();
    const stubs = util.alloc(u32, made.stubs.len());
    defer util.gpa.free(stubs);
    for (made.stubs.slice(), stubs) |stub, *at| {
        at.* = @intCast(made.out.len());
        l.pc = stub.at;
        if (stub.spread) |sp| _ = l.spread(sp, stub.s, stub.r, null);
        l.emit(.{ .op = if (stub.cost > 0) .loop else .jmp, .a = stub.target, .b = stub.cost });
    }
    // Branches named places in the body until all of it had been laid out.
    const laid = util.dupe(Ins, l.x.out.slice());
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
    for (l.x.out.slice(), 0..) |*ins, i| switch (ins.op) {
        .loop => find.find(&ins.a),
        .loop_lt, .loop_len, .loop_gt => {
            find.find(&l.x.out.slice()[i + 1].a);
            find.find(&l.x.out.slice()[i + 1].c);
        },
        .jmp => {
            find.find(&ins.a);
            // To return there is to return here.
            switch (laid[ins.a].op) {
                .ret, .retr, .reti => ins.* = laid[ins.a],
                else => {},
            }
        },
        .jlt, .jle, .jeq, .jne, .jlti, .jlei, .jgti, .jgei, .jeqi, .jnei, .jeqs, .jnes, .jeqk, .jnek, .jgelen, .jis, .jisnt, .jempty, .jfull => find.find(&ins.c),
        .map_get_to, .bytes_get_to, .list_get_to => {
            find.find(&l.x.out.slice()[i + 1].a);
            find.find(&l.x.out.slice()[i + 1].b);
        },
        else => {},
    };
    for (l.x.targets.slice()) |*t| find.find(t);
    const waits = util.alloc([]const module.Arm, f.waits.len);
    for (f.waits, waits) |arms, *out| {
        const copy = util.dupe(module.Arm, arms);
        for (copy) |*arm| find.find(&arm.target);
        out.* = copy;
    }
    const handlers = util.alloc(u32, f.cleanups.len);
    for (f.cleanups, handlers) |cleanup, *h| h.* = starts[cleanup.handler];
    // In order, so where two leaders share an instruction the later one, which it belongs to, stays.
    for (starts[0..f.code.len], 0..) |at, pc| if (at != none and at < l.x.places.len()) {
        l.x.places.slice()[at].entry = @intCast(pc);
    };
    if (made.consts.len() > c.consts.len) {
        util.gpa.free(c.consts);
        c.consts = made.consts.toOwned();
    }
    c.scalars = made.scalars;
    c.refs = made.refs;
    c.args = l.x.args.toOwned();
    c.targets = l.x.targets.toOwned();
    c.waits = waits;
    c.handlers = handlers;
    c.places = l.x.places.toOwned();
    c.ins = l.x.out.toOwned();
}
