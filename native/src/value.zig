//! Runtime values and heap objects.
//!
//! A value is one untagged 8-byte slot: the verifier has proved every type, so
//! nothing at run time needs to ask what a slot holds. Unit, Bool, Byte and Int
//! are scalars, stored inline. Everything else is a reference to a
//! garbage-collected object:
//!   Blob     String and Bytes
//!   Array    records, tuples and lists
//!   Variant  enum, Option and Result values: a case ordinal and that case's fields
//!   MapObj   Map and Set (insertion ordered, keyed by canonical bytes, or an
//!            array of values while a map's keys are 0, 1, 2 and so on)
//!   Source   plain sources, tasks and handles (see vm.zig)
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const Ty = types.Ty;

pub const ObjKind = enum(u8) { blob, array, variant, map, source };

pub const Obj = struct {
    kind: ObjKind,
    marked: bool = false,
    /// On the heap's pinned list, which holds each object at most once.
    listed: bool = false,
    /// Visited by the stress check that marking missed nothing.
    seen: bool = false,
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
    /// Bit i is set when item i is a reference; bit 63 also covers every later item.
    mask: u64,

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
    /// Bit i is set when field i is a reference.
    mask: u64,

    pub fn fields(v: *Variant) []Value {
        const first: [*]Value = @ptrCast(@alignCast(@as([*]u8, @ptrCast(v)) + @sizeOf(Variant)));
        return first[0..v.len];
    }
};
pub const Entry = struct { key: Value, val: Value };
pub const MapObj = struct {
    obj: Obj,
    key_ref: bool,
    val_ref: bool,
    /// Empty while `list` is in use.
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    /// The values of a map whose keys are the Ints 0, 1, 2 and so on, first
    /// set in that order: how a program builds a list. Any other key moves
    /// them all to `entries`.
    list: util.Vec(Value) = .{},

    /// About what an entry takes, with its key, hash and spare room, and
    /// what a value in `list` does.
    pub const entry_cost = 96;
    pub const listed_cost = 16;

    pub fn count(m: *const MapObj) usize {
        return m.list.len() + m.entries.count();
    }
    pub fn size(m: *const MapObj) usize {
        return @sizeOf(MapObj) + m.entries.count() * entry_cost + m.list.len() * listed_cost;
    }
    /// Where `list` holds the value of `key`, if it does.
    pub fn listed(m: *const MapObj, key: i64) ?usize {
        return if (key >= 0 and key < m.list.len()) @intCast(key) else null;
    }
    /// Add the value of the next key, growing as `entries` does: 1, 2, 4, 8, then by more at once.
    pub fn append(m: *MapObj, v: Value) void {
        const n = m.list.len();
        if (n < 8) m.list.list.ensureTotalCapacityPrecise(util.gpa, std.math.ceilPowerOfTwoAssert(usize, n + 1)) catch util.oom();
        m.list.push(v);
    }
    /// Move the values of `list` to `entries`, in the same order.
    pub fn unlist(m: *MapObj) void {
        m.entries.ensureTotalCapacity(util.gpa, m.list.len()) catch util.oom();
        for (m.list.slice(), 0..) |v, i| {
            const k: i64 = @intCast(i);
            m.entries.putAssumeCapacityNoClobber(util.dupe(u8, std.mem.asBytes(&k)), .{ .key = .{ .int = k }, .val = v });
        }
        m.list.deinit();
        m.list = .{};
    }
};

/// Does item `i` of an aggregate with this mask hold a reference?
pub fn refAt(mask: u64, i: usize) bool {
    return (mask >> @intCast(@min(i, 63))) & 1 != 0;
}

pub const Value = extern union {
    int: i64,
    boolean: bool,
    byte: u8,
    obj: *Obj,

    pub const unit: Value = .{ .int = 0 };
    /// An empty reference slot (an uninitialized local).
    pub const nil: Value = .{ .int = 0 };

    /// The object in a reference slot, or null if the slot is empty.
    pub fn ref(v: Value) ?*Obj {
        return @ptrFromInt(@as(usize, @bitCast(v.int)));
    }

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
    /// Every object pinned since the last collection, so finding the roots
    /// native code holds needs no walk over the whole heap.
    pinned: util.Vec(*Obj) = .{},
    /// Objects marked but not yet traced, while a collection marks.
    gray: util.Vec(*Obj) = .{},
    /// How a new object starts: unmarked, or while a collection marks,
    /// marked and queued for tracing, since what it holds may be on no
    /// stack by the time marking ends; once marking is done, marked.
    color: enum { white, gray, black } = .white,
    /// Bytes allocated since the last collection.
    recent: usize = 0,
    /// Where `recent` ends the running task's slice, and the turn with it.
    pause_at: usize = std.math.maxInt(usize),
    /// The instructions left to the task that is running, if one is.
    fuel: ?*u64 = null,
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

    /// Count memory that the program has asked for, here or for a map that grew.
    pub fn grew(h: *Heap, size: usize) void {
        h.recent += size;
        // A turn that has allocated its share stops after this instruction,
        // so the collector steps before the program allocates more.
        if (h.recent > h.pause_at) if (h.fuel) |fuel| {
            fuel.* = 1;
        };
    }
    fn alloc(h: *Heap, size: usize) [*]align(granule) u8 {
        h.grew(size);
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
        h.adopt(obj);
        h.recent += size;
    }
    /// Keep `obj` alive while native code refers to it; `unpin` releases it.
    pub fn pin(h: *Heap, obj: *Obj) void {
        h.shade(obj);
        obj.pins += 1;
        if (obj.listed) return;
        obj.listed = true;
        h.pinned.push(obj);
    }
    /// The write barrier: call it with a reference stored where marking may
    /// already have looked, in an existing map, source or handle. While a
    /// collection marks, the object is queued so marking cannot miss it.
    pub fn shade(h: *Heap, obj: *Obj) void {
        if (h.color != .gray or obj.marked) return;
        obj.marked = true;
        h.gray.push(obj);
    }
    /// Put `obj` back on the list of objects, as the sweep does with a survivor.
    pub fn link(h: *Heap, obj: *Obj) void {
        obj.next = h.head;
        h.head = obj;
    }
    /// Add a new object to the list, colored for the collection under way.
    fn adopt(h: *Heap, obj: *Obj) void {
        h.link(obj);
        switch (h.color) {
            .white => {},
            .gray => {
                obj.marked = true;
                h.gray.push(obj);
            },
            .black => obj.marked = true,
        }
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
        h.adopt(&b.obj);
        return b;
    }
    pub fn bytes(h: *Heap, data: []const u8) Value {
        const b = h.newBlob(data.len);
        @memcpy(b.data(), data);
        return .{ .obj = &b.obj };
    }
    /// A new array of `len` values for the caller to fill before the next collection.
    pub fn newArray(h: *Heap, len: usize, mask: u64) *Array {
        const a: *Array = @ptrCast(@alignCast(h.alloc(arraySize(len))));
        a.* = .{ .obj = .{ .kind = .array }, .len = len, .mask = mask };
        h.adopt(&a.obj);
        return a;
    }
    pub fn array(h: *Heap, items: []const Value, mask: u64) Value {
        const a = h.newArray(items.len, mask);
        @memcpy(a.items(), items);
        return .{ .obj = &a.obj };
    }
    /// Copy `data` (owned by `util.gpa`) into a blob and release it.
    pub fn bytesOwned(h: *Heap, data: []u8) Value {
        defer util.gpa.free(data);
        return h.bytes(data);
    }
    /// Copy `items` (owned by `util.gpa`) into an array and release them.
    pub fn arrayOwned(h: *Heap, items: []Value, mask: u64) Value {
        defer util.gpa.free(items);
        return h.array(items, mask);
    }
    /// A new value of case `tag` with room for `len` fields, for the caller to
    /// fill (and set `mask`) before the next collection.
    pub fn newVariant(h: *Heap, tag: u32, len: usize) *Variant {
        const shareable = len == 0 and tag < h.nullary.len;
        if (shareable) {
            // Values are immutable and compared structurally, so every use can share one object.
            if (h.nullary[tag]) |shared| return shared;
        }
        const v: *Variant = @ptrCast(@alignCast(h.alloc(variantSize(len))));
        v.* = .{ .obj = .{ .kind = .variant }, .tag = tag, .len = @intCast(len), .mask = 0 };
        h.adopt(&v.obj);
        if (shareable) {
            h.pin(&v.obj);
            h.nullary[tag] = v;
        }
        return v;
    }
    /// The value of case `tag` with the given fields; `mask` marks the reference fields.
    pub fn variant(h: *Heap, tag: u32, fields: []const Value, mask: u64) Value {
        const v = h.newVariant(tag, fields.len);
        if (fields.len > 0) {
            @memcpy(v.fields(), fields);
            v.mask = mask;
        }
        return .{ .obj = &v.obj };
    }
    pub fn map(h: *Heap, key_ref: bool, val_ref: bool) Value {
        const m = util.create(MapObj);
        m.* = .{ .obj = .{ .kind = .map }, .key_ref = key_ref, .val_ref = val_ref };
        h.track(&m.obj, @sizeOf(MapObj));
        return .{ .obj = &m.obj };
    }

    pub fn none(h: *Heap) Value {
        return h.variant(0, &.{}, 0);
    }
    pub fn some(h: *Heap, v: Value, is_ref: bool) Value {
        return h.variant(1, &.{v}, @intFromBool(is_ref));
    }
    pub fn ok(h: *Heap, v: Value, is_ref: bool) Value {
        return h.variant(0, &.{v}, @intFromBool(is_ref));
    }
    pub fn err(h: *Heap, v: Value, is_ref: bool) Value {
        return h.variant(1, &.{v}, @intFromBool(is_ref));
    }
    /// core.Error record: (code, message, native: Option<Int>).
    pub fn errorValue(h: *Heap, code: []const u8, message: []const u8, native: ?i64) Value {
        const n = if (native) |x| h.some(.{ .int = x }, false) else h.none();
        return h.array(&.{ h.bytes(code), h.bytes(message), n }, 0b111);
    }
};

pub fn equal(ty: *const Ty, a: Value, b: Value) bool {
    if (ty.recursive) return equalDeep(ty, a, b);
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

/// `equal` for a type that contains itself. Its values nest as deep as the
/// heap allows, so the walk keeps its place in a list, not on the native stack.
fn equalDeep(ty: *const Ty, a: Value, b: Value) bool {
    const Frame = struct { ty: *const Ty, a: Value, b: Value, next: usize = 0 };
    var stack: util.Vec(Frame) = .{};
    defer stack.deinit();
    stack.push(.{ .ty = ty, .a = a, .b = b });
    while (stack.pop()) |f| {
        if (f.a.obj == f.b.obj) continue; // one immutable value, such as a shared subtree
        var tys: []const *const Ty = &.{};
        var xs: []const Value = undefined;
        var ys: []const Value = undefined;
        switch (f.ty.kind) {
            .record, .tuple => {
                tys = f.ty.items;
                xs = f.a.array();
                ys = f.b.array();
            },
            .enumeration, .option, .result => {
                const x = f.a.variant();
                const y = f.b.variant();
                if (x.tag != y.tag) return false;
                tys = f.ty.cases[x.tag].fields;
                xs = x.fields();
                ys = y.fields();
            },
            .list => {
                xs = f.a.array();
                ys = f.b.array();
                if (xs.len != ys.len) return false;
            },
            else => unreachable, // only values with parts are pushed
        }
        var i = f.next;
        while (i < xs.len) : (i += 1) {
            const t = if (f.ty.kind == .list) f.ty.a.? else tys[i];
            switch (t.kind) {
                .record, .tuple, .enumeration, .option, .result, .list => {},
                else => {
                    if (!equal(t, xs[i], ys[i])) return false;
                    continue;
                },
            }
            if (i + 1 < xs.len) stack.push(.{ .ty = f.ty, .a = f.a, .b = f.b, .next = i + 1 });
            stack.push(.{ .ty = t, .a = xs[i], .b = ys[i] });
            break;
        }
    }
    return true;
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
