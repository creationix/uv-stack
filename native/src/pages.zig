//! Where small objects live: 64 KB pages of equal cells, with the collector's
//! marks in the page's header rather than in the objects.
//!
//! A page has two bitmaps, with a bit for each 16 bytes, set where a marked
//! cell begins. Marks stay set when a collection ends: what it found is old,
//! and what has been allocated since is not marked. A minor collection adds to
//! them. A major one starts over in the other bitmap, and until it ends the
//! first still says which cells are in use. Nothing ever visits a dead object:
//! a cell that is not marked is free once its page has been swept.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");

pub const granule = 16;
pub const small_max = 256;
const page_size = 64 * 1024;
const chunk_pages = 16;
/// How many pages make up 2 MB, and how many there are before they come that way.
const large_pages = 32;
const large_after = 64;
const words = page_size / granule / 64;
pub const classes = small_max / granule + 1;

/// Which bitmap marks go to.
var marking: u1 = 0;
/// What a large object, which has its mark in its header, has there when it is
/// marked: 1 or 2. A new one has 0.
pub fn epoch() u2 {
    return @as(u2, marking) + 1;
}

pub const Page = struct {
    bits: [2][words]u64 = @splat(@splat(0)),
    /// The next page of its class with free cells, or the next free page.
    next: ?*Page = null,
    cell: u32 = 0,
    /// How many cells are marked in each bitmap.
    marks: [2]u32 = @splat(0),

    const first = std.mem.alignForward(usize, @sizeOf(Page), granule);

    pub fn of(ptr: *const anyopaque) *Page {
        return @ptrFromInt(@intFromPtr(ptr) & ~@as(usize, page_size - 1));
    }
    fn get(bitmap: *const [words]u64, offset: usize) bool {
        const i = offset / granule;
        return bitmap[i / 64] >> @intCast(i % 64) & 1 != 0;
    }
    /// Where the first marked cell from `offset` on begins, or `to`.
    fn nextMarked(bitmap: *const [words]u64, offset: usize, to: usize) usize {
        if (offset >= to) return to;
        const from = offset / granule;
        var i = from / 64;
        var word = bitmap[i] & @as(u64, std.math.maxInt(u64)) << @intCast(from % 64);
        while (word == 0) {
            i += 1;
            if (i * 64 * granule >= to) return to;
            word = bitmap[i];
        }
        return @min(to, (i * 64 + @ctz(word)) * granule);
    }
    /// One past the last whole cell.
    fn end(p: *const Page) usize {
        return first + (page_size - first) / p.cell * p.cell;
    }
};

pub fn marked(ptr: *const anyopaque) bool {
    const p = Page.of(ptr);
    return Page.get(&p.bits[marking], @intFromPtr(ptr) & (page_size - 1));
}
/// Mark the cell at `ptr`. False if it was marked already.
pub fn mark(ptr: *const anyopaque) bool {
    const p = Page.of(ptr);
    const i = (@intFromPtr(ptr) & (page_size - 1)) / granule;
    const word = &p.bits[marking][i / 64];
    const bit = @as(u64, 1) << @intCast(i % 64);
    if (word.* & bit != 0) return false;
    word.* |= bit;
    p.marks[marking] += 1;
    return true;
}

pub const Pages = struct {
    /// Free cells in a row, for each class: allocation takes the first.
    runs: [classes]Run = @splat(.{}),
    /// Swept pages of each class that have free cells and no run yet.
    avail: [classes]?*Page = @splat(null),
    /// Which bitmap says what is in use.
    used: u1 = 0,
    /// Every page that has a class; the first `unswept` still wait for the sweep.
    all: util.Vec(*Page) = .{},
    unswept: usize = 0,
    /// Pages with nothing in them, for any class.
    free: ?*Page = null,
    /// Overwrite free cells when a page is swept, to catch a use after free.
    poison: bool = false,

    pub const Run = struct { at: usize = 0, end: usize = 0, page_end: usize = 0 };

    /// How many granules a cell for `size` bytes has.
    pub inline fn classOf(size: usize) usize {
        return (size + granule - 1) / granule;
    }
    pub inline fn alloc(h: *Pages, size: usize) [*]align(granule) u8 {
        const class = classOf(size);
        const run = &h.runs[class];
        const at = run.at;
        if (at == run.end) return h.refill(class);
        run.at = at + class * granule;
        return @ptrFromInt(at);
    }
    fn refill(h: *Pages, class: usize) [*]align(granule) u8 {
        @branchHint(.cold);
        const run = &h.runs[class];
        const cell = class * granule;
        while (true) {
            // The next run in the page the last one was in.
            if (run.end < run.page_end) {
                const page = Page.of(@ptrFromInt(run.end));
                const live = &page.bits[h.used];
                const base = @intFromPtr(page);
                var at = run.end - base;
                const end = run.page_end - base;
                while (at < end and Page.get(live, at)) at += cell;
                run.at = base + at;
                run.end = base + Page.nextMarked(live, at, end);
                if (run.at < run.end) {
                    defer run.at += cell;
                    return @ptrFromInt(run.at);
                }
            }
            const page = h.take(class);
            const base = @intFromPtr(page);
            run.* = .{ .at = base + Page.first, .end = base + Page.first, .page_end = base + page.end() };
        }
    }
    /// A page of `class` with a free cell.
    fn take(h: *Pages, class: usize) *Page {
        while (true) {
            if (h.avail[class]) |page| {
                h.avail[class] = page.next;
                return page;
            }
            if (h.free) |page| {
                h.free = page.next;
                page.cell = @intCast(class * granule);
                h.all.push(page);
                // Not to be swept again: the first `unswept` are what is left.
                return page;
            }
            if (h.unswept > 0) h.sweep(1) else h.grow();
        }
    }
    fn grow(h: *Pages) void {
        // A heap that has grown gets memory in the size that Linux can map at once: that
        // takes fewer faults, and finding an object takes fewer walks of its tables.
        const large = builtin.os.tag == .linux and h.all.len() >= large_after;
        const count: usize = if (large) large_pages else chunk_pages;
        const size = count * page_size;
        // Not `alloc`, which would fill it.
        const chunk = util.gpa.rawAlloc(size, .fromByteUnits(if (large) size else page_size), @returnAddress()) orelse util.oom();
        if (large) _ = std.c.madvise(@ptrCast(@alignCast(chunk)), size, std.c.MADV.HUGEPAGE);
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            const page: *Page = @ptrCast(@alignCast(chunk + i * page_size));
            page.* = .{ .next = h.free };
            h.free = page;
        }
    }

    /// Forget every mark: a major collection begins.
    pub fn restart(h: *Pages) void {
        std.debug.assert(h.unswept == 0);
        marking = ~marking;
    }
    /// Marking has ended: what is not marked is free, once swept.
    pub fn finish(h: *Pages) void {
        std.debug.assert(h.unswept == 0);
        h.used = marking;
        h.runs = @splat(.{});
        h.avail = @splat(null);
        h.unswept = h.all.len();
    }
    /// Sort up to `budget` pages by whether they are empty, full or neither.
    pub fn sweep(h: *Pages, budget: usize) void {
        for (0..@min(budget, h.unswept)) |_| {
            h.unswept -= 1;
            const page = h.all.slice()[h.unswept];
            if (page.marks[~marking] > 0) {
                page.bits[~marking] = @splat(0);
                page.marks[~marking] = 0;
            }
            const marks = page.marks[marking];
            if (h.poison) {
                var at: usize = Page.first;
                while (at < page.end()) : (at += page.cell) {
                    if (!Page.get(&page.bits[marking], at)) @memset(@as([*]u8, @ptrFromInt(@intFromPtr(page) + at))[0..page.cell], 0xaa);
                }
            }
            if (marks == 0) {
                // What takes its place in the list has been swept, or is new.
                _ = h.all.list.swapRemove(h.unswept);
                page.next = h.free;
                h.free = page;
            } else if (marks * page.cell < page.end() - Page.first) {
                const class = page.cell / granule;
                page.next = h.avail[class];
                h.avail[class] = page;
            }
        }
    }

    /// Call `each` with every marked cell.
    pub fn forMarked(h: *Pages, ctx: anytype, comptime each: fn (@TypeOf(ctx), *anyopaque) void) void {
        for (h.all.slice()) |page| {
            var at: usize = Page.first;
            while (at < page.end()) : (at += page.cell) {
                if (Page.get(&page.bits[marking], at)) each(ctx, @ptrFromInt(@intFromPtr(page) + at));
            }
        }
    }
};

test "cells survive a collection when marked and come back when not" {
    var h: Pages = .{ .used = marking };
    var kept: util.Vec([*]u8) = .{};
    defer kept.deinit();
    var rng = std.Random.DefaultPrng.init(1);
    for (0..9) |round| {
        const old = kept.len();
        // Fill cells of every class, keep a fifth of them.
        for (0..30_000) |_| {
            const size = rng.random().intRangeAtMost(usize, 9, small_max);
            const cell = h.alloc(size);
            @memset(cell[0..size], @truncate(size));
            cell[1] = @truncate(round);
            if (rng.random().uintLessThan(u8, 5) == 0) kept.push(cell);
        }
        const major = round % 3 == 2;
        if (major) {
            // Drop half of what was kept.
            kept.list.shrinkRetainingCapacity(kept.len() / 2);
            h.restart();
        }
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(util.gpa);
        for (kept.slice(), 0..) |cell, i| {
            // Nothing else was given a kept cell.
            const got = seen.getOrPut(util.gpa, @intFromPtr(cell)) catch util.oom();
            try std.testing.expect(!got.found_existing);
            try std.testing.expect(cell[0] == cell[2] and cell[0] == cell[8]);
            // Only a major collection forgets what is old.
            try std.testing.expectEqual(!major and i < old, marked(cell));
            try std.testing.expectEqual(!major and i < old, !mark(cell));
            try std.testing.expect(marked(cell));
        }
        h.finish();
        h.sweep(if (round % 2 == 0) std.math.maxInt(usize) else 3);
        h.sweep(std.math.maxInt(usize));
    }
}
