//! Small shared helpers: allocation that aborts on OOM, a growable vector,
//! and the diagnostic slot used by the loader and verifier.
const std = @import("std");

pub const gpa = std.heap.c_allocator;

pub fn oom() noreturn {
    @panic("out of memory");
}
pub fn create(comptime T: type) *T {
    return gpa.create(T) catch oom();
}
pub fn alloc(comptime T: type, n: usize) []T {
    return gpa.alloc(T, n) catch oom();
}
pub fn dupe(comptime T: type, s: []const T) []T {
    return gpa.dupe(T, s) catch oom();
}
pub fn fmt(comptime f: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(gpa, f, args) catch oom();
}

/// Growable array that aborts on allocation failure.
pub fn Vec(comptime T: type) type {
    return struct {
        list: std.ArrayList(T) = .empty,
        const Self = @This();

        pub fn push(self: *Self, item: T) void {
            self.list.append(gpa, item) catch oom();
        }
        pub fn pushSlice(self: *Self, items: []const T) void {
            self.list.appendSlice(gpa, items) catch oom();
        }
        pub fn pop(self: *Self) ?T {
            return self.list.pop();
        }
        pub fn slice(self: *const Self) []T {
            return self.list.items;
        }
        pub fn len(self: *const Self) usize {
            return self.list.items.len;
        }
        pub fn clear(self: *Self) void {
            self.list.clearRetainingCapacity();
        }
        pub fn deinit(self: *Self) void {
            self.list.deinit(gpa);
        }
        pub fn toOwned(self: *Self) []T {
            return self.list.toOwnedSlice(gpa) catch oom();
        }
    };
}

/// FIFO queue with amortized O(1) push and shift.
pub fn Fifo(comptime T: type) type {
    return struct {
        vec: Vec(T) = .{},
        head: usize = 0,
        const Self = @This();

        pub fn push(self: *Self, item: T) void {
            self.vec.push(item);
        }
        pub fn count(self: *const Self) usize {
            return self.vec.len() - self.head;
        }
        pub fn items(self: *const Self) []T {
            return self.vec.slice()[self.head..];
        }
        pub fn peek(self: *const Self) ?*T {
            return if (self.count() == 0) null else &self.vec.slice()[self.head];
        }
        pub fn shift(self: *Self) ?T {
            if (self.count() == 0) return null;
            const item = self.vec.slice()[self.head];
            self.head += 1;
            if (self.head == self.vec.len()) {
                self.vec.clear();
                self.head = 0;
            } else if (self.head >= 64 and self.head * 2 >= self.vec.len()) {
                const rest = self.vec.slice()[self.head..];
                std.mem.copyForwards(T, self.vec.slice()[0..rest.len], rest);
                self.vec.list.shrinkRetainingCapacity(rest.len);
                self.head = 0;
            }
            return item;
        }
        pub fn clear(self: *Self) void {
            self.vec.clear();
            self.head = 0;
        }
        pub fn deinit(self: *Self) void {
            self.vec.deinit();
        }
    };
}

/// Message of the most recent load or verification failure.
pub var diag: []const u8 = "";

pub const Invalid = error{Invalid};

pub fn invalid(comptime f: []const u8, args: anytype) Invalid {
    diag = fmt(f, args);
    return error.Invalid;
}

/// Copy `s` into a new zero-terminated buffer.
pub fn dupeZ(allocator: std.mem.Allocator, s: []const u8) [:0]u8 {
    const out = allocator.allocSentinel(u8, s.len, 0) catch oom();
    @memcpy(out, s);
    return out;
}
