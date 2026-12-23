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
pub const Paint = @import("Paint.zig");
pub const Event = widgets.Event;
pub const Mods = widgets.Mods;
pub const Key = widgets.Key;
pub const Id = widgets.Id;
pub const look = @import("look.zig");
/// Tabs over a page, as Activity Monitor switches its pages.
pub const tabs = @import("tabs.zig");
/// A list with columns to sort by and resize.
pub const table = @import("table.zig");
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
/// The accent the user chose; give a theme its colours with
/// `theme.palette = .withAccent(ui.readAccent(gpa, io, env))`.
pub const readAccent = widgets.readAccent;
pub const textWidth = wings.textWidth;
pub const textHeight = wings.textHeight;
pub const fit = widgets.fit;

// ---- drawing ----
//
// Canvas's own methods draw pixels (fill, outline, gradient, text);
// look draws the shapes controls are made of.

/// `text` in `f` from (x, y), `width` wide and aligned in it, over as
/// many lines as it needs when `wrap`: a paragraph drawn without a
/// theme, such as a note in an empty folder.
pub const paintText = wings.paintText;

// ---- scrollers and layout ----

pub const scroller_width = widgets.scroller_width;
pub const ScrollerParts = widgets.ScrollerParts;
pub const ScrollerArrow = widgets.ScrollerArrow;
pub const scrollerParts = widgets.scrollerParts;
pub const paintScroller = widgets.paintScroller;
pub const ArrowPlacement = widgets.ArrowPlacement;
/// Where every scroller in the program puts its arrows: set it at start
/// with `ui.scroller_arrows.* = .read(gpa, io, env)`.
pub const scroller_arrows = &widgets.scroller_arrows;
pub const Layout = @import("Layout.zig");

// ---- long lists ----

/// Row heights found by offset and offsets by row in O(log n), for a
/// view of thousands of rows (`Context.beginRows` keeps one).
pub const Extents = @import("Extents.zig");
/// Rectangles placed anywhere, found by the area they meet, for a view
/// of thousands of icons.
pub const SpatialIndex = @import("SpatialIndex.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
