//! Module verifier and linker. Validates every declaration, links imports
//! against the catalog, and type-checks each body with a forward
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

pub const Call = struct { func: u32, s: u32, r: u32 };

pub const Function = struct {
    name: []const u8,
    mode: u8,
    params: []const *const Ty,
    locals: []const *const Ty, // every slot, parameters first
    result: *const Ty,
    code: []const module.Instr,
    consts: []const module.Const,
    tables: []const []const u32,
    selects: []const module.Select,
    waits: []const []const module.Arm,
    cleanups: []const module.Cleanup = &.{},
    masked: []const module.Range = &.{},
    /// Deepest operand stack (scalars plus references), as computed by the verifier.
    max_stack: u32 = 0,
    /// The most scalars and references a coroutine running this function can
    /// hold at once, counting every frame it can call, and its deepest chain
    /// of frames. All three are zero when the call graph below it recurses.
    stack_s: u32 = 0,
    stack_r: u32 = 0,
    depth: u32 = 0,
    /// Deepest scalar and reference operand stacks, each with one to spare.
    max_s: u32 = 0,
    max_r: u32 = 0,
    /// Each direct call: the callee, and the operands beneath its arguments.
    calls: []const Call = &.{},
    /// Where each local lives: its index among the locals of its own kind.
    /// Scalar locals sit at the base of the frame on the scalar stack and
    /// reference locals at its base on the reference stack. After
    /// verification, instructions and wait arms name these slots directly.
    slots: []const u32 = &.{},
    scalar_params: u32 = 0,
    ref_params: u32 = 0,
    scalar_locals: u32 = 0,
    ref_locals: u32 = 0,
    /// Which reference slots may still be read before each instruction: a
    /// bitset of `live_words` words per instruction. The collector marks only
    /// these, so a reference a body is done with stops keeping its value alive.
    live: []const u64 = &.{},
    live_words: u32 = 0,
    /// How many operands are on each stack before each instruction.
    depths: []const Depth = &.{},
    /// How many instructions lead to each one, or 2 for any more than one.
    preds: []const u8 = &.{},
    /// How many instructions this is where a call to it is replaced by its body, or 0 where none is.
    inlined: u32 = 0,

    pub const Depth = struct { s: u32, r: u32 };

    /// The live reference slots before instruction `pc`.
    pub fn liveAt(f: *const Function, pc: u32) []const u64 {
        return f.live[pc * f.live_words ..][0..f.live_words];
    }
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
    /// The types in `tys`, to ask whether the module declares one.
    declared: Declared,
    imports: []const Import,
    functions: []Function,
    entry: u32,
};
const Declared = std.AutoHashMapUnmanaged(*const Ty, void);

/// The type IDs that each definition names, one definition after another.
const Refs = struct {
    starts: []const usize,
    ids: []const u32,

    fn init(defs: []const module.TypeDef) Refs {
        var ids: util.Vec(u32) = .{};
        const starts = util.alloc(usize, defs.len + 1);
        for (defs, 0..) |*d, i| {
            starts[i] = ids.len();
            for (d.fields) |f| ids.push(f.type);
            for (d.cases) |c| ids.pushSlice(c.fields);
            ids.pushSlice(d.args);
        }
        starts[defs.len] = ids.len();
        return .{ .starts = starts, .ids = ids.toOwned() };
    }
    /// The IDs that the definition of type `id` names.
    fn of(self: *const Refs, id: u32) []const u32 {
        return self.ids[self.starts[id - 6]..self.starts[id - 5]];
    }
};

/// What verifying the bodies of one module may cost. One unit is 64 locals' worth of a
/// function's local sets, copied, compared or kept. A body costs a few units for each
/// instruction, so a module is allowed a fixed number for each of its bytes, and some to
/// start with for a function with many locals. Past that the module is refused: the cost
/// of verifying it would otherwise grow with the square of its size.
const Budget = struct {
    left: u64,

    const base = 1 << 25;
    const per_byte = 32;

    fn init(module_size: usize) Budget {
        return .{ .left = base + per_byte * @as(u64, module_size) };
    }
    fn spend(b: *Budget, units: usize) Invalid!void {
        if (units > b.left) return invalid("too many locals for a module of this size: checking its functions takes more than {d} units of work plus {d} for each of its bytes", .{ base, per_byte });
        b.left -= units;
    }
};

/// What the bodies of one module share while they are verified.
const Shared = struct {
    budget: Budget,
    /// The types found to have a wire schema. A type without one ends the verification,
    /// so one walk serves every instruction that asks.
    wire: types.Walk = .{},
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
    /// The types whose parts are being resolved: one that turns up among its own parts contains itself.
    visiting: []bool,
    /// By type ID, the records and enums of the module's own. They are
    /// registered before anything is resolved, so that any type can refer to
    /// them, themselves included, and stay `open` until `settle`.
    own: []?*Ty,
    refs: Refs,
    declared: Declared = .empty,

    fn get(r: *TypeResolver, id: u32) Invalid!*const Ty {
        if (id >= r.tys.len) return invalid("type ID {d} is out of range", .{id});
        if (r.tys[id] == null) try r.resolve(id);
        return r.tys[id].?;
    }

    /// Resolve a type and, first, every type it is built from. They wait on a list, not on
    /// the native stack: a module can build each of its types from the one before it, and
    /// it can have as many types as it has bytes.
    fn resolve(r: *TypeResolver, root: u32) Invalid!void {
        var work: util.Vec(u32) = .{};
        defer work.deinit();
        work.push(root);
        while (work.len() > 0) {
            const id = work.slice()[work.len() - 1];
            if (r.tys[id] != null) {
                _ = work.pop();
            } else if (r.visiting[id]) {
                // Its parts are resolved, so building it resolves nothing more.
                const ty = try r.build(&r.mod.types[id - 6], null);
                r.visiting[id] = false;
                _ = work.pop();
                try r.declare(id, ty);
            } else {
                r.visiting[id] = true;
                for (r.refs.of(id)) |part| {
                    if (part >= r.tys.len) return invalid("type ID {d} is out of range", .{part});
                    if (r.tys[part] != null) continue;
                    if (r.visiting[part]) return invalid("type {d} contains itself, which only a record, object or enum of the module's own may", .{part});
                    work.push(part);
                }
            }
        }
    }

    /// Type `id` is `ty`, which no other ID may be.
    fn declare(r: *TypeResolver, id: usize, ty: *const Ty) Invalid!void {
        const slot = r.declared.getOrPut(util.gpa, ty) catch util.oom();
        if (slot.found_existing) return invalid("type {s} is declared more than once", .{ty.written()});
        r.tys[id] = ty;
    }

    fn register(r: *TypeResolver) void {
        for (types.prims, 0..) |p, id| r.declare(id, p) catch unreachable;
        for (r.mod.types, 6..) |*d, id| {
            if (d.tag != tag.record and d.tag != tag.object and d.tag != tag.enumeration) continue;
            // A key that is reserved or already taken is only compared with the one known.
            if (r.store.find(d.key) != null or isReserved(d.key)) continue;
            const plain = d.tag == tag.enumeration and for (d.cases) |c| {
                if (c.fields.len > 0) break false;
            } else true;
            const p = r.store.reserve(if (d.tag == tag.record) .record else if (d.tag == tag.object) .object else .enumeration, d.key, d.flags == 1, plain);
            r.own[id] = p;
            r.declare(id, p) catch unreachable;
        }
    }

    /// Once every type is resolved: find the records and enums that contain
    /// themselves, then make the checks that depend on knowing them.
    fn settle(r: *TypeResolver, wire: *types.Walk) Invalid!void {
        const n = r.tys.len;
        var walk: Cycles = .{ .r = r, .index = util.alloc(u32, n), .low = util.alloc(u32, n), .on = util.alloc(bool, n) };
        defer util.gpa.free(walk.index);
        defer util.gpa.free(walk.low);
        defer util.gpa.free(walk.on);
        defer walk.stack.deinit();
        defer walk.path.deinit();
        @memset(walk.index, 0);
        @memset(walk.on, false);
        for (6..n) |id| if (walk.index[id] == 0) walk.visit(@intCast(id));
        for (r.own) |slot| if (slot) |p| {
            p.open = false;
        };
        r.spreadRefs();
        // One walk for each question, over all the types: what one type holds, the next need not enter again.
        var keys: types.Walk = .{};
        defer keys.deinit();
        for (r.mod.types, 6..) |*d, id| {
            const ty = r.tys[id].?;
            if (r.own[id]) |p| {
                if (p.wire and wire.finds(p, types.notWire)) return invalid("@wire type {s} has a component without a wire schema", .{p.name});
            }
            if ((d.tag == tag.map or d.tag == tag.set) and keys.finds(ty.a.?, types.notKey)) return invalid("{s} cannot be a map or set key", .{ty.a.?.written()});
        }
    }

    /// A type that holds one which can hold a reference can hold one too. Each type knew
    /// that of its parts when it was made, except where a part was a record or enum of the
    /// module's own that was not yet filled in. So spread it from each type to its holders.
    fn spreadRefs(r: *TypeResolver) void {
        const n = r.tys.len;
        // The holders of each type, one type after another.
        const starts = util.alloc(usize, n + 1);
        defer util.gpa.free(starts);
        @memset(starts, 0);
        for (r.refs.ids) |part| starts[part + 1] += 1;
        for (1..n + 1) |i| starts[i] += starts[i - 1];
        const holders = util.alloc(u32, r.refs.ids.len);
        defer util.gpa.free(holders);
        const fill = util.dupe(usize, starts[0..n]);
        defer util.gpa.free(fill);
        var work: util.Vec(u32) = .{};
        defer work.deinit();
        for (6..n) |id| {
            for (r.refs.of(@intCast(id))) |part| {
                holders[fill[part]] = @intCast(id);
                fill[part] += 1;
            }
            if (r.tys[id].?.holds_ref) work.push(@intCast(id));
        }
        while (work.pop()) |id| for (holders[starts[id]..starts[id + 1]]) |holder| {
            const ty = r.tys[holder].?;
            if (ty.holds_ref) continue;
            types.markHoldsRef(ty);
            work.push(holder);
        };
    }

    /// The strongly connected components of the type table, by Tarjan's
    /// algorithm. A record or enum on a cycle contains itself. The path being
    /// followed is a list, not the native stack: it can be as long as the table.
    const Cycles = struct {
        r: *TypeResolver,
        /// Order of first visit, from 1; 0 is not yet visited.
        index: []u32,
        /// The earliest type on the path that this one can reach.
        low: []u32,
        on: []bool,
        stack: util.Vec(u32) = .{},
        path: util.Vec(Step) = .{},
        next: u32 = 1,

        /// A type on the path: how many of the types it names have been followed, and whether one of them is itself.
        const Step = struct { v: u32, done: usize = 0, loops: bool = false };

        fn visit(c: *Cycles, root: u32) void {
            c.enter(root);
            while (c.path.len() > 0) {
                const step = &c.path.slice()[c.path.len() - 1];
                const v = step.v;
                const names = c.r.refs.of(v);
                if (step.done < names.len) {
                    const w = names[step.done];
                    step.done += 1;
                    if (w < 6) continue;
                    if (w == v) step.loops = true;
                    if (c.index[w] == 0) c.enter(w) else if (c.on[w]) c.low[v] = @min(c.low[v], c.index[w]);
                    continue;
                }
                const loops = step.loops;
                _ = c.path.pop();
                if (c.path.len() > 0) {
                    const from = c.path.slice()[c.path.len() - 1].v;
                    c.low[from] = @min(c.low[from], c.low[v]);
                }
                if (c.low[v] != c.index[v]) continue;
                // v is the first of its component: a cycle if it has other members, or refers to itself.
                const cyclic = loops or c.stack.slice()[c.stack.len() - 1] != v;
                while (c.stack.pop()) |w| {
                    c.on[w] = false;
                    if (cyclic) if (c.r.own[w]) |p| {
                        p.recursive = true;
                    };
                    if (w == v) break;
                }
            }
        }
        fn enter(c: *Cycles, v: u32) void {
            c.index[v] = c.next;
            c.low[v] = c.next;
            c.next += 1;
            c.stack.push(v);
            c.on[v] = true;
            c.path.push(.{ .v = v });
        }
    };

    /// Resolve a definition. `own` is the registered type to fill in, for a
    /// record or enum of the module's own.
    fn build(r: *TypeResolver, d: *const module.TypeDef, own: ?*Ty) Invalid!*const Ty {
        switch (d.tag) {
            tag.record, tag.object => {
                if (d.fields.len > types.max_fields) return invalid("{s} has more than {d} fields", .{ d.key, types.max_fields });
                const names = util.alloc([]const u8, d.fields.len);
                const items = util.alloc(*const Ty, d.fields.len);
                for (d.fields, 0..) |f, i| {
                    if (!isIdent(f.name, false)) return invalid("invalid field name \"{s}\" in {s}", .{ f.name, d.key });
                    for (names[0..i]) |prev| if (std.mem.eql(u8, prev, f.name)) return invalid("duplicate field {s} in {s}", .{ f.name, d.key });
                    names[i] = f.name;
                    items[i] = try r.get(f.type);
                }
                if (own) |p| {
                    for (d.fields, 0..) |f, i| p.muts |= @as(u64, @intFromBool(f.mut)) << @intCast(i);
                    Store.finish(p, names, items, &.{});
                    return p;
                }
                return r.nominal(.{ .kind = if (d.tag == tag.record) .record else .object, .name = d.key, .wire = d.flags == 1, .names = names, .items = items });
            },
            tag.enumeration => {
                if (d.cases.len == 0) return invalid("enum {s} has no cases", .{d.key});
                const cases = util.alloc(types.Case, d.cases.len);
                // An enum may have as many cases as the module has room for.
                var names: std.StringHashMapUnmanaged(void) = .empty;
                defer names.deinit(util.gpa);
                var tags: std.AutoHashMapUnmanaged(u32, void) = .empty;
                defer tags.deinit(util.gpa);
                for (d.cases, 0..) |cd, i| {
                    if (!isIdent(cd.name, true)) return invalid("invalid case name \"{s}\" in {s}", .{ cd.name, d.key });
                    if ((names.getOrPut(util.gpa, cd.name) catch util.oom()).found_existing) return invalid("duplicate case {s} in {s}", .{ cd.name, d.key });
                    if ((tags.getOrPut(util.gpa, cd.wire_tag) catch util.oom()).found_existing) return invalid("duplicate wire tag {d} in {s}", .{ cd.wire_tag, d.key });
                    if (d.flags == 0 and cd.wire_tag != i) return invalid("ordinary enum {s} must use declaration ordinals as tags", .{d.key});
                    if (cd.fields.len > types.max_fields) return invalid("case {s} of {s} has more than {d} fields", .{ cd.name, d.key, types.max_fields });
                    const fields = util.alloc(*const Ty, cd.fields.len);
                    for (cd.fields, fields) |id, *f| f.* = try r.get(id);
                    cases[i] = .{ .name = cd.name, .tag = cd.wire_tag, .fields = fields };
                }
                if (own) |p| {
                    Store.finish(p, &.{}, &.{}, cases);
                    return p;
                }
                return r.nominal(.{ .kind = .enumeration, .name = d.key, .wire = d.flags == 1, .cases = cases });
            },
            tag.newtype => {
                if (d.base != 4) return invalid("refinement {s} must be based on String", .{d.key});
                const f = if (d.validator < r.mod.functions.len) &r.mod.functions[d.validator] else return invalid("validator of {s} is out of range", .{d.key});
                if (f.mode != 2 or f.params.len != 1 or f.params[0] != 4 or f.result != 1) {
                    return invalid("validator of {s} must be a pure (String) -> Bool function", .{d.key});
                }
                return r.nominal(.{ .kind = .newtype, .name = d.key, .wire = d.flags == 1, .a = &types.string_t, .validator = d.validator });
            },
            tag.handle => return r.nominal(.{ .kind = .handle, .name = d.key }),
            tag.tuple => {
                if (d.args.len < 2) return invalid("a tuple needs at least two fields", .{});
                if (d.args.len > types.max_fields) return invalid("a tuple has more than {d} fields", .{types.max_fields});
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
                    tag.array => .array,
                    tag.map => .map,
                    tag.set => .set,
                    tag.task => .task,
                    else => .source,
                };
                if (kind == .source and a.kind != .enumeration) return invalid("Source<{s}>: event set must be an enum", .{a.written()});
                return r.store.generic(kind, a, b);
            },
        }
    }

    /// Reserved keys must match the catalog's descriptor; other keys are registered.
    fn nominal(r: *TypeResolver, ty: Ty) Invalid!*const Ty {
        if (ty.wire and !types.hasChildWhere(&ty, types.isWire, true)) return invalid("@wire type {s} has a component without a wire schema", .{ty.name});
        if (r.store.find(ty.name)) |known| {
            if (!types.sameLayout(known, &ty)) return invalid("{s} does not match its reserved descriptor or is declared twice", .{ty.name});
            return known;
        }
        if (isReserved(ty.name)) return invalid("unknown reserved type {s}", .{ty.name});
        if (ty.kind == .handle) return invalid("opaque host type {s} has no provider", .{ty.name});
        return r.store.nominal(ty).?;
    }
};

fn isReserved(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "core.") or std.mem.startsWith(u8, key, "uv.");
}

pub fn verify(mod: *const module.Module, store: *Store, catalog: *const cat.Catalog) Invalid!Program {
    const n_types = 6 + mod.types.len;
    var resolver: TypeResolver = .{
        .mod = mod,
        .store = store,
        .catalog = catalog,
        .tys = util.alloc(?*const Ty, n_types),
        .visiting = util.alloc(bool, n_types),
        .own = util.alloc(?*Ty, n_types),
        .refs = .init(mod.types),
    };
    @memset(resolver.tys, null);
    @memset(resolver.visiting, false);
    @memset(resolver.own, null);
    resolver.register();
    for (resolver.own, 0..) |slot, id| if (slot) |p| {
        _ = try resolver.build(&mod.types[id - 6], p);
    };
    const tys = util.alloc(*const Ty, n_types);
    for (tys, 0..) |*t, id| t.* = try resolver.get(@intCast(id));
    var shared: Shared = .{ .budget = .init(mod.size) };
    defer shared.wire.deinit();
    try resolver.settle(&shared.wire);

    // ---- imports
    const imports = util.alloc(Import, mod.imports.len);
    var instantiations: std.HashMapUnmanaged(Instantiation, void, Instantiation.Same, std.hash_map.default_max_load_percentage) = .empty;
    defer instantiations.deinit(util.gpa);
    for (mod.imports, 0..) |m, i| {
        if (m.kind == 1 and m.pure == 1) return invalid("UV import {s} cannot be pure", .{m.key});
        const params = try typeList(tys, m.params);
        const result = try typeAt(tys, m.result);
        const slot = instantiations.getOrPut(util.gpa, .{ .kind = m.kind, .key = m.key, .params = params, .result = result }) catch util.oom();
        if (slot.found_existing) return invalid("duplicate import {s}", .{m.key});
        const found = catalog.resolve(m.kind, m.key, params, result) orelse
            return invalid("no host operation matches {s} {s} with this signature", .{ if (m.kind == 1) "UV" else "NATIVE", m.key });
        if (cat.Catalog.purityOf(found) != m.pure) return invalid("import {s} declares the wrong purity", .{m.key});
        imports[i] = .{ .op = found.def.op, .key = m.key, .kind = m.kind, .pure = m.pure == 1, .params = params, .result = result, .binds = found.binds };
    }

    // ---- functions
    const fns = util.alloc(Function, mod.functions.len);
    for (mod.functions, 0..) |f, i| {
        const params = try typeList(tys, f.params);
        const extra = try typeList(tys, f.locals);
        const locals = util.alloc(*const Ty, params.len + extra.len);
        @memcpy(locals[0..params.len], params);
        @memcpy(locals[params.len..], extra);
        fns[i] = .{ .name = f.name, .mode = f.mode, .params = params, .locals = locals, .result = try typeAt(tys, f.result), .code = f.code, .consts = f.consts, .tables = f.tables, .selects = f.selects, .waits = f.waits, .cleanups = f.cleanups, .masked = f.masked };
        const slots = util.alloc(u32, locals.len);
        for (locals, slots, 0..) |t, *slot, n| {
            const count = if (t.isRef()) &fns[i].ref_locals else &fns[i].scalar_locals;
            slot.* = count.*;
            count.* += 1;
            if (n + 1 == params.len) {
                fns[i].scalar_params = fns[i].scalar_locals;
                fns[i].ref_params = fns[i].ref_locals;
            }
        }
        fns[i].slots = slots;
        if (f.mode == 2) {
            if (types.hasRef(fns[i].result)) return invalid("pure function {s} uses a reference type", .{f.name});
            for (locals) |t| if (types.hasRef(t)) return invalid("pure function {s} uses a reference type", .{f.name});
        }
    }
    if (mod.entry >= fns.len) return invalid("entry index is out of range", .{});
    const entry = &fns[mod.entry];
    if (entry.mode != 1 or entry.params.len != 0 or entry.result != &types.unit_t) return invalid("entry must be a task with signature () -> Unit", .{});

    var program: Program = .{ .store = store, .catalog = catalog, .tys = tys, .declared = resolver.declared, .imports = imports, .functions = fns, .entry = mod.entry };
    for (fns) |*f| try verifyBody(&program, &shared, f);
    for (fns) |*f| resolveSlots(f);
    {
        const seen = util.alloc(u8, fns.len);
        defer util.gpa.free(seen);
        @memset(seen, 0);
        for (0..fns.len) |i| stackNeeds(fns, seen, i);
    }

    // Pure functions must form an acyclic call graph.
    const state = util.alloc(u8, fns.len);
    defer util.gpa.free(state);
    @memset(state, 0);
    for (fns, 0..) |f, i| if (f.mode == 2) try checkAcyclic(fns, state, i);
    return program;
}

/// A function on the chain of calls being followed, and how many of its calls have been.
/// The chain is a list, not the native stack: every function of a module can call the next.
const Caller = struct { func: usize, done: usize = 0, s: u32 = 0, r: u32 = 0, d: u32 = 0, known: bool = true };

/// `state` is 0 for a function not yet visited, 1 while its callees are, and 2 once done.
fn checkAcyclic(fns: []const Function, state: []u8, root: usize) Invalid!void {
    if (state[root] != 0) return;
    var chain: util.Vec(Caller) = .{};
    defer chain.deinit();
    state[root] = 1;
    chain.push(.{ .func = root });
    while (chain.len() > 0) {
        const top = &chain.slice()[chain.len() - 1];
        const calls = fns[top.func].calls;
        if (top.done == calls.len) {
            state[top.func] = 2;
            _ = chain.pop();
            continue;
        }
        const callee = calls[top.done].func;
        top.done += 1;
        switch (state[callee]) {
            0 => {
                state[callee] = 1;
                chain.push(.{ .func = callee });
            },
            1 => return invalid("pure function {s} is recursive", .{fns[callee].name}),
            else => {},
        }
    }
}

/// What makes two imports the same one: an operation and its concrete types.
const Instantiation = struct {
    kind: u8,
    key: []const u8,
    params: []const *const Ty,
    result: *const Ty,

    const Same = struct {
        pub fn hash(_: Same, x: Instantiation) u64 {
            var h = std.hash.Wyhash.init(x.kind);
            h.update(x.key);
            h.update(std.mem.sliceAsBytes(x.params));
            h.update(std.mem.asBytes(&x.result));
            return h.final();
        }
        pub fn eql(_: Same, x: Instantiation, y: Instantiation) bool {
            return x.kind == y.kind and x.result == y.result and std.mem.eql(u8, x.key, y.key) and std.mem.eql(*const Ty, x.params, y.params);
        }
    };
};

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

/// Rewrite local operands from declaration indices to stack slots.
fn resolveSlots(f: *Function) void {
    const code = util.dupe(module.Instr, f.code);
    for (code) |*ins| switch (ins.op) {
        .get, .set, .getr, .setr, .tee, .teer, .inc => ins.a = f.slots[ins.a],
        else => {},
    };
    f.code = code;
    const waits = util.alloc([]const module.Arm, f.waits.len);
    for (f.waits, waits) |arms, *out| {
        const copy = util.dupe(module.Arm, arms);
        for (copy) |*arm| arm.local = f.slots[arm.local];
        out.* = copy;
    }
    f.waits = waits;
}

/// The verifier's view at one instruction: the types on the scalar stack, the
/// types on the reference stack, and which locals are definitely initialized.
/// `cleanup` marks code reached by unwinding: a landing pad, which runs the
/// deferred calls still pending and ends in RESUME.
const State = struct { s: Stack, r: Stack, init: []u64, cleanup: bool };

/// One operand as the verifier sees it: its type, and the operands beneath it.
const Operand = struct { ty: *const Ty, below: ?*const Operand, depth: u32 };

/// An operand stack, named by the operand on top. Pushing makes no copy of what is beneath,
/// and two stacks that hold the same types are the same operand, so a body costs the same
/// to verify however deep its stacks go: a list literal pushes every item before it makes
/// the list.
const Stack = struct {
    top: ?*const Operand = null,

    fn len(s: Stack) usize {
        return if (s.top) |t| t.depth else 0;
    }
    fn pop(s: *Stack) ?*const Ty {
        const t = s.top orelse return null;
        s.top = t.below;
        return t.ty;
    }
};

/// The operands of one body, found by type and what is beneath.
const Operands = struct {
    known: std.HashMapUnmanaged(*const Operand, void, Same, std.hash_map.default_max_load_percentage) = .empty,

    const Same = struct {
        pub fn hash(_: Same, x: *const Operand) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&x.ty));
            h.update(std.mem.asBytes(&x.below));
            return h.final();
        }
        pub fn eql(_: Same, x: *const Operand, y: *const Operand) bool {
            return x.ty == y.ty and x.below == y.below;
        }
    };

    fn deinit(o: *Operands) void {
        var all = o.known.keyIterator();
        while (all.next()) |operand| util.gpa.destroy(operand.*);
        o.known.deinit(util.gpa);
    }
    fn push(o: *Operands, s: *Stack, ty: *const Ty) void {
        const probe: Operand = .{ .ty = ty, .below = s.top, .depth = @intCast(s.len() + 1) };
        if (o.known.getKey(&probe)) |known| {
            s.top = known;
            return;
        }
        const made = util.create(Operand);
        made.* = probe;
        o.known.put(util.gpa, made, {}) catch util.oom();
        s.top = made;
    }
};

const Body = struct {
    p: *const Program,
    shared: *Shared,
    f: *Function,
    states: []?State,
    work: util.Vec(u32) = .{},
    pc: u32 = 0,
    max_stack: usize = 0,
    max_s: usize = 0,
    max_r: usize = 0,
    operands: Operands = .{},
    // working copy for the instruction being checked
    ss: Stack = .{},
    rs: Stack = .{},
    init: []u64,
    cleanup: bool = false,
    /// Each instruction's successors on normal paths, recorded as they are
    /// checked; a trap's edge to its handler is found from the cleanup ranges.
    succ: []util.Vec(u32),
    recording: bool = false,

    fn err(b: *Body, comptime f: []const u8, args: anytype) Invalid {
        const detail = util.fmt(f, args);
        return invalid("{s}@{d}: {s}", .{ b.f.name, b.pc, detail });
    }

    fn flow(b: *Body, target: u32) Invalid!void {
        const s = b.ss;
        const r = b.rs;
        try b.shared.budget.spend(b.init.len);
        if (target >= b.states.len) {
            if (target == b.states.len) return b.err("control reaches the end of the body", .{});
            return b.err("branch target {d} is outside the body", .{target});
        }
        // A target may be recorded twice, where a table names it twice.
        if (b.recording) b.succ[b.pc].push(target);
        if (b.states[target]) |*known| {
            if (known.s.top != s.top or known.r.top != r.top) return b.err("operand stacks disagree at join {d}", .{target});
            if (known.cleanup != b.cleanup) return b.err("cleanup and ordinary code join at {d}", .{target});
            var changed = false;
            for (known.init, b.init) |*have, new| {
                const merged = have.* & new;
                if (merged != have.*) changed = true;
                have.* = merged;
            }
            if (changed) b.work.push(target);
        } else {
            b.states[target] = .{ .s = s, .r = r, .init = util.dupe(u64, b.init), .cleanup = b.cleanup };
            b.work.push(target);
            b.max_stack = @max(b.max_stack, s.len() + r.len());
            b.max_s = @max(b.max_s, s.len());
            b.max_r = @max(b.max_r, r.len());
        }
    }
    fn next(b: *Body) Invalid!void {
        return b.flow(b.pc + 1);
    }
    /// Flow to `target` with `extra` pushed, each value on the stack of its kind.
    fn flowWith(b: *Body, target: u32, extra: []const *const Ty) Invalid!void {
        const s = b.ss;
        const r = b.rs;
        for (extra) |t| b.put(t);
        defer b.ss = s;
        defer b.rs = r;
        return b.flow(target);
    }

    fn popScalar(b: *Body) Invalid!*const Ty {
        return b.ss.pop() orelse b.err("scalar stack underflow", .{});
    }
    fn popRef(b: *Body) Invalid!*const Ty {
        return b.rs.pop() orelse b.err("reference stack underflow", .{});
    }
    fn expect(b: *Body, want: *const Ty) Invalid!void {
        const got = if (want.isRef()) try b.popRef() else try b.popScalar();
        if (got != want) return b.err("expected {s} on the stack, found {s}", .{ want.written(), got.written() });
    }
    /// Pop two scalars of one type that can be compared.
    fn sameScalars(b: *Body, comptime op: []const u8) Invalid!void {
        const t = try b.popScalar();
        if (t.kind == .unit) return b.err(op ++ " is not defined for Unit", .{});
        try b.expect(t);
    }
    /// Push without flowing on.
    fn put(b: *Body, t: *const Ty) void {
        b.operands.push(if (t.isRef()) &b.rs else &b.ss, t);
    }
    fn initialized(b: *Body, slot: u32) Invalid!void {
        if ((b.init[slot / 64] >> @intCast(slot % 64)) & 1 == 0) return b.err("local {d} may be uninitialized", .{slot});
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
        if (b.p.declared.contains(t)) return t;
        return b.err("type {s} is used implicitly but not declared", .{t.written()});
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
    /// A task parks with nothing but its locals: both operand stacks of the
    /// suspending frame, and of every frame beneath it, are empty.
    fn suspends(b: *Body) Invalid!void {
        if (b.ss.len() + b.rs.len() != 0) return b.err("the operand stacks must be empty where a task can suspend", .{});
        if (b.cleanup) return b.err("cleanup code cannot suspend", .{});
        if (inRange(b.f.masked, b.pc)) return b.err("a masked range cannot suspend", .{});
    }
    /// Code that unwinding reaches runs deferred calls and nothing else that
    /// changes the task: no return, spawn or cancellation.
    fn ordinary(b: *Body, what: []const u8) Invalid!void {
        if (b.cleanup) return b.err("{s} is not allowed in cleanup code", .{what});
    }
    /// A trap or cancellation here continues at the handler, with both
    /// operand stacks empty and the locals as they are.
    fn flowHandler(b: *Body) Invalid!void {
        const c = handlerAt(b.f.cleanups, b.pc) orelse return;
        const s = b.ss;
        const r = b.rs;
        const was = b.cleanup;
        b.ss = .{};
        b.rs = .{};
        b.cleanup = true;
        b.recording = false;
        defer {
            b.recording = true;
            b.cleanup = was;
            b.ss = s;
            b.rs = r;
        }
        try b.flow(c);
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
        if (b.shared.wire.finds(t, types.notWire)) return b.err("{s} has no wire schema", .{t.written()});
        return t;
    }
    fn push(b: *Body, t: *const Ty) Invalid!void {
        b.put(t);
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
            .get, .getr => {
                const t = try b.local(ins.a);
                if (t.isRef() != (ins.op == .getr)) return b.err("local {d} has type {s}: scalars use GET and references use GETR", .{ ins.a, t.written() });
                try b.initialized(ins.a);
                try b.push(t);
            },
            .set, .setr => {
                const t = try b.local(ins.a);
                if (t.isRef() != (ins.op == .setr)) return b.err("local {d} has type {s}: scalars use SET and references use SETR", .{ ins.a, t.written() });
                try b.expect(t);
                b.init[ins.a / 64] |= @as(u64, 1) << @intCast(ins.a % 64);
                try b.next();
            },
            .tee, .teer => {
                // SET then GET of the same local: store the top value and leave it there.
                const t = try b.local(ins.a);
                if (t.isRef() != (ins.op == .teer)) return b.err("local {d} has type {s}: scalars use TEE and references use TEER", .{ ins.a, t.written() });
                try b.expect(t);
                b.init[ins.a / 64] |= @as(u64, 1) << @intCast(ins.a % 64);
                try b.push(t);
            },
            .iaddi => {
                try b.expect(&T.int_t);
                try b.push(&T.int_t);
            },
            .inc => {
                if (try b.local(ins.a) != &T.int_t) return b.err("INC needs an Int local", .{});
                try b.initialized(ins.a);
                try b.next();
            },
            .jeq, .jne => {
                try b.sameScalars("JEQ");
                try b.flow(ins.a);
                try b.next();
            },
            .jilt, .jigt, .jile, .jige => {
                try b.expect(&T.int_t);
                try b.expect(&T.int_t);
                try b.flow(ins.a);
                try b.next();
            },
            .ret_unit => {
                try b.ordinary("RET_UNIT");
                if (b.f.result != &T.unit_t) return b.err("RET_UNIT needs a function that returns Unit", .{});
                if (b.ss.len() + b.rs.len() != 0) return b.err("RET_UNIT needs empty stacks", .{});
            },
            .drop => {
                _ = try b.popScalar();
                try b.next();
            },
            .dropr => {
                _ = try b.popRef();
                try b.next();
            },
            .dup => {
                const t = try b.popScalar();
                b.put(t);
                try b.push(t);
            },
            .dupr => {
                const t = try b.popRef();
                b.put(t);
                try b.push(t);
            },
            .swap => {
                const y = try b.popScalar();
                const x = try b.popScalar();
                b.put(y);
                try b.push(x);
            },
            .swapr => {
                const y = try b.popRef();
                const x = try b.popRef();
                b.put(y);
                try b.push(x);
            },
            .iadd, .isub, .imul, .idiv, .irem => {
                try b.expect(&T.int_t);
                try b.expect(&T.int_t);
                try b.push(&T.int_t);
            },
            .ilt, .igt, .ile, .ige => {
                try b.expect(&T.int_t);
                try b.expect(&T.int_t);
                try b.push(&T.bool_t);
            },
            .blt, .bgt, .ble, .bge => {
                try b.expect(&T.byte_t);
                try b.expect(&T.byte_t);
                try b.push(&T.bool_t);
            },
            .eq => {
                try b.sameScalars("EQ");
                try b.push(&T.bool_t);
            },
            .eq_bytes => {
                // Two values of one type that is represented as bytes: String, Bytes or a refinement.
                const t = try b.popRef();
                if (t.kind != .string and t.kind != .bytes and t.kind != .newtype) return b.err("EQ_BYTES is not defined for {s}", .{t.written()});
                try b.expect(t);
                try b.push(&T.bool_t);
            },
            .not => {
                try b.expect(&T.bool_t);
                try b.push(&T.bool_t);
            },
            .jmp => try b.flow(ins.a),
            .jtrue, .jfalse => {
                try b.expect(&T.bool_t);
                try b.flow(ins.a);
                try b.next();
            },
            .record => {
                const t = try b.ty(ins.a);
                if (!t.isAggregate()) return b.err("{s} is not a record, an object or a tuple", .{t.written()});
                if (t.kind == .object and b.f.mode == 2) return b.err("a pure function cannot make an object", .{});
                try b.popArgs(t.items);
                try b.push(t);
            },
            .field, .fieldr => {
                const t = try b.ty(ins.a);
                if (!t.isAggregate()) return b.err("{s} is not a record, an object or a tuple", .{t.written()});
                if (ins.b >= t.items.len) return b.err("field ordinal {d} is out of range", .{ins.b});
                const item = t.items[ins.b];
                if (item.isRef() != (ins.op == .fieldr)) return b.err("field {d} has type {s}: scalars use FIELD and references use FIELDR", .{ ins.b, item.written() });
                try b.expect(t);
                try b.push(item);
            },
            .put, .putr => {
                const t = try b.ty(ins.a);
                if (t.kind != .object) return b.err("{s} is not an object", .{t.written()});
                if (ins.b >= t.items.len) return b.err("field ordinal {d} is out of range", .{ins.b});
                if (t.muts >> @intCast(ins.b) & 1 == 0) return b.err("field {s} of {s} cannot change", .{ t.names[ins.b], t.written() });
                const item = t.items[ins.b];
                if (item.isRef() != (ins.op == .putr)) return b.err("field {d} has type {s}: scalars use PUT and references use PUTR", .{ ins.b, item.written() });
                try b.expect(item);
                try b.expect(t);
                try b.next();
            },
            .select => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.written()});
                const select = b.f.selects[ins.b];
                if (select.arms.len == 0 or select.arms.len >= t.cases.len) return b.err("SELECT lists some of the cases, but not all", .{});
                try b.expect(t);
                for (select.arms, 0..) |arm, i| {
                    if (arm.case >= t.cases.len) return b.err("case ordinal {d} is out of range", .{arm.case});
                    if (i > 0 and arm.case <= select.arms[i - 1].case) return b.err("SELECT lists cases in order", .{});
                    try b.flowWith(arm.target, t.cases[arm.case].fields);
                }
                try b.flow(select.other);
            },
            .case => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.written()});
                if (ins.b >= t.cases.len) return b.err("case ordinal {d} is out of range", .{ins.b});
                try b.popArgs(t.cases[ins.b].fields);
                try b.push(t);
            },
            .is => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.written()});
                if (ins.b >= t.cases.len) return b.err("case ordinal {d} is out of range", .{ins.b});
                try b.expect(t);
                try b.push(&T.bool_t);
            },
            .@"switch" => {
                const t = try b.ty(ins.a);
                if (!t.isSum()) return b.err("{s} is not a sum type", .{t.written()});
                const targets = b.f.tables[ins.b];
                if (targets.len != t.cases.len) return b.err("SWITCH needs exactly one target per case", .{});
                try b.expect(t);
                for (t.cases, targets) |c, target| try b.flowWith(target, c.fields);
            },
            .list_len => {
                if ((try b.popRef()).kind != .list) return b.err("LIST_LEN needs a List", .{});
                try b.push(&T.int_t);
            },
            .list_at, .list_atr => {
                try b.expect(&T.int_t);
                const t = try b.popRef();
                if (t.kind != .list) return b.err("LIST_AT needs a List", .{});
                const item = t.a.?;
                if (item.isRef() != (ins.op == .list_atr)) return b.err("{s}: scalar elements use LIST_AT and references use LIST_ATR", .{t.written()});
                try b.push(item);
            },
            .refine => {
                try b.noPure();
                const t = try b.ty(ins.a);
                if (t.kind != .newtype) return b.err("{s} is not a refinement", .{t.written()});
                try b.expect(&T.string_t);
                try b.push(try b.declared(store.option(t)));
            },
            .base => {
                const t = try b.ty(ins.a);
                if (t.kind != .newtype) return b.err("{s} is not a refinement", .{t.written()});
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
                if (callee.mode == 1) try b.suspends();
                try b.push(callee.result);
            },
            .spawn => {
                try b.taskOnly();
                try b.ordinary("SPAWN");
                const callee = try b.func(ins.a);
                if (callee.mode != 1) return b.err("SPAWN target must be a task", .{});
                try b.popArgs(callee.params);
                try b.push(try b.declared(store.generic(.task, callee.result, null)));
            },
            .ret, .retr => {
                try b.ordinary("RET");
                const result = b.f.result;
                if (result.isRef() != (ins.op == .retr)) return b.err("the result type is {s}: scalars use RET and references use RETR", .{result.written()});
                const own = if (result.isRef()) b.rs else b.ss;
                if (b.ss.len() + b.rs.len() != 1 or own.len() != 1 or own.top.?.ty != result) return b.err("RET needs exactly [{s}] on the stack", .{result.written()});
            },
            .fail => {
                try b.noPure();
                try b.expect(&T.string_t);
            },
            .@"resume" => {
                try b.noPure();
                if (!b.cleanup) return b.err("RESUME is only reachable by unwinding", .{});
                if (b.ss.len() + b.rs.len() != 0) return b.err("RESUME needs empty operand stacks", .{});
            },
            .cancel => {
                try b.taskOnly();
                try b.ordinary("CANCEL");
                if ((try b.popRef()).kind != .task) return b.err("CANCEL needs a Task", .{});
                try b.push(&T.unit_t);
            },
            .uv, .native => {
                const m = try b.import(ins.a);
                if (m.kind != @intFromBool(ins.op == .uv)) return b.err("import {s} has the wrong kind", .{m.key});
                try b.popArgs(m.params);
                try b.push(m.result);
            },
            .await => {
                try b.taskOnly();
                const m = try b.import(ins.a);
                if (m.kind != 1 or m.result.kind != .source) return b.err("AWAIT needs a UV operation that returns a Source, not {s}", .{m.key});
                const kinds = b.p.catalog.eventCases(m.result).?;
                const targets = b.f.tables[ins.b];
                if (targets.len != kinds.len) return b.err("AWAIT needs exactly one target per event kind", .{});
                try b.popArgs(m.params);
                try b.suspends();
                for (kinds, targets) |kind, target| try b.flowWith(target, kind.fields);
            },
            .wait_event => {
                try b.taskOnly();
                try b.suspends();
                const arms = b.f.waits[ins.a];
                if (arms.len == 0) return b.err("WAIT_EVENT needs at least one arm", .{});
                var seen: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
                defer seen.deinit(util.gpa);
                for (arms) |arm| {
                    const owner = try b.local(arm.local);
                    try b.initialized(arm.local);
                    const kinds = b.p.catalog.eventCases(owner) orelse return b.err("local {d} has type {s}, which is not an event source", .{ arm.local, owner.written() });
                    if (arm.kind >= kinds.len) return b.err("{s} has no event kind {d}", .{ owner.written(), arm.kind });
                    if ((seen.getOrPut(util.gpa, .{ arm.local, arm.kind }) catch util.oom()).found_existing) return b.err("duplicate (local, kind) arm", .{});
                    // The arm's target starts with the kind's fields on the stack.
                    try b.flowWith(arm.target, kinds[arm.kind].fields);
                }
            },
            _ => return b.err("unknown instruction", .{}),
        }
    }
};

pub fn inRange(ranges: []const module.Range, pc: u32) bool {
    // The ranges are in order and apart: the first that ends past `pc` is the only one that can hold it.
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ranges[mid].end <= pc) lo = mid + 1 else hi = mid;
    }
    return lo < ranges.len and ranges[lo].start <= pc;
}
/// The handler for a trap at `pc`, if a cleanup range covers it.
pub fn handlerAt(cleanups: []const module.Cleanup, pc: u32) ?u32 {
    return cleanups[cleanupAt(cleanups, pc) orelse return null].handler;
}
/// Which cleanup range covers `pc`.
pub fn cleanupAt(cleanups: []const module.Cleanup, pc: u32) ?usize {
    var lo: usize = 0;
    var hi = cleanups.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cleanups[mid].range.end <= pc) lo = mid + 1 else hi = mid;
    }
    return if (lo < cleanups.len and cleanups[lo].range.start <= pc) lo else null;
}

fn verifyBody(p: *const Program, shared: *Shared, f: *Function) Invalid!void {
    const words = f.locals.len / 64 + 1;
    var b: Body = .{ .p = p, .shared = shared, .f = f, .states = util.alloc(?State, f.code.len), .init = util.alloc(u64, words), .succ = util.alloc(util.Vec(u32), f.code.len) };
    for (b.succ) |*v| v.* = .{};
    defer {
        for (b.succ) |*v| v.deinit();
        util.gpa.free(b.succ);
        b.operands.deinit();
    }
    @memset(b.states, null);
    @memset(b.init, 0);
    for (0..f.params.len) |i| b.init[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    if (f.mode == 2 and f.cleanups.len > 0) return b.err("a pure function cannot have cleanup ranges", .{});
    try b.flow(0);
    b.recording = true;
    while (b.work.pop()) |pc| {
        b.pc = pc;
        const s = b.states[pc].?;
        try shared.budget.spend(words);
        b.ss = s.s;
        b.rs = s.r;
        @memcpy(b.init, s.init);
        b.cleanup = s.cleanup;
        // Where this instruction leads is recorded afresh each time it is checked.
        b.succ[pc].clear();
        try b.flowHandler();
        try b.step();
    }
    for (b.states, 0..) |s, pc| {
        if (s == null) {
            b.pc = @intCast(pc);
            return b.err("unreachable instruction", .{});
        }
    }
    f.max_stack = @intCast(b.max_stack + 1);
    f.max_s = @intCast(b.max_s + 1);
    f.max_r = @intCast(b.max_r + 1);
    var calls: util.Vec(Call) = .{};
    for (f.code, b.states) |ins, s| if (ins.op == .call) {
        const callee = &p.functions[ins.a];
        calls.push(.{ .func = ins.a, .s = @intCast(s.?.s.len() - callee.scalar_params), .r = @intCast(s.?.r.len() - callee.ref_params) });
    };
    f.calls = calls.toOwned();
    const depths = util.alloc(Function.Depth, f.code.len);
    for (b.states, depths) |s, *d| d.* = .{ .s = @intCast(s.?.s.len()), .r = @intCast(s.?.r.len()) };
    f.depths = depths;
    const preds = util.alloc(u8, f.code.len);
    @memset(preds, 0);
    preds[0] = 1;
    for (b.succ) |list| for (list.slice()) |t| {
        preds[t] = @min(2, preds[t] + 1);
    };
    for (f.cleanups) |c| preds[c.handler] = 2;
    f.preds = preds;
    try liveness(f, b.succ, &shared.budget);
}

/// Fill in a function's stack needs from its callees', and theirs first. `seen` is 0 for a
/// function not yet visited, 1 while its callees are, and 2 once done. The needs of a
/// function within or above a cycle are not known, and stay zero.
fn stackNeeds(fns: []Function, seen: []u8, root: usize) void {
    if (seen[root] != 0) return;
    var chain: util.Vec(Caller) = .{};
    defer chain.deinit();
    seen[root] = 1;
    chain.push(.{ .func = root });
    while (chain.len() > 0) {
        const top = &chain.slice()[chain.len() - 1];
        const f = &fns[top.func];
        if (top.done == f.calls.len) {
            seen[top.func] = 2;
            if (top.known) {
                f.stack_s = f.scalar_locals + @max(f.max_s, top.s);
                f.stack_r = f.ref_locals + @max(f.max_r, top.r);
                f.depth = top.d + 1;
            }
            _ = chain.pop();
            continue;
        }
        const call = f.calls[top.done];
        if (seen[call.func] == 0) {
            // Its needs first: this call is looked at again once they are known.
            seen[call.func] = 1;
            chain.push(.{ .func = call.func });
            continue;
        }
        top.done += 1;
        const g = &fns[call.func];
        if (seen[call.func] == 1 or g.depth == 0) {
            top.known = false;
            continue;
        }
        // The callee's frame starts where its arguments are, above the
        // caller's locals and the operands beneath them.
        top.s = @max(top.s, call.s + g.stack_s);
        top.r = @max(top.r, call.r + g.stack_r);
        top.d = @max(top.d, g.depth);
    }
}

/// Backward dataflow over reference slots: a slot is live before an
/// instruction that reads it, and before any instruction from which a path
/// reaches a read without an intervening write. A trap's edge to its
/// handler counts too, without the trapping instruction's write, since the
/// instruction never completed. Instructions still name locals by
/// declaration index here; the bits are reference slots.
fn liveness(f: *Function, succ: []const util.Vec(u32), budget: *Budget) Invalid!void {
    const words: usize = (f.ref_locals + 63) / 64;
    if (words == 0) return;
    const n = f.code.len;
    try budget.spend(n * words);
    const live = util.alloc(u64, n * words);
    @memset(live, 0);
    const out = util.alloc(u64, words);
    defer util.gpa.free(out);
    const bit = struct {
        fn set(set_: []u64, slot: u32) void {
            set_[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
        }
        fn clear(set_: []u64, slot: u32) void {
            set_[slot / 64] &= ~(@as(u64, 1) << @intCast(slot % 64));
        }
    };

    // The instructions that read each instruction's set: those that lead to it, and those
    // whose trap it handles. Listed one instruction after another.
    const starts = util.alloc(usize, n + 1);
    defer util.gpa.free(starts);
    @memset(starts, 0);
    for (succ) |list| for (list.slice()) |s| {
        starts[s + 1] += 1;
    };
    for (f.cleanups) |c| starts[c.handler + 1] += c.range.end - c.range.start;
    for (1..n + 1) |i| starts[i] += starts[i - 1];
    const readers = util.alloc(u32, starts[n]);
    defer util.gpa.free(readers);
    const fill = util.dupe(usize, starts[0..n]);
    defer util.gpa.free(fill);
    for (succ, 0..) |list, pc| for (list.slice()) |s| {
        readers[fill[s]] = @intCast(pc);
        fill[s] += 1;
    };
    for (f.cleanups) |c| for (c.range.start..c.range.end) |pc| {
        readers[fill[c.handler]] = @intCast(pc);
        fill[c.handler] += 1;
    };

    // Every instruction once, the last first, and then again whenever a set it reads has
    // grown. A sweep over the whole body for each change would take a sweep for each block
    // of a body laid out backwards.
    var work: util.Vec(u32) = .{};
    defer work.deinit();
    const waiting = util.alloc(bool, n);
    defer util.gpa.free(waiting);
    @memset(waiting, true);
    for (0..n) |pc| work.push(@intCast(pc));
    while (work.pop()) |pc| {
        waiting[pc] = false;
        try budget.spend(words * (succ[pc].len() + 2));
        @memset(out, 0);
        for (succ[pc].slice()) |s| for (out, live[s * words ..][0..words]) |*o, l| {
            o.* |= l;
        };
        const ins = f.code[pc];
        switch (ins.op) {
            .setr, .teer => bit.clear(out, f.slots[ins.a]),
            else => {},
        }
        if (handlerAt(f.cleanups, pc)) |h| for (out, live[h * words ..][0..words]) |*o, l| {
            o.* |= l;
        };
        switch (ins.op) {
            .getr => bit.set(out, f.slots[ins.a]),
            .wait_event => for (f.waits[ins.a]) |arm| bit.set(out, f.slots[arm.local]),
            else => {},
        }
        const have = live[pc * words ..][0..words];
        if (std.mem.eql(u64, have, out)) continue;
        @memcpy(have, out);
        for (readers[starts[pc]..starts[pc + 1]]) |reader| if (!waiting[reader]) {
            waiting[reader] = true;
            work.push(reader);
        };
    }
    f.live = live;
    f.live_words = @intCast(words);
}
