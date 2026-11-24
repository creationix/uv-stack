//! Canonical binary ADT codec.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const vm = @import("vm.zig");
const Ty = types.Ty;
const Value = value.Value;
const Runtime = vm.Runtime;

pub const max_packet = 1048576;
pub const max_depth = 64;
pub const max_nodes = 1048576;

/// Ordinals match the declaration order of core.DecodeError.
pub const DecodeError = enum(u32) { PacketTooLarge, UnexpectedEnd, InvalidVarint, InvalidTag, LimitExceeded, InvalidUtf8, InvalidValue, TrailingBytes, InvalidJson, JsonShape, InvalidBase64 };

pub const Fail = error{ Decode, Trap };

/// Shared node and depth budget: an aggregate reserves its children before visiting them.
pub const Budget = struct {
    nodes: i64 = max_nodes - 1, // the root is reserved up front
    err: DecodeError = .InvalidTag,

    pub fn fail(b: *Budget, e: DecodeError) Fail {
        b.err = e;
        return error.Decode;
    }
    pub fn reserve(b: *Budget, count: usize, depth: usize) Fail!void {
        if (count == 0) return;
        if (depth + 1 > max_depth) return b.fail(.LimitExceeded);
        b.nodes -= @intCast(count);
        if (b.nodes < 0) return b.fail(.LimitExceeded);
    }
};

/// Declared fields of a case from its single payload value.
pub fn fieldsOf(c: *const types.Case, payload: *const Value) []const Value {
    return switch (c.fields.len) {
        0 => &.{},
        1 => @as(*const [1]Value, payload),
        else => payload.array(),
    };
}

/// Wrap a decoder outcome as Result<T, DecodeError>.
pub fn finish(rt: *Runtime, outcome: Fail!Value, err: DecodeError) vm.Trap!Value {
    if (outcome) |v| return rt.heap.ok(v) else |e| switch (e) {
        error.Trap => return error.Trap,
        error.Decode => return rt.heap.err(rt.heap.variant(@backingInt(err), .unit)),
    }
}

// ----------------------------------------------------------------- encoding

const Encoder = struct {
    rt: *Runtime,
    out: util.Vec(u8) = .{},
    nodes: usize = 0,

    fn limit(e: *Encoder) vm.Trap {
        return e.rt.trap("EncodeLimit", "value exceeds the wire encoding limits", .{});
    }
    fn uvar(e: *Encoder, x: u64) void {
        var n = x;
        while (n >= 0x80) : (n >>= 7) e.out.push(@as(u8, @truncate(n)) | 0x80);
        e.out.push(@truncate(n));
    }
    fn blob(e: *Encoder, data: []const u8) vm.Trap!void {
        if (e.out.len() + data.len > max_packet) return e.limit();
        e.uvar(data.len);
        e.out.pushSlice(data);
    }
    fn enc(e: *Encoder, ty: *const Ty, v: Value, depth: usize) vm.Trap!void {
        e.nodes += 1;
        if (depth > max_depth or e.nodes > max_nodes or e.out.len() > max_packet) return e.limit();
        switch (ty.kind) {
            .unit => {},
            .boolean => e.out.push(@intFromBool(v.boolean)),
            .byte => e.out.push(v.byte),
            .int => {
                const n: u64 = @bitCast(v.int);
                e.uvar((n << 1) ^ @as(u64, @bitCast(v.int >> 63)));
            },
            .string, .bytes => try e.blob(v.blob()),
            .newtype => try e.enc(ty.a.?, v, depth + 1),
            .list => {
                const items = v.array();
                e.uvar(items.len);
                for (items) |x| try e.enc(ty.a.?, x, depth + 1);
            },
            .tuple, .record => for (ty.items, v.array()) |t, x| try e.enc(t, x, depth + 1),
            .option, .result, .enumeration => {
                const x = v.variant();
                const c = &ty.cases[x.tag];
                e.uvar(c.tag);
                for (c.fields, fieldsOf(c, &x.val)) |t, f| try e.enc(t, f, depth + 1);
            },
            else => unreachable, // the verifier only admits wire types
        }
    }
};

pub fn encode(rt: *Runtime, ty: *const Ty, v: Value) vm.Trap!Value {
    var e: Encoder = .{ .rt = rt };
    errdefer e.out.deinit();
    try e.enc(ty, v, 1);
    if (e.out.len() > max_packet) return e.limit();
    return rt.heap.bytesOwned(e.out.toOwned());
}

// ----------------------------------------------------------------- decoding

const Decoder = struct {
    rt: *Runtime,
    buf: []const u8,
    pos: usize = 0,
    budget: Budget = .{},

    fn fail(d: *Decoder, e: DecodeError) Fail {
        return d.budget.fail(e);
    }
    fn byte(d: *Decoder) Fail!u8 {
        if (d.pos >= d.buf.len) return d.fail(.UnexpectedEnd);
        d.pos += 1;
        return d.buf[d.pos - 1];
    }
    /// Shortest-form unsigned varint of at most `max_bytes` bytes whose last byte is at most `last_max`.
    fn uvar(d: *Decoder, comptime max_bytes: u8, comptime last_max: u8) Fail!u64 {
        var v: u64 = 0;
        var i: u8 = 0;
        while (true) : (i += 1) {
            const c = try d.byte();
            if (i == max_bytes - 1 and c > last_max) return d.fail(.InvalidVarint);
            v |= @as(u64, c & 0x7f) << @intCast(7 * @as(u32, i));
            if (c & 0x80 == 0) {
                if (i > 0 and c == 0) return d.fail(.InvalidVarint);
                return v;
            }
        }
    }
    fn blob(d: *Decoder) Fail![]const u8 {
        const n = try d.uvar(5, 0x0f);
        if (n > max_packet) return d.fail(.LimitExceeded);
        if (n > d.buf.len - d.pos) return d.fail(.UnexpectedEnd);
        d.pos += n;
        return d.buf[d.pos - n .. d.pos];
    }
    fn fields(d: *Decoder, tys: []const *const Ty, depth: usize) Fail![]Value {
        try d.budget.reserve(tys.len, depth);
        const out = util.alloc(Value, tys.len);
        errdefer util.gpa.free(out);
        for (tys, out) |t, *slot| slot.* = try d.dec(t, depth + 1);
        return out;
    }
    fn dec(d: *Decoder, ty: *const Ty, depth: usize) Fail!Value {
        const heap = &d.rt.heap;
        switch (ty.kind) {
            .unit => return .unit,
            .boolean => {
                const b = try d.byte();
                if (b > 1) return d.fail(.InvalidTag);
                return .{ .boolean = b == 1 };
            },
            .byte => return .{ .byte = try d.byte() },
            .int => {
                const z = try d.uvar(10, 0x01);
                return .{ .int = @as(i64, @bitCast(z >> 1)) ^ -@as(i64, @intCast(z & 1)) };
            },
            .bytes => return heap.bytes(try d.blob()),
            .string => {
                const b = try d.blob();
                if (!std.unicode.utf8ValidateSlice(b)) return d.fail(.InvalidUtf8);
                return heap.bytes(b);
            },
            .newtype => {
                try d.budget.reserve(1, depth);
                const s = try d.dec(ty.a.?, depth + 1);
                if (!try d.rt.validate(ty, s)) return d.fail(.InvalidValue);
                return s;
            },
            .list => {
                const n = try d.uvar(5, 0x0f);
                try d.budget.reserve(n, depth);
                const out = util.alloc(Value, n);
                errdefer util.gpa.free(out);
                for (out) |*slot| slot.* = try d.dec(ty.a.?, depth + 1);
                return heap.arrayOwned(out);
            },
            .tuple, .record => return heap.arrayOwned(try d.fields(ty.items, depth)),
            .option, .result, .enumeration => {
                var ord: usize = undefined;
                if (ty.kind == .enumeration) {
                    const t = try d.uvar(5, 0x0f);
                    ord = for (ty.cases, 0..) |c, i| {
                        if (c.tag == t) break i;
                    } else return d.fail(.InvalidTag);
                } else {
                    ord = try d.byte();
                    if (ord > 1) return d.fail(.InvalidTag);
                }
                const c = &ty.cases[ord];
                const vals = try d.fields(c.fields, depth);
                defer if (vals.len < 2) util.gpa.free(vals);
                const payload: Value = switch (vals.len) {
                    0 => .unit,
                    1 => vals[0],
                    else => heap.arrayOwned(vals),
                };
                return heap.variant(@intCast(ord), payload);
            },
            else => unreachable,
        }
    }
};

/// Decode one packet of root type `ty`; returns a Result<T, DecodeError> value.
pub fn decode(rt: *Runtime, ty: *const Ty, buf: []const u8) vm.Trap!Value {
    var d: Decoder = .{ .rt = rt, .buf = buf };
    const outcome = decodeRoot(&d, ty);
    return finish(rt, outcome, d.budget.err);
}
fn decodeRoot(d: *Decoder, ty: *const Ty) Fail!Value {
    if (d.buf.len > max_packet) return d.fail(.PacketTooLarge);
    const v = try d.dec(ty, 1);
    if (d.pos != d.buf.len) return d.fail(.TrailingBytes);
    return v;
}
