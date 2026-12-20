//! A picture a button or a label shows: an image drawn at a logical size,
//! resampled from the image itself to the device pixels it covers, its
//! alpha blended. An image bigger than that size stays sharp on scaled
//! outputs.

const raster = @import("../render/raster.zig");
const wings = @import("wings.zig");
const Canvas = wings.Canvas;

const Pixmap = @This();

/// The size it is drawn at, in logical pixels.
width: u32,
height: u32,
/// One reference, given up by `deinit`.
image: *raster.Image,

/// `img` drawn `width` x `height` logical pixels, by default its own
/// size. Takes a reference to it.
pub fn of(img: *raster.Image, size: ?[2]u32) Pixmap {
    const s = size orelse .{ img.width, img.height };
    return .{ .width = s[0], .height = s[1], .image = img.retain() };
}

pub fn deinit(p: *Pixmap) void {
    p.image.release();
    p.* = undefined;
}

/// Draws it with its top left at (x, y).
pub fn draw(p: *const Pixmap, cv: Canvas, x: i32, y: i32) void {
    cv.image(p.image, .{ .x = x, .y = y, .w = @intCast(p.width), .h = @intCast(p.height) });
}
