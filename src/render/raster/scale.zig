//! Image scaling: wrlib's scale.c. RScaleImage samples the nearest pixel
//! in 16.16 fixed point; RSmoothScaleImage is Dale Schumacher's filtered
//! rescaling from Graphics Gems III.

const std = @import("std");
const image_mod = @import("image.zig");
const Image = image_mod.Image;
const Error = image_mod.Error;
const madd = image_mod.madd;

/// RScaleImage. Keeps the alpha channel.
pub fn scaleImage(image: *const Image, new_width: u32, new_height: u32) Error!*Image {
    if (new_width == image.width and new_height == image.height) return image_mod.cloneImage(image);
    const img = try Image.create(image.allocator, new_width, new_height, image.hasAlpha());
    const dx: u32 = (image.width << 16) / new_width;
    const dy: u32 = (image.height << 16) / new_height;
    switch (image.format) {
        inline else => |format| {
            const Pixel = if (format == .rgba) [4]u8 else [3]u8;
            const src = std.mem.bytesAsSlice(Pixel, image.pixels());
            const dst = std.mem.bytesAsSlice(Pixel, img.pixels());
            for (0..new_height) |y| {
                const row = dst[y * new_width ..][0..new_width];
                const sy = (y * dy) >> 16;
                if (y > 0 and sy == ((y - 1) * dy) >> 16) {
                    @memcpy(row, dst[(y - 1) * new_width ..][0..new_width]);
                    continue;
                }
                const input = src[sy * image.width ..][0..image.width];
                if (new_width == image.width) {
                    @memcpy(row, input);
                } else for (row, 0..) |*pixel, x| pixel.* = input[(x * dx) >> 16];
            }
        },
    }
    return img;
}

pub const ScalingFilter = enum { box, triangle, bell, b_spline, lanczos3, mitchell };

extern fn sin(f64) f64;

/// The filter functions as gcc compiles them for the reference (the
/// constants are the folded values from libwraster; `madd` follows its
/// multiply-add contraction).
fn filterValue(f: ScalingFilter, t_in: f64) f64 {
    var t = t_in;
    switch (f) {
        .box => return if (t > -0.5 and t <= 0.5) 1.0 else 0.0,
        .triangle => {
            if (t < 0.0) t = -t;
            return if (t < 1.0) 1.0 - t else 0.0;
        },
        .bell => {
            if (t < 0) t = -t;
            if (t < 0.5) return madd(f64, -t, t, 0.75);
            if (t < 1.5) {
                t = t - 1.5;
                return 0.5 * (t * t);
            }
            return 0.0;
        },
        .b_spline => {
            if (t < 0) t = -t;
            if (t < 1) {
                const tt = t * t;
                return madd(f64, 0.5 * tt, t, -tt) + 0x1.5555555555555p-1;
            } else if (t < 2) {
                t = 2 - t;
                return (t * t * t) * 0x1.5555555555555p-3;
            }
            return 0.0;
        },
        .lanczos3 => {
            if (t < 0) t = -t;
            if (t < 3.0) return sinc(t) * sinc(t / 3.0);
            return 0.0;
        },
        .mitchell => {
            const tt = t * t;
            if (t < 0) t = -t;
            if (t < 1.0) {
                const r = madd(f64, t * tt, 7.0, tt * -12.0) + 0x1.5555555555555p+2;
                return r / 6.0;
            } else if (t < 2.0) {
                const r = madd(f64, t, -20.0, madd(f64, t * tt, -0x1.2aaaaaaaaaaabp+1, tt * 12.0)) + 0x1.5555555555555p+3;
                return r / 6.0;
            }
            return 0.0;
        },
    }
}

fn sinc(x_in: f64) f64 {
    const x = x_in * std.math.pi;
    if (x > 1.0E-9) return sin(x) / x;
    return 1.0;
}

fn support(f: ScalingFilter) f64 {
    return switch (f) {
        .box => 0.5,
        .triangle => 1.0,
        .bell => 1.5,
        .b_spline => 2.0,
        .lanczos3 => 3.0,
        .mitchell => 2.0,
    };
}

const Contrib = struct { pixel: usize, weight: f32 };

/// Filter weights for each output pixel along one axis, in one flat list.
const Contribs = struct {
    list: []Contrib,
    start: []usize, // start[i]..start[i + 1] index list for output pixel i

    fn deinit(self: Contribs, gpa: std.mem.Allocator) void {
        gpa.free(self.list);
        gpa.free(self.start);
    }
};

/// The weights of the source pixels under each of `new_size` pixels, as
/// offsets of `stride` pixels. Pixels are sampled at their centres, the
/// filter is widened to cover the source pixels each output pixel spans
/// when shrinking, and the weights are clipped to the image and made to
/// sum to 1, so a flat colour stays the same at the edges too.
fn contributions(gpa: std.mem.Allocator, f: ScalingFilter, new_size: u32, src_size: u32, stride: usize) !Contribs {
    const scale = @as(f64, @floatFromInt(new_size)) / @as(f64, @floatFromInt(src_size));
    const stretch = @max(1.0, 1.0 / scale);
    const width = support(f) * stretch;
    const per: usize = @intFromFloat(@ceil(2 * width) + 2);
    const list = try gpa.alloc(Contrib, per * new_size);
    errdefer gpa.free(list);
    const start = try gpa.alloc(usize, new_size + 1);
    errdefer gpa.free(start);
    const last: f64 = @floatFromInt(src_size - 1);
    var n: usize = 0;
    for (0..new_size) |i| {
        start[i] = n;
        const center = (@as(f64, @floatFromInt(i)) + 0.5) / scale;
        const left: usize = @intFromFloat(@max(0, @floor(center - width)));
        const right: usize = @intFromFloat(@min(last, @ceil(center + width)));
        var sum: f64 = 0;
        for (left..right + 1) |j| {
            const w = filterValue(f, (@as(f64, @floatFromInt(j)) + 0.5 - center) / stretch);
            if (w == 0) continue;
            list[n] = .{ .pixel = j * stride, .weight = @floatCast(w) };
            sum += w;
            n += 1;
        }
        if (sum == 0) {
            // A filter that misses every pixel here: the nearest one.
            list[n] = .{ .pixel = @as(usize, @intFromFloat(@min(last, @floor(center)))) * stride, .weight = 1 };
            n += 1;
        } else for (list[start[i]..n]) |*c| {
            c.weight = @floatCast(c.weight / sum);
        }
    }
    start[new_size] = n;
    return .{ .list = list, .start = start };
}

/// RSmoothScaleImage, corrected: wrlib sampled pixels at their left
/// edges, which shifted the image by half a pixel, let its weights sum to
/// less than 1 and truncated each pass, which darkened it, and read
/// outside small images. This samples pixel centres with weights that
/// sum to 1, in floats until the end. Colour is premultiplied by alpha,
/// so a transparent pixel's colour does not bleed into its neighbours.
pub fn smoothScaleImage(src: *const Image, new_width: u32, new_height: u32, filter: ScalingFilter) Error!*Image {
    const dst = try Image.create(src.allocator, new_width, new_height, src.hasAlpha());
    errdefer dst.release();
    switch (src.format) {
        .rgb => try resample(3, src, dst, filter),
        .rgba => try resample(4, src, dst, filter),
    }
    return dst;
}

fn resample(comptime ch: usize, src: *const Image, dst: *Image, filter: ScalingFilter) Error!void {
    const Pixel = @Vector(ch, f32);
    const gpa = src.allocator;
    const sw: usize = src.width;
    const sh: usize = src.height;
    const nw: usize = dst.width;
    const tmp = try gpa.alloc([ch]f32, nw * sh);
    defer gpa.free(tmp);
    {
        const cx = try contributions(gpa, filter, dst.width, src.width, 1);
        defer cx.deinit(gpa);
        // Only the current source row is needed in premultiplied form.
        const row = try gpa.alloc(Pixel, sw);
        defer gpa.free(row);
        const sp = std.mem.bytesAsSlice([ch]u8, src.pixels());
        for (0..sh) |y| {
            for (row, sp[y * sw ..][0..sw]) |*p, bytes| {
                const v: Pixel = @floatFromInt(@as(@Vector(ch, u8), bytes));
                p.* = if (ch == 4) v * @as(Pixel, .{ v[3], v[3], v[3], 255 }) / @as(Pixel, @splat(255)) else v;
            }
            for (tmp[y * nw ..][0..nw], 0..) |*p, x| {
                var acc: Pixel = @splat(0);
                for (cx.list[cx.start[x]..cx.start[x + 1]]) |c| acc += row[c.pixel] * @as(Pixel, @splat(c.weight));
                p.* = acc;
            }
        }
    }
    const cy = try contributions(gpa, filter, dst.height, src.height, nw);
    defer cy.deinit(gpa);
    const dp = std.mem.bytesAsSlice([ch]u8, dst.pixels());
    for (0..dst.height) |y| {
        const weights = cy.list[cy.start[y]..cy.start[y + 1]];
        for (dp[y * nw ..][0..nw], 0..) |*p, x| {
            var acc: Pixel = @splat(0);
            for (weights) |c| acc += @as(Pixel, tmp[c.pixel + x]) * @as(Pixel, @splat(c.weight));
            if (ch == 4) {
                // Back to straight colour; none where nothing shows.
                inline for (0..3) |j| p[j] = if (acc[3] >= 0.5) toByte(acc[j] * 255 / acc[3]) else 0;
                p[3] = toByte(acc[3]);
            } else inline for (0..3) |j| p[j] = toByte(acc[j]);
        }
    }
}

inline fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
}

test "smooth scaling keeps alpha, and transparent pixels lend no colour" {
    const gpa = std.testing.allocator;
    // Opaque red on the left half, transparent black on the right.
    const src = try Image.create(gpa, 8, 8, true);
    defer src.release();
    for (0..64) |i| src.data[i * 4 ..][0..4].* = if (i % 8 < 4) .{ 255, 0, 0, 255 } else .{ 0, 0, 0, 0 };
    for ([_]ScalingFilter{ .box, .mitchell, .lanczos3 }) |f| for ([_][2]u32{ .{ 4, 4 }, .{ 16, 16 } }) |sz| {
        const out = try smoothScaleImage(src, sz[0], sz[1], f);
        defer out.release();
        try std.testing.expect(out.hasAlpha());
        const w = sz[0];
        const row = (w / 2) * w * 4;
        // Opaque at the left, clear at the right.
        try std.testing.expect(out.data[row + 3] > 240);
        try std.testing.expect(out.data[row + (w - 1) * 4 + 3] < 15);
        // The edge is partly transparent, and still red, not darkened.
        for (0..w) |x| {
            const p = out.data[row + x * 4 ..][0..4];
            if (p[3] > 10) try std.testing.expect(p[0] > 240 and p[1] < 15 and p[2] < 15);
        }
    };
}

test "smooth scaling keeps flat colours and leaves edges where they were" {
    const gpa = std.testing.allocator;
    // A flat grey, opaque, comes out the same grey at any size, including
    // a single pixel enlarged and an image shrunk to one.
    const sizes = [_][2]u32{ .{ 96, 48 }, .{ 48, 96 }, .{ 100, 48 }, .{ 48, 72 }, .{ 1, 5 }, .{ 2, 1 } };
    for ([_]ScalingFilter{ .box, .triangle, .mitchell, .lanczos3 }) |f| for (sizes) |s| {
        const src = try Image.create(gpa, s[0], s[0], false);
        defer src.release();
        @memset(src.pixels(), 228);
        const out = try smoothScaleImage(src, s[1], s[1], f);
        defer out.release();
        for (out.pixels()) |b| try std.testing.expectEqual(@as(u8, 228), b);
    };
    // Black then grey, halved by a box: each output pixel is the mean of
    // the two under it, so the edge stays between pixels 23 and 24.
    const step = try Image.create(gpa, 96, 1, false);
    defer step.release();
    for (0..96) |x| @memset(step.pixels()[x * 3 ..][0..3], if (x >= 48) 200 else 0);
    const half = try smoothScaleImage(step, 48, 1, .box);
    defer half.release();
    for (0..48) |x| try std.testing.expectEqual(@as(u8, if (x >= 24) 200 else 0), half.pixels()[x * 3]);
}
