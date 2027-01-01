//! uvstack-vm: load, verify and run a UVSB module on a libuv loop.
const std = @import("std");
const uv = @import("uv");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const cat = @import("catalog.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const wire = @import("wire.zig");
const json = @import("json.zig");
const host = @import("host.zig");
const archive = @import("archive.zig");

const usage =
    \\usage:
    \\  uvstack-vm <module.uvsb> [args...]     verify and run a module
    \\  uvstack-vm --check <module.uvsb>       verify without running
    \\  uvstack-vm --version                   print this runtime's compatibility information
    \\  uvstack-vm --codec <module.uvsb> <type> <binary|json> <hex | @file>
    \\                                         decode a packet as <type> and print its canonical encodings
    \\
;

extern "c" fn signal(sig: c_int, handler: usize) usize;

fn print(fd: c_int, comptime f: []const u8, args: anytype) void {
    const text = util.fmt(f, args);
    defer util.gpa.free(text);
    host.writeLine(fd, text);
}

/// Read a whole file with libuv's synchronous file API.
fn readFile(loop: *uv.uv_loop_t, path: [:0]const u8) ?[]u8 {
    var req: uv.uv_fs_t = undefined;
    const fd = uv.uv_fs_open(loop, &req, path.ptr, uv.UV_FS_O_RDONLY, 0, null);
    uv.uv_fs_req_cleanup(&req);
    if (fd < 0) return null;
    defer {
        _ = uv.uv_fs_close(loop, &req, fd, null);
        uv.uv_fs_req_cleanup(&req);
    }
    var out: util.Vec(u8) = .{};
    var chunk: [65536]u8 = undefined;
    while (true) {
        var buf = uv.uv_buf_init(&chunk, chunk.len);
        const n = uv.uv_fs_read(loop, &req, fd, &buf, 1, -1, null);
        uv.uv_fs_req_cleanup(&req);
        if (n < 0) return null;
        if (n == 0) return out.toOwned();
        out.pushSlice(chunk[0..@intCast(n)]);
    }
}

/// The signal that asked the runtime to stop; a second one ends the process at once.
var stop_signal: c_int = 0;

fn onSignal(handle: [*c]uv.uv_signal_t, signum: c_int) callconv(.c) void {
    const rt: *vm.Runtime = @ptrCast(@alignCast(handle.*.data));
    if (rt.watched_signals[@intCast(signum)] > 0) return; // the program handles it
    if (stop_signal != 0) {
        // Not `exit`, in which libuv waits for its worker threads: one may never return from a read.
        _ = uv.uv_tty_reset_mode();
        std.c._exit(@intCast(128 + signum));
    }
    stop_signal = signum;
    rt.stop();
}

fn hexDecode(text: []const u8) ?[]u8 {
    if (text.len % 2 != 0) return null;
    const out = util.alloc(u8, text.len / 2);
    for (out, 0..) |*b, i| b.* = std.fmt.parseInt(u8, text[2 * i .. 2 * i + 2], 16) catch return null;
    return out;
}
fn hexLine(fd: c_int, data: []const u8) void {
    const out = util.alloc(u8, data.len * 2);
    defer util.gpa.free(out);
    for (data, 0..) |b, i| {
        out[2 * i] = "0123456789abcdef"[b >> 4];
        out[2 * i + 1] = "0123456789abcdef"[b & 15];
    }
    host.writeLine(fd, out);
}

/// `--codec`: decode one packet and print "ok", the canonical binary (hex)
/// and the canonical JSON, or "err <DecodeError>".
fn codec(rt: *vm.Runtime, store: *types.Store, argv: []const []const u8) u8 {
    if (argv.len != 3) {
        host.writeLine(2, usage);
        return 2;
    }
    const ty = store.lookup(argv[0]) orelse {
        print(2, "uvstack-vm: the module does not declare type {s}", .{argv[0]});
        return 2;
    };
    if (!types.isWire(ty)) {
        print(2, "uvstack-vm: {s} has no wire schema", .{ty.written()});
        return 2;
    }
    // The packet is hex, or @path to read raw bytes from a file.
    const packet = (if (argv[2].len > 0 and argv[2][0] == '@') readFile(rt.loop, util.dupeZ(util.gpa, argv[2][1..])) else hexDecode(argv[2])) orelse {
        print(2, "uvstack-vm: packet must be hex or @file", .{});
        return 2;
    };
    const is_json = std.mem.eql(u8, argv[1], "json");
    const outcome = blk: {
        const result = (if (is_json) json.decode(rt, ty, packet) else wire.decode(rt, ty, packet)) catch break :blk null;
        const r = result.variant();
        if (r.tag == 1) {
            print(1, "err {s}", .{store.find("core.DecodeError").?.cases[@intCast(r.fields()[0].int)].name});
            return 0;
        }
        const binary = wire.encode(rt, ty, r.fields()[0]) catch break :blk null;
        const text = json.encode(rt, ty, r.fields()[0]) catch break :blk null;
        break :blk .{ binary, text };
    };
    if (outcome) |o| {
        host.writeLine(1, "ok");
        hexLine(1, o[0].blob());
        host.writeLine(1, o[1].blob());
        return 0;
    }
    print(2, "{s}: {s}", .{ rt.cur.code, rt.cur.message });
    return 1;
}

/// Exit statuses besides the guest's own exit(n) (see docs/Packaging.md).
const status = struct {
    const usage: u8 = 2;
    /// The runtime failed: a trap, a stall or an unobserved task failure.
    const fault: u8 = 70;
    /// The module or archive could not be loaded or verified.
    const invalid: u8 = 126;
};

pub fn main(init: std.process.Init) u8 {
    const raw = init.minimal.args.toSlice(init.arena.allocator()) catch util.oom();
    // Writes to a closed pipe or socket report EPIPE instead of killing the process.
    _ = signal(uv.SIGPIPE, 1); // SIG_IGN
    const loop: *uv.uv_loop_t = uv.uv_default_loop();

    // Stdio streams make their descriptors non-blocking, which the open file
    // descriptions share with the parent: put the flags back on the way out.
    var flags: [3]c_int = undefined;
    for (&flags, 0..) |*f, fd| f.* = std.c.fcntl(@intCast(fd), std.c.F.GETFL);
    defer {
        _ = uv.uv_tty_reset_mode();
        for (flags, 0..) |f, fd| if (f >= 0) {
            _ = std.c.fcntl(@intCast(fd), std.c.F.SETFL, f);
        };
    }

    if (archive.loadSelf(loop, raw[0])) |ar| {
        return dispatch(loop, ar, raw);
    } else |err| if (err == error.Corrupt) {
        print(2, "{s}: the modules appended to this executable are corrupt", .{basename(raw[0])});
        return status.invalid;
    }
    return cli(loop, raw[1..]);
}

fn basename(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |i| trimmed[i + 1 ..] else trimmed;
}

/// A packed executable: run its module, or in a multicall archive the applet
/// named by the executable's name or else by the first argument.
fn dispatch(loop: *uv.uv_loop_t, ar: archive.Archive, raw: []const [:0]const u8) u8 {
    const invoked = basename(raw[0]);
    var rest: []const [:0]const u8 = raw[1..];
    if (ar.with_vm) {
        if (std.mem.eql(u8, invoked, "uvstack-vm")) return cli(loop, rest);
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--vm")) return cli(loop, rest[1..]);
    }
    if (!ar.multicall) return run(loop, ar.entries[0].module, invoked, rest, .run);
    if (ar.find(invoked)) |e| return run(loop, e.module, invoked, rest, .run);
    if (rest.len > 0) {
        if (ar.find(rest[0])) |e| {
            const name = rest[0];
            rest = rest[1..];
            return run(loop, e.module, name, rest, .run);
        }
        if (std.mem.eql(u8, rest[0], "--list")) {
            for (ar.entries) |e| host.writeLine(1, e.name);
            return 0;
        }
    }
    const help = rest.len == 0 or std.mem.eql(u8, rest[0], "--help");
    const fd: c_int = if (help) 1 else 2;
    if (!help) print(2, "{s}: unknown applet {s}", .{ invoked, rest[0] });
    print(fd, "usage: {s} <applet> [args...]   or link the executable to an applet name", .{invoked});
    var names: util.Vec(u8) = .{};
    for (ar.entries, 0..) |e, i| {
        if (i > 0) names.pushSlice(" ");
        names.pushSlice(e.name);
    }
    print(fd, "applets: {s}", .{names.slice()});
    return if (help) 0 else status.usage;
}

const Mode = enum { run, check, codec };

/// The plain runtime: uvstack-vm [--check | --codec] <module.uvsb> [args...]
fn cli(loop: *uv.uv_loop_t, args: []const [:0]const u8) u8 {
    var argv = args;
    var mode: Mode = .run;
    // What makes a packed executable the plain runtime: here it already is.
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--vm")) argv = argv[1..];
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--version")) {
        // Print the exported bytes themselves, so no linker drops them: a
        // packer finds the runtime's compatibility information there.
        var info: [*:0]const u8 = &archive.uvstack_runtime_info;
        std.mem.doNotOptimizeAway(&info);
        host.writeLine(1, std.mem.span(info)[archive.info_marker.len..]);
        return 0;
    }
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--check")) {
        mode = .check;
        argv = argv[1..];
    } else if (argv.len > 0 and std.mem.eql(u8, argv[0], "--codec")) {
        mode = .codec;
        argv = argv[1..];
    }
    if (argv.len == 0 or (argv[0].len > 0 and argv[0][0] == '-')) {
        host.writeLine(2, usage);
        return status.usage;
    }
    const bytes = readFile(loop, argv[0]) orelse {
        print(2, "uvstack-vm: cannot read {s}", .{argv[0]});
        return status.usage;
    };
    // The line that makes the file a command, `#!/usr/bin/env uvstack-vm`, is not part of the module.
    const line = if (std.mem.startsWith(u8, bytes, "#!")) (std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len - 1) + 1 else 0;
    // The program's name is its module's file name without the extension.
    const file = basename(argv[0]);
    const name = if (std.mem.lastIndexOfScalar(u8, file, '.')) |dot| (if (dot > 0) file[0..dot] else file) else file;
    return run(loop, bytes[line..], name, argv[1..], mode);
}

fn run(loop: *uv.uv_loop_t, bytes: []const u8, name: []const u8, argv: []const [:0]const u8, mode: Mode) u8 {
    var store = types.Store.init();
    const catalog = cat.Catalog.init(&store);
    const mod = module.decode(bytes) catch {
        print(2, "{s}: invalid module: {s}", .{ name, util.diag });
        return status.invalid;
    };
    const program = verify.verify(&mod, &store, &catalog) catch {
        print(2, "{s}: verification failed: {s}", .{ name, util.diag });
        return status.invalid;
    };
    if (mode == .check) return 0;

    const guest_args = util.alloc([]const u8, argv.len);
    for (argv, guest_args) |arg, *slot| slot.* = arg;

    // UVSTACK_GC_STRESS=1 collects before every scheduler turn and gives every object its own
    // malloc block (for testing the collector, ideally under Valgrind). With 2, small objects
    // stay in pages, as they usually are, and what is swept there is overwritten.
    var env_buf: [8]u8 = undefined;
    var env_len: usize = env_buf.len;
    const stress = uv.uv_os_getenv("UVSTACK_GC_STRESS", &env_buf, &env_len) == 0 and env_len > 0 and env_buf[0] != '0';
    const pooled = !stress or env_buf[0] == '2';
    // UVSTACK_GC_TRACE=1 prints how long each collection's phases took, to standard error.
    env_len = env_buf.len;
    const trace = uv.uv_os_getenv("UVSTACK_GC_TRACE", &env_buf, &env_len) == 0 and env_len > 0 and env_buf[0] != '0';

    const rt = util.create(vm.Runtime);
    rt.init(&program, loop, guest_args, stress, pooled);
    rt.gc_trace = trace;
    env_len = env_buf.len;
    // UVSTACK_JIT=0 leaves everything to the interpreter.
    if (uv.uv_os_getenv("UVSTACK_JIT", &env_buf, &env_len) != 0 or env_len == 0 or env_buf[0] != '0') rt.compile();
    rt.program_name = name;
    if (mode == .codec) return codec(rt, &store, guest_args);

    // SIGINT and SIGTERM cancel every task so deferred cleanup runs, unless
    // the process started with the signal ignored (`trap '' TERM`, a
    // background job of a non-interactive shell): then it stays ignored, as
    // POSIX programs leave it. A guest's own signal.watch still sees it.
    var signals: [2]uv.uv_signal_t = undefined;
    for (&signals, [_]c_int{ uv.SIGINT, uv.SIGTERM }) |*s, signum| {
        const previous = signal(signum, 1); // SIG_IGN, to read the disposition
        if (previous == 1) continue;
        _ = signal(signum, previous);
        _ = uv.uv_signal_init(loop, s);
        s.data = rt;
        _ = uv.uv_signal_start(s, onSignal, signum);
        uv.uv_unref(@ptrCast(s));
    }

    rt.start();
    _ = uv.uv_run(loop, uv.UV_RUN_DEFAULT);

    if (!rt.finishing and rt.failure == null and rt.exit_code == null) {
        rt.failure = .{ .code = "StalledRuntime", .message = "the event loop drained while tasks were still parked" };
    }
    for (rt.diagnostics.slice()) |d| host.writeLine(2, d);
    if (rt.exit_code) |code| return code;
    if (rt.failure) |f| {
        print(2, "{s}: {s}", .{ f.code, f.message });
        return status.fault;
    }
    if (stop_signal != 0) return @intCast(128 + stop_signal);
    return 0;
}

test {
    _ = module;
    _ = util;
}
