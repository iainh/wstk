//! What Window Maker's panels are drawn with: a port of the parts of WINGs
//! they use (wmisc.c W_DrawRelief and W_PaintTextAndImage, wlabel.c,
//! wbutton.c, wframe.c, wtextfield.c, wbox.c, wfont.c's system fonts and
//! scale base, widgets.c's colours and built-in pixmaps). Widgets paint
//! into a canvas at their own rectangle, clipped to it as an X child
//! window clips its drawing.

const std = @import("std");
const c = @import("c");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");

const gpa = @import("../alloc.zig").gpa;
pub const Canvas = font.Canvas;

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn text(col: Rgb) font.Color {
        return font.Color.rgb8(col.r, col.g, col.b);
    }
};

/// The screen colours: WMWhiteColor, WMBlackColor, WMGrayColor
/// (0xaeba, 0xaaaa, 0xaeba) and WMDarkGrayColor (0x5144, 0x5555, 0x5144)
/// on a 24-bit TrueColor visual.
pub const white: Rgb = .{ .r = 0xff, .g = 0xff, .b = 0xff };
pub const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
pub const gray: Rgb = .{ .r = 0xae, .g = 0xaa, .b = 0xae };
pub const dark_gray: Rgb = .{ .r = 0x51, .g = 0x55, .b = 0x51 };

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
};

// ---- primitive drawing (X requests on a window) ----

fn put(cv: Canvas, x: i32, y: i32, col: Rgb) void {
    if (x < 0 or y < 0 or x >= cv.width or y >= cv.height) return;
    const o = (@as(usize, @intCast(y)) * cv.width + @as(usize, @intCast(x))) * 4;
    cv.pixels[o..][0..4].* = .{ col.r, col.g, col.b, 0xff };
}

pub fn get(cv: Canvas, x: i32, y: i32) Rgb {
    const o = (@as(usize, @intCast(y)) * cv.width + @as(usize, @intCast(x))) * 4;
    return .{ .r = cv.pixels[o], .g = cv.pixels[o + 1], .b = cv.pixels[o + 2] };
}

/// XFillRectangle.
pub fn fill(cv: Canvas, x: i32, y: i32, w: i32, h: i32, col: Rgb) void {
    var py = @max(y, 0);
    while (py < @min(y + h, @as(i32, @intCast(cv.height)))) : (py += 1) {
        var px = @max(x, 0);
        while (px < @min(x + w, @as(i32, @intCast(cv.width)))) : (px += 1) put(cv, px, py, col);
    }
}

/// XDrawLine for horizontal and vertical lines: both end points drawn.
pub fn line(cv: Canvas, x1: i32, y1: i32, x2: i32, y2: i32, col: Rgb) void {
    if (y1 == y2) {
        fill(cv, @min(x1, x2), y1, @max(x1, x2) - @min(x1, x2) + 1, 1, col);
    } else if (x1 == x2) {
        fill(cv, x1, @min(y1, y2), 1, @max(y1, y2) - @min(y1, y2) + 1, col);
    } else unreachable;
}

/// XDrawRectangle: the outline of a (w+1) x (h+1) area.
pub fn rectangle(cv: Canvas, x: i32, y: i32, w: i32, h: i32, col: Rgb) void {
    line(cv, x, y, x + w, y, col);
    line(cv, x, y + h, x + w, y + h, col);
    line(cv, x, y, x, y + h, col);
    line(cv, x + w, y, x + w, y + h, col);
}

/// A canvas for the part of `cv` at `r`: drawing outside it is dropped.
/// Paint into the returned canvas, then `commit` it.
pub const Sub = struct {
    parent: Canvas,
    r: Rect,
    cv: Canvas,

    pub fn begin(parent: Canvas, r: Rect) !Sub {
        const w: u32 = @intCast(@max(r.w, 1));
        const h: u32 = @intCast(@max(r.h, 1));
        const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
        // Text goes to the parent's log, if any, clipped to the widget.
        var cv: Canvas = .{ .width = w, .height = h, .pixels = px, .log = parent.log, .log_x = parent.log_x + r.x, .log_y = parent.log_y + r.y };
        if (parent.clip) |k| cv.clip = .{ .x0 = k.x0 - r.x, .y0 = k.y0 - r.y, .x1 = k.x1 - r.x, .y1 = k.y1 - r.y };
        cv = cv.clipped(0, 0, @intCast(w), @intCast(h));
        // Start from what is there (XClearWindow repaints the parent's
        // background; widgets that need it fill their own).
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            var x: i32 = 0;
            while (x < w) : (x += 1) {
                const sx = r.x + x;
                const sy = r.y + y;
                const col = if (sx >= 0 and sy >= 0 and sx < parent.width and sy < parent.height) get(parent, sx, sy) else black;
                put(cv, x, y, col);
            }
        }
        return .{ .parent = parent, .r = r, .cv = cv };
    }

    pub fn commit(s: Sub) void {
        defer gpa.free(s.cv.pixels);
        if (s.r.w <= 0 or s.r.h <= 0) return;
        var y: i32 = 0;
        while (y < s.r.h) : (y += 1) {
            var x: i32 = 0;
            while (x < s.r.w) : (x += 1) put(s.parent, s.r.x + x, s.r.y + y, get(s.cv, x, y));
        }
    }
};

// ---- pixmaps ----

/// A WMPixmap: RGB pixels and an optional 1-bit mask.
pub const Pixmap = struct {
    width: u32,
    height: u32,
    rgb: []Rgb,
    mask: ?[]bool = null,
    /// The picture as lines, for scaled chrome: drawn at device pixels
    /// instead of the pixels, over what is under them.
    strokes: ?[]const Stroke = null,

    /// A line one pixel wide between two pixels, ends included.
    pub const Stroke = struct { x0: u8, y0: u8, x1: u8, y1: u8, col: Rgb };

    pub fn deinit(p: *Pixmap) void {
        gpa.free(p.rgb);
        if (p.mask) |m| gpa.free(m);
        p.* = undefined;
    }

    /// renderPixmap of widgets.c: ' ' and 'w' white, '.' and 'l' gray,
    /// '%' and 'd' dark gray, anything else black. No mask.
    pub fn fromData(data: []const []const u8) !Pixmap {
        const h: u32 = @intCast(data.len);
        const w: u32 = @intCast(data[0].len);
        const px = try gpa.alloc(Rgb, @as(usize, w) * h);
        for (data, 0..) |row, y| for (row, 0..) |ch, x| {
            px[y * w + x] = switch (ch) {
                ' ', 'w' => white,
                '=', '.', 'l' => gray,
                '%', 'd' => dark_gray,
                else => black,
            };
        };
        return .{ .width = w, .height = h, .rgb = px };
    }

    /// makePixmap with a mask: as `fromData`, with '=' gray and masked
    /// out.
    pub fn fromDataMasked(data: []const []const u8) !Pixmap {
        var p = try fromData(data);
        errdefer p.deinit();
        const m = try gpa.alloc(bool, p.rgb.len);
        for (data, 0..) |row, y| for (row, 0..) |ch, x| {
            m[y * p.width + x] = ch != '=';
        };
        p.mask = m;
        return p;
    }

    /// WMCreatePixmapFromRImage: the image's colours (an RGBA image's
    /// colour channels as they are) and, for RGBA images, a mask of the
    /// pixels whose alpha is above `threshold`.
    pub fn fromImage(img: *const raster.Image, threshold: u8) !Pixmap {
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
    pub fn blended(img: *const raster.Image, col: Rgb) !Pixmap {
        const copy = try raster.cloneImage(img);
        defer copy.release();
        raster.combineImageWithColor(copy, raster.Color.rgb(col.r, col.g, col.b));
        const p = try fromImage(copy, 0);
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
        if (cv.log != null) if (p.strokes) |ls| {
            const fx: f32 = @as(f32, @floatFromInt(x)) + 0.5;
            const fy: f32 = @as(f32, @floatFromInt(y)) + 0.5;
            for (ls) |l| cv.line(fx + @as(f32, @floatFromInt(l.x0)), fy + @as(f32, @floatFromInt(l.y0)), fx + @as(f32, @floatFromInt(l.x1)), fy + @as(f32, @floatFromInt(l.y1)), 1, .round, .{ l.col.r, l.col.g, l.col.b });
            return;
        };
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
};

pub const check_button_on = [_][]const u8{
    "               %",
    " .............%#",
    " ........... .%#",
    " .......... #.%#",
    " ......... #%.%#",
    " ........ #%..%#",
    " ... #.. #%...%#",
    " ... #% #%....%#",
    " ... % #%.....%#",
    " ...  #%......%#",
    " ... #%.......%#",
    " ...#%........%#",
    " .............%#",
    " .............%#",
    " %%%%%%%%%%%%%%#",
    "%###############",
};

pub const check_button_off = [_][]const u8{
    "               %",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " .............%#",
    " %%%%%%%%%%%%%%#",
    "%###############",
};

pub const radio_button_on = [_][]const u8{
    ".....%%%%%.....",
    "...%%#####%%...",
    "..%##.....%.%..",
    ".%#%..    .....",
    ".%#.        ...",
    "%#..        .. ",
    "%#.          . ",
    "%#.          . ",
    "%#.          . ",
    "%#.          . ",
    ".%%.        . .",
    ".%..        . .",
    "..%...    .. ..",
    ".... .....  ...",
    ".....     .....",
};

pub const radio_button_off = [_][]const u8{
    ".....%%%%%.....",
    "...%%#####%%...",
    "..%##.......%..",
    ".%#%...........",
    ".%#............",
    "%#............ ",
    "%#............ ",
    "%#............ ",
    "%#............ ",
    "%#............ ",
    ".%%.......... .",
    ".%........... .",
    "..%......... ..",
    ".... .....  ...",
    ".....     .....",
};

pub const popup_indicator = [_][]const u8{
    "        #==",
    " ......%#==",
    " ......%#%%",
    " ......%#%%",
    " %%%%%%%#%%",
    "#########%%",
    "==%%%%%%%%%",
    "==%%%%%%%%%",
};

pub const button_arrow = [_][]const u8{
    "..................",
    "....##....#### ...",
    "...#.%....#... ...",
    "..#..%#####... ...",
    ".#............ ...",
    "#............. ...",
    ".#............ ...",
    "..#..          ...",
    "...#. ............",
    "....# ............",
};

/// button_arrow (`light` white) and button_arrow2 (`light` gray) as
/// lines: the highlight, the shading, then the outline.
fn returnArrowStrokes(comptime light: Rgb) [9]Pixmap.Stroke {
    return .{
        .{ .x0 = 14, .y0 = 1, .x1 = 14, .y1 = 7, .col = light },
        .{ .x0 = 5, .y0 = 7, .x1 = 14, .y1 = 7, .col = light },
        .{ .x0 = 5, .y0 = 7, .x1 = 5, .y1 = 9, .col = light },
        .{ .x0 = 5, .y0 = 1, .x1 = 5, .y1 = 3, .col = dark_gray },
        .{ .x0 = 0, .y0 = 5, .x1 = 4, .y1 = 1, .col = black },
        .{ .x0 = 0, .y0 = 5, .x1 = 4, .y1 = 9, .col = black },
        .{ .x0 = 6, .y0 = 3, .x1 = 10, .y1 = 3, .col = black },
        .{ .x0 = 10, .y0 = 1, .x1 = 10, .y1 = 3, .col = black },
        .{ .x0 = 10, .y0 = 1, .x1 = 13, .y1 = 1, .col = black },
    };
}
const button_arrow_strokes = returnArrowStrokes(white);
const button_arrow2_strokes = returnArrowStrokes(gray);

pub const button_arrow2 = [_][]const u8{
    "                  ",
    "    ##    ####.   ",
    "   # %    #   .   ",
    "  #  %#####   .   ",
    " #            .   ",
    "#             .   ",
    " #            .   ",
    "  #  ..........   ",
    "   # .            ",
    "    #.            ",
};

// ---- fonts and the screen ----

/// The WINGs configuration: SystemFont, BoldSystemFont and
/// DefaultFontSize (configuration.c's defaults).
pub const FontConfig = struct {
    system_font: []const u8 = "sans serif",
    bold_system_font: []const u8 = "sans serif:bold",
    default_font_size: i32 = 12,
};

/// A WMScreen's fonts and scale base.
pub const Screen = struct {
    lib: *font.Library,
    config: FontConfig,
    /// scrPtr->normalFont and boldFont.
    normal_font: *font.WMFont,
    bold_font: *font.WMFont,
    /// WMGetScaleBaseFromSystemFont.
    scale_width: i32,
    scale_height: i32,
    button_arrow: Pixmap,
    pushed_button_arrow: Pixmap,
    check_on: Pixmap,
    check_off: Pixmap,
    radio_on: Pixmap,
    radio_off: Pixmap,
    /// popUpIndicator, masked.
    popup_indicator: Pixmap,

    pub fn init(lib: *font.Library, config: FontConfig) !Screen {
        var s: Screen = undefined;
        s.lib = lib;
        s.config = config;
        s.normal_font = try s.systemFontOfSize(0);
        s.bold_font = s.boldSystemFontOfSize(0) catch s.normal_font.retain();
        s.scale_width = try s.normal_font.widthOfString("abcdefghijklmnopqrstuvwxyz");
        s.scale_height = @intCast(s.normal_font.height);
        s.button_arrow = try Pixmap.fromData(&button_arrow);
        s.button_arrow.strokes = &button_arrow_strokes;
        s.pushed_button_arrow = try Pixmap.fromData(&button_arrow2);
        s.pushed_button_arrow.strokes = &button_arrow2_strokes;
        s.check_on = try Pixmap.fromData(&check_button_on);
        s.check_off = try Pixmap.fromData(&check_button_off);
        s.radio_on = try Pixmap.fromData(&radio_button_on);
        s.radio_off = try Pixmap.fromData(&radio_button_off);
        s.popup_indicator = try Pixmap.fromDataMasked(&popup_indicator);
        return s;
    }

    pub fn deinit(s: *Screen) void {
        s.normal_font.release();
        s.bold_font.release();
        s.button_arrow.deinit();
        s.pushed_button_arrow.deinit();
        s.check_on.deinit();
        s.check_off.deinit();
        s.radio_on.deinit();
        s.radio_off.deinit();
        s.popup_indicator.deinit();
    }

    /// WMScaleX.
    pub fn scaleX(s: *const Screen, v: i32) i32 {
        return @intFromFloat(@as(f64, @floatFromInt(v)) / 177.0 * @as(f64, @floatFromInt(s.scale_width)) + 0.5);
    }

    /// WMScaleY.
    pub fn scaleY(s: *const Screen, v: i32) i32 {
        return @intFromFloat(@as(f64, @floatFromInt(v)) / 15.0 * @as(f64, @floatFromInt(s.scale_height)) + 0.5);
    }

    /// WMSystemFontOfSize (0: the default size).
    pub fn systemFontOfSize(s: *Screen, size: i32) !*font.WMFont {
        return s.fontOfSize(s.config.system_font, size);
    }

    /// WMBoldSystemFontOfSize.
    pub fn boldSystemFontOfSize(s: *Screen, size: i32) !*font.WMFont {
        return s.fontOfSize(s.config.bold_system_font, size);
    }

    /// makeFontOfSize, then WMCreateFont.
    fn fontOfSize(s: *Screen, name: []const u8, size: i32) !*font.WMFont {
        const spec = try makeFontOfSize(name, size, s.config.default_font_size);
        defer gpa.free(spec);
        return (try s.lib.createFont(spec)) orelse error.NoFont;
    }

    pub fn createFont(s: *Screen, name: []const u8) !*font.WMFont {
        return (try s.lib.createFont(name)) orelse error.NoFont;
    }
};

/// makeFontOfSize (wfont.c): the font name with its pixel size replaced
/// (size > 0) or defaulted (size 0), unparsed by fontconfig.
fn makeFontOfSize(name: []const u8, size: i32, default_size: i32) ![:0]u8 {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    const pattern = c.FcNameParse(z.ptr) orelse return error.BadFontName;
    defer c.FcPatternDestroy(pattern);
    var v: c.FcValue = undefined;
    if (size > 0) {
        _ = c.FcPatternDel(pattern, c.FC_PIXEL_SIZE);
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(size));
    } else if (size == 0 and c.FcPatternGet(pattern, "size", 0, &v) != c.FcResultMatch and
        c.FcPatternGet(pattern, c.FC_PIXEL_SIZE, 0, &v) != c.FcResultMatch)
    {
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(default_size));
    }
    const out = c.FcNameUnparse(pattern) orelse return error.OutOfMemory;
    defer c.FcStrFree(out);
    return gpa.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(out))), 0);
}

pub fn textWidth(f: *font.WMFont, text: []const u8) i32 {
    return f.widthOfString(text) catch 0;
}

pub fn drawString(cv: Canvas, f: *font.WMFont, col: Rgb, x: i32, y: i32, text: []const u8) void {
    f.drawString(cv, col.text(), x, y, text) catch {};
}

// ---- wmisc.c ----

pub const Relief = enum { flat, simple, raised, sunken, pushed, ridge, groove };
pub const Alignment = enum { left, center, right };
pub const ImagePosition = enum { no_image, image_only, left, right, below, above, overlaps };

/// W_DrawRelief.
pub fn drawRelief(cv: Canvas, x: i32, y: i32, width: i32, height: i32, relief: Relief) void {
    drawReliefWith(cv, x, y, width, height, relief, black, dark_gray, gray, white);
}

/// W_DrawReliefWithGC.
pub fn drawReliefWith(cv: Canvas, x: i32, y: i32, width: i32, height: i32, relief: Relief, b: Rgb, d: Rgb, l: Rgb, w: Rgb) void {
    var bgc: Rgb = undefined;
    var wgc: Rgb = undefined;
    var lgc: Rgb = undefined;
    var dgc: Rgb = undefined;
    switch (relief) {
        .simple => return rectangle(cv, x, y, width - 1, height - 1, b),
        .raised => {
            bgc = b;
            dgc = d;
            wgc = w;
            lgc = l;
        },
        .sunken => {
            wgc = d;
            lgc = b;
            bgc = w;
            dgc = l;
        },
        .pushed => {
            lgc = b;
            wgc = b;
            dgc = w;
            bgc = w;
        },
        .ridge => {
            lgc = d;
            bgc = d;
            dgc = w;
            wgc = w;
        },
        .groove => {
            wgc = d;
            dgc = d;
            lgc = w;
            bgc = w;
        },
        .flat => return,
    }
    // top left
    line(cv, x, y, x + width - 1, y, wgc);
    if (width > 2 and relief != .raised and relief != .pushed) line(cv, x + 1, y + 1, x + width - 3, y + 1, lgc);
    line(cv, x, y, x, y + height - 1, wgc);
    if (height > 2 and relief != .raised and relief != .pushed) line(cv, x + 1, y + 1, x + 1, y + height - 3, lgc);
    // bottom right
    line(cv, x, y + height - 1, x + width - 1, y + height - 1, bgc);
    if (width > 2 and relief != .pushed) line(cv, x + 1, y + height - 2, x + width - 2, y + height - 2, dgc);
    line(cv, x + width - 1, y, x + width - 1, y + height - 1, bgc);
    if (height > 2 and relief != .pushed) line(cv, x + width - 2, y + 1, x + width - 2, y + height - 2, dgc);
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

fn findNextWord(text: []const u8, limit: usize) usize {
    var len: usize = 0;
    while (len < text.len and std.mem.indexOfScalar(u8, " \t\n\r", text[len]) == null) len += 1;
    var pos = len;
    while (pos < text.len and std.mem.indexOfScalar(u8, " \t\n\r", text[pos]) != null) pos += 1;
    return @min(pos, limit);
}

/// fitText: how many bytes of `text` go on the first line.
pub fn fitText(text: []const u8, f: *font.WMFont, width: i32, wrap: bool) usize {
    const beforecrlf = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    if (!wrap or beforecrlf == 0) return beforecrlf;
    if (textWidth(f, text[0..beforecrlf]) <= width) return beforecrlf;
    var word1: usize = 0;
    var word2: usize = 0;
    while (true) {
        word2 = word1 + findNextWord(text[word1..], beforecrlf - word1);
        if (word2 >= beforecrlf) break;
        if (textWidth(f, text[0..word2]) > width) break;
        word1 = word2;
    }
    var i = word1;
    while (i < word2) : (i += 1) {
        if (textWidth(f, text[0..i]) > width) break;
    }
    const at = if (i < text.len) text[i] else 0;
    if (!isSpace(at) and word1 > 0) {
        i = word1;
    } else if (isSpace(at) and i < beforecrlf) {
        i += 1;
    }
    return i;
}

/// W_GetTextHeight.
pub fn textHeight(f: *font.WMFont, text: []const u8, width: i32, wrap: bool) i32 {
    var ptr = text;
    var h: i32 = 0;
    while (ptr.len > 0) {
        var count = fitText(ptr, f, width, wrap);
        h += @intCast(f.height);
        if (count < ptr.len and isSpace(ptr[count])) count += 1;
        ptr = ptr[count..];
    }
    return h;
}

/// W_PaintText.
pub fn paintText(cv: Canvas, f: *font.WMFont, x: i32, y_: i32, width: i32, alignment: Alignment, col: Rgb, wrap: bool, text: []const u8) void {
    var ptr = text;
    var y = y_;
    const fheight: i32 = @intCast(f.height);
    while (ptr.len > 0) {
        var count = fitText(ptr, f, width, wrap);
        const lw = textWidth(f, ptr[0..count]);
        const lx = switch (alignment) {
            .left => x,
            .right => x + width - lw,
            .center => x + @divTrunc(width - lw, 2),
        };
        drawString(cv, f, col, lx, y, ptr[0..count]);
        if (wrap and (count >= ptr.len or ptr[count] != '\n')) y += fheight;
        while (count < ptr.len and ptr[count] == '\n') {
            y += fheight;
            count += 1;
        }
        ptr = ptr[count..];
    }
}

/// W_PaintTextAndImage, into the widget's own canvas (its size is the
/// view's). `back` null keeps the background as it is (XClearWindow of a
/// gray window).
pub fn paintTextAndImage(cv: Canvas, wrap: bool, text_color: Rgb, f: *font.WMFont, relief: Relief, text: ?[]const u8, alignment: Alignment, image: ?*const Pixmap, position: ImagePosition, back: ?Rgb, ofs: i32) void {
    const vw: i32 = @intCast(cv.width);
    const vh: i32 = @intCast(cv.height);
    fill(cv, 0, 0, vw, vh, back orelse gray);
    var x: i32 = 1;
    var y: i32 = 1;
    var w: i32 = vw - 3;
    var h: i32 = vh - 3;
    if (relief == .flat) {
        x = 0;
        y = 0;
        w = vw;
        h = vh;
    }
    if (image) |img| if (position != .no_image) {
        const iw: i32 = @intCast(img.width);
        const ih: i32 = @intCast(img.height);
        var ix: i32 = 0;
        var iy: i32 = 0;
        switch (position) {
            .overlaps, .image_only => {
                ix = @divTrunc(vw - iw, 2);
                iy = @divTrunc(vh - ih, 2);
            },
            .left => {
                ix = x;
                iy = y + @divTrunc(h - ih, 2);
                x = x + iw + 5;
                y = 0;
                w -= iw + 5;
            },
            .right => {
                ix = vw - iw - x;
                iy = y + @divTrunc(h - ih, 2);
                w -= iw + 5;
            },
            .below => {
                ix = @divTrunc(vw - iw, 2);
                iy = h - ih;
                y = 0;
                h -= ih;
            },
            .above, .no_image => {
                ix = @divTrunc(vw - iw, 2);
                iy = y;
                y = ih;
                h -= ih;
            },
        }
        img.draw(cv, ix + ofs, iy + ofs);
    };
    if (position != .image_only) if (text) |t| {
        const th = textHeight(f, t, w - 8, wrap);
        paintText(cv, f, x + ofs + 4, y + ofs + @divTrunc(h - th, 2), w - 8, alignment, text_color, wrap, t);
    };
    drawRelief(cv, 0, 0, vw, vh, relief);
}

// ---- widgets ----

/// WMLabel.
pub const Label = struct {
    rect: Rect = .{ .w = 60, .h = 14 },
    text: ?[]const u8 = null,
    font: ?*font.WMFont = null,
    text_color: Rgb = black,
    alignment: Alignment = .left,
    relief: Relief = .flat,
    wrap: bool = false,
    image: ?*const Pixmap = null,
    image_position: ImagePosition = .no_image,
    /// WMSetWidgetBackgroundColor.
    back: ?Rgb = null,
    /// Unmapped.
    hidden: bool = false,

    pub fn paint(l: *const Label, scr: *const Screen, cv: Canvas) void {
        const s = Sub.begin(cv, l.rect) catch return;
        defer s.commit();
        // A label's window background is its background colour.
        fill(s.cv, 0, 0, l.rect.w, l.rect.h, l.back orelse gray);
        paintTextAndImage(s.cv, l.wrap, l.text_color, l.font orelse scr.normal_font, l.relief, l.text, l.alignment, l.image, l.image_position, l.back, 0);
    }
};

/// WMFrame, with its title at the top (WTPAtTop) in `font`, the
/// screen's normal font.
pub const Frame = struct {
    rect: Rect,
    relief: Relief = .groove,
    title: ?[]const u8 = null,
    font: ?*font.WMFont = null,
    hidden: bool = false,
    /// WMSetBalloonTextForView.
    balloon: ?[]const u8 = null,

    /// paintFrame.
    pub fn paint(f: *const Frame, cv: Canvas) void {
        const s = Sub.begin(cv, f.rect) catch return;
        defer s.commit();
        const title = f.title orelse "";
        const fnt = f.font orelse {
            drawReliefWith(s.cv, 0, 0, f.rect.w, f.rect.h, f.relief, black, dark_gray, gray, white);
            return;
        };
        const th: i32 = if (title.len > 0) @intCast(fnt.height) else 0;
        const fy = @divTrunc(th, 2);
        drawReliefWith(s.cv, 0, fy, f.rect.w, f.rect.h - fy, f.relief, black, dark_gray, gray, white);
        if (title.len == 0) return;
        // The relief is clipped out of the title's rectangle, where the
        // title is drawn on the background.
        const tw = textWidth(fnt, title);
        const tx = @divTrunc(f.rect.w - tw, 2);
        fill(s.cv, tx, 0, tw, th, gray);
        drawString(s.cv, fnt, black, tx, 0, title);
    }
};

/// WMButton.
pub const Button = struct {
    rect: Rect = .{ .w = 60, .h = 24 },
    text: ?[]const u8 = null,
    font: ?*font.WMFont = null,
    image: ?*const Pixmap = null,
    alt_image: ?*const Pixmap = null,
    image_position: ImagePosition = .no_image,
    alignment: Alignment = .center,
    bordered: bool = true,
    push_in: bool = false,
    push_light: bool = false,
    push_change: bool = false,
    state_change: bool = false,
    state_light: bool = false,
    state_push: bool = false,
    selected: bool = false,
    pushed: bool = false,
    enabled: bool = true,
    /// WMGroupButtons: radio buttons with the same nonzero group.
    group: u8 = 0,
    hidden: bool = false,
    /// WMSetBalloonTextForView.
    balloon: ?[]const u8 = null,

    /// WMCreateCommandButton (WBTMomentaryPush).
    pub fn command(rect: Rect, text: []const u8) Button {
        return .{ .rect = rect, .text = text, .push_in = true, .push_light = true };
    }

    /// WMCreateSwitchButton (WBTSwitch).
    pub fn switchButton(scr: *const Screen, rect: Rect, text: []const u8) Button {
        return .{
            .rect = rect,
            .text = text,
            .state_change = true,
            .bordered = false,
            .image = &scr.check_off,
            .alt_image = &scr.check_on,
            .alignment = .left,
            .image_position = .left,
        };
    }

    /// WMCreateRadioButton (WBTRadio).
    pub fn radio(scr: *const Screen, rect: Rect, text: []const u8) Button {
        var b = switchButton(scr, rect, text);
        b.image = &scr.radio_off;
        b.alt_image = &scr.radio_on;
        return b;
    }

    /// paintButton.
    pub fn paint(b: *const Button, scr: *const Screen, cv: Canvas) void {
        const s = Sub.begin(cv, b.rect) catch return;
        defer s.commit();
        var text_color = if (b.enabled) black else dark_gray;
        var back: ?Rgb = null;
        var image = b.image;
        var offset: i32 = 0;
        var relief: Relief = if (b.bordered) .raised else .flat;
        if (b.selected) {
            if (b.state_light) {
                back = white;
                text_color = black;
            }
            if (b.state_change) {
                if (b.alt_image) |a| image = a;
            }
            if (b.state_push and b.bordered) {
                relief = .sunken;
                offset = 1;
            }
        }
        if (b.pushed) {
            if (b.push_in) {
                relief = .pushed;
                offset = 1;
            }
            if (b.push_light) {
                back = white;
                text_color = black;
            }
            if (b.push_change) {
                if (b.alt_image) |a| image = a;
            }
        }
        paintTextAndImage(s.cv, true, text_color, b.font orelse scr.normal_font, relief, b.text, b.alignment, image, b.image_position, back, offset);
    }
};

/// WMTextField: single-line editing, left aligned, bordered and beveled.
/// The selection runs from `anchor` to `cursor` (WINGs' selection.position
/// and selection.count, with the cursor at position + count); it is empty
/// when they are equal.
pub const TextField = struct {
    rect: Rect,
    font: *font.WMFont,
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    anchor: usize = 0,
    view_position: usize = 0,
    /// offsetWidth, computed from the default height at creation and
    /// again on resize.
    offset_width: i32 = 1,
    focused: bool = false,
    cursor_on: bool = true,
    hidden: bool = false,

    pub fn init(f: *font.WMFont, rect: Rect) TextField {
        var t: TextField = .{ .rect = rect, .font = f };
        t.offset_width = @max(@divTrunc(rect.h - @as(i32, @intCast(f.height)), 2), 1);
        return t;
    }

    pub fn deinit(t: *TextField) void {
        t.text.deinit(gpa);
    }

    pub const Range = struct { start: usize, end: usize };

    /// The selection, start first.
    pub fn selection(t: *const TextField) Range {
        return .{ .start = @min(t.anchor, t.cursor), .end = @max(t.anchor, t.cursor) };
    }

    pub fn selectedText(t: *const TextField) []const u8 {
        const s = t.selection();
        return t.text.items[s.start..s.end];
    }

    /// WMSelectTextFieldRange, scrolled to show the cursor.
    pub fn select(t: *TextField, start: usize, end: usize) void {
        t.anchor = @min(start, t.text.items.len);
        t.cursor = @min(end, t.text.items.len);
        if (t.cursor < t.view_position) t.view_position = t.cursor else t.incrToFit2();
    }

    /// The release of a double click (`clicks` 2) or triple click (3):
    /// the word around the selection, else the whole text.
    pub fn selectClicks(t: *TextField, clicks: u32) void {
        const items = t.text.items;
        if (clicks >= 3) return t.select(0, items.len);
        // The word: back from the selection's start to a space or tab,
        // then on to the next one.
        var p: isize = @intCast(@min(t.anchor, items.len));
        while (p >= 0) : (p -= 1) {
            const i: usize = @intCast(p);
            if (i < items.len and (items[i] == ' ' or items[i] == '\t')) break;
        }
        const start: usize = @intCast(p + 1);
        var end = start + (t.cursor -| t.anchor);
        while (end < items.len and items[end] != ' ' and items[end] != '\t') end += 1;
        t.select(start, @min(end, items.len));
    }

    /// A Button1 press `x` pixels into the field: the cursor goes there
    /// and a new selection starts.
    pub fn press(t: *TextField, x: i32) void {
        t.cursor = t.pointToCursor(x);
        t.anchor = t.cursor;
    }

    /// Motion with Button1 held, `x` pixels into the field (outside it
    /// too): the text scrolls one character past either edge and the
    /// selection follows the pointer.
    pub fn drag(t: *TextField, x: i32) void {
        const items = t.text.items;
        if (t.view_position < items.len and x > t.usableWidth()) {
            if (t.cursor >= t.view_position and t.widthFrom(t.view_position, t.cursor) > t.usableWidth())
                t.view_position += charForward(items, t.view_position, items.len);
        } else if (t.view_position > 0 and x < 0) {
            t.view_position -= charBackward(items, t.view_position);
        }
        t.cursor = t.pointToCursor(x);
    }

    fn usableWidth(t: *const TextField) i32 {
        return t.rect.w - 2 * t.offset_width;
    }

    fn widthFrom(t: *const TextField, start: usize, end: usize) i32 {
        return textWidth(t.font, t.text.items[start..end]);
    }

    fn charForward(s: []const u8, pos: usize, limit: usize) usize {
        var p = pos + 1;
        while (p < limit and s[p] & 0xc0 == 0x80) p += 1;
        return @min(p, limit) - pos;
    }

    fn charBackward(s: []const u8, pos: usize) usize {
        if (pos == 0) return 0;
        var p = pos - 1;
        while (p > 0 and s[p] & 0xc0 == 0x80) p -= 1;
        return pos - p;
    }

    /// incrToFit.
    fn incrToFit(t: *TextField) void {
        const len = t.text.items.len;
        while (t.view_position < len and t.widthFrom(t.view_position, len) > t.usableWidth())
            t.view_position += charForward(t.text.items, t.view_position, len);
    }

    /// incrToFit2.
    fn incrToFit2(t: *TextField) void {
        while (t.view_position < t.cursor and t.widthFrom(t.view_position, t.cursor) >= t.usableWidth())
            t.view_position += charForward(t.text.items, t.view_position, t.cursor);
    }

    /// decrToFit.
    fn decrToFit(t: *TextField) void {
        var vp = t.view_position;
        while (vp > 0) {
            vp -= charBackward(t.text.items, vp);
            if (t.widthFrom(vp, t.text.items.len) >= t.usableWidth()) break;
            t.view_position = vp;
        }
    }

    /// WMSetTextFieldText.
    pub fn setText(t: *TextField, text: []const u8) void {
        t.text.clearRetainingCapacity();
        t.text.appendSlice(gpa, text) catch {};
        t.cursor = t.text.items.len;
        t.anchor = t.cursor;
        t.view_position = 0;
    }

    /// WMInsertTextFieldText at the cursor; the selection is dropped.
    pub fn insert(t: *TextField, text: []const u8) void {
        const pos = t.cursor;
        defer t.anchor = t.cursor;
        if (pos >= t.text.items.len) {
            t.text.appendSlice(gpa, text) catch return;
            t.cursor += text.len;
            t.incrToFit();
        } else {
            t.text.insertSlice(gpa, pos, text) catch return;
            t.cursor += text.len;
            t.incrToFit2();
        }
    }

    /// Typed or pasted text: it replaces the selection.
    pub fn replaceSelection(t: *TextField, text: []const u8) void {
        const s = t.selection();
        if (s.end > s.start) t.delete(s.start, s.end - s.start);
        t.insert(text);
    }

    /// Pasted text on one line: line breaks and tabs become spaces, other
    /// control characters go.
    pub fn paste(t: *TextField, text: []const u8) void {
        var one: std.ArrayList(u8) = .empty;
        defer one.deinit(gpa);
        for (std.mem.trimEnd(u8, text, "\r\n")) |ch| switch (ch) {
            '\n', '\r', '\t' => one.append(gpa, ' ') catch return,
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => {},
            else => one.append(gpa, ch) catch return,
        };
        t.replaceSelection(one.items);
    }

    /// WMDeleteTextFieldRange.
    pub fn delete(t: *TextField, pos: usize, count: usize) void {
        if (count == 0 or pos >= t.text.items.len) return;
        const n = @min(count, t.text.items.len - pos);
        t.text.replaceRange(gpa, pos, n, "") catch return;
        // A deleted selection can start before the view.
        t.view_position = @min(t.view_position, pos);
        if (t.cursor > pos) t.view_position -|= charBackward(t.text.items, t.view_position);
        t.cursor = pos;
        t.anchor = pos;
        t.decrToFit();
    }

    /// pointToCursorPosition: the cursor position for a click `x` pixels
    /// into the field.
    pub fn pointToCursor(t: *const TextField, x_: i32) usize {
        const x = x_ - 2;
        const items = t.text.items;
        if (t.widthFrom(t.view_position, items.len) <= x) return items.len;
        var prev = t.view_position;
        var pos = t.view_position;
        while (pos <= items.len) {
            if (t.widthFrom(t.view_position, pos) > x) return prev;
            if (pos == items.len) break;
            prev = pos;
            pos += charForward(items, pos, items.len);
        }
        return items.len;
    }

    pub fn setCursor(t: *TextField, pos: usize) void {
        t.cursor = @min(pos, t.text.items.len);
        t.anchor = t.cursor;
    }

    pub const Mods = struct { shift: bool = false, ctrl: bool = false };

    /// What a key did. The clipboard keys ask the caller to copy the
    /// selection, cut it (copy, then `replaceSelection("")`) or paste.
    pub const KeyResult = enum { ignored, handled, copy, cut, paste };

    /// The editing keys of handleTextFieldKeyPress: Shift with a cursor
    /// movement extends the selection, any other key ends it. WINGs has no
    /// clipboard keys; these are the usual Control-A, C, X and V, and
    /// Control-Insert, Shift-Insert and Shift-Delete.
    pub fn key(t: *TextField, sym: u32, mods: Mods, utf8: []const u8) KeyResult {
        const items = t.text.items;
        const modified = mods.shift or mods.ctrl;
        var keep = false;
        switch (sym) {
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left => {
                if (t.cursor > 0) {
                    var i = t.cursor - charBackward(items, t.cursor);
                    if (mods.ctrl) {
                        // Back to the end of the previous word.
                        while (i > 0 and items[i] != ' ') i -= 1;
                        while (i > 0 and items[i] == ' ') i -= 1;
                        i = if (i > 0) i + 1 else 0;
                    }
                    t.cursor = i;
                    if (t.cursor < t.view_position) t.view_position = t.cursor;
                }
                keep = mods.shift;
            },
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right => {
                if (t.cursor < items.len) {
                    var i = t.cursor;
                    if (mods.ctrl) {
                        while (i < items.len and items[i] != ' ') i += 1;
                        while (i < items.len and items[i] == ' ') i += 1;
                    } else i += charForward(items, i, items.len);
                    t.cursor = i;
                    t.incrToFit2();
                }
                keep = mods.shift;
            },
            c.XKB_KEY_Home, c.XKB_KEY_KP_Home => {
                if (mods.ctrl) return .ignored;
                t.cursor = 0;
                t.view_position = 0;
                keep = mods.shift;
            },
            c.XKB_KEY_End, c.XKB_KEY_KP_End => {
                if (mods.ctrl) return .ignored;
                if (t.cursor < items.len) {
                    t.cursor = items.len;
                    t.view_position = 0;
                    t.incrToFit();
                }
                keep = mods.shift;
            },
            c.XKB_KEY_BackSpace => {
                if (modified) return .ignored;
                const s = t.selection();
                if (s.end > s.start) {
                    t.delete(s.start, s.end - s.start);
                } else if (t.cursor > 0) {
                    const n = charBackward(items, t.cursor);
                    t.delete(t.cursor - n, n);
                }
            },
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => {
                if (mods.shift and !mods.ctrl) return .cut;
                if (modified) return .ignored;
                const s = t.selection();
                if (s.end > s.start) {
                    t.delete(s.start, s.end - s.start);
                } else if (t.cursor < items.len) {
                    t.delete(t.cursor, charForward(items, t.cursor, items.len));
                }
            },
            c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => {
                if (mods.ctrl and !mods.shift) return .copy;
                if (mods.shift and !mods.ctrl) return .paste;
                return .ignored;
            },
            else => {
                if (mods.ctrl) {
                    if (mods.shift) return .ignored;
                    switch (sym) {
                        c.XKB_KEY_a, c.XKB_KEY_A => t.select(0, items.len),
                        c.XKB_KEY_c, c.XKB_KEY_C => return .copy,
                        c.XKB_KEY_x, c.XKB_KEY_X => return .cut,
                        c.XKB_KEY_v, c.XKB_KEY_V => return .paste,
                        else => return .ignored,
                    }
                    return .handled;
                }
                if (utf8.len == 0 or utf8[0] < 0x20 or utf8[0] == 0x7f) return .ignored;
                t.replaceSelection(utf8);
            },
        }
        if (!keep) t.anchor = t.cursor;
        return .handled;
    }

    /// paintTextField, then paintCursor when the cursor is showing.
    pub fn paint(t: *const TextField, cv: Canvas) void {
        const s = Sub.begin(cv, t.rect) catch return;
        defer s.commit();
        const w = t.rect.w;
        const h = t.rect.h;
        fill(s.cv, 0, 0, w, h, white);
        const shown = t.text.items[t.view_position..];
        const tx = t.offset_width + 1;
        const ty = t.offset_width;
        if (shown.len > 0) drawString(s.cv, t.font, black, tx, ty, shown);
        // The selection, from the view's start at most: its text again,
        // on gray (WMDrawImageString with screen->gray).
        const sel = t.selection();
        const start = @max(sel.start, t.view_position);
        if (sel.end > start) {
            const rx = tx + t.widthFrom(t.view_position, start);
            fill(s.cv, rx, ty, t.widthFrom(start, sel.end), @intCast(t.font.height), gray);
            drawString(s.cv, t.font, black, rx, ty, t.text.items[start..sel.end]);
        }
        // drawRelief, beveled.
        line(s.cv, 0, 0, w - 1, 0, dark_gray);
        line(s.cv, 0, 1, w - 2, 1, dark_gray);
        line(s.cv, 0, 0, 0, h - 2, dark_gray);
        line(s.cv, 1, 0, 1, h - 3, dark_gray);
        line(s.cv, 0, h - 1, w - 1, h - 1, white);
        line(s.cv, 1, h - 2, w - 2, h - 2, gray);
        line(s.cv, w - 1, 0, w - 1, h - 1, white);
        line(s.cv, w - 2, 1, w - 2, h - 3, gray);
        if (t.focused and t.cursor_on) {
            // XOR with white.
            const cx = t.widthFrom(t.view_position, t.cursor) + t.offset_width + 1;
            var y = t.offset_width;
            while (y <= h - t.offset_width - 1) : (y += 1) {
                if (cx < 0 or cx >= w or y < 0 or y >= h) continue;
                const p = get(s.cv, cx, y);
                put(s.cv, cx, y, .{ .r = p.r ^ 0xff, .g = p.g ^ 0xff, .b = p.b ^ 0xff });
            }
        }
    }
};

/// WMPopUpButton (not pulling down) and its pop-up menu.
pub const PopUpButton = struct {
    pub const Item = struct { title: []const u8, enabled: bool = true };

    rect: Rect,
    items: std.ArrayList(Item) = .empty,
    selected: i32 = -1,
    enabled: bool = true,
    hidden: bool = false,
    balloon: ?[]const u8 = null,

    pub fn deinit(p: *PopUpButton) void {
        p.items.deinit(gpa);
    }

    /// WMAddPopUpButtonItem; `title` must outlive the button.
    pub fn add(p: *PopUpButton, title: []const u8) void {
        p.items.append(gpa, .{ .title = title }) catch {};
    }

    pub fn count(p: *const PopUpButton) i32 {
        return @intCast(p.items.items.len);
    }

    /// paintPopUpButton.
    pub fn paint(p: *const PopUpButton, scr: *const Screen, cv: Canvas) void {
        const s = Sub.begin(cv, p.rect) catch return;
        defer s.commit();
        const w = p.rect.w;
        const h = p.rect.h;
        fill(s.cv, 0, 0, w, h, gray);
        drawRelief(s.cv, 0, 0, w, h, .raised);
        if (p.selected >= 0 and p.selected < p.count()) {
            const fh: i32 = @intCast(scr.normal_font.height);
            paintText(s.cv, scr.normal_font, 6, @divTrunc(h - fh, 2), w, .left, if (p.enabled) black else dark_gray, false, p.items.items[@intCast(p.selected)].title);
        }
        const ind = &scr.popup_indicator;
        ind.draw(s.cv, w - @as(i32, @intCast(ind.width)) - 4, @divTrunc(h - @as(i32, @intCast(ind.height)), 2));
    }

    /// The menu's size: the button's width, one button height per item.
    pub fn menuHeight(p: *const PopUpButton) i32 {
        return p.rect.h * p.count();
    }

    /// makeMenuPixmap, then paintMenuEntry for `highlighted` (-1: none)
    /// into a canvas of the menu's size.
    pub fn paintMenu(p: *const PopUpButton, scr: *const Screen, cv: Canvas, highlighted: i32) void {
        const w = p.rect.w;
        const ih = p.rect.h;
        const f = scr.normal_font;
        const yo = @divTrunc(ih - @as(i32, @intCast(f.height)), 2);
        fill(cv, 0, 0, w, p.menuHeight(), gray);
        for (p.items.items, 0..) |it, i_| {
            const i: i32 = @intCast(i_);
            drawRelief(cv, 0, i * ih, w, ih, .raised);
            paintText(cv, f, 6, i * ih + yo, w, .left, if (it.enabled) black else dark_gray, false, it.title);
            if (i == p.selected) p.menuIndicator(scr, cv, i);
        }
        if (highlighted < 0 or highlighted >= p.count()) return;
        const y = highlighted * ih;
        fill(cv, 1, y + 1, w - 3, ih - 3, white);
        drawRelief(cv, 0, y, w, ih, .raised);
        paintText(cv, f, 6, y + yo, w, .left, black, false, p.items.items[@intCast(highlighted)].title);
        if (highlighted == p.selected) p.menuIndicator(scr, cv, highlighted);
    }

    /// The indicator beside the selected item, copied without its mask.
    fn menuIndicator(p: *const PopUpButton, scr: *const Screen, cv: Canvas, i: i32) void {
        var ind = scr.popup_indicator;
        ind.mask = null;
        const ih = p.rect.h;
        ind.draw(cv, p.rect.w - @as(i32, @intCast(ind.width)) - 4, i * ih + @divTrunc(ih - @as(i32, @intCast(ind.height)), 2));
    }
};

// ---- wbox.c ----

pub const BoxItem = struct {
    min_size: i32,
    expand: bool = false,
    space: i32 = 0,
    end: bool = false,
};

/// rearrange: lays out a box's subviews. `out` receives one rect per item,
/// relative to the box.
pub fn boxLayout(width: i32, height: i32, border: i32, horizontal: bool, items: []const BoxItem, out: []Rect) void {
    var x = border;
    var y = border;
    var w: i32 = 1;
    var h: i32 = 1;
    var xe: i32 = 0;
    var ye: i32 = 0;
    var total: i32 = 0;
    if (horizontal) {
        ye = border;
        xe = width - border;
        h = height - 2 * border;
        total = width - 2 * border;
    } else {
        xe = border;
        ye = height - border;
        w = width - 2 * border;
        total = height - 2 * border;
    }
    if (w <= 0 or h <= 0 or total <= 0) return;
    var expands: i32 = 0;
    for (items) |it| {
        total -= it.min_size + it.space;
        if (it.expand) expands += 1;
    }
    for (items, out) |it, *r| {
        if (horizontal) {
            w = it.min_size;
            if (it.expand) w += @divTrunc(total, expands);
        } else {
            h = it.min_size;
            if (it.expand) h += @divTrunc(total, expands);
        }
        if (!it.end) r.* = .{ .x = x, .y = y, .w = w, .h = h };
        r.w = w;
        r.h = h;
        if (horizontal) {
            if (it.end) xe -= w + it.space else x += w + it.space;
        } else {
            if (it.end) ye -= h + it.space else y += h + it.space;
        }
        if (it.end) {
            r.x = xe;
            r.y = ye;
        }
    }
}

test "box layout puts end items from the far edge" {
    var out: [3]Rect = undefined;
    boxLayout(400, 44, 10, true, &.{
        .{ .min_size = 80, .end = true },
        .{ .min_size = 70, .space = 5, .end = true },
        .{ .min_size = 200 },
    }, &out);
    try std.testing.expectEqual(Rect{ .x = 310, .y = 10, .w = 80, .h = 24 }, out[0]);
    try std.testing.expectEqual(Rect{ .x = 235, .y = 10, .w = 70, .h = 24 }, out[1]);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 200, .h = 24 }, out[2]);
}

/// A text field `w` pixels wide in the system's sans serif, or a skipped
/// test when there is none.
const TestField = struct {
    lib: font.Library,
    f: *font.WMFont = undefined,
    t: TextField = undefined,

    fn init(tf: *TestField, w: i32, text: []const u8) !void {
        tf.* = .{ .lib = font.Library.init(std.testing.allocator, .{ .system_config_only = true }) catch return error.SkipZigTest };
        errdefer tf.lib.deinit();
        tf.f = (try tf.lib.createFont("sans serif:pixelsize=12")) orelse return error.SkipZigTest;
        tf.t = TextField.init(tf.f, .{ .w = w, .h = 20 });
        tf.t.setText(text);
    }

    fn deinit(tf: *TestField) void {
        tf.t.deinit();
        tf.f.release();
        tf.lib.deinit();
    }
};

const shift: TextField.Mods = .{ .shift = true };
const ctrl: TextField.Mods = .{ .ctrl = true };

test "Shift with the cursor keys selects, and typing replaces the selection" {
    var tf: TestField = undefined;
    try tf.init(1000, "ls -l /tmp");
    defer tf.deinit();
    const t = &tf.t;
    // Two to the left from the end, then on to the start: the anchor
    // stays at the end.
    _ = t.key(c.XKB_KEY_Left, shift, "");
    _ = t.key(c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("mp", t.selectedText());
    _ = t.key(c.XKB_KEY_Home, shift, "");
    try std.testing.expectEqualStrings("ls -l /tmp", t.selectedText());
    // Shift-Right from the start shrinks it from the left.
    _ = t.key(c.XKB_KEY_Right, shift, "");
    try std.testing.expectEqualStrings("s -l /tmp", t.selectedText());
    // An unshifted movement ends it where the cursor went.
    _ = t.key(c.XKB_KEY_Right, .{}, "");
    try std.testing.expectEqualStrings("", t.selectedText());
    try std.testing.expectEqual(2, t.cursor);
    // Shift-End, then a typed character replaces the selection.
    _ = t.key(c.XKB_KEY_End, shift, "");
    try std.testing.expectEqualStrings(" -l /tmp", t.selectedText());
    try std.testing.expectEqual(.handled, t.key(c.XKB_KEY_x, .{}, "x"));
    try std.testing.expectEqualStrings("lsx", t.text.items);
    try std.testing.expectEqualStrings("", t.selectedText());
}

test "Backspace and Delete remove the selection, not a character beside it" {
    var tf: TestField = undefined;
    try tf.init(1000, "abcdef");
    defer tf.deinit();
    const t = &tf.t;
    t.select(4, 2);
    _ = t.key(c.XKB_KEY_BackSpace, .{}, "");
    try std.testing.expectEqualStrings("abef", t.text.items);
    try std.testing.expectEqual(2, t.cursor);
    t.select(1, 3);
    _ = t.key(c.XKB_KEY_Delete, .{}, "");
    try std.testing.expectEqualStrings("af", t.text.items);
    try std.testing.expectEqual(1, t.cursor);
    _ = t.key(c.XKB_KEY_Delete, .{}, "");
    try std.testing.expectEqualStrings("a", t.text.items);
}

test "a selection moves over whole UTF-8 characters" {
    var tf: TestField = undefined;
    try tf.init(1000, "caf\xc3\xa9 \xe2\x82\xac");
    defer tf.deinit();
    const t = &tf.t;
    _ = t.key(c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("\xe2\x82\xac", t.selectedText());
    _ = t.key(c.XKB_KEY_Left, shift, "");
    _ = t.key(c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("\xc3\xa9 \xe2\x82\xac", t.selectedText());
}

test "the control keys select all and ask for the clipboard" {
    var tf: TestField = undefined;
    try tf.init(1000, "one two");
    defer tf.deinit();
    const t = &tf.t;
    try std.testing.expectEqual(.handled, t.key(c.XKB_KEY_a, ctrl, ""));
    try std.testing.expectEqualStrings("one two", t.selectedText());
    try std.testing.expectEqual(.copy, t.key(c.XKB_KEY_c, ctrl, ""));
    try std.testing.expectEqual(.cut, t.key(c.XKB_KEY_x, ctrl, ""));
    try std.testing.expectEqual(.paste, t.key(c.XKB_KEY_v, ctrl, ""));
    try std.testing.expectEqual(.copy, t.key(c.XKB_KEY_Insert, ctrl, ""));
    try std.testing.expectEqual(.paste, t.key(c.XKB_KEY_Insert, shift, ""));
    try std.testing.expectEqual(.cut, t.key(c.XKB_KEY_Delete, shift, ""));
    // Asking leaves the text and the selection alone.
    try std.testing.expectEqualStrings("one two", t.selectedText());
    // Other control keys are not text.
    try std.testing.expectEqual(.ignored, t.key(c.XKB_KEY_q, ctrl, "\x11"));
    try std.testing.expectEqualStrings("one two", t.text.items);
}

test "Control with Left and Right moves by words as WINGs does" {
    var tf: TestField = undefined;
    try tf.init(1000, "ab  cd ef");
    defer tf.deinit();
    const t = &tf.t;
    _ = t.key(c.XKB_KEY_Left, ctrl, "");
    // Back past "ef" to the end of the word before it.
    try std.testing.expectEqual(6, t.cursor);
    _ = t.key(c.XKB_KEY_Left, ctrl, "");
    try std.testing.expectEqual(2, t.cursor);
    // From the end of "ab", over the spaces to the start of "cd".
    _ = t.key(c.XKB_KEY_Right, .{ .ctrl = true, .shift = true }, "");
    try std.testing.expectEqual(4, t.cursor);
    try std.testing.expectEqualStrings("  ", t.selectedText());
}

test "double and triple clicks select the word and the whole field" {
    var tf: TestField = undefined;
    try tf.init(1000, "run foo-bar baz");
    defer tf.deinit();
    const t = &tf.t;
    t.setCursor(6);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("foo-bar", t.selectedText());
    // At the end of the text: the last word.
    t.setCursor(15);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("baz", t.selectedText());
    // On the space before a word, WINGs takes the word after it.
    t.setCursor(3);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("foo-bar", t.selectedText());
    t.selectClicks(3);
    try std.testing.expectEqualStrings("run foo-bar baz", t.selectedText());
}

test "dragging past the right edge selects to the end and scrolls" {
    var tf: TestField = undefined;
    try tf.init(60, "abcdefghijklmnopqrstuvwxyz0123456789");
    defer tf.deinit();
    const t = &tf.t;
    t.view_position = 0;
    t.press(-10);
    try std.testing.expectEqual(0, t.cursor);
    var i: usize = 0;
    while (i < 50) : (i += 1) t.drag(200);
    try std.testing.expectEqual(t.text.items.len, t.cursor);
    try std.testing.expect(t.view_position > 0);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz0123456789", t.selectedText());
    // Deleting it all brings the view back to the start.
    _ = t.key(c.XKB_KEY_BackSpace, .{}, "");
    try std.testing.expectEqual(0, t.view_position);
    try std.testing.expectEqualStrings("", t.text.items);
}

test "pasted text goes on one line and replaces the selection" {
    var tf: TestField = undefined;
    try tf.init(1000, "echo X");
    defer tf.deinit();
    const t = &tf.t;
    t.select(5, 6);
    t.paste("a\tb\nc\x07d\r\n");
    try std.testing.expectEqualStrings("echo a b cd", t.text.items);
    try std.testing.expectEqual(t.text.items.len, t.cursor);
}

test "the selection is drawn on gray and the rest on white" {
    var tf: TestField = undefined;
    try tf.init(200, "aaaa bbbb");
    defer tf.deinit();
    const t = &tf.t;
    t.select(5, 9);
    const px = try gpa.alloc(u8, 200 * 20 * 4);
    defer gpa.free(px);
    const cv: Canvas = .{ .width = 200, .height = 20, .pixels = px };
    t.paint(cv);
    // The bottom row of the text, where neither word has ink.
    const y = t.offset_width + @as(i32, @intCast(t.font.height)) - 1;
    const tx = t.offset_width + 1;
    const a_mid = tx + @divTrunc(t.widthFrom(0, 4), 2);
    const b_mid = tx + t.widthFrom(0, 5) + @divTrunc(t.widthFrom(5, 9), 2);
    try std.testing.expectEqual(white, get(cv, a_mid, y));
    try std.testing.expectEqual(gray, get(cv, b_mid, y));
    // Past the selection's end it is white again.
    try std.testing.expectEqual(white, get(cv, tx + t.widthFrom(0, 9) + 2, y));
}
