//! The VM as a WebAssembly module, for a page to run a program like the compiler: it loads and verifies
//! a module, and runs it with arguments and files (host_wasm.zig). It imports nothing. An instance is
//! for one run, as what a run allocates is never given back.
const std = @import("std");
const uv = @import("uv");
const util = @import("util.zig");
const types = @import("types.zig");
const module = @import("module.zig");
const cat = @import("catalog.zig");
const verify = @import("verify.zig");
const vm = @import("vm.zig");
const host = @import("host_wasm.zig");

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, _: ?usize) noreturn {
        host.writeLine(2, message);
        @trap();
    }
}.panic);

var args: util.Vec([]const u8) = .{};

/// Room for `n` bytes, which the instance keeps.
export fn room(n: usize) [*]u8 {
    return util.alloc(u8, @max(1, n)).ptr;
}
export fn arg(text: [*]const u8, len: usize) void {
    args.push(text[0..len]);
}
export fn put(name: [*]const u8, name_len: usize, held: [*]const u8, len: usize) void {
    const file = host.make(name[0..name_len]);
    file.data.clear();
    file.data.pushSlice(held[0..len]);
}

var found: []const u8 = "";
/// Look up a file, and say whether there is one: `data` and `size` are then what it holds.
export fn get(name: [*]const u8, name_len: usize) bool {
    found = (host.find(name[0..name_len]) orelse return false).data.slice();
    return true;
}
/// The same of standard output (1) or error (2).
export fn printed(fd: usize) void {
    found = host.output[fd - 1].data.slice();
}
export fn data() [*]const u8 {
    return found.ptr;
}
export fn size() usize {
    return found.len;
}

var store: types.Store = undefined;
var catalog: cat.Catalog = undefined;
var mod: module.Module = undefined;
var program: verify.Program = undefined;
var loop: uv.uv_loop_t = .{};

/// Verify the module to run. Returns 0, or the plain runtime's status for one that is refused. What this
/// leaves in memory is all that there is to it, so a page can keep that, and start each run from it.
export fn load(bytes: [*]const u8, len: usize) u8 {
    store = types.Store.init();
    catalog = cat.Catalog.init(&store);
    mod = module.decode(bytes[0..len]) catch return invalid("invalid module");
    program = verify.verify(&mod, &store, &catalog) catch return invalid("verification failed");
    return 0;
}
/// Run it. Returns its status, as the plain runtime does.
export fn run() u8 {
    const rt = util.create(vm.Runtime);
    rt.init(&program, &loop, args.slice(), false, true);
    rt.start();
    uv.run(&loop);
    for (rt.diagnostics.slice()) |line| host.writeLine(2, line);
    if (rt.exit_code) |code| return code;
    if (rt.failure) |f| {
        host.writeLine(2, util.fmt("{s}: {s}", .{ f.code, f.message }));
        return 70;
    }
    return 0;
}
fn invalid(what: []const u8) u8 {
    host.writeLine(2, util.fmt("{s}: {s}", .{ what, util.diag }));
    return 126;
}
