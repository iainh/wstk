//! Workspace backgrounds as wmsetbg draws them (util/wmsetbg.c's
//! parseTexture and applyImage): a WorkspaceBack or WorkspaceSpecificBack
//! texture rendered to the screen's pixels. The X root window tiles the
//! texture's pixmap from the screen's origin, so a texture smaller than
//! the screen repeats.

const std = @import("std");
const raster = @import("../render/raster.zig");
const PropList = @import("../config/proplist.zig").PropList;
const texture = @import("texture.zig");

const Image = raster.Image;
const Color = raster.Color;
const Allocator = std.mem.Allocator;

pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

pub const Screen = struct {
    /// The size in device pixels.
    width: u32,
    height: u32,
    /// The Xinerama heads, in device pixels; the scaled pixmap textures
    /// are drawn on each.
    heads: []const Rect,
    /// SmoothWorkspaceBack (wmsetbg -S).
    smooth: bool,
    loader: texture.ImageLoader,
    /// Device pixels per logical pixel: a picture shown at its own size,
    /// centred or tiled, is drawn this much bigger.
    scale: f32 = 1,

    /// `img` at the size it shows at: itself at scale 1.
    fn ownSize(scr: Screen, img: *Image) !*Image {
        if (scr.scale == 1) return img.retain();
        const w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.width)) * scr.scale))));
        const h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.height)) * scr.scale))));
        return raster.smoothScaleImage(img, w, h, .mitchell);
    }
};

/// The screen's pixels for the texture `spec`, an RGB image to stretch
/// over the screen: of the screen's size, but one row high when every
/// row is the same and one column wide when every column is, so a solid
/// texture is one pixel. Null when wmsetbg rejects the texture and
/// leaves the background alone.
pub fn render(gpa: Allocator, spec: *const PropList, scr: Screen) ?*Image {
    const tile = parse(gpa, spec, scr) catch return null;
    const t = tile orelse return null;
    defer t.release();
    // Tiling keeps rows (or columns) the same when the tile's are.
    const one_row = sameRows(t);
    const one_col = sameColumns(t);
    const part = if (one_row or one_col)
        raster.getSubImage(t, 0, 0, if (one_col) 1 else t.width, if (one_row) 1 else t.height) catch return null
    else
        t.retain();
    defer part.release();
    return raster.makeTiledImage(part, if (one_col) 1 else scr.width, if (one_row) 1 else scr.height) catch null;
}

fn sameRows(img: *const Image) bool {
    const row: usize = @as(usize, img.width) * img.channels();
    for (1..img.height) |y| if (!std.mem.eql(u8, img.data[0..row], img.data[y * row ..][0..row])) return false;
    return true;
}

fn sameColumns(img: *const Image) bool {
    const ch: usize = img.channels();
    const row: usize = img.width * ch;
    for (0..img.height) |y| {
        const r = img.data[y * row ..][0..row];
        for (1..img.width) |x| if (!std.mem.eql(u8, r[0..ch], r[x * ch ..][0..ch])) return false;
    }
    return true;
}

fn str(spec: *const PropList, i: usize) ?[]const u8 {
    const v = spec.at(i) orelse return null;
    return v.getString();
}

fn color(spec: *const PropList, i: usize) ?Color {
    return raster.parseColor(str(spec, i) orelse return null);
}

fn gradientStyle(ch: u8) raster.GradientStyle {
    return switch (ch) {
        'h', 'H' => .horizontal,
        'v', 'V' => .vertical,
        else => .diagonal,
    };
}

/// The width and height a gradient texture renders at: a horizontal one
/// is a 32-pixel-high strip, a vertical one a 32-pixel-wide one.
fn gradientSize(style: raster.GradientStyle, scr: Screen) [2]u32 {
    return switch (style) {
        .horizontal => .{ scr.width, 32 },
        .vertical => .{ 32, scr.height },
        .diagonal => .{ scr.width, scr.height },
    };
}

/// RConvertImage: the pixmap takes the red, green and blue channels and
/// ignores alpha.
fn opaqueCopy(img: *const Image) !*Image {
    if (!img.hasAlpha()) return raster.cloneImage(img);
    const out = try Image.create(img.allocator, img.width, img.height, false);
    const n: usize = @as(usize, img.width) * img.height;
    for (0..n) |i| out.data[i * 3 ..][0..3].* = img.data[i * 4 ..][0..3].*;
    return out;
}

/// parseTexture: the texture's pixmap, which the root window tiles.
fn parse(gpa: Allocator, spec: *const PropList, scr: Screen) !?*Image {
    if (!spec.isArray() or spec.count() < 2) return null;
    const kind = str(spec, 0) orelse return null;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(kind, "solid")) {
        const col = color(spec, 1) orelse return null;
        const img = try Image.create(gpa, 8, 8, false);
        raster.fillImage(img, col);
        return img;
    }
    if (eq(kind, "hgradient") or eq(kind, "vgradient") or eq(kind, "dgradient")) {
        const from = color(spec, 1) orelse return null;
        const to = color(spec, 2) orelse return null;
        const style = gradientStyle(kind[0]);
        const size = gradientSize(style, scr);
        return try raster.renderGradient(gpa, size[0], size[1], from, to, style);
    }
    if (eq(kind, "mhgradient") or eq(kind, "mvgradient") or eq(kind, "mdgradient")) {
        // wmsetbg reads the colours from the third element on.
        var colors: std.ArrayList(Color) = .empty;
        defer colors.deinit(gpa);
        for (2..spec.count()) |i| try colors.append(gpa, color(spec, i) orelse return null);
        if (colors.items.len == 0) return null;
        const style = gradientStyle(kind[1]);
        const size = gradientSize(style, scr);
        return try raster.renderMultiGradient(gpa, size[0], size[1], colors.items, style);
    }
    if (eq(kind, "cpixmap") or eq(kind, "spixmap") or eq(kind, "fpixmap") or eq(kind, "mpixmap") or eq(kind, "tpixmap")) {
        const loaded = scr.loader.load(scr.loader.ctx, gpa, str(spec, 1) orelse return null) orelse return null;
        defer loaded.release();
        const mode = std.ascii.toUpper(kind[0]);
        // Centred and tiled pictures keep their size; the others are
        // scaled to the head from the file's pixels.
        const image = if (mode == 'C' or mode == 'T') try scr.ownSize(loaded) else loaded.retain();
        defer image.release();
        const back = color(spec, 2) orelse return null;
        // "for images with a transparent color": wmsetbg tests one byte,
        // the first pixel's alpha, and combines with black, since
        // XAllocColor succeeded.
        if (image.hasAlpha() and image.data[3] != 0) raster.combineImageWithColor(image, Color.rgb(0, 0, 0));
        if (mode == 'T') return try opaqueCopy(image);
        const canvas = try Image.create(gpa, scr.width, scr.height, false);
        errdefer canvas.release();
        raster.fillImage(canvas, back);
        for (scr.heads) |h| applyImage(canvas, image, mode, h, scr.smooth);
        return canvas;
    }
    if (eq(kind, "thgradient") or eq(kind, "tvgradient") or eq(kind, "tdgradient")) {
        if (spec.count() < 5) return null;
        const file = str(spec, 1) orelse return null;
        var opaq = std.fmt.parseInt(i32, std.mem.trim(u8, str(spec, 2) orelse return null, " "), 10) catch 0;
        // As parse_texture does for window textures.
        if (opaq < 0 or opaq > 255) opaq = 128;
        const from = color(spec, 3) orelse return null;
        const to = color(spec, 4) orelse return null;
        const loaded = scr.loader.load(scr.loader.ctx, gpa, file) orelse return null;
        defer loaded.release();
        const image = try scr.ownSize(loaded);
        defer image.release();
        const style = gradientStyle(kind[1]);
        const size: [2]u32 = switch (style) {
            .horizontal => .{ scr.width, @min(image.height, scr.height) },
            .vertical => .{ @min(image.width, scr.width), scr.height },
            .diagonal => .{ scr.width, scr.height },
        };
        const gradient = try raster.renderGradient(gpa, size[0], size[1], from, to, style);
        defer gradient.release();
        const tiled = try raster.makeTiledImage(image, size[0], size[1]);
        defer tiled.release();
        raster.combineImagesWithOpaqueness(tiled, gradient, opaq);
        return try opaqueCopy(tiled);
    }
    return null;
}

/// applyImage: scales the image for the head ('S' to fill it, 'M' to fit
/// inside it, 'F' to cover it), then centres it there, cropped to the head.
fn applyImage(canvas: *Image, image_in: *const Image, mode: u8, head: Rect, smooth: bool) void {
    const width = head.width;
    const height = head.height;
    var image = image_in;
    var scaled: ?*Image = null;
    defer if (scaled) |s| s.release();
    if (mode != 'C') {
        const iw: i32 = @intCast(image.width);
        const ih: i32 = @intCast(image.height);
        var w: i32 = width;
        var h: i32 = height;
        const wider = iw * height > ih * width;
        if (mode == 'F') {
            if (wider) {
                w = @divTrunc(height * iw, ih);
            } else {
                h = @divTrunc(width * ih, iw);
            }
        } else if (mode == 'M') {
            if (wider) {
                h = @divTrunc(width * ih, iw);
            } else {
                w = @divTrunc(height * iw, ih);
            }
        }
        if (w != iw or h != ih) {
            if (w <= 0 or h <= 0) return;
            const s = (if (smooth)
                raster.smoothScaleImage(image, @intCast(w), @intCast(h), .mitchell)
            else
                raster.scaleImage(image, @intCast(w), @intCast(h))) catch return;
            scaled = s;
            image = s;
        }
    }
    const iw: i32 = @intCast(image.width);
    const ih: i32 = @intCast(image.height);
    var x = head.x;
    var y = head.y;
    var sx: i32 = 0;
    var sy: i32 = 0;
    var w = width;
    var h = height;
    if (ih < height) {
        h = ih;
        y += @divTrunc(height - h, 2);
    } else sy = @divTrunc(ih - height, 2);
    if (iw < width) {
        w = iw;
        x += @divTrunc(width - w, 2);
    } else sx = @divTrunc(iw - width, 2);
    const ch: usize = image.channels();
    const cw: i32 = @intCast(canvas.width);
    const chh: i32 = @intCast(canvas.height);
    var row: i32 = 0;
    while (row < h) : (row += 1) {
        const dy = y + row;
        if (dy < 0 or dy >= chh) continue;
        var col: i32 = 0;
        while (col < w) : (col += 1) {
            const dx = x + col;
            if (dx < 0 or dx >= cw) continue;
            const si: usize = @intCast((sy + row) * iw + sx + col);
            const di: usize = @intCast(dy * cw + dx);
            canvas.data[di * 3 ..][0..3].* = image.data[si * ch ..][0..3].*;
        }
    }
}

test "a solid texture is one pixel" {
    const gpa = std.testing.allocator;
    const spec = try @import("../config/proplist.zig").parse(gpa, "(solid, \"rgb:50/50/75\")", null);
    defer spec.release();
    const no_images = texture.ImageLoader{ .load = struct {
        fn f(_: ?*anyopaque, _: Allocator, _: []const u8) ?*Image {
            return null;
        }
    }.f };
    const img = render(gpa, spec, .{ .width = 20, .height = 10, .heads = &.{}, .smooth = false, .loader = no_images }).?;
    defer img.release();
    try std.testing.expectEqual(@as(u32, 1), img.width);
    try std.testing.expectEqual(@as(u32, 1), img.height);
    try std.testing.expectEqualSlices(u8, &.{ 0x50, 0x50, 0x75 }, img.data[0..3]);
}

test "a vertical gradient is one column the screen's height" {
    const gpa = std.testing.allocator;
    const spec = try @import("../config/proplist.zig").parse(gpa, "(vgradient, black, white)", null);
    defer spec.release();
    const no_images = texture.ImageLoader{ .load = struct {
        fn f(_: ?*anyopaque, _: Allocator, _: []const u8) ?*Image {
            return null;
        }
    }.f };
    const img = render(gpa, spec, .{ .width = 70, .height = 50, .heads = &.{}, .smooth = false, .loader = no_images }).?;
    defer img.release();
    try std.testing.expectEqual(@as(u32, 1), img.width);
    try std.testing.expectEqual(@as(u32, 50), img.height);
    try std.testing.expect(img.data[0] < img.data[49 * 3]);
}

test "a diagonal gradient keeps the screen's size" {
    const gpa = std.testing.allocator;
    const spec = try @import("../config/proplist.zig").parse(gpa, "(dgradient, black, white)", null);
    defer spec.release();
    const no_images = texture.ImageLoader{ .load = struct {
        fn f(_: ?*anyopaque, _: Allocator, _: []const u8) ?*Image {
            return null;
        }
    }.f };
    const img = render(gpa, spec, .{ .width = 70, .height = 50, .heads = &.{}, .smooth = false, .loader = no_images }).?;
    defer img.release();
    try std.testing.expectEqual(@as(u32, 70), img.width);
    try std.testing.expectEqual(@as(u32, 50), img.height);
}
