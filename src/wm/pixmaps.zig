//! Window Maker's built-in pixmaps (src/def_pixmaps.h, its XPM data
//! rewritten as Art) and the masked pixmaps it makes from them
//! (wPixmapCreateFromXPMData).

const std = @import("std");
const raster = @import("../render/raster.zig");
const Canvas = @import("../render/font.zig").Canvas;
const Rgb = @import("../render/Color.zig");

/// A part of a Pixmap's picture: a rectangle (x0, y0, x1, y1), or a
/// round-ended line (x0, y0, x1, y1, width), in the pixmap's pixels.
pub const Shape = union(enum) {
    rect: struct { box: [4]f32, ramp: Canvas.Ramp },
    line: struct { l: [5]f32, rgb: Rgb },

    /// Draws the shape with its top-left corner at (x, y).
    pub fn draw(s: Shape, cv: Canvas, x: f32, y: f32) void {
        switch (s) {
            .rect => |r| {
                var ramp = r.ramp;
                ramp.s0 += x + y;
                ramp.s1 += x + y;
                cv.rect(x + r.box[0], y + r.box[1], x + r.box[2], y + r.box[3], ramp);
            },
            .line => |n| cv.line(x + n.l[0], y + n.l[1], x + n.l[2], y + n.l[3], n.l[4], .round, n.rgb),
        }
    }
};

/// An X bitmap: rows of ceil(width / 8) bytes, least significant bit first.
pub const Xbm = struct {
    width: u32,
    height: u32,
    data: []const u8,

    pub fn bit(self: Xbm, x: u32, y: u32) bool {
        const stride = (self.width + 7) / 8;
        return (self.data[y * stride + x / 8] >> @intCast(x % 8)) & 1 != 0;
    }
};

/// A small built-in picture: one character per pixel, each listed in
/// colors with its 0xRRGGBB colour; any other character is transparent.
pub const Art = struct {
    colors: []const struct { u8, u24 },
    rows: []const []const u8,

    fn rgb(self: Art, ch: u8) ?u24 {
        for (self.colors) |entry| if (entry[0] == ch) return entry[1];
        return null;
    }
};

/// A WPixmap: an opaque image and its 1-bit shape mask.
pub const Pixmap = struct {
    image: *raster.Image,
    /// One entry per pixel, row by row; true where the pixel is drawn.
    mask: []bool,
    /// The mask as lines (x0, y0, x1, y1, width) in its pixels, for
    /// scaled chrome, when it has diagonals.
    strokes: ?[]const [5]f32 = null,
    /// The strokes end square instead of round.
    square_caps: bool = false,
    /// The picture in its own colours as shapes in its pixels, for scaled
    /// chrome, when it is shaded rather than one colour through the mask.
    shapes: ?[]const Shape = null,

    /// wPixmapCreateFromXPMData: the image, and a mask of its coloured
    /// pixels.
    pub fn fromArt(gpa: std.mem.Allocator, art: Art) !Pixmap {
        const w: u32 = @intCast(art.rows[0].len);
        const h: u32 = @intCast(art.rows.len);
        const image = try raster.Image.create(gpa, w, h, true);
        errdefer image.release();
        const mask = try gpa.alloc(bool, @as(usize, w) * h);
        const px = image.pixels();
        for (art.rows, 0..) |row, y| for (row, 0..) |ch, x| {
            const i = y * w + x;
            const v = art.rgb(ch);
            const c = v orelse 0;
            px[i * 4 ..][0..4].* = .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c), if (v == null) 0 else 0xff };
            mask[i] = v != null;
        };
        return .{ .image = image, .mask = mask };
    }

    pub fn deinit(self: Pixmap, gpa: std.mem.Allocator) void {
        gpa.free(self.mask);
        self.image.release();
    }

    pub fn width(self: Pixmap) u32 {
        return self.image.width;
    }

    pub fn height(self: Pixmap) u32 {
        return self.image.height;
    }
};

test "the built-in button pixmaps load" {
    const gpa = std.testing.allocator;
    inline for (.{ pred_close, pred_broken_close, pred_kill, pred_iconify, next_close, next_broken_close, next_kill, next_iconify }) |art| {
        const p = try Pixmap.fromArt(gpa, art);
        defer p.deinit(gpa);
        try std.testing.expect(p.width() > 0);
    }
    // PRED_CLOSE: black corner, grey next to it, transparent middle of the
    // top row.
    const p = try Pixmap.fromArt(gpa, pred_close);
    defer p.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 10), p.width());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0x61, 0x65, 0x61 }, &.{ p.image.data[0], p.image.data[1], p.image.data[2], p.image.data[4], p.image.data[5], p.image.data[6] });
    try std.testing.expect(p.mask[0] and p.mask[1] and !p.mask[2]);
    try std.testing.expect(menu_check_indicator.bit(0, 1) and !menu_check_indicator.bit(2, 1) and menu_check_indicator.bit(8, 0));
}

pub const menu_radio_indicator = Xbm{ .width = 9, .height = 9, .data = &.{ 0x10, 0x00, 0x38, 0x00, 0x7c, 0x00, 0xee, 0x00, 0xc7, 0x01, 0xee, 0x00, 0x7c, 0x00, 0x38, 0x00, 0x10, 0x00 } };

pub const menu_check_indicator = Xbm{ .width = 9, .height = 9, .data = &.{ 0x00, 0x01, 0x83, 0x01, 0xc3, 0x00, 0x63, 0x00, 0x33, 0x00, 0x1b, 0x00, 0x0f, 0x00, 0x07, 0x00, 0x03, 0x00 } };

pub const menu_mini_indicator = Xbm{ .width = 9, .height = 9, .data = &.{ 0xff, 0x01, 0xff, 0x01, 0xff, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xff, 0x01 } };

pub const menu_hide_indicator = Xbm{ .width = 9, .height = 9, .data = &.{ 0x99, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x33, 0x01 } };

pub const menu_shade_indicator = Xbm{ .width = 9, .height = 9, .data = &.{ 0xff, 0x01, 0xff, 0x01, 0xff, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 } };

pub const menu_snap_v_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0xff, 0x03 } };

pub const menu_snap_h_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0xff, 0x03, 0xff, 0x03, 0xff, 0x03, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_central_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0x79, 0x02, 0x79, 0x02, 0x79, 0x02, 0x79, 0x02, 0x79, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_rh_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0xe1, 0x02, 0xe1, 0x02, 0xe1, 0x02, 0xe1, 0x02, 0xe1, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_lh_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x1d, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_th_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0xfd, 0x02, 0xfd, 0x02, 0xfd, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_bh_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xfd, 0x02, 0xfd, 0x02, 0xfd, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_tl_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x1f, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_tr_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0xe1, 0x03, 0xe1, 0x03, 0xe1, 0x03, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xff, 0x03 } };

pub const menu_snap_bl_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0xff, 0x03 } };

pub const menu_snap_br_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0x01, 0x02, 0xe1, 0x03, 0xe1, 0x03, 0xe1, 0x03, 0xff, 0x03 } };

pub const menu_snap_tiled_indicator = Xbm{ .width = 10, .height = 9, .data = &.{ 0xff, 0x03, 0x1f, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0x1f, 0x02, 0xdf, 0x03, 0xdf, 0x03, 0xff, 0x03 } };

/// pred_close, pred_broken_close and pred_kill as Pixmap.strokes: an X,
/// its outer ends, and its middle and corners.
pub const pred_close_strokes = [_][5]f32{ .{ 1, 1, 9, 9, 2 }, .{ 9, 1, 1, 9, 2 } };
pub const pred_broken_close_strokes = [_][5]f32{ .{ 1, 1, 2.5, 2.5, 2 }, .{ 9, 1, 7.5, 2.5, 2 }, .{ 1, 9, 2.5, 7.5, 2 }, .{ 9, 9, 7.5, 7.5, 2 } };
/// pred_iconify as square-ended Pixmap.strokes: the thick top, the bottom
/// and the sides of the box.
pub const pred_iconify_strokes = [_][5]f32{ .{ 1.5, 1.5, 8.5, 1.5, 3 }, .{ 0.5, 9.5, 9.5, 9.5, 1 }, .{ 0.5, 3.5, 0.5, 8.5, 1 }, .{ 9.5, 3.5, 9.5, 8.5, 1 } };
pub const pred_kill_strokes = [_][5]f32{ .{ 1, 1, 1, 1, 2 }, .{ 9, 1, 9, 1, 2 }, .{ 1, 9, 1, 9, 2 }, .{ 9, 9, 9, 9, 2 }, .{ 4, 4, 6, 6, 2 }, .{ 6, 4, 4, 6, 2 } };

/// next_close, next_broken_close, next_kill and next_iconify as
/// Pixmap.shapes: a tile lit from the top left with a dark glyph.
fn grey(v: u8) Rgb {
    return .gray(v);
}
fn box(x0: f32, y0: f32, x1: f32, y1: f32, v: u8) Shape {
    return .{ .rect = .{ .box = .{ x0, y0, x1, y1 }, .ramp = .flat(grey(v)) } };
}
fn stroke(x0: f32, y0: f32, x1: f32, y1: f32) Shape {
    return .{ .line = .{ .l = .{ x0, y0, x1, y1, 1.05 }, .rgb = grey(0x18) } };
}
/// The tile: light, darkening past the middle towards the bottom right,
/// with a light top and left edge and a dark right and bottom edge.
const next_tile = [_]Shape{
    .{ .rect = .{ .box = .{ 0, 0, 10, 10 }, .ramp = .{ .rgb0 = grey(0xf8), .rgb1 = grey(0x70), .s0 = 9, .s1 = 16 } } },
    box(0, 0, 9, 1, 0xfa),
    box(0, 0, 1, 9, 0xfa),
    box(9, 1, 10, 10, 0x84),
    box(1, 9, 10, 10, 0x8c),
    box(9, 0, 10, 1, 0xb0),
    box(0, 9, 1, 10, 0xb0),
};
/// The four ends of an X, as in the kill and broken close buttons.
const next_x_ends = [_]Shape{
    stroke(1.6, 1.6, 2.6, 2.6),
    stroke(8.4, 1.6, 7.4, 2.6),
    stroke(1.6, 8.4, 2.6, 7.4),
    stroke(8.4, 8.4, 7.4, 7.4),
};
pub const next_close_shapes = next_tile ++ [_]Shape{ stroke(1.5, 1.5, 8.5, 8.5), stroke(8.5, 1.5, 1.5, 8.5) };
pub const next_kill_shapes = next_tile ++ next_x_ends ++ [_]Shape{box(4, 4, 6, 6, 0x18)};
/// A flat tile in shadow with only the ends of the X.
pub const next_broken_close_shapes = [_]Shape{
    box(0, 0, 10, 10, 0xe0),
    box(9, 0, 10, 10, 0x7d),
    box(0, 9, 10, 10, 0x7d),
} ++ next_x_ends;
/// A miniaturized window: its striped body under a black bar and right
/// side, lit along the right.
pub const next_iconify_shapes = next_tile ++ [_]Shape{
    box(0, 3, 6, 4, 0x9c),
    box(0, 5, 5, 6, 0xb8),
    box(0, 6, 5, 7, 0x77),
    box(0, 7, 5, 8, 0xe2),
    box(0, 8, 5, 9, 0x9c),
    box(0, 9, 5, 10, 0x7a),
    box(6, 3, 7, 9, 0xea),
    box(0, 4, 6, 5, 0x10),
    box(5, 4, 6, 10, 0x08),
};

pub const pred_close = Art{
    .colors = &.{
        .{ ' ', 0x000000 },
        .{ '.', 0x616561 },
    },
    .rows = &.{
        " .XXXXXX. ",
        ". .XXXX. .",
        "X. .XX. .X",
        "XX. .. .XX",
        "XXX.  .XXX",
        "XXX.  .XXX",
        "XX. .. .XX",
        "X. .XX. .X",
        ". .XXXX. .",
        " .XXXXXX. ",
    },
};

pub const pred_broken_close = Art{
    .colors = &.{
        .{ ' ', 0x000000 },
        .{ '.', 0x616561 },
    },
    .rows = &.{
        " .XXXXXX. ",
        ". .XXXX. .",
        "X. XXXX .X",
        "XXXXXXXXXX",
        "XXXXXXXXXX",
        "XXXXXXXXXX",
        "XXXXXXXXXX",
        "X. XXXX .X",
        ". .XXXX. .",
        " .XXXXXX. ",
    },
};

pub const pred_kill = Art{
    .colors = &.{
        .{ ' ', 0x000000 },
        .{ '.', 0x616561 },
    },
    .rows = &.{
        " .XXXXXX. ",
        ". XXXXXX .",
        "XXXXXXXXXX",
        "XXX .. XXX",
        "XXX.  .XXX",
        "XXX.  .XXX",
        "XXX .. XXX",
        "XXXXXXXXXX",
        ". XXXXXX .",
        " .XXXXXX. ",
    },
};

pub const pred_iconify = Art{
    .colors = &.{
        .{ '.', 0x000000 },
    },
    .rows = &.{
        "..........",
        "..........",
        "..........",
        ".########.",
        ".########.",
        ".########.",
        ".########.",
        ".########.",
        ".########.",
        "..........",
    },
};

pub const next_close = Art{
    .colors = &.{
        .{ '.', 0xfbfbfb },
        .{ '+', 0xf9f9f9 },
        .{ '@', 0xf7f7f7 },
        .{ '#', 0xf4f4f4 },
        .{ '$', 0xf0f0f0 },
        .{ '%', 0xededed },
        .{ '&', 0xe8e8e8 },
        .{ '*', 0xafafaf },
        .{ '=', 0xfcfcfc },
        .{ '-', 0x8b8b8b },
        .{ ';', 0xdedede },
        .{ '>', 0xe0e0e0 },
        .{ ',', 0xc7c7c7 },
        .{ '\'', 0x999999 },
        .{ ')', 0x2b2b2b },
        .{ '!', 0x878787 },
        .{ '~', 0xf1f1f1 },
        .{ '{', 0x222222 },
        .{ ']', 0xc2c2c2 },
        .{ '^', 0xebebeb },
        .{ '/', 0xdcdcdc },
        .{ '(', 0x9f9f9f },
        .{ '_', 0x363636 },
        .{ ':', 0xfefefe },
        .{ '<', 0xc1c1c1 },
        .{ '[', 0x232323 },
        .{ '}', 0xcfcfcf },
        .{ '|', 0x282828 },
        .{ '1', 0xd5d5d5 },
        .{ '2', 0xfafafa },
        .{ '3', 0xf6f6f6 },
        .{ '4', 0xd3d3d3 },
        .{ '5', 0x121212 },
        .{ '6', 0xbebebe },
        .{ '7', 0x898989 },
        .{ '8', 0x838383 },
        .{ '9', 0xeeeeee },
        .{ '0', 0xe9e9e9 },
        .{ 'a', 0xcdcdcd },
        .{ 'b', 0x080808 },
        .{ 'c', 0x131313 },
        .{ 'd', 0xa1a1a1 },
        .{ 'e', 0x7f7f7f },
        .{ 'f', 0x808080 },
        .{ 'g', 0xd9d9d9 },
        .{ 'h', 0x8d8d8d },
        .{ 'i', 0x1d1d1d },
        .{ 'j', 0xc9c9c9 },
        .{ 'k', 0xb4b4b4 },
        .{ 'l', 0x191919 },
        .{ 'm', 0x6a6a6a },
        .{ 'n', 0x6c6c6c },
        .{ 'o', 0x7a7a7a },
        .{ 'p', 0xb1b1b1 },
        .{ 'q', 0x202020 },
        .{ 'r', 0xbbbbbb },
        .{ 's', 0xd4d4d4 },
        .{ 't', 0x151515 },
        .{ 'u', 0x515151 },
        .{ 'v', 0x747474 },
        .{ 'w', 0x3a3a3a },
        .{ 'x', 0xcccccc },
        .{ 'y', 0xb3b3b3 },
        .{ 'z', 0x939393 },
        .{ 'A', 0xa3a3a3 },
        .{ 'B', 0x919191 },
        .{ 'C', 0x858585 },
        .{ 'D', 0x7c7c7c },
    },
    .rows = &.{
        "...+@#$%&*",
        "=-;#%>,')!",
        "=~{]^/(_!!",
        "=:<[}*|1(!",
        "2@345[>678",
        "@90abc6def",
        "#ghijklmno",
        "~pqrgs(tuv",
        "%wxx'-p8tn",
        "yzAB7C8enD",
    },
};

pub const next_broken_close = Art{
    .colors = &.{
        .{ '.', 0xe0e0e0 },
        .{ '+', 0x7d7d7d },
        .{ '@', 0xdbdbdb },
        .{ '#', 0xbdbdbd },
        .{ '$', 0x080808 },
        .{ '%', 0x363636 },
        .{ '&', 0xd4d4d4 },
    },
    .rows = &.{
        ".........+",
        ".+@...#+$+",
        "..$#.@+%++",
        "..###++&++",
        "...&...#++",
        "...&..#+++",
        ".@+##+%%%+",
        ".+$#@&+$%%",
        ".%##++++$%",
        "++++++++%+",
    },
};

pub const next_kill = Art{
    .colors = &.{
        .{ '.', 0xfbfbfb },
        .{ '+', 0xfafafa },
        .{ '@', 0xf7f7f7 },
        .{ '#', 0xf5f5f5 },
        .{ '$', 0xf6f6f6 },
        .{ '%', 0xeeeeee },
        .{ '&', 0xb3b3b3 },
        .{ '*', 0xfcfcfc },
        .{ '=', 0x8b8b8b },
        .{ '-', 0xe3e3e3 },
        .{ ';', 0xf4f4f4 },
        .{ '>', 0xececec },
        .{ ',', 0xeaeaea },
        .{ '\'', 0xbfbfbf },
        .{ ')', 0x474747 },
        .{ '!', 0xa5a5a5 },
        .{ '~', 0xefefef },
        .{ '{', 0x262626 },
        .{ ']', 0xb6b6b6 },
        .{ '^', 0xb4b4b4 },
        .{ '/', 0x282828 },
        .{ '(', 0xa3a3a3 },
        .{ '_', 0xfefefe },
        .{ ':', 0xe0e0e0 },
        .{ '<', 0xb8b8b8 },
        .{ '[', 0xc5c5c5 },
        .{ '}', 0xdcdcdc },
        .{ '|', 0xd3d3d3 },
        .{ '1', 0xe4e4e4 },
        .{ '2', 0xb1b1b1 },
        .{ '3', 0x878787 },
        .{ '4', 0xd5d5d5 },
        .{ '5', 0x202020 },
        .{ '6', 0x222222 },
        .{ '7', 0xf1f1f1 },
        .{ '8', 0x959595 },
        .{ '9', 0x838383 },
        .{ '0', 0xdbdbdb },
        .{ 'a', 0x252525 },
        .{ 'b', 0xe9e9e9 },
        .{ 'c', 0xf0f0f0 },
        .{ 'd', 0x999999 },
        .{ 'e', 0x808080 },
        .{ 'f', 0x9b9b9b },
        .{ 'g', 0xc2c2c2 },
        .{ 'h', 0x7c7c7c },
        .{ 'i', 0x7a7a7a },
        .{ 'j', 0x232323 },
        .{ 'k', 0xcccccc },
        .{ 'l', 0xc1c1c1 },
        .{ 'm', 0x181818 },
        .{ 'n', 0x404040 },
        .{ 'o', 0x747474 },
        .{ 'p', 0xe7e7e7 },
        .{ 'q', 0x303030 },
        .{ 'r', 0xc9c9c9 },
        .{ 's', 0xacacac },
        .{ 't', 0x787878 },
        .{ 'u', 0x141414 },
        .{ 'v', 0x6c6c6c },
        .{ 'w', 0x8f8f8f },
        .{ 'x', 0x858585 },
        .{ 'y', 0x7f7f7f },
    },
    .rows = &.{
        "...+@#$$%&",
        "*=-+;>,')!",
        "*~{];#^/((",
        "*_:<[}|123",
        "+@+456;789",
        "@~706abcde",
        "#0fg#$3ehi",
        "c=jk>%lmno",
        "pqr}s(^tuv",
        "2w!d=x9yvh",
    },
};

pub const next_iconify = Art{
    .colors = &.{
        .{ '.', 0xfcfcfc },
        .{ '+', 0xfafafa },
        .{ '@', 0xf8f8f8 },
        .{ '#', 0xf6f6f6 },
        .{ '$', 0xf2f2f2 },
        .{ '%', 0xefefef },
        .{ '&', 0xeaeaea },
        .{ '*', 0xa6a6a6 },
        .{ '=', 0xfefefe },
        .{ '-', 0xfdfdfd },
        .{ ';', 0xf9f9f9 },
        .{ '>', 0xe2e2e2 },
        .{ ',', 0xcbcbcb },
        .{ '\'', 0xafafaf },
        .{ ')', 0x808080 },
        .{ '!', 0x717171 },
        .{ '~', 0xffffff },
        .{ '{', 0xfbfbfb },
        .{ ']', 0xf1f1f1 },
        .{ '^', 0xe5e5e5 },
        .{ '/', 0xcccccc },
        .{ '(', 0x838383 },
        .{ '_', 0xa0a0a0 },
        .{ ':', 0x989898 },
        .{ '<', 0x8b8b8b },
        .{ '[', 0x7f7f7f },
        .{ '}', 0xe8e8e8 },
        .{ '|', 0xadadad },
        .{ '1', 0x181818 },
        .{ '2', 0x171717 },
        .{ '3', 0x161616 },
        .{ '4', 0x141414 },
        .{ '5', 0x0a0a0a },
        .{ '6', 0x000000 },
        .{ '7', 0xa2a2a2 },
        .{ '8', 0x747474 },
        .{ '9', 0x6c6c6c },
        .{ '0', 0xf0f0f0 },
        .{ 'a', 0xb9b9b9 },
        .{ 'b', 0xb7b7b7 },
        .{ 'c', 0xb1b1b1 },
        .{ 'd', 0x868686 },
        .{ 'e', 0x020202 },
        .{ 'f', 0xededed },
        .{ 'g', 0x939393 },
        .{ 'h', 0x676767 },
        .{ 'i', 0x696969 },
        .{ 'j', 0x8e8e8e },
        .{ 'k', 0x787878 },
        .{ 'l', 0x757575 },
        .{ 'm', 0x777777 },
        .{ 'n', 0x767676 },
        .{ 'o', 0xebebeb },
        .{ 'p', 0x525252 },
        .{ 'q', 0x626262 },
        .{ 'r', 0xf3f3f3 },
        .{ 's', 0xe1e1e1 },
        .{ 't', 0xb5b5b5 },
        .{ 'u', 0x5f5f5f },
        .{ 'v', 0x424242 },
        .{ 'w', 0x5b5b5b },
        .{ 'x', 0x9d9d9d },
        .{ 'y', 0x969696 },
        .{ 'z', 0xe4e4e4 },
        .{ 'A', 0x444444 },
        .{ 'B', 0x2e2e2e },
        .{ 'C', 0xa9a9a9 },
        .{ 'D', 0x7c7c7c },
        .{ 'E', 0x797979 },
        .{ 'F', 0x5d5d5d },
        .{ 'G', 0x646464 },
    },
    .rows = &.{
        "...+@#$%&*",
        ".=-;%>,')!",
        "-~={]^/'(!",
        "_'*:<[}|)!",
        "123456%789",
        "0abcdefghi",
        "jklmneonpq",
        "rs^>te}uvw",
        "f_xy9ezABp",
        "CDDEue7FpG",
    },
};
