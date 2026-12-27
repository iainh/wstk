//! How the toolkit's controls look, drawn from values a caller passes in,
//! keeping nothing between calls. The immediate-mode widgets paint with
//! these, and so can a program's own widget that holds a control inside
//! it, such as a button in a list's row.

const std = @import("std");
const wings = @import("wings.zig");
const Button = @import("Button.zig");
const Frame = @import("Frame.zig");
const Label = @import("Label.zig");
const PopUpButton = @import("PopUpButton.zig");
const TextField = @import("TextField.zig");
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Rgb = wings.Rgb;
const Theme = @import("Theme.zig");
const Palette = Theme.Palette;
const WMFont = @import("../render/font.zig").WMFont;

/// A control's state: on (a check box or radio button), pressed by the
/// pointer, enabled, and the default button that Return presses.
pub const State = Button.State;

/// A command button showing `text`.
pub fn button(cv: Canvas, theme: *const Theme, r: Rect, state: State, text: []const u8) void {
    const b: Button = .{ .rect = r, .text = text, .state = state };
    b.paint(&theme.fonts, &theme.palette, cv);
}

/// A check box with `text` after it.
pub fn checkBox(cv: Canvas, theme: *const Theme, r: Rect, state: State, text: []const u8) void {
    const b: Button = .{ .rect = r, .text = text, .kind = .check, .state = state };
    b.paint(&theme.fonts, &theme.palette, cv);
}

/// A radio button with `text` after it.
pub fn radio(cv: Canvas, theme: *const Theme, r: Rect, state: State, text: []const u8) void {
    const b: Button = .{ .rect = r, .text = text, .kind = .{ .radio = 0 }, .state = state };
    b.paint(&theme.fonts, &theme.palette, cv);
}

/// A pop-up button showing `choice`, with its arrow.
pub fn popUp(cv: Canvas, theme: *const Theme, r: Rect, state: State, choice: ?[]const u8) void {
    PopUpButton.paintButton(&theme.fonts, &theme.palette, cv, r, choice, state.enabled);
}

/// A pop-up button's open menu of `items` (titles), on a canvas of the
/// menu's size: `w` wide and `item_h` high for each item, a check mark
/// beside `selected` and `highlighted` lit.
pub fn popUpMenu(cv: Canvas, theme: *const Theme, w: i32, item_h: i32, items: []const []const u8, selected: ?usize, highlighted: ?usize) void {
    PopUpButton.paintItems(&theme.fonts, &theme.palette, cv, w, item_h, items, selected, highlighted);
}

/// An etched frame around a group of controls, with its title, if any,
/// at the top left in the bold system font.
pub fn frame(cv: Canvas, theme: *const Theme, r: Rect, title: ?[]const u8) void {
    const f: Frame = .{ .rect = r, .title = title, .font = theme.fonts.bold };
    f.paint(&theme.palette, cv);
}

pub const LabelOptions = struct {
    /// Else the system font.
    font: ?*WMFont = null,
    alignment: wings.Alignment = .left,
    /// Else the palette's black.
    color: ?Rgb = null,
    wrap: bool = false,
    /// Else drawn on what is under the label.
    back: ?Rgb = null,
};

/// Text in `r`, 4 pixels in from each side and centred top to bottom.
pub fn label(cv: Canvas, theme: *const Theme, r: Rect, text: []const u8, o: LabelOptions) void {
    const l: Label = .{ .rect = r, .text = text, .font = o.font, .alignment = o.alignment, .text_color = o.color orelse theme.palette.black, .wrap = o.wrap, .back = o.back };
    l.paint(&theme.fonts, &theme.palette, cv);
}

// ---- shapes that controls are made of ----

pub const Relief = wings.Relief;
pub const Face = wings.Face;
pub const Axis = Canvas.Axis;
pub const Direction = wings.Direction;

/// A relief around `r`: raised, sunken, grooved and so on.
pub fn relief(cv: Canvas, pal: *const Palette, r: Rect, kind: Relief) void {
    wings.drawRelief(cv, pal, r.x, r.y, r.w, r.h, kind);
}

/// A control's face, as Haiku draws buttons and scroller knobs: a soft
/// gradient `along` the axis in a square one-pixel outline.
pub fn face(cv: Canvas, pal: *const Palette, r: Rect, kind: Face, along: Axis) void {
    wings.controlFace(cv, pal, r.x, r.y, r.w, r.h, kind, along);
}

/// A button's face: `face` down the button, with slightly rounded
/// corners.
pub fn buttonFace(cv: Canvas, pal: *const Palette, r: Rect, kind: Face) void {
    wings.buttonFace(cv, pal, r.x, r.y, r.w, r.h, kind);
}

/// A white well, such as a list's, in an outline with an inner shadow,
/// or in a focus ring.
pub fn well(cv: Canvas, pal: *const Palette, r: Rect, focused: bool) void {
    wings.well(cv, pal, r.x, r.y, r.w, r.h, focused);
}

/// What is under a box's corners, saved before it is drawn so `round`
/// can round them afterwards, smooth on scaled outputs: for a box made
/// of several parts, such as a table's header, rows and scroller.
pub const Corners = wings.Corners;

/// A solid triangle pointing `dir`, `size` pixels across, centred in `r`.
pub const arrow = wings.arrow;

/// A check mark filling the square at `r`'s corner, `r.w` across.
pub fn checkMark(cv: Canvas, r: Rect, col: Rgb) void {
    wings.checkMark(cv, r.x, r.y, r.w, col);
}

/// `lines` grip lines across the middle of `r`, such as a slider's thumb.
pub const grip = wings.grip;

pub const FieldState = struct {
    /// Else it takes no text for now: only a faint outline on what is
    /// under it, with its text dimmed.
    enabled: bool = true,
    /// It has the keyboard: drawn with a focus ring and its cursor.
    focused: bool = false,
    /// The blinking cursor is showing.
    cursor_on: bool = true,
    /// Shown dimmed while the field is empty and not focused, such as
    /// "Search", where text typed will start.
    placeholder: ?[]const u8 = null,
    /// Shown while the field is focused too, until something is typed:
    /// for a field that always has the keyboard.
    placeholder_focused: bool = false,
};

/// `field` at its rectangle, in its own font: its text on white from its scroll position,
/// the selection on the selection colour, and the cursor when focused.
pub fn textField(cv: Canvas, pal: *const Palette, field: *TextField, st: FieldState) void {
    const t = field;
    const scaled = cv.scale != 1;
    const box = cv.view(t.rect);
    const w = t.rect.w;
    const h = t.rect.h;
    const ring = st.enabled and st.focused;
    const v = if (ring) box.within(.{ .x = 2, .y = 2, .w = w - 4, .h = h - 4 }) else box;
    const corners = if (!ring) wings.Corners.save(v, 0, 0, w, h) else null;
    if (st.enabled) wings.fill(v, 0, 0, w, h, pal.white);
    var buf: [256]u8 = undefined;
    const visible = t.shown(t.view_position, t.text.items.len, &buf);
    const tx = t.offsetWidth() + 1;
    const ty = t.offsetWidth();
    if (!st.enabled) {
        if (visible.len > 0) wings.drawString(v, t.font, pal.disabled, tx, ty, visible);
        v.outline(.{ .w = w, .h = h }, pal.shade);
        return corners.?.round(v, pal.shade);
    }
    // The selection's background, from the view's start at most, under
    // the text, which is drawn once over it. Glyphs start where a fill
    // from the same logical pixel does, at any scale.
    const sel = t.selection();
    const start = @max(sel.start, t.view_position);
    if (sel.end > start) {
        const rx = tx + t.widthFrom(t.view_position, start);
        wings.fill(v, rx, ty, t.widthFrom(start, sel.end), @intCast(t.font.height), pal.selection);
    }
    if (visible.len > 0) wings.drawString(v, t.font, pal.black, tx, ty, visible);
    if (st.placeholder) |s| if (t.text.items.len == 0 and (!st.focused or st.placeholder_focused)) {
        const f = v.clipped(tx, 0, w - 2, h);
        // Clear of the cursor.
        wings.drawString(f, t.font, pal.secondary, if (st.focused) tx + 5 else tx, ty, s);
    };
    wings.well(box, pal, 0, 0, w, h, st.focused);
    if (corners) |k| k.round(v, pal.outline);
    if (st.focused and st.cursor_on) if (scaled) {
        // A line in black, where the glyphs before it end.
        const cx = t.widthFrom(t.view_position, t.cursor) + tx;
        wings.fill(v, cx, ty, 1, h - 2 * t.offsetWidth(), pal.black);
    } else {
        // XOR with white.
        const cx = t.widthFrom(t.view_position, t.cursor) + t.offsetWidth() + 1;
        var y = t.offsetWidth();
        while (y <= h - t.offsetWidth() - 1) : (y += 1) {
            if (cx < 0 or cx >= w or y < 0 or y >= h) continue;
            const p = wings.get(v, cx, y);
            wings.put(v, cx, y, .{ .r = p.r ^ 0xff, .g = p.g ^ 0xff, .b = p.b ^ 0xff });
        }
    };
}

/// A rubber band selecting what it covers, from one corner of `r` to the
/// other: the accent seen through and edged in it, with rounded corners,
/// as GTK's and macOS's selection rectangles are.
pub fn selectionBand(cv: Canvas, pal: *const Palette, r: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    cv.box(x, y, x + @as(f32, @floatFromInt(r.w)), y + @as(f32, @floatFromInt(r.h)), .{
        .radius = 3,
        .fill = pal.focus,
        .fill_alpha = 0x33,
        .edge = pal.focus,
    });
}

test {
    std.testing.refAllDecls(@This());
}
