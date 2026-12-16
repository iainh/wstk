//! One paint of a window: the canvas its widgets draw on in logical
//! pixels, and what a scaled output must draw at device pixels after the
//! canvas is enlarged: pictures, and text and lines (the device log).
//!
//! A window makes one each frame, passes `surface()` to `Context.begin`
//! (or paints `canvas()` itself), then calls `flush` and `output`:
//!
//!     var p = try Paint.init(gpa, w, h, scale, &cache);
//!     defer p.deinit();
//!     page.paint(p.surface());
//!     p.flush(null);
//!     if (ui.overlay(p.surface())) |r| p.flush(r); // a pop-up menu
//!     p.output(buffer);
//!     cache.sweep();
//!
//! At scale 1 pictures are drawn straight onto the canvas and `flush`
//! does nothing.

const std = @import("std");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");
const Context = @import("Context.zig");
const Allocator = std.mem.Allocator;
const Canvas = font.Canvas;
const Rect = @import("../render/Rect.zig");

const Paint = @This();

gpa: Allocator,
/// The logical size.
width: u32,
height: u32,
scale: f32,
pixels: []u8,
log: font.DeviceLog,
pictures: std.ArrayList(Picture) = .empty,
/// The device pixels of a scaled output; empty at scale 1.
device: []u8,
cache: *ImageCache,

/// A picture to draw at device pixels: `r` and `clip` are logical, on
/// the window.
const Picture = struct { image: *raster.Image, r: Rect, clip: ?Canvas.Clip };

/// Images scaled to a size other than their own, kept from one frame to
/// the next so an icon or a thumbnail is not scaled again on every
/// repaint. Each entry holds a reference to its source, so a source's
/// address cannot be reused while it is a key. One thread only.
pub const ImageCache = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// How an image is scaled: a program may give its own, such as one
    /// that keeps transparent edges clean.
    scaler: *const fn (img: *raster.Image, w: u32, h: u32) ?*raster.Image = smoothScale,

    const Entry = struct { src: *raster.Image, w: u32, h: u32, img: *raster.Image, used: bool };

    pub fn deinit(c: *ImageCache) void {
        for (c.entries.items) |e| {
            e.src.release();
            e.img.release();
        }
        c.entries.deinit(c.gpa);
        c.* = undefined;
    }

    /// `img` at w x h, owned by `img` or the cache; null when it cannot
    /// be scaled.
    pub fn get(c: *ImageCache, img: *raster.Image, w: u32, h: u32) ?*raster.Image {
        if (img.width == w and img.height == h) return img;
        for (c.entries.items) |*e| if (e.src == img and e.w == w and e.h == h) {
            e.used = true;
            return e.img;
        };
        const scaled = c.scaler(img, w, h) orelse return null;
        c.entries.append(c.gpa, .{ .src = img.retain(), .w = w, .h = h, .img = scaled, .used = true }) catch {
            img.release();
            scaled.release();
            return null;
        };
        return scaled;
    }

    /// Drops the scaled images not drawn since the last sweep. Call it
    /// after each frame.
    pub fn sweep(c: *ImageCache) void {
        var i: usize = 0;
        while (i < c.entries.items.len) {
            const e = &c.entries.items[i];
            if (e.used) {
                e.used = false;
                i += 1;
                continue;
            }
            e.src.release();
            e.img.release();
            _ = c.entries.swapRemove(i);
        }
    }

    fn smoothScale(img: *raster.Image, w: u32, h: u32) ?*raster.Image {
        return raster.smoothScaleImage(img, w, h, .mitchell) catch null;
    }
};

/// A paint `width` x `height` logical pixels for an output at `scale`,
/// cleared to white.
pub fn init(gpa: Allocator, width: u32, height: u32, scale: f32, cache: *ImageCache) Allocator.Error!Paint {
    const w = @max(width, 1);
    const h = @max(height, 1);
    const pixels = try gpa.alloc(u8, @as(usize, w) * h * 4);
    errdefer gpa.free(pixels);
    @memset(pixels, 0xff);
    const dw: usize = if (scale == 1) 0 else devSize(w, scale);
    const dh: usize = if (scale == 1) 0 else devSize(h, scale);
    const device = try gpa.alloc(u8, dw * dh * 4);
    return .{ .gpa = gpa, .width = w, .height = h, .scale = scale, .pixels = pixels, .log = .{ .gpa = gpa, .scale = scale }, .device = device, .cache = cache };
}

pub fn deinit(p: *Paint) void {
    for (p.pictures.items) |pic| pic.image.release();
    p.pictures.deinit(p.gpa);
    p.log.deinit();
    p.gpa.free(p.pixels);
    p.gpa.free(p.device);
    p.* = undefined;
}

fn devSize(v: u32, scale: f32) u32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}

/// The size of `output`'s buffer in device pixels.
pub fn deviceWidth(p: *const Paint) u32 {
    return devSize(p.width, p.scale);
}

pub fn deviceHeight(p: *const Paint) u32 {
    return devSize(p.height, p.scale);
}

/// The canvas to paint on, in logical pixels.
pub fn canvas(p: *Paint) Canvas {
    return .{ .width = p.width, .height = p.height, .pixels = p.pixels, .log = if (p.scale != 1) &p.log else null };
}

/// The canvas and its pictures, for `Context.begin`.
pub fn surface(p: *Paint) Context.Surface {
    return .{ .canvas = p.canvas(), .images = .of(Paint, p) };
}

/// Draws `img` scaled to `r` on `cv`, this paint's canvas or a view of
/// it, inside `cv`'s clip, blending its alpha, sharp on a scaled output.
pub fn drawImage(p: *Paint, cv: Canvas, img: *raster.Image, r: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    // On the window: moved by the view's origin, inside its clip.
    const at: Rect = .{ .x = r.x + cv.origin_x, .y = r.y + cv.origin_y, .w = r.w, .h = r.h };
    const clip: ?Canvas.Clip = if (cv.clip) |k| .{ .x0 = k.x0 + cv.origin_x, .y0 = k.y0 + cv.origin_y, .x1 = k.x1 + cv.origin_x, .y1 = k.y1 + cv.origin_y } else null;
    if (p.scale == 1) return p.blit(p.pixels, p.width, p.height, 1, img, at, clip);
    p.pictures.append(p.gpa, .{ .image = img.retain(), .r = at, .clip = clip }) catch {};
}

/// Draws what the canvas cannot hold at device pixels, in `region` of
/// the window (logical; null for all of it): the canvas enlarged, then
/// the pictures, then the text and lines. Painting may go on after it,
/// for an overlay that `flush` then draws over the rest.
pub fn flush(p: *Paint, region: ?Rect) void {
    if (p.scale == 1) return;
    const dw = p.deviceWidth();
    const dh = p.deviceHeight();
    const dcv: Canvas = .{ .width = dw, .height = dh, .pixels = p.device, .scale = p.scale };
    const r = region orelse Rect{ .w = @intCast(p.width), .h = @intCast(p.height) };
    const x0: u32 = @intCast(std.math.clamp(dcv.dev(r.x), 0, @as(i32, @intCast(dw))));
    const y0: u32 = @intCast(std.math.clamp(dcv.dev(r.y), 0, @as(i32, @intCast(dh))));
    const x1: u32 = @intCast(std.math.clamp(dcv.dev(r.x + r.w), 0, @as(i32, @intCast(dw))));
    const y1: u32 = @intCast(std.math.clamp(dcv.dev(r.y + r.h), 0, @as(i32, @intCast(dh))));
    p.upscale(x0, y0, x1, y1);
    const k: Canvas.Clip = .{ .x0 = r.x, .y0 = r.y, .x1 = r.x + r.w, .y1 = r.y + r.h };
    for (p.pictures.items) |pic| {
        const clip: Canvas.Clip = if (pic.clip) |c| .{ .x0 = @max(c.x0, k.x0), .y0 = @max(c.y0, k.y0), .x1 = @min(c.x1, k.x1), .y1 = @min(c.y1, k.y1) } else k;
        p.blit(p.device, dw, dh, p.scale, pic.image, pic.r, clip);
        pic.image.release();
    }
    p.pictures.clearRetainingCapacity();
    p.log.replay(dcv.clipped(k.x0, k.y0, k.x1, k.y1), 0, 0);
    p.log.deinit();
    p.log = .{ .gpa = p.gpa, .scale = p.scale };
}

/// The finished window in `dst`, `deviceWidth()` x `deviceHeight()`
/// XRGB8888 pixels (B, G, R, X in memory), opaque.
pub fn output(p: *const Paint, dst: []u8) void {
    const src = if (p.scale == 1) p.pixels else p.device;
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

/// `img` scaled to the logical `r` on `pixels` (`w` x `h` device pixels
/// at `scale`), inside the logical `clip`, its alpha blended.
fn blit(p: *Paint, pixels: []u8, w: u32, h: u32, scale: f32, img: *raster.Image, r: Rect, clip: ?Canvas.Clip) void {
    const dev: Canvas = .{ .width = w, .height = h, .pixels = pixels, .scale = scale };
    const x = dev.dev(r.x);
    const y = dev.dev(r.y);
    const sw = dev.dev(r.x + r.w) - x;
    const sh = dev.dev(r.y + r.h) - y;
    if (sw <= 0 or sh <= 0) return;
    const scaled = p.cache.get(img, @intCast(sw), @intCast(sh)) orelse return;
    var x0: i32 = @max(x, 0);
    var y0: i32 = @max(y, 0);
    var x1: i32 = @min(x + sw, @as(i32, @intCast(w)));
    var y1: i32 = @min(y + sh, @as(i32, @intCast(h)));
    if (clip) |k| {
        x0 = @max(x0, dev.dev(k.x0));
        y0 = @max(y0, dev.dev(k.y0));
        x1 = @min(x1, dev.dev(k.x1));
        y1 = @min(y1, dev.dev(k.y1));
    }
    if (x0 >= x1 or y0 >= y1) return;
    const ch = scaled.channels();
    const src = scaled.pixels();
    const stride: usize = scaled.width;
    var py = y0;
    while (py < y1) : (py += 1) {
        const sy: usize = @intCast(py - y);
        var o = (@as(usize, @intCast(py)) * w + @as(usize, @intCast(x0))) * 4;
        var px = x0;
        while (px < x1) : (px += 1) {
            const so = (sy * stride + @as(usize, @intCast(px - x))) * ch;
            const a: u32 = if (ch == 4) src[so + 3] else 255;
            if (a == 255) {
                pixels[o..][0..3].* = src[so..][0..3].*;
            } else if (a != 0) {
                inline for (0..3) |c| {
                    const d: u32 = pixels[o + c];
                    pixels[o + c] = @intCast((src[so + c] * a + d * (255 - a) + 127) / 255);
                }
            }
            pixels[o + 3] = 0xff;
            o += 4;
        }
    }
}

/// Each device pixel from (x0, y0) to (x1, y1) takes the logical pixel it
/// falls in. The source column of each device column is worked out once,
/// and a device row from the same logical row as the one above is a copy
/// of it.
fn upscale(p: *Paint, x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (x0 >= x1 or y0 >= y1) return;
    const dw = p.deviceWidth();
    const n = x1 - x0;
    const cols = p.gpa.alloc(u32, n) catch return;
    defer p.gpa.free(cols);
    for (cols, x0..) |*col, x| col.* = @min(p.width - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x)) / p.scale)));
    var prev: ?struct { sy: u32, y: u32 } = null;
    var y: u32 = y0;
    while (y < y1) : (y += 1) {
        const sy = @min(p.height - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y)) / p.scale)));
        const row = p.device[(@as(usize, y) * dw + x0) * 4 ..][0 .. n * 4];
        if (prev) |pr| if (pr.sy == sy) {
            @memcpy(row, p.device[(@as(usize, pr.y) * dw + x0) * 4 ..][0 .. n * 4]);
            continue;
        };
        const srow = p.pixels[@as(usize, sy) * p.width * 4 ..];
        for (cols, 0..) |col, i| row[i * 4 ..][0..4].* = srow[col * 4 ..][0..4].*;
        prev = .{ .sy = sy, .y = y };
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
        p.flush(null);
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

test "a hole is transparent except under what was painted over it" {
    const gpa = std.testing.allocator;
    var cache: ImageCache = .{ .gpa = gpa };
    defer cache.deinit();
    // 10 x 10 logical at 1.5 is 15 x 15 device pixels.
    var p = try Paint.init(gpa, 10, 10, 1.5, &cache);
    defer p.deinit();
    const dst = try gpa.alloc(u8, 15 * 15 * 4);
    defer gpa.free(dst);
    p.flush(null);
    p.output(dst);
    // A menu from logical (3, 3) to (5, 5) covers device 5 to 8, as
    // flush rounds it; a strip from (7, 0) to (17, 2) covers device x 11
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
