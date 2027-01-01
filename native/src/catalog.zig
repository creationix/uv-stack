//! Reserved standard declarations: nominal types, event sets and the
//! signatures of the import catalog, read from catalog.txt, which the
//! compiler shares (its copy in compiler/uvstack.uvs is generated from it).
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const Ty = types.Ty;
const Store = types.Store;

pub const text = @embedFile("catalog.txt");

/// An event kind is the ordinal of a case in its source's event set. These
/// name the ordinals the host publishes; `Catalog.init` checks them against
/// the declared sets.
pub const K = struct {
    pub const timer_tick = 0;
    pub const listener_ready = 0;
    pub const listener_connection = 1;
    pub const listener_error = 2;
    pub const udp_datagram = 0;
    pub const udp_overflow = 1;
    pub const udp_error = 2;
    pub const process_exit = 0;
    pub const process_error = 1;
    pub const connect_done = 0;
    pub const connect_error = 1;
    pub const stream_data = 0;
    pub const stream_eof = 1;
    pub const stream_error = 2;
    pub const write_done = 0;
    pub const write_error = 1;
    pub const shutdown_done = 0;
    pub const shutdown_error = 1;
    pub const send_done = 0;
    pub const send_error = 1;
    pub const fs_opened = 0;
    pub const fs_open_error = 1;
    pub const fs_data = 0;
    pub const fs_eof = 1;
    pub const fs_read_error = 2;
    pub const fs_written = 0;
    pub const fs_write_error = 1;
    pub const fs_closed = 0;
    pub const fs_close_error = 1;
    pub const input_finished = 0;
    pub const input_error = 1;
    pub const release_done = 0;
    pub const release_error = 1;
    pub const signal_received = 0;
    pub const resolve_done = 0;
    pub const resolve_error = 1;
    pub const stat_done = 0;
    pub const stat_error = 1;
    // FsEvent and PathEvent
    pub const fs_done = 0;
    pub const fs_error = 1;
    pub const task_done = 0;
    pub const task_error = 1;
};

pub const NativeOp = enum {
    print,
    log,
    args,
    string_bytes,
    string_is_empty,
    string_concat,
    string_from_utf8,
    bytes_len,
    bytes_is_empty,
    bytes_contains,
    bytes_to_list,
    bytes_split_once_byte,
    bytes_concat,
    byte_is_ascii_alnum,
    byte_to_int,
    byte_to_string,
    int_to_string,
    bool_to_string,
    list_get,
    list_new,
    map_new,
    map_get,
    map_set,
    map_remove,
    array_new,
    array_from_list,
    array_push,
    array_pop,
    array_get,
    array_len,
    array_to_list,
    index_array,
    index_bytes,
    index_set,
    set_new,
    set_insert,
    set_remove,
    set_is_empty,
    set_values,
    equal,
    exit,
    eprint,
    list_slice,
    list_append,
    map_keys,
    map_values,
    map_len,
    set_contains,
    byte_from,
    int_low_byte,
    bytes_from_list,
    program_name,
    string_join,
    int_parse,
    bytes_get,
    bytes_slice,
    bytes_find,
    bytes_rfind,
    bytes_count,
    handle_close,
    handle_released,
    source_dispose,
    timer_start,
    timer_set_repeat,
    timer_again,
    endpoint_parse,
    endpoint_equal,
    tcp_listen,
    tcp_connect,
    stream_read,
    stream_write,
    stream_shutdown,
    udp_bind,
    udp_local,
    udp_send,
    fs_open,
    fs_stdout,
    fs_read,
    fs_write_all,
    fs_close,
    fs_reader,
    fs_writer,
    process_spawn,
    process_kill,
    process_stdout,
    process_stderr,
    process_end_input,
    process_cwd,
    io_stdin,
    io_stdout,
    io_stderr,
    process_spawn_inherit,
    process_signal_number,
    signal_watch,
    dns_resolve,
    fs_stat,
    fs_chmod,
    fs_unlink,
    fs_rmdir,
    fs_mkdtemp,
    os_tmpdir,
    process_exepath,
};

pub const ImportDef = struct {
    op: NativeOp,
    kind: u8,
    key: []const u8,
    params: []const *const Ty,
    result: *const Ty,
    pure: bool,
    /// core.list.new: any number of parameters, all matching params[0].
    variadic: bool = false,
};

pub const Resolved = struct { def: *const ImportDef, binds: types.Binds };

const HandleEvents = struct { handle: *const Ty, set: *const Ty };

/// Split `s` at `sep` where it is not nested in <> or ().
fn splitTop(s: []const u8, sep: u8) util.Vec([]const u8) {
    var out: util.Vec([]const u8) = .{};
    var depth: usize = 0;
    var from: usize = 0;
    for (s, 0..) |ch, i| switch (ch) {
        '<', '(' => depth += 1,
        ')' => depth -= 1,
        '>' => if (i == 0 or s[i - 1] != '-') {
            depth -= 1;
        }, // not the arrow of `->`
        else => if (ch == sep and depth == 0) {
            if (i > from) out.push(s[from..i]);
            from = i + 1;
        },
    };
    if (s.len > from) out.push(s[from..]);
    return out;
}

pub const Catalog = struct {
    store: *Store,
    /// Event sets of the source-capable handle types.
    handle_events: util.Vec(HandleEvents) = .{},
    imports: util.Vec(ImportDef) = .{},
    error_t: *const Ty = undefined,
    decode_error_t: *const Ty = undefined,
    endpoint_t: *const Ty = undefined,

    pub fn init(store: *Store) Catalog {
        var c: Catalog = .{ .store = store };
        // Handles first: event sets and handles refer to each other.
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "handle ")) continue;
            var w = splitTop(line, ' ');
            if (w.len() >= 2 and std.mem.eql(u8, w.slice()[0], "handle")) _ = store.nominal(.{ .kind = .handle, .name = w.slice()[1] }).?;
            w.deinit();
        }
        lines.reset();
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            c.define(line);
        }
        c.error_t = store.find("core.Error").?;
        c.decode_error_t = store.find("core.DecodeError").?;
        c.endpoint_t = store.find("uv.Endpoint").?;
        // The host publishes by ordinal; make sure the names in K still mean these cases.
        const checks = .{
            .{ "uv.ListenerEvent", "Connection", K.listener_connection }, .{ "uv.ListenerEvent", "Error", K.listener_error },
            .{ "uv.UdpEvent", "Overflow", K.udp_overflow },               .{ "uv.UdpEvent", "Error", K.udp_error },
            .{ "uv.ProcessEvent", "Error", K.process_error },             .{ "uv.ReadEvent", "Eof", K.stream_eof },
            .{ "uv.ReadEvent", "Error", K.stream_error },                 .{ "uv.FileReadEvent", "Eof", K.fs_eof },
            .{ "uv.FileReadEvent", "Error", K.fs_read_error },            .{ "uv.OpenEvent", "Error", K.fs_open_error },
        };
        inline for (checks) |row| std.debug.assert(std.mem.eql(u8, store.find(row[0]).?.cases[row[2]].name, row[1]));
        return c;
    }

    fn define(c: *Catalog, line: []const u8) void {
        var words = splitTop(line, ' ');
        defer words.deinit();
        const w = words.slice();
        const what = w[0];
        if (std.mem.eql(u8, what, "enum")) {
            const cases = util.alloc(types.Case, w.len - 2);
            for (w[2..], cases, 0..) |cs, *out, i| {
                const open = std.mem.indexOfScalar(u8, cs, '(');
                const fields: []const *const Ty = if (open) |o| util.dupe(*const Ty, &.{c.store.parse(cs[o + 1 .. cs.len - 1])}) else &.{};
                out.* = .{ .name = cs[0 .. open orelse cs.len], .tag = @intCast(i), .fields = fields };
            }
            _ = c.store.nominal(.{ .kind = .enumeration, .name = w[1], .cases = cases }).?;
        } else if (std.mem.eql(u8, what, "record")) {
            const names = util.alloc([]const u8, w.len - 2);
            const items = util.alloc(*const Ty, w.len - 2);
            for (w[2..], names, items) |f, *name, *item| {
                const colon = std.mem.indexOfScalar(u8, f, ':').?;
                name.* = f[0..colon];
                item.* = c.store.parse(f[colon + 1 ..]);
            }
            const ty = c.store.nominal(.{ .kind = .record, .name = w[1], .names = names, .items = items }).?;
            if (std.mem.eql(u8, w[1], "core.Error")) c.store.error_t = ty; // Task<T> event sets need it
        } else if (std.mem.eql(u8, what, "handle")) {
            if (w.len == 3) c.handle_events.push(.{ .handle = c.store.find(w[1]).?, .set = c.store.find(w[2]).? });
        } else if (std.mem.eql(u8, what, "import")) {
            // import core|uv [pure] KEY(P,...) -> R = op
            const kind: u8 = if (std.mem.eql(u8, w[1], "core")) 0 else 1;
            const pure = std.mem.eql(u8, w[2], "pure");
            const sig = w[if (pure) 3 else 2];
            const open = std.mem.indexOfScalar(u8, sig, '(').?;
            var params = splitTop(sig[open + 1 .. sig.len - 1], ',');
            defer params.deinit();
            var variadic = false;
            const pats = util.alloc(*const Ty, params.len());
            for (params.slice(), pats) |p, *pat| {
                const vararg = std.mem.endsWith(u8, p, "...");
                variadic = variadic or vararg;
                pat.* = c.store.parse(if (vararg) p[0 .. p.len - 3] else p);
            }
            const op = std.meta.stringToEnum(NativeOp, w[w.len - 1]) orelse std.debug.panic("catalog: unknown op {s}", .{w[w.len - 1]});
            c.imports.push(.{ .op = op, .kind = kind, .key = sig[0..open], .params = pats, .result = c.store.parse(w[w.len - 3]), .pure = pure, .variadic = variadic });
        } else std.debug.panic("catalog: bad line {s}", .{line});
    }

    /// The event kinds a value of type `owner` can publish, or null if it is not a source.
    pub fn eventCases(c: *const Catalog, owner: *const Ty) ?[]const types.Case {
        switch (owner.kind) {
            .task => return owner.cases, // Done(T), Error(Error)
            .source => return owner.a.?.cases,
            .handle => {
                for (c.handle_events.slice()) |h| if (h.handle == owner) return h.set.cases;
                return null;
            },
            else => return null,
        }
    }

    /// Resolve (kind, key, concrete signature) to a catalog operation.
    pub fn resolve(c: *const Catalog, kind: u8, key: []const u8, params: []const *const Ty, result: *const Ty) ?Resolved {
        next: for (c.imports.slice()) |*def| {
            if (def.kind != kind or !std.mem.eql(u8, def.key, key)) continue;
            if (!def.variadic and def.params.len != params.len) continue;
            var binds: types.Binds = .{};
            for (params, 0..) |p, i| {
                const pat = if (def.variadic) def.params[0] else def.params[i];
                if (!Store.unify(pat, p, &binds)) continue :next;
            }
            if (!Store.unify(def.result, result, &binds)) continue;
            return .{ .def = def, .binds = binds };
        }
        return null;
    }

    /// Purity byte an import instantiation must declare.
    pub fn purityOf(r: Resolved) u8 {
        if (r.def.kind != 0 or !r.def.pure) return 0;
        for (r.binds.slots) |slot| if (slot) |t| if (types.hasRef(t)) return 0;
        return 1;
    }
};
