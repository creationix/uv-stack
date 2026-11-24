//! Runtime values and heap objects.
//!
//! Scalars are stored inline. Everything else is a garbage-collected object:
//!   Blob     String and Bytes
//!   Array    records, tuples and lists
//!   Variant  enum, Option and Result values
//!   MapObj   Map and Set (insertion ordered, keyed by canonical bytes)
//!   Source   plain sources, tasks and handles (see vm.zig)
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const Ty = types.Ty;

pub const ObjKind = enum(u8) { blob, array, variant, map, source };

pub const Obj = struct {
    kind: ObjKind,
    marked: bool = false,
    /// Nonzero while native code (an in-flight request) refers to the object.
    pins: u32 = 0,
    next: ?*Obj = null,
};

pub const Blob = struct { obj: Obj, data: []u8 };
pub const Array = struct { obj: Obj, items: []Value };
pub const Variant = struct { obj: Obj, tag: u32, val: Value };
pub const Entry = struct { key: Value, val: Value };
pub const MapObj = struct { obj: Obj, entries: std.StringArrayHashMapUnmanaged(Entry) = .empty };

pub const Value = union(enum) {
    unit,
    boolean: bool,
    byte: u8,
    int: i64,
    obj: *Obj,

    pub fn blob(v: Value) []u8 {
        return @as(*Blob, @fieldParentPtr("obj", v.obj)).data;
    }
    pub fn array(v: Value) []Value {
        return @as(*Array, @fieldParentPtr("obj", v.obj)).items;
    }
    pub fn variant(v: Value) *Variant {
        return @fieldParentPtr("obj", v.obj);
    }
    pub fn map(v: Value) *MapObj {
        return @fieldParentPtr("obj", v.obj);
    }
};

/// Allocation list and accounting for the collector.
pub const Heap = struct {
    head: ?*Obj = null,
    /// Bytes allocated since the last collection.
    recent: usize = 0,
    live: usize = 0,

    pub fn track(h: *Heap, obj: *Obj, size: usize) void {
        obj.next = h.head;
        h.head = obj;
        h.recent += size;
    }

    pub fn bytes(h: *Heap, data: []const u8) Value {
        const b = util.create(Blob);
        b.* = .{ .obj = .{ .kind = .blob }, .data = util.dupe(u8, data) };
        h.track(&b.obj, @sizeOf(Blob) + data.len);
        return .{ .obj = &b.obj };
    }
    /// Takes ownership of `data`, which must come from `util.gpa`.
    pub fn bytesOwned(h: *Heap, data: []u8) Value {
        const b = util.create(Blob);
        b.* = .{ .obj = .{ .kind = .blob }, .data = data };
        h.track(&b.obj, @sizeOf(Blob) + data.len);
        return .{ .obj = &b.obj };
    }
    /// Takes ownership of `items`.
    pub fn arrayOwned(h: *Heap, items: []Value) Value {
        const a = util.create(Array);
        a.* = .{ .obj = .{ .kind = .array }, .items = items };
        h.track(&a.obj, @sizeOf(Array) + items.len * @sizeOf(Value));
        return .{ .obj = &a.obj };
    }
    pub fn array(h: *Heap, items: []const Value) Value {
        return h.arrayOwned(util.dupe(Value, items));
    }
    pub fn variant(h: *Heap, tag: u32, val: Value) Value {
        const v = util.create(Variant);
        v.* = .{ .obj = .{ .kind = .variant }, .tag = tag, .val = val };
        h.track(&v.obj, @sizeOf(Variant));
        return .{ .obj = &v.obj };
    }
    pub fn map(h: *Heap) Value {
        const m = util.create(MapObj);
        m.* = .{ .obj = .{ .kind = .map } };
        h.track(&m.obj, @sizeOf(MapObj));
        return .{ .obj = &m.obj };
    }

    pub fn none(h: *Heap) Value {
        return h.variant(0, .unit);
    }
    pub fn some(h: *Heap, v: Value) Value {
        return h.variant(1, v);
    }
    pub fn ok(h: *Heap, v: Value) Value {
        return h.variant(0, v);
    }
    pub fn err(h: *Heap, v: Value) Value {
        return h.variant(1, v);
    }
    /// core.Error record: (code, message, native: Option<Int>).
    pub fn errorValue(h: *Heap, code: []const u8, message: []const u8, native: ?i64) Value {
        const n = if (native) |x| h.some(.{ .int = x }) else h.none();
        return h.array(&.{ h.bytes(code), h.bytes(message), n });
    }
};

pub fn equal(ty: *const Ty, a: Value, b: Value) bool {
    switch (ty.kind) {
        .unit => return true,
        .boolean => return a.boolean == b.boolean,
        .byte => return a.byte == b.byte,
        .int => return a.int == b.int,
        .string, .bytes, .newtype => return std.mem.eql(u8, a.blob(), b.blob()),
        .record, .tuple => {
            for (ty.items, a.array(), b.array()) |t, x, y| if (!equal(t, x, y)) return false;
            return true;
        },
        .enumeration, .option, .result => {
            const x = a.variant();
            const y = b.variant();
            return x.tag == y.tag and equal(ty.cases[x.tag].payload, x.val, y.val);
        },
        .list => {
            const xs = a.array();
            const ys = b.array();
            if (xs.len != ys.len) return false;
            for (xs, ys) |x, y| if (!equal(ty.a.?, x, y)) return false;
            return true;
        },
        else => return a.obj == b.obj, // handles, tasks, sources and mutable collections: identity
    }
}

/// Append a canonical key for a hashable value; equal values give equal keys.
pub fn writeKey(ty: *const Ty, v: Value, out: *util.Vec(u8)) void {
    switch (ty.kind) {
        .unit => {},
        .boolean => out.push(@intFromBool(v.boolean)),
        .byte => out.push(v.byte),
        .int => out.pushSlice(std.mem.asBytes(&v.int)),
        .string, .bytes, .newtype => {
            const data = v.blob();
            const n: u32 = @intCast(data.len);
            out.pushSlice(std.mem.asBytes(&n));
            out.pushSlice(data);
        },
        .record, .tuple => for (ty.items, v.array()) |t, x| writeKey(t, x, out),
        .enumeration, .option, .result => {
            const x = v.variant();
            out.pushSlice(std.mem.asBytes(&x.tag));
            writeKey(ty.cases[x.tag].payload, x.val, out);
        },
        else => unreachable, // the verifier only admits hashable key types
    }
}
