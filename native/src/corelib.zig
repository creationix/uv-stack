//! Import dispatch and the required `core.*` library.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const host = @import("host.zig");
const Value = value.Value;
const Runtime = vm.Runtime;

fn boolean(b: bool) Value {
    return .{ .boolean = b };
}
fn int(n: usize) Value {
    return .{ .int = @intCast(n) };
}
fn isAlnum(b: u8) bool {
    return (b >= '0' and b <= '9') or (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z');
}

/// Canonical key bytes of a hashable value, in a scratch buffer that is valid until the next call.
var key_scratch: util.Vec(u8) = .{};
fn key(ty: *const types.Ty, v: Value) []const u8 {
    key_scratch.clear();
    value.writeKey(ty, v, &key_scratch);
    return key_scratch.slice();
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
            for (b, list.items()) |x, *slot| slot.* = .{ .byte = x };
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

        .map_new => return heap.map(imp.binds.get('K').isRef(), imp.binds.get('V').isRef()),
        .set_new => return heap.map(imp.binds.get('T').isRef(), false),
        .map_get => {
            return if (a[0].map().entries.get(key(imp.binds.get('K'), a[1]))) |e| heap.some(e.val, imp.binds.get('V').isRef()) else heap.none();
        },
        .map_set => {
            const slot = a[0].map().entries.getOrPut(util.gpa, key(imp.binds.get('K'), a[1])) catch util.oom();
            if (!slot.found_existing) slot.key_ptr.* = util.dupe(u8, slot.key_ptr.*); // the map owns its keys
            slot.value_ptr.* = .{ .key = a[1], .val = a[2] };
            return .unit;
        },
        .map_remove, .set_remove => {
            const k = key(if (imp.op == .map_remove) imp.binds.get('K') else imp.binds.get('T'), a[1]);
            const entries = &a[0].map().entries;
            if (entries.getIndex(k)) |i| {
                const stored = entries.keys()[i];
                entries.orderedRemoveAt(i);
                util.gpa.free(stored);
            }
            return .unit;
        },
        .set_insert => {
            const slot = a[0].map().entries.getOrPut(util.gpa, key(imp.binds.get('T'), a[1])) catch util.oom();
            if (!slot.found_existing) {
                slot.key_ptr.* = util.dupe(u8, slot.key_ptr.*); // the set owns its keys
                slot.value_ptr.* = .{ .key = a[1], .val = .unit };
            }
            return .unit;
        },
        .set_is_empty => return boolean(a[0].map().entries.count() == 0),
        .set_values => {
            const entries = a[0].map().entries.values();
            const list = heap.newArray(entries.len, types.listMask(imp.binds.get('T')));
            for (entries, list.items()) |e, *slot| slot.* = e.key;
            return .{ .obj = &list.obj };
        },

        .equal => return boolean(value.equal(imp.binds.get('T'), a[0], a[1])),

        else => return host.call(rt, imp, a),
    }
}
