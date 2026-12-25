//! Finds which parts of a window changed since a buffer was painted, so
//! that only those are painted again.
//!
//! The window is painted twice through one `Canvas` that has a `Tiles`.
//! The first pass draws nothing: it records, for each square tile, a hash
//! of every drawing that touches it, in order. The tiles whose hashes
//! differ from those of the buffer to paint are its changed parts, and
//! the second pass draws only inside them.
//!
//! This holds because what a drawing leaves on a pixel depends only on
//! the drawing itself and on what was on that pixel before it. A hash is
//! over the drawings' arguments, so it never depends on the pixels. The
//! exception is a program that reads a pixel to choose its new colour
//! (see `Canvas.get`): what it draws is known only in the second pass, so
//! those tiles are always painted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("font.zig").Canvas;
const Clip = Canvas.Clip;
const Image = @import("raster/image.zig").Image;

const Tiles = @This();

/// A tile's side in device pixels.
pub const size = 64;

/// The hash of a tile whose drawings are not known: it equals none.
pub const unknown: u64 = 0;

/// More parts than this are joined along each row of tiles: each drawing
/// is tried against every part.
const max_parts = 32;

gpa: Allocator,
width: i32 = 0,
height: i32 = 0,
cols: usize = 0,
/// The first pass is under way.
recording: bool = false,
/// The program changed pixels itself (see `Paint.raw`), so no tile's hash
/// says what is on it.
raw: bool = false,
/// Each tile's hash from the first pass, and from the second.
drawn: std.ArrayList(u64) = .empty,
painted: std.ArrayList(u64) = .empty,
/// The tiles with pixels the program read in the first pass, when they
/// were not there.
read: std.ArrayList(bool) = .empty,
/// What the second pass draws in, in device pixels.
parts: std.ArrayList(Clip) = .empty,
/// The hashes of the pictures drawn this frame. Each is retained, so
/// another made during the frame is not at its address.
images: std.AutoHashMapUnmanaged(*Image, u64) = .empty,

pub fn deinit(t: *Tiles) void {
    t.drawn.deinit(t.gpa);
    t.painted.deinit(t.gpa);
    t.read.deinit(t.gpa);
    t.parts.deinit(t.gpa);
    t.releaseImages();
    t.images.deinit(t.gpa);
    t.* = undefined;
}

/// Starts the first pass, for `width` x `height` device pixels. `layout`
/// is what else decides where drawings land, such as the scale.
pub fn record(t: *Tiles, width: i32, height: i32, layout: anytype) Allocator.Error!void {
    t.width = width;
    t.height = height;
    t.cols = @intCast(@divTrunc(width + size - 1, size));
    const n = t.cols * @as(usize, @intCast(@divTrunc(height + size - 1, size)));
    try t.drawn.resize(t.gpa, n);
    try t.painted.resize(t.gpa, n);
    try t.read.resize(t.gpa, n);
    const seed = t.hash(.{ width, height, layout });
    @memset(t.drawn.items, seed);
    @memset(t.painted.items, seed);
    @memset(t.read.items, false);
    t.recording = true;
    t.raw = false;
}

/// Ends the first pass and sets `parts` to where the frame differs from
/// `held`, the hashes of what a buffer holds. The second pass draws there.
pub fn compare(t: *Tiles, held: []const u64) Allocator.Error!void {
    t.recording = false;
    for (t.drawn.items, t.read.items) |*v, read| {
        if (t.raw or read) v.* = unknown;
    }
    try t.changes(held, t.drawn.items, &t.parts);
}

/// Ends the second pass: `held` becomes the hashes of what the buffer
/// holds now.
pub fn finish(t: *const Tiles, held: []u64) void {
    if (t.raw) return @memset(held, unknown);
    for (t.parts.items) |p| {
        var y = p.y0;
        while (y < p.y1) : (y += size) {
            var x = p.x0;
            while (x < p.x1) : (x += size) {
                // Not the first pass's: a clock may have ticked between.
                const i = t.at(x, y);
                held[i] = t.painted.items[i];
            }
        }
    }
}

/// Ends the frame.
pub fn releaseImages(t: *Tiles) void {
    var it = t.images.keyIterator();
    while (it.next()) |img| img.*.release();
    t.images.clearRetainingCapacity();
}

/// Sets `out` to the rectangles of the tiles whose hashes differ from
/// `old` to `new`; all of them when `old` is of another size.
pub fn changes(t: *const Tiles, old: []const u64, new: []const u64, out: *std.ArrayList(Clip)) Allocator.Error!void {
    if (try t.join(old, new, out, false)) return;
    _ = try t.join(old, new, out, true);
}

/// `changes`, the changed tiles joined along each row, then down where
/// rows match; with `loose`, a row's in one run from its first to its
/// last. False when that is more than `max_parts`.
fn join(t: *const Tiles, old: []const u64, new: []const u64, out: *std.ArrayList(Clip), loose: bool) Allocator.Error!bool {
    out.clearRetainingCapacity();
    // The rectangles that reach down to the row above.
    var above: usize = 0;
    var row: usize = 0;
    while (row * t.cols < new.len) : (row += 1) {
        const y0: i32 = @intCast(row * size);
        const first = out.items.len;
        var col: usize = 0;
        while (col < t.cols) {
            if (!differs(old, new, row * t.cols + col)) {
                col += 1;
                continue;
            }
            var end = col + 1;
            for (col + 1..t.cols) |k| {
                if (differs(old, new, row * t.cols + k)) end = k + 1 else if (!loose) break;
            }
            const run: Clip = .{
                .x0 = @intCast(col * size),
                .y0 = y0,
                .x1 = @min(@as(i32, @intCast(end * size)), t.width),
                .y1 = @min(y0 + size, t.height),
            };
            col = end;
            for (out.items[above..first]) |*p| {
                if (p.y1 == y0 and p.x0 == run.x0 and p.x1 == run.x1) {
                    p.y1 = run.y1;
                    break;
                }
            } else {
                if (!loose and out.items.len == max_parts) return false;
                try out.append(t.gpa, run);
            }
        }
        while (above < out.items.len and out.items[above].y1 < y0) above += 1;
    }
    return true;
}

fn differs(old: []const u64, new: []const u64, i: usize) bool {
    return old.len != new.len or new[i] == unknown or old[i] != new[i];
}

fn at(t: *const Tiles, x: i32, y: i32) usize {
    return @as(usize, @intCast(@divTrunc(y, size))) * t.cols + @as(usize, @intCast(@divTrunc(x, size)));
}

/// Notes a drawing on the device pixels of `box`, which is not empty:
/// `key` is everything that decides what it draws there but the pixels
/// already under it.
pub fn note(t: *Tiles, box: Clip, key: anytype) void {
    const h = t.hash(.{ box, key });
    const hashes = if (t.recording) t.drawn.items else t.painted.items;
    const a = t.at(box.x0, box.y0);
    const b = t.at(box.x1 - 1, box.y1 - 1);
    const n = b % t.cols - a % t.cols + 1;
    var i = a;
    while (i <= b) : (i += t.cols) {
        for (hashes[i..][0..n]) |*v| v.* = mix(v.*, h);
    }
}

/// Notes that the program read the pixel that covers `box`, which starts
/// on the canvas.
pub fn noteRead(t: *Tiles, box: Clip) void {
    const x1 = @min(box.x1, t.width) - 1;
    const y1 = @min(box.y1, t.height) - 1;
    for ([_]i32{ box.y0, y1 }) |y| for ([_]i32{ box.x0, x1 }) |x| {
        t.read.items[t.at(x, y)] = true;
    };
}

fn hash(t: *Tiles, key: anytype) u64 {
    return t.add(0x9e37_79b9_7f4a_7c15, key);
}

fn mix(h: u64, v: u64) u64 {
    const x = (h ^ v) *% 0xd6e8_feb8_6659_fd93;
    // Never `unknown`.
    return (x ^ (x >> 32)) | 1;
}

/// `h` with every value in `v` mixed in.
fn add(t: *Tiles, h: u64, v: anytype) u64 {
    const T = @TypeOf(v);
    // What is under a corner was drawn there, and noted, before it.
    if (T == *const Canvas.Kept) return h;
    if (T == *Image) return mix(h, t.imageHash(v));
    return switch (@typeInfo(T)) {
        .bool => mix(h, @intFromBool(v)),
        .int => |i| mix(h, @as(@Int(.unsigned, i.bits), @bitCast(v))),
        .comptime_int => mix(h, v),
        .float => |f| mix(h, @as(@Int(.unsigned, f.bits), @bitCast(v))),
        .@"enum" => mix(h, @backingInt(v)),
        .optional => if (v) |x| t.add(mix(h, 1), x) else mix(h, 0),
        .array => blk: {
            var r = h;
            for (v) |x| r = t.add(r, x);
            break :blk r;
        },
        .@"struct" => blk: {
            var r = h;
            inline for (comptime std.meta.fieldNames(T)) |name| r = t.add(r, @field(v, name));
            break :blk r;
        },
        else => @compileError("no hash for " ++ @typeName(T)),
    };
}

/// The hash of a picture's pixels: a program may change them in place,
/// or free it and make another at the same address.
fn imageHash(t: *Tiles, img: *Image) u64 {
    if (t.images.get(img)) |h| return h;
    const h = std.hash.Wyhash.hash(@as(u64, img.width) << 32 | img.height, img.pixels());
    t.images.put(t.gpa, img, h) catch return h;
    _ = img.retain();
    return h;
}

test "changed tiles join into rectangles, and into one run a row when there are too many" {
    const gpa = std.testing.allocator;
    var t: Tiles = .{ .gpa = gpa };
    defer t.deinit();
    // 4 x 3 tiles, the last column and row cut short.
    try t.record(3 * size + 10, 2 * size + 5, .{});
    const old: [12]u64 = @splat(1);
    try t.changes(&old, &.{
        1, 2, 2, 1,
        1, 2, 2, 1,
        2, 1, 1, 2,
    }, &t.parts);
    try std.testing.expectEqualSlices(Clip, &.{
        .{ .x0 = size, .y0 = 0, .x1 = 3 * size, .y1 = 2 * size },
        .{ .x0 = 0, .y0 = 2 * size, .x1 = size, .y1 = 2 * size + 5 },
        .{ .x0 = 3 * size, .y0 = 2 * size, .x1 = 3 * size + 10, .y1 = 2 * size + 5 },
    }, t.parts.items);
    // Hashes for another size, and unknown ones, are all changed.
    const all: Clip = .{ .x0 = 0, .y0 = 0, .x1 = 3 * size + 10, .y1 = 2 * size + 5 };
    try t.changes(&.{}, &old, &t.parts);
    try std.testing.expectEqualSlices(Clip, &.{all}, t.parts.items);
    const none: [12]u64 = @splat(unknown);
    try t.changes(&none, &none, &t.parts);
    try std.testing.expectEqualSlices(Clip, &.{all}, t.parts.items);

    // A checkerboard has too many: a run on each row covers it.
    try t.record(20 * size, 20 * size, .{});
    const a: [400]u64 = @splat(1);
    var b = a;
    for (&b, 0..) |*v, i| {
        if ((i / 20 + i % 20) % 2 == 0) v.* = 2;
    }
    try t.changes(&a, &b, &t.parts);
    try std.testing.expect(t.parts.items.len <= max_parts);
    for (b, 0..) |v, i| if (v == 2) {
        const x: i32 = @intCast(i % 20 * size);
        const y: i32 = @intCast(i / 20 * size);
        for (t.parts.items) |p| {
            if (x >= p.x0 and x < p.x1 and y >= p.y0 and y < p.y1) break;
        } else return error.TestUnexpectedResult;
    };
}
