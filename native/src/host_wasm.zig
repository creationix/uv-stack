//! The host of the WebAssembly build: files in memory, which the page puts there and takes away
//! again, and nothing else. It is for programs that turn files into files, as the compiler does.
//! Every operation is done when it is submitted. Any other one traps.
const std = @import("std");
const util = @import("util.zig");
const value = @import("value.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const K = @import("catalog.zig").K;
const Value = value.Value;
const Obj = value.Obj;
const Runtime = vm.Runtime;
const Source = vm.Source;
const Trap = vm.Trap;

const read_max = 1 << 20; // as in host.zig

pub const File = struct { name: []const u8, data: util.Vec(u8) = .{} };
pub var files: util.Vec(*File) = .{};
/// What goes to standard output and to standard error.
pub var output: [2]File = .{ .{ .name = "stdout" }, .{ .name = "stderr" } };

pub fn find(name: []const u8) ?*File {
    for (files.slice()) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}
pub fn make(name: []const u8) *File {
    const f = find(name) orelse blk: {
        const made = util.create(File);
        made.* = .{ .name = util.dupe(u8, name) };
        files.push(made);
        break :blk made;
    };
    return f;
}

pub fn writeLine(fd: c_int, text: []const u8) void {
    const out = &output[@intCast(fd - 1)].data;
    out.pushSlice(text);
    out.push('\n');
}

/// An open file: the only kind of handle.
pub const Handle = struct {
    src: Source,
    rt: *Runtime,
    file: *File,
    at: usize = 0,
    closed: bool = false,
    prev: ?*Handle = null,
    next: ?*Handle = null,

    fn open(rt: *Runtime, file: *File) *Handle {
        const h = util.create(Handle);
        h.* = .{ .src = .{ .role = .handle }, .rt = rt, .file = file };
        h.src.setKinds(0);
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
    fn use(h: *Handle) Trap!void {
        if (h.closed) return h.rt.trap("ClosedHandle", "operation on a closed handle", .{});
    }
    pub fn close(h: *Handle) void {
        if (h.closed) return;
        h.closed = true;
        h.rt.dispose(&h.src);
        if (h.rt.handle_cursor == h) h.rt.handle_cursor = h.next;
        if (h.prev) |p| p.next = h.next else h.rt.handles = h.next;
        if (h.next) |n| n.prev = h.prev;
    }
    pub fn startDue(_: *Handle, _: bool) void {}
    pub fn trace(_: *Handle, _: *util.Vec(*Obj)) void {}
    pub fn destroy(h: *Handle) void {
        util.gpa.destroy(h);
    }
};

pub fn udpConsumed(_: *anyopaque, _: usize) void {}
pub fn closeAll(rt: *Runtime) void {
    while (rt.handles) |h| h.close();
}

/// A request that is done already.
fn done(rt: *Runtime, kinds: usize, kind: u32, payload: ?Value) Value {
    const src = rt.newSource(kinds, true);
    rt.publish(src, kind, payload);
    return src.val();
}

pub fn call(rt: *Runtime, imp: *const verify.Import, a: []const Value) Trap!Value {
    switch (imp.op) {
        .handle_close => {
            Handle.of(a[0]).close();
            return .unit;
        },
        .source_dispose => {
            rt.dispose(Source.of(a[0]));
            return .unit;
        },
        .fs_open => {
            const name = a[0].blob();
            const reads = a[1].int == 0;
            if (reads and find(name) == null) return done(rt, 2, K.fs_open_error, rt.heap.errorValue("ENOENT", "no such file or directory", -2));
            const file = make(name);
            if (a[1].int == 1) file.data.clear();
            return done(rt, 2, K.fs_opened, Handle.open(rt, file).src.val());
        },
        .fs_stdout => return Handle.open(rt, &output[0]).src.val(),
        .fs_read => {
            const h = Handle.of(a[0]);
            try h.use();
            if (a[1].int <= 0 or a[1].int > read_max) return rt.trap("InvalidArgument", "read length {d} is out of range", .{a[1].int});
            const rest = h.file.data.slice()[@min(h.at, h.file.data.len())..];
            if (rest.len == 0) return done(rt, 3, K.fs_eof, null);
            const n = @min(rest.len, @as(usize, @intCast(a[1].int)));
            h.at += n;
            return done(rt, 3, K.fs_data, rt.heap.bytes(rest[0..n]));
        },
        .fs_write_all => {
            const h = Handle.of(a[0]);
            try h.use();
            const data = a[1].blob();
            h.file.data.pushSlice(data);
            const src = rt.newSource(2, true);
            rt.publishScalar(src, K.fs_written, .{ .int = @intCast(data.len) });
            return src.val();
        },
        .fs_stat => {
            const h = Handle.of(a[0]);
            try h.use();
            return done(rt, 2, K.stat_done, rt.heap.array(&.{ .{ .int = @intCast(h.file.data.len()) }, .{ .int = 0 }, .{ .int = 0o100644 } }, 0));
        },
        .fs_chmod => { // a file here has no permissions, and who takes it away gives it some
            try Handle.of(a[0]).use();
            return done(rt, 2, K.fs_done, null);
        },
        else => return rt.trap("ENOSYS", "{s} is not available here", .{imp.key}),
    }
}
