//! Window Maker's built-in pixmaps (src/def_pixmaps.h, converted as is)
//! and the masked pixmaps it makes from them (wPixmapCreateFromXPMData).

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

    /// wPixmapCreateFromXPMData: RGetImageFromXPMData, then
    /// RConvertImageMask with threshold 128 (a pixel is drawn when its
    /// alpha is above 128).
    pub fn fromXpmData(gpa: std.mem.Allocator, data: []const []const u8) !Pixmap {
        const image = try raster.getImageFromXpmData(gpa, data);
        errdefer image.release();
        const mask = try gpa.alloc(bool, @as(usize, image.width) * image.height);
        for (mask, 0..) |*m, i| m.* = image.data[i * 4 + 3] > 128;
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
    inline for (.{ &pred_close, &pred_broken_close, &pred_kill, &pred_iconify, &next_close, &next_broken_close, &next_kill, &next_iconify }) |xpm| {
        const p = try Pixmap.fromXpmData(gpa, xpm);
        defer p.deinit(gpa);
        try std.testing.expect(p.width() > 0);
    }
    // PRED_CLOSE: black corner, grey next to it, transparent middle of the
    // top row.
    const p = try Pixmap.fromXpmData(gpa, &pred_close);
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

pub const pred_close = [_][]const u8{
    "10 10 3 1",
    " \tc #000000",
    ".\tc #616561",
    "X\tc None",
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
};

pub const pred_broken_close = [_][]const u8{
    "10 10 3 1",
    " \tc #000000",
    ".\tc #616561",
    "X\tc None",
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
};

pub const pred_kill = [_][]const u8{
    "10 10 3 1",
    " \tc #000000",
    ".\tc #616561",
    "X\tc None",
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
};

pub const pred_iconify = [_][]const u8{
    "    10    10        2            1",
    ". c #000000",
    "# c None",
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
};

pub const next_close = [_][]const u8{
    "10 10 69 1",
    " \tc None",
    ".\tc #FBFBFB",
    "+\tc #F9F9F9",
    "@\tc #F7F7F7",
    "#\tc #F4F4F4",
    "$\tc #F0F0F0",
    "%\tc #EDEDED",
    "&\tc #E8E8E8",
    "*\tc #AFAFAF",
    "=\tc #FCFCFC",
    "-\tc #8B8B8B",
    ";\tc #DEDEDE",
    ">\tc #E0E0E0",
    ",\tc #C7C7C7",
    "'\tc #999999",
    ")\tc #2B2B2B",
    "!\tc #878787",
    "~\tc #F1F1F1",
    "{\tc #222222",
    "]\tc #C2C2C2",
    "^\tc #EBEBEB",
    "/\tc #DCDCDC",
    "(\tc #9F9F9F",
    "_\tc #363636",
    ":\tc #FEFEFE",
    "<\tc #C1C1C1",
    "[\tc #232323",
    "}\tc #CFCFCF",
    "|\tc #282828",
    "1\tc #D5D5D5",
    "2\tc #FAFAFA",
    "3\tc #F6F6F6",
    "4\tc #D3D3D3",
    "5\tc #121212",
    "6\tc #BEBEBE",
    "7\tc #898989",
    "8\tc #838383",
    "9\tc #EEEEEE",
    "0\tc #E9E9E9",
    "a\tc #CDCDCD",
    "b\tc #080808",
    "c\tc #131313",
    "d\tc #A1A1A1",
    "e\tc #7F7F7F",
    "f\tc #808080",
    "g\tc #D9D9D9",
    "h\tc #8D8D8D",
    "i\tc #1D1D1D",
    "j\tc #C9C9C9",
    "k\tc #B4B4B4",
    "l\tc #191919",
    "m\tc #6A6A6A",
    "n\tc #6C6C6C",
    "o\tc #7A7A7A",
    "p\tc #B1B1B1",
    "q\tc #202020",
    "r\tc #BBBBBB",
    "s\tc #D4D4D4",
    "t\tc #151515",
    "u\tc #515151",
    "v\tc #747474",
    "w\tc #3A3A3A",
    "x\tc #CCCCCC",
    "y\tc #B3B3B3",
    "z\tc #939393",
    "A\tc #A3A3A3",
    "B\tc #919191",
    "C\tc #858585",
    "D\tc #7C7C7C",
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
};

pub const next_broken_close = [_][]const u8{
    "10 10 8 1",
    " \tc None",
    ".\tc #E0E0E0",
    "+\tc #7D7D7D",
    "@\tc #DBDBDB",
    "#\tc #BDBDBD",
    "$\tc #080808",
    "%\tc #363636",
    "&\tc #D4D4D4",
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
};

pub const next_kill = [_][]const u8{
    "10 10 64 1",
    " \tc None",
    ".\tc #FBFBFB",
    "+\tc #FAFAFA",
    "@\tc #F7F7F7",
    "#\tc #F5F5F5",
    "$\tc #F6F6F6",
    "%\tc #EEEEEE",
    "&\tc #B3B3B3",
    "*\tc #FCFCFC",
    "=\tc #8B8B8B",
    "-\tc #E3E3E3",
    ";\tc #F4F4F4",
    ">\tc #ECECEC",
    ",\tc #EAEAEA",
    "'\tc #BFBFBF",
    ")\tc #474747",
    "!\tc #A5A5A5",
    "~\tc #EFEFEF",
    "{\tc #262626",
    "]\tc #B6B6B6",
    "^\tc #B4B4B4",
    "/\tc #282828",
    "(\tc #A3A3A3",
    "_\tc #FEFEFE",
    ":\tc #E0E0E0",
    "<\tc #B8B8B8",
    "[\tc #C5C5C5",
    "}\tc #DCDCDC",
    "|\tc #D3D3D3",
    "1\tc #E4E4E4",
    "2\tc #B1B1B1",
    "3\tc #878787",
    "4\tc #D5D5D5",
    "5\tc #202020",
    "6\tc #222222",
    "7\tc #F1F1F1",
    "8\tc #959595",
    "9\tc #838383",
    "0\tc #DBDBDB",
    "a\tc #252525",
    "b\tc #E9E9E9",
    "c\tc #F0F0F0",
    "d\tc #999999",
    "e\tc #808080",
    "f\tc #9B9B9B",
    "g\tc #C2C2C2",
    "h\tc #7C7C7C",
    "i\tc #7A7A7A",
    "j\tc #232323",
    "k\tc #CCCCCC",
    "l\tc #C1C1C1",
    "m\tc #181818",
    "n\tc #404040",
    "o\tc #747474",
    "p\tc #E7E7E7",
    "q\tc #303030",
    "r\tc #C9C9C9",
    "s\tc #ACACAC",
    "t\tc #787878",
    "u\tc #141414",
    "v\tc #6C6C6C",
    "w\tc #8F8F8F",
    "x\tc #858585",
    "y\tc #7F7F7F",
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
};

pub const next_iconify = [_][]const u8{
    "10 10 72 1",
    " \tc None",
    ".\tc #FCFCFC",
    "+\tc #FAFAFA",
    "@\tc #F8F8F8",
    "#\tc #F6F6F6",
    "$\tc #F2F2F2",
    "%\tc #EFEFEF",
    "&\tc #EAEAEA",
    "*\tc #A6A6A6",
    "=\tc #FEFEFE",
    "-\tc #FDFDFD",
    ";\tc #F9F9F9",
    ">\tc #E2E2E2",
    ",\tc #CBCBCB",
    "'\tc #AFAFAF",
    ")\tc #808080",
    "!\tc #717171",
    "~\tc #FFFFFF",
    "{\tc #FBFBFB",
    "]\tc #F1F1F1",
    "^\tc #E5E5E5",
    "/\tc #CCCCCC",
    "(\tc #838383",
    "_\tc #A0A0A0",
    ":\tc #989898",
    "<\tc #8B8B8B",
    "[\tc #7F7F7F",
    "}\tc #E8E8E8",
    "|\tc #ADADAD",
    "1\tc #181818",
    "2\tc #171717",
    "3\tc #161616",
    "4\tc #141414",
    "5\tc #0A0A0A",
    "6\tc #000000",
    "7\tc #A2A2A2",
    "8\tc #747474",
    "9\tc #6C6C6C",
    "0\tc #F0F0F0",
    "a\tc #B9B9B9",
    "b\tc #B7B7B7",
    "c\tc #B1B1B1",
    "d\tc #868686",
    "e\tc #020202",
    "f\tc #EDEDED",
    "g\tc #939393",
    "h\tc #676767",
    "i\tc #696969",
    "j\tc #8E8E8E",
    "k\tc #787878",
    "l\tc #757575",
    "m\tc #777777",
    "n\tc #767676",
    "o\tc #EBEBEB",
    "p\tc #525252",
    "q\tc #626262",
    "r\tc #F3F3F3",
    "s\tc #E1E1E1",
    "t\tc #B5B5B5",
    "u\tc #5F5F5F",
    "v\tc #424242",
    "w\tc #5B5B5B",
    "x\tc #9D9D9D",
    "y\tc #969696",
    "z\tc #E4E4E4",
    "A\tc #444444",
    "B\tc #2E2E2E",
    "C\tc #A9A9A9",
    "D\tc #7C7C7C",
    "E\tc #797979",
    "F\tc #5D5D5D",
    "G\tc #646464",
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
};
