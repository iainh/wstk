//! What Window Maker's panels are drawn with: a port of the parts of WINGs
//! they use (wmisc.c W_DrawRelief and W_PaintTextAndImage, wlabel.c,
//! wbutton.c, wframe.c, wtextfield.c, wbox.c, wfont.c's system fonts and
//! scale base, widgets.c's colours and built-in pixmaps). Widgets paint
//! into a canvas at their own rectangle, clipped to it as an X child
//! window clips its drawing. Each widget and value type has its own file;
//! this one holds the drawing they share and exports them all.

const std = @import("std");
const font = @import("../render/font.zig");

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

/// The screen colours, in place of WINGs' WMWhiteColor, WMBlackColor,
/// WMGrayColor and WMDarkGrayColor: Haiku's light neutral panel gray,
/// with a mid gray for dimmed text and the outer edge of reliefs.
pub const white: Rgb = .{ .r = 0xff, .g = 0xff, .b = 0xff };
pub const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
pub const gray: Rgb = .{ .r = 0xd8, .g = 0xd8, .b = 0xd8 };
pub const dark_gray: Rgb = .{ .r = 0x80, .g = 0x80, .b = 0x80 };

/// The inner shade of reliefs and the etched lines of group frames.
pub const shade: Rgb = .{ .r = 0xb0, .g = 0xb0, .b = 0xb0 };
/// The one-pixel outline of controls (buttons, fields, check boxes).
pub const outline: Rgb = .{ .r = 0x8c, .g = 0x8c, .b = 0x8c };
/// The text of disabled controls.
pub const disabled: Rgb = .{ .r = 0x9c, .g = 0x9c, .b = 0x9c };
/// The marks in controls: check marks, arrows, grips.
pub const mark: Rgb = .{ .r = 0x30, .g = 0x30, .b = 0x30 };
/// Keyboard focus and the default button's ring (Haiku's navigation
/// colour).
pub const focus: Rgb = .{ .r = 0x22, .g = 0x4c, .b = 0xd6 };
/// The background of selected rows, cells and items.
pub const selection_back: Rgb = .{ .r = 0xc4, .g = 0xd6, .b = 0xef };
/// The edge of a selected item drawn as a highlight box.
pub const selection_edge: Rgb = .{ .r = 0x8a, .g = 0xa6, .b = 0xd0 };
/// The fill of a slider's track and a chosen radio button's dot: the top
/// and bottom of its gradient.
pub const accent_top: Rgb = .{ .r = 0x92, .g = 0xb8, .b = 0xec };
pub const accent_bottom: Rgb = .{ .r = 0x46, .g = 0x80, .b = 0xd4 };

pub const Rect = @import("Rect.zig");

// ---- primitive drawing (X requests on a window) ----

/// The pixels `cv` may set, counted from the pixels' corner: all of
/// them, or a view's area.
fn drawable(cv: Canvas) font.Canvas.Clip {
    var b: font.Canvas.Clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(cv.width), .y1 = @intCast(cv.height) };
    if (cv.area) |a| b = .{ .x0 = @max(b.x0, a.x0), .y0 = @max(b.y0, a.y0), .x1 = @min(b.x1, a.x1), .y1 = @min(b.y1, a.y1) };
    return b;
}

/// Where (x, y) on `cv` is in `cv.pixels`, or null when `cv` may not set it.
fn offset(cv: Canvas, x: i32, y: i32) ?usize {
    const b = drawable(cv);
    const px = x + cv.origin_x;
    const py = y + cv.origin_y;
    if (px < b.x0 or py < b.y0 or px >= b.x1 or py >= b.y1) return null;
    return (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
}

/// One pixel, dropped outside the canvas or a view's area.
pub fn put(cv: Canvas, x: i32, y: i32, col: Rgb) void {
    const o = offset(cv, x, y) orelse return;
    cv.pixels[o..][0..4].* = .{ col.r, col.g, col.b, 0xff };
}

/// One pixel; black outside the canvas or a view's area.
pub fn get(cv: Canvas, x: i32, y: i32) Rgb {
    const o = offset(cv, x, y) orelse return black;
    return .{ .r = cv.pixels[o], .g = cv.pixels[o + 1], .b = cv.pixels[o + 2] };
}

/// XFillRectangle.
pub fn fill(cv: Canvas, x: i32, y: i32, w: i32, h: i32, col: Rgb) void {
    const b = drawable(cv);
    const x0 = @max(x + cv.origin_x, b.x0) - cv.origin_x;
    const x1 = @min(x + w + cv.origin_x, b.x1) - cv.origin_x;
    var py = @max(y + cv.origin_y, b.y0) - cv.origin_y;
    while (py < @min(y + h + cv.origin_y, b.y1) - cv.origin_y) : (py += 1) {
        var px = x0;
        while (px < x1) : (px += 1) put(cv, px, py, col);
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

fn mix(a: Rgb, b: Rgb, num: i32, den: i32) Rgb {
    const f = struct {
        fn ch(x: u8, y: u8, n: i32, d: i32) u8 {
            return @intCast(@as(i32, x) + @divTrunc((@as(i32, y) - @as(i32, x)) * n, d));
        }
    };
    return .{ .r = f.ch(a.r, b.r, num, den), .g = f.ch(a.g, b.g, num, den), .b = f.ch(a.b, b.b, num, den) };
}

/// Fills the rectangle with a gradient from `top` to `bottom`, or from
/// left to right when `across`.
pub fn gradient(cv: Canvas, x: i32, y: i32, w: i32, h: i32, top: Rgb, bottom: Rgb, across: bool) void {
    const n = if (across) w else h;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        const col = mix(top, bottom, i, @max(n - 1, 1));
        if (across) fill(cv, x + i, y, 1, h, col) else fill(cv, x, y + i, w, 1, col);
    }
}

/// How a control's face is drawn.
pub const Face = enum { normal, pushed, disabled };

/// A control's face, as Haiku draws buttons: a soft gradient, lighter at
/// the top (at the left when `across`), in a square one-pixel outline.
pub fn controlFace(cv: Canvas, x: i32, y: i32, w: i32, h: i32, face: Face, across: bool) void {
    const g = faceColors(face);
    if (w <= 2 or h <= 2) return fill(cv, x, y, w, h, g[2]);
    gradient(cv, x + 1, y + 1, w - 2, h - 2, g[0], g[1], across);
    rectangle(cv, x, y, w - 1, h - 1, g[2]);
}

/// A face's gradient, top then bottom, and its outline.
fn faceColors(face: Face) [3]Rgb {
    return switch (face) {
        .normal => .{ .{ .r = 0xfa, .g = 0xfa, .b = 0xfa }, .{ .r = 0xdc, .g = 0xdc, .b = 0xdc }, outline },
        .pushed => .{ .{ .r = 0xc2, .g = 0xc2, .b = 0xc2 }, .{ .r = 0xd4, .g = 0xd4, .b = 0xd4 }, .{ .r = 0x70, .g = 0x70, .b = 0x70 } },
        .disabled => .{ .{ .r = 0xec, .g = 0xec, .b = 0xec }, .{ .r = 0xe0, .g = 0xe0, .b = 0xe0 }, .{ .r = 0xb8, .g = 0xb8, .b = 0xb8 } },
    };
}

/// A button's face: `controlFace` with slightly rounded corners.
pub fn buttonFace(cv: Canvas, x: i32, y: i32, w: i32, h: i32, face: Face) void {
    const k = Corners.save(cv, x, y, w, h);
    controlFace(cv, x, y, w, h, face, false);
    k.round(cv, faceColors(face)[2]);
}

/// The pixels under a box's corners, saved before the box is drawn so
/// `round` can rebuild its corners on them. Haiku's buttons, menu fields
/// and text fields are slightly rounded.
pub const Corners = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    under: [4]Rgb,

    pub fn save(cv: Canvas, x: i32, y: i32, w: i32, h: i32) Corners {
        var k: Corners = .{ .x = x, .y = y, .w = w, .h = h, .under = undefined };
        for (&k.under, 0..) |*u, i| {
            const p = k.corner(i);
            u.* = if (offset(cv, p[0], p[1]) != null) get(cv, p[0], p[1]) else gray;
        }
        return k;
    }

    /// Corner `i`'s pixel and the direction into the box from it.
    fn corner(k: Corners, i: usize) [4]i32 {
        const right = i & 1 != 0;
        const bottom = i & 2 != 0;
        return .{
            if (right) k.x + k.w - 1 else k.x,
            if (bottom) k.y + k.h - 1 else k.y,
            if (right) -1 else 1,
            if (bottom) -1 else 1,
        };
    }

    /// Rounds the box's one-pixel outline (`edge`) off each corner: the
    /// corner pixel shows what was under it, the outline turns on the
    /// pixel diagonally inside, and the two pixels beside the corner
    /// blend the outline with what was under.
    pub fn round(k: Corners, cv: Canvas, edge: Rgb) void {
        if (k.w < 4 or k.h < 4) return;
        for (k.under, 0..) |u, i| {
            const p = k.corner(i);
            const m = mix(u, edge, 1, 2);
            put(cv, p[0], p[1], u);
            put(cv, p[0] + p[2], p[1], m);
            put(cv, p[0], p[1] + p[3], m);
            put(cv, p[0] + p[2], p[1] + p[3], edge);
        }
    }
};

/// A white well (a text field, a list) in a square outline, with a
/// one-pixel inner shadow along its top and left, or a two-pixel focus
/// ring in place of both.
pub fn well(cv: Canvas, x: i32, y: i32, w: i32, h: i32, focused: bool) void {
    if (focused) {
        rectangle(cv, x, y, w - 1, h - 1, focus);
        rectangle(cv, x + 1, y + 1, w - 3, h - 3, focus);
        return;
    }
    rectangle(cv, x, y, w - 1, h - 1, outline);
    line(cv, x + 1, y + 1, x + w - 2, y + 1, .{ .r = 0xe4, .g = 0xe4, .b = 0xe4 });
    line(cv, x + 1, y + 1, x + 1, y + h - 2, .{ .r = 0xe4, .g = 0xe4, .b = 0xe4 });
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
    cv.triangle(p, .{ col.r, col.g, col.b });
}

/// A check mark in the square of `size` pixels at (x, y).
pub fn checkMark(cv: Canvas, x: i32, y: i32, size: i32, col: Rgb) void {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const s: f32 = @floatFromInt(size);
    const rgb = .{ col.r, col.g, col.b };
    const w = @max(1.5, s / 7);
    cv.line(fx + s * 0.22, fy + s * 0.52, fx + s * 0.42, fy + s * 0.74, w, .round, rgb);
    cv.line(fx + s * 0.42, fy + s * 0.74, fx + s * 0.80, fy + s * 0.24, w, .round, rgb);
}

/// A filled circle `d` pixels across with its centre at (cx, cy).
pub fn disc(cv: Canvas, cx: f32, cy: f32, d: f32, col: Rgb) void {
    cv.line(cx, cy, cx, cy, d - 1, .round, .{ col.r, col.g, col.b });
}

/// Short grip lines across the middle of a scroller knob or slider thumb:
/// dark lines with a light one beside each.
pub fn grip(cv: Canvas, r: Rect, vertical: bool, lines: i32) void {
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
            line(cv, along, at, along + len - 1, at, outline);
            line(cv, along, at + 1, along + len - 1, at + 1, white);
        } else {
            line(cv, at, along, at, along + len - 1, outline);
            line(cv, at + 1, along, at + 1, along + len - 1, white);
        }
    }
}

/// A canvas for the part of `cv` at `r`: drawing outside it is dropped.
/// Paint into the returned canvas, then `commit` it. It copies the pixels
/// twice; `Canvas.view` copies nothing and suits painters that draw only
/// through the canvas, but not ones that index its pixels themselves.
pub const Sub = struct {
    parent: Canvas,
    r: Rect,
    cv: Canvas,

    pub fn begin(parent: Canvas, r: Rect) !Sub {
        const w: u32 = @intCast(@max(r.w, 1));
        const h: u32 = @intCast(@max(r.h, 1));
        const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
        // Text goes to the parent's log, if any, clipped to the widget.
        var cv: Canvas = .{ .width = w, .height = h, .pixels = px, .log = parent.log, .log_x = parent.log_x + parent.origin_x + r.x, .log_y = parent.log_y + parent.origin_y + r.y };
        if (parent.clip) |k| cv.clip = .{ .x0 = k.x0 - r.x, .y0 = k.y0 - r.y, .x1 = k.x1 - r.x, .y1 = k.y1 - r.y };
        cv = cv.clipped(0, 0, @intCast(w), @intCast(h));
        // Start from what is there (XClearWindow repaints the parent's
        // background; widgets that need it fill their own).
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            var x: i32 = 0;
            while (x < w) : (x += 1) {
                put(cv, x, y, get(parent, r.x + x, r.y + y));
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

// ---- pixmaps, fonts and the screen ----

pub const Pixmap = @import("Pixmap.zig");
pub const FontConfig = @import("FontConfig.zig");
pub const Screen = @import("Screen.zig");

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

/// W_DrawRelief, in softer colours than WINGs' black and dark gray: an
/// outer mid gray edge and a light inner shade.
pub fn drawRelief(cv: Canvas, x: i32, y: i32, width: i32, height: i32, relief: Relief) void {
    drawReliefWith(cv, x, y, width, height, relief, dark_gray, shade, gray, white);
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
    fill(cv, 0, 0, @intCast(cv.width), @intCast(cv.height), back orelse gray);
    placeTextAndImage(cv, @intCast(cv.width), @intCast(cv.height), wrap, text_color, f, relief != .flat, text, alignment, image, position, ofs);
    drawRelief(cv, 0, 0, @intCast(cv.width), @intCast(cv.height), relief);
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

/// A menu's background and the band behind the item under the pointer.
pub const menu_back: Rgb = .{ .r = 0xec, .g = 0xec, .b = 0xec };
pub const menu_highlight: Rgb = .{ .r = 0xbc, .g = 0xbc, .b = 0xbc };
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


test "a view moves what is drawn on it and keeps it inside its rectangle" {
    var px: [8 * 6 * 4]u8 = @splat(0);
    const cv: Canvas = .{ .width = 8, .height = 6, .pixels = &px };
    // 4 x 3 at (5, 2): its last column is off the canvas's right edge.
    const v = cv.view(5, 2, 4, 3);
    fill(v, -2, -2, 10, 10, white);
    // A line through the canvas's own drawing, across and past the view.
    v.line(-10, 1.5, 20, 1.5, 1, .square, .{ 1, 2, 3 });
    for (0..6) |y| for (0..8) |x| {
        const inside = x >= 5 and y >= 2 and y < 5;
        const want: Rgb = if (!inside) black else if (y == 3) .{ .r = 1, .g = 2, .b = 3 } else white;
        try std.testing.expectEqual(want, get(cv, @intCast(x), @intCast(y)));
    };
}
