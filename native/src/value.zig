//! Runtime values and heap objects.
//!
//! Scalars are stored inline. Everything else is a garbage-collected object:
//!   Blob     String and Bytes
//!   Array    records, tuples and lists
//!   Variant  enum, Option and Result values: a case ordinal and that case's fields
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

/// String or Bytes: the header is followed directly by `len` bytes.
pub const Blob = struct {
    obj: Obj,
    len: usize,

    pub fn data(b: *Blob) []u8 {
        return @as([*]u8, @ptrCast(b))[@sizeOf(Blob)..][0..b.len];
    }
};
/// Record, tuple or list: the header is followed directly by `len` values.
pub const Array = struct {
    obj: Obj,
    len: usize,

    pub fn items(a: *Array) []Value {
        const first: [*]Value = @ptrCast(@alignCast(@as([*]u8, @ptrCast(a)) + @sizeOf(Array)));
        return first[0..a.len];
    }
};
/// Enum, Option or Result value: the header is followed directly by the case's `len` fields.
pub const Variant = struct {
    obj: Obj,
    /// Ordinal of the case.
    tag: u32,
    len: u32,

    pub fn fields(v: *Variant) []Value {
        const first: [*]Value = @ptrCast(@alignCast(@as([*]u8, @ptrCast(v)) + @sizeOf(Variant)));
        return first[0..v.len];
    }
};
pub const Entry = struct { key: Value, val: Value };
pub const MapObj = struct { obj: Obj, entries: std.StringArrayHashMapUnmanaged(Entry) = .empty };

pub const Value = union(enum) {
    unit,
    boolean: bool,
    byte: u8,
    int: i64,
    obj: *Obj,

    pub fn blob(v: Value) []u8 {
        return @as(*Blob, @fieldParentPtr("obj", v.obj)).data();
    }
    pub fn array(v: Value) []Value {
        return @as(*Array, @fieldParentPtr("obj", v.obj)).items();
    }
    pub fn variant(v: Value) *Variant {
        return @fieldParentPtr("obj", v.obj);
    }
    pub fn map(v: Value) *MapObj {
        return @fieldParentPtr("obj", v.obj);
    }
};

comptime {
    std.debug.assert(@sizeOf(Array) % @alignOf(Value) == 0);
    std.debug.assert(@sizeOf(Variant) % @alignOf(Value) == 0);
}

/// Object allocation and accounting for the collector. Blobs, arrays and
/// variants are single blocks; small ones come from per-size free lists that
/// the sweep refills, which is much cheaper than a general-purpose malloc for
/// the short-lived values a guest produces.
pub const Heap = struct {
    head: ?*Obj = null,
    /// Bytes allocated since the last collection.
    recent: usize = 0,
    live: usize = 0,
    /// Shared, permanently pinned values for field-free cases with small tags (None, plain enum cases).
    nullary: [8]?*Variant = @splat(null),
    free_lists: [small_max / granule + 1]?*FreeCell = @splat(null),
    /// False under UVSTACK_GC_STRESS: every object is then its own malloc block,
    /// so Valgrind and similar tools can see a use after free.
    pooled: bool = true,
    bump: []align(granule) u8 = &.{},

    const granule = 16;
    const small_max = 256;
    const chunk_size = 64 * 1024;
    const FreeCell = struct { next: ?*FreeCell };

    fn alloc(h: *Heap, size: usize) [*]align(granule) u8 {
        h.recent += size;
        if (size > small_max or !h.pooled) return @alignCast(@as([*]u8, @ptrCast(std.c.malloc(size) orelse util.oom())));
        const class = (size + granule - 1) / granule;
        if (h.free_lists[class]) |cell| {
            h.free_lists[class] = cell.next;
            return @ptrCast(@alignCast(cell));
        }
        const rounded = class * granule;
        if (h.bump.len < rounded) {
            const fresh = util.gpa.alignedAlloc(u8, .fromByteUnits(granule), chunk_size) catch util.oom();
            h.bump = fresh; // the tail of the previous chunk is abandoned; chunks are never returned
        }
        const block = h.bump[0..rounded];
        h.bump = @alignCast(h.bump[rounded..]);
        return block.ptr;
    }
    /// Return a block obtained from `alloc` with the same `size`.
    pub fn free(h: *Heap, ptr: *anyopaque, size: usize) void {
        if (size > small_max or !h.pooled) return std.c.free(ptr);
        const class = (size + granule - 1) / granule;
        const cell: *FreeCell = @ptrCast(@alignCast(ptr));
        cell.* = .{ .next = h.free_lists[class] };
        h.free_lists[class] = cell;
    }

    /// Add an object allocated elsewhere (sources, tasks, handles, maps) to the collector's list.
    pub fn track(h: *Heap, obj: *Obj, size: usize) void {
        obj.next = h.head;
        h.head = obj;
        h.recent += size;
    }
    fn link(h: *Heap, obj: *Obj) void {
        obj.next = h.head;
        h.head = obj;
    }

    pub fn blobSize(len: usize) usize {
        return @sizeOf(Blob) + len;
    }
    pub fn arraySize(len: usize) usize {
        return @sizeOf(Array) + len * @sizeOf(Value);
    }
    pub fn variantSize(len: usize) usize {
        return @sizeOf(Variant) + len * @sizeOf(Value);
    }

    /// A new blob of `len` bytes for the caller to fill.
    pub fn newBlob(h: *Heap, len: usize) *Blob {
        const b: *Blob = @ptrCast(@alignCast(h.alloc(blobSize(len))));
        b.* = .{ .obj = .{ .kind = .blob }, .len = len };
        h.link(&b.obj);
        return b;
    }
    pub fn bytes(h: *Heap, data: []const u8) Value {
        const b = h.newBlob(data.len);
        @memcpy(b.data(), data);
        return .{ .obj = &b.obj };
    }
    /// A new array of `len` values for the caller to fill before the next collection.
    pub fn newArray(h: *Heap, len: usize) *Array {
        const a: *Array = @ptrCast(@alignCast(h.alloc(arraySize(len))));
        a.* = .{ .obj = .{ .kind = .array }, .len = len };
        h.link(&a.obj);
        return a;
    }
    pub fn array(h: *Heap, items: []const Value) Value {
        const a = h.newArray(items.len);
        @memcpy(a.items(), items);
        return .{ .obj = &a.obj };
    }
    /// Copy `data` (owned by `util.gpa`) into a blob and release it.
    pub fn bytesOwned(h: *Heap, data: []u8) Value {
        defer util.gpa.free(data);
        return h.bytes(data);
    }
    /// Copy `items` (owned by `util.gpa`) into an array and release them.
    pub fn arrayOwned(h: *Heap, items: []Value) Value {
        defer util.gpa.free(items);
        return h.array(items);
    }
    /// The value of case `tag` with the given fields.
    pub fn variant(h: *Heap, tag: u32, fields: []const Value) Value {
        const shareable = fields.len == 0 and tag < h.nullary.len;
        if (shareable) {
            // Values are immutable and compared structurally, so every use can share one object.
            if (h.nullary[tag]) |shared| return .{ .obj = &shared.obj };
        }
        const v: *Variant = @ptrCast(@alignCast(h.alloc(variantSize(fields.len))));
        v.* = .{ .obj = .{ .kind = .variant }, .tag = tag, .len = @intCast(fields.len) };
        @memcpy(v.fields(), fields);
        h.link(&v.obj);
        if (shareable) {
            v.obj.pins = 1;
            h.nullary[tag] = v;
        }
        return .{ .obj = &v.obj };
    }
    pub fn map(h: *Heap) Value {
        const m = util.create(MapObj);
        m.* = .{ .obj = .{ .kind = .map } };
        h.track(&m.obj, @sizeOf(MapObj));
        return .{ .obj = &m.obj };
    }

    pub fn none(h: *Heap) Value {
        return h.variant(0, &.{});
    }
    pub fn some(h: *Heap, v: Value) Value {
        return h.variant(1, &.{v});
    }
    pub fn ok(h: *Heap, v: Value) Value {
        return h.variant(0, &.{v});
    }
    pub fn err(h: *Heap, v: Value) Value {
        return h.variant(1, &.{v});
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
            if (x.tag != y.tag) return false;
            for (ty.cases[x.tag].fields, x.fields(), y.fields()) |t, p, q| if (!equal(t, p, q)) return false;
            return true;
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
            for (ty.cases[x.tag].fields, x.fields()) |t, f| writeKey(t, f, out);
        },
        else => unreachable, // the verifier only admits hashable key types
    }
}
