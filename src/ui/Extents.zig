//! The heights of a long list's rows, for finding a row by where it is
//! and where a row is in O(log n), as GTK's list views do with their
//! tree of tiles. Rows not yet measured count as the estimate: the
//! first row measured sets it for them all, and rows added later take
//! the mean of those measured so far.
//!
//! A Fenwick tree holds the sums: `tree[i]` is the sum of the heights
//! of the `i & -i` rows ending at row `i` (counting from 1).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Extents = @This();

tree: std.ArrayList(i32) = .empty,
heights: std.ArrayList(i32) = .empty,
/// Which rows have been measured.
known: std.DynamicBitSetUnmanaged = .{},
/// The height of a row not yet measured.
estimate: i32,
measured_sum: i64 = 0,
measured_n: usize = 0,

/// No rows, each `estimate` tall until measured.
pub fn init(estimate: i32) Extents {
    return .{ .estimate = estimate };
}

pub fn deinit(e: *Extents, gpa: Allocator) void {
    e.tree.deinit(gpa);
    e.heights.deinit(gpa);
    e.known.deinit(gpa);
    e.* = undefined;
}

pub fn len(e: *const Extents) usize {
    return e.heights.items.len;
}

/// Keeps the first `n` rows, or adds rows to make `n`, each the
/// estimate's height. O(n) when `n` changes.
pub fn resize(e: *Extents, gpa: Allocator, n: usize) Allocator.Error!void {
    const old = e.len();
    if (n == old) return;
    try e.heights.resize(gpa, n);
    try e.tree.resize(gpa, n);
    try e.known.resize(gpa, n, false);
    if (n > old) {
        @memset(e.heights.items[old..], e.estimate);
    } else {
        e.measured_sum = 0;
        e.measured_n = 0;
        var it = e.known.iterator(.{});
        while (it.next()) |i| {
            e.measured_sum += e.heights.items[i];
            e.measured_n += 1;
        }
        if (e.measured_n > 0) e.estimate = @intCast(@divTrunc(e.measured_sum, @as(i64, @intCast(e.measured_n))));
    }
    e.rebuild();
}

/// Row `i` is `h` tall. O(log n), except that the first row measured
/// sets the estimate for every other row, in O(n).
pub fn set(e: *Extents, i: usize, h: i32) void {
    const first = e.measured_n == 0;
    if (!e.known.isSet(i)) {
        e.known.set(i);
        e.measured_n += 1;
    } else e.measured_sum -= e.heights.items[i];
    e.measured_sum += h;
    e.estimate = @intCast(@divTrunc(e.measured_sum, @as(i64, @intCast(e.measured_n))));
    if (first) {
        e.heights.items[i] = h;
        for (e.heights.items, 0..) |*v, j| if (!e.known.isSet(j)) {
            v.* = h;
        };
        return e.rebuild();
    }
    const d = h - e.heights.items[i];
    if (d == 0) return;
    e.heights.items[i] = h;
    var k = i + 1;
    while (k <= e.len()) : (k += k & (~k + 1)) e.tree.items[k - 1] += d;
}

pub fn height(e: *const Extents, i: usize) i32 {
    return e.heights.items[i];
}

/// Whether row `i` has been measured.
pub fn measured(e: *const Extents, i: usize) bool {
    return e.known.isSet(i);
}

/// Where row `i` starts: the sum of the rows before it. `i` may be
/// `len()`, for the end.
pub fn offsetOf(e: *const Extents, i: usize) i32 {
    var sum: i32 = 0;
    var k = i;
    while (k > 0) : (k &= k - 1) sum += e.tree.items[k - 1];
    return sum;
}

pub fn total(e: *const Extents) i32 {
    return e.offsetOf(e.len());
}

/// The row at `y`: the last whose start is not below it, so the first
/// row above 0 and the last beyond the end. 0 when there are none.
pub fn indexAt(e: *const Extents, y: i32) usize {
    const n = e.len();
    if (n == 0 or y < 0) return 0;
    var pos: usize = 0;
    var rest = y;
    var mask = std.math.floorPowerOfTwo(usize, n);
    while (mask > 0) : (mask >>= 1) {
        const next = pos + mask;
        if (next <= n and e.tree.items[next - 1] <= rest) {
            pos = next;
            rest -= e.tree.items[next - 1];
        }
    }
    return @min(pos, n - 1);
}

/// Forgets every row's measure, as when the rows are laid out at a new
/// width; they keep their heights as estimates until measured again.
pub fn forget(e: *Extents) void {
    e.known.unsetAll();
    e.measured_sum = 0;
    e.measured_n = 0;
}

fn rebuild(e: *Extents) void {
    const t = e.tree.items;
    @memcpy(t, e.heights.items);
    for (1..t.len + 1) |k| {
        const up = k + (k & (~k + 1));
        if (up <= t.len) t[up - 1] += t[k - 1];
    }
}

const testing = std.testing;

test "rows of mixed heights are found by where they are" {
    const gpa = testing.allocator;
    var e: Extents = .init(10);
    defer e.deinit(gpa);
    try e.resize(gpa, 5);
    for ([_]i32{ 10, 30, 5, 0, 20 }, 0..) |h, i| e.set(i, h);
    try testing.expectEqual(65, e.total());
    try testing.expectEqual(40, e.offsetOf(2));
    try testing.expectEqual(45, e.offsetOf(4));
    // Each row's first pixel is its own and its last the row's before
    // the next; the empty row 3 is never found.
    for ([_][2]i32{ .{ -5, 0 }, .{ 0, 0 }, .{ 9, 0 }, .{ 10, 1 }, .{ 39, 1 }, .{ 40, 2 }, .{ 44, 2 }, .{ 45, 4 }, .{ 64, 4 }, .{ 500, 4 } }) |c| {
        try testing.expectEqual(@as(usize, @intCast(c[1])), e.indexAt(c[0]));
    }
}

test "unmeasured rows take the first measure, and later rows the mean" {
    const gpa = testing.allocator;
    var e: Extents = .init(20);
    defer e.deinit(gpa);
    try e.resize(gpa, 100);
    try testing.expectEqual(2000, e.total());
    e.set(3, 40);
    try testing.expectEqual(4000, e.total());
    e.set(4, 10);
    // The rest keep 40; only rows added from now take the mean, 25.
    try testing.expectEqual(40 * 99 + 10, e.total());
    try e.resize(gpa, 102);
    try testing.expectEqual(40 * 99 + 10 + 2 * 25, e.total());
    // Dropping a measured row leaves the mean to the rest.
    try e.resize(gpa, 4);
    try testing.expectEqual(40, e.estimate);
}

test "sums match a plain prefix sum through random changes" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var e: Extents = .init(17);
    defer e.deinit(gpa);
    var model: std.ArrayList(i32) = .empty;
    defer model.deinit(gpa);
    for (0..400) |_| {
        if (rand.uintLessThan(u8, 10) == 0) {
            // Grow or shrink to a size that is not a power of two.
            const n = rand.uintLessThan(usize, 300) + 1;
            try e.resize(gpa, n);
            const old = model.items.len;
            try model.resize(gpa, n);
            for (model.items[@min(old, n)..]) |*v| v.* = e.estimate;
        }
        if (model.items.len == 0) continue;
        const i = rand.uintLessThan(usize, model.items.len);
        const h = rand.intRangeAtMost(i32, 0, 60);
        const first = e.measured_n == 0;
        e.set(i, h);
        if (first) {
            for (model.items, 0..) |*v, j| if (!e.measured(j)) {
                v.* = h;
            };
        }
        model.items[i] = h;
        var sum: i32 = 0;
        for (model.items, 0..) |v, j| {
            try testing.expectEqual(sum, e.offsetOf(j));
            sum += v;
        }
        try testing.expectEqual(sum, e.total());
        // A point in each row finds it, unless the row is empty.
        const y = rand.intRangeLessThan(i32, 0, sum + 1);
        const got = e.indexAt(y);
        var at: usize = 0;
        var acc: i32 = 0;
        for (model.items, 0..) |v, j| {
            if (acc + v > y) {
                at = j;
                break;
            }
            acc += v;
        } else at = model.items.len - 1;
        try testing.expectEqual(at, got);
    }
}
