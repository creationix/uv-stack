//! Packed executables: a runtime with modules appended.
//!
//!   [runtime executable][payload][trailer]
//!
//! trailer (16 bytes): payload length (u64 LE), then the magic "UVSTKPK1".
//! payload: "UVPK", format (u8 = 1), flags (u8, bit 0 = multicall,
//!   bit 1 = also the plain runtime),
//!   entry count (u16 LE), manifest length (u32 LE), the manifest (JSON, for
//!   tools; the runtime does not read it), then per entry: name length
//!   (u16 LE), name, module length (u32 LE), module (UVSB).
//!
//! compiler/uvstack.uvs writes this layout; the two must agree.
const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const util = @import("util.zig");
const catalog = @import("catalog.zig");

pub const trailer_magic = "UVSTKPK1";
pub const format = 1;

/// SHA-256 of the canonical catalog text: every line trimmed, comments and
/// blank lines dropped, joined with "\n".
const catalog_hash = blk: {
    @setEvalBranchQuota(10_000_000);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var first = true;
    var lines = std.mem.splitScalar(u8, catalog.text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!first) h.update("\n");
        h.update(line);
        first = false;
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    break :blk std.fmt.bytesToHex(digest, .lower);
};

const target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.abi);

/// Compatibility information, embedded so a packer can read it from the
/// runtime's bytes without running it: the marker, then JSON, then NUL.
pub const info_marker = "UVSTACK-RUNTIME ";
pub const info_json = "{\"format\":" ++ std.fmt.comptimePrint("{d}", .{format}) ++ ",\"uvsb\":\"0.5\",\"catalog\":\"" ++ catalog_hash ++ "\",\"target\":\"" ++ target ++ "\"}";
pub export const uvstack_runtime_info: [info_marker.len + info_json.len + 1:0]u8 = (info_marker ++ info_json ++ "\x00").*;

pub const Entry = struct { name: []const u8, module: []const u8 };
pub const Archive = struct {
    multicall: bool,
    /// It is also the plain runtime, under the name uvstack-vm or with --vm.
    with_vm: bool,
    entries: []Entry,

    pub fn find(a: Archive, name: []const u8) ?Entry {
        for (a.entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }
};

pub const Error = error{ NoArchive, Corrupt };

/// Read the archive appended to this executable, if it has one.
pub fn loadSelf(loop: *uv.uv_loop_t, argv0: []const u8) Error!Archive {
    var path_buf: [4096]u8 = undefined;
    var len: usize = path_buf.len;
    const path: [:0]const u8 = if (uv.uv_exepath(&path_buf, &len) == 0)
        path_buf[0..len :0]
    else if (std.mem.indexOfScalar(u8, argv0, '/') != null)
        util.dupeZ(util.gpa, argv0)
    else
        return error.NoArchive;

    var req: uv.uv_fs_t = undefined;
    const fd = uv.uv_fs_open(loop, &req, path.ptr, uv.UV_FS_O_RDONLY, 0, null);
    uv.uv_fs_req_cleanup(&req);
    if (fd < 0) return error.NoArchive;
    defer {
        _ = uv.uv_fs_close(loop, &req, fd, null);
        uv.uv_fs_req_cleanup(&req);
    }
    if (uv.uv_fs_fstat(loop, &req, fd, null) < 0) return error.NoArchive;
    const size = req.statbuf.st_size;
    uv.uv_fs_req_cleanup(&req);
    if (size < 16) return error.NoArchive;

    var trailer: [16]u8 = undefined;
    if (!readAt(loop, fd, &trailer, size - 16)) return error.NoArchive;
    if (!std.mem.eql(u8, trailer[8..], trailer_magic)) return error.NoArchive;
    const payload_len = std.mem.readInt(u64, trailer[0..8], .little);
    if (payload_len > size - 16) return error.Corrupt;
    const payload = util.alloc(u8, @intCast(payload_len));
    if (!readAt(loop, fd, payload, size - 16 - payload_len)) return error.Corrupt;
    return parse(payload);
}

fn readAt(loop: *uv.uv_loop_t, fd: c_int, out: []u8, offset: u64) bool {
    var req: uv.uv_fs_t = undefined;
    var off: usize = 0;
    while (off < out.len) {
        var buf = uv.uv_buf_init(out[off..].ptr, @intCast(out.len - off));
        const n = uv.uv_fs_read(loop, &req, fd, &buf, 1, @intCast(offset + off), null);
        uv.uv_fs_req_cleanup(&req);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

pub fn parse(p: []const u8) Error!Archive {
    var r: Reader = .{ .data = p };
    if (!std.mem.eql(u8, try r.take(4), "UVPK")) return error.Corrupt;
    if ((try r.take(1))[0] != format) return error.Corrupt;
    const flags = (try r.take(1))[0];
    const count = try r.int(u16);
    _ = try r.take(try r.int(u32)); // manifest
    const entries = util.alloc(Entry, count);
    for (entries) |*e| {
        e.name = try r.take(try r.int(u16));
        e.module = try r.take(try r.int(u32));
    }
    if (r.pos != p.len or count == 0) return error.Corrupt;
    return .{ .multicall = flags & 1 != 0, .with_vm = flags & 2 != 0, .entries = entries };
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.data.len - r.pos) return error.Corrupt;
        defer r.pos += n;
        return r.data[r.pos..][0..n];
    }
    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};
