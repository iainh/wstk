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
pub const Color = wings.Rgb;
pub const Canvas = wings.Canvas;
pub const Axis = wings.Axis;
pub const Alignment = wings.Alignment;

// ---- fonts ----

/// A font: a face at a size, with WINGs' metrics.
pub const Font = @import("../render/font.zig").WMFont;
pub const FontConfig = wings.FontConfig;
pub const Fonts = wings.Fonts;
pub const Theme = @import("Theme.zig");
pub const Palette = Theme.Palette;
pub const textWidth = wings.textWidth;
pub const textHeight = wings.textHeight;
pub const fit = widgets.fit;

// ---- drawing ----
//
// Canvas's own methods draw pixels (fill, outline, gradient, text);
// look draws the shapes controls are made of.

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
