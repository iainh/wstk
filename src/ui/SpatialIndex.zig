//! Rectangles placed anywhere, such as a folder's icons, found by the
//! area they meet in time that grows with what is found rather than
//! with how many there are. As Qt's icon view keeps its items in a tree
//! of regions, this keeps them in a grid of buckets about the size of an
//! item, each listing the rectangles that meet it.
//!
//! Build it again when the rectangles move; building is O(n).

const std = @import("std");
const wings = @import("wings.zig");
const Allocator = std.mem.Allocator;
const Rect = wings.Rect;

const SpatialIndex = @This();

rects: []Rect = &.{},
cell_w: i32 = 1,
cell_h: i32 = 1,
/// The grid's top left corner, and its size in buckets.
x0: i32 = 0,
y0: i32 = 0,
cols: usize = 0,
rows: usize = 0,
/// Bucket `b`'s rectangles are `items[starts[b]..starts[b + 1]]`.
starts: []u32 = &.{},
items: []u32 = &.{},

pub const empty: SpatialIndex = .{};

/// Indexes `rects` (copied) in buckets `cell_w` by `cell_h`, or larger
/// when the rectangles lie far apart. Buckets about twice an item's size
/// find the fewest.
pub fn build(gpa: Allocator, rects: []const Rect, cell_w: i32, cell_h: i32) Allocator.Error!SpatialIndex {
    var s: SpatialIndex = .{ .cell_w = @max(1, cell_w), .cell_h = @max(1, cell_h) };
    s.rects = try gpa.dupe(Rect, rects);
    errdefer gpa.free(s.rects);
    if (rects.len == 0) {
        s.starts = try gpa.alloc(u32, 1);
        s.starts[0] = 0;
        return s;
    }
    var x1: i32 = std.math.minInt(i32);
    var y1: i32 = std.math.minInt(i32);
    s.x0 = std.math.maxInt(i32);
    s.y0 = std.math.maxInt(i32);
    for (rects) |r| {
        s.x0 = @min(s.x0, r.x);
        s.y0 = @min(s.y0, r.y);
        x1 = @max(x1, r.x + @max(r.w, 1));
        y1 = @max(y1, r.y + @max(r.h, 1));
    }
    // No more buckets than a few for each rectangle, however far apart
    // they lie.
    while (true) {
        s.cols = @intCast(@divTrunc(x1 - s.x0 + s.cell_w - 1, s.cell_w));
        s.rows = @intCast(@divTrunc(y1 - s.y0 + s.cell_h - 1, s.cell_h));
        if (s.cols * s.rows <= 4 * rects.len + 64) break;
        if (s.cols >= s.rows) s.cell_w *= 2 else s.cell_h *= 2;
    }
    s.starts = try gpa.alloc(u32, s.cols * s.rows + 1);
    errdefer gpa.free(s.starts);
    @memset(s.starts, 0);
    // Count each bucket's rectangles, then place them after the counts
    // of the buckets before.
    for (rects) |r| {
        const k = s.span(r);
        for (k.r0..k.r1 + 1) |row| for (k.c0..k.c1 + 1) |col| {
            s.starts[row * s.cols + col + 1] += 1;
        };
    }
    for (1..s.starts.len) |b| s.starts[b] += s.starts[b - 1];
    s.items = try gpa.alloc(u32, s.starts[s.starts.len - 1]);
    const fill = try gpa.dupe(u32, s.starts[0 .. s.starts.len - 1]);
    defer gpa.free(fill);
    for (rects, 0..) |r, i| {
        const k = s.span(r);
        for (k.r0..k.r1 + 1) |row| for (k.c0..k.c1 + 1) |col| {
            const b = row * s.cols + col;
            s.items[fill[b]] = @intCast(i);
            fill[b] += 1;
        };
    }
    return s;
}

pub fn deinit(s: *SpatialIndex, gpa: Allocator) void {
    gpa.free(s.rects);
    gpa.free(s.starts);
    gpa.free(s.items);
    s.* = undefined;
}

/// The buckets a rectangle meets, clamped to the grid.
const Span = struct { c0: usize, c1: usize, r0: usize, r1: usize };

fn span(s: *const SpatialIndex, r: Rect) Span {
    const cols: i32 = @intCast(s.cols);
    const rows: i32 = @intCast(s.rows);
    const cx = struct {
        fn at(v: i32, origin: i32, size: i32, n: i32) usize {
            return @intCast(std.math.clamp(@divFloor(v - origin, size), 0, n - 1));
        }
    }.at;
    return .{
        .c0 = cx(r.x, s.x0, s.cell_w, cols),
        .c1 = cx(r.x + @max(r.w, 1) - 1, s.x0, s.cell_w, cols),
        .r0 = cx(r.y, s.y0, s.cell_h, rows),
        .r1 = cx(r.y + @max(r.h, 1) - 1, s.y0, s.cell_h, rows),
    };
}

fn meets(a: Rect, b: Rect) bool {
    return a.x < b.x + @max(b.w, 1) and b.x < a.x + @max(a.w, 1) and
        a.y < b.y + @max(b.h, 1) and b.y < a.y + @max(a.h, 1);
}

/// Appends the indices of the rectangles that meet `area` to `out`, in
/// the order they were given, each once.
pub fn query(s: *const SpatialIndex, gpa: Allocator, area: Rect, out: *std.ArrayList(u32)) Allocator.Error!void {
    if (s.rects.len == 0) return;
    const start = out.items.len;
    const q = s.span(area);
    for (q.r0..q.r1 + 1) |row| for (q.c0..q.c1 + 1) |col| {
        const b = row * s.cols + col;
        for (s.items[s.starts[b]..s.starts[b + 1]]) |i| {
            const r = s.rects[i];
            if (!meets(r, area)) continue;
            // A rectangle in several buckets the area meets is listed
            // from the first of them only.
            const k = s.span(r);
            if (col != @max(k.c0, q.c0) or row != @max(k.r0, q.r0)) continue;
            try out.append(gpa, i);
        }
    };
    std.mem.sortUnstable(u32, out.items[start..], {}, std.sort.asc(u32));
}

const testing = std.testing;

test "finds what meets an area, once each and in order, as a plain search does" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    var rects: [500]Rect = undefined;
    for (&rects, 0..) |*r, i| {
        // Most like icons, a few wide like list rows, some far off and
        // some with no size; some left of and above the origin.
        r.* = .{
            .x = rand.intRangeAtMost(i32, -300, 2000),
            .y = rand.intRangeAtMost(i32, -300, 3000),
            .w = if (i % 50 == 0) 1500 else rand.intRangeAtMost(i32, 0, 120),
            .h = rand.intRangeAtMost(i32, 0, 90),
        };
        if (i % 97 == 0) r.y = 400_000;
    }
    var s = try build(gpa, &rects, 160, 120);
    defer s.deinit(gpa);
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(gpa);
    var want: std.ArrayList(u32) = .empty;
    defer want.deinit(gpa);
    for (0..300) |_| {
        const area: Rect = .{
            .x = rand.intRangeAtMost(i32, -500, 2200),
            .y = rand.intRangeAtMost(i32, -500, 3200),
            .w = rand.intRangeAtMost(i32, 0, 900),
            .h = rand.intRangeAtMost(i32, 0, 900),
        };
        got.clearRetainingCapacity();
        want.clearRetainingCapacity();
        try s.query(gpa, area, &got);
        for (rects, 0..) |r, i| if (meets(r, area)) try want.append(gpa, @intCast(i));
        try testing.expectEqualSlices(u32, want.items, got.items);
    }
}

test "rectangles that touch an area's edge do not meet it" {
    const gpa = testing.allocator;
    // Two cells side by side on a bucket's edge.
    const rects = [_]Rect{ .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ .x = 100, .y = 0, .w = 100, .h = 100 } };
    var s = try build(gpa, &rects, 100, 100);
    defer s.deinit(gpa);
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(gpa);
    try s.query(gpa, .{ .x = 100, .y = 50, .w = 10, .h = 10 }, &got);
    try testing.expectEqualSlices(u32, &.{1}, got.items);
    got.clearRetainingCapacity();
    try s.query(gpa, .{ .x = 99, .y = 99, .w = 2, .h = 2 }, &got);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, got.items);
}
