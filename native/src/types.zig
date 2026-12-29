//! Resolved type descriptions. Every type is interned in a `Store`, so two
//! types are the same exactly when their pointers are equal.
const std = @import("std");
const util = @import("util.zig");

pub const Kind = enum { unit, boolean, byte, int, string, bytes, record, enumeration, newtype, handle, option, result, list, map, set, task, source, tuple, variable };

pub const Case = struct {
    name: []const u8,
    tag: u32,
    fields: []const *const Ty,
    /// Bit i is set when field i is a reference (filled in when the type is interned).
    mask: u64 = 0,
};

pub const Ty = struct {
    kind: Kind,
    /// Canonical signature; nominal types use their stable key.
    sig: []const u8,
    wire: bool = false,
    a: ?*const Ty = null,
    b: ?*const Ty = null,
    /// Tuple items or record field types.
    items: []const *const Ty = &.{},
    /// Record field names.
    names: []const []const u8 = &.{},
    /// Cases of an enum; synthesized for Option and Result, and for a Task's event set.
    cases: []const Case = &.{},
    /// Function index of a newtype's validator.
    validator: u32 = 0,
    /// Record or tuple: bit i is set when item i is a reference (filled in when the type is interned).
    mask: u64 = 0,
    /// A record or enum of a module that is still being resolved: it is not
    /// yet known whether it contains itself, so it passes no check.
    open: bool = false,
    /// A record or enum that contains itself, directly or through other types.
    /// Its values can be nested without bound, so it is no key.
    recursive: bool = false,

    pub fn isPrim(self: *const Ty) bool {
        return @backingInt(self.kind) <= @backingInt(Kind.bytes);
    }
    pub fn isSum(self: *const Ty) bool {
        return self.kind == .enumeration or self.kind == .option or self.kind == .result;
    }
    pub fn isAggregate(self: *const Ty) bool {
        return self.kind == .record or self.kind == .tuple;
    }
    /// Scalars (Unit, Bool, Byte, Int) live on the scalar stack; every other
    /// value is a reference to a heap object and lives on the reference stack.
    pub fn isRef(self: *const Ty) bool {
        return @backingInt(self.kind) > @backingInt(Kind.int);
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

pub const unit_t: Ty = .{ .kind = .unit, .sig = "Unit" };
pub const bool_t: Ty = .{ .kind = .boolean, .sig = "Bool" };
pub const byte_t: Ty = .{ .kind = .byte, .sig = "Byte" };
pub const int_t: Ty = .{ .kind = .int, .sig = "Int" };
pub const string_t: Ty = .{ .kind = .string, .sig = "String" };
pub const bytes_t: Ty = .{ .kind = .bytes, .sig = "Bytes" };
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

/// The types a walk has entered. The three questions below walk everything a type holds, and
/// each enters a type once: a type can be reached along many paths, and one that contains itself
/// along a cycle, so a walk that followed every path would take time exponential in the size of
/// the type table, or never end. A type met again is skipped as if it had passed: if it did not
/// pass the first time, the walk has already stopped.
const Seen = struct {
    set: std.AutoHashMapUnmanaged(*const Ty, void) = .empty,

    /// True the first time `ty` is entered.
    fn enter(s: *Seen, ty: *const Ty) bool {
        const slot = s.set.getOrPut(util.gpa, ty) catch util.oom();
        return !slot.found_existing;
    }
    fn deinit(s: *Seen) void {
        s.set.deinit(util.gpa);
    }
};

/// Does `pred` answer `want` for one of the types `ty` holds directly? An Option or a Result
/// keeps its payloads in `a` and `b` and again in `cases`, which is why only an enum's are walked.
fn anyChild(ty: *const Ty, seen: *Seen, comptime pred: fn (*const Ty, *Seen) bool, comptime want: bool) bool {
    if (ty.a) |a| if (pred(a, seen) == want) return true;
    if (ty.b) |b| if (pred(b, seen) == want) return true;
    for (ty.items) |t| if (pred(t, seen) == want) return true;
    if (ty.kind == .enumeration) for (ty.cases) |c| for (c.fields) |t| if (pred(t, seen) == want) return true;
    return false;
}

/// True when a value of this type has a wire encoding.
pub fn isWire(ty: *const Ty) bool {
    var seen: Seen = .{};
    defer seen.deinit();
    return isWireIn(ty, &seen);
}
fn isWireIn(ty: *const Ty, seen: *Seen) bool {
    switch (ty.kind) {
        .unit, .boolean, .byte, .int, .string, .bytes => return true,
        .newtype => return ty.wire,
        .option, .result, .list, .tuple => {},
        .record, .enumeration => if (!ty.wire or ty.open) return false,
        else => return false,
    }
    return !seen.enter(ty) or !anyChild(ty, seen, isWireIn, false);
}
/// True when a value of this type can be a map or set key.
pub fn isHashable(ty: *const Ty) bool {
    var seen: Seen = .{};
    defer seen.deinit();
    return isHashableIn(ty, &seen);
}
fn isHashableIn(ty: *const Ty, seen: *Seen) bool {
    switch (ty.kind) {
        .unit, .boolean, .byte, .int, .string, .bytes => return true,
        .option, .result, .tuple, .newtype => {},
        .record, .enumeration => if (ty.open or ty.recursive) return false,
        else => return false,
    }
    return !seen.enter(ty) or !anyChild(ty, seen, isHashableIn, false);
}
/// True when a value of this type can hold a handle, task, source or mutable collection.
pub fn hasRef(ty: *const Ty) bool {
    var seen: Seen = .{};
    defer seen.deinit();
    return hasRefIn(ty, &seen);
}
fn hasRefIn(ty: *const Ty, seen: *Seen) bool {
    switch (ty.kind) {
        .unit, .boolean, .byte, .int, .string, .bytes => return false,
        .map, .set, .task, .source, .handle => return true,
        else => {},
    }
    return seen.enter(ty) and anyChild(ty, seen, hasRefIn, true);
}

/// Do two nominal declarations have the same key, flags and layout?
pub fn sameLayout(x: *const Ty, y: *const Ty) bool {
    if (x.kind != y.kind or x.wire != y.wire or !std.mem.eql(u8, x.sig, y.sig)) return false;
    if (x.a != y.a or x.items.len != y.items.len or x.cases.len != y.cases.len) return false;
    for (x.items, y.items) |p, q| if (p != q) return false;
    if (x.kind == .record) for (x.names, y.names) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    for (x.cases, y.cases) |p, q| {
        if (p.tag != q.tag or !std.mem.eql(u8, p.name, q.name) or !std.mem.eql(*const Ty, p.fields, q.fields)) return false;
    }
    return true;
}

pub const Store = struct {
    by_sig: std.StringHashMapUnmanaged(*const Ty) = .empty,
    /// core.Error, once the catalog has defined it.
    error_t: ?*const Ty = null,

    pub fn init() Store {
        var s: Store = .{};
        for (prims) |p| s.by_sig.put(util.gpa, p.sig, p) catch util.oom();
        return s;
    }

    pub fn find(self: *const Store, sig: []const u8) ?*const Ty {
        return self.by_sig.get(sig);
    }

    fn intern(self: *Store, ty: Ty) *const Ty {
        if (self.by_sig.get(ty.sig)) |known| return known;
        const p = util.create(Ty);
        p.* = ty;
        p.mask = maskOf(ty.items);
        const cases = util.dupe(Case, ty.cases);
        for (cases) |*c| c.mask = maskOf(c.fields);
        p.cases = cases;
        self.by_sig.put(util.gpa, p.sig, p) catch util.oom();
        return p;
    }

    /// Register a nominal type; null when its key is already taken.
    pub fn nominal(self: *Store, ty: Ty) ?*const Ty {
        if (self.by_sig.contains(ty.sig)) return null;
        return self.intern(ty);
    }

    /// Register a record or enum by its key before its fields are resolved,
    /// so that they can refer to it. `finish` fills it in; it stays `open`
    /// until the verifier knows which types contain themselves.
    pub fn reserve(self: *Store, kind: Kind, sig: []const u8, wire: bool) *Ty {
        const p = util.create(Ty);
        p.* = .{ .kind = kind, .sig = sig, .wire = wire, .open = true };
        self.by_sig.put(util.gpa, sig, p) catch util.oom();
        return p;
    }
    pub fn finish(p: *Ty, names: []const []const u8, items: []const *const Ty, cases: []const Case) void {
        p.names = names;
        p.items = items;
        p.mask = maskOf(items);
        const own = util.dupe(Case, cases);
        for (own) |*c| c.mask = maskOf(c.fields);
        p.cases = own;
    }

    pub fn tuple(self: *Store, items: []const *const Ty) *const Ty {
        var sig: util.Vec(u8) = .{};
        sig.push('(');
        for (items, 0..) |t, i| {
            if (i > 0) sig.push(',');
            sig.pushSlice(t.sig);
        }
        sig.push(')');
        if (self.by_sig.get(sig.slice())) |known| {
            sig.deinit();
            return known;
        }
        return self.intern(.{ .kind = .tuple, .sig = sig.toOwned(), .items = util.dupe(*const Ty, items) });
    }

    pub fn generic(self: *Store, kind: Kind, a: *const Ty, b: ?*const Ty) *const Ty {
        const name = switch (kind) {
            .option => "Option",
            .result => "Result",
            .list => "List",
            .map => "Map",
            .set => "Set",
            .task => "Task",
            .source => "Source",
            else => unreachable,
        };
        const sig = if (b) |bb| util.fmt("{s}<{s},{s}>", .{ name, a.sig, bb.sig }) else util.fmt("{s}<{s}>", .{ name, a.sig });
        if (self.by_sig.get(sig)) |known| {
            util.gpa.free(sig);
            return known;
        }
        var ty: Ty = .{ .kind = kind, .sig = sig, .a = a, .b = b };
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
        return self.intern(ty);
    }

    pub fn option(self: *Store, a: *const Ty) *const Ty {
        return self.generic(.option, a, null);
    }

    fn kindOfGeneric(name: []const u8) ?Kind {
        const table = .{ .{ "Option", Kind.option }, .{ "Result", Kind.result }, .{ "List", Kind.list }, .{ "Map", Kind.map }, .{ "Set", Kind.set }, .{ "Task", Kind.task }, .{ "Source", Kind.source } };
        inline for (table) |row| if (std.mem.eql(u8, name, row[0])) return row[1];
        return null;
    }

    /// Parse a signature such as `Option<(Bytes,Bytes)>`, `List<$T>` or `uv.Timer`.
    /// Used for the built-in catalog, so malformed text is a programming error.
    pub fn parse(self: *Store, text: []const u8) *const Ty {
        var pos: usize = 0;
        const ty = self.parseAt(text, &pos);
        std.debug.assert(pos == text.len);
        return ty;
    }

    fn parseAt(self: *Store, text: []const u8, pos: *usize) *const Ty {
        if (text[pos.*] == '(') {
            var items: util.Vec(*const Ty) = .{};
            defer items.deinit();
            while (text[pos.*] != ')') {
                pos.* += 1; // '(' or ','
                items.push(self.parseAt(text, pos));
            }
            pos.* += 1;
            return self.tuple(items.slice());
        }
        const start = pos.*;
        while (pos.* < text.len and std.mem.indexOfScalar(u8, "<>(),", text[pos.*]) == null) pos.* += 1;
        const name = text[start..pos.*];
        if (name[0] == '$') return self.intern(.{ .kind = .variable, .sig = name });
        if (kindOfGeneric(name)) |kind| {
            pos.* += 1; // '<'
            const a = self.parseAt(text, pos);
            var b: ?*const Ty = null;
            if (text[pos.*] == ',') {
                pos.* += 1;
                b = self.parseAt(text, pos);
            }
            pos.* += 1; // '>'
            return self.generic(kind, a, b);
        }
        return self.by_sig.get(name) orelse std.debug.panic("unknown type {s} in catalog signature {s}", .{ name, text });
    }

    /// Match a pattern (which may contain variables) against a concrete type.
    pub fn unify(pat: *const Ty, ty: *const Ty, binds: *Binds) bool {
        if (pat.kind == .variable) {
            const slot = &binds.slots[Binds.index(pat.sig)];
            if (slot.*) |bound| return bound == ty;
            slot.* = ty;
            return true;
        }
        if (pat == ty) return true;
        if (pat.kind != ty.kind) return false;
        switch (pat.kind) {
            .option, .list, .set, .task, .source => return unify(pat.a.?, ty.a.?, binds),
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
