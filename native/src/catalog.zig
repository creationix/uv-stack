//! Reserved standard declarations: nominal types, event kinds and the
//! signatures of the import catalog. Mirrors src/std.js.
const std = @import("std");
const util = @import("util.zig");
const types = @import("types.zig");
const Ty = types.Ty;
const Store = types.Store;

pub const decode_errors = [_][]const u8{ "PacketTooLarge", "UnexpectedEnd", "InvalidVarint", "InvalidTag", "LimitExceeded", "InvalidUtf8", "InvalidValue", "TrailingBytes", "InvalidJson", "JsonShape", "InvalidBase64" };

/// Every (owner, kind) pair gets its own tag, so FS.ERROR on an open request
/// and on a read request are different queues.
pub const EventKind = enum(u8) {
    timer_tick,
    listener_ready,
    listener_connection,
    listener_error,
    udp_datagram,
    udp_overflow,
    udp_error,
    process_exit,
    process_error,
    connect_done,
    connect_error,
    stream_data,
    stream_eof,
    stream_error,
    write_done,
    write_error,
    shutdown_done,
    shutdown_error,
    send_done,
    send_error,
    fs_opened,
    fs_open_error,
    fs_data,
    fs_eof,
    fs_read_error,
    fs_written,
    fs_write_error,
    fs_closed,
    fs_close_error,
    input_finished,
    input_error,
    release_done,
    release_error,
    task_done,
    task_error,
};

pub const EventDef = struct { key: []const u8, owner: *const Ty, payload: *const Ty, kind: EventKind };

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
    byte_lt,
    byte_to_string,
    int_to_string,
    bool_to_string,
    list_len,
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

const K = EventKind;
const core_error = "core.Error";

pub const Catalog = struct {
    store: *Store,
    events: util.Vec(EventDef) = .{},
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
            out[i] = .{ .name = cs[0], .tag = @intCast(i), .fields = fields, .payload = c.store.payloadOf(fields) };
        }
        return c.store.nominal(.{ .kind = .enumeration, .sig = key, .cases = out }).?;
    }

    fn defineTypes(c: *Catalog) void {
        var errs: [decode_errors.len][2][]const u8 = undefined;
        for (decode_errors, 0..) |name, i| errs[i] = .{ name, "" };
        c.decode_error_t = c.enumeration("core.DecodeError", &errs);
        c.error_t = c.record(core_error, &.{ .{ "code", "String" }, .{ "message", "String" }, .{ "native", "Option<Int>" } });
        _ = c.enumeration("uv.IpFamily", &.{ .{ "V4", "" }, .{ "V6", "" } });
        c.endpoint_t = c.record("uv.Endpoint", &.{ .{ "family", "uv.IpFamily" }, .{ "address", "Bytes" }, .{ "port", "Int" }, .{ "scope_id", "Int" } });
        _ = c.record("uv.Datagram", &.{ .{ "from", "uv.Endpoint" }, .{ "bytes", "Bytes" }, .{ "truncated", "Bool" } });
        _ = c.enumeration("uv.ExitStatus", &.{ .{ "Exited", "Int" }, .{ "Signaled", "String" } });
        _ = c.enumeration("uv.OpenMode", &.{ .{ "Read", "" }, .{ "CreateTruncate", "" }, .{ "CreateAppend", "" } });
        for (handle_names) |name| _ = c.store.nominal(.{ .kind = .handle, .sig = name }).?;
    }

    // ----------------------------------------------------------- events

    const KindSpec = struct { []const u8, []const u8, []const u8, EventKind }; // key, case name, payload sig, tag

    fn handleEvents(c: *Catalog, owner: []const u8, specs: []const KindSpec) void {
        const o = c.store.parse(owner);
        for (specs) |s| c.events.push(.{ .key = s[0], .owner = o, .payload = c.store.parse(s[2]), .kind = s[3] });
    }
    /// A request event set: defines the enum uv.<name> and the events of Source<uv.name>.
    fn eventSet(c: *Catalog, comptime name: []const u8, specs: []const KindSpec) void {
        var cases: [4][2][]const u8 = undefined;
        for (specs, 0..) |s, i| cases[i] = .{ s[1], if (std.mem.eql(u8, s[2], "Unit")) "" else s[2] };
        _ = c.enumeration("uv." ++ name, cases[0..specs.len]);
        c.handleEvents("Source<uv." ++ name ++ ">", specs);
    }

    fn defineEvents(c: *Catalog) void {
        const E = core_error;
        c.handleEvents("uv.Timer", &.{.{ "TIMER.TICK", "Tick", "Unit", K.timer_tick }});
        c.handleEvents("uv.TcpListener", &.{ .{ "LISTENER.READY", "Ready", "Int", K.listener_ready }, .{ "LISTENER.CONNECTION", "Connection", "uv.TcpStream", K.listener_connection }, .{ "LISTENER.ERROR", "Error", E, K.listener_error } });
        c.handleEvents("uv.UdpSocket", &.{ .{ "UDP.DATAGRAM", "Datagram", "uv.Datagram", K.udp_datagram }, .{ "UDP.OVERFLOW", "Overflow", "Int", K.udp_overflow }, .{ "UDP.ERROR", "Error", E, K.udp_error } });
        c.handleEvents("uv.Child", &.{ .{ "PROCESS.EXIT", "Exit", "uv.ExitStatus", K.process_exit }, .{ "PROCESS.ERROR", "Error", E, K.process_error } });
        c.eventSet("ConnectEvent", &.{ .{ "CONNECT.DONE", "Done", "uv.TcpStream", K.connect_done }, .{ "CONNECT.ERROR", "Error", E, K.connect_error } });
        c.eventSet("ReadEvent", &.{ .{ "STREAM.DATA", "Data", "Bytes", K.stream_data }, .{ "STREAM.EOF", "Eof", "Unit", K.stream_eof }, .{ "STREAM.ERROR", "Error", E, K.stream_error } });
        c.eventSet("WriteEvent", &.{ .{ "WRITE.DONE", "Done", "Unit", K.write_done }, .{ "WRITE.ERROR", "Error", E, K.write_error } });
        c.eventSet("ShutdownEvent", &.{ .{ "SHUTDOWN.DONE", "Done", "Unit", K.shutdown_done }, .{ "SHUTDOWN.ERROR", "Error", E, K.shutdown_error } });
        c.eventSet("SendEvent", &.{ .{ "SEND.DONE", "Done", "Unit", K.send_done }, .{ "SEND.ERROR", "Error", E, K.send_error } });
        c.eventSet("OpenEvent", &.{ .{ "FS.OPENED", "Opened", "uv.File", K.fs_opened }, .{ "FS.ERROR", "Error", E, K.fs_open_error } });
        c.eventSet("FileReadEvent", &.{ .{ "FS.DATA", "Data", "Bytes", K.fs_data }, .{ "FS.EOF", "Eof", "Unit", K.fs_eof }, .{ "FS.ERROR", "Error", E, K.fs_read_error } });
        c.eventSet("FileWriteEvent", &.{ .{ "FS.WRITTEN", "Written", "Int", K.fs_written }, .{ "FS.ERROR", "Error", E, K.fs_write_error } });
        c.eventSet("FileCloseEvent", &.{ .{ "FS.CLOSED", "Closed", "Unit", K.fs_closed }, .{ "FS.ERROR", "Error", E, K.fs_close_error } });
        c.eventSet("InputEvent", &.{ .{ "INPUT.FINISHED", "Finished", "Unit", K.input_finished }, .{ "INPUT.ERROR", "Error", E, K.input_error } });
        c.eventSet("ReleaseEvent", &.{ .{ "RELEASE.DONE", "Done", "Unit", K.release_done }, .{ "RELEASE.ERROR", "Error", E, K.release_error } });
    }

    /// The standard event a value of type `owner` produces under `key`.
    pub fn findEvent(c: *const Catalog, owner: *const Ty, key: []const u8) ?EventDef {
        if (owner.kind == .task) {
            if (std.mem.eql(u8, key, "TASK.DONE")) return .{ .key = "TASK.DONE", .owner = owner, .payload = owner.a.?, .kind = .task_done };
            if (std.mem.eql(u8, key, "TASK.ERROR")) return .{ .key = "TASK.ERROR", .owner = owner, .payload = c.error_t, .kind = .task_error };
            return null;
        }
        for (c.events.slice()) |e| if (e.owner == owner and std.mem.eql(u8, e.key, key)) return e;
        return null;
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
        c.core(.byte_lt, "byte.lt", &.{ "Byte", "Byte" }, "Bool", true);
        c.core(.byte_to_string, "byte.to_string", &.{"Byte"}, "String", true);
        c.core(.int_to_string, "int.to_string", &.{"Int"}, "String", true);
        c.core(.bool_to_string, "bool.to_string", &.{"Bool"}, "String", true);
        c.core(.list_len, "list.len", &.{"List<$T>"}, "Int", true);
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
