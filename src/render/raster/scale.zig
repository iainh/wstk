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
    const ch: usize = image.channels();
    const dx: u32 = (image.width << 16) / new_width;
    const dy: u32 = (image.height << 16) / new_height;
    var py: u32 = 0;
    var d: usize = 0;
    for (0..new_height) |_| {
        var s: usize = @as(usize, image.width) * (py >> 16) * ch;
        var ox: u32 = 0;
        var px: u32 = 0;
        for (0..new_width) |_| {
            px += dx;
            @memcpy(img.data[d..][0..ch], image.data[s..][0..ch]);
            d += ch;
            const t = (px - ox) >> 16;
            ox += t << 16;
            s += t * ch;
        }
        py += dy;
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

const Contrib = struct { pixel: isize, weight: f64 };

/// Filter weights for each output pixel along one axis, in one flat list.
const Contribs = struct {
    list: []Contrib,
    start: []usize, // start[i]..start[i + 1] index list for output pixel i

    fn deinit(self: Contribs, gpa: std.mem.Allocator) void {
        gpa.free(self.list);
        gpa.free(self.start);
    }
};

fn contributions(gpa: std.mem.Allocator, f: ScalingFilter, new_size: u32, src_size: u32, scale: f64, stride: isize) !Contribs {
    const fwidth = support(f);
    const down = scale < 1.0;
    const width = if (down) fwidth / scale else fwidth;
    const fscale = 1.0 / scale;
    const per: usize = @intFromFloat(@ceil(madd(f64, width, 2, 1)));
    var list = try gpa.alloc(Contrib, per * new_size);
    errdefer gpa.free(list);
    var start = try gpa.alloc(usize, new_size + 1);
    errdefer gpa.free(start);
    var n_total: usize = 0;
    const size: i32 = @intCast(src_size);
    for (0..new_size) |i| {
        start[i] = n_total;
        const center = @as(f64, @floatFromInt(i)) / scale;
        const left: i32 = @intFromFloat(@ceil(center - width));
        const right = @floor(center + width);
        var j = left;
        while (@as(f64, @floatFromInt(j)) <= right) : (j += 1) {
            var w = center - @as(f64, @floatFromInt(j));
            w = if (down) filterValue(f, w / fscale) / fscale else filterValue(f, w);
            const n: i32 = if (j < 0) -j else if (j >= size) (size - j) + size - 1 else j;
            list[n_total] = .{ .pixel = n * stride, .weight = w };
            n_total += 1;
        }
    }
    start[new_size] = n_total;
    return .{ .list = list, .start = start };
}

inline fn clampByte(v: f64) u8 {
    const c = if (v < 0) 0 else if (v > 255) 255 else v;
    return @intFromFloat(c);
}

/// Sums weighted samples of `buf` at base + pixel. C reads whatever memory
/// lies there when the mirrored edge index leaves the row; inside the
/// buffer this reads the same bytes, outside it reads 0.
inline fn sample(buf: []const u8, base: usize, pixel: isize) f64 {
    const idx = @as(isize, @intCast(base)) + pixel;
    if (idx < 0 or idx >= buf.len) return 0;
    return @floatFromInt(buf[@intCast(idx)]);
}

/// RSmoothScaleImage. The result is always RGB: wrlib drops the alpha
/// channel here.
pub fn smoothScaleImage(src: *const Image, new_width: u32, new_height: u32, filter: ScalingFilter) Error!*Image {
    const gpa = src.allocator;
    const sch: usize = src.channels();
    const dst = try Image.create(gpa, new_width, new_height, false);
    errdefer dst.release();
    const tmp = try Image.create(gpa, new_width, src.height, false);
    defer tmp.release();
    const xscale = @as(f64, @floatFromInt(new_width)) / @as(f64, @floatFromInt(src.width));
    const yscale = @as(f64, @floatFromInt(new_height)) / @as(f64, @floatFromInt(src.height));

    {
        const cx = try contributions(gpa, filter, new_width, src.width, xscale, @intCast(sch));
        defer cx.deinit(gpa);
        const src_px = src.pixels();
        var p: usize = 0;
        for (0..tmp.height) |k| {
            const base = src.width * k * sch;
            for (0..tmp.width) |i| {
                var w = [3]f64{ 0, 0, 0 };
                for (cx.list[cx.start[i]..cx.start[i + 1]]) |c| {
                    inline for (0..3) |ch| w[ch] = madd(f64, sample(src_px, base, c.pixel + ch), c.weight, w[ch]);
                }
                inline for (0..3) |ch| tmp.data[p + ch] = clampByte(w[ch]);
                p += 3;
            }
        }
    }

    const cy = try contributions(gpa, filter, new_height, tmp.height, yscale, 3);
    defer cy.deinit(gpa);
    const col = try gpa.alloc(u8, @as(usize, tmp.height) * 3);
    defer gpa.free(col);
    for (0..new_width) |k| {
        for (0..tmp.height) |r| @memcpy(col[r * 3 ..][0..3], tmp.data[(r * tmp.width + k) * 3 ..][0..3]);
        var p: usize = k * 3;
        for (0..new_height) |i| {
            var w = [3]f64{ 0, 0, 0 };
            for (cy.list[cy.start[i]..cy.start[i + 1]]) |c| {
                inline for (0..3) |ch| w[ch] = madd(f64, sample(col, 0, c.pixel + ch), c.weight, w[ch]);
            }
            inline for (0..3) |ch| dst.data[p + ch] = clampByte(w[ch]);
            p += new_width * 3;
        }
    }
    return dst;
}
