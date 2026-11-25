//! Reserved standard declarations: nominal types, event sets and the
//! signatures of the import catalog. src/std.js is the compiler's copy.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const Ty = types.Ty;
const Store = types.Store;

pub const decode_errors = [_][]const u8{ "PacketTooLarge", "UnexpectedEnd", "InvalidVarint", "InvalidTag", "LimitExceeded", "InvalidUtf8", "InvalidValue", "TrailingBytes", "InvalidJson", "JsonShape", "InvalidBase64" };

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
    set_new,
    set_insert,
    set_remove,
    set_is_empty,
    set_values,
    equal,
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
    process_spawn,
    process_kill,
    process_stdout,
    process_stderr,
    process_end_input,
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

const handle_names = [_][]const u8{ "uv.ReadStream", "uv.WriteStream", "uv.TcpStream", "uv.File", "uv.Timer", "uv.Child", "uv.TcpListener", "uv.UdpSocket" };

const core_error = "core.Error";

const HandleEvents = struct { handle: *const Ty, set: *const Ty };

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
        c.defineTypes();
        c.defineEvents();
        c.defineImports();
        return c;
    }

    // ------------------------------------------------------------ types

    fn record(c: *Catalog, key: []const u8, fields: []const [2][]const u8) *const Ty {
        const names = util.alloc([]const u8, fields.len);
        const items = util.alloc(*const Ty, fields.len);
        for (fields, 0..) |f, i| {
            names[i] = f[0];
            items[i] = c.store.parse(f[1]);
        }
        return c.store.nominal(.{ .kind = .record, .sig = key, .names = names, .items = items }).?;
    }
    /// `cases` pairs a case name with its single field signature ("" for none).
    fn enumeration(c: *Catalog, key: []const u8, cases: []const [2][]const u8) *const Ty {
        const out = util.alloc(types.Case, cases.len);
        for (cases, 0..) |cs, i| {
            const fields: []const *const Ty = if (cs[1].len == 0) &.{} else util.dupe(*const Ty, &.{c.store.parse(cs[1])});
            out[i] = .{ .name = cs[0], .tag = @intCast(i), .fields = fields };
        }
        return c.store.nominal(.{ .kind = .enumeration, .sig = key, .cases = out }).?;
    }

    fn defineTypes(c: *Catalog) void {
        var errs: [decode_errors.len][2][]const u8 = undefined;
        for (decode_errors, 0..) |name, i| errs[i] = .{ name, "" };
        c.decode_error_t = c.enumeration("core.DecodeError", &errs);
        c.error_t = c.record(core_error, &.{ .{ "code", "String" }, .{ "message", "String" }, .{ "native", "Option<Int>" } });
        c.store.error_t = c.error_t; // Task<T> event sets need it
        _ = c.enumeration("uv.IpFamily", &.{ .{ "V4", "" }, .{ "V6", "" } });
        c.endpoint_t = c.record("uv.Endpoint", &.{ .{ "family", "uv.IpFamily" }, .{ "address", "Bytes" }, .{ "port", "Int" }, .{ "scope_id", "Int" } });
        _ = c.record("uv.Datagram", &.{ .{ "from", "uv.Endpoint" }, .{ "bytes", "Bytes" }, .{ "truncated", "Bool" } });
        _ = c.enumeration("uv.ExitStatus", &.{ .{ "Exited", "Int" }, .{ "Signaled", "String" } });
        _ = c.enumeration("uv.OpenMode", &.{ .{ "Read", "" }, .{ "CreateTruncate", "" }, .{ "CreateAppend", "" } });
        for (handle_names) |name| _ = c.store.nominal(.{ .kind = .handle, .sig = name }).?;
    }

    // ------------------------------------------------------- event sets

    /// Define the enum `uv.<name>`; `kinds` pairs a case name with its field signature ("" for none).
    fn eventSet(c: *Catalog, comptime name: []const u8, kinds: []const [2][]const u8) *const Ty {
        return c.enumeration("uv." ++ name, kinds);
    }
    fn handleEvents(c: *Catalog, handle: []const u8, set: *const Ty) void {
        c.handle_events.push(.{ .handle = c.store.parse(handle), .set = set });
    }

    fn defineEvents(c: *Catalog) void {
        const E = core_error;
        const done_or_error: []const [2][]const u8 = &.{ .{ "Done", "" }, .{ "Error", E } };
        c.handleEvents("uv.Timer", c.eventSet("TimerEvent", &.{.{ "Tick", "" }}));
        c.handleEvents("uv.TcpListener", c.eventSet("ListenerEvent", &.{ .{ "Ready", "Int" }, .{ "Connection", "uv.TcpStream" }, .{ "Error", E } }));
        c.handleEvents("uv.UdpSocket", c.eventSet("UdpEvent", &.{ .{ "Datagram", "uv.Datagram" }, .{ "Overflow", "Int" }, .{ "Error", E } }));
        c.handleEvents("uv.Child", c.eventSet("ProcessEvent", &.{ .{ "Exit", "uv.ExitStatus" }, .{ "Error", E } }));
        // Request event sets, used as Source<E>.
        _ = c.eventSet("ConnectEvent", &.{ .{ "Done", "uv.TcpStream" }, .{ "Error", E } });
        _ = c.eventSet("ReadEvent", &.{ .{ "Data", "Bytes" }, .{ "Eof", "" }, .{ "Error", E } });
        _ = c.eventSet("WriteEvent", done_or_error);
        _ = c.eventSet("ShutdownEvent", done_or_error);
        _ = c.eventSet("SendEvent", done_or_error);
        _ = c.eventSet("OpenEvent", &.{ .{ "Opened", "uv.File" }, .{ "Error", E } });
        _ = c.eventSet("FileReadEvent", &.{ .{ "Data", "Bytes" }, .{ "Eof", "" }, .{ "Error", E } });
        _ = c.eventSet("FileWriteEvent", &.{ .{ "Written", "Int" }, .{ "Error", E } });
        _ = c.eventSet("FileCloseEvent", &.{ .{ "Closed", "" }, .{ "Error", E } });
        _ = c.eventSet("InputEvent", &.{ .{ "Finished", "" }, .{ "Error", E } });
        _ = c.eventSet("ReleaseEvent", done_or_error);

        // The host publishes by ordinal; make sure the names in K still mean these cases.
        const checks = .{
            .{ "uv.ListenerEvent", "Connection", K.listener_connection }, .{ "uv.ListenerEvent", "Error", K.listener_error },
            .{ "uv.UdpEvent", "Overflow", K.udp_overflow },               .{ "uv.UdpEvent", "Error", K.udp_error },
            .{ "uv.ProcessEvent", "Error", K.process_error },             .{ "uv.ReadEvent", "Eof", K.stream_eof },
            .{ "uv.ReadEvent", "Error", K.stream_error },                 .{ "uv.FileReadEvent", "Eof", K.fs_eof },
            .{ "uv.FileReadEvent", "Error", K.fs_read_error },            .{ "uv.OpenEvent", "Error", K.fs_open_error },
        };
        inline for (checks) |row| std.debug.assert(std.mem.eql(u8, c.store.find(row[0]).?.cases[row[2]].name, row[1]));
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

    // ---------------------------------------------------------- imports

    fn imp(c: *Catalog, op: NativeOp, kind: u8, key: []const u8, params: []const []const u8, result: []const u8, pure: bool) void {
        const pats = util.alloc(*const Ty, params.len);
        for (params, 0..) |p, i| pats[i] = c.store.parse(p);
        c.imports.push(.{ .op = op, .kind = kind, .key = key, .params = pats, .result = c.store.parse(result), .pure = pure });
    }
    fn core(c: *Catalog, op: NativeOp, comptime name: []const u8, params: []const []const u8, result: []const u8, pure: bool) void {
        c.imp(op, 0, "core." ++ name, params, result, pure);
    }
    fn uv(c: *Catalog, op: NativeOp, key: []const u8, params: []const []const u8, result: []const u8) void {
        c.imp(op, 1, key, params, result, false);
    }

    fn defineImports(c: *Catalog) void {
        const E = core_error;
        c.core(.print, "print", &.{"String"}, "Unit", false);
        c.core(.log, "log", &.{E}, "Unit", false);
        c.core(.args, "args", &.{}, "List<String>", false);
        c.core(.string_bytes, "string.bytes", &.{"String"}, "Bytes", true);
        c.core(.string_is_empty, "string.is_empty", &.{"String"}, "Bool", true);
        c.core(.string_concat, "string.concat", &.{ "String", "String" }, "String", true);
        c.core(.string_from_utf8, "string.from_utf8", &.{"Bytes"}, "Option<String>", true);
        c.core(.bytes_len, "bytes.len", &.{"Bytes"}, "Int", true);
        c.core(.bytes_is_empty, "bytes.is_empty", &.{"Bytes"}, "Bool", true);
        c.core(.bytes_contains, "bytes.contains", &.{ "Bytes", "Byte" }, "Bool", true);
        c.core(.bytes_to_list, "bytes.to_list", &.{"Bytes"}, "List<Byte>", true);
        c.core(.bytes_split_once_byte, "bytes.split_once_byte", &.{ "Bytes", "Byte" }, "Option<(Bytes,Bytes)>", true);
        c.core(.bytes_concat, "bytes.concat", &.{"List<Bytes>"}, "Bytes", true);
        c.core(.byte_is_ascii_alnum, "byte.is_ascii_alnum", &.{"Byte"}, "Bool", true);
        c.core(.byte_to_int, "byte.to_int", &.{"Byte"}, "Int", true);
        c.core(.byte_to_string, "byte.to_string", &.{"Byte"}, "String", true);
        c.core(.int_to_string, "int.to_string", &.{"Int"}, "String", true);
        c.core(.bool_to_string, "bool.to_string", &.{"Bool"}, "String", true);
        c.core(.list_get, "list.get", &.{ "List<$T>", "Int" }, "Option<$T>", true);
        c.core(.list_new, "list.new", &.{"$T"}, "List<$T>", true);
        c.imports.list.items[c.imports.len() - 1].variadic = true;
        c.core(.map_new, "map.new", &.{}, "Map<$K,$V>", false);
        c.core(.map_get, "map.get", &.{ "Map<$K,$V>", "$K" }, "Option<$V>", false);
        c.core(.map_set, "map.set", &.{ "Map<$K,$V>", "$K", "$V" }, "Unit", false);
        c.core(.map_remove, "map.remove", &.{ "Map<$K,$V>", "$K" }, "Unit", false);
        c.core(.set_new, "set.new", &.{}, "Set<$T>", false);
        c.core(.set_insert, "set.insert", &.{ "Set<$T>", "$T" }, "Unit", false);
        c.core(.set_remove, "set.remove", &.{ "Set<$T>", "$T" }, "Unit", false);
        c.core(.set_is_empty, "set.is_empty", &.{"Set<$T>"}, "Bool", false);
        c.core(.set_values, "set.values", &.{"Set<$T>"}, "List<$T>", false);
        c.core(.equal, "equal", &.{ "$T", "$T" }, "Bool", true);

        for (handle_names) |h| {
            c.uv(.handle_close, "handle.close", &.{h}, "Unit");
            c.uv(.handle_released, "handle.released", &.{h}, "Source<uv.ReleaseEvent>");
        }
        c.uv(.source_dispose, "source.dispose", &.{"Source<$E>"}, "Unit");
        c.uv(.timer_start, "timer.start", &.{ "Int", "Int" }, "uv.Timer");
        c.uv(.timer_set_repeat, "timer.set_repeat", &.{ "uv.Timer", "Int" }, "Unit");
        c.uv(.timer_again, "timer.again", &.{"uv.Timer"}, "Unit");
        c.uv(.endpoint_parse, "endpoint.parse", &.{ "String", "Int" }, "uv.Endpoint");
        c.uv(.endpoint_equal, "endpoint.equal", &.{ "uv.Endpoint", "uv.Endpoint" }, "Bool");
        c.uv(.tcp_listen, "tcp.listen", &.{ "String", "Int", "Int" }, "uv.TcpListener");
        c.uv(.tcp_connect, "tcp.connect", &.{"uv.Endpoint"}, "Source<uv.ConnectEvent>");
        for ([_][]const u8{ "uv.TcpStream", "uv.ReadStream" }) |s| c.uv(.stream_read, "stream.read", &.{s}, "Source<uv.ReadEvent>");
        for ([_][]const u8{ "uv.TcpStream", "uv.WriteStream" }) |s| {
            c.uv(.stream_write, "stream.write", &.{ s, "Bytes" }, "Source<uv.WriteEvent>");
            c.uv(.stream_shutdown, "stream.shutdown", &.{s}, "Source<uv.ShutdownEvent>");
        }
        c.uv(.udp_bind, "udp.bind", &.{"uv.Endpoint"}, "uv.UdpSocket");
        c.uv(.udp_local, "udp.local", &.{"uv.UdpSocket"}, "uv.Endpoint");
        c.uv(.udp_send, "udp.send", &.{ "uv.UdpSocket", "uv.Endpoint", "Bytes" }, "Source<uv.SendEvent>");
        c.uv(.fs_open, "fs.open", &.{ "String", "uv.OpenMode" }, "Source<uv.OpenEvent>");
        c.uv(.fs_stdout, "fs.stdout", &.{}, "uv.File");
        c.uv(.fs_read, "fs.read", &.{ "uv.File", "Int" }, "Source<uv.FileReadEvent>");
        c.uv(.fs_write_all, "fs.write_all", &.{ "uv.File", "Bytes" }, "Source<uv.FileWriteEvent>");
        c.uv(.fs_close, "fs.close", &.{"uv.File"}, "Source<uv.FileCloseEvent>");
        c.uv(.process_spawn, "process.spawn", &.{ "String", "List<String>" }, "uv.Child");
        c.uv(.process_kill, "process.kill", &.{ "uv.Child", "String" }, "Unit");
        c.uv(.process_stdout, "process.stdout", &.{"uv.Child"}, "uv.ReadStream");
        c.uv(.process_stderr, "process.stderr", &.{"uv.Child"}, "uv.ReadStream");
        c.uv(.process_end_input, "process.end_input", &.{ "uv.Child", "Bytes" }, "Source<uv.InputEvent>");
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
