//! WMButton, drawn as Haiku draws its controls.

const wings = @import("wings.zig");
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
    /// The button Return presses, drawn with a focus-coloured ring.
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

/// The side of a check box or radio button.
pub const mark_size = 14;

pub fn paint(b: *const Button, fonts: *const Fonts, pal: *const Palette, cv: Canvas) void {
    const v = cv.view(b.rect);
    const w = b.rect.w;
    const h = b.rect.h;
    const st = b.state;
    const text_color = if (st.enabled) pal.black else pal.disabled;
    const f = b.font orelse fonts.normal;
    const mark: Mark = switch (b.kind) {
        .push => {
            fill(v, 0, 0, w, h, pal.gray);
            // A default button's ring, with a pixel of the panel inside it.
            const inset: i32 = if (st.default) 2 else 0;
            if (st.default) {
                const ring = Corners.save(v, 0, 0, w, h);
                rectangle(v, 0, 0, w - 1, h - 1, pal.focus);
                rectangle(v, 1, 1, w - 3, h - 3, pal.gray);
                ring.round(v, pal.focus);
            }
            buttonFace(v, pal, inset, inset, w - 2 * inset, h - 2 * inset, if (!st.enabled) .disabled else if (st.pressed) .pushed else .normal);
            placeTextAndImage(v, w, h, true, text_color, f, true, b.text, b.alignment, b.image, b.image_position, 0);
            return;
        },
        .check => .check,
        .radio => .radio,
    };
    fill(v, 0, 0, w, h, pal.gray);
    // The mark takes the place WINGs gives the switch's image.
    placeTextAndImage(v, w, h, true, text_color, f, false, b.text, .left, &mark_slot, .left, 0);
    // Beside the label's first line when it wraps over several, as GTK
    // and Haiku draw it; else centred.
    const fh: i32 = @intCast(f.height);
    const th = if (b.text) |t| textHeight(f, t, w - 16 - 5 - 8, true) else fh;
    const line_h = if (th > fh) fh else h;
    const top = if (th > fh) @divTrunc(h - th, 2) else 0;
    paintMark(v, pal, mark, 0, top + @divTrunc(line_h - mark_size, 2), st.on, st.pressed, st.enabled);
}

/// Where a switch's mark goes: the size of WINGs' check box image, which
/// lays out the text beside it, drawing nothing.
var mark_slot_mask: [16 * 16]bool = @splat(false);
const mark_slot: Pixmap = .{ .width = 16, .height = 16, .rgb = &.{}, .mask = &mark_slot_mask };

/// A check box or radio button `Button.mark_size` across at (x, y).
pub fn paintMark(cv: Canvas, pal: *const Palette, m: Mark, x: i32, y: i32, on: bool, pushed: bool, enabled: bool) void {
    const n = Button.mark_size;
    const box = if (pushed) pal.box_pushed else pal.box;
    const top = box.top;
    const bottom = box.bottom;
    const edge = if (enabled) pal.outline else pal.disabled;
    switch (m) {
        .check => {
            gradient(cv, x + 1, y + 1, n - 2, n - 2, top, bottom, .vertical);
            rectangle(cv, x, y, n - 1, n - 1, edge);
            if (on) checkMark(cv, x, y, n, if (enabled) pal.mark else pal.disabled);
        },
        .radio => {
            const c0 = @as(f32, @floatFromInt(x)) + @as(f32, @floatFromInt(n)) / 2;
            const c1 = @as(f32, @floatFromInt(y)) + @as(f32, @floatFromInt(n)) / 2;
            disc(cv, c0, c1, n, edge);
            disc(cv, c0, c1, n - 2, bottom);
            disc(cv, c0, c1 - 1, n - 5, top);
            if (on) {
                disc(cv, c0, c1, 8, if (enabled) pal.accent_bottom else pal.disabled);
                disc(cv, c0, c1 - 0.5, 5, if (enabled) pal.accent_top else pal.white);
            }
        },
    }
}
