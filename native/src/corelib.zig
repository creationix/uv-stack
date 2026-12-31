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

/// Canonical key bytes of a hashable value, in a scratch buffer that is valid until the next call.
var key_scratch: util.Vec(u8) = .{};
fn key(ty: *const types.Ty, v: Value) []const u8 {
    key_scratch.clear();
    value.writeKey(ty, v, &key_scratch);
    return key_scratch.slice();
}

/// Before inserting `k`: a small map grows to 1, 2, 4 and then 8 entries,
/// where the hash map's own growth would make room for a dozen at once. A
/// connection's set of one subscription is then one entry, not twelve.
fn room(m: *value.MapObj, k: []const u8) void {
    const n = m.entries.count();
    if (n >= 8 or m.entries.getIndex(k) != null) return;
    const want = std.math.ceilPowerOfTwoAssert(usize, n + 1);
    if (m.entries.entries.capacity < want) m.entries.entries.setCapacity(util.gpa, want) catch util.oom();
}

/// A map that was a list gets a key that is not the next, or loses one that is not the last.
fn unlist(heap: *value.Heap, m: *value.MapObj) void {
    heap.grew(m.list.len() * value.MapObj.entry_cost);
    m.unlist();
}

/// The value of a key, which is an Int, or `string`: a String, Bytes or a refinement.
pub fn mapFind(m: *value.MapObj, string: bool, k: Value) ?Value {
    if (!string and m.list.len() > 0) return if (m.listed(k.int)) |i| m.list.slice()[i] else null;
    return (m.entries.get(key(if (string) &types.string_t else &types.int_t, k)) orelse return null).val;
}
pub fn mapSet(heap: *value.Heap, m: *value.MapObj, string: bool, k: Value, v: Value) void {
    if (m.val_ref) heap.shade(v.obj);
    if (!string and m.entries.count() == 0) {
        if (m.listed(k.int)) |i| {
            m.list.slice()[i] = v;
            return;
        }
        if (k.int == m.list.len()) {
            m.append(v);
            return heap.grew(value.MapObj.listed_cost);
        }
        unlist(heap, m);
    }
    put(heap, m, key(if (string) &types.string_t else &types.int_t, k), k, v);
}
fn put(heap: *value.Heap, m: *value.MapObj, bytes: []const u8, k: Value, v: Value) void {
    room(m, bytes);
    const slot = m.entries.getOrPut(util.gpa, bytes) catch util.oom();
    if (!slot.found_existing) {
        slot.key_ptr.* = util.dupe(u8, slot.key_ptr.*); // the map owns its keys
        heap.grew(value.MapObj.entry_cost);
    }
    slot.value_ptr.* = .{ .key = k, .val = v };
    if (m.key_ref) heap.shade(k.obj);
}
pub fn setAdd(heap: *value.Heap, m: *value.MapObj, string: bool, k: Value) void {
    add(heap, m, key(if (string) &types.string_t else &types.int_t, k), k);
}
fn add(heap: *value.Heap, m: *value.MapObj, bytes: []const u8, k: Value) void {
    if (m.entries.getIndex(bytes) == null) put(heap, m, bytes, k, .unit);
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
        .set_new => return heap.map(imp.binds.get('T').isRef(), false),
        .map_get => {
            const m = a[0].map();
            if (m.list.len() > 0) return if (m.listed(a[1].int)) |i| heap.some(m.list.slice()[i], m.val_ref) else heap.none();
            return if (m.entries.get(key(imp.binds.get('K'), a[1]))) |e| heap.some(e.val, imp.binds.get('V').isRef()) else heap.none();
        },
        .map_set => {
            const k = imp.binds.get('K');
            const m = a[0].map();
            if (k.kind == .int) mapSet(heap, m, false, a[1], a[2]) else {
                if (m.val_ref) heap.shade(a[2].obj);
                put(heap, m, key(k, a[1]), a[1], a[2]);
            }
            return .unit;
        },
        .map_remove, .set_remove => {
            const m = a[0].map();
            if (m.list.len() > 0) {
                const i = m.listed(a[1].int) orelse return .unit;
                if (i == m.list.len() - 1) {
                    rt.mapRemoving(m, i);
                    _ = m.list.pop();
                    return .unit;
                }
                unlist(heap, m);
            }
            const k = key(if (imp.op == .map_remove) imp.binds.get('K') else imp.binds.get('T'), a[1]);
            const entries = &m.entries;
            if (entries.getIndex(k)) |i| {
                rt.mapRemoving(m, i);
                const stored = entries.keys()[i];
                entries.orderedRemoveAt(i);
                util.gpa.free(stored);
            }
            return .unit;
        },
        .set_insert => {
            add(heap, a[0].map(), key(imp.binds.get('T'), a[1]), a[1]);
            return .unit;
        },
        .set_contains => return boolean(a[0].map().entries.contains(key(imp.binds.get('T'), a[1]))),
        .map_len => return .{ .int = @intCast(a[0].map().count()) },
        .set_is_empty => return boolean(a[0].map().entries.count() == 0),
        .set_values => {
            const entries = a[0].map().entries.values();
            const list = heap.newArray(entries.len, types.listMask(imp.binds.get('T')));
            for (entries, list.items()) |e, *slot| slot.* = e.key;
            return .{ .obj = &list.obj };
        },

        // Snapshots in the order the keys were first set; a key removed and
        // set again goes to the end.
        .map_keys => {
            const m = a[0].map();
            const list = heap.newArray(m.count(), types.listMask(imp.binds.get('K')));
            if (m.list.len() > 0) {
                for (list.items(), 0..) |*slot, i| slot.* = int(i);
                return .{ .obj = &list.obj };
            }
            const entries = m.entries.values();
            for (entries, list.items()) |e, *slot| slot.* = e.key;
            return .{ .obj = &list.obj };
        },
        .map_values => {
            const m = a[0].map();
            if (m.list.len() > 0) return heap.array(m.list.slice(), types.listMask(imp.binds.get('V')));
            const entries = m.entries.values();
            const list = heap.newArray(entries.len, types.listMask(imp.binds.get('V')));
            for (entries, list.items()) |e, *slot| slot.* = e.val;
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
