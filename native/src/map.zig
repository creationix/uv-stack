//! Maps, sets and arrays: insertion ordered, over one block of storage that the
//! collector owns like any other object. Growing makes a new block.
//!
//! A map whose keys are the Ints 0, 1, 2 and so on, first set in that order,
//! has a block of only the values, and an array is always such a map. Any
//! other key turns that into entries. Up to 8 entries are searched in order,
//! and more have an index after them in the block: the place of an entry, plus
//! one, at or after where its hash says. A removed entry stays, dead, until
//! the block fills up.
const std = @import("std");
const types = @import("types.zig");
const value = @import("value.zig");
const util = @import("util.zig");
const Value = value.Value;
const Heap = value.Heap;
const Obj = value.Obj;

pub const Map = extern struct {
    obj: Obj,
    store: ?*Store = null,
    /// How many entries are live.
    len: u32 = 0,
    key_ref: bool,
    val_ref: bool,

    pub const Iterator = struct {
        m: *const Map,
        at: u32 = 0,

        pub fn next(it: *Iterator) ?struct { key: Value, val: Value } {
            const s = it.m.store orelse return null;
            while (it.at < s.used) {
                const i = it.at;
                it.at += 1;
                if (s.listed) return .{ .key = .{ .int = i }, .val = s.values()[i] };
                const e = &s.entries()[i];
                if (e.live) return .{ .key = e.key, .val = e.val };
            }
            return null;
        }
    };
    pub fn iterator(m: *const Map) Iterator {
        return .{ .m = m };
    }

    /// The values of a map whose keys are their places, as an array's always are.
    pub fn items(m: *const Map) ?[]Value {
        const s = m.store orelse return &.{};
        return if (s.listed) s.values()[0..s.used] else null;
    }
    /// Give an empty array these values.
    pub fn fill(m: *Map, h: *Heap, from: []const Value) void {
        if (from.len == 0) return;
        const s = Store.create(h, m, std.math.cast(u32, from.len) orelse util.oom(), true);
        @memcpy(s.values()[0..from.len], from);
        s.used = s.cap;
        m.len = s.cap;
        m.keep(h, s);
    }
    /// Add to the end of an array.
    pub fn push(m: *Map, h: *Heap, v: Value) void {
        const s = m.store orelse return m.put(h, Int, .{}, .{ .int = 0 }, v);
        const to = if (s.used < s.cap) s else m.relist(h, s);
        to.values()[to.used] = v;
        to.used += 1;
        m.len += 1;
        if (m.val_ref) h.shade(&to.obj, v.obj);
    }
    /// Take the last value off an array.
    pub fn pop(m: *Map) ?Value {
        const s = m.store orelse return null;
        if (s.used == 0) return null;
        s.used -= 1;
        m.len -= 1;
        return s.values()[s.used];
    }

    pub fn find(m: *const Map, comptime K: type, by: K, k: Value) ?Value {
        const s = m.store orelse return null;
        if (s.listed) {
            const i: u64 = @bitCast(k.int);
            return if (i < s.used) s.values()[@intCast(i)] else null;
        }
        return (s.find(K, by, k) orelse return null).val;
    }
    /// Set a key's value. A set keeps the key that it has.
    pub fn put(m: *Map, h: *Heap, comptime K: type, by: K, k: Value, v: Value) void {
        if (K == Int) {
            if (m.store == null and k.int == 0) m.keep(h, Store.create(h, m, 1, true));
            if (m.store) |s| if (s.listed) {
                const i: u64 = @bitCast(k.int);
                if (i < s.used) {
                    s.values()[@intCast(i)] = v;
                    if (m.val_ref) h.shade(&s.obj, v.obj);
                    return;
                }
                if (i == s.used) {
                    const to = if (s.used < s.cap) s else m.relist(h, s);
                    to.values()[@intCast(i)] = v;
                    to.used += 1;
                    m.len += 1;
                    if (m.val_ref) h.shade(&to.obj, v.obj);
                    return;
                }
                m.unlist(h, s);
            };
        }
        if (m.store) |s| if (s.find(K, by, k)) |e| {
            e.val = v;
            if (m.val_ref) h.shade(&s.obj, v.obj);
            return;
        };
        const s = m.room(h, K, by);
        if (m.key_ref) h.shade(&s.obj, k.obj);
        if (m.val_ref) h.shade(&s.obj, v.obj);
        s.entries()[s.used] = .{ .key = k, .val = v, .hash = if (s.indexed()) by.hash(k) else 0, .live = true };
        if (s.indexed()) s.place(s.used);
        s.used += 1;
        m.len += 1;
    }
    pub fn remove(m: *Map, h: *Heap, comptime K: type, by: K, k: Value) void {
        var s = m.store orelse return;
        if (s.listed) {
            const i: u64 = @bitCast(k.int);
            if (i >= s.used) return;
            if (i == s.used - 1) {
                s.used -= 1;
                m.len -= 1;
                return;
            }
            m.unlist(h, s);
            s = m.store.?;
        }
        const e = s.find(K, by, k) orelse return;
        e.live = false;
        m.len -= 1;
        if (m.len == 0) m.store = null;
    }

    fn keep(m: *Map, h: *Heap, s: *Store) void {
        m.store = s;
        h.shade(&m.obj, &s.obj);
    }
    /// Longer storage for a list.
    fn relist(m: *Map, h: *Heap, s: *Store) *Store {
        const to = Store.create(h, m, grown(s.cap), true);
        @memcpy(to.values()[0..s.used], s.values()[0..s.used]);
        to.used = s.used;
        m.keep(h, to);
        return to;
    }
    /// Turn a list into entries, in the same order.
    fn unlist(m: *Map, h: *Heap, s: *Store) void {
        if (s.used == 0) {
            m.store = null;
            return;
        }
        const to = Store.create(h, m, std.math.ceilPowerOfTwoAssert(u32, s.used + 1), false);
        for (s.values()[0..s.used], 0..) |v, i| {
            const k: Value = .{ .int = @intCast(i) };
            to.add(.{ .key = k, .val = v, .hash = (Int{}).hash(k), .live = true });
        }
        m.keep(h, to);
    }
    /// Storage with room for one more entry.
    fn room(m: *Map, h: *Heap, comptime K: type, by: K) *Store {
        const s = m.store orelse {
            m.keep(h, Store.create(h, m, 1, false));
            return m.store.?;
        };
        if (s.used < s.cap) return s;
        // Growing leaves out what was removed, and that may be enough.
        const to = Store.create(h, m, if (m.len <= s.cap / 4 * 3 and s.cap >= 4) s.cap else grown(s.cap), false);
        for (s.entries()[0..s.used]) |e| if (e.live) {
            var copy = e;
            if (to.indexed() and !s.indexed()) copy.hash = by.hash(e.key);
            to.add(copy);
        };
        m.keep(h, to);
        return to;
    }
    fn grown(cap: u32) u32 {
        return std.math.mul(u32, cap, 2) catch util.oom();
    }
};

const Entry = extern struct { key: Value, val: Value, hash: u32, live: bool };

pub const Store = extern struct {
    obj: Obj,
    used: u32 = 0,
    cap: u32,
    /// The block is values, whose keys are their places.
    listed: bool,
    key_ref: bool,
    val_ref: bool,

    fn create(h: *Heap, m: *const Map, cap: u32, listed: bool) *Store {
        const s, const obj = h.alloc(Store, .store, sizeFor(cap, listed));
        s.* = .{ .obj = obj, .cap = cap, .listed = listed, .key_ref = m.key_ref, .val_ref = m.val_ref };
        if (s.indexed()) @memset(s.index(), 0);
        h.adopt(&s.obj);
        return s;
    }
    fn sizeFor(cap: u32, listed: bool) usize {
        const n: usize = cap;
        return @sizeOf(Store) + if (listed) n * @sizeOf(Value) else n * @sizeOf(Entry) + indexLen(cap) * @sizeOf(u32);
    }
    pub fn size(s: *const Store) usize {
        return sizeFor(s.cap, s.listed);
    }
    /// How long the index is, of entries.
    fn indexLen(cap: u32) usize {
        return if (cap > 8) @as(usize, cap) * 2 else 0;
    }
    fn indexed(s: *const Store) bool {
        return !s.listed and s.cap > 8;
    }
    fn data(s: *const Store) [*]u8 {
        return @constCast(@as([*]const u8, @ptrCast(s)) + @sizeOf(Store));
    }
    pub fn values(s: *const Store) [*]Value {
        return @ptrCast(@alignCast(s.data()));
    }
    pub fn entries(s: *const Store) [*]Entry {
        return @ptrCast(@alignCast(s.data()));
    }
    fn index(s: *const Store) []u32 {
        const at: [*]u32 = @ptrCast(@alignCast(s.data() + @as(usize, s.cap) * @sizeOf(Entry)));
        return at[0..indexLen(s.cap)];
    }

    inline fn find(s: *const Store, comptime K: type, by: K, k: Value) ?*Entry {
        const es = s.entries();
        if (!s.indexed()) {
            for (es[0..s.used]) |*e| if (e.live and by.same(e.key, k)) return e;
            return null;
        }
        const hash = by.hash(k);
        const slots = s.index();
        var i = hash & (slots.len - 1);
        while (slots[i] != 0) : (i = (i + 1) & (slots.len - 1)) {
            const e = &es[slots[i] - 1];
            if (e.hash == hash and e.live and by.same(e.key, k)) return e;
        }
        return null;
    }
    /// Put entry `n` in the index, which always has room: it is twice as long as the entries.
    fn place(s: *Store, n: u32) void {
        const slots = s.index();
        var i = s.entries()[n].hash & (slots.len - 1);
        while (slots[i] != 0) i = (i + 1) & (slots.len - 1);
        slots[i] = n + 1;
    }
    fn add(s: *Store, e: Entry) void {
        s.entries()[s.used] = e;
        if (s.indexed()) s.place(s.used);
        s.used += 1;
    }

    /// How many places the collector looks at.
    pub fn refCount(s: *const Store) usize {
        return if (s.key_ref or s.val_ref) s.used else 0;
    }
    /// Call `each` with every reference in places `from` up to `to`.
    pub inline fn trace(s: *const Store, from: usize, to: usize, ctx: anytype, comptime each: fn (@TypeOf(ctx), *Obj) void) void {
        if (s.listed) {
            if (s.val_ref) for (s.values()[from..to]) |v| each(ctx, v.obj);
        } else for (s.entries()[from..to]) |*e| if (e.live) {
            if (s.key_ref) each(ctx, e.key.obj);
            if (s.val_ref) each(ctx, e.val.obj);
        };
    }
};

fn fold(x: u64) u32 {
    const y = x *% 0x9e3779b97f4a7c15;
    return @truncate(y >> 32);
}

// How to hash and compare keys: Ints, whatever is represented as bytes, and any other type.
pub const Int = struct {
    inline fn hash(_: Int, k: Value) u32 {
        return fold(@bitCast(k.int));
    }
    inline fn same(_: Int, a: Value, b: Value) bool {
        return a.int == b.int;
    }
};
pub const Bytes = struct {
    fn hash(_: Bytes, k: Value) u32 {
        return @truncate(std.hash.Wyhash.hash(0, k.blob()));
    }
    inline fn same(_: Bytes, a: Value, b: Value) bool {
        return a.obj == b.obj or (a.blob().len == b.blob().len and std.mem.eql(u8, a.blob(), b.blob()));
    }
};
pub const Other = struct {
    ty: *const types.Ty,

    var scratch: util.Vec(u8) = .{};
    fn hash(by: Other, k: Value) u32 {
        scratch.clear();
        value.writeKey(by.ty, k, &scratch);
        return @truncate(std.hash.Wyhash.hash(0, scratch.slice()));
    }
    fn same(by: Other, a: Value, b: Value) bool {
        return value.equal(by.ty, a, b);
    }
};
