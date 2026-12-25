//! One paint of a window: the canvas its widgets draw on, at the device
//! pixels of the output it is shown on. Widgets lay out in logical
//! pixels; the canvas sets every fill, line, text and picture straight
//! at device pixels, so nothing is drawn twice or enlarged.
//!
//! A window makes one each frame, passes `surface()` to `Context.begin`
//! (or paints `canvas()` itself), then calls `output`:
//!
//!     var p = try Paint.init(gpa, w, h, scale, &cache);
//!     defer p.deinit();
//!     page.paint(p.surface());
//!     _ = ui.overlay(p.surface()); // a pop-up menu
//!     p.output(buffer);
//!     cache.sweep();
//!
//! The canvas's pixels are XBGR8888, so a window whose compositor takes
//! that format paints straight into its buffer with `initPixels`, without
//! `output`.

const std = @import("std");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");
const Context = @import("Context.zig");
const Allocator = std.mem.Allocator;
const Canvas = font.Canvas;
const Rect = @import("../render/Rect.zig");
pub const Tiles = @import("../render/Tiles.zig");

const Paint = @This();

gpa: Allocator,
/// The logical size.
width: u32,
height: u32,
scale: f32,
/// `deviceWidth()` x `deviceHeight()` pixels, or none while `tiles` is
/// recording. A program that sets them itself takes them from `raw`.
px: []u8,
cache: *ImageCache,
/// Whether `deinit` frees `px`: not when they are the caller's.
owned: bool = true,
/// Where what is drawn is noted, to paint only what changed.
tiles: ?*Tiles = null,

pub const ImageCache = raster.ImageCache;

/// A paint `width` x `height` logical pixels for an output at `scale`,
/// cleared to white.
pub fn init(gpa: Allocator, width: u32, height: u32, scale: f32, cache: *ImageCache) Allocator.Error!Paint {
    const w = @max(width, 1);
    const h = @max(height, 1);
    const pixels = try gpa.alloc(u8, @as(usize, devSize(w, scale)) * devSize(h, scale) * 4);
    @memset(pixels, 0xff);
    return .{ .gpa = gpa, .width = w, .height = h, .scale = scale, .px = pixels, .cache = cache };
}

/// Like `init`, painting into `store`, which it grows when it is too
/// small and the caller keeps from one frame to the next, so a window
/// does not allocate its pixels again on each frame.
pub fn initIn(gpa: Allocator, store: *std.ArrayList(u8), width: u32, height: u32, scale: f32, cache: *ImageCache) Allocator.Error!Paint {
    const w = @max(width, 1);
    const h = @max(height, 1);
    const n = @as(usize, devSize(w, scale)) * devSize(h, scale) * 4;
    try store.resize(gpa, n);
    return initPixels(gpa, store.items, w, h, scale, cache);
}

/// Like `init`, painting into `pixels`, the caller's, which are
/// `devSize` of the width by `devSize` of the height: XBGR8888 pixels
/// (R, G, B, X in memory).
pub fn initPixels(gpa: Allocator, pixels: []u8, width: u32, height: u32, scale: f32, cache: *ImageCache) Paint {
    const w = @max(width, 1);
    const h = @max(height, 1);
    std.debug.assert(pixels.len == @as(usize, devSize(w, scale)) * devSize(h, scale) * 4);
    @memset(pixels, 0xff);
    return .{ .gpa = gpa, .width = w, .height = h, .scale = scale, .px = pixels, .cache = cache, .owned = false };
}

/// Like `initPixels`, for either pass of `tiles`: `pixels`, which hold an
/// earlier frame, are cleared and painted only in its parts, and are empty
/// while it records.
pub fn initTiles(gpa: Allocator, pixels: []u8, tiles: *Tiles, width: u32, height: u32, scale: f32, cache: *ImageCache) Paint {
    const p: Paint = .{ .gpa = gpa, .width = @max(width, 1), .height = @max(height, 1), .scale = scale, .px = pixels, .cache = cache, .owned = false, .tiles = tiles };
    p.canvas().fillDevice(0, 0, @intCast(p.deviceWidth()), @intCast(p.deviceHeight()), .gray(0xff));
    return p;
}

/// The pixels, for a program to read and set itself, after what it has
/// drawn so far. The whole window is then painted for this frame and the
/// next, and there are none while `tiles` is recording.
pub fn raw(p: *const Paint) []u8 {
    if (p.tiles) |t| t.raw = true;
    return p.px;
}

pub fn deinit(p: *Paint) void {
    if (p.owned) p.gpa.free(p.px);
    p.* = undefined;
}

/// `v` logical pixels, a window's width or height, in device pixels.
pub fn devSize(v: u32, scale: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale))));
}

/// The size of `output`'s buffer in device pixels.
pub fn deviceWidth(p: *const Paint) u32 {
    return devSize(p.width, p.scale);
}

pub fn deviceHeight(p: *const Paint) u32 {
    return devSize(p.height, p.scale);
}

/// The canvas to paint on: laid out in logical pixels, set at device
/// pixels.
pub fn canvas(p: *const Paint) Canvas {
    return .{ .width = p.deviceWidth(), .height = p.deviceHeight(), .pixels = p.px, .scale = p.scale, .images = p.cache, .tiles = p.tiles };
}

/// The canvas and its pictures, for `Context.begin`.
pub fn surface(p: *Paint) Context.Surface {
    return .{ .canvas = p.canvas(), .images = .of(Paint, p) };
}

/// Draws `img` scaled to `r` on `cv`, this paint's canvas or a view of
/// it, inside `cv`'s clip, blending its alpha.
pub fn drawImage(p: *Paint, cv: Canvas, img: *raster.Image, r: Rect) void {
    var v = cv;
    v.images = p.cache;
    v.image(img, r);
}

/// The finished window in `dst`, `deviceWidth()` x `deviceHeight()`
/// XRGB8888 pixels (B, G, R, X in memory), opaque.
pub fn output(p: *const Paint, dst: []u8) void {
    const src = p.px;
    const n = @min(src.len, dst.len) / 4;
    // 16 pixels at a time: red and blue swapped, alpha set.
    const V = 64;
    const swap = comptime blk: {
        var m: [V]i32 = undefined;
        for (0..V / 4) |k| m[k * 4 ..][0..4].* = .{ k * 4 + 2, k * 4 + 1, k * 4, k * 4 + 3 };
        break :blk m;
    };
    const opaque_alpha: @Vector(V, u8) = comptime blk: {
        var a: [V]u8 = @splat(0);
        for (0..V / 4) |k| a[k * 4 + 3] = 0xff;
        break :blk a;
    };
    var start: usize = 0;
    while ((start + V / 4) <= n) : (start += V / 4) {
        const v: @Vector(V, u8) = src[start * 4 ..][0..V].*;
        dst[start * 4 ..][0..V].* = @shuffle(u8, v, undefined, swap) | opaque_alpha;
    }
    for (start..n) |i| {
        const v = std.mem.readInt(u32, src[i * 4 ..][0..4], .little);
        const out = 0xff000000 | (v & 0x00ff00) | ((v >> 16) & 0xff) | ((v & 0xff) << 16);
        std.mem.writeInt(u32, dst[i * 4 ..][0..4], out, .little);
    }
}

/// Makes `hole` of `dst`, a finished `output`, transparent, so a surface
/// placed below the window shows through it, such as a web page. `hole`
/// is in device pixels; `keep` are logical rectangles painted over the
/// hole, such as a pop-up menu given to `flush`, which stay as they are.
pub fn punch(p: *const Paint, dst: []u8, hole: Canvas.Clip, keep: []const Rect) void {
    const dw: i32 = @intCast(p.deviceWidth());
    const dh: i32 = @intCast(p.deviceHeight());
    const dcv: Canvas = .{ .width = 0, .height = 0, .pixels = &.{}, .scale = p.scale };
    const x0: i32 = @max(hole.x0, 0);
    const x1: i32 = @min(hole.x1, dw);
    var y: i32 = @max(hole.y0, 0);
    while (y < @min(hole.y1, dh)) : (y += 1) {
        var x: i32 = x0;
        while (x < x1) {
            // The next run of pixels on this row that no `keep` covers.
            var end: i32 = x1;
            var covered = false;
            for (keep) |k| {
                const kx0 = dcv.dev(k.x);
                const kx1 = dcv.dev(k.x + k.w);
                if (y < dcv.dev(k.y) or y >= dcv.dev(k.y + k.h) or kx1 <= x) continue;
                if (kx0 <= x) {
                    covered = true;
                    end = kx1;
                    break;
                }
                end = @min(end, kx0);
            }
            if (!covered) {
                const row: usize = @intCast(y * dw);
                // Premultiplied: transparent is all zero.
                @memset(dst[(row + @as(usize, @intCast(x))) * 4 .. (row + @as(usize, @intCast(@min(end, x1)))) * 4], 0);
            }
            x = @min(end, x1);
        }
    }
}

test "a picture in a view lands at the view's place, inside its clip, at any scale" {
    const gpa = std.testing.allocator;
    var cache: ImageCache = .{ .gpa = gpa };
    defer cache.deinit();
    const img = try raster.Image.create(gpa, 4, 4, false);
    defer img.release();
    @memset(img.pixels(), 0);
    for ([_]f32{ 1, 2 }) |scale| {
        var p = try Paint.init(gpa, 20, 20, scale, &cache);
        defer p.deinit();
        // A view at (5, 6), 6 wide and 4 high: the 8-pixel picture at
        // (2, 1) in it shows from (7, 7) to its right and bottom edges.
        const v = p.canvas().view(.{ .x = 5, .y = 6, .w = 6, .h = 4 });
        p.drawImage(v, img, .{ .x = 2, .y = 1, .w = 8, .h = 8 });
        const dst = try gpa.alloc(u8, @as(usize, p.deviceWidth()) * p.deviceHeight() * 4);
        defer gpa.free(dst);
        p.output(dst);
        const s: u32 = @intFromFloat(scale);
        for (0..20) |ly| for (0..20) |lx| {
            const dark = lx >= 7 and lx < 11 and ly >= 7 and ly < 10;
            const o = ((ly * s) * p.deviceWidth() + lx * s) * 4;
            try std.testing.expectEqual(@as(u8, if (dark) 0 else 0xff), dst[o]);
        };
        cache.sweep();
    }
}

test "pixels painted straight into a buffer are XBGR8888, and output's XRGB8888" {
    const gpa = std.testing.allocator;
    var cache: ImageCache = .{ .gpa = gpa };
    defer cache.deinit();
    // 3 x 1 logical at 1.5 is 5 x 2 device pixels.
    var px: [5 * 2 * 4]u8 = undefined;
    var p = initPixels(gpa, &px, 3, 1, 1.5, &cache);
    defer p.deinit();
    p.canvas().fill(.{ .w = 2, .h = 1 }, .{ .r = 1, .g = 2, .b = 3 });
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, px[0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff }, px[4 * 4 ..][0..3]);
    var dst: [px.len]u8 = undefined;
    p.output(&dst);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1 }, dst[0..3]);
}

test "a hole is transparent except under what was painted over it" {
    const gpa = std.testing.allocator;
    var cache: ImageCache = .{ .gpa = gpa };
    defer cache.deinit();
    // 10 x 10 logical at 1.5 is 15 x 15 device pixels.
    var p = try Paint.init(gpa, 10, 10, 1.5, &cache);
    defer p.deinit();
    const dst = try gpa.alloc(u8, 15 * 15 * 4);
    defer gpa.free(dst);
    p.output(dst);
    // A menu from logical (3, 3) to (5, 5) covers device 5 to 8, as
    // the canvas rounds it; a strip from (7, 0) to (17, 2) covers device x 11
    // on and rows 0 to 3.
    p.punch(dst, .{ .x0 = 2, .y0 = 2, .x1 = 12, .y1 = 12 }, &.{
        .{ .x = 3, .y = 3, .w = 2, .h = 2 },
        .{ .x = 7, .y = 0, .w = 10, .h = 2 },
    });
    const Expect = enum { clear, solid };
    const cases = [_]struct { x: usize, y: usize, e: Expect }{
        .{ .x = 2, .y = 2, .e = .clear },
        .{ .x = 11, .y = 11, .e = .clear },
        .{ .x = 12, .y = 12, .e = .solid }, // past the hole
        .{ .x = 1, .y = 5, .e = .solid },
        .{ .x = 5, .y = 5, .e = .solid }, // under the menu
        .{ .x = 7, .y = 7, .e = .solid },
        .{ .x = 8, .y = 8, .e = .clear },
        .{ .x = 4, .y = 6, .e = .clear }, // beside the menu on its rows
        .{ .x = 9, .y = 6, .e = .clear },
        .{ .x = 10, .y = 2, .e = .clear }, // before the strip
        .{ .x = 11, .y = 2, .e = .solid }, // under the strip
        .{ .x = 11, .y = 3, .e = .clear }, // below the strip
    };
    for (cases) |k| {
        const px = dst[(k.y * 15 + k.x) * 4 ..][0..4].*;
        const want: [4]u8 = if (k.e == .clear) .{ 0, 0, 0, 0 } else .{ 0xff, 0xff, 0xff, 0xff };
        std.testing.expectEqual(want, px) catch |err| {
            std.debug.print("pixel ({d}, {d})\n", .{ k.x, k.y });
            return err;
        };
    }
}

test "two buffers painted only where they changed hold what a full paint draws" {
    const gpa = std.testing.allocator;
    var cache: ImageCache = .{ .gpa = gpa };
    defer cache.deinit();
    const w = 150;
    const h = 100;
    const Frame = struct {
        n: usize,
        fn paint(f: @This(), p: *Paint) !void {
            const cv = p.canvas();
            cv.fill(.{ .w = w, .h = h }, .gray(170));
            // Moves across the tiles' edges.
            const x: f32 = @floatFromInt(f.n * 9);
            cv.box(x, 10, x + 40, 55, .{ .radius = 8, .fill = .{ .r = 20, .g = 90, .b = 200 }, .fill_alpha = 90, .edge = .gray(0) });
            // Black, so only the pixels under it show its strength, in
            // tiles where nothing else changes.
            const strength: u16 = if (f.n % 3 == 0) 255 else 128;
            for (0..10) |dy| for (0..60) |dx| {
                const at: font.Point = .{ .x = @intCast(20 + dx), .y = @intCast(88 + dy) };
                cv.put(at, .mix(cv.get(at), .gray(0), strength, 255));
            };
            // Pictures made for this paint, the second maybe where the
            // first was.
            for (0..2) |i| {
                const img = try raster.Image.create(p.gpa, 8, 8, false);
                defer img.release();
                @memset(img.pixels(), @intCast(f.n / 2 % 2 * 50 + i * 100));
                p.drawImage(cv, img, .{ .x = @intCast(100 + i * 20), .y = 5, .w = 8, .h = 8 });
            }
            if (f.n % 7 == 5) for (p.raw()) |*v| {
                v.* = 255 - v.*;
            };
        }
    };
    for ([_]f32{ 1, 1.5 }) |s| {
        const len = @as(usize, devSize(w, s)) * devSize(h, s) * 4;
        const px = try gpa.alloc(u8, 4 * len);
        defer gpa.free(px);
        const want = px[0..len];
        const screen = px[len..][0..len];
        const buffers = [2][]u8{ px[2 * len ..][0..len], px[3 * len ..][0..len] };
        var held: [2]std.ArrayList(u64) = @splat(.empty);
        defer for (&held) |*x| x.deinit(gpa);
        var shown: std.ArrayList(u64) = .empty;
        defer shown.deinit(gpa);
        var t: Tiles = .{ .gpa = gpa };
        defer t.deinit();
        for (0..24) |i| {
            // Each frame shows twice, so nothing changes in some.
            const f: Frame = .{ .n = i / 2 };
            const buf = buffers[i % 2];
            const hashes = &held[i % 2];
            // As client.zig's Surface does.
            try t.record(@intCast(devSize(w, s)), @intCast(devSize(h, s)), s);
            var first = initTiles(gpa, &.{}, &t, w, h, s, &cache);
            try f.paint(&first);
            try t.compare(hashes.items);
            try hashes.resize(gpa, t.drawn.items.len);
            var second = initTiles(gpa, buf, &t, w, h, s, &cache);
            try f.paint(&second);
            t.finish(hashes.items);
            t.releaseImages();
            try t.changes(shown.items, hashes.items, &t.parts);
            if (i % 2 == 1 and f.n % 7 != 5) try std.testing.expectEqual(0, t.parts.items.len);
            for (t.parts.items) |q| {
                for (@intCast(q.y0)..@intCast(q.y1)) |y| {
                    const row = y * devSize(w, s);
                    const a = (row + @as(usize, @intCast(q.x0))) * 4;
                    const b = (row + @as(usize, @intCast(q.x1))) * 4;
                    @memcpy(screen[a..b], buf[a..b]);
                }
            }
            shown.clearRetainingCapacity();
            try shown.appendSlice(gpa, hashes.items);

            var full = initPixels(gpa, want, w, h, s, &cache);
            try f.paint(&full);
            try std.testing.expectEqualSlices(u8, want, buf);
            try std.testing.expectEqualSlices(u8, want, screen);
            cache.sweep();
        }
    }
}
