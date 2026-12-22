//! WMButton, drawn as Haiku draws its controls.

const wings = @import("wings.zig");
const fit = @import("widgets.zig").fit;
const WMFont = @import("../render/font.zig").WMFont;
const Alignment = wings.Alignment;
const Canvas = wings.Canvas;
const Corners = wings.Corners;
const ImagePosition = wings.ImagePosition;
const Pixmap = wings.Pixmap;
const Rect = wings.Rect;
const Rgb = wings.Rgb;
const Fonts = wings.Fonts;
const Palette = wings.Palette;
const buttonFace = wings.buttonFace;
const checkMark = wings.checkMark;
const disc = wings.disc;
const fill = wings.fill;
const gradient = wings.gradient;
const placeTextAndImage = wings.placeTextAndImage;
const rectangle = wings.rectangle;
const paintText = wings.paintText;
const textHeight = wings.textHeight;

const Button = @This();

rect: Rect = .{ .w = 60, .h = 24 },
text: ?[]const u8 = null,
font: ?*WMFont = null,
/// A push button's picture, placed by `image_position`.
image: ?*const Pixmap = null,
image_position: ImagePosition = .no_image,
/// Where a push button's text goes; a check box's or radio button's is
/// always after its mark.
alignment: Alignment = .center,
kind: Kind = .push,
state: State = .{},
hidden: bool = false,
/// The help balloon shown while the pointer rests on it.
balloon: ?[]const u8 = null,

/// What the button is and how a click changes it.
pub const Kind = union(enum) {
    /// A command button (WINGs' WBTMomentaryPush): drawn pushed in while
    /// pressed.
    push,
    /// A switch (WBTSwitch): a check box beside the text, which a click
    /// turns on or off.
    check,
    /// A radio button (WBTRadio): a circle beside the text. A click turns
    /// it on and the others of its group (WMGroupButtons) off.
    radio: u8,
};

pub const State = packed struct {
    /// A check box or radio button is checked.
    on: bool = false,
    /// The pointer holds it down.
    pressed: bool = false,
    enabled: bool = true,
    /// The button Return presses, drawn with a focus-coloured ring while
    /// it is enabled.
    default: bool = false,
};

/// A radio button's group, or null for the other kinds.
pub fn group(b: *const Button) ?u8 {
    return switch (b.kind) {
        .radio => |g| g,
        .push, .check => null,
    };
}

/// A check box or a radio button's circle.
pub const Mark = enum { check, radio };

/// The side of a check box or radio button: 14 at WINGs' default font
/// size of 12 pixels, and in proportion to a larger size. It follows the
/// size asked for, not the font's line height, which differs between
/// fonts of one size, so the default is the same whichever font
/// fontconfig finds.
pub fn markSize(fonts: *const Fonts) i32 {
    return @max(14, @divTrunc(14 * fonts.config.default_font_size + 6, 12));
}

/// Where a check box's or radio button's label starts: the slot its mark
/// is drawn in, a pixel wider each side than the mark, as WINGs' 16-pixel
/// switch image held its 14. The label leaves 4 more each side of its
/// text, so the text starts 6 pixels after the mark.
pub fn labelIndent(fonts: *const Fonts) i32 {
    return markSize(fonts) + 2;
}

pub fn paint(b: *const Button, fonts: *const Fonts, pal: *const Palette, cv: Canvas) void {
    const v = cv.view(b.rect);
    const w = b.rect.w;
    const h = b.rect.h;
    const st = b.state;
    const text_color = if (st.enabled) pal.black else pal.disabled;
    const f = b.font orelse fonts.normal;
    const mark: Mark = switch (b.kind) {
        .push => {
            // No fill first: the rounded corners show what the button is
            // drawn over, which need not be the panel's gray.
            // A default button's ring, with a pixel of the panel inside it.
            // Disabled, Return does nothing, so it has none.
            const ringed = st.default and st.enabled;
            const inset: i32 = if (ringed) 2 else 0;
            if (ringed) {
                const ring = Corners.save(v, 0, 0, w, h);
                rectangle(v, 0, 0, w - 1, h - 1, pal.focus);
                rectangle(v, 1, 1, w - 3, h - 3, pal.gray);
                ring.round(v, pal.focus);
            }
            buttonFace(v, pal, inset, inset, w - 2 * inset, h - 2 * inset, if (!st.enabled) .disabled else if (st.pressed) .pushed else .normal);
            // A label too long for a button one line high ends in an
            // ellipsis; wrapped, both its lines would be cut.
            var buf: [256]u8 = undefined;
            const text = if (b.text) |t| (if (b.image == null and h < 2 * @as(i32, @intCast(f.height))) fit(f, t, w - 10, &buf) else t) else null;
            placeTextAndImage(v, w, h, true, text_color, f, true, text, b.alignment, b.image, b.image_position, 0);
            return;
        },
        .check => .check,
        .radio => .radio,
    };
    // No fill, as for a push button: a check box may sit on a list row or
    // a selection, not only on the panel's gray.
    // The label after the mark's slot, centred top to bottom; the mark
    // beside its first line when it wraps over several, as GTK and Haiku
    // draw it, else centred too.
    const n = markSize(fonts);
    const indent = labelIndent(fonts);
    const fh: i32 = @intCast(f.height);
    const th = if (b.text) |t| textHeight(f, t, w - indent - 8, true) else fh;
    if (b.text) |t| paintText(v, f, indent + 4, @divTrunc(h - th, 2), w - indent - 8, .left, text_color, true, t);
    const line_h = if (th > fh) fh else h;
    const top = if (th > fh) @divTrunc(h - th, 2) else 0;
    paintMark(v, pal, mark, 0, top + @divTrunc(line_h - n, 2), n, st.on, st.pressed, st.enabled);
}

/// A check box or radio button `n` across at (x, y).
pub fn paintMark(cv: Canvas, pal: *const Palette, m: Mark, x: i32, y: i32, n: i32, on: bool, pushed: bool, enabled: bool) void {
    const box = if (pushed) pal.box_pushed else pal.box;
    const top = box.top;
    const bottom = box.bottom;
    const edge = if (enabled) pal.outline else pal.disabled;
    switch (m) {
        .check => {
            const corners = Corners.save(cv, x, y, n, n);
            gradient(cv, x + 1, y + 1, n - 2, n - 2, top, bottom, .vertical);
            rectangle(cv, x, y, n - 1, n - 1, edge);
            // Less round than a button: the box is small.
            corners.roundTo(cv, edge, 2);
            if (on) checkMark(cv, x, y, n, if (enabled) pal.mark else pal.disabled);
        },
        .radio => {
            const d: f32 = @floatFromInt(n);
            const c0 = @as(f32, @floatFromInt(x)) + d / 2;
            const c1 = @as(f32, @floatFromInt(y)) + d / 2;
            disc(cv, c0, c1, d, edge);
            disc(cv, c0, c1, d - 2, bottom);
            disc(cv, c0, c1 - 1, d - 5, top);
            if (on) {
                // 8 and 5 across in a mark of 14, and in proportion.
                disc(cv, c0, c1, @round(d * 8 / 14), if (enabled) pal.accent_bottom else pal.disabled);
                disc(cv, c0, c1 - 0.5, @round(d * 5 / 14), if (enabled) pal.accent_top else pal.white);
            }
        },
    }
}
