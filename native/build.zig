const std = @import("std");

/// Builds the native UVStack VM (`uvstack-vm`) with libuv compiled from source.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;
    const strip = b.option(bool, "strip", "Omit debug information (for distributed runtimes)") orelse false;

    // The VM for a page, with files in memory and nothing else (src/wasm.zig): always the smallest one,
    // which is compiler/uvstack.wasm.
    const wasm = b.addExecutable(.{ .name = "uvstack", .root_module = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
        .optimize = .ReleaseSmall,
        .link_libc = true,
        .strip = true,
        .stack_protector = false,
        .imports = &.{.{ .name = "uv", .module = b.createModule(.{ .root_source_file = b.path("src/uv_wasm.zig") }) }},
    }) });
    wasm.entry = .disabled;
    wasm.wasi_exec_model = .reactor; // functions to call, and no `main`
    wasm.rdynamic = true;
    wasm.stack_size = 4 << 20;
    b.step("wasm", "Build the VM for WebAssembly").dependOn(&b.addInstallArtifact(wasm, .{}).step);

    const uv_dep = b.dependency("libuv", .{});
    const uv_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .strip = strip });
    uv_mod.addIncludePath(uv_dep.path("include"));
    uv_mod.addIncludePath(uv_dep.path("src"));

    var flags: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    const gpa = b.allocator;
    files.appendSlice(gpa, &common_sources) catch @panic("OOM");
    flags.appendSlice(gpa, &.{ "-std=gnu99", "-fno-sanitize=undefined" }) catch @panic("OOM");
    switch (os) {
        .linux => {
            files.appendSlice(gpa, &(unix_sources ++ linux_sources)) catch @panic("OOM");
            flags.appendSlice(gpa, &.{ "-D_GNU_SOURCE", "-D_POSIX_C_SOURCE=200112" }) catch @panic("OOM");
        },
        .macos => {
            files.appendSlice(gpa, &(unix_sources ++ darwin_sources)) catch @panic("OOM");
            flags.appendSlice(gpa, &.{ "-D_DARWIN_UNLIMITED_SELECT=1", "-D_DARWIN_USE_64_BIT_INODE=1" }) catch @panic("OOM");
        },
        else => @panic("uvstack-vm currently builds for Linux and macOS"),
    }
    uv_mod.addCSourceFiles(.{ .root = uv_dep.path("."), .files = files.items, .flags = flags.items });
    const uv_lib = b.addLibrary(.{ .name = "uv", .linkage = .static, .root_module = uv_mod });

    // Zig bindings generated from uv.h.
    const uv_h = b.addTranslateC(.{ .root_source_file = uv_dep.path("include/uv.h"), .target = target, .optimize = optimize });
    uv_h.addIncludePath(uv_dep.path("include"));

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
        .imports = &.{.{ .name = "uv", .module = uv_h.createModule() }},
    });
    root.linkLibrary(uv_lib);
    const exe = b.addExecutable(.{ .name = "uvstack-vm", .root_module = root });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run a .uvsb module").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const common_sources = [_][]const u8{
    "src/fs-poll.c", "src/idna.c",      "src/inet.c",                   "src/random.c",
    "src/strscpy.c", "src/strtok.c",    "src/thread-common.c",          "src/threadpool.c",
    "src/timer.c",   "src/uv-common.c", "src/uv-data-getter-setters.c", "src/version.c",
};
const unix_sources = [_][]const u8{
    "src/unix/async.c",       "src/unix/core.c",        "src/unix/dl.c",           "src/unix/fs.c",
    "src/unix/getaddrinfo.c", "src/unix/getnameinfo.c", "src/unix/loop-watcher.c", "src/unix/loop.c",
    "src/unix/pipe.c",        "src/unix/poll.c",        "src/unix/process.c",      "src/unix/random-devurandom.c",
    "src/unix/signal.c",      "src/unix/stream.c",      "src/unix/tcp.c",          "src/unix/thread.c",
    "src/unix/tty.c",         "src/unix/udp.c",
};
const linux_sources = [_][]const u8{
    "src/unix/linux.c",            "src/unix/procfs-exepath.c",      "src/unix/proctitle.c",
    "src/unix/random-getrandom.c", "src/unix/random-sysctl-linux.c",
};
const darwin_sources = [_][]const u8{
    "src/unix/bsd-ifaddrs.c", "src/unix/darwin-proctitle.c", "src/unix/darwin.c",            "src/unix/fsevents.c",
    "src/unix/kqueue.c",      "src/unix/proctitle.c",        "src/unix/random-getentropy.c",
};
