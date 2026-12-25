//! Images scaled to a size other than their own, kept from one paint to
//! the next so an icon or a thumbnail is not scaled again each time it is
//! drawn. Each entry holds a reference to its source, so a source's
//! address cannot be reused while it is a key. One thread only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("image.zig").Image;
const scale = @import("scale.zig");

const ImageCache = @This();

gpa: Allocator,
entries: std.ArrayList(Entry) = .empty,
/// How an image is scaled: a program may give its own, such as one
/// that keeps transparent edges clean.
scaler: *const fn (img: *Image, w: u32, h: u32) ?*Image = smoothScale,
/// Sweeps so far; an entry remembers the last one it was drawn in.
sweeps: u32 = 0,

/// How many sweeps an image may go undrawn before it is dropped: several
/// windows share one cache and each sweeps after its own paint, so an
/// image one window did not draw this time is usually drawn again soon.
pub const max_idle = 30;

const Entry = struct { src: *Image, w: u32, h: u32, img: *Image, used: u32 };

pub fn deinit(c: *ImageCache) void {
    for (c.entries.items) |e| {
        e.src.release();
        e.img.release();
    }
    c.entries.deinit(c.gpa);
    c.* = undefined;
}

/// `img` at w x h, owned by `img` or the cache; null when it cannot be
/// scaled.
pub fn get(c: *ImageCache, img: *Image, w: u32, h: u32) ?*Image {
    if (img.width == w and img.height == h) return img;
    for (c.entries.items) |*e| if (e.src == img and e.w == w and e.h == h) {
        e.used = c.sweeps;
        return e.img;
    };
    const scaled = c.scaler(img, w, h) orelse return null;
    c.entries.append(c.gpa, .{ .src = img.retain(), .w = w, .h = h, .img = scaled, .used = c.sweeps }) catch {
        img.release();
        scaled.release();
        return null;
    };
    return scaled;
}

/// Keeps `img` at w x h, when it is there, as if it was drawn: it still
/// shows, in a part of the window that is not painted again.
pub fn touch(c: *ImageCache, img: *Image, w: u32, h: u32) void {
    for (c.entries.items) |*e| if (e.src == img and e.w == w and e.h == h) {
        e.used = c.sweeps;
    };
}

/// Drops the scaled images not drawn in the last `max_idle` sweeps. Call
/// it after painting.
pub fn sweep(c: *ImageCache) void {
    c.sweeps +%= 1;
    var i: usize = 0;
    while (i < c.entries.items.len) {
        const e = &c.entries.items[i];
        if (c.sweeps -% e.used <= max_idle) {
            i += 1;
            continue;
        }
        e.src.release();
        e.img.release();
        _ = c.entries.swapRemove(i);
    }
}

fn smoothScale(img: *Image, w: u32, h: u32) ?*Image {
    return scale.smoothScaleImage(img, w, h, .mitchell) catch null;
}

test "an image another window drew stays cached across a few sweeps, then goes" {
    const gpa = std.testing.allocator;
    var c: ImageCache = .{ .gpa = gpa };
    defer c.deinit();
    const img = try Image.create(gpa, 4, 4, false);
    defer img.release();
    const a = c.get(img, 8, 8).?;
    for (0..max_idle) |_| c.sweep();
    try std.testing.expectEqual(a, c.get(img, 8, 8).?);
    for (0..max_idle + 1) |_| c.sweep();
    try std.testing.expectEqual(@as(usize, 0), c.entries.items.len);
}
