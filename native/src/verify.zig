//! Module verifier and linker. Validates every declaration, links imports
//! and events against the catalog, and type-checks each body with a forward
//! worklist. The result is the resolved program the VM executes.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const cat = @import("catalog.zig");
const Ty = types.Ty;
const Store = types.Store;
const invalid = util.invalid;
const Invalid = util.Invalid;
const tag = module.tag;

pub const Function = struct {
    name: []const u8,
    mode: u8,
    params: []const *const Ty,
    locals: []const *const Ty, // every slot, parameters first
    result: *const Ty,
    code: []const module.Instr,
    consts: []const module.Const,
    tables: []const []const u32,
    waits: []const []const module.Arm,
    /// Deepest operand stack, as computed by the verifier.
    max_stack: u32 = 0,
};
pub const Import = struct {
    op: cat.NativeOp,
    key: []const u8,
    kind: u8,
    pure: bool,
    params: []const *const Ty,
    result: *const Ty,
    binds: types.Binds,
};
pub const Program = struct {
    store: *Store,
    catalog: *const cat.Catalog,
    tys: []const *const Ty,
    imports: []const Import,
    events: []const cat.EventDef,
    functions: []Function,
    entry: u32,
};

fn isIdent(s: []const u8, upper_first: bool) bool {
    if (s.len == 0) return false;
    for (s, 0..) |ch, i| {
        const alpha = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
        if (!(alpha or (i > 0 and ch >= '0' and ch <= '9'))) return false;
    }
    if (upper_first) return s[0] >= 'A' and s[0] <= 'Z';
    return !std.mem.eql(u8, s, "_");
}

const TypeResolver = struct {
    mod: *const module.Module,
    store: *Store,
    catalog: *const cat.Catalog,
    tys: []?*const Ty,
    visiting: []bool,

    fn get(r: *TypeResolver, id: u32) Invalid!*const Ty {
        if (id >= r.tys.len) return invalid("type ID {d} is out of range", .{id});
        if (r.tys[id]) |t| return t;
        if (r.visiting[id]) return invalid("type {d} is recursive", .{id});
        r.visiting[id] = true;
        const d = &r.mod.types[id - 6];
        const ty = try r.build(d);
        r.visiting[id] = false;
        for (r.tys[0..]) |other| if (other == ty) return invalid("type {s} is declared more than once", .{ty.sig});
        r.tys[id] = ty;
        return ty;
    }

    fn build(r: *TypeResolver, d: *const module.TypeDef) Invalid!*const Ty {
        switch (d.tag) {
            tag.record => {
                const names = util.alloc([]const u8, d.fields.len);
                const items = util.alloc(*const Ty, d.fields.len);
                for (d.fields, 0..) |f, i| {
                    if (!isIdent(f.name, false)) return invalid("invalid field name \"{s}\" in {s}", .{ f.name, d.key });
                    for (names[0..i]) |prev| if (std.mem.eql(u8, prev, f.name)) return invalid("duplicate field {s} in {s}", .{ f.name, d.key });
                    names[i] = f.name;
                    items[i] = try r.get(f.type);
                }
                return r.nominal(.{ .kind = .record, .sig = d.key, .wire = d.flags == 1, .names = names, .items = items });
            },
            tag.enumeration => {
                if (d.cases.len == 0) return invalid("enum {s} has no cases", .{d.key});
                const cases = util.alloc(types.Case, d.cases.len);
                for (d.cases, 0..) |cd, i| {
                    if (!isIdent(cd.name, true)) return invalid("invalid case name \"{s}\" in {s}", .{ cd.name, d.key });
                    for (cases[0..i]) |prev| {
                        if (std.mem.eql(u8, prev.name, cd.name)) return invalid("duplicate case {s} in {s}", .{ cd.name, d.key });
                        if (prev.tag == cd.wire_tag) return invalid("duplicate wire tag {d} in {s}", .{ cd.wire_tag, d.key });
                    }
                    if (d.flags == 0 and cd.wire_tag != i) return invalid("ordinary enum {s} must use declaration ordinals as tags", .{d.key});
                    const payload = try r.get(cd.payload);
                    var fields: []const *const Ty = &.{};
                    if (cd.field_count == 0) {
                        if (payload != &types.unit_t) return invalid("{s}.{s}: an empty case needs a Unit payload", .{ d.key, cd.name });
                    } else if (cd.field_count == 1) {
                        fields = util.dupe(*const Ty, &.{payload});
                    } else {
                        if (payload.kind != .tuple or payload.items.len != cd.field_count) return invalid("{s}.{s}: payload must be a {d}-tuple", .{ d.key, cd.name, cd.field_count });
                        fields = payload.items;
                    }
                    cases[i] = .{ .name = cd.name, .tag = cd.wire_tag, .fields = fields, .payload = payload };
                }
                return r.nominal(.{ .kind = .enumeration, .sig = d.key, .wire = d.flags == 1, .cases = cases });
            },
            tag.newtype => {
                if (d.base != 4) return invalid("refinement {s} must be based on String", .{d.key});
                const f = if (d.validator < r.mod.functions.len) &r.mod.functions[d.validator] else return invalid("validator of {s} is out of range", .{d.key});
                if (f.mode != 2 or f.params.len != 1 or f.params[0] != 4 or f.result != 1) {
                    return invalid("validator of {s} must be a pure (String) -> Bool function", .{d.key});
                }
                return r.nominal(.{ .kind = .newtype, .sig = d.key, .wire = d.flags == 1, .a = &types.string_t, .validator = d.validator });
            },
            tag.handle => return r.nominal(.{ .kind = .handle, .sig = d.key }),
            tag.tuple => {
                if (d.args.len < 2) return invalid("a tuple needs at least two fields", .{});
                const items = util.alloc(*const Ty, d.args.len);
                for (d.args, 0..) |a, i| items[i] = try r.get(a);
                return r.store.tuple(items);
            },
            else => {
                const a = try r.get(d.args[0]);
                const b: ?*const Ty = if (d.args.len > 1) try r.get(d.args[1]) else null;
                const kind: types.Kind = switch (d.tag) {
                    tag.option => .option,
                    tag.result => .result,
                    tag.list => .list,
                    tag.map => .map,
                    tag.set => .set,
                    tag.task => .task,
                    else => .source,
                };
                if ((kind == .map or kind == .set) and !types.isHashable(a)) return invalid("{s} cannot be a map or set key", .{a.sig});
                if (kind == .source and a.kind != .enumeration) return invalid("Source<{s}>: event set must be an enum", .{a.sig});
                return r.store.generic(kind, a, b);
            },
        }
    }

    /// Reserved keys must match the catalog's descriptor; other keys are registered.
    fn nominal(r: *TypeResolver, ty: Ty) Invalid!*const Ty {
        if (ty.wire and !types.hasChildWhere(&ty, types.isWire, true)) return invalid("@wire type {s} has a component without a wire schema", .{ty.sig});
        if (r.store.find(ty.sig)) |known| {
            if (!types.sameLayout(known, &ty)) return invalid("{s} does not match its reserved descriptor or is declared twice", .{ty.sig});
            return known;
        }
        if (std.mem.startsWith(u8, ty.sig, "core.") or std.mem.startsWith(u8, ty.sig, "uv.")) return invalid("unknown reserved type {s}", .{ty.sig});
        if (ty.kind == .handle) return invalid("opaque host type {s} has no provider", .{ty.sig});
        return r.store.nominal(ty).?;
    }
};

pub fn verify(mod: *const module.Module, store: *Store, catalog: *const cat.Catalog) Invalid!Program {
    const n_types = 6 + mod.types.len;
    var resolver: TypeResolver = .{
        .mod = mod,
        .store = store,
        .catalog = catalog,
        .tys = util.alloc(?*const Ty, n_types),
        .visiting = util.alloc(bool, n_types),
    };
    @memset(resolver.tys, null);
    @memset(resolver.visiting, false);
    for (types.prims, 0..) |p, i| resolver.tys[i] = p;
    const tys = util.alloc(*const Ty, n_types);
    for (tys, 0..) |*t, id| t.* = try resolver.get(@intCast(id));

    // ---- imports
    const imports = util.alloc(Import, mod.imports.len);
    for (mod.imports, 0..) |m, i| {
        if (m.kind == 1 and m.pure == 1) return invalid("UV import {s} cannot be pure", .{m.key});
        const params = try typeList(tys, m.params);
        const result = try typeAt(tys, m.result);
        for (imports[0..i]) |prev| {
            if (prev.kind == m.kind and prev.result == result and std.mem.eql(u8, prev.key, m.key) and std.mem.eql(*const Ty, prev.params, params)) {
                return invalid("duplicate import {s}", .{m.key});
            }
        }
        const found = catalog.resolve(m.kind, m.key, params, result) orelse
            return invalid("no host operation matches {s} {s} with this signature", .{ if (m.kind == 1) "UV" else "NATIVE", m.key });
        if (cat.Catalog.purityOf(found) != m.pure) return invalid("import {s} declares the wrong purity", .{m.key});
        imports[i] = .{ .op = found.def.op, .key = m.key, .kind = m.kind, .pure = m.pure == 1, .params = params, .result = result, .binds = found.binds };
    }

    // ---- events
    const events = util.alloc(cat.EventDef, mod.events.len);
    for (mod.events, 0..) |e, i| {
        const owner = try typeAt(tys, e.owner);
        const payload = try typeAt(tys, e.payload);
        const def = catalog.findEvent(owner, e.key) orelse return invalid("event {s} is not produced by {s}", .{ e.key, owner.sig });
        if (def.payload != payload) return invalid("event {s} on {s} carries {s}, not {s}", .{ e.key, owner.sig, def.payload.sig, payload.sig });
        for (events[0..i]) |prev| if (prev.owner == owner and prev.kind == def.kind) return invalid("duplicate event {s} for {s}", .{ e.key, owner.sig });
        events[i] = def;
    }

    // ---- functions
    const fns = util.alloc(Function, mod.functions.len);
    for (mod.functions, 0..) |f, i| {
        const params = try typeList(tys, f.params);
        const extra = try typeList(tys, f.locals);
        const locals = util.alloc(*const Ty, params.len + extra.len);
        @memcpy(locals[0..params.len], params);
        @memcpy(locals[params.len..], extra);
        fns[i] = .{ .name = f.name, .mode = f.mode, .params = params, .locals = locals, .result = try typeAt(tys, f.result), .code = f.code, .consts = f.consts, .tables = f.tables, .waits = f.waits };
        if (f.mode == 2) {
            if (types.hasRef(fns[i].result)) return invalid("pure function {s} uses a reference type", .{f.name});
            for (locals) |t| if (types.hasRef(t)) return invalid("pure function {s} uses a reference type", .{f.name});
        }
    }
    if (mod.entry >= fns.len) return invalid("entry index is out of range", .{});
    const entry = &fns[mod.entry];
    if (entry.mode != 1 or entry.params.len != 0 or entry.result != &types.unit_t) return invalid("entry must be a task with signature () -> Unit", .{});

    var program: Program = .{ .store = store, .catalog = catalog, .tys = tys, .imports = imports, .events = events, .functions = fns, .entry = mod.entry };
    for (fns) |*f| try verifyBody(&program, f);

    // Pure functions must form an acyclic call graph.
    const state = util.alloc(u8, fns.len);
    defer util.gpa.free(state);
    @memset(state, 0);
    for (fns, 0..) |f, i| if (f.mode == 2) try checkAcyclic(fns, state, i);
    return program;
}

fn checkAcyclic(fns: []const Function, state: []u8, i: usize) Invalid!void {
    if (state[i] == 2) return;
    if (state[i] == 1) return invalid("pure function {s} is recursive", .{fns[i].name});
    state[i] = 1;
    for (fns[i].code) |ins| if (ins.op == .call) try checkAcyclic(fns, state, ins.a);
    state[i] = 2;
}

fn typeAt(tys: []const *const Ty, id: u32) Invalid!*const Ty {
    if (id >= tys.len) return invalid("type ID {d} is out of range", .{id});
    return tys[id];
}
fn typeList(tys: []const *const Ty, ids: []const u32) Invalid![]const *const Ty {
    const out = util.alloc(*const Ty, ids.len);
    for (ids, 0..) |id, i| out[i] = try typeAt(tys, id);
    return out;
}

// --------------------------------------------------------- body verification

const State = struct { stack: []const *const Ty, init: []u64 };

const Body = struct {
    p: *const Program,
    f: *Function,
    states: []?State,
    work: util.Vec(u32) = .{},
    pc: u32 = 0,
    max_stack: usize = 0,
    // working copy for the instruction being checked
    st: util.Vec(*const Ty) = .{},
    init: []u64,

    fn err(b: *Body, comptime f: []const u8, args: anytype) Invalid {
        const detail = util.fmt(f, args);
        return invalid("{s}@{d}: {s}", .{ b.f.name, b.pc, detail });
    }

    fn flow(b: *Body, target: u32, stack: []const *const Ty) Invalid!void {
        if (target >= b.states.len) {
            if (target == b.states.len) return b.err("control reaches the end of the body", .{});
            return b.err("branch target {d} is outside the body", .{target});
        }
        if (b.states[target]) |*s| {
            if (s.stack.len != stack.len or !std.mem.eql(*const Ty, s.stack, stack)) return b.err("operand stacks disagree at join {d}", .{target});
            var changed = false;
            for (s.init, b.init) |*have, new| {
                const merged = have.* & new;
                if (merged != have.*) changed = true;
                have.* = merged;
            }
            if (changed) b.work.push(target);
        } else {
            b.states[target] = .{ .stack = util.dupe(*const Ty, stack), .init = util.dupe(u64, b.init) };
            b.work.push(target);
            b.max_stack = @max(b.max_stack, stack.len);
        }
    }
    fn next(b: *Body) Invalid!void {
        return b.flow(b.pc + 1, b.st.slice());
    }
    /// Flow to `target` with `extra` pushed on top of the current stack.
    fn flowWith(b: *Body, target: u32, extra: *const Ty) Invalid!void {
        b.st.push(extra);
        defer _ = b.st.pop();
        return b.flow(target, b.st.slice());
    }

    fn pop(b: *Body) Invalid!*const Ty {
        return b.st.pop() orelse b.err("stack underflow", .{});
    }
    fn expect(b: *Body, want: *const Ty) Invalid!void {
        const got = try b.pop();
        if (got != want) return b.err("expected {s} on the stack, found {s}", .{ want.sig, got.sig });
    }
    fn popArgs(b: *Body, params: []const *const Ty) Invalid!void {
        var i = params.len;
        while (i > 0) : (i -= 1) try b.expect(params[i - 1]);
    }
    fn ty(b: *Body, id: u32) Invalid!*const Ty {
        if (id >= b.p.tys.len) return b.err("type ID {d} is out of range", .{id});
        return b.p.tys[id];
    }
    /// A type the instruction produces implicitly must be declared by the module.
    fn declared(b: *Body, t: *const Ty) Invalid!*const Ty {
        for (b.p.tys) |known| if (known == t) return t;
        return b.err("type {s} is used implicitly but not declared", .{t.sig});
    }
    fn func(b: *Body, idx: u32) Invalid!*const Function {
        if (idx >= b.p.functions.len) return b.err("function index {d} is out of range", .{idx});
        return &b.p.functions[idx];
    }
    fn import(b: *Body, idx: u32) Invalid!*const Import {
        if (idx >= b.p.imports.len) return b.err("import index {d} is out of range", .{idx});
        const m = &b.p.imports[idx];
        if (b.f.mode == 2 and !m.pure) return b.err("pure function uses impure import {s}", .{m.key});
        return m;
    }
    fn local(b: *Body, slot: u32) Invalid!*const Ty {
        if (slot >= b.f.locals.len) return b.err("local {d} is out of range", .{slot});
        return b.f.locals[slot];
    }
    fn noPure(b: *Body) Invalid!void {
        if (b.f.mode == 2) return b.err("not allowed in a pure function", .{});
    }
    fn taskOnly(b: *Body) Invalid!void {
        if (b.f.mode != 1) return b.err("only a task may suspend, spawn or cancel", .{});
    }
    fn wire(b: *Body, id: u32) Invalid!*const Ty {
        try b.noPure();
        const t = try b.ty(id);
        if (!types.isWire(t)) return b.err("{s} has no wire schema", .{t.sig});
        return t;
    }
    fn push(b: *Body, t: *const Ty) Invalid!void {
        b.st.push(t);
        return b.next();
    }

    fn step(b: *Body) Invalid!void {
        const ins = b.f.code[b.pc];
        const store = b.p.store;
        const T = types;
        switch (ins.op) {
            .unit => try b.push(&T.unit_t),
            .boolean => try b.push(&T.bool_t),
            .byte => try b.push(&T.byte_t),
            .int => try b.push(&T.int_t),
            .string => try b.push(&T.string_t),
            .bytes => try b.push(&T.bytes_t),
            .get => {
                const t = try b.local(ins.a);
                if ((b.init[ins.a / 64] >> @intCast(ins.a % 64)) & 1 == 0) return b.err("local {d} may be uninitialized", .{ins.a});
                try b.push(t);
            },
            .set => {
                try b.expect(try b.local(ins.a));
                b.init[ins.a / 64] |= @as(u64, 1) << @intCast(ins.a % 64);
                try b.next();
            },
            .drop => {
                _ = try b.pop();
                try b.next();
            },
            .dup => {
                const t = try b.pop();
                b.st.push(t);
                try b.push(t);
            },
            .swap => {
                const y = try b.pop();
                const x = try b.pop();
                b.st.push(y);
                try b.push(x);
            },
            .iadd, .isub, .imul, .idiv, .irem => {
                try b.expect(&T.int_t);
                try b.expect(&T.int_t);
                try b.push(&T.int_t);
            },
            .ilt => {
                try b.expect(&T.int_t);
                try b.expect(&T.int_t);
                try b.push(&T.bool_t);
            },
            .eq => {
                const t = try b.ty(ins.a);
                if (!t.isPrim() and t.kind != .newtype) return b.err("EQ is not defined for {s}", .{t.sig});
                try b.expect(t);
                try b.expect(t);
                try b.push(&T.bool_t);
            },
            .not => {
                try b.expect(&T.bool_t);
                try b.push(&T.bool_t);
            },
            .jmp => try b.flow(ins.a, b.st.slice()),
            .jtrue, .jfalse => {
                try b.expect(&T.bool_t);
                try b.flow(ins.a, b.st.slice());
                try b.next();
            },
            .record => {
                const t = try b.ty(ins.a);
                if (!t.isAggregate()) return b.err("{s} is not a record or tuple", .{t.sig});
                try b.popArgs(t.items);
                try b.push(t);
            },
            .field => {
                const t = try b.ty(ins.a);
                if (!t.isAggregate()) return b.err("{s} is not a record or tuple", .{t.sig});
                if (ins.b >= t.items.len) return b.err("field ordinal {d} is out of range", .{ins.b});
                try b.expect(t);
                try b.push(t.items[ins.b]);
            },
            .case => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.sig});
                if (ins.b >= t.cases.len) return b.err("case ordinal {d} is out of range", .{ins.b});
                try b.expect(t.cases[ins.b].payload);
                try b.push(t);
            },
            .@"switch" => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.sig});
                const targets = b.f.tables[ins.b];
                if (targets.len != t.cases.len) return b.err("SWITCH needs exactly one target per case", .{});
                try b.expect(t);
                for (t.cases, targets) |c, target| try b.flowWith(target, c.payload);
            },
            .refine => {
                try b.noPure();
                const t = try b.ty(ins.a);
                if (t.kind != .newtype) return b.err("{s} is not a refinement", .{t.sig});
                try b.expect(&T.string_t);
                try b.push(try b.declared(store.option(t)));
            },
            .base => {
                const t = try b.ty(ins.a);
                if (t.kind != .newtype) return b.err("{s} is not a refinement", .{t.sig});
                try b.expect(t);
                try b.push(&T.string_t);
            },
            .encode, .encode_json => {
                try b.expect(try b.wire(ins.a));
                try b.push(&T.bytes_t);
            },
            .decode, .decode_json => {
                const t = try b.wire(ins.a);
                try b.expect(&T.bytes_t);
                try b.push(try b.declared(store.generic(.result, t, b.p.catalog.decode_error_t)));
            },
            .call => {
                const callee = try b.func(ins.a);
                if (callee.mode == 1 and b.f.mode != 1) return b.err("only a task may call a task", .{});
                if (b.f.mode == 2 and callee.mode != 2) return b.err("a pure function may call only pure functions", .{});
                try b.popArgs(callee.params);
                try b.push(callee.result);
            },
            .spawn => {
                try b.taskOnly();
                const callee = try b.func(ins.a);
                if (callee.mode != 1) return b.err("SPAWN target must be a task", .{});
                try b.popArgs(callee.params);
                try b.push(try b.declared(store.generic(.task, callee.result, null)));
            },
            .ret => {
                if (b.st.len() != 1 or b.st.slice()[0] != b.f.result) return b.err("RET needs exactly [{s}] on the stack", .{b.f.result.sig});
            },
            .fail => {
                try b.noPure();
                try b.expect(&T.string_t);
            },
            .@"defer" => {
                try b.noPure();
                if (ins.a == 0) {
                    const callee = try b.func(ins.b);
                    if (callee.mode == 1) return b.err("a deferred function cannot be a task", .{});
                    if (callee.result != &T.unit_t) return b.err("a deferred target must return Unit", .{});
                    try b.popArgs(callee.params);
                } else if (ins.a == 1) {
                    const m = try b.import(ins.b);
                    if (m.result != &T.unit_t) return b.err("a deferred target must return Unit", .{});
                    try b.popArgs(m.params);
                } else return b.err("invalid DEFER kind", .{});
                try b.next();
            },
            .cancel => {
                try b.taskOnly();
                if ((try b.pop()).kind != .task) return b.err("CANCEL needs a Task", .{});
                try b.push(&T.unit_t);
            },
            .uv, .native => {
                const m = try b.import(ins.a);
                if (m.kind != @intFromBool(ins.op == .uv)) return b.err("import {s} has the wrong kind", .{m.key});
                try b.popArgs(m.params);
                try b.push(m.result);
            },
            .wait_event => {
                try b.taskOnly();
                const count = ins.a;
                const arms = b.f.waits[ins.b];
                if (count == 0 or arms.len == 0) return b.err("WAIT_EVENT needs at least one source and one arm", .{});
                if (b.st.len() < count) return b.err("stack underflow", .{});
                const sources = util.dupe(*const Ty, b.st.slice()[b.st.len() - count ..]);
                defer util.gpa.free(sources);
                b.st.list.shrinkRetainingCapacity(b.st.len() - count);
                const used = util.alloc(bool, count);
                defer util.gpa.free(used);
                @memset(used, false);
                for (arms, 0..) |arm, i| {
                    if (arm.slot >= count) return b.err("slot {d} is out of range", .{arm.slot});
                    if (arm.event >= b.p.events.len) return b.err("event index {d} is out of range", .{arm.event});
                    const e = b.p.events[arm.event];
                    if (e.owner != sources[arm.slot]) return b.err("event {s} belongs to {s}, not {s}", .{ e.key, e.owner.sig, sources[arm.slot].sig });
                    for (arms[0..i]) |prev| if (prev.slot == arm.slot and prev.event == arm.event) return b.err("duplicate (slot, event) arm", .{});
                    used[arm.slot] = true;
                    try b.flowWith(arm.target, e.payload);
                }
                for (used) |u| if (!u) return b.err("every slot needs at least one arm", .{});
            },
            _ => return b.err("unknown instruction", .{}),
        }
    }
};

fn verifyBody(p: *const Program, f: *Function) Invalid!void {
    const words = f.locals.len / 64 + 1;
    var b: Body = .{ .p = p, .f = f, .states = util.alloc(?State, f.code.len), .init = util.alloc(u64, words) };
    @memset(b.states, null);
    @memset(b.init, 0);
    for (0..f.params.len) |i| b.init[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    try b.flow(0, &.{});
    while (b.work.pop()) |pc| {
        b.pc = pc;
        const s = b.states[pc].?;
        b.st.clear();
        b.st.pushSlice(s.stack);
        @memcpy(b.init, s.init);
        try b.step();
    }
    for (b.states, 0..) |s, pc| {
        if (s == null) {
            b.pc = @intCast(pc);
            return b.err("unreachable instruction", .{});
        }
    }
    f.max_stack = @intCast(b.max_stack + 1);
}
