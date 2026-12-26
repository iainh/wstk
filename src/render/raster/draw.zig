//! Pixel and line drawing: wrlib's draw.c, including its clipping bug on
//! the left edge, the stray alpha write on RGB images and the relative
//! polyline offset.

const std = @import("std");
const image_mod = @import("image.zig");
const Image = image_mod.Image;
const Color = image_mod.Color;

pub const PixelOperation = enum { clear, copy, normal, add, subtract };
pub const CoordinatesMode = enum { absolute, relative };
pub const Point = extern struct { x: i32, y: i32 };
pub const Segment = extern struct { x1: i32, y1: i32, x2: i32, y2: i32 };

/// RGetPixel. RGB images report alpha 255.
pub fn getPixel(image: *const Image, x: i32, y: i32) ?Color {
    if (x < 0 or x >= image.width or y < 0 or y >= image.height) return null;
    const ofs: usize = @intCast(y * @as(i32, @intCast(image.width)) + x);
    if (image.hasAlpha()) {
        const p = image.data[ofs * 4 ..][0..4];
        return .{ .red = p[0], .green = p[1], .blue = p[2], .alpha = p[3] };
    }
    const p = image.data[ofs * 3 ..][0..3];
    return .{ .red = p[0], .green = p[1], .blue = p[2], .alpha = 255 };
}

/// RPutPixel.
pub fn putPixel(image: *Image, x: i32, y: i32, color: Color) void {
    if (x < 0 or x >= image.width or y < 0 or y >= image.height) return;
    const ofs: usize = @intCast(y * @as(i32, @intCast(image.width)) + x);
    const p = image.data[ofs * image.channels() ..];
    if (color.alpha == 255) {
        p[0] = color.red;
        p[1] = color.green;
        p[2] = color.blue;
        if (image.hasAlpha()) p[3] = 255;
    } else {
        const alpha: i32 = color.alpha;
        const nalpha = 255 - alpha;
        p[0] = @intCast(@divTrunc(@as(i32, p[0]) * nalpha + @as(i32, color.red) * alpha, 256));
        p[1] = @intCast(@divTrunc(@as(i32, p[1]) * nalpha + @as(i32, color.green) * alpha, 256));
        p[2] = @intCast(@divTrunc(@as(i32, p[2]) * nalpha + @as(i32, color.blue) * alpha, 256));
        if (image.hasAlpha()) p[3] = @intCast(alpha + @divTrunc(@as(i32, p[3]) * nalpha, 256));
    }
}

/// operatePixel. On RGB images the normal operation with alpha below 255
/// still writes an alpha byte, which lands on the next pixel's red (or on
/// the slack after the last pixel), exactly as in C.
fn operatePixelAt(image: *Image, ofs: usize, op: PixelOperation, color: Color) void {
    const has_alpha = image.hasAlpha();
    const p = image.data[ofs * image.channels() ..];
    const alpha: i32 = color.alpha;
    const nalpha = 255 - alpha;
    switch (op) {
        .clear => {
            p[0] = 0;
            p[1] = 0;
            p[2] = 0;
            if (has_alpha) p[3] = 0;
        },
        .copy => {
            p[0] = color.red;
            p[1] = color.green;
            p[2] = color.blue;
            if (has_alpha) p[3] = color.alpha;
        },
        .normal => if (color.alpha == 255) {
            p[0] = color.red;
            p[1] = color.green;
            p[2] = color.blue;
            if (has_alpha) p[3] = 255;
        } else {
            p[0] = @intCast(@divTrunc(@as(i32, p[0]) * nalpha + @as(i32, color.red) * alpha, 256));
            p[1] = @intCast(@divTrunc(@as(i32, p[1]) * nalpha + @as(i32, color.green) * alpha, 256));
            p[2] = @intCast(@divTrunc(@as(i32, p[2]) * nalpha + @as(i32, color.blue) * alpha, 256));
            p[3] = @intCast(alpha + @divTrunc(@as(i32, p[3]) * nalpha, 256));
        },
        .add => {
            p[0] = @intCast(@min(255, @as(i32, color.red) + p[0]));
            p[1] = @intCast(@min(255, @as(i32, color.green) + p[1]));
            p[2] = @intCast(@min(255, @as(i32, color.blue) + p[2]));
            if (has_alpha) p[3] = @min(p[3], color.alpha);
        },
        .subtract => {
            p[0] = @intCast(@max(0, @as(i32, p[0]) - color.red));
            p[1] = @intCast(@max(0, @as(i32, p[1]) - color.green));
            p[2] = @intCast(@max(0, @as(i32, p[2]) - color.blue));
            if (has_alpha) p[3] = @min(p[3], color.alpha);
        },
    }
}

/// ROperatePixel. The point must be inside the image.
pub fn operatePixel(image: *Image, op: PixelOperation, x: i32, y: i32, color: Color) void {
    std.debug.assert(x >= 0 and x < image.width and y >= 0 and y < image.height);
    operatePixelAt(image, @intCast(y * @as(i32, @intCast(image.width)) + x), op, color);
}

/// RPutPixels.
pub fn putPixels(image: *Image, points: []const Point, mode: CoordinatesMode, color: Color) void {
    var x: i32 = 0;
    var y: i32 = 0;
    for (points) |p| {
        if (mode == .absolute) {
            x = p.x;
            y = p.y;
        } else {
            x += p.x;
            y += p.y;
        }
        putPixel(image, x, y, color);
    }
}

/// ROperatePixels.
pub fn operatePixels(image: *Image, op: PixelOperation, points: []const Point, mode: CoordinatesMode, color: Color) void {
    var x: i32 = 0;
    var y: i32 = 0;
    for (points) |p| {
        if (mode == .absolute) {
            x = p.x;
            y = p.y;
        } else {
            x += p.x;
            y += p.y;
        }
        operatePixel(image, op, x, y, color);
    }
}

const TOP = 1;
const BOT = 2;
const LEF = 4;
const RIG = 8;

fn checkOut(x: i32, y: i32, xmin: i32, ymin: i32, xmax: i32, ymax: i32) u4 {
    const v: u4 = if (y > ymax) TOP else if (y < ymin) BOT else 0;
    const h: u4 = if (x > xmax) RIG else if (x < xmin) LEF else 0;
    return v | h;
}

/// clipLineInRectangle (Cohen-Sutherland). Clipping at the left edge
/// computes y for xmax, as wrlib does.
fn clipLine(xmin: i32, ymin: i32, xmax: i32, ymax: i32, x1: *i32, y1: *i32, x2: *i32, y2: *i32) bool {
    var ocode1 = checkOut(x1.*, y1.*, xmin, ymin, xmax, ymax);
    var ocode2 = checkOut(x2.*, y2.*, xmin, ymin, xmax, ymax);
    while (true) {
        if (ocode1 == 0 and ocode2 == 0) return true;
        if (ocode1 & ocode2 != 0) return false;
        const ocode = if (ocode1 != 0) ocode1 else ocode2;
        var x: i32 = undefined;
        var y: i32 = undefined;
        if (ocode & TOP != 0) {
            x = x1.* + @divTrunc((x2.* - x1.*) * (ymax - y1.*), y2.* - y1.*);
            y = ymax;
        } else if (ocode & BOT != 0) {
            x = x1.* + @divTrunc((x2.* - x1.*) * (ymin - y1.*), y2.* - y1.*);
            y = ymin;
        } else if (ocode & RIG != 0) {
            y = y1.* + @divTrunc((y2.* - y1.*) * (xmax - x1.*), x2.* - x1.*);
            x = xmax;
        } else {
            y = y1.* + @divTrunc((y2.* - y1.*) * (xmax - x1.*), x2.* - x1.*);
            x = xmin;
        }
        if (ocode == ocode1) {
            x1.* = x;
            y1.* = y;
            ocode1 = checkOut(x, y, xmin, ymin, xmax, ymax);
        } else {
            x2.* = x;
            y2.* = y;
            ocode2 = checkOut(x, y, xmin, ymin, xmax, ymax);
        }
    }
}

/// genericLine (Bresenham). A polyline segment leaves out its last pixel.
fn genericLine(image: *Image, x0_in: i32, y0_in: i32, x1_in: i32, y1_in: i32, color: Color, op: PixelOperation, polyline: bool) void {
    var x0 = x0_in;
    var y0 = y0_in;
    var x1 = x1_in;
    var y1 = y1_in;
    const iw: i32 = @intCast(image.width);
    if (!clipLine(0, 0, iw - 1, @as(i32, @intCast(image.height)) - 1, &x0, &y0, &x1, &y1)) return;

    var du: i32 = undefined;
    var dv: i32 = undefined;
    var uofs: i32 = undefined;
    var vofs: i32 = undefined;
    if (x0 < x1) {
        du = x1 - x0;
        uofs = 1;
    } else {
        du = x0 - x1;
        uofs = -1;
    }
    if (y0 < y1) {
        dv = y1 - y0;
        vofs = iw;
    } else {
        dv = y0 - y1;
        vofs = -iw;
    }
    if (du < dv) {
        std.mem.swap(i32, &du, &dv);
        std.mem.swap(i32, &uofs, &vofs);
    }
    var err: i32 = 0;
    const du2 = du << 1;
    const dv2 = dv << 1;
    const last = if (polyline) du - 1 else du;
    var ofs: i32 = y0 * iw + x0;
    var i: i32 = 0;
    if (color.alpha == 255 or op == .copy) {
        const ch: i32 = @intCast(image.channels());
        // Horizontal lines include every row of ROperateRectangle. Like
        // the loop below, even .copy writes opaque pixels here.
        if (y0 == y1) {
            if (last < 0) return;
            const start: usize = @intCast(@min(ofs, ofs + last * uofs) * ch);
            const len: usize = @intCast((last + 1) * ch);
            return image_mod.fillPixels(image.data[start..][0..len], image.format, .rgb(color.red, color.green, color.blue));
        }
        while (i <= last) : (i += 1) {
            const p = image.data[@intCast(ofs * ch)..];
            p[0] = color.red;
            p[1] = color.green;
            p[2] = color.blue;
            if (image.hasAlpha()) p[3] = 255;
            err += dv2;
            if (err >= du) {
                ofs += vofs;
                err -= du2;
            }
            ofs += uofs;
        }
    } else {
        while (i <= last) : (i += 1) {
            operatePixelAt(image, @intCast(ofs), op, color);
            err += dv2;
            if (err >= du) {
                ofs += vofs;
                err -= du2;
            }
            ofs += uofs;
        }
    }
}

/// RDrawLine.
pub fn drawLine(image: *Image, x0: i32, y0: i32, x1: i32, y1: i32, color: Color) void {
    genericLine(image, x0, y0, x1, y1, color, .normal, false);
}

/// ROperateLine.
pub fn operateLine(image: *Image, op: PixelOperation, x0: i32, y0: i32, x1: i32, y1: i32, color: Color) void {
    genericLine(image, x0, y0, x1, y1, color, op, false);
}

/// ROperateLines. Relative coordinates add the previous point's offset,
/// not the current one, as in C. C reads before the array for a single
/// relative point; here that point is taken as absolute.
pub fn operateLines(image: *Image, op: PixelOperation, points: []const Point, mode: CoordinatesMode, color: Color) void {
    const n = points.len;
    if (n == 0) return;
    var x1 = points[0].x;
    var y1 = points[0].y;
    var x2: i32 = 0;
    var y2: i32 = 0;
    var i: usize = 1;
    while (i + 1 < n) : (i += 1) {
        if (mode == .absolute) {
            x2 = points[i].x;
            y2 = points[i].y;
        } else {
            x2 += points[i - 1].x;
            y2 += points[i - 1].y;
        }
        genericLine(image, x1, y1, x2, y2, color, op, true);
        x1 = x2;
        y1 = y2;
    }
    i = n - 1;
    if (mode == .absolute or i == 0) {
        x2 = points[i].x;
        y2 = points[i].y;
    } else {
        x2 += points[i - 1].x;
        y2 += points[i - 1].y;
    }
    const closed = points[0].x == x2 and points[0].y == y2 and n > 1;
    genericLine(image, x1, y1, x2, y2, color, op, closed);
}

/// RDrawLines.
pub fn drawLines(image: *Image, points: []const Point, mode: CoordinatesMode, color: Color) void {
    operateLines(image, .normal, points, mode, color);
}

/// ROperateRectangle: one horizontal line per row.
pub fn operateRectangle(image: *Image, op: PixelOperation, x0: i32, y0: i32, x1: i32, y1: i32, color: Color) void {
    var y = @max(y0, 0);
    while (y <= y1 and y < image.height) : (y += 1) genericLine(image, x0, y, x1, y, color, op, false);
}

/// RDrawSegments.
pub fn drawSegments(image: *Image, segs: []const Segment, color: Color) void {
    operateSegments(image, .normal, segs, color);
}

/// ROperateSegments.
pub fn operateSegments(image: *Image, op: PixelOperation, segs: []const Segment, color: Color) void {
    for (segs) |s| genericLine(image, s.x1, s.y1, s.x2, s.y2, color, op, false);
}
