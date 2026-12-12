//! A WMPixmap: RGB pixels and an optional 1-bit mask.

const raster = @import("../render/raster.zig");
const wings = @import("wings.zig");
const Allocator = @import("std").mem.Allocator;
const Canvas = wings.Canvas;
const Rgb = wings.Rgb;
const put = wings.put;

const Pixmap = @This();

width: u32,
height: u32,
rgb: []Rgb,
mask: ?[]bool = null,

pub fn deinit(p: *Pixmap, gpa: Allocator) void {
    gpa.free(p.rgb);
    if (p.mask) |m| gpa.free(m);
    p.* = undefined;
}

/// WMCreatePixmapFromRImage: the image's colours (an RGBA image's
/// colour channels as they are) and, for RGBA images, a mask of the
/// pixels whose alpha is above `threshold`.
pub fn fromImage(gpa: Allocator, img: *const raster.Image, threshold: u8) Allocator.Error!Pixmap {
    const n = @as(usize, img.width) * img.height;
    const px = try gpa.alloc(Rgb, n);
    errdefer gpa.free(px);
    const ch = img.channels();
    const data = img.pixels();
    for (0..n) |i| px[i] = .{ .r = data[i * ch], .g = data[i * ch + 1], .b = data[i * ch + 2] };
    var mask: ?[]bool = null;
    if (img.hasAlpha()) {
        const m = try gpa.alloc(bool, n);
        for (0..n) |i| m[i] = data[i * 4 + 3] > threshold;
        mask = m;
    }
    return .{ .width = img.width, .height = img.height, .rgb = px, .mask = mask };
}

/// WMCreateBlendedPixmapFromRImage: the image combined with `col`
/// (RCombineImageWithColor) and masked where alpha > 0.
pub fn blended(gpa: Allocator, img: *const raster.Image, col: Rgb) !Pixmap {
    const copy = try raster.cloneImage(img);
    defer copy.release();
    raster.combineImageWithColor(copy, raster.Color.rgb(col.r, col.g, col.b));
    const p = try fromImage(gpa, copy, 0);
    // RCombineImageWithColor keeps the alpha channel: the mask comes
    // from the original image.
    if (p.mask) |m| {
        const data = img.pixels();
        for (m, 0..) |*b, i| b.* = data[i * 4 + 3] > 0;
    }
    return p;
}

/// XCopyArea through the mask, to (x, y).
pub fn draw(p: *const Pixmap, cv: Canvas, x: i32, y: i32) void {
    var py: u32 = 0;
    while (py < p.height) : (py += 1) {
        var px: u32 = 0;
        while (px < p.width) : (px += 1) {
            const i = py * p.width + px;
            if (p.mask) |m| if (!m[i]) continue;
            put(cv, x + @as(i32, @intCast(px)), y + @as(i32, @intCast(py)), p.rgb[i]);
        }
    }
}
