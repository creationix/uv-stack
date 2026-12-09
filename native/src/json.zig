//! JSON ADT codec with its own strict parser, so duplicate keys, number
//! tokens and nesting depth are handled exactly as the specification says.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const vm = @import("vm.zig");
const wire = @import("wire.zig");
const Ty = types.Ty;
const Value = value.Value;
const Runtime = vm.Runtime;
const Fail = wire.Fail;
const DecodeError = wire.DecodeError;

const max_syntax_depth = 128;
const b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

const Member = struct { key: []const u8, val: Node };
const Node = union(enum) {
    null,
    boolean: bool,
    number: []const u8,
    string: []const u8,
    array: []const Node,
    object: []const Member,
};

// ------------------------------------------------------------------ parsing

const Parser = struct {
    s: []const u8,
    p: usize = 0,
    arena: std.mem.Allocator,
    budget: *wire.Budget,

    fn bad(self: *Parser) Fail {
        return self.budget.fail(.InvalidJson);
    }
    fn peek(self: *const Parser) u8 {
        return if (self.p < self.s.len) self.s[self.p] else 0;
    }
    fn ws(self: *Parser) void {
        while (self.p < self.s.len) : (self.p += 1) switch (self.s[self.p]) {
            ' ', '\t', '\r', '\n' => {},
            else => return,
        };
    }
    fn hex4(self: *Parser) Fail!u21 {
        if (self.p + 4 > self.s.len) return self.bad();
        var v: u21 = 0;
        for (self.s[self.p .. self.p + 4]) |ch| {
            const d: u21 = switch (ch) {
                '0'...'9' => ch - '0',
                'a'...'f' => ch - 'a' + 10,
                'A'...'F' => ch - 'A' + 10,
                else => return self.bad(),
            };
            v = v * 16 + d;
        }
        self.p += 4;
        return v;
    }
    fn string(self: *Parser) Fail![]const u8 {
        self.p += 1; // opening quote
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.p >= self.s.len) return self.bad();
            const ch = self.s[self.p];
            self.p += 1;
            if (ch == '"') return out.items;
            if (ch < 0x20) return self.bad();
            if (ch != '\\') {
                out.append(self.arena, ch) catch util.oom();
                continue;
            }
            const e = self.peek();
            self.p += 1;
            const simple: ?u8 = switch (e) {
                '"', '\\', '/' => e,
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => null,
                else => return self.bad(),
            };
            if (simple) |c| {
                out.append(self.arena, c) catch util.oom();
                continue;
            }
            var cp = try self.hex4();
            if (cp >= 0xdc00 and cp <= 0xdfff) return self.bad();
            if (cp >= 0xd800 and cp <= 0xdbff) {
                if (self.peek() != '\\' or self.p + 1 >= self.s.len or self.s[self.p + 1] != 'u') return self.bad();
                self.p += 2;
                const lo = try self.hex4();
                if (lo < 0xdc00 or lo > 0xdfff) return self.bad();
                cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch return self.bad();
            out.appendSlice(self.arena, buf[0..n]) catch util.oom();
        }
    }
    fn digits(self: *Parser) usize {
        const start = self.p;
        while (self.p < self.s.len and self.s[self.p] >= '0' and self.s[self.p] <= '9') self.p += 1;
        return self.p - start;
    }
    fn number(self: *Parser) Fail![]const u8 {
        const start = self.p;
        if (self.peek() == '-') self.p += 1;
        if (self.peek() == '0') self.p += 1 else if (self.digits() == 0) return self.bad();
        if (self.peek() == '.') {
            self.p += 1;
            if (self.digits() == 0) return self.bad();
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            self.p += 1;
            if (self.peek() == '+' or self.peek() == '-') self.p += 1;
            if (self.digits() == 0) return self.bad();
        }
        return self.s[start..self.p];
    }
    fn literal(self: *Parser, word: []const u8) Fail!void {
        if (!std.mem.startsWith(u8, self.s[self.p..], word)) return self.bad();
        self.p += word.len;
    }
    fn parse(self: *Parser, depth: usize) Fail!Node {
        self.ws();
        switch (self.peek()) {
            '"' => return .{ .string = try self.string() },
            't' => {
                try self.literal("true");
                return .{ .boolean = true };
            },
            'f' => {
                try self.literal("false");
                return .{ .boolean = false };
            },
            'n' => {
                try self.literal("null");
                return .null;
            },
            '[' => {
                if (depth + 1 > max_syntax_depth) return self.budget.fail(.LimitExceeded);
                self.p += 1;
                var items: std.ArrayList(Node) = .empty;
                self.ws();
                if (self.peek() == ']') {
                    self.p += 1;
                    return .{ .array = &.{} };
                }
                while (true) {
                    items.append(self.arena, try self.parse(depth + 1)) catch util.oom();
                    self.ws();
                    const d = self.peek();
                    self.p += 1;
                    if (d == ']') return .{ .array = items.items };
                    if (d != ',') return self.bad();
                }
            },
            '{' => {
                if (depth + 1 > max_syntax_depth) return self.budget.fail(.LimitExceeded);
                self.p += 1;
                var members: std.ArrayList(Member) = .empty;
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                self.ws();
                if (self.peek() == '}') {
                    self.p += 1;
                    return .{ .object = &.{} };
                }
                while (true) {
                    self.ws();
                    if (self.peek() != '"') return self.bad();
                    const key = try self.string();
                    const slot = seen.getOrPut(self.arena, key) catch util.oom();
                    if (slot.found_existing) return self.bad(); // duplicate key after unescaping
                    self.ws();
                    if (self.peek() != ':') return self.bad();
                    self.p += 1;
                    members.append(self.arena, .{ .key = key, .val = try self.parse(depth + 1) }) catch util.oom();
                    self.ws();
                    const d = self.peek();
                    self.p += 1;
                    if (d == '}') return .{ .object = members.items };
                    if (d != ',') return self.bad();
                }
            },
            '-', '0'...'9' => return .{ .number = try self.number() },
            else => return self.bad(),
        }
    }
};

fn unbase64(rt: *Runtime, budget: *wire.Budget, s: []const u8) Fail!Value {
    if (s.len % 4 != 0) return budget.fail(.InvalidBase64);
    const pad: usize = if (std.mem.endsWith(u8, s, "==")) 2 else if (std.mem.endsWith(u8, s, "=")) 1 else 0;
    const out = util.alloc(u8, s.len / 4 * 3 - pad);
    errdefer util.gpa.free(out);
    var acc: u32 = 0;
    var bits: u5 = 0;
    var o: usize = 0;
    for (s[0 .. s.len - pad]) |ch| {
        const v = std.mem.indexOfScalar(u8, b64, ch) orelse return budget.fail(.InvalidBase64);
        acc = (acc << 6) | @as(u32, @intCast(v));
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[o] = @truncate(acc >> bits);
            o += 1;
            acc &= (@as(u32, 1) << bits) - 1;
        }
    }
    if (acc != 0) return budget.fail(.InvalidBase64); // unused pad bits must be zero
    return rt.heap.bytesOwned(out);
}

const SchemaDecoder = struct {
    rt: *Runtime,
    budget: *wire.Budget,

    fn fail(d: *SchemaDecoder, e: DecodeError) Fail {
        return d.budget.fail(e);
    }
    fn member(obj: []const Member, key: []const u8) ?*const Node {
        for (obj) |*m| if (std.mem.eql(u8, m.key, key)) return &m.val;
        return null;
    }
    fn fields(d: *SchemaDecoder, tys: []const *const Ty, nodes: []const Node, depth: usize) Fail![]Value {
        try d.budget.reserve(tys.len, depth);
        const out = util.alloc(Value, tys.len);
        errdefer util.gpa.free(out);
        for (tys, nodes, out) |t, *n, *slot| slot.* = try d.dec(t, n, depth + 1);
        return out;
    }
    fn dec(d: *SchemaDecoder, ty: *const Ty, n: *const Node, depth: usize) Fail!Value {
        const heap = &d.rt.heap;
        switch (ty.kind) {
            .unit => return if (n.* == .null) .unit else d.fail(.JsonShape),
            .boolean => return if (n.* == .boolean) .{ .boolean = n.boolean } else d.fail(.JsonShape),
            .byte => {
                if (n.* != .number) return d.fail(.JsonShape);
                const raw = n.number;
                if (raw.len > 3 or raw[0] == '-' or (raw.len > 1 and raw[0] == '0')) return d.fail(.InvalidValue);
                var v: u32 = 0;
                for (raw) |ch| {
                    if (ch < '0' or ch > '9') return d.fail(.InvalidValue);
                    v = v * 10 + (ch - '0');
                }
                if (v > 255) return d.fail(.InvalidValue);
                return .{ .byte = @intCast(v) };
            },
            .int => {
                if (n.* != .string) return d.fail(.JsonShape);
                const raw = n.string;
                const neg = raw.len > 0 and raw[0] == '-';
                const digits = raw[@intFromBool(neg)..];
                if (digits.len == 0 or digits.len > 19 or (digits[0] == '0' and raw.len != 1)) return d.fail(.InvalidValue);
                var mag: u64 = 0;
                for (digits) |ch| {
                    if (ch < '0' or ch > '9') return d.fail(.InvalidValue);
                    mag = mag * 10 + (ch - '0');
                }
                const limit: u64 = @as(u64, 1) << 63;
                if (mag > limit or (!neg and mag == limit)) return d.fail(.InvalidValue);
                return .{ .int = if (neg) @bitCast(0 -% mag) else @intCast(mag) };
            },
            .string => return if (n.* == .string) heap.bytes(n.string) else d.fail(.JsonShape),
            .bytes => return if (n.* == .string) unbase64(d.rt, d.budget, n.string) else d.fail(.JsonShape),
            .newtype => {
                try d.budget.reserve(1, depth);
                const s = try d.dec(ty.a.?, n, depth + 1);
                if (!try d.rt.validate(ty, s)) return d.fail(.InvalidValue);
                return s;
            },
            .list => {
                if (n.* != .array) return d.fail(.JsonShape);
                try d.budget.reserve(n.array.len, depth);
                const out = util.alloc(Value, n.array.len);
                errdefer util.gpa.free(out);
                for (n.array, out) |*item, *slot| slot.* = try d.dec(ty.a.?, item, depth + 1);
                return heap.arrayOwned(out, types.listMask(ty.a.?));
            },
            .tuple => {
                if (n.* != .array or n.array.len != ty.items.len) return d.fail(.JsonShape);
                return heap.arrayOwned(try d.fields(ty.items, n.array, depth), types.maskOf(ty.items));
            },
            .record => {
                if (n.* != .object or n.object.len != ty.names.len) return d.fail(.JsonShape);
                const ordered = util.alloc(Node, ty.names.len);
                defer util.gpa.free(ordered);
                for (ty.names, ordered) |name, *slot| slot.* = (member(n.object, name) orelse return d.fail(.JsonShape)).*;
                return heap.arrayOwned(try d.fields(ty.items, ordered, depth), types.maskOf(ty.items));
            },
            .option, .result, .enumeration => {
                // A case without fields is its name. Any other is an object with
                // one member, named for the case, holding its one field, or an
                // array of its fields.
                const name: []const u8, const payload: ?*const Node = switch (n.*) {
                    .string => .{ n.string, null },
                    .object => if (n.object.len == 1) .{ n.object[0].key, &n.object[0].val } else return d.fail(.JsonShape),
                    else => return d.fail(.JsonShape),
                };
                const ord = for (ty.cases, 0..) |c, i| {
                    if (std.mem.eql(u8, c.name, name)) break i;
                } else return d.fail(.InvalidTag);
                const c = &ty.cases[ord];
                const items: []const Node = switch (c.fields.len) {
                    0 => if (payload == null) &.{} else return d.fail(.JsonShape),
                    1 => (payload orelse return d.fail(.JsonShape))[0..1],
                    else => blk: {
                        const p = payload orelse return d.fail(.JsonShape);
                        if (p.* != .array or p.array.len != c.fields.len) return d.fail(.JsonShape);
                        break :blk p.array;
                    },
                };
                const vals = try d.fields(c.fields, items, depth);
                defer util.gpa.free(vals);
                return heap.variant(@intCast(ord), vals, types.maskOf(c.fields));
            },
            else => unreachable,
        }
    }
};

/// Decode one JSON packet of root type `ty`; returns a Result<T, DecodeError> value.
pub fn decode(rt: *Runtime, ty: *const Ty, buf: []const u8) vm.Trap!Value {
    var arena_state = std.heap.ArenaAllocator.init(util.gpa);
    defer arena_state.deinit();
    var budget: wire.Budget = .{};
    const outcome = decodeRoot(rt, ty, buf, arena_state.allocator(), &budget);
    return wire.finish(rt, ty, outcome, budget.err);
}

fn decodeRoot(rt: *Runtime, ty: *const Ty, buf: []const u8, arena: std.mem.Allocator, budget: *wire.Budget) Fail!Value {
    if (buf.len > wire.max_packet) return budget.fail(.PacketTooLarge);
    if (!std.unicode.utf8ValidateSlice(buf)) return budget.fail(.InvalidUtf8);
    var parser: Parser = .{ .s = buf, .arena = arena, .budget = budget };
    const root = try parser.parse(0);
    parser.ws();
    if (parser.p < buf.len) return budget.fail(.TrailingBytes);
    var decoder: SchemaDecoder = .{ .rt = rt, .budget = budget };
    return decoder.dec(ty, &root, 1);
}

// ----------------------------------------------------------------- encoding

const Encoder = struct {
    rt: *Runtime,
    out: util.Vec(u8) = .{},
    nodes: usize = 0,

    fn limit(e: *Encoder) vm.Trap {
        return e.rt.trap("EncodeLimit", "value exceeds the JSON encoding limits", .{});
    }
    fn quote(e: *Encoder, s: []const u8) void {
        e.out.push('"');
        for (s) |ch| switch (ch) {
            '"' => e.out.pushSlice("\\\""),
            '\\' => e.out.pushSlice("\\\\"),
            0x08 => e.out.pushSlice("\\b"),
            '\t' => e.out.pushSlice("\\t"),
            '\n' => e.out.pushSlice("\\n"),
            0x0c => e.out.pushSlice("\\f"),
            '\r' => e.out.pushSlice("\\r"),
            0...0x07, 0x0b, 0x0e...0x1f => {
                e.out.pushSlice("\\u00");
                e.out.push("0123456789abcdef"[ch >> 4]);
                e.out.push("0123456789abcdef"[ch & 15]);
            },
            else => e.out.push(ch),
        };
        e.out.push('"');
    }
    fn base64(e: *Encoder, data: []const u8) void {
        e.out.push('"');
        var i: usize = 0;
        while (i < data.len) : (i += 3) {
            const b1: u32 = if (i + 1 < data.len) data[i + 1] else 0;
            const b2: u32 = if (i + 2 < data.len) data[i + 2] else 0;
            const n = (@as(u32, data[i]) << 16) | (b1 << 8) | b2;
            e.out.push(b64[n >> 18]);
            e.out.push(b64[(n >> 12) & 63]);
            e.out.push(if (i + 1 < data.len) b64[(n >> 6) & 63] else '=');
            e.out.push(if (i + 2 < data.len) b64[n & 63] else '=');
        }
        e.out.push('"');
    }
    fn list(e: *Encoder, tys: ?[]const *const Ty, elem: ?*const Ty, items: []const Value, depth: usize) vm.Trap!void {
        e.out.push('[');
        for (items, 0..) |x, i| {
            if (i > 0) e.out.push(',');
            try e.enc(if (tys) |t| t[i] else elem.?, x, depth + 1);
        }
        e.out.push(']');
    }
    fn enc(e: *Encoder, ty: *const Ty, v: Value, depth: usize) vm.Trap!void {
        e.nodes += 1;
        if (depth > wire.max_depth or e.nodes > wire.max_nodes or e.out.len() > wire.max_packet) return e.limit();
        switch (ty.kind) {
            .unit => e.out.pushSlice("null"),
            .boolean => e.out.pushSlice(if (v.boolean) "true" else "false"),
            .byte => {
                var buf: [4]u8 = undefined;
                e.out.pushSlice(std.fmt.bufPrint(&buf, "{d}", .{v.byte}) catch unreachable);
            },
            .int => {
                var buf: [24]u8 = undefined;
                e.out.pushSlice(std.fmt.bufPrint(&buf, "\"{d}\"", .{v.int}) catch unreachable);
            },
            .string => e.quote(v.blob()),
            .bytes => {
                if (v.blob().len > wire.max_packet) return e.limit();
                e.base64(v.blob());
            },
            .newtype => try e.enc(ty.a.?, v, depth + 1),
            .list => try e.list(null, ty.a.?, v.array(), depth),
            .tuple => try e.list(ty.items, null, v.array(), depth),
            .record => {
                e.out.push('{');
                for (ty.names, ty.items, v.array(), 0..) |name, t, x, i| {
                    if (i > 0) e.out.push(',');
                    e.quote(name);
                    e.out.push(':');
                    try e.enc(t, x, depth + 1);
                }
                e.out.push('}');
            },
            .option, .result, .enumeration => {
                const x = v.variant();
                const c = &ty.cases[x.tag];
                if (c.fields.len == 0) return e.quote(c.name);
                e.out.push('{');
                e.quote(c.name);
                e.out.push(':');
                if (c.fields.len == 1) try e.enc(c.fields[0], x.fields()[0], depth + 1) else try e.list(c.fields, null, x.fields(), depth);
                e.out.push('}');
            },
            else => unreachable,
        }
    }
};

pub fn encode(rt: *Runtime, ty: *const Ty, v: Value) vm.Trap!Value {
    var e: Encoder = .{ .rt = rt };
    errdefer e.out.deinit();
    try e.enc(ty, v, 1);
    if (e.out.len() > wire.max_packet) return e.limit();
    return rt.heap.bytesOwned(e.out.toOwned());
}
