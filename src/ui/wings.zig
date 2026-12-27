//! What Window Maker's panels are drawn with: a port of the parts of WINGs
//! they use (wmisc.c W_DrawRelief and W_PaintTextAndImage, wlabel.c,
//! wbutton.c, wframe.c, wtextfield.c, wbox.c, wfont.c's system fonts and
//! scale base, widgets.c's colours and built-in pixmaps). Widgets paint
//! into a canvas at their own rectangle, clipped to it as an X child
//! window clips its drawing. Each widget and value type has its own file;
//! this one holds the drawing they share and exports them all.

const std = @import("std");
const font = @import("../render/font.zig");

const Allocator = std.mem.Allocator;
pub const Canvas = font.Canvas;

/// The colour widgets draw in; the canvas's own.
pub const Rgb = font.Rgb;

/// The colours of the default palette, for the compositor's panels.
pub const Palette = @import("Palette.zig");
pub const white = Palette.default.white;
pub const black = Palette.default.black;
pub const gray = Palette.default.gray;
pub const dark_gray = Palette.default.dark_gray;
pub const shade = Palette.default.shade;
pub const outline = Palette.default.outline;
pub const disabled = Palette.default.disabled;
pub const mark = Palette.default.mark;
pub const focus = Palette.default.focus;
pub const selection_back = Palette.default.selection;
pub const selection_edge = Palette.default.selection_edge;
pub const accent_top = Palette.default.accent_top;
pub const accent_bottom = Palette.default.accent_bottom;

pub const Rect = @import("../render/Rect.zig");
pub const Point = @import("../render/Point.zig");

// ---- primitive drawing (X requests on a window) ----

/// One pixel, dropped outside the canvas or a view's area.
pub fn put(cv: Canvas, x: i32, y: i32, col: Rgb) void {
    cv.put(.{ .x = x, .y = y }, col);
}

/// One pixel; black outside the canvas or a view's area.
pub fn get(cv: Canvas, x: i32, y: i32) Rgb {
    return cv.get(.{ .x = x, .y = y });
}

/// Fills the rectangle with `col`.
pub fn fill(cv: Canvas, x: i32, y: i32, w: i32, h: i32, col: Rgb) void {
    cv.fill(.{ .x = x, .y = y, .w = w, .h = h }, col);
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
    cv.outline(.{ .x = x, .y = y, .w = w + 1, .h = h + 1 }, col);
}

const mix = Rgb.mix;

pub const Axis = Canvas.Axis;

/// Fills the rectangle with a gradient from `top` to `bottom` running
/// `along` the axis: down the rectangle, or across it from the left.
pub fn gradient(cv: Canvas, x: i32, y: i32, w: i32, h: i32, top: Rgb, bottom: Rgb, along: Axis) void {
    cv.gradient(.{ .x = x, .y = y, .w = w, .h = h }, top, bottom, along);
}

/// How a control's face is drawn.
pub const Face = enum { normal, pushed, disabled };

/// A control's face, as Haiku draws buttons: a soft gradient `along` the
/// axis, lighter at the top or the left, in a square one-pixel outline.
pub fn controlFace(cv: Canvas, pal: *const Palette, x: i32, y: i32, w: i32, h: i32, face: Face, along: Axis) void {
    const g = faceColors(pal, face);
    if (w <= 2 or h <= 2) return fill(cv, x, y, w, h, g.edge);
    gradient(cv, x + 1, y + 1, w - 2, h - 2, g.top, g.bottom, along);
    rectangle(cv, x, y, w - 1, h - 1, g.edge);
}

/// A face's gradient, top then bottom, and its outline.
fn faceColors(pal: *const Palette, face: Face) Palette.Face {
    return switch (face) {
        .normal => pal.face,
        .pushed => pal.face_pushed,
        .disabled => pal.face_disabled,
    };
}

/// A button's face: `controlFace` with slightly rounded corners.
pub fn buttonFace(cv: Canvas, pal: *const Palette, x: i32, y: i32, w: i32, h: i32, face: Face) void {
    const k = Corners.save(cv, x, y, w, h);
    controlFace(cv, pal, x, y, w, h, face, .vertical);
    k.round(cv, faceColors(pal, face).edge);
}

/// The pixels under a box's corners, saved before the box is drawn so
/// `round` can rebuild its corners on them. Haiku's buttons, menu fields
/// and text fields are slightly rounded.
pub const Corners = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    under: [4]Canvas.Kept,

    /// Keeps the pixels under the corners, each for itself, so a box cut
    /// by a view or a clip shows what was under the part that is drawn.
    pub fn save(cv: Canvas, x: i32, y: i32, w: i32, h: i32) Corners {
        var k: Corners = .{ .x = x, .y = y, .w = w, .h = h, .under = undefined };
        for (&k.under, 0..) |*u, i| {
            const p = k.corner(i);
            u.* = cv.keepCorner(p[0], p[1], p[2], p[3], radius);
        }
        return k;
    }

    /// The corners' radius, in logical pixels.
    pub const radius = 3;

    /// The box's outer corner `i`, past the corner pixel on the right and
    /// bottom, and the direction into the box from it.
    fn corner(k: *const Corners, i: usize) [4]f32 {
        const right = i & 1 != 0;
        const bottom = i & 2 != 0;
        return .{
            @floatFromInt(if (right) k.x + k.w else k.x),
            @floatFromInt(if (bottom) k.y + k.h else k.y),
            if (right) -1 else 1,
            if (bottom) -1 else 1,
        };
    }

    /// Rounds the box's one-pixel outline (`edge`) off each corner along
    /// an antialiased curve, showing what was under the box outside it;
    /// smooth on scaled outputs too.
    pub fn round(k: Corners, cv: Canvas, edge: Rgb) void {
        k.roundTo(cv, edge, radius);
    }

    /// `round` with a radius of `to` logical pixels, no larger than
    /// `radius`, such as a smaller one for a small box.
    pub fn roundTo(k: Corners, cv: Canvas, edge: Rgb, to: i32) void {
        const r: f32 = @floatFromInt(@min(to, @divTrunc(@min(k.w, k.h), 2)));
        if (r < 2) return;
        for (&k.under, 0..) |*u, i| {
            const p = k.corner(i);
            cv.corner(p[0], p[1], p[2], p[3], .{ .radius = r, .edge = edge, .under = u });
        }
    }
};

test "a rounded corner shows what was under it at the corner, the outline along the curve and the face inside" {
    var px: [12 * 12 * 4]u8 = @splat(0xff);
    const cv: Canvas = .{ .width = 12, .height = 12, .pixels = &px };
    const blue: Rgb = .hex(0x0000ff);
    const red: Rgb = .hex(0xff0000);
    const k = Corners.save(cv, 1, 1, 10, 10);
    fill(cv, 1, 1, 10, 10, blue);
    rectangle(cv, 1, 1, 9, 9, red);
    k.round(cv, red);
    // Each corner pixel is mostly what was under it again, not the
    // outline the box drew there.
    for ([_][2]i32{ .{ 1, 1 }, .{ 10, 1 }, .{ 1, 10 }, .{ 10, 10 } }) |p| {
        const c = get(cv, p[0], p[1]);
        try std.testing.expect(c.g >= 0xe0 and c.b >= 0xe0);
    }
    // The pixel diagonally inside the corner pixel is on the curve:
    // mostly outline, some face, none of what was under.
    const d = get(cv, 2, 2);
    try std.testing.expect(d.r > d.b and d.b > 0 and d.g < 0x20);
    // Beside the corner along the top: between the two, antialiased.
    const s = get(cv, 2, 1);
    try std.testing.expect(s.r == 0xff and s.g > 0x20 and s.g < 0xe0);
    // Past the curve the straight outline and the face are untouched.
    try std.testing.expectEqual(red, get(cv, 5, 1));
    try std.testing.expectEqual(blue, get(cv, 5, 5));
    try std.testing.expectEqual(blue, get(cv, 3, 3));
}

test "a box drawn through a clip that cuts its rounded corners is the box drawn whole" {
    const n = 16;
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        const d: u32 = @intFromFloat(n * scale);
        var whole: [32 * 32 * 4]u8 = undefined;
        var cut: [32 * 32 * 4]u8 = undefined;
        const Draw = struct {
            fn box(cv: Canvas) void {
                fill(cv, 0, 0, n, n, .hex(0x20c040));
                const k = Corners.save(cv, 1, 1, 14, 14);
                fill(cv, 1, 1, 14, 14, .hex(0xffffff));
                k.round(cv, .hex(0x000000));
            }
        };
        const len = d * d * 4;
        Draw.box(.{ .width = d, .height = d, .pixels = whole[0..len], .scale = scale });
        // In strips two pixels wide, each cutting a corner's curve apart
        // from its corner pixel.
        @memset(&cut, 0xff);
        const cv: Canvas = .{ .width = d, .height = d, .pixels = cut[0..len], .scale = scale };
        var x: i32 = 0;
        while (x < n) : (x += 2) Draw.box(cv.within(.{ .x = x, .y = 0, .w = 2, .h = n }));
        try std.testing.expectEqualSlices(u8, whole[0..len], cut[0..len]);
    }
}

/// A white well (a text field, a list) in a square outline, with a
/// one-pixel inner shadow along its top and left, or a two-pixel focus
/// ring in place of both.
pub fn well(cv: Canvas, pal: *const Palette, x: i32, y: i32, w: i32, h: i32, focused: bool) void {
    if (focused) {
        // One stroke keeps the inner and outer curves concentric, even
        // when two logical pixels span three device pixels.
        return cv.view(.{ .x = x, .y = y, .w = w, .h = h }).box(0, 0, @floatFromInt(w), @floatFromInt(h), .{
            .radius = 5,
            .edge = pal.focus,
            .edge_width = 2,
            .fill = pal.white,
            .fill_alpha = 0,
        });
    }
    rectangle(cv, x, y, w - 1, h - 1, pal.outline);
    line(cv, x + 1, y + 1, x + w - 2, y + 1, pal.well_shadow);
    line(cv, x + 1, y + 1, x + 1, y + h - 2, pal.well_shadow);
}

test "a focus ring at 1.5x covers three pixels and rounds both edges" {
    var px: [30 * 24 * 4]u8 = @splat(0xff);
    const cv: Canvas = .{ .width = 30, .height = 24, .pixels = &px };
    var scaled = cv;
    scaled.scale = 1.5;
    well(scaled, &Palette.default, 0, 0, 20, 16, true);
    for (0..3) |y| try std.testing.expectEqual(focus, get(cv, 15, @intCast(y)));
    try std.testing.expectEqual(white, get(cv, 15, 3));
    try std.testing.expectEqual(white, get(cv, 0, 0));
    try std.testing.expectEqual(focus, get(cv, 3, 3));
    const inner = get(cv, 4, 4);
    try std.testing.expect(inner.r > focus.r and inner.r < white.r);
}

/// A solid triangle pointing `dir`, about `size` pixels across, centred
/// in the rectangle; antialiased and sharp on scaled outputs.
pub const Direction = enum { up, down, left, right };
pub fn arrow(cv: Canvas, r: Rect, dir: Direction, size: f32, col: Rgb) void {
    const cx = @as(f32, @floatFromInt(r.x)) + @as(f32, @floatFromInt(r.w)) / 2;
    const cy = @as(f32, @floatFromInt(r.y)) + @as(f32, @floatFromInt(r.h)) / 2;
    const a = size / 2;
    const b = size / 4;
    const p: [3][2]f32 = switch (dir) {
        .down => .{ .{ cx - a, cy - b }, .{ cx + a, cy - b }, .{ cx, cy + b + 0.5 } },
        .up => .{ .{ cx - a, cy + b }, .{ cx + a, cy + b }, .{ cx, cy - b - 0.5 } },
        .right => .{ .{ cx - b, cy - a }, .{ cx - b, cy + a }, .{ cx + b + 0.5, cy } },
        .left => .{ .{ cx + b, cy - a }, .{ cx + b, cy + a }, .{ cx - b - 0.5, cy } },
    };
    cv.triangle(p, col);
}

/// A check mark in the square of `size` pixels at (x, y).
pub fn checkMark(cv: Canvas, x: i32, y: i32, size: i32, col: Rgb) void {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const s: f32 = @floatFromInt(size);
    const w = @max(1.5, s / 7);
    cv.line(fx + s * 0.22, fy + s * 0.52, fx + s * 0.42, fy + s * 0.74, w, .round, col);
    cv.line(fx + s * 0.42, fy + s * 0.74, fx + s * 0.80, fy + s * 0.24, w, .round, col);
}

/// A filled circle `d` pixels across with its centre at (cx, cy).
pub fn disc(cv: Canvas, cx: f32, cy: f32, d: f32, col: Rgb) void {
    cv.line(cx, cy, cx, cy, d - 1, .round, col);
}

/// Short grip lines across the middle of a scroller knob or slider thumb:
/// dark lines with a light one beside each.
pub fn grip(cv: Canvas, pal: *const Palette, r: Rect, axis: Axis, lines: i32) void {
    const vertical = axis == .vertical;
    // The dark lines, three pixels apart, are centred in `r` both ways;
    // each has its highlight after it.
    const span = 3 * (lines - 1) + 1;
    const len = @min(8, (if (vertical) r.w else r.h) - 6);
    const along = if (vertical) r.x + @divTrunc(r.w - len, 2) else r.y + @divTrunc(r.h - len, 2);
    const first = if (vertical) r.y + @divTrunc(r.h - span + 1, 2) else r.x + @divTrunc(r.w - span + 1, 2);
    var i: i32 = 0;
    while (i < lines) : (i += 1) {
        const at = first + 3 * i;
        if (vertical) {
            line(cv, along, at, along + len - 1, at, pal.outline);
            line(cv, along, at + 1, along + len - 1, at + 1, pal.white);
        } else {
            line(cv, at, along, at, along + len - 1, pal.outline);
            line(cv, at + 1, along, at + 1, along + len - 1, pal.white);
        }
    }
}

// ---- pixmaps, fonts and the screen ----

pub const Pixmap = @import("Pixmap.zig");
pub const FontConfig = @import("FontConfig.zig");
pub const Fonts = @import("Fonts.zig");

/// The pen advance of `text` in `f`; 0 when the font cannot measure it.
pub fn textWidth(f: *font.WMFont, text: []const u8) i32 {
    return f.widthOfString(text) catch 0;
}

/// Draws `text` with its top at y. Text the font cannot draw is left
/// out, so a paint does not fail for it.
pub fn drawString(cv: Canvas, f: *font.WMFont, col: Rgb, x: i32, y: i32, text: []const u8) void {
    cv.text(f, .{ .x = x, .y = y }, col, text);
}

// ---- wmisc.c ----

pub const Relief = enum { flat, simple, raised, sunken, pushed, ridge, groove };
pub const Alignment = enum { left, center, right };
pub const ImagePosition = enum { no_image, image_only, left, right, below, above, overlaps };

/// W_DrawRelief, in softer colours than WINGs' black and dark gray: an
/// outer mid gray edge and a light inner shade.
pub fn drawRelief(cv: Canvas, pal: *const Palette, x: i32, y: i32, width: i32, height: i32, relief: Relief) void {
    drawReliefWith(cv, x, y, width, height, relief, pal.dark_gray, pal.shade, pal.gray, pal.white);
}

/// A relief in the given colours: the outer dark edge `b`, the inner
/// shade `d`, the inner light `l` and the outer light `w`.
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
    // Narrower than one character: take one anyway, so the callers'
    // line loops always move on.
    if (i == 0) i = @min(beforecrlf, std.unicode.utf8ByteSequenceLength(text[0]) catch 1);
    return i;
}

/// The height `text` needs in `f`, `width` wide, wrapped when `wrap`.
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

/// The narrowest width, up to `width`, that wraps `text` over as few
/// lines as `width` does without breaking a word, so that its lines come
/// out about as long as each other and none is left with one word.
fn evenWidth(f: *font.WMFont, text: []const u8, width: i32) i32 {
    const h = textHeight(f, text, width, true);
    if (h <= f.height) return width;
    var least: i32 = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| least = @max(least, textWidth(f, word));
    var most = width;
    while (least < most) {
        const mid = least + @divTrunc(most - least, 2);
        if (textHeight(f, text, mid, true) == h) most = mid else least = mid + 1;
    }
    return most;
}

/// Draws `text` from (x, y), each line aligned in `width` and wrapped
/// there when `wrap`; centred text that wraps is broken into lines of
/// about the same length.
pub fn paintText(cv: Canvas, f: *font.WMFont, x: i32, y_: i32, width: i32, alignment: Alignment, col: Rgb, wrap: bool, text: []const u8) void {
    var ptr = text;
    var y = y_;
    const fheight: i32 = @intCast(f.height);
    const wrap_w = if (wrap and alignment == .center) evenWidth(f, text, width) else width;
    while (ptr.len > 0) {
        var count = fitText(ptr, f, wrap_w, wrap);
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

/// W_PaintTextAndImage's text and image in a widget `vw` x `vh` at the
/// canvas's (0, 0), laid out inside a border when `bordered`, on what the
/// canvas already shows.
pub fn placeTextAndImage(cv: Canvas, vw: i32, vh: i32, wrap: bool, text_color: Rgb, f: *font.WMFont, bordered: bool, text: ?[]const u8, alignment: Alignment, image: ?*const Pixmap, position: ImagePosition, ofs: i32) void {
    // Inside a one-pixel outline on every side.
    var x: i32 = 1;
    var y: i32 = 1;
    var w: i32 = vw - 2;
    var h: i32 = vh - 2;
    if (!bordered) {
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
}

// ---- widgets ----

pub const Label = @import("Label.zig");
pub const Frame = @import("Frame.zig");
pub const Button = @import("Button.zig");
pub const paintMark = Button.paintMark;
pub const TextField = @import("TextField.zig");
pub const PopUpButton = @import("PopUpButton.zig");

pub const menu_back = Palette.default.menu;
pub const menu_highlight = Palette.default.menu_highlight;
/// Where a menu item's text starts, after room for a check mark.
pub const menu_indent = 22;

// ---- wbox.c ----

pub const BoxItem = struct {
    min_size: i32,
    expand: bool = false,
    space: i32 = 0,
    end: bool = false,
};

/// rearrange: lays out a box's subviews. `out` receives one rect per item,
/// relative to the box.
pub fn boxLayout(width: i32, height: i32, border: i32, axis: Axis, items: []const BoxItem, out: []Rect) void {
    const horizontal = axis == .horizontal;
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
    boxLayout(400, 44, 10, .horizontal, &.{
        .{ .min_size = 80, .end = true },
        .{ .min_size = 70, .space = 5, .end = true },
        .{ .min_size = 200 },
    }, &out);
    try std.testing.expectEqual(Rect{ .x = 310, .y = 10, .w = 80, .h = 24 }, out[0]);
    try std.testing.expectEqual(Rect{ .x = 235, .y = 10, .w = 70, .h = 24 }, out[1]);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 200, .h = 24 }, out[2]);
}


test "a view moves what is drawn on it and keeps it inside its rectangle" {
    var px: [8 * 6 * 4]u8 = @splat(0);
    const cv: Canvas = .{ .width = 8, .height = 6, .pixels = &px };
    // 4 x 3 at (5, 2): its last column is off the canvas's right edge.
    const v = cv.view(.{ .x = 5, .y = 2, .w = 4, .h = 3 });
    fill(v, -2, -2, 10, 10, white);
    // A line through the canvas's own drawing, across and past the view.
    v.line(-10, 1.5, 20, 1.5, 1, .square, .{ .r = 1, .g = 2, .b = 3 });
    for (0..6) |y| for (0..8) |x| {
        const inside = x >= 5 and y >= 2 and y < 5;
        const want: Rgb = if (!inside) black else if (y == 3) .{ .r = 1, .g = 2, .b = 3 } else white;
        try std.testing.expectEqual(want, get(cv, @intCast(x), @intCast(y)));
    };
}

test "centred text that wraps leaves no word alone on its last line, and grows no taller" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var fonts = try Fonts.init(&lib, .{});
    defer fonts.deinit();
    const f = fonts.normal;
    const text = "mmmm mmmm mmmm mmmm mmmm mm";
    // As wide as all but the last word: greedy lines leave it alone.
    const w = textWidth(f, text[0..24]) + 1;
    const h = textHeight(f, text, w, true);
    try std.testing.expectEqual(2 * @as(i32, @intCast(f.height)), h);
    const px = try gpa.alloc(u8, @intCast(w * 3 * h * 4));
    defer gpa.free(px);
    const cv: Canvas = .{ .width = @intCast(w), .height = @intCast(3 * h), .pixels = px };
    fill(cv, 0, 0, w, 3 * h, white);
    paintText(cv, f, 0, 0, w, .center, black, true, text);
    // How far each line's ink reaches, and none under the second.
    var ink: [2]i32 = .{ 0, 0 };
    var y: i32 = 0;
    while (y < 3 * h) : (y += 1) {
        var first: ?i32 = null;
        var last: i32 = 0;
        var x: i32 = 0;
        while (x < w) : (x += 1) if (!std.meta.eql(get(cv, x, y), white)) {
            if (first == null) first = x;
            last = x;
        };
        const x0 = first orelse continue;
        try std.testing.expect(y < h);
        const row: usize = @intCast(@divTrunc(y, @as(i32, @intCast(f.height))));
        ink[row] = @max(ink[row], last - x0);
    }
    try std.testing.expect(ink[1] > @divTrunc(ink[0], 2));
}
