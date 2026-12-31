//! Resolved type descriptions. Every type is interned in a `Store`, so two
//! types are the same exactly when their pointers are equal.
//!
//! A type built from others (an Option, a tuple and the like) is found by its
//! kind and the pointers of its parts, never by a name spelled out from them.
//! A tuple of two of the tuple before it, thirty times over, is thirty types,
//! and its written form is a billion bytes.
const std = @import("std");
const util = @import("util.zig");

pub const Kind = enum { unit, boolean, byte, int, string, bytes, record, object, enumeration, newtype, handle, option, result, list, array, map, set, task, source, tuple, variable };

pub const Case = struct {
    name: []const u8,
    tag: u32,
    fields: []const *const Ty,
    /// Bit i is set when field i is a reference (filled in when the type is interned).
    mask: u64 = 0,
};

pub const Ty = struct {
    kind: Kind,
    /// The name of a primitive or of a pattern variable, or the stable key of a nominal type.
    /// A type built from others has none: `written` spells it out.
    name: []const u8 = "",
    wire: bool = false,
    a: ?*const Ty = null,
    b: ?*const Ty = null,
    /// Tuple items, or the field types of a record or an object.
    items: []const *const Ty = &.{},
    /// The field names of a record or an object.
    names: []const []const u8 = &.{},
    /// Cases of an enum; synthesized for Option and Result, and for a Task's event set.
    cases: []const Case = &.{},
    /// An enum none of whose cases has a field: its values are the cases' ordinals, on the scalar
    /// stack. Known before the type is resolved, since what holds the enum depends on it.
    plain: bool = false,
    /// Function index of a newtype's validator.
    validator: u32 = 0,
    /// Record, object or tuple: bit i is set when item i is a reference (filled in when the type is interned).
    mask: u64 = 0,
    /// Object: bit i is set when field i can be replaced.
    muts: u64 = 0,
    /// A record or enum of a module that is still being resolved: it is not
    /// yet known whether it contains itself, so it passes no check.
    open: bool = false,
    /// A record or enum that contains itself, directly or through other types.
    /// Its values can be nested without bound, so it is no key.
    recursive: bool = false,
    /// A value of this type can hold a handle, a task, a source or a mutable collection.
    /// Filled in when the type is interned, from the types it is built from. For a record or
    /// enum of a module's own, and whatever holds one, the verifier completes it once the
    /// module's types are resolved.
    holds_ref: bool = false,

    pub fn isPrim(self: *const Ty) bool {
        return @backingInt(self.kind) <= @backingInt(Kind.bytes);
    }
    pub fn isSum(self: *const Ty) bool {
        return self.kind == .enumeration or self.kind == .option or self.kind == .result;
    }
    pub fn isAggregate(self: *const Ty) bool {
        return self.kind == .record or self.kind == .object or self.kind == .tuple;
    }
    /// Scalars (Unit, Bool, Byte, Int and plain enums) live on the scalar stack; every
    /// other value is a reference to a heap object and lives on the reference stack.
    pub fn isRef(self: *const Ty) bool {
        return @backingInt(self.kind) > @backingInt(Kind.int) and !self.plain;
    }

    /// The type as a message writes it, such as `Map<String,(Int,app.Item)>`. One too long to
    /// be worth reading is cut short, which also keeps the work in proportion to what is
    /// shown. The text is never freed: a message that names a type ends the load.
    pub fn written(self: *const Ty) []const u8 {
        var out: util.Vec(u8) = .{};
        self.write(&out);
        if (out.len() > shown) {
            out.list.shrinkRetainingCapacity(shown);
            out.pushSlice("...");
        }
        return out.toOwned();
    }
    fn write(self: *const Ty, out: *util.Vec(u8)) void {
        if (out.len() > shown) return;
        if (self.kind == .tuple) {
            out.push('(');
            for (self.items, 0..) |t, i| {
                if (i > 0) out.push(',');
                t.write(out);
            }
            out.push(')');
        } else if (genericName(self.kind)) |generic| {
            out.pushSlice(generic);
            out.push('<');
            self.a.?.write(out);
            if (self.b) |b| {
                out.push(',');
                b.write(out);
            }
            out.push('>');
        } else out.pushSlice(self.name);
    }
};

/// The most bytes of a type that a message spells out.
const shown = 200;

const generics = .{ .{ "Option", Kind.option }, .{ "Result", Kind.result }, .{ "List", Kind.list }, .{ "Array", Kind.array }, .{ "Map", Kind.map }, .{ "Set", Kind.set }, .{ "Task", Kind.task }, .{ "Source", Kind.source } };
fn genericName(kind: Kind) ?[]const u8 {
    inline for (generics) |row| if (kind == row[1]) return row[0];
    return null;
}
fn genericKind(name: []const u8) ?Kind {
    inline for (generics) |row| if (std.mem.eql(u8, name, row[0])) return row[1];
    return null;
}

/// Hashes and compares a type built from others by its kind and its parts. The parts are
/// interned, so their pointers stand for them.
const Parts = struct {
    pub fn hash(_: Parts, ty: *const Ty) u64 {
        var h = std.hash.Wyhash.init(@backingInt(ty.kind));
        h.update(std.mem.asBytes(&ty.a));
        h.update(std.mem.asBytes(&ty.b));
        h.update(std.mem.sliceAsBytes(ty.items));
        return h.final();
    }
    pub fn eql(_: Parts, x: *const Ty, y: *const Ty) bool {
        return x.kind == y.kind and x.a == y.a and x.b == y.b and std.mem.eql(*const Ty, x.items, y.items);
    }
};

/// The most fields a record, tuple or case may have: one mask bit each.
pub const max_fields = 64;

/// Bit i is set when field i is a reference.
pub fn maskOf(fields: []const *const Ty) u64 {
    var mask: u64 = 0;
    for (fields, 0..) |t, i| if (t.isRef()) {
        mask |= @as(u64, 1) << @intCast(i);
    };
    return mask;
}
/// The mask of a list whose elements have type `elem`.
pub fn listMask(elem: *const Ty) u64 {
    return if (elem.isRef()) ~@as(u64, 0) else 0;
}

pub const unit_t: Ty = .{ .kind = .unit, .name = "Unit" };
pub const bool_t: Ty = .{ .kind = .boolean, .name = "Bool" };
pub const byte_t: Ty = .{ .kind = .byte, .name = "Byte" };
pub const int_t: Ty = .{ .kind = .int, .name = "Int" };
pub const string_t: Ty = .{ .kind = .string, .name = "String" };
pub const bytes_t: Ty = .{ .kind = .bytes, .name = "Bytes" };
pub const prims = [6]*const Ty{ &unit_t, &bool_t, &byte_t, &int_t, &string_t, &bytes_t };

/// Bindings of the catalog's pattern variables $T, $K, $V and $E.
pub const Binds = struct {
    slots: [4]?*const Ty = .{ null, null, null, null },

    fn index(name: []const u8) usize {
        return switch (name[1]) {
            'T' => 0,
            'K' => 1,
            'V' => 2,
            else => 3,
        };
    }
    pub fn get(self: *const Binds, letter: u8) *const Ty {
        return self.slots[index(&.{ '$', letter })].?;
    }
};

pub fn hasChildWhere(ty: *const Ty, comptime pred: fn (*const Ty) bool, comptime all: bool) bool {
    if (ty.a) |a| if (pred(a) != all) return !all;
    if (ty.b) |b| if (pred(b) != all) return !all;
    for (ty.items) |t| if (pred(t) != all) return !all;
    if (ty.kind == .enumeration) for (ty.cases) |c| for (c.fields) |t| if (pred(t) != all) return !all;
    return all;
}

/// What a walk does at a type: go no further, enter what it holds, or stop with an answer.
pub const Step = enum { leaf, inside, found };

/// A walk over everything a type holds, to answer one question. It enters a type once: a type
/// can be reached along many paths, and one that contains itself along a cycle, so a walk that
/// followed every path would take time exponential in the size of the type table, or never
/// end. The types still to enter wait on a list, not on the native stack: a module can build
/// each of its types from the one before it, as many as it has bytes.
///
/// A walk may be asked about several types, and then enters none twice. That is right only
/// where finding an answer ends the questions, as it does in the verifier.
pub const Walk = struct {
    seen: std.AutoHashMapUnmanaged(*const Ty, void) = .empty,
    todo: util.Vec(*const Ty) = .{},

    pub fn deinit(w: *Walk) void {
        w.seen.deinit(util.gpa);
        w.todo.deinit();
    }

    /// Does `step` answer `.found` for `ty`, or for a type it holds?
    pub fn finds(w: *Walk, ty: *const Ty, comptime step: fn (*const Ty) Step) bool {
        w.todo.clear();
        w.todo.push(ty);
        while (w.todo.pop()) |t| {
            switch (step(t)) {
                .found => return true,
                .leaf => continue,
                .inside => {},
            }
            const slot = w.seen.getOrPut(util.gpa, t) catch util.oom();
            if (slot.found_existing) continue;
            if (t.a) |a| w.todo.push(a);
            if (t.b) |b| w.todo.push(b);
            w.todo.pushSlice(t.items);
            // An Option or a Result keeps its payloads in `a` and `b` and again in `cases`.
            if (t.kind == .enumeration) for (t.cases) |c| w.todo.pushSlice(c.fields);
        }
        return false;
    }
};

fn asks(ty: *const Ty, comptime step: fn (*const Ty) Step) bool {
    var walk: Walk = .{};
    defer walk.deinit();
    return walk.finds(ty, step);
}

/// True when a value of this type has a wire encoding.
pub fn isWire(ty: *const Ty) bool {
    return !asks(ty, notWire);
}
/// A type that keeps what holds it from having a wire encoding.
pub fn notWire(ty: *const Ty) Step {
    return switch (ty.kind) {
        .unit, .boolean, .byte, .int, .string, .bytes => .leaf,
        .newtype => if (ty.wire) .leaf else .found,
        .option, .result, .list, .tuple => .inside,
        .record, .enumeration => if (ty.wire and !ty.open) .inside else .found,
        else => .found,
    };
}
/// True when a value of this type can be a map or set key.
pub fn isHashable(ty: *const Ty) bool {
    return !asks(ty, notKey);
}
/// A type that keeps what holds it from being a map or set key.
pub fn notKey(ty: *const Ty) Step {
    return switch (ty.kind) {
        .unit, .boolean, .byte, .int, .string, .bytes => .leaf,
        .option, .result, .tuple, .newtype => .inside,
        .record, .enumeration => if (ty.open or ty.recursive) .found else .inside,
        else => .found,
    };
}
/// True when a value of this type can hold a handle, task, source or mutable collection.
/// Each type carries the answer, so that asking it of every local of a module is no walk.
pub fn hasRef(ty: *const Ty) bool {
    return ty.holds_ref;
}
/// Does this type, as far as its parts say so far, hold a reference?
fn holdsRef(ty: *const Ty) bool {
    switch (ty.kind) {
        .object, .array, .map, .set, .task, .source, .handle => return true,
        else => {},
    }
    if (ty.a) |a| if (a.holds_ref) return true;
    if (ty.b) |b| if (b.holds_ref) return true;
    for (ty.items) |t| if (t.holds_ref) return true;
    if (ty.kind == .enumeration) for (ty.cases) |c| for (c.fields) |t| if (t.holds_ref) return true;
    return false;
}
/// Record that `ty` holds a reference: the verifier's, for a type that holds one of the module's own.
pub fn markHoldsRef(ty: *const Ty) void {
    @constCast(ty).holds_ref = true;
}

/// Do two nominal declarations have the same key, flags and layout?
pub fn sameLayout(x: *const Ty, y: *const Ty) bool {
    if (x.kind != y.kind or x.wire != y.wire or !std.mem.eql(u8, x.name, y.name)) return false;
    if (x.a != y.a or x.items.len != y.items.len or x.cases.len != y.cases.len) return false;
    for (x.items, y.items) |p, q| if (p != q) return false;
    if (x.kind == .record) for (x.names, y.names) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    for (x.cases, y.cases) |p, q| {
        if (p.tag != q.tag or !std.mem.eql(u8, p.name, q.name) or !std.mem.eql(*const Ty, p.fields, q.fields)) return false;
    }
    return true;
}

pub const Store = struct {
    /// The primitives, the pattern variables and the nominal types, by name.
    by_name: std.StringHashMapUnmanaged(*const Ty) = .empty,
    /// The types built from others, by kind and parts.
    built: std.HashMapUnmanaged(*const Ty, void, Parts, std.hash_map.default_max_load_percentage) = .empty,
    /// core.Error, once the catalog has defined it.
    error_t: ?*const Ty = null,

    pub fn init() Store {
        var s: Store = .{};
        for (prims) |p| s.by_name.put(util.gpa, p.name, p) catch util.oom();
        return s;
    }

    /// A primitive or a nominal type, by its name.
    pub fn find(self: *const Store, name: []const u8) ?*const Ty {
        return self.by_name.get(name);
    }

    /// A copy of `ty` that lasts, with its masks filled in.
    fn keep(ty: Ty) *const Ty {
        const p = util.create(Ty);
        p.* = ty;
        p.mask = maskOf(ty.items);
        const cases = util.dupe(Case, ty.cases);
        for (cases) |*c| c.mask = maskOf(c.fields);
        p.cases = cases;
        p.holds_ref = holdsRef(p);
        return p;
    }
    fn named(self: *Store, ty: Ty) *const Ty {
        const p = keep(ty);
        self.by_name.put(util.gpa, p.name, p) catch util.oom();
        return p;
    }
    fn fromParts(self: *Store, ty: Ty) *const Ty {
        const p = keep(ty);
        self.built.put(util.gpa, p, {}) catch util.oom();
        return p;
    }

    /// Register a nominal type; null when its key is already taken.
    pub fn nominal(self: *Store, ty: Ty) ?*const Ty {
        if (self.by_name.contains(ty.name)) return null;
        var made = ty;
        made.plain = ty.kind == .enumeration and for (ty.cases) |c| {
            if (c.fields.len > 0) break false;
        } else true;
        return self.named(made);
    }

    /// Register a record or enum by its key before its fields are resolved,
    /// so that they can refer to it. `finish` fills it in; it stays `open`
    /// until the verifier knows which types contain themselves.
    pub fn reserve(self: *Store, kind: Kind, key: []const u8, wire: bool, plain: bool) *Ty {
        const p = util.create(Ty);
        p.* = .{ .kind = kind, .name = key, .wire = wire, .plain = plain, .open = true };
        self.by_name.put(util.gpa, key, p) catch util.oom();
        return p;
    }
    pub fn finish(p: *Ty, names: []const []const u8, items: []const *const Ty, cases: []const Case) void {
        p.names = names;
        p.items = items;
        p.mask = maskOf(items);
        const own = util.dupe(Case, cases);
        for (own) |*c| c.mask = maskOf(c.fields);
        p.cases = own;
        p.holds_ref = holdsRef(p);
    }

    pub fn tuple(self: *Store, items: []const *const Ty) *const Ty {
        return self.tupleOf(items, true).?;
    }
    /// The tuple of these types. With `make` unset it is only looked up: null when no such tuple is known.
    fn tupleOf(self: *Store, items: []const *const Ty, make: bool) ?*const Ty {
        const probe: Ty = .{ .kind = .tuple, .items = items };
        if (self.built.getKey(&probe)) |known| return known;
        if (!make) return null;
        return self.fromParts(.{ .kind = .tuple, .items = util.dupe(*const Ty, items) });
    }

    pub fn generic(self: *Store, kind: Kind, a: *const Ty, b: ?*const Ty) *const Ty {
        return self.genericOf(kind, a, b, true).?;
    }
    /// `kind<a>` or `kind<a,b>`. With `make` unset it is only looked up: null when it is not known.
    fn genericOf(self: *Store, kind: Kind, a: *const Ty, b: ?*const Ty, make: bool) ?*const Ty {
        var ty: Ty = .{ .kind = kind, .a = a, .b = b };
        if (self.built.getKey(&ty)) |known| return known;
        if (!make) return null;
        if (kind == .option) {
            const cases = util.alloc(Case, 2);
            cases[0] = .{ .name = "None", .tag = 0, .fields = &.{} };
            cases[1] = .{ .name = "Some", .tag = 1, .fields = util.dupe(*const Ty, &.{a}) };
            ty.cases = cases;
        } else if (kind == .task) {
            // A task's event set: it publishes its result or its failure, once.
            const cases = util.alloc(Case, 2);
            cases[0] = .{ .name = "Done", .tag = 0, .fields = util.dupe(*const Ty, &.{a}) };
            cases[1] = .{ .name = "Error", .tag = 1, .fields = util.dupe(*const Ty, &.{self.error_t.?}) };
            ty.cases = cases;
        } else if (kind == .result) {
            const cases = util.alloc(Case, 2);
            cases[0] = .{ .name = "Ok", .tag = 0, .fields = util.dupe(*const Ty, &.{a}) };
            cases[1] = .{ .name = "Err", .tag = 1, .fields = util.dupe(*const Ty, &.{b.?}) };
            ty.cases = cases;
        }
        return self.fromParts(ty);
    }

    pub fn option(self: *Store, a: *const Ty) *const Ty {
        return self.generic(.option, a, null);
    }

    /// Parse a signature such as `Option<(Bytes,Bytes)>`, `List<$T>` or `uv.Timer`.
    /// Used for the built-in catalog, so malformed text is a programming error.
    pub fn parse(self: *Store, text: []const u8) *const Ty {
        var reader: Reader = .{ .store = self, .text = text, .make = true };
        return reader.whole() orelse std.debug.panic("bad type {s} in the catalog", .{text});
    }

    /// The type written as `text`, in the same form, when the store already holds it.
    pub fn lookup(self: *Store, text: []const u8) ?*const Ty {
        var reader: Reader = .{ .store = self, .text = text, .make = false };
        return reader.whole();
    }

    /// Reads a written type. Null when the text is not one, names a type that is not known
    /// or, unless `make` is set, spells one out that the store does not hold.
    const Reader = struct {
        store: *Store,
        text: []const u8,
        make: bool,
        pos: usize = 0,

        fn whole(r: *Reader) ?*const Ty {
            const ty = r.read() orelse return null;
            return if (r.pos == r.text.len) ty else null;
        }
        /// Step over `ch` when it is next.
        fn eat(r: *Reader, ch: u8) bool {
            if (r.pos >= r.text.len or r.text[r.pos] != ch) return false;
            r.pos += 1;
            return true;
        }
        fn read(r: *Reader) ?*const Ty {
            if (r.eat('(')) {
                var items: util.Vec(*const Ty) = .{};
                defer items.deinit();
                items.push(r.read() orelse return null);
                while (r.eat(',')) items.push(r.read() orelse return null);
                if (!r.eat(')') or items.len() < 2) return null;
                return r.store.tupleOf(items.slice(), r.make);
            }
            const start = r.pos;
            while (r.pos < r.text.len and std.mem.indexOfScalar(u8, "<>(),", r.text[r.pos]) == null) r.pos += 1;
            const name = r.text[start..r.pos];
            if (name.len == 0) return null;
            if (genericKind(name)) |kind| {
                if (!r.eat('<')) return null;
                const a = r.read() orelse return null;
                var b: ?*const Ty = null;
                if (kind == .result or kind == .map) {
                    if (!r.eat(',')) return null;
                    b = r.read() orelse return null;
                }
                if (!r.eat('>')) return null;
                return r.store.genericOf(kind, a, b, r.make);
            }
            if (r.store.by_name.get(name)) |known| return known;
            if (name[0] == '$' and r.make) return r.store.named(.{ .kind = .variable, .name = util.dupe(u8, name) });
            return null;
        }
    };

    /// Match a pattern (which may contain variables) against a concrete type.
    pub fn unify(pat: *const Ty, ty: *const Ty, binds: *Binds) bool {
        if (pat.kind == .variable) {
            const slot = &binds.slots[Binds.index(pat.name)];
            if (slot.*) |bound| return bound == ty;
            slot.* = ty;
            return true;
        }
        if (pat == ty) return true;
        if (pat.kind != ty.kind) return false;
        switch (pat.kind) {
            .option, .list, .array, .set, .task, .source => return unify(pat.a.?, ty.a.?, binds),
            .result, .map => return unify(pat.a.?, ty.a.?, binds) and unify(pat.b.?, ty.b.?, binds),
            .tuple => {
                if (pat.items.len != ty.items.len) return false;
                for (pat.items, ty.items) |p, t| if (!unify(p, t, binds)) return false;
                return true;
            },
            else => return false,
        }
    }
};
