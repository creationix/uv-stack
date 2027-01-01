//! Core host operations on libuv: timers, TCP, UDP, files and child
//! processes, plus the handle lifecycle they share.
//!
//! Published limits: stream chunks up to 64 KiB; fs.read up to 1 MiB;
//! accepted-connection queue min(backlog, 1024); UDP receive queue of 1024
//! datagrams or 4 MiB per socket.
const std = @import("std");
const uv = @import("uv");
const util = @import("util.zig");
const value = @import("value.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const Value = value.Value;
const Obj = value.Obj;
const Runtime = vm.Runtime;
const Source = vm.Source;
const Trap = vm.Trap;
const K = @import("catalog.zig").K;

const chunk = 65536;
const fs_read_max = 1 << 20;
const accept_max = 1024;
const udp_queue = 1024;
const udp_bytes = 4 << 20;
const timer_max = std.math.maxInt(i32);

// ---------------------------------------------------------------- utilities

fn newUv(comptime T: type) *T {
    const p = std.c.malloc(@sizeOf(T)) orelse util.oom();
    return @ptrCast(@alignCast(p));
}
fn freeUv(p: anytype) void {
    std.c.free(@ptrCast(p));
}
fn onClosedFree(h: [*c]uv.uv_handle_t) callconv(.c) void {
    freeUv(h);
}

fn errName(code: anytype) []const u8 {
    return std.mem.span(uv.uv_err_name(@intCast(code)));
}
fn errorValue(rt: *Runtime, code: anytype) Value {
    const c: c_int = @intCast(code);
    return rt.heap.errorValue(errName(c), std.mem.span(uv.uv_strerror(c)), c);
}
fn invalid(rt: *Runtime, comptime f: []const u8, args: anytype) Trap {
    return rt.trap("InvalidArgument", f, args);
}
fn range(rt: *Runtime, v: i64, max: i64, what: []const u8) Trap!u32 {
    if (v < 0 or v > max) return invalid(rt, "{s} {d} is out of range", .{ what, v });
    return @intCast(v);
}
fn pin(rt: *Runtime, obj: *Obj) void {
    rt.heap.pin(obj);
}
fn unpin(obj: *Obj) void {
    obj.pins -= 1;
}
fn bufOf(data: []u8) uv.uv_buf_t {
    return uv.uv_buf_init(data.ptr, @intCast(data.len));
}

/// Write `text` and a newline to a standard descriptor, synchronously.
pub fn writeLine(fd: c_int, text: []const u8) void {
    const line = util.alloc(u8, text.len + 1);
    defer util.gpa.free(line);
    @memcpy(line[0..text.len], text);
    line[text.len] = '\n';
    var off: usize = 0;
    while (off < line.len) {
        const n = std.c.write(fd, line.ptr + off, line.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        // A stdio stream may have made the descriptor non-blocking: wait until it drains.
        if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.AGAIN)) {
            var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 }};
            if (std.c.poll(&pfd, 1, -1) >= 0) continue;
        }
        if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        return;
    }
}

/// A pinned one-shot request source with `kinds` event kinds.
fn request(rt: *Runtime, kinds: usize) *Source {
    const src = rt.newSource(kinds, true);
    pin(rt, &src.obj);
    rt.hold();
    return src;
}
/// A request on handle `h`: while it is reachable or in flight, `h` stays open.
fn requestOn(h: *Handle, kinds: usize) *Source {
    const src = request(h.rt, kinds);
    src.owner = &h.src.obj;
    return src;
}
/// A handle's stable read source, which keeps the handle open while reachable.
fn readsOf(h: *Handle) *Source {
    const src = h.rt.newSource(3, false);
    src.owner = &h.src.obj;
    h.rt.heap.shade(&h.src.obj, &src.obj);
    return src;
}
/// Publish a request's outcome and drop the in-flight references.
fn settle(rt: *Runtime, src: *Source, kind: u32, payload: ?Value) void {
    rt.publish(src, kind, payload);
    unpin(&src.obj);
    rt.release();
}
fn settleScalar(rt: *Runtime, src: *Source, kind: u32, payload: Value) void {
    rt.publishScalar(src, kind, payload);
    unpin(&src.obj);
    rt.release();
}

// ---------------------------------------------------------------- endpoints

const SockAddr = extern union {
    any: uv.struct_sockaddr,
    in: uv.struct_sockaddr_in,
    in6: uv.struct_sockaddr_in6,
    storage: uv.struct_sockaddr_storage,
};

fn fromSockaddr(rt: *Runtime, sa: *const SockAddr) Value {
    const heap = &rt.heap;
    if (sa.any.sa_family == uv.AF_INET6) {
        const addr: *const [16]u8 = @ptrCast(&sa.in6.sin6_addr);
        return heap.array(&.{ .{ .int = 1 }, heap.bytes(addr), .{ .int = std.mem.bigToNative(u16, sa.in6.sin6_port) }, .{ .int = sa.in6.sin6_scope_id } }, 0b0010);
    }
    const addr: *const [4]u8 = @ptrCast(&sa.in.sin_addr);
    return heap.array(&.{ .{ .int = 0 }, heap.bytes(addr), .{ .int = std.mem.bigToNative(u16, sa.in.sin_port) }, .{ .int = 0 } }, 0b0010);
}

/// Validate an Endpoint record and convert it for libuv.
fn toSockaddr(rt: *Runtime, ep: Value, out: *SockAddr) Trap!void {
    const f = ep.array();
    const addr = f[1].blob();
    const port: c_int = @intCast(try range(rt, f[2].int, 65535, "port"));
    const scope = f[3].int;
    var text: [64]u8 = undefined;
    out.* = std.mem.zeroes(SockAddr);
    if (f[0].int == 0) {
        if (addr.len != 4 or scope != 0) return invalid(rt, "malformed IPv4 endpoint", .{});
        const s = std.fmt.bufPrint(text[0..63], "{d}.{d}.{d}.{d}", .{ addr[0], addr[1], addr[2], addr[3] }) catch unreachable;
        text[s.len] = 0;
        _ = uv.uv_ip4_addr(&text, port, &out.in);
    } else {
        if (addr.len != 16 or scope < 0 or scope > std.math.maxInt(u32)) return invalid(rt, "malformed IPv6 endpoint", .{});
        var n: usize = 0;
        for (0..8) |i| {
            const group = (@as(u16, addr[2 * i]) << 8) | addr[2 * i + 1];
            const s = std.fmt.bufPrint(text[n..63], "{s}{x}", .{ if (i == 0) "" else ":", group }) catch unreachable;
            n += s.len;
        }
        text[n] = 0;
        _ = uv.uv_ip6_addr(&text, port, &out.in6);
        out.in6.sin6_scope_id = @intCast(scope);
    }
}

fn parseAddress(rt: *Runtime, ip: []const u8, port: i64, out: *SockAddr) Trap!void {
    const p: c_int = @intCast(try range(rt, port, 65535, "port"));
    var text: [64]u8 = undefined;
    var host = ip;
    var scope: u32 = 0;
    const zone_at = std.mem.indexOfScalar(u8, ip, '%');
    if (zone_at) |i| {
        host = ip[0..i];
        scope = std.fmt.parseInt(u32, ip[i + 1 ..], 10) catch return invalid(rt, "IPv6 zone must be numeric: {s}", .{ip});
        for (ip[i + 1 ..]) |ch| if (ch < '0' or ch > '9') return invalid(rt, "IPv6 zone must be numeric: {s}", .{ip});
    }
    if (host.len == 0 or host.len > 62 or std.mem.indexOfScalar(u8, host, 0) != null) return invalid(rt, "not a numeric IP literal: {s}", .{ip});
    @memcpy(text[0..host.len], host);
    text[host.len] = 0;
    out.* = std.mem.zeroes(SockAddr);
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        if (uv.uv_ip6_addr(&text, p, &out.in6) != 0) return invalid(rt, "not a numeric IP literal: {s}", .{ip});
        out.in6.sin6_scope_id = scope;
    } else {
        if (zone_at != null or uv.uv_ip4_addr(&text, p, &out.in) != 0) return invalid(rt, "not a numeric IP literal: {s}", .{ip});
    }
}

// ------------------------------------------------------------------ handles

const Kind = enum { timer, stream, listener, udp, file, child, signal };

const TimerState = struct { t: *uv.uv_timer_t, active: bool = false };
const StreamState = struct {
    s: *uv.uv_stream_t,
    reads: ?*Source = null,
    credit: bool = false,
    /// The read side's final event (Eof or Error), repeated once per later read call.
    terminal: ?u32 = null,
    terminal_val: ?Value = null,
};
const ListenerState = struct { tcp: *uv.uv_tcp_t, live: bool = false, limit: usize = accept_max };
const UdpState = struct { u: *uv.uv_udp_t, live: bool = false, queued: usize = 0 };
const FileState = struct {
    fd: c_int,
    busy: bool = false,
    /// Whether a read and a write of it are sure to end soon. Not known before the first.
    prompt: ?struct { read: bool, write: bool } = null,
    queue: util.Fifo(*Handle.FileOp) = .{},
    /// Set when the file serves as a ReadStream (standard input redirected from a file):
    /// the stable read source and its credit, as for a native stream.
    reads: ?*Source = null,
    credit: bool = false,
    terminal: ?u32 = null,
    terminal_val: ?Value = null,
};
const SignalState = struct { s: *uv.uv_signal_t, signum: c_int, live: bool = false };
const ChildState = struct {
    proc: *uv.uv_process_t,
    live: bool = false,
    stdin: ?*uv.uv_pipe_t = null,
    /// stdout and stderr, or null when the child shares this process's stdio.
    pipes: ?[2]*Handle = null,
    claimed: [2]bool = .{ false, false },
    input_ended: bool = false,
};

/// A resource controller. Source-capable handles carry their event kinds.
pub const Handle = struct {
    src: Source,
    rt: *Runtime,
    closed: bool = false,
    released: bool = false,
    close_held: bool = false,
    release_error: c_int = 0,
    /// Native handles whose close callbacks are still outstanding.
    closing: u32 = 0,
    observers: util.Vec(*Source) = .{},
    prev: ?*Handle = null,
    next: ?*Handle = null,
    impl: union(Kind) { timer: TimerState, stream: StreamState, listener: ListenerState, udp: UdpState, file: FileState, child: ChildState, signal: SignalState },

    fn new(rt: *Runtime, kinds: usize) *Handle {
        const h = util.create(Handle);
        h.* = .{ .src = .{ .role = .handle }, .rt = rt, .impl = undefined };
        h.src.setKinds(kinds);
        rt.heap.track(&h.src.obj, @sizeOf(Handle));
        rt.handles_new += 1;
        h.next = rt.handles;
        if (rt.handles) |head| head.prev = h;
        rt.handles = h;
        return h;
    }
    pub fn of(v: Value) *Handle {
        return @fieldParentPtr("src", Source.of(v));
    }
    fn fromData(data: ?*anyopaque) *Handle {
        return @ptrCast(@alignCast(data.?));
    }
    fn val(h: *Handle) Value {
        return h.src.val();
    }
    fn use(h: *Handle) Trap!void {
        if (h.closed) return h.rt.trap("ClosedHandle", "operation on a closed handle", .{});
    }

    /// Synchronously refuse new submissions and start native release. Idempotent.
    pub fn close(h: *Handle) void {
        if (h.closed) return;
        h.closed = true;
        h.rt.heap.root(&h.src.obj); // a closed handle is a root until released
        h.rt.dispose(&h.src);
        if (!h.released) {
            h.close_held = true; // keep the run alive until native release
            h.rt.hold();
        }
        switch (h.impl) {
            .timer => |*t| {
                _ = uv.uv_timer_stop(t.t);
                if (t.active) {
                    t.active = false;
                    h.rt.release();
                }
                h.closeUv(t.t);
            },
            .stream => |*s| {
                if (s.credit) {
                    s.credit = false;
                    h.rt.release();
                }
                if (s.reads) |r| h.rt.dispose(r);
                _ = uv.uv_read_stop(s.s);
                h.closeUv(s.s);
            },
            .listener => |*l| {
                h.endProducer(&l.live);
                h.closeUv(l.tcp);
            },
            .udp => |*u| {
                h.endProducer(&u.live);
                _ = uv.uv_udp_recv_stop(u.u);
                h.closeUv(u.u);
            },
            .file => |*f| {
                if (f.reads) |r| h.rt.dispose(r);
                h.submit(.close_native, null, null, 0);
            },
            .child => |*c| {
                h.endProducer(&c.live);
                // Closing releases observation and unclaimed pipes; it does not signal the child.
                if (c.pipes) |pipes| for (pipes, c.claimed) |pipe, claimed| if (!claimed) pipe.close();
                h.closeStdin();
                h.closeUv(c.proc);
            },
            .signal => |*g| {
                h.endProducer(&g.live);
                h.rt.watched_signals[@intCast(g.signum)] -= 1;
                _ = uv.uv_signal_stop(g.s);
                h.closeUv(g.s);
            },
        }
    }
    fn endProducer(h: *Handle, live: *bool) void {
        if (!live.*) return;
        live.* = false;
        h.rt.release();
    }
    fn closeUv(h: *Handle, native: anytype) void {
        const generic: *uv.uv_handle_t = @ptrCast(native);
        generic.data = h;
        h.closing += 1;
        uv.uv_close(generic, onUvClosed);
    }
    fn onUvClosed(native: [*c]uv.uv_handle_t) callconv(.c) void {
        const h = fromData(native.*.data);
        freeUv(native);
        h.closing -= 1;
        if (h.closing == 0 and h.closed) h.didRelease(0);
    }
    fn didRelease(h: *Handle, err: c_int) void {
        if (h.released) return;
        h.released = true;
        h.release_error = err;
        for (h.observers.slice()) |src| h.notify(src);
        h.observers.clear();
        if (h.rt.handle_cursor == h) h.rt.handle_cursor = h.next;
        if (h.prev) |p| p.next = h.next else h.rt.handles = h.next;
        if (h.next) |n| n.prev = h.prev;
        if (h.close_held) h.rt.release();
    }
    fn notify(h: *Handle, src: *Source) void {
        if (h.release_error != 0) h.rt.publish(src, K.release_error, errorValue(h.rt, h.release_error)) else h.rt.publish(src, K.release_done, null);
    }
    fn releasedSource(h: *Handle) Value {
        const src = h.rt.newSource(2, true);
        if (h.released) h.notify(src) else {
            h.observers.push(src);
            h.rt.heap.shade(&h.src.obj, &src.obj);
        }
        return src.val();
    }

    /// GC: objects a handle refers to.
    pub fn trace(h: *Handle, gray: *util.Vec(*Obj)) void {
        for (h.observers.slice()) |src| Runtime.mark(gray, &src.obj);
        switch (h.impl) {
            .stream => |s| {
                if (s.reads) |r| Runtime.mark(gray, &r.obj);
                if (s.terminal_val) |v| Runtime.mark(gray, v.obj);
            },
            .child => |c| if (c.pipes) |pipes| for (pipes) |pipe| Runtime.mark(gray, &pipe.src.obj),
            .file => |f| {
                if (f.reads) |r| Runtime.mark(gray, &r.obj);
                if (f.terminal_val) |v| Runtime.mark(gray, v.obj);
            },
            else => {},
        }
    }
    /// GC: free a released, unreachable handle.
    pub fn destroy(h: *Handle) void {
        h.observers.deinit();
        if (h.impl == .file) h.impl.file.queue.deinit();
        util.gpa.destroy(h);
    }

    // ---- timers

    fn onTimer(t: [*c]uv.uv_timer_t) callconv(.c) void {
        const h = fromData(t.*.data);
        const state = &h.impl.timer;
        // libuv has already rearmed a repeating timer; coalesce while a tick is queued.
        const again = uv.uv_timer_get_repeat(t) > 0;
        if (h.src.kinds[K.timer_tick].q.count() == 0) h.rt.publish(&h.src, K.timer_tick, null);
        if (!again) {
            state.active = false;
            h.rt.release();
        }
    }
    fn timerAgain(h: *Handle) void {
        const state = &h.impl.timer;
        if (uv.uv_timer_get_repeat(state.t) > 0) {
            _ = uv.uv_timer_again(state.t);
            if (!state.active) {
                state.active = true;
                h.rt.hold();
            }
        } else {
            _ = uv.uv_timer_stop(state.t);
            h.endProducer(&state.active);
        }
    }

    // ---- streams

    fn newStream(rt: *Runtime, s: *uv.uv_stream_t, readable: bool) *Handle {
        const h = new(rt, 0);
        h.impl = .{ .stream = .{ .s = s } };
        s.data = h;
        if (readable) h.impl.stream.reads = readsOf(h);
        return h;
    }
    fn streamRead(h: *Handle) Trap!Value {
        try h.use();
        if (h.impl == .file) return h.fileStreamRead();
        const rt = h.rt;
        const s = &h.impl.stream;
        const reads = s.reads orelse return rt.trap("InvalidArgument", "stream is not readable", .{});
        if (reads.disposed) return rt.trap("ClosedSource", "the read source of this stream was disposed", .{});
        if (s.terminal) |kind| {
            // Reproduce the terminal result once per explicit read call.
            if (reads.kinds[kind].q.count() == 0) rt.publish(reads, kind, s.terminal_val);
        } else if (!s.credit and reads.kinds[K.stream_data].q.count() == 0) {
            s.credit = true;
            rt.hold();
            const rc = uv.uv_read_start(s.s, onAlloc, onRead);
            if (rc < 0) h.finishRead(K.stream_error, errorValue(rt, rc));
        }
        return reads.val();
    }
    fn onAlloc(native: [*c]uv.uv_handle_t, suggested: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
        _ = suggested;
        buf.* = bufOf(&fromData(native.*.data).rt.scratch);
    }
    fn onRead(native: [*c]uv.uv_stream_t, nread: isize, buf: [*c]const uv.uv_buf_t) callconv(.c) void {
        const h = fromData(native.*.data);
        const s = &h.impl.stream;
        if (nread == 0) return; // EAGAIN
        _ = uv.uv_read_stop(native); // one chunk per credit
        if (nread < 0) return h.finishRead(if (nread == uv.UV_EOF) K.stream_eof else K.stream_error, if (nread == uv.UV_EOF) null else errorValue(h.rt, nread));
        if (!s.credit) return;
        s.credit = false;
        const data: [*]const u8 = @ptrCast(buf.*.base);
        h.rt.publish(s.reads.?, K.stream_data, h.rt.heap.bytes(data[0..@intCast(nread)]));
        h.rt.release();
    }
    fn finishRead(h: *Handle, kind: u32, payload: ?Value) void {
        const s = &h.impl.stream;
        const reads = s.reads orelse return;
        if (s.terminal != null) return;
        s.terminal = kind;
        s.terminal_val = payload;
        if (payload) |v| h.rt.heap.shade(&h.src.obj, v.obj);
        if (s.credit) {
            s.credit = false;
            h.rt.publish(reads, kind, payload);
            h.rt.release();
        }
        h.rt.spend(reads, &.{ K.stream_data, if (kind == K.stream_eof) K.stream_error else K.stream_eof });
    }

    const WriteReq = struct { req: uv.uv_write_t, shutdown: uv.uv_shutdown_t, rt: *Runtime, src: *Source, blob: ?*Obj, child: ?*Handle = null };

    fn streamWrite(h: *Handle, bytes: Value) Trap!Value {
        try h.use();
        const rt = h.rt;
        if (h.impl == .file) {
            const src = requestOn(h, 2);
            h.submit(.stream_write, src, bytes.obj, 0);
            return src.val();
        }
        const w = util.create(WriteReq);
        w.* = .{ .req = undefined, .shutdown = undefined, .rt = rt, .src = requestOn(h, 2), .blob = bytes.obj };
        pin(rt, bytes.obj); // the buffer stays live until the write completes
        w.req.data = w;
        var buf = bufOf(bytes.blob());
        const src = w.src;
        const rc = uv.uv_write(&w.req, h.impl.stream.s, &buf, 1, onWrite);
        if (rc < 0) finishWrite(w, rc);
        return src.val();
    }
    fn onWrite(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
        finishWrite(@ptrCast(@alignCast(req.*.data.?)), status);
    }
    fn finishWrite(w: *WriteReq, status: c_int) void {
        if (w.blob) |b| unpin(b);
        if (status < 0) settle(w.rt, w.src, K.write_error, errorValue(w.rt, status)) else settle(w.rt, w.src, K.write_done, null);
        util.gpa.destroy(w);
    }
    fn streamShutdown(h: *Handle) Trap!Value {
        try h.use();
        const rt = h.rt;
        if (h.impl == .file) {
            // A file has no half-close: done once the writes before it are.
            const src = requestOn(h, 2);
            h.submit(.stream_shutdown, src, null, 0);
            return src.val();
        }
        const w = util.create(WriteReq);
        w.* = .{ .req = undefined, .shutdown = undefined, .rt = rt, .src = requestOn(h, 2), .blob = null };
        w.shutdown.data = w;
        const src = w.src;
        const rc = uv.uv_shutdown(&w.shutdown, h.impl.stream.s, onShutdown);
        if (rc < 0) finishShutdown(w, rc);
        return src.val();
    }
    fn onShutdown(req: [*c]uv.uv_shutdown_t, status: c_int) callconv(.c) void {
        finishShutdown(@ptrCast(@alignCast(req.*.data.?)), status);
    }
    fn finishShutdown(w: *WriteReq, status: c_int) void {
        if (status < 0) settle(w.rt, w.src, K.shutdown_error, errorValue(w.rt, status)) else settle(w.rt, w.src, K.shutdown_done, null);
        util.gpa.destroy(w);
    }

    // ---- TCP

    fn onConnection(server: [*c]uv.uv_stream_t, status: c_int) callconv(.c) void {
        const h = fromData(server.*.data);
        const rt = h.rt;
        const l = &h.impl.listener;
        if (status < 0) {
            rt.publish(&h.src, K.listener_error, errorValue(rt, status));
            rt.spend(&h.src, &.{});
            return h.endProducer(&l.live);
        }
        const client = newUv(uv.uv_tcp_t);
        _ = uv.uv_tcp_init(rt.loop, client);
        if (uv.uv_accept(server, @ptrCast(client)) != 0 or h.src.kinds[K.listener_connection].q.count() >= l.limit) {
            return uv.uv_close(@ptrCast(client), onClosedFree); // beyond the bounded queue
        }
        const peer = newStream(rt, @ptrCast(client), true);
        rt.publishHook(&h.src, K.listener_connection, peer.val(), .close_payload, null, 0);
    }

    const ConnectReq = struct { req: uv.uv_connect_t, rt: *Runtime, src: *Source, tcp: *uv.uv_tcp_t };
    fn onConnect(req: [*c]uv.uv_connect_t, status: c_int) callconv(.c) void {
        finishConnect(@ptrCast(@alignCast(req.*.data.?)), status);
    }
    fn finishConnect(c: *ConnectReq, status: c_int) void {
        const rt = c.rt;
        if (status < 0) {
            uv.uv_close(@ptrCast(c.tcp), onClosedFree);
            settle(rt, c.src, K.connect_error, errorValue(rt, status));
        } else {
            // If the request was disposed meanwhile, the hook closes the stream at once.
            const peer = newStream(rt, @ptrCast(c.tcp), true);
            rt.publishHook(c.src, K.connect_done, peer.val(), .close_payload, null, 0);
            unpin(&c.src.obj);
            rt.release();
        }
        util.gpa.destroy(c);
    }

    // ---- UDP

    fn onRecv(native: [*c]uv.uv_udp_t, nread: isize, buf: [*c]const uv.uv_buf_t, addr: [*c]const uv.struct_sockaddr, flags: c_uint) callconv(.c) void {
        const h = fromData(native.*.data);
        const rt = h.rt;
        const u = &h.impl.udp;
        if (nread < 0) {
            rt.publish(&h.src, K.udp_error, errorValue(rt, nread));
            rt.spend(&h.src, &.{});
            return h.endProducer(&u.live);
        }
        if (addr == null) return; // nothing more to read
        const n: usize = @intCast(nread);
        if (h.src.kinds[K.udp_datagram].q.count() >= udp_queue or u.queued + n > udp_bytes) {
            // Drop the datagram and count it on the single pending Overflow event.
            if (h.src.kinds[K.udp_overflow].q.peek()) |pending| pending.payload.?.int +|= 1 else rt.publishScalar(&h.src, K.udp_overflow, .{ .int = 1 });
            return;
        }
        u.queued += n;
        const data: [*]const u8 = @ptrCast(buf.*.base);
        const from = fromSockaddr(rt, @ptrCast(@alignCast(addr)));
        const datagram = rt.heap.array(&.{ from, rt.heap.bytes(data[0..n]), Value.of(flags & uv.UV_UDP_PARTIAL != 0) }, 0b011);
        rt.publishHook(&h.src, K.udp_datagram, datagram, .udp_bytes, h, n);
    }

    const SendReq = struct { req: uv.uv_udp_send_t, rt: *Runtime, src: *Source, blob: *Obj };
    fn udpSend(h: *Handle, to: Value, bytes: Value) Trap!Value {
        try h.use();
        const rt = h.rt;
        var addr: SockAddr = undefined;
        try toSockaddr(rt, to, &addr);
        const s = util.create(SendReq);
        s.* = .{ .req = undefined, .rt = rt, .src = requestOn(h, 2), .blob = bytes.obj };
        pin(rt, bytes.obj);
        s.req.data = s;
        var buf = bufOf(bytes.blob());
        const src = s.src;
        const rc = uv.uv_udp_send(&s.req, h.impl.udp.u, &buf, 1, &addr.any, onSend);
        if (rc < 0) finishSend(s, rc);
        return src.val();
    }
    fn onSend(req: [*c]uv.uv_udp_send_t, status: c_int) callconv(.c) void {
        finishSend(@ptrCast(@alignCast(req.*.data.?)), status);
    }
    fn finishSend(s: *SendReq, status: c_int) void {
        unpin(s.blob);
        if (status < 0) settle(s.rt, s.src, K.send_error, errorValue(s.rt, status)) else settle(s.rt, s.src, K.send_done, null);
        util.gpa.destroy(s);
    }

    // ---- files: operations on one file run strictly in submission order

    const FileOpKind = enum { read, write, close_request, close_native, stream_read, stream_write, stream_shutdown, stat, chmod };
    const FileOp = struct { req: uv.uv_fs_t, h: *Handle, kind: FileOpKind, src: ?*Source, blob: ?*Obj, len: usize, block: ?*value.Blob = null, buf: []u8 = &.{}, off: usize = 0, read_ms: i64 = 0, mode: i64 = 0 };

    fn submit(h: *Handle, kind: FileOpKind, src: ?*Source, blob: ?*Obj, read_len: usize) void {
        const op = util.create(FileOp);
        op.* = .{ .req = undefined, .h = h, .kind = kind, .src = src, .blob = blob, .len = read_len };
        if (blob) |b| pin(h.rt, b);
        const file = &h.impl.file;
        file.queue.push(op);
        if (!file.busy) h.pump();
    }
    fn pump(h: *Handle) void {
        const file = &h.impl.file;
        while (file.queue.peek()) |slot| {
            file.busy = true;
            // While tasks run, how to do it waits until it's known what else there is to do.
            if (h.rt.turning) return h.rt.files_due.push(h);
            const op = slot.*;
            const rc = h.startOp(op, onFs);
            if (rc == 0) return; // completes in onFs
            h.finishOp(op, rc);
        }
        file.busy = false;
    }
    /// Start the operation that `pump` put off: on a worker thread, or, if `alone`, right here. A thread
    /// lets everything else go on meanwhile, but handing it over and waking up again takes many times as
    /// long as copying 64 KB. With nothing else going on, there is nothing to gain by it.
    pub fn startDue(h: *Handle, alone: bool) void {
        const op = h.impl.file.queue.peek().?.*;
        const here = alone and h.isPrompt(op);
        const rc = h.startOp(op, if (here) null else onFs);
        if (rc != 0) {
            h.finishOp(op, rc);
            h.impl.file.busy = false;
            h.pump();
        } else if (here) onFs(&op.req);
    }
    /// Can't `op` block for long? A pipe or a terminal opened by its path can, for good, and the program
    /// couldn't even be interrupted. So can some files in /proc and /sys, which say that they are empty.
    fn isPrompt(h: *Handle, op: *const FileOp) bool {
        const file = &h.impl.file;
        if (file.prompt == null) {
            var req: uv.uv_fs_t = undefined;
            defer uv.uv_fs_req_cleanup(&req);
            file.prompt = .{ .read = false, .write = false };
            if (uv.uv_fs_fstat(h.rt.loop, &req, file.fd, null) == 0) {
                const st = req.statbuf;
                const kind = st.st_mode & 0o170000;
                const sink = kind == 0o020000 and isNull(h.rt.loop, st.st_rdev);
                const regular = kind == 0o100000;
                file.prompt = .{ .read = sink or (regular and st.st_size > 0), .write = sink or regular };
            }
        }
        return switch (op.kind) {
            .read, .stream_read => file.prompt.?.read,
            .write, .stream_write => file.prompt.?.write and @as(*value.Blob, @fieldParentPtr("obj", op.blob.?)).data().len - op.off <= fs_read_max,
            .stat, .chmod, .close_request, .close_native, .stream_shutdown => file.prompt.?.write,
        };
    }
    fn isNull(loop: *uv.uv_loop_t, device: u64) bool {
        var req: uv.uv_fs_t = undefined;
        defer uv.uv_fs_req_cleanup(&req);
        return uv.uv_fs_stat(loop, &req, "/dev/null", null) == 0 and req.statbuf.st_rdev == device;
    }
    /// Returns 0 when the operation is in flight, or done if there is no callback, and otherwise its
    /// immediate result (negative error or 1 for done).
    fn startOp(h: *Handle, op: *FileOp, done: uv.uv_fs_cb) isize {
        const loop = h.rt.loop;
        const fd = h.impl.file.fd;
        op.req.data = op;
        const rc: c_int = switch (op.kind) {
            .read, .stream_read => blk: {
                // A chunk is read to where it stays. What is read right here is otherwise copied out before
                // anything else can use the VM's own buffer.
                if (h.rt.heap.inBlock(op.len)) op.block = h.rt.heap.takeBlock();
                op.buf = if (op.block) |block| value.Heap.room(block)[0..op.len] else if (done == null and op.len <= h.rt.scratch.len) h.rt.scratch[0..op.len] else util.alloc(u8, op.len);
                var buf = bufOf(op.buf);
                break :blk uv.uv_fs_read(loop, &op.req, fd, &buf, 1, -1, done);
            },
            .write, .stream_write => blk: {
                const data = @as(*value.Blob, @fieldParentPtr("obj", op.blob.?)).data();
                if (op.off >= data.len) return 1;
                var buf = bufOf(data[op.off..]);
                break :blk uv.uv_fs_write(loop, &op.req, fd, &buf, 1, -1, done);
            },
            .close_request, .close_native => uv.uv_fs_close(loop, &op.req, fd, done),
            .stream_shutdown => return 1,
            .stat => uv.uv_fs_fstat(loop, &op.req, fd, done),
            .chmod => uv.uv_fs_fchmod(loop, &op.req, fd, @intCast(op.len), done),
        };
        return if (rc < 0) rc else 0;
    }
    fn onFs(req: [*c]uv.uv_fs_t) callconv(.c) void {
        const op: *FileOp = @ptrCast(@alignCast(req.*.data.?));
        const result: isize = uv.uv_fs_get_result(req);
        if (op.kind == .stat and result >= 0) {
            const st = req.*.statbuf;
            op.off = @intCast(st.st_size);
            op.mode = @intCast(st.st_mode);
            op.read_ms = @as(i64, @intCast(st.st_mtim.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(st.st_mtim.tv_nsec)), 1_000_000);
        }
        uv.uv_fs_req_cleanup(req);
        const h = op.h;
        if ((op.kind == .write or op.kind == .stream_write) and result > 0) {
            op.off += @intCast(result);
            const rc = h.startOp(op, onFs); // continue a partial write
            if (rc == 0) return;
            h.finishOp(op, rc);
        } else h.finishOp(op, if (result < 0) result else if (op.kind == .read or op.kind == .stream_read) result + 1 else 1);
        h.impl.file.busy = false;
        h.pump();
    }
    /// What a read got, of `len` bytes.
    fn readBytes(h: *Handle, op: *FileOp, len: usize) Value {
        const block = op.block orelse return h.rt.heap.bytes(op.buf[0..len]);
        if (!h.rt.heap.inBlock(len)) return h.rt.heap.bytes(op.buf[0..len]);
        op.block = null;
        op.buf = &.{};
        return .{ .obj = &h.rt.heap.blobIn(block, len).obj };
    }
    fn freeBuffer(h: *Handle, op: *FileOp) void {
        if (op.block) |block| return h.rt.heap.giveBlock(block);
        if (op.buf.len > 0 and op.buf.ptr != &h.rt.scratch) util.gpa.free(op.buf);
    }
    /// `result` is a negative libuv error, or positive for success (bytes read + 1 for a read).
    fn finishOp(h: *Handle, op: *FileOp, result: isize) void {
        const rt = h.rt;
        _ = h.impl.file.queue.shift();
        const failed = result < 0;
        const err = if (failed) errorValue(rt, result) else Value.unit;
        if (op.blob) |b| unpin(b);
        switch (op.kind) {
            .read => {
                if (failed) settle(rt, op.src.?, K.fs_read_error, err) else if (result == 1) settle(rt, op.src.?, K.fs_eof, null) else settle(rt, op.src.?, K.fs_data, h.readBytes(op, @intCast(result - 1)));
                h.freeBuffer(op);
            },
            .write => if (failed) settle(rt, op.src.?, K.fs_write_error, err) else settleScalar(rt, op.src.?, K.fs_written, .{ .int = @intCast(op.off) }),
            .close_request => {
                if (failed) settle(rt, op.src.?, K.fs_close_error, err) else settle(rt, op.src.?, K.fs_closed, null);
                h.didRelease(if (failed) @intCast(result) else 0);
            },
            .close_native => h.didRelease(if (failed) @intCast(result) else 0),
            .stream_read => {
                h.finishFileStreamRead(if (failed) K.stream_error else if (result == 1) K.stream_eof else K.stream_data, if (failed) err else if (result == 1) null else h.readBytes(op, @intCast(result - 1)));
                h.freeBuffer(op);
            },
            .stream_write => if (failed) settle(rt, op.src.?, K.write_error, err) else settle(rt, op.src.?, K.write_done, null),
            .stream_shutdown => settle(rt, op.src.?, K.shutdown_done, null),
            .stat => if (failed) settle(rt, op.src.?, K.stat_error, err) else {
                const info = rt.heap.array(&.{ .{ .int = @intCast(op.off) }, .{ .int = op.read_ms }, .{ .int = op.mode } }, 0);
                settle(rt, op.src.?, K.stat_done, info);
            },
            .chmod => if (failed) settle(rt, op.src.?, K.fs_error, err) else settle(rt, op.src.?, K.fs_done, null),
        }
        util.gpa.destroy(op);
    }

    /// stream.read on a file-backed ReadStream: one chunk of credit, like a native stream.
    fn fileStreamRead(h: *Handle) Trap!Value {
        const rt = h.rt;
        const f = &h.impl.file;
        const reads = f.reads orelse return rt.trap("InvalidArgument", "stream is not readable", .{});
        if (reads.disposed) return rt.trap("ClosedSource", "the read source of this stream was disposed", .{});
        if (f.terminal) |kind| {
            if (reads.kinds[kind].q.count() == 0) rt.publish(reads, kind, f.terminal_val);
        } else if (!f.credit and reads.kinds[K.stream_data].q.count() == 0) {
            f.credit = true;
            rt.hold();
            h.submit(.stream_read, null, null, chunk);
        }
        return reads.val();
    }
    fn finishFileStreamRead(h: *Handle, kind: u32, payload: ?Value) void {
        const rt = h.rt;
        const f = &h.impl.file;
        const reads = f.reads.?;
        f.credit = false;
        rt.publish(reads, kind, payload);
        if (kind != K.stream_data) {
            f.terminal = kind;
            f.terminal_val = payload;
            if (payload) |v| rt.heap.shade(&h.src.obj, v.obj);
            rt.spend(reads, &.{ K.stream_data, if (kind == K.stream_eof) K.stream_error else K.stream_eof });
        }
        rt.release();
    }

    const OpenReq = struct { req: uv.uv_fs_t, rt: *Runtime, src: *Source, path: [:0]u8 };
    fn onOpen(req: [*c]uv.uv_fs_t) callconv(.c) void {
        const o: *OpenReq = @ptrCast(@alignCast(req.*.data.?));
        const result: isize = uv.uv_fs_get_result(req);
        uv.uv_fs_req_cleanup(req);
        finishOpen(o, result);
    }
    fn finishOpen(o: *OpenReq, result: isize) void {
        const rt = o.rt;
        if (result < 0) settle(rt, o.src, K.fs_open_error, errorValue(rt, result)) else {
            const file = newFile(rt, @intCast(result));
            rt.publishHook(o.src, K.fs_opened, file.val(), .close_payload, null, 0);
            unpin(&o.src.obj);
            rt.release();
        }
        util.gpa.free(o.path);
        util.gpa.destroy(o);
    }
    fn newFile(rt: *Runtime, fd: c_int) *Handle {
        const h = new(rt, 0);
        h.impl = .{ .file = .{ .fd = fd } };
        return h;
    }

    /// An operation on a path, not on an open file.
    const PathReq = struct { req: uv.uv_fs_t, rt: *Runtime, src: *Source, path: [:0]u8 };
    fn pathOp(rt: *Runtime, op: @import("catalog.zig").NativeOp, path: []const u8) Trap!Value {
        const p = util.create(PathReq);
        p.* = .{ .req = undefined, .rt = rt, .src = undefined, .path = pathZ(rt, path) catch |err| {
            util.gpa.destroy(p);
            return err;
        } };
        p.src = request(rt, 2);
        p.req.data = p;
        const src = p.src;
        const rc = switch (op) {
            .fs_unlink => uv.uv_fs_unlink(rt.loop, &p.req, p.path.ptr, onPath),
            .fs_rmdir => uv.uv_fs_rmdir(rt.loop, &p.req, p.path.ptr, onPath),
            .fs_mkdtemp => uv.uv_fs_mkdtemp(rt.loop, &p.req, p.path.ptr, onPath),
            else => unreachable,
        };
        if (rc < 0) finishPath(p, rc, null);
        return src.val();
    }
    fn onPath(req: [*c]uv.uv_fs_t) callconv(.c) void {
        const p: *PathReq = @ptrCast(@alignCast(req.*.data.?));
        const result: isize = uv.uv_fs_get_result(req);
        const made: ?Value = if (result >= 0 and uv.uv_fs_get_type(req) == uv.UV_FS_MKDTEMP) p.rt.heap.bytes(std.mem.span(uv.uv_fs_get_path(req))) else null;
        uv.uv_fs_req_cleanup(req);
        finishPath(p, result, made);
    }
    fn finishPath(p: *PathReq, result: isize, made: ?Value) void {
        if (result < 0) settle(p.rt, p.src, K.fs_error, errorValue(p.rt, result)) else settle(p.rt, p.src, K.fs_done, made);
        util.gpa.free(p.path);
        util.gpa.destroy(p);
    }

    // ---- signals

    fn onSignal(native: [*c]uv.uv_signal_t, signum: c_int) callconv(.c) void {
        _ = signum;
        const h = fromData(native.*.data);
        // Coalesce, like timer ticks: one queued Received stands for any number.
        if (h.src.kinds[K.signal_received].q.count() == 0) h.rt.publish(&h.src, K.signal_received, null);
    }

    // ---- DNS

    const ResolveReq = struct { req: uv.uv_getaddrinfo_t, rt: *Runtime, src: *Source, port: u16 };
    fn onResolved(req: [*c]uv.uv_getaddrinfo_t, status: c_int, res: [*c]uv.struct_addrinfo) callconv(.c) void {
        const r: *ResolveReq = @ptrCast(@alignCast(req.*.data.?));
        const rt = r.rt;
        defer util.gpa.destroy(r);
        defer if (res != null) uv.uv_freeaddrinfo(res);
        if (status < 0) return settle(rt, r.src, K.resolve_error, errorValue(rt, status));
        var found: util.Vec(Value) = .{};
        defer found.deinit();
        var it: ?*uv.struct_addrinfo = res;
        while (it) |ai| : (it = ai.ai_next) {
            if (ai.ai_family != uv.AF_INET and ai.ai_family != uv.AF_INET6) continue;
            var addr: SockAddr = undefined;
            @memcpy(std.mem.asBytes(&addr)[0..@intCast(ai.ai_addrlen)], @as([*]const u8, @ptrCast(ai.ai_addr))[0..@intCast(ai.ai_addrlen)]);
            if (ai.ai_family == uv.AF_INET) addr.in.sin_port = std.mem.nativeToBig(u16, r.port) else addr.in6.sin6_port = std.mem.nativeToBig(u16, r.port);
            found.push(fromSockaddr(rt, &addr));
        }
        settle(rt, r.src, K.resolve_done, rt.heap.array(found.slice(), ~@as(u64, 0)));
    }

    // ---- processes

    fn onExit(proc: [*c]uv.uv_process_t, exit_status: i64, term_signal: c_int) callconv(.c) void {
        const h = fromData(proc.*.data);
        const rt = h.rt;
        const c = &h.impl.child;
        if (!c.live) return;
        const status = if (term_signal != 0) rt.heap.variant(1, &.{rt.heap.bytes(signalName(term_signal))}, 1) else rt.heap.variant(0, &.{.{ .int = exit_status }}, 0);
        rt.publish(&h.src, K.process_exit, status);
        rt.spend(&h.src, &.{});
        h.endProducer(&c.live);
    }
    fn closeStdin(h: *Handle) void {
        const c = &h.impl.child;
        if (c.stdin) |pipe| {
            c.stdin = null;
            h.closeUv(pipe);
        }
    }
    fn endInput(h: *Handle, bytes: Value) Trap!Value {
        try h.use();
        const rt = h.rt;
        const c = &h.impl.child;
        if (c.input_ended) return rt.trap("InputEnded", "process.end_input was already called for this child", .{});
        c.input_ended = true;
        const w = util.create(WriteReq);
        w.* = .{ .req = undefined, .shutdown = undefined, .rt = rt, .src = requestOn(h, 2), .blob = bytes.obj, .child = h };
        pin(rt, bytes.obj);
        w.req.data = w;
        w.shutdown.data = w;
        const src = w.src;
        const pipe = c.stdin orelse {
            finishInput(w, uv.UV_EPIPE);
            return src.val();
        };
        var buf = bufOf(bytes.blob());
        const rc = uv.uv_write(&w.req, @ptrCast(pipe), &buf, 1, onInputWritten);
        if (rc < 0) finishInput(w, rc);
        return src.val();
    }
    fn onInputWritten(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
        const w: *WriteReq = @ptrCast(@alignCast(req.*.data.?));
        const pipe = w.child.?.impl.child.stdin;
        if (status < 0 or pipe == null) return finishInput(w, if (status < 0) status else uv.UV_EPIPE);
        const rc = uv.uv_shutdown(&w.shutdown, @ptrCast(pipe.?), onInputShutdown);
        if (rc < 0) finishInput(w, rc);
    }
    fn onInputShutdown(req: [*c]uv.uv_shutdown_t, status: c_int) callconv(.c) void {
        finishInput(@ptrCast(@alignCast(req.*.data.?)), status);
    }
    fn finishInput(w: *WriteReq, status: c_int) void {
        unpin(w.blob.?);
        w.child.?.closeStdin();
        if (status < 0) settle(w.rt, w.src, K.input_error, errorValue(w.rt, status)) else settle(w.rt, w.src, K.input_finished, null);
        util.gpa.destroy(w);
    }
};

const signals = .{
    .{ "SIGHUP", uv.SIGHUP },   .{ "SIGINT", uv.SIGINT },   .{ "SIGQUIT", uv.SIGQUIT }, .{ "SIGABRT", uv.SIGABRT },
    .{ "SIGKILL", uv.SIGKILL }, .{ "SIGUSR1", uv.SIGUSR1 }, .{ "SIGUSR2", uv.SIGUSR2 }, .{ "SIGPIPE", uv.SIGPIPE },
    .{ "SIGALRM", uv.SIGALRM }, .{ "SIGTERM", uv.SIGTERM }, .{ "SIGCONT", uv.SIGCONT }, .{ "SIGSTOP", uv.SIGSTOP },
    .{ "SIGSEGV", uv.SIGSEGV }, .{ "SIGBUS", uv.SIGBUS },   .{ "SIGFPE", uv.SIGFPE },   .{ "SIGILL", uv.SIGILL },
};
fn signalName(num: c_int) []const u8 {
    inline for (signals) |s| if (s[1] == num) return s[0];
    return "SIGUNKNOWN";
}
fn signalNumber(name: []const u8) ?c_int {
    inline for (signals) |s| if (std.mem.eql(u8, s[0], name)) return s[1];
    return null;
}

/// UDP queue accounting when a datagram is consumed.
pub fn udpConsumed(ctx: *anyopaque, n: usize) void {
    const h: *Handle = @ptrCast(@alignCast(ctx));
    h.impl.udp.queued -= n;
}

/// Shutdown: close every handle that is still open.
pub fn closeAll(rt: *Runtime) void {
    var it = rt.handles;
    while (it) |h| {
        it = h.next;
        h.close();
    }
}

// ---------------------------------------------------------------- providers

pub fn call(rt: *Runtime, imp: *const verify.Import, a: []const Value) Trap!Value {
    const loop = rt.loop;
    switch (imp.op) {
        .handle_close => {
            Handle.of(a[0]).close();
            return .unit;
        },
        .handle_released => return Handle.of(a[0]).releasedSource(),
        .source_dispose => {
            rt.dispose(Source.of(a[0]));
            return .unit;
        },

        .timer_start => {
            const delay = try range(rt, a[0].int, timer_max, "delay");
            const repeat = try range(rt, a[1].int, timer_max, "repeat");
            const h = Handle.new(rt, 1);
            const t = newUv(uv.uv_timer_t);
            _ = uv.uv_timer_init(loop, t);
            t.data = h;
            h.impl = .{ .timer = .{ .t = t, .active = true } };
            _ = uv.uv_timer_start(t, Handle.onTimer, delay, repeat);
            rt.hold();
            return h.val();
        },
        .timer_set_repeat => {
            const h = Handle.of(a[0]);
            try h.use();
            uv.uv_timer_set_repeat(h.impl.timer.t, try range(rt, a[1].int, timer_max, "repeat"));
            return .unit;
        },
        .timer_again => {
            const h = Handle.of(a[0]);
            try h.use();
            h.timerAgain();
            return .unit;
        },

        .endpoint_parse => {
            var addr: SockAddr = undefined;
            try parseAddress(rt, a[0].blob(), a[1].int, &addr);
            return fromSockaddr(rt, &addr);
        },
        .endpoint_equal => return Value.of(value.equal(rt.prog.catalog.endpoint_t, a[0], a[1])),

        .tcp_listen => {
            var addr: SockAddr = undefined;
            try parseAddress(rt, a[0].blob(), a[1].int, &addr);
            const backlog = try range(rt, a[2].int, timer_max, "backlog");
            const h = Handle.new(rt, 3);
            const tcp = newUv(uv.uv_tcp_t);
            _ = uv.uv_tcp_init(loop, tcp);
            tcp.data = h;
            h.impl = .{ .listener = .{ .tcp = tcp, .limit = @max(1, @min(backlog, accept_max)) } };
            var rc = uv.uv_tcp_bind(tcp, &addr.any, 0);
            if (rc == 0) rc = uv.uv_listen(@ptrCast(tcp), @intCast(@max(1, backlog)), Handle.onConnection);
            var bound: SockAddr = undefined;
            var len: c_int = @sizeOf(SockAddr);
            if (rc == 0) rc = uv.uv_tcp_getsockname(tcp, &bound.any, &len);
            if (rc < 0) {
                rt.publish(&h.src, K.listener_error, errorValue(rt, rc));
                rt.spend(&h.src, &.{});
            } else {
                h.impl.listener.live = true;
                rt.hold();
                const port = if (bound.any.sa_family == uv.AF_INET6) bound.in6.sin6_port else bound.in.sin_port;
                rt.publishScalar(&h.src, K.listener_ready, .{ .int = std.mem.bigToNative(u16, port) });
                rt.spend(&h.src, &.{K.listener_ready});
            }
            return h.val();
        },
        .tcp_connect => {
            var addr: SockAddr = undefined;
            try toSockaddr(rt, a[0], &addr);
            const c = util.create(Handle.ConnectReq);
            c.* = .{ .req = undefined, .rt = rt, .src = request(rt, 2), .tcp = newUv(uv.uv_tcp_t) };
            _ = uv.uv_tcp_init(loop, c.tcp);
            c.req.data = c;
            const src = c.src;
            const rc = uv.uv_tcp_connect(&c.req, c.tcp, &addr.any, Handle.onConnect);
            if (rc < 0) Handle.finishConnect(c, rc);
            return src.val();
        },
        .stream_read => return Handle.of(a[0]).streamRead(),
        .stream_write => return Handle.of(a[0]).streamWrite(a[1]),
        .stream_shutdown => return Handle.of(a[0]).streamShutdown(),

        .udp_bind => {
            var addr: SockAddr = undefined;
            try toSockaddr(rt, a[0], &addr);
            const u = newUv(uv.uv_udp_t);
            _ = uv.uv_udp_init(loop, u);
            const rc = uv.uv_udp_bind(u, &addr.any, 0);
            if (rc < 0) {
                uv.uv_close(@ptrCast(u), onClosedFree);
                return rt.trap(errName(rc), "{s}", .{std.mem.span(uv.uv_strerror(rc))});
            }
            const h = Handle.new(rt, 3);
            u.data = h;
            h.impl = .{ .udp = .{ .u = u, .live = true } };
            _ = uv.uv_udp_recv_start(u, Handle.onAlloc, Handle.onRecv);
            rt.hold();
            return h.val();
        },
        .udp_local => {
            const h = Handle.of(a[0]);
            try h.use();
            var addr: SockAddr = undefined;
            var len: c_int = @sizeOf(SockAddr);
            const rc = uv.uv_udp_getsockname(h.impl.udp.u, &addr.any, &len);
            if (rc < 0) return rt.trap(errName(rc), "{s}", .{std.mem.span(uv.uv_strerror(rc))});
            return fromSockaddr(rt, &addr);
        },
        .udp_send => return Handle.of(a[0]).udpSend(a[1], a[2]),

        .fs_open => {
            const flags: c_int = switch (a[1].int) {
                0 => uv.UV_FS_O_RDONLY,
                1 => uv.UV_FS_O_WRONLY | uv.UV_FS_O_CREAT | uv.UV_FS_O_TRUNC,
                else => uv.UV_FS_O_WRONLY | uv.UV_FS_O_CREAT | uv.UV_FS_O_APPEND,
            };
            const path = try pathZ(rt, a[0].blob());
            const o = util.create(Handle.OpenReq);
            o.* = .{ .req = undefined, .rt = rt, .src = request(rt, 2), .path = path };
            o.req.data = o;
            const src = o.src;
            const rc = uv.uv_fs_open(loop, &o.req, o.path.ptr, flags, 0o666, Handle.onOpen);
            if (rc < 0) Handle.finishOpen(o, rc);
            return src.val();
        },
        .fs_stdout => {
            // An independently closeable duplicate; its file offset is shared with descriptor 1.
            const fd = std.c.dup(1);
            if (fd < 0) return rt.trap("EBADF", "cannot duplicate standard output", .{});
            return Handle.newFile(rt, fd).val();
        },
        .fs_read => {
            const h = Handle.of(a[0]);
            try h.use();
            const n = try range(rt, a[1].int, fs_read_max, "read length");
            if (n == 0) return invalid(rt, "read length must be positive", .{});
            const src = requestOn(h, 3);
            h.submit(.read, src, null, n);
            return src.val();
        },
        .fs_write_all => {
            const h = Handle.of(a[0]);
            try h.use();
            const src = requestOn(h, 2);
            h.submit(.write, src, a[1].obj, 0);
            return src.val();
        },
        .fs_close => {
            const h = Handle.of(a[0]);
            try h.use();
            h.closed = true; // consume access; the close is observed on its own request
            rt.heap.root(&h.src.obj);
            h.close_held = true;
            rt.hold();
            const src = requestOn(h, 2);
            h.submit(.close_request, src, null, 0);
            return src.val();
        },

        .fs_reader, .fs_writer => {
            // The same handle, seen as a stream: its reads take one chunk of
            // credit at a time and its writes complete whole, in order with
            // the file's other operations.
            const h = Handle.of(a[0]);
            try h.use();
            if (imp.op == .fs_reader and h.impl.file.reads == null) h.impl.file.reads = readsOf(h);
            return h.val();
        },

        .process_spawn => return spawn(rt, a[0].blob(), a[1].array(), false),
        .process_spawn_inherit => return spawn(rt, a[0].blob(), a[1].array(), true),
        .process_signal_number => {
            const n = signalNumber(a[0].blob()) orelse return rt.heap.none();
            return rt.heap.some(.{ .int = n }, false);
        },
        .signal_watch => {
            const signum = signalNumber(a[0].blob()) orelse return invalid(rt, "unknown signal {s}", .{a[0].blob()});
            if (signum == uv.SIGKILL or signum == uv.SIGSTOP) return invalid(rt, "{s} cannot be watched", .{a[0].blob()});
            const g = newUv(uv.uv_signal_t);
            _ = uv.uv_signal_init(loop, g);
            const rc = uv.uv_signal_start(g, Handle.onSignal, signum);
            if (rc < 0) {
                uv.uv_close(@ptrCast(g), onClosedFree);
                return rt.trap(errName(rc), "{s}", .{std.mem.span(uv.uv_strerror(rc))});
            }
            // A watched signal no longer stops the runtime: the program decides.
            const h = Handle.new(rt, 1);
            g.data = h;
            h.impl = .{ .signal = .{ .s = g, .signum = signum, .live = true } };
            rt.watched_signals[@intCast(signum)] += 1;
            rt.hold();
            return h.val();
        },
        .dns_resolve => {
            const port = try range(rt, a[1].int, 65535, "port");
            const host_z = util.dupeZ(util.gpa, a[0].blob());
            defer util.gpa.free(host_z);
            if (std.mem.indexOfScalar(u8, a[0].blob(), 0) != null) return invalid(rt, "host name cannot contain NUL", .{});
            const r = util.create(Handle.ResolveReq);
            r.* = .{ .req = undefined, .rt = rt, .src = request(rt, 2), .port = @intCast(port) };
            r.req.data = r;
            var hints = std.mem.zeroes(uv.struct_addrinfo);
            hints.ai_family = uv.AF_UNSPEC;
            hints.ai_socktype = uv.SOCK_STREAM;
            const src = r.src;
            const rc = uv.uv_getaddrinfo(loop, &r.req, Handle.onResolved, host_z.ptr, null, &hints);
            if (rc < 0) Handle.onResolved(&r.req, rc, null);
            return src.val();
        },
        .fs_stat => {
            const h = Handle.of(a[0]);
            try h.use();
            const src = requestOn(h, 2);
            h.submit(.stat, src, null, 0);
            return src.val();
        },
        .fs_chmod => {
            const h = Handle.of(a[0]);
            try h.use();
            const mode = try range(rt, a[1].int, 0o7777, "mode");
            const src = requestOn(h, 2);
            h.submit(.chmod, src, null, mode);
            return src.val();
        },
        .fs_unlink, .fs_rmdir, .fs_mkdtemp => return Handle.pathOp(rt, imp.op, a[0].blob()),
        .process_kill => {
            const h = Handle.of(a[0]);
            try h.use();
            const sig = signalNumber(a[1].blob()) orelse return invalid(rt, "unknown signal {s}", .{a[1].blob()});
            if (!h.impl.child.live) return .unit; // already exited or never started
            const rc = uv.uv_process_kill(h.impl.child.proc, sig);
            if (rc < 0 and rc != uv.UV_ESRCH) return rt.trap(errName(rc), "{s}", .{std.mem.span(uv.uv_strerror(rc))});
            return .unit;
        },
        .process_stdout, .process_stderr => {
            const h = Handle.of(a[0]);
            try h.use();
            const i: usize = @intFromBool(imp.op == .process_stderr);
            const pipes = h.impl.child.pipes orelse return invalid(rt, "the child shares this process's standard streams", .{});
            h.impl.child.claimed[i] = true; // the guest now owns closing this pipe
            return pipes[i].val();
        },
        .process_end_input => return Handle.of(a[0]).endInput(a[1]),
        .process_cwd, .process_exepath, .os_tmpdir => {
            var buf: [4096]u8 = undefined;
            var len: usize = buf.len;
            const rc = switch (imp.op) {
                .process_cwd => uv.uv_cwd(&buf, &len),
                .process_exepath => uv.uv_exepath(&buf, &len),
                else => uv.uv_os_tmpdir(&buf, &len),
            };
            if (rc < 0) return rt.trap(errName(rc), "{s}", .{std.mem.span(uv.uv_strerror(rc))});
            return rt.heap.bytes(buf[0..len]);
        },
        .io_stdin, .io_stdout, .io_stderr => {
            const fd: usize = switch (imp.op) {
                .io_stdin => 0,
                .io_stdout => 1,
                else => 2,
            };
            if (rt.stdio[fd] == null) rt.stdio[fd] = try openStdio(rt, @intCast(fd));
            return rt.stdio[fd].?.val();
        },

        else => unreachable, // core operations are handled in corelib.zig
    }
}

/// A stream over a duplicate of standard descriptor `fd`, so closing it leaves
/// the descriptor itself open. Terminals and pipes (and sockets) are libuv
/// streams, whose reads can be abandoned at exit; anything else (a regular
/// file, /dev/null) goes through the ordered file queue.
fn openStdio(rt: *Runtime, fd: c_int) Trap!*Handle {
    const readable = fd == 0;
    const copy = std.c.dup(fd);
    if (copy < 0) return rt.trap("EBADF", "standard descriptor {d} is not open", .{fd});
    switch (uv.uv_guess_handle(copy)) {
        uv.UV_TTY => {
            const t = newUv(uv.uv_tty_t);
            if (uv.uv_tty_init(rt.loop, t, copy, @intFromBool(readable)) == 0) return Handle.newStream(rt, @ptrCast(t), readable);
            freeUv(t);
        },
        uv.UV_NAMED_PIPE, uv.UV_TCP => {
            const p = newUv(uv.uv_pipe_t);
            _ = uv.uv_pipe_init(rt.loop, p, 0);
            if (uv.uv_pipe_open(p, copy) == 0) return Handle.newStream(rt, @ptrCast(p), readable);
            uv.uv_close(@ptrCast(p), onClosedFree);
        },
        else => {},
    }
    const h = Handle.newFile(rt, copy);
    if (readable) h.impl.file.reads = readsOf(h);
    return h;
}

/// A path for libuv, which ends one at a NUL: with one inside, it would name another file.
fn pathZ(rt: *Runtime, path: []const u8) Trap![:0]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return invalid(rt, "a path cannot contain NUL", .{});
    return util.dupeZ(util.gpa, path);
}

fn spawn(rt: *Runtime, exe: []const u8, args: []const Value, inherit: bool) Trap!Value {
    var arena_state = std.heap.ArenaAllocator.init(util.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (args) |arg| if (std.mem.indexOfScalar(u8, arg.blob(), 0) != null) return invalid(rt, "arguments cannot contain NUL", .{});
    if (std.mem.indexOfScalar(u8, exe, 0) != null) return invalid(rt, "executable path cannot contain NUL", .{});

    const argv = arena.alloc([*c]u8, args.len + 2) catch util.oom();
    argv[0] = util.dupeZ(arena, exe).ptr;
    for (args, 1..) |arg, i| argv[i] = util.dupeZ(arena, arg.blob()).ptr;
    argv[args.len + 1] = null;

    const h = Handle.new(rt, 2);
    const proc = newUv(uv.uv_process_t);
    proc.data = h;
    var stdio: [3]uv.uv_stdio_container_t = undefined;
    h.impl = .{ .child = .{ .proc = proc } };
    const c = &h.impl.child;
    if (inherit) {
        for (&stdio, 0..) |*slot, i| {
            slot.* = std.mem.zeroes(uv.uv_stdio_container_t);
            slot.flags = uv.UV_INHERIT_FD;
            slot.data.fd = @intCast(i);
        }
    } else {
        var pipes: [3]*uv.uv_pipe_t = undefined;
        for (&pipes, &stdio, 0..) |*pipe, *slot, i| {
            pipe.* = newUv(uv.uv_pipe_t);
            _ = uv.uv_pipe_init(rt.loop, pipe.*, 0);
            slot.* = std.mem.zeroes(uv.uv_stdio_container_t);
            slot.flags = @intCast(uv.UV_CREATE_PIPE | (if (i == 0) uv.UV_READABLE_PIPE else uv.UV_WRITABLE_PIPE));
            slot.data.stream = @ptrCast(pipe.*);
        }
        c.stdin = pipes[0];
        c.pipes = .{ Handle.newStream(rt, @ptrCast(pipes[1]), true), Handle.newStream(rt, @ptrCast(pipes[2]), true) };
    }

    var options = std.mem.zeroes(uv.uv_process_options_t);
    options.file = argv[0];
    options.args = argv.ptr;
    options.exit_cb = Handle.onExit;
    options.stdio_count = 3;
    options.stdio = &stdio;
    const rc = uv.uv_spawn(rt.loop, proc, &options);
    if (rc < 0) {
        rt.publish(&h.src, K.process_error, errorValue(rt, rc));
        rt.spend(&h.src, &.{});
    } else {
        c.live = true;
        rt.hold();
    }
    return h.val();
}
