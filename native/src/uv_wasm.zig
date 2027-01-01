//! What the scheduler uses of libuv, where there is none: in WebAssembly (see wasm.zig). Nothing there
//! happens by itself, so the loop is over as soon as it has no idle handle to call.
pub const uv_loop_t = struct { idle: ?*uv_idle_t = null };
pub const uv_idle_t = struct { data: ?*anyopaque = null, loop: *uv_loop_t = undefined, call: *const fn ([*c]uv_idle_t) callconv(.c) void = undefined };
pub const uv_timer_t = struct { data: ?*anyopaque = null };

pub fn uv_idle_init(loop: *uv_loop_t, h: *uv_idle_t) c_int {
    h.* = .{ .loop = loop };
    return 0;
}
pub fn uv_idle_start(h: *uv_idle_t, call: *const fn ([*c]uv_idle_t) callconv(.c) void) c_int {
    h.call = call;
    h.loop.idle = h;
    return 0;
}
pub fn uv_idle_stop(h: *uv_idle_t) c_int {
    h.loop.idle = null;
    return 0;
}
/// The one timer is for a program that has gone quiet, which can't happen here.
pub fn uv_timer_init(_: *uv_loop_t, h: *uv_timer_t) c_int {
    h.* = .{};
    return 0;
}
pub fn uv_timer_start(_: *uv_timer_t, _: *const fn ([*c]uv_timer_t) callconv(.c) void, _: u64, _: u64) c_int {
    return 0;
}
pub fn uv_unref(_: *anyopaque) void {}
pub fn uv_close(h: *anyopaque, _: ?*anyopaque) void {
    _ = h;
}
/// There is no clock. Slices of a collection end by what they have done, not by how long they took.
pub fn uv_hrtime() u64 {
    return 0;
}
pub fn run(loop: *uv_loop_t) void {
    while (loop.idle) |h| h.call(h);
}
