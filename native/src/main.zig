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

const usage =
    \\usage:
    \\  uvstack-vm <module.uvsb> [args...]     verify and run a module
    \\  uvstack-vm --check <module.uvsb>       verify without running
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

fn onSignal(handle: [*c]uv.uv_signal_t, signum: c_int) callconv(.c) void {
    _ = signum;
    const rt: *vm.Runtime = @ptrCast(@alignCast(handle.*.data));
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
    const ty = store.find(argv[0]) orelse {
        print(2, "uvstack-vm: the module does not declare type {s}", .{argv[0]});
        return 2;
    };
    if (!types.isWire(ty)) {
        print(2, "uvstack-vm: {s} has no wire schema", .{ty.sig});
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
            print(1, "err {s}", .{store.find("core.DecodeError").?.cases[r.fields()[0].variant().tag].name});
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

pub fn main(init: std.process.Init) u8 {
    const raw = init.minimal.args.toSlice(init.arena.allocator()) catch util.oom();
    var argv: []const [:0]const u8 = raw[1..];
    var mode: enum { run, check, codec } = .run;
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--check")) {
        mode = .check;
        argv = argv[1..];
    } else if (argv.len > 0 and std.mem.eql(u8, argv[0], "--codec")) {
        mode = .codec;
        argv = argv[1..];
    }
    if (argv.len == 0 or (argv[0].len > 0 and argv[0][0] == '-')) {
        host.writeLine(2, usage);
        return 2;
    }

    // Writes to a closed pipe or socket report EPIPE instead of killing the process.
    _ = signal(uv.SIGPIPE, 1); // SIG_IGN

    const loop: *uv.uv_loop_t = uv.uv_default_loop();
    const bytes = readFile(loop, argv[0]) orelse {
        print(2, "uvstack-vm: cannot read {s}", .{argv[0]});
        return 2;
    };

    var store = types.Store.init();
    const catalog = cat.Catalog.init(&store);
    const mod = module.decode(bytes) catch {
        print(2, "uvstack-vm: invalid module: {s}", .{util.diag});
        return 1;
    };
    const program = verify.verify(&mod, &store, &catalog) catch {
        print(2, "uvstack-vm: verification failed: {s}", .{util.diag});
        return 1;
    };
    if (mode == .check) return 0;

    const guest_args = util.alloc([]const u8, argv.len - 1);
    for (argv[1..], guest_args) |arg, *slot| slot.* = arg;

    // UVSTACK_GC_STRESS=1 collects before every scheduler turn and gives every object its own
    // malloc block (for testing the collector, ideally under Valgrind).
    var env_buf: [8]u8 = undefined;
    var env_len: usize = env_buf.len;
    const stress = uv.uv_os_getenv("UVSTACK_GC_STRESS", &env_buf, &env_len) == 0 and env_len > 0 and env_buf[0] != '0';

    const rt = util.create(vm.Runtime);
    rt.init(&program, loop, guest_args, stress);
    if (mode == .codec) return codec(rt, &store, guest_args);

    // SIGINT and SIGTERM cancel every task so deferred cleanup runs.
    var signals: [2]uv.uv_signal_t = undefined;
    for (&signals, [_]c_int{ uv.SIGINT, uv.SIGTERM }) |*s, signum| {
        _ = uv.uv_signal_init(loop, s);
        s.data = rt;
        _ = uv.uv_signal_start(s, onSignal, signum);
        uv.uv_unref(@ptrCast(s));
    }

    rt.start();
    _ = uv.uv_run(loop, uv.UV_RUN_DEFAULT);

    if (!rt.finishing and rt.failure == null) {
        rt.failure = .{ .code = "StalledRuntime", .message = "the event loop drained while tasks were still parked" };
    }
    for (rt.diagnostics.slice()) |d| host.writeLine(2, d);
    if (rt.failure) |f| {
        print(2, "{s}: {s}", .{ f.code, f.message });
        return 1;
    }
    return 0;
}

test {
    _ = module;
}
