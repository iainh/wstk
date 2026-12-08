//! Gradients: wrlib's gradient.c. All results are RGB images.

const std = @import("std");
const image_mod = @import("image.zig");
const Image = image_mod.Image;
const Color = image_mod.Color;
const Error = image_mod.Error;
const Allocator = std.mem.Allocator;

pub const GradientStyle = enum(u8) { horizontal = 2, vertical = 3, diagonal = 4 };

/// C's `int << 16`, which wraps on the inputs the multi diagonal fallback
/// passes (colour << 8).
inline fn shl16(v: i32) i64 {
    return @as(i32, @bitCast(@as(u32, @bitCast(v)) << 16));
}

inline fn step(from: i32, to: i32, n: u32) i64 {
    return @divTrunc(@as(i32, @bitCast(@as(u32, @bitCast(to -% from)) << 16)), @as(i32, @intCast(n)));
}

inline fn hi(v: i64) u8 {
    return @truncate(@as(u64, @bitCast(v >> 16)));
}

/// RRenderGradient.
pub fn renderGradient(gpa: Allocator, width: u32, height: u32, from: Color, to: Color, style: GradientStyle) Error!*Image {
    const a = [3]i32{ from.red, from.green, from.blue };
    const b = [3]i32{ to.red, to.green, to.blue };
    return switch (style) {
        .horizontal => renderH(gpa, width, height, a, b),
        .vertical => renderV(gpa, width, height, a, b),
        .diagonal => renderD(gpa, width, height, a, b),
    };
}

fn renderH(gpa: Allocator, width: u32, height: u32, c0: [3]i32, cf: [3]i32) Error!*Image {
    const image = try Image.create(gpa, width, height, false);
    var v: [3]i64 = undefined;
    var d: [3]i64 = undefined;
    for (0..3) |c| {
        v[c] = shl16(c0[c]);
        d[c] = step(c0[c], cf[c], width);
    }
    const line: usize = width * 3;
    for (0..width) |i| {
        for (0..3) |c| {
            image.data[i * 3 + c] = hi(v[c]);
            v[c] += d[c];
        }
    }
    for (1..height) |i| @memcpy(image.data[i * line ..][0..line], image.data[0..line]);
    return image;
}

fn fillRow(row: []u8, r: u8, g: u8, b: u8) void {
    var i: usize = 0;
    while (i < row.len) : (i += 3) {
        row[i] = r;
        row[i + 1] = g;
        row[i + 2] = b;
    }
}

fn renderV(gpa: Allocator, width: u32, height: u32, c0: [3]i32, cf: [3]i32) Error!*Image {
    const image = try Image.create(gpa, width, height, false);
    var v: [3]i64 = undefined;
    var d: [3]i64 = undefined;
    for (0..3) |c| {
        v[c] = shl16(c0[c]);
        d[c] = step(c0[c], cf[c], height);
    }
    const line: usize = width * 3;
    for (0..height) |y| {
        fillRow(image.data[y * line ..][0..line], hi(v[0]), hi(v[1]), hi(v[2]));
        for (0..3) |c| v[c] += d[c];
    }
    return image;
}

/// Copies the rows of a diagonal gradient out of one wide horizontal line.
fn diagonalFrom(image: *Image, line: *const Image) void {
    const a: f32 = @as(f32, @floatFromInt(image.width - 1)) / @as(f32, @floatFromInt(image.height - 1));
    const width: usize = image.width * 3;
    var offset: f32 = 0;
    var j: usize = 0;
    while (j < width * image.height) : (j += width) {
        const o: usize = @intFromFloat(offset);
        @memcpy(image.data[j..][0..width], line.data[3 * o ..][0..width]);
        offset += a;
    }
}

fn renderD(gpa: Allocator, width: u32, height: u32, c0: [3]i32, cf: [3]i32) Error!*Image {
    if (width == 1) return renderV(gpa, width, height, c0, cf);
    if (height == 1) return renderH(gpa, width, height, c0, cf);
    const image = try Image.create(gpa, width, height, false);
    errdefer image.release();
    const tmp = try renderH(gpa, 2 * width - 1, 1, c0, cf);
    defer tmp.release();
    diagonalFrom(image, tmp);
    return image;
}

inline fn rgbOf(c: Color) [3]i32 {
    return .{ c.red, c.green, c.blue };
}

/// RRenderMultiGradient. One colour renders a flat gradient, two a plain
/// one.
pub fn renderMultiGradient(gpa: Allocator, width: u32, height: u32, colors: []const Color, style: GradientStyle) Error!*Image {
    std.debug.assert(colors.len > 0);
    if (colors.len > 2) return switch (style) {
        .horizontal => renderMH(gpa, width, height, colors),
        .vertical => renderMV(gpa, width, height, colors),
        .diagonal => renderMD(gpa, width, height, colors),
    };
    return renderGradient(gpa, width, height, colors[0], colors[colors.len - 1], style);
}

fn renderMH(gpa: Allocator, width: u32, height: u32, colors_in: []const Color) Error!*Image {
    const image = try Image.create(gpa, width, height, false);
    var count: usize = colors_in.len;
    if (count > width) count = width;
    const colors = colors_in[0..count];
    const width2: u32 = if (count > 1) width / @as(u32, @intCast(count - 1)) else width;
    var v: [3]i64 = undefined;
    for (0..3) |c| v[c] = rgbOf(colors[0])[c] << 16;
    var p: usize = 0;
    var k: usize = 0;
    for (1..count) |i| {
        var d: [3]i64 = undefined;
        for (0..3) |c| d[c] = step(rgbOf(colors[i - 1])[c], rgbOf(colors[i])[c], width2);
        for (0..width2) |_| {
            for (0..3) |c| {
                image.data[p] = hi(v[c]);
                p += 1;
                v[c] += d[c];
            }
            k += 1;
        }
        for (0..3) |c| v[c] = rgbOf(colors[i])[c] << 16;
    }
    while (k < width) : (k += 1) {
        for (0..3) |c| {
            image.data[p] = hi(v[c]);
            p += 1;
        }
    }
    const line: usize = width * 3;
    for (1..height) |i| @memcpy(image.data[i * line ..][0..line], image.data[0..line]);
    return image;
}

fn renderMV(gpa: Allocator, width: u32, height: u32, colors_in: []const Color) Error!*Image {
    const image = try Image.create(gpa, width, height, false);
    var count: usize = colors_in.len;
    if (count > height) count = height;
    const colors = colors_in[0..count];
    const height2: u32 = if (count > 1) height / @as(u32, @intCast(count - 1)) else height;
    const line: usize = width * 3;
    var v: [3]i64 = undefined;
    for (0..3) |c| v[c] = rgbOf(colors[0])[c] << 16;
    var row: usize = 0;
    for (1..count) |i| {
        var d: [3]i64 = undefined;
        for (0..3) |c| d[c] = step(rgbOf(colors[i - 1])[c], rgbOf(colors[i])[c], height2);
        for (0..height2) |_| {
            fillRow(image.data[row * line ..][0..line], hi(v[0]), hi(v[1]), hi(v[2]));
            row += 1;
            for (0..3) |c| v[c] += d[c];
        }
        for (0..3) |c| v[c] = rgbOf(colors[i])[c] << 16;
    }
    if (row < height) {
        const first = row;
        fillRow(image.data[row * line ..][0..line], hi(v[0]), hi(v[1]), hi(v[2]));
        row += 1;
        while (row < height) : (row += 1) {
            @memcpy(image.data[row * line ..][0..line], image.data[first * line ..][0..line]);
        }
    }
    return image;
}

fn renderMD(gpa: Allocator, width: u32, height: u32, colors_in: []const Color) Error!*Image {
    if (width == 1) return renderMV(gpa, width, height, colors_in);
    if (height == 1) return renderMH(gpa, width, height, colors_in);
    const image = try Image.create(gpa, width, height, false);
    errdefer image.release();
    var count: usize = colors_in.len;
    if (count > width) count = width;
    if (count > height) count = height;
    const tmp = if (count > 2)
        try renderMH(gpa, 2 * width - 1, 1, colors_in[0..count])
    else blk: {
        // wrlib passes the colours shifted by 8 here, so the 16.16 values
        // overflow and wrap.
        const a = rgbOf(colors_in[0]);
        const b = rgbOf(colors_in[1]);
        break :blk try renderH(gpa, 2 * width - 1, 1, .{ a[0] << 8, a[1] << 8, a[2] << 8 }, .{ b[0] << 8, b[1] << 8, b[2] << 8 });
    };
    defer tmp.release();
    diagonalFrom(image, tmp);
    return image;
}

/// RRenderInterwovenGradient: bands of thickness1 rows of the first
/// gradient alternate with thickness2 rows of the second.
pub fn renderInterwovenGradient(gpa: Allocator, width: u32, height: u32, colors1: [2]Color, thickness1: i32, colors2: [2]Color, thickness2: i32) Error!*Image {
    const image = try Image.create(gpa, width, height, false);
    var v1: [3]i64 = undefined;
    var v2: [3]i64 = undefined;
    var d1: [3]i64 = undefined;
    var d2: [3]i64 = undefined;
    for (0..3) |c| {
        v1[c] = rgbOf(colors1[0])[c] << 16;
        v2[c] = rgbOf(colors2[0])[c] << 16;
        d1[c] = step(rgbOf(colors1[0])[c], rgbOf(colors1[1])[c], height);
        d2[c] = step(rgbOf(colors2[0])[c], rgbOf(colors2[1])[c], height);
    }
    const line: usize = width * 3;
    var k: u1 = 0;
    var l: i32 = 0;
    var ll: i32 = thickness1;
    for (0..height) |y| {
        const v = if (k == 0) v1 else v2;
        fillRow(image.data[y * line ..][0..line], hi(v[0]), hi(v[1]), hi(v[2]));
        l += 1;
        if (l == ll) {
            k ^= 1;
            ll = if (k == 0) thickness1 else thickness2;
            l = 0;
        }
        for (0..3) |c| {
            v1[c] += d1[c];
            v2[c] += d2[c];
        }
    }
    return image;
}
