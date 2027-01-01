//! Import dispatch and the required `core.*` library.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const map = @import("map.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const host = if (@import("builtin").cpu.arch.isWasm()) @import("host_wasm.zig") else @import("host.zig");
const Value = value.Value;
const Runtime = vm.Runtime;

fn boolean(b: bool) Value {
    return Value.of(b);
}
fn int(n: usize) Value {
    return .{ .int = @intCast(n) };
}
fn clamp(i: i64, len: usize) usize {
    return if (i <= 0) 0 else @min(@as(usize, @intCast(i)), len);
}
fn isAlnum(b: u8) bool {
    return (b >= '0' and b <= '9') or (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z');
}

/// How a map finds keys of a type. Every scalar is found as an Int is.
const Keys = enum { scalar, bytes, other };
pub fn keysOf(ty: *const types.Ty) Keys {
    if (!ty.isRef()) return .scalar;
    return switch (ty.kind) {
        .string, .bytes, .newtype => .bytes,
        else => .other,
    };
}
fn find(m: *const map.Map, ty: *const types.Ty, k: Value) ?Value {
    return switch (keysOf(ty)) {
        .scalar => m.find(map.Int, .{}, k),
        .bytes => m.find(map.Bytes, .{}, k),
        .other => m.find(map.Other, .{ .ty = ty }, k),
    };
}
fn put(heap: *value.Heap, m: *map.Map, ty: *const types.Ty, k: Value, v: Value) void {
    switch (keysOf(ty)) {
        .scalar => m.put(heap, map.Int, .{}, k, v),
        .bytes => m.put(heap, map.Bytes, .{}, k, v),
        .other => m.put(heap, map.Other, .{ .ty = ty }, k, v),
    }
}

/// Call a linked import. `a` holds the arguments in declaration order and
/// is only valid during the call, so anything kept past it must be copied.
pub fn call(rt: *Runtime, imp: *const verify.Import, a: []const Value) vm.Trap!Value {
    const heap = &rt.heap;
    switch (imp.op) {
        .print => {
            host.writeLine(1, a[0].blob());
            return .unit;
        },
        .log => {
            const e = a[0].array();
            const line = util.fmt("{s}: {s}", .{ e[0].blob(), e[1].blob() });
            defer util.gpa.free(line);
            host.writeLine(2, line);
            return .unit;
        },
        .args => {
            const items = util.alloc(Value, rt.args.len);
            for (rt.args, items) |arg, *slot| slot.* = heap.bytes(arg);
            return heap.arrayOwned(items, ~@as(u64, 0));
        },

        .string_bytes => return heap.bytes(a[0].blob()),
        .string_is_empty, .bytes_is_empty => return boolean(a[0].blob().len == 0),
        .string_concat => {
            const x = a[0].blob();
            const y = a[1].blob();
            const joined = heap.newBlob(x.len + y.len);
            @memcpy(joined.data()[0..x.len], x);
            @memcpy(joined.data()[x.len..], y);
            return .{ .obj = &joined.obj };
        },
        .string_from_utf8 => {
            const b = a[0].blob();
            return if (std.unicode.utf8ValidateSlice(b)) heap.some(heap.bytes(b), true) else heap.none();
        },

        .bytes_len => return int(a[0].blob().len),
        .bytes_contains => return boolean(std.mem.indexOfScalar(u8, a[0].blob(), a[1].byte) != null),
        .bytes_to_list => {
            const b = a[0].blob();
            const list = heap.newArray(b.len, 0);
            for (b, list.items()) |x, *slot| slot.* = Value.of(x);
            return .{ .obj = &list.obj };
        },
        .bytes_split_once_byte => {
            const b = a[0].blob();
            const i = std.mem.indexOfScalar(u8, b, a[1].byte) orelse return heap.none();
            return heap.some(heap.array(&.{ heap.bytes(b[0..i]), heap.bytes(b[i + 1 ..]) }, 0b11), true);
        },
        .bytes_concat => {
            var total: usize = 0;
            for (a[0].array()) |part| total += part.blob().len;
            const joined = heap.newBlob(total);
            var o: usize = 0;
            for (a[0].array()) |part| {
                @memcpy(joined.data()[o .. o + part.blob().len], part.blob());
                o += part.blob().len;
            }
            return .{ .obj = &joined.obj };
        },

        .byte_is_ascii_alnum => return boolean(isAlnum(a[0].byte)),
        .byte_to_int => return .{ .int = a[0].byte },
        .byte_from => return if (a[0].int >= 0 and a[0].int <= 255) heap.some(Value.of(@as(u8, @intCast(a[0].int))), false) else heap.none(),
        // The low eight bits of the two's-complement Int: -1 gives 255.
        .int_low_byte => return Value.of(@as(u8, @truncate(@as(u64, @bitCast(a[0].int))))),
        .bytes_from_list => {
            const items = a[0].array();
            const out = heap.newBlob(items.len);
            for (items, out.data()) |x, *slot| slot.* = x.byte;
            return .{ .obj = &out.obj };
        },
        .byte_to_string, .int_to_string => {
            var buf: [24]u8 = undefined;
            const n: i64 = if (imp.op == .int_to_string) a[0].int else a[0].byte;
            return heap.bytes(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
        },
        .bool_to_string => return heap.bytes(if (a[0].boolean) "true" else "false"),

        .list_get => {
            const items = a[0].array();
            const i = a[1].int;
            return if (i >= 0 and i < items.len) heap.some(items[@intCast(i)], imp.binds.get('T').isRef()) else heap.none();
        },
        .list_new => return heap.array(a, types.listMask(imp.binds.get('T'))),
        .list_slice => {
            const items = a[0].array();
            const from = clamp(a[1].int, items.len);
            const to = @max(from, clamp(a[2].int, items.len));
            return heap.array(items[from..to], types.listMask(imp.binds.get('T')));
        },
        .list_append => {
            const items = a[0].array();
            const out = heap.newArray(items.len + 1, types.listMask(imp.binds.get('T')));
            @memcpy(out.items()[0..items.len], items);
            out.items()[items.len] = a[1];
            return .{ .obj = &out.obj };
        },

        .map_new => return heap.map(imp.binds.get('K').isRef(), imp.binds.get('V').isRef()),
        .array_new => return heap.map(false, imp.binds.get('T').isRef()),
        .array_from_list => {
            const made = heap.map(false, imp.binds.get('T').isRef());
            made.map().fill(heap, a[0].array());
            return made;
        },
        .array_push => {
            a[0].map().push(heap, a[1]);
            return .unit;
        },
        .array_pop => return if (a[0].map().pop()) |v| heap.some(v, imp.binds.get('T').isRef()) else heap.none(),
        .array_get => return if (a[0].map().find(map.Int, .{}, a[1])) |v| heap.some(v, imp.binds.get('T').isRef()) else heap.none(),
        .array_len => return int(a[0].map().len),
        .index_array => return a[0].map().find(map.Int, .{}, a[1]) orelse rt.outOfRange(a[1].int, a[0].map().len),
        .index_bytes => {
            const b = a[0].blob();
            if (a[1].int < 0 or a[1].int >= b.len) return rt.outOfRange(a[1].int, b.len);
            return Value.of(b[@intCast(a[1].int)]);
        },
        .index_set => {
            const m = a[0].map();
            if (a[1].int < 0 or a[1].int >= m.len) return rt.outOfRange(a[1].int, m.len);
            m.put(heap, map.Int, .{}, a[1], a[2]);
            return .unit;
        },
        .set_new => return heap.map(imp.binds.get('T').isRef(), false),
        .map_get => {
            const v = find(a[0].map(), imp.binds.get('K'), a[1]) orelse return heap.none();
            return heap.some(v, imp.binds.get('V').isRef());
        },
        .set_contains => return boolean(find(a[0].map(), imp.binds.get('T'), a[1]) != null),
        .map_set => {
            put(heap, a[0].map(), imp.binds.get('K'), a[1], a[2]);
            return .unit;
        },
        .set_insert => {
            put(heap, a[0].map(), imp.binds.get('T'), a[1], .unit);
            return .unit;
        },
        .map_remove, .set_remove => {
            const ty = if (imp.op == .map_remove) imp.binds.get('K') else imp.binds.get('T');
            const m = a[0].map();
            switch (keysOf(ty)) {
                .scalar => m.remove(heap, map.Int, .{}, a[1]),
                .bytes => m.remove(heap, map.Bytes, .{}, a[1]),
                .other => m.remove(heap, map.Other, .{ .ty = ty }, a[1]),
            }
            return .unit;
        },
        .map_len => return int(a[0].map().len),
        .set_is_empty => return boolean(a[0].map().len == 0),
        // Snapshots in the order the keys were first set; a key removed and
        // set again goes to the end.
        .set_values, .map_keys, .map_values, .array_to_list => {
            const m = a[0].map();
            const list = heap.newArray(m.len, types.listMask(imp.result.a.?));
            if (imp.op == .map_values or imp.op == .array_to_list) if (m.items()) |items| {
                @memcpy(list.items(), items);
                return .{ .obj = &list.obj };
            };
            var it = m.iterator();
            for (list.items()) |*slot| {
                const e = it.next().?;
                slot.* = if (imp.op == .map_values) e.val else e.key;
            }
            return .{ .obj = &list.obj };
        },

        .equal => return boolean(value.equal(imp.binds.get('T'), a[0], a[1])),

        .exit => {
            const code = a[0].int;
            if (code < 0 or code > 255) return rt.trap("InvalidArgument", "exit status {d} is outside 0..255", .{code});
            if (rt.exit_code == null) rt.exit_code = @intCast(code);
            // Every task is cancelled, so deferred cleanup runs; this one unwinds now.
            rt.stop();
            return rt.trap("Exit", "exit({d})", .{code});
        },
        .program_name => return heap.bytes(rt.program_name),
        .eprint => {
            host.writeLine(2, a[0].blob());
            return .unit;
        },
        .string_join => {
            const parts = a[0].array();
            const sep = a[1].blob();
            var total: usize = 0;
            for (parts, 0..) |part, i| total += part.blob().len + if (i > 0) sep.len else 0;
            const joined = heap.newBlob(total);
            var o: usize = 0;
            for (parts, 0..) |part, i| {
                if (i > 0) {
                    @memcpy(joined.data()[o .. o + sep.len], sep);
                    o += sep.len;
                }
                @memcpy(joined.data()[o .. o + part.blob().len], part.blob());
                o += part.blob().len;
            }
            return .{ .obj = &joined.obj };
        },
        .int_parse => {
            const text = a[0].blob();
            // Decimal only, with an optional sign: no spaces, underscores or radix prefixes.
            const digits = if (text.len > 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
            if (digits.len == 0) return heap.none();
            for (digits) |ch| if (ch < '0' or ch > '9') return heap.none();
            const n = std.fmt.parseInt(i64, text, 10) catch return heap.none();
            return heap.some(.{ .int = n }, false);
        },
        .bytes_get => {
            const b = a[0].blob();
            const i = a[1].int;
            return if (i >= 0 and i < b.len) heap.some(Value.of(b[@intCast(i)]), false) else heap.none();
        },
        .bytes_slice => {
            // Bounds are clamped to the bytes, so a slice never traps.
            const b = a[0].blob();
            const from = clamp(a[1].int, b.len);
            const to = @max(from, clamp(a[2].int, b.len));
            return heap.bytes(b[from..to]);
        },
        .bytes_find => {
            const b = a[0].blob();
            const from = if (a.len > 2) clamp(a[2].int, b.len) else 0;
            const i = std.mem.indexOfPos(u8, b, from, a[1].blob()) orelse return heap.none();
            return heap.some(int(i), false);
        },
        .bytes_rfind => {
            const i = std.mem.lastIndexOf(u8, a[0].blob(), a[1].blob()) orelse return heap.none();
            return heap.some(int(i), false);
        },
        .bytes_count => return int(std.mem.count(u8, a[0].blob(), &.{a[1].byte})),

        else => return host.call(rt, imp, a),
    }
}
