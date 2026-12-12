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
const Screen = wings.Screen;
const Sub = wings.Sub;
const accent_bottom = wings.accent_bottom;
const accent_top = wings.accent_top;
const black = wings.black;
const buttonFace = wings.buttonFace;
const checkMark = wings.checkMark;
const disabled = wings.disabled;
const disc = wings.disc;
const fill = wings.fill;
const focus = wings.focus;
const gradient = wings.gradient;
const gray = wings.gray;
const outline = wings.outline;
const paintTextAndImage = wings.paintTextAndImage;
const placeTextAndImage = wings.placeTextAndImage;
const rectangle = wings.rectangle;
const selection_back = wings.selection_back;
const white = wings.white;

const Button = @This();

rect: Rect = .{ .w = 60, .h = 24 },
text: ?[]const u8 = null,
font: ?*WMFont = null,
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
/// The button Return presses, drawn with a focus-coloured ring.
default: bool = false,
/// A switch's check box or a radio button's circle, drawn left of the
/// text, checked while `selected`.
mark: Mark = .none,
/// WMGroupButtons: radio buttons with the same nonzero group.
group: u8 = 0,
hidden: bool = false,
/// WMSetBalloonTextForView.
balloon: ?[]const u8 = null,

pub const Mark = enum { none, check, radio };

/// The side of a check box or radio button.
pub const mark_size = 14;

/// WMCreateCommandButton (WBTMomentaryPush).
pub fn command(rect: Rect, text: []const u8) Button {
    return .{ .rect = rect, .text = text, .push_in = true, .push_light = true };
}

/// WMCreateSwitchButton (WBTSwitch).
pub fn switchButton(scr: *const Screen, rect: Rect, text: []const u8) Button {
    _ = scr;
    return .{
        .rect = rect,
        .text = text,
        .state_change = true,
        .bordered = false,
        .mark = .check,
        .alignment = .left,
        .image_position = .left,
    };
}

/// WMCreateRadioButton (WBTRadio).
pub fn radio(scr: *const Screen, rect: Rect, text: []const u8) Button {
    var b = switchButton(scr, rect, text);
    b.mark = .radio;
    return b;
}

pub fn paint(b: *const Button, scr: *const Screen, cv: Canvas) void {
    const s = Sub.begin(cv, b.rect) catch return;
    defer s.commit();
    const w = b.rect.w;
    const h = b.rect.h;
    const text_color = if (b.enabled) black else disabled;
    const f = b.font orelse scr.normal_font;
    const down = (b.pushed and b.push_in) or (b.selected and (b.state_push or b.state_light));
    if (b.mark != .none) {
        fill(s.cv, 0, 0, w, h, gray);
        // The mark takes the place WINGs gives the switch's image.
        placeTextAndImage(s.cv, true, text_color, f, false, b.text, b.alignment, &mark_slot, .left, 0);
        paintMark(s.cv, b.mark, 0, @divTrunc(h - mark_size, 2), b.selected, b.pushed, b.enabled);
        return;
    }
    if (!b.bordered) {
        var image = b.image;
        if ((b.selected and b.state_change) or (b.pushed and b.push_change)) {
            if (b.alt_image) |alt| image = alt;
        }
        paintTextAndImage(s.cv, true, text_color, f, .flat, b.text, b.alignment, image, b.image_position, if (down) selection_back else null, 0);
        return;
    }
    fill(s.cv, 0, 0, w, h, gray);
    // A default button's ring, with a pixel of the panel inside it.
    const inset: i32 = if (b.default) 2 else 0;
    if (b.default) {
        const ring = Corners.save(s.cv, 0, 0, w, h);
        rectangle(s.cv, 0, 0, w - 1, h - 1, focus);
        rectangle(s.cv, 1, 1, w - 3, h - 3, gray);
        ring.round(s.cv, focus);
    }
    buttonFace(s.cv, inset, inset, w - 2 * inset, h - 2 * inset, if (!b.enabled) .disabled else if (down) .pushed else .normal);
    var image = b.image;
    if ((b.selected and b.state_change) or (b.pushed and b.push_change)) {
        if (b.alt_image) |alt| image = alt;
    }
    placeTextAndImage(s.cv, true, text_color, f, true, b.text, b.alignment, image, b.image_position, 0);
}


/// Where a switch's mark goes: the size of WINGs' check box image, which
/// lays out the text beside it, drawing nothing.
var mark_slot_mask: [16 * 16]bool = @splat(false);
const mark_slot: Pixmap = .{ .width = 16, .height = 16, .rgb = &.{}, .mask = &mark_slot_mask };

/// A check box or radio button `Button.mark_size` across at (x, y).
pub fn paintMark(cv: Canvas, m: Button.Mark, x: i32, y: i32, on: bool, pushed: bool, enabled: bool) void {
    const n = Button.mark_size;
    const top: Rgb = if (pushed) .{ .r = 0xd4, .g = 0xd4, .b = 0xd4 } else white;
    const bottom: Rgb = if (pushed) .{ .r = 0xc4, .g = 0xc4, .b = 0xc4 } else .{ .r = 0xec, .g = 0xec, .b = 0xec };
    const edge = if (enabled) outline else disabled;
    switch (m) {
        .none => {},
        .check => {
            gradient(cv, x + 1, y + 1, n - 2, n - 2, top, bottom, false);
            rectangle(cv, x, y, n - 1, n - 1, edge);
            if (on) checkMark(cv, x, y, n, if (enabled) wings.mark else disabled);
        },
        .radio => {
            const c0 = @as(f32, @floatFromInt(x)) + @as(f32, @floatFromInt(n)) / 2;
            const c1 = @as(f32, @floatFromInt(y)) + @as(f32, @floatFromInt(n)) / 2;
            disc(cv, c0, c1, n, edge);
            disc(cv, c0, c1, n - 2, bottom);
            disc(cv, c0, c1 - 1, n - 5, top);
            if (on) {
                disc(cv, c0, c1, 8, if (enabled) accent_bottom else disabled);
                disc(cv, c0, c1 - 0.5, 5, if (enabled) accent_top else white);
            }
        },
    }
}
