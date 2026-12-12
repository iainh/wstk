//! The user interface toolkit as client programs see it: the
//! immediate-mode widgets, the look of their controls for widgets of a
//! program's own, the text field's editing model, and the drawing and
//! fonts they share.
//!
//! The retained widgets the compositor's own panels are built from
//! (wings.Label, Frame, Button and PopUpButton) are not part of it.

const wings = @import("wings.zig");
const widgets = @import("widgets.zig");

// ---- the immediate-mode widgets ----

pub const Context = @import("Context.zig");
pub const Event = widgets.Event;
pub const Mods = widgets.Mods;
pub const Key = widgets.Key;
pub const Id = widgets.Id;
pub const look = @import("look.zig");
pub const TextField = @import("TextField.zig");

// ---- values ----

pub const Rect = wings.Rect;
pub const Point = wings.Point;
pub const Rgb = wings.Rgb;
pub const Canvas = wings.Canvas;
pub const Axis = wings.Axis;
pub const Alignment = wings.Alignment;
pub const Relief = wings.Relief;
pub const Direction = wings.Direction;
pub const Face = wings.Face;

// ---- fonts ----

/// A font: a face at a size, with WINGs' metrics.
pub const Font = @import("../render/font.zig").WMFont;
pub const FontConfig = wings.FontConfig;
pub const Fonts = wings.Fonts;
pub const Theme = @import("Theme.zig");
pub const Palette = Theme.Palette;
pub const textWidth = wings.textWidth;
pub const textHeight = wings.textHeight;
pub const drawString = wings.drawString;
pub const paintText = wings.paintText;
pub const fit = widgets.fit;

// ---- the palette ----

pub const white = wings.white;
pub const black = wings.black;
pub const gray = wings.gray;
pub const dark_gray = wings.dark_gray;
pub const shade = wings.shade;
pub const outline = wings.outline;
pub const disabled = wings.disabled;
pub const mark = wings.mark;
pub const focus = wings.focus;
pub const selection_back = wings.selection_back;
pub const selection_edge = wings.selection_edge;
pub const accent_top = wings.accent_top;
pub const accent_bottom = wings.accent_bottom;

// ---- drawing ----

pub const fill = wings.fill;
pub const line = wings.line;
pub const rectangle = wings.rectangle;
pub const gradient = wings.gradient;
pub const controlFace = wings.controlFace;
pub const buttonFace = wings.buttonFace;
pub const well = wings.well;
pub const arrow = wings.arrow;
pub const checkMark = wings.checkMark;
pub const disc = wings.disc;
pub const grip = wings.grip;
pub const drawRelief = wings.drawRelief;
pub const Corners = wings.Corners;
pub const Sub = wings.Sub;

// ---- scrollers and layout ----

pub const scroller_width = widgets.scroller_width;
pub const ScrollerParts = widgets.ScrollerParts;
pub const ScrollerArrow = widgets.ScrollerArrow;
pub const scrollerParts = widgets.scrollerParts;
pub const paintScroller = widgets.paintScroller;
pub const layout = struct {
    pub const Item = wings.BoxItem;
    /// Lays items out in a row or a column; see `wings.boxLayout`.
    pub const box = wings.boxLayout;
};

test {
    @import("std").testing.refAllDecls(@This());
}
