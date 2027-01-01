//! UVSB 0.5 binary module reader.
const std = @import("std");
const util = @import("util.zig");
const invalid = util.invalid;
const Invalid = util.Invalid;

pub const Op = enum(u8) {
    // constants and the operand stack
    unit = 0x00,
    boolean = 0x01,
    byte = 0x02,
    int = 0x03,
    string = 0x04,
    bytes = 0x05,
    get = 0x06,
    set = 0x07,
    drop = 0x08,
    dup = 0x09,
    swap = 0x0a,
    // the same five on the reference stack
    getr = 0x0b,
    setr = 0x0c,
    dropr = 0x0d,
    dupr = 0x0e,
    swapr = 0x0f,
    // Int arithmetic and Bool negation
    iadd = 0x10,
    isub = 0x11,
    imul = 0x12,
    idiv = 0x13,
    irem = 0x14,
    not = 0x15,
    // ordered comparison of Int and of Byte
    ilt = 0x18,
    igt = 0x19,
    ile = 0x1a,
    ige = 0x1b,
    blt = 0x1c,
    bgt = 0x1d,
    ble = 0x1e,
    bge = 0x1f,
    // equality of scalars, and of String, Bytes and refinement values
    eq = 0x20,
    eq_bytes = 0x23,
    // control
    jmp = 0x28,
    jtrue = 0x29,
    jfalse = 0x2a,
    @"switch" = 0x2b,
    select = 0x2c,
    // aggregates
    record = 0x30,
    field = 0x31,
    case = 0x32,
    list_len = 0x33,
    list_at = 0x34,
    fieldr = 0x35,
    list_atr = 0x36,
    is = 0x37,
    // refinements and codecs
    refine = 0x38,
    base = 0x39,
    encode = 0x3a,
    decode = 0x3b,
    encode_json = 0x3c,
    decode_json = 0x3d,
    // replacing a field of an object
    put = 0x3e,
    putr = 0x3f,
    // calls, tasks and waits
    call = 0x40,
    spawn = 0x41,
    ret = 0x42,
    fail = 0x43,
    @"resume" = 0x44,
    cancel = 0x46,
    uv = 0x47,
    native = 0x48,
    wait_event = 0x49,
    retr = 0x4a,
    await = 0x4b,
    // fused forms of common sequences
    tee = 0x50,
    teer = 0x51,
    iaddi = 0x52,
    inc = 0x53,
    ret_unit = 0x54,
    jilt = 0x58,
    jigt = 0x59,
    jile = 0x5a,
    jige = 0x5b,
    jeq = 0x5c,
    jne = 0x5d,
    _,
};

/// One arm of a wait table: a local holding a source, an event kind (the case
/// ordinal in that source's event set) and the instruction to resume at.
pub const Arm = struct { local: u32, kind: u32, target: u32 };

/// Where the listed cases of a type go, by ordinal, and where all the others do.
pub const Select = struct {
    other: u32,
    arms: []const Listed,
    pub const Listed = struct { case: u32, target: u32 };
};

/// One decoded instruction: 12 bytes, with large operands moved to
/// per-function side tables.
///   INT, STRING, BYTES   a = index into Function.consts
///   SWITCH               a = type, b = index into Function.tables
///   SELECT               a = type, b = index into Function.selects
///   AWAIT                a = import, b = index into Function.tables
///   IADDI                a = index into Function.consts
///   INC                  a = local, b = index into Function.consts
///   WAIT_EVENT           a = index into Function.waits
///   everything else      a and b are the first two numeric operands
pub const Instr = struct {
    op: Op,
    a: u32 = 0,
    b: u32 = 0,
};

pub const Const = union(enum) { int: i64, string: []const u8, bytes: []const u8 };

pub const tag = struct {
    pub const record = 0x10;
    pub const enumeration = 0x11;
    pub const newtype = 0x12;
    pub const handle = 0x13;
    pub const option = 0x14;
    pub const result = 0x15;
    pub const list = 0x16;
    pub const map = 0x17;
    pub const set = 0x18;
    pub const task = 0x19;
    pub const source = 0x1a;
    pub const tuple = 0x1b;
    pub const array = 0x1c;
    pub const object = 0x1d;
};

pub const FieldDef = struct { name: []const u8, type: u32, mut: bool = false };
pub const CaseDef = struct { name: []const u8, wire_tag: u32, fields: []const u32 };
pub const TypeDef = struct {
    tag: u8,
    key: []const u8 = "",
    flags: u8 = 0,
    fields: []const FieldDef = &.{},
    cases: []const CaseDef = &.{},
    base: u32 = 0,
    validator: u32 = 0,
    args: []const u32 = &.{},
};
pub const Import = struct { kind: u8, key: []const u8, params: []const u32, result: u32, pure: u8 };
pub const Function = struct {
    name: []const u8,
    mode: u8,
    params: []const u32,
    result: u32,
    locals: []const u32,
    code: []const Instr = &.{},
    consts: []const Const = &.{},
    tables: []const []const u32 = &.{},
    selects: []const Select = &.{},
    waits: []const []const Arm = &.{},
    cleanups: []const Cleanup = &.{},
    masked: []const Range = &.{},
};
/// Instructions `start` up to but not including `end`.
pub const Range = struct { start: u32, end: u32 };
/// A trap or cancellation at an instruction in `range` continues at `handler`.
pub const Cleanup = struct { range: Range, handler: u32 };
pub const Module = struct {
    /// The module's length in bytes.
    size: usize,
    types: []const TypeDef,
    imports: []const Import,
    functions: []Function,
    entry: u32,
};

const magic = [_]u8{ 0x55, 0x56, 0x53, 0x42, 0x00, 0x05 };

const Reader = struct {
    buf: []const u8,
    pos: usize,
    end: usize,

    fn byte(r: *Reader) Invalid!u8 {
        if (r.pos >= r.end) return invalid("unexpected end of module", .{});
        r.pos += 1;
        return r.buf[r.pos - 1];
    }
    fn remaining(r: *const Reader) usize {
        return r.end - r.pos;
    }
    /// Unsigned LEB128 u32 in shortest form.
    fn uint(r: *Reader) Invalid!u32 {
        var v: u64 = 0;
        var i: u6 = 0;
        while (true) : (i += 1) {
            const c = try r.byte();
            if (i == 4 and c > 0x0f) return invalid("u32 varint overflow", .{});
            v |= @as(u64, c & 0x7f) << (7 * i);
            if (c & 0x80 == 0) {
                if (i > 0 and c == 0) return invalid("overlong varint", .{});
                return @intCast(v);
            }
        }
    }
    /// Signed LEB128 i64 in shortest form.
    fn sint(r: *Reader) Invalid!i64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        var n: usize = 0;
        var c: u8 = 0;
        while (true) {
            c = try r.byte();
            n += 1;
            if (n > 10) return invalid("i64 varint overflow", .{});
            if (shift < 64) v |= @as(u64, c & 0x7f) << @intCast(shift);
            if (n == 10 and c != 0x00 and c != 0x7f) return invalid("i64 varint overflow", .{});
            shift += 7;
            if (c & 0x80 == 0) break;
        }
        if (c & 0x40 != 0 and shift < 64) v |= ~@as(u64, 0) << @intCast(shift);
        const value: i64 = @bitCast(v);
        if (n == 10 and ((c == 0x7f) != (value < 0))) return invalid("i64 varint overflow", .{});
        if (n != signedLength(value)) return invalid("overlong signed varint", .{});
        return value;
    }
    fn blob(r: *Reader) Invalid![]const u8 {
        const n = try r.uint();
        if (n > r.remaining()) return invalid("blob exceeds its section", .{});
        r.pos += n;
        return r.buf[r.pos - n .. r.pos];
    }
    fn count(r: *Reader) Invalid!usize {
        const n = try r.uint();
        if (n > r.remaining()) return invalid("vector count exceeds its section", .{});
        return n;
    }
    fn vecU(r: *Reader) Invalid![]const u32 {
        const n = try r.count();
        const out = util.alloc(u32, n);
        for (out) |*x| x.* = try r.uint();
        return out;
    }
    fn bit(r: *Reader, what: []const u8) Invalid!u8 {
        const b = try r.byte();
        if (b > 1) return invalid("invalid {s}", .{what});
        return b;
    }
};

/// Number of bytes in the shortest signed LEB128 encoding of `value`.
fn signedLength(value: i64) usize {
    var v = value;
    var n: usize = 1;
    while (true) : (n += 1) {
        const b: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7f);
        v >>= 7;
        if ((v == 0 and b & 0x40 == 0) or (v == -1 and b & 0x40 != 0)) return n;
    }
}

pub fn decode(bytes: []const u8) Invalid!Module {
    if (bytes.len < 6 or !std.mem.eql(u8, bytes[0..6], &magic)) return invalid("not a UVSB 0.5 module", .{});
    var top: Reader = .{ .buf = bytes, .pos = 6, .end = bytes.len };
    var sections: [6]Reader = undefined;
    for (&sections, 1..) |*s, id| {
        if (try top.byte() != id) return invalid("expected section {d}", .{id});
        const len = try top.uint();
        if (len > top.remaining()) return invalid("section {d} exceeds the module", .{id});
        s.* = .{ .buf = bytes, .pos = top.pos, .end = top.pos + len };
        top.pos += len;
    }
    if (top.pos != bytes.len) return invalid("trailing bytes after the last section", .{});

    // 1: string pool
    var rs = &sections[0];
    const pool = util.alloc([]const u8, try rs.count());
    for (pool) |*s| {
        s.* = try rs.blob();
        if (!std.unicode.utf8ValidateSlice(s.*)) return invalid("string pool entry is not UTF-8", .{});
    }
    try done(rs, 1);
    const Strings = struct {
        pool: []const []const u8,
        fn get(self: @This(), r: *Reader, allow_empty: bool) Invalid![]const u8 {
            const idx = try r.uint();
            if (idx >= self.pool.len) return invalid("string index out of range", .{});
            if (!allow_empty and self.pool[idx].len == 0) return invalid("names and keys must be nonempty", .{});
            return self.pool[idx];
        }
    };
    const strs: Strings = .{ .pool = pool };

    // 2: types
    var rt = &sections[1];
    const types = util.alloc(TypeDef, try rt.count());
    for (types) |*t| {
        const tg = try rt.byte();
        t.* = .{ .tag = tg };
        switch (tg) {
            tag.record => {
                t.key = try strs.get(rt, false);
                t.flags = try rt.bit("type flags");
                const fields = util.alloc(FieldDef, try rt.count());
                for (fields) |*f| f.* = .{ .name = try strs.get(rt, false), .type = try rt.uint() };
                t.fields = fields;
            },
            tag.object => {
                t.key = try strs.get(rt, false);
                const fields = util.alloc(FieldDef, try rt.count());
                for (fields) |*f| f.* = .{ .name = try strs.get(rt, false), .type = try rt.uint(), .mut = try rt.bit("field mutability") == 1 };
                t.fields = fields;
            },
            tag.enumeration => {
                t.key = try strs.get(rt, false);
                t.flags = try rt.bit("type flags");
                const cases = util.alloc(CaseDef, try rt.count());
                for (cases) |*c| c.* = .{ .name = try strs.get(rt, false), .wire_tag = try rt.uint(), .fields = try rt.vecU() };
                t.cases = cases;
            },
            tag.newtype => {
                t.key = try strs.get(rt, false);
                t.flags = try rt.bit("type flags");
                t.base = try rt.uint();
                t.validator = try rt.uint();
            },
            tag.handle => t.key = try strs.get(rt, false),
            tag.tuple => t.args = try rt.vecU(),
            tag.option, tag.list, tag.array, tag.set, tag.task, tag.source => t.args = util.dupe(u32, &.{try rt.uint()}),
            tag.result, tag.map => {
                const a = try rt.uint();
                t.args = util.dupe(u32, &.{ a, try rt.uint() });
            },
            else => return invalid("reserved type tag 0x{x}", .{tg}),
        }
    }
    try done(rt, 2);

    // 3: imports
    var ri = &sections[2];
    const imports = util.alloc(Import, try ri.count());
    for (imports) |*m| {
        const kind = try ri.bit("import kind");
        const key = try strs.get(ri, false);
        const params = try ri.vecU();
        const result = try ri.uint();
        m.* = .{ .kind = kind, .key = key, .params = params, .result = result, .pure = try ri.bit("purity flag") };
    }
    try done(ri, 3);

    // 4: functions
    var rf = &sections[3];
    const functions = util.alloc(Function, try rf.count());
    for (functions) |*f| {
        const name = try strs.get(rf, false);
        const mode = try rf.byte();
        if (mode > 2) return invalid("invalid definition mode", .{});
        const params = try rf.vecU();
        const result = try rf.uint();
        f.* = .{ .name = name, .mode = mode, .params = params, .result = result, .locals = try rf.vecU() };
    }
    try done(rf, 4);

    // 5: bodies
    var rb = &sections[4];
    if (try rb.count() != functions.len) return invalid("body count differs from function count", .{});
    for (functions) |*f| {
        const code = util.alloc(Instr, try rb.count());
        if (code.len == 0) return invalid("a body needs at least one instruction", .{});
        var consts: util.Vec(Const) = .{};
        var tables: util.Vec([]const u32) = .{};
        var selects: util.Vec(Select) = .{};
        var waits: util.Vec([]const Arm) = .{};
        for (code) |*ins| {
            const opcode = try rb.byte();
            const op: Op = @fromBackingInt(@intCast(opcode));
            ins.* = .{ .op = op };
            switch (op) {
                .unit, .drop, .dup, .swap, .dropr, .dupr, .swapr, .iadd, .isub, .imul, .idiv, .irem, .not => {},
                .ilt, .igt, .ile, .ige, .blt, .bgt, .ble, .bge => {},
                .eq, .eq_bytes, .list_len, .list_at, .list_atr, .ret, .retr, .ret_unit, .fail, .cancel, .@"resume" => {},
                .boolean => ins.a = try rb.bit("BOOL operand"),
                .byte => ins.a = try rb.byte(),
                .int, .string, .bytes => {
                    ins.a = @intCast(consts.len());
                    consts.push(switch (op) {
                        .int => .{ .int = try rb.sint() },
                        .string => .{ .string = try strs.get(rb, true) },
                        else => .{ .bytes = try rb.blob() },
                    });
                },
                .get, .set, .getr, .setr, .tee, .teer, .jilt, .jigt, .jile, .jige, .jeq, .jne, .jmp, .jtrue, .jfalse, .record, .refine, .base => ins.a = try rb.uint(),
                .encode, .decode, .encode_json, .decode_json => ins.a = try rb.uint(),
                .call, .spawn, .uv, .native => ins.a = try rb.uint(),
                .iaddi => {
                    ins.a = @intCast(consts.len());
                    consts.push(.{ .int = try rb.sint() });
                },
                .inc => {
                    ins.a = try rb.uint();
                    ins.b = @intCast(consts.len());
                    consts.push(.{ .int = try rb.sint() });
                },
                .field, .fieldr, .put, .putr, .case, .is => {
                    ins.a = try rb.uint();
                    ins.b = try rb.uint();
                },
                .@"switch", .await => {
                    ins.a = try rb.uint();
                    ins.b = @intCast(tables.len());
                    tables.push(try rb.vecU());
                },
                .select => {
                    ins.a = try rb.uint();
                    ins.b = @intCast(selects.len());
                    const other = try rb.uint();
                    const arms = util.alloc(Select.Listed, try rb.count());
                    for (arms) |*arm| arm.* = .{ .case = try rb.uint(), .target = try rb.uint() };
                    selects.push(.{ .other = other, .arms = arms });
                },
                .wait_event => {
                    const arms = util.alloc(Arm, try rb.count());
                    for (arms) |*arm| arm.* = .{ .local = try rb.uint(), .kind = try rb.uint(), .target = try rb.uint() };
                    ins.a = @intCast(waits.len());
                    waits.push(arms);
                },
                _ => return invalid("unknown opcode 0x{x}", .{opcode}),
            }
        }
        f.code = code;
        f.consts = consts.toOwned();
        f.tables = tables.toOwned();
        f.selects = selects.toOwned();
        f.waits = waits.toOwned();
        const n: u32 = @intCast(code.len);
        const cleanups = util.alloc(Cleanup, try rb.count());
        for (cleanups) |*c| c.* = .{ .range = .{ .start = try rb.uint(), .end = try rb.uint() }, .handler = try rb.uint() };
        const masked = util.alloc(Range, try rb.count());
        for (masked) |*r| r.* = .{ .start = try rb.uint(), .end = try rb.uint() };
        var after: u32 = 0;
        for (cleanups) |c| {
            try checkRange(c.range, after, n);
            // Unwinding only moves forward through a body, so it ends.
            if (c.handler < c.range.end or c.handler >= n) return invalid("a cleanup handler must follow its range", .{});
            after = c.range.end;
        }
        after = 0;
        for (masked) |r| {
            try checkRange(r, after, n);
            after = r.end;
        }
        f.cleanups = cleanups;
        f.masked = masked;
    }
    try done(rb, 5);

    // 6: entry
    var rent = &sections[5];
    const entry = try rent.uint();
    try done(rent, 6);
    return .{ .size = bytes.len, .types = types, .imports = imports, .functions = functions, .entry = entry };
}

/// Ranges are nonempty, in order, and do not overlap.
fn checkRange(r: Range, after: u32, n: u32) Invalid!void {
    if (r.start < after or r.start >= r.end or r.end > n) return invalid("cleanup ranges must be nonempty, ordered and disjoint", .{});
}

fn done(r: *const Reader, id: usize) Invalid!void {
    if (r.pos != r.end) return invalid("unconsumed bytes in section {d}", .{id});
}

test "signed LEB128 lengths" {
    try std.testing.expectEqual(@as(usize, 1), signedLength(-1));
    try std.testing.expectEqual(@as(usize, 1), signedLength(63));
    try std.testing.expectEqual(@as(usize, 2), signedLength(64));
    try std.testing.expectEqual(@as(usize, 10), signedLength(std.math.minInt(i64)));
}
