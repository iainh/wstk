//! Text, an image or both in a rectangle, with a relief around them.
//! Ported from WINGs' wlabel.c.

const wings = @import("wings.zig");
const WMFont = @import("../render/font.zig").WMFont;
const Alignment = wings.Alignment;
const Canvas = wings.Canvas;
const ImagePosition = wings.ImagePosition;
const Pixmap = wings.Pixmap;
const Rect = wings.Rect;
const Relief = wings.Relief;
const Rgb = wings.Rgb;
const Fonts = wings.Fonts;
const Palette = wings.Palette;
const black = wings.black;
const drawRelief = wings.drawRelief;
const fill = wings.fill;
const placeTextAndImage = wings.placeTextAndImage;

const Label = @This();

rect: Rect = .{ .w = 60, .h = 14 },
text: ?[]const u8 = null,
font: ?*WMFont = null,
text_color: Rgb = black,
alignment: Alignment = .left,
relief: Relief = .flat,
wrap: bool = false,
image: ?*const Pixmap = null,
image_position: ImagePosition = .no_image,
/// The background; none draws on what is under the label.
back: ?Rgb = null,
/// Not drawn and not hit.
hidden: bool = false,

/// Paints the label on its background colour, or without one on what
/// is under it (a panel, or a list's row).
pub fn paint(l: *const Label, fonts: *const Fonts, pal: *const Palette, cv: Canvas) void {
    const v = cv.view(l.rect);
    if (l.back) |b| fill(v, 0, 0, l.rect.w, l.rect.h, b);
    placeTextAndImage(v, l.rect.w, l.rect.h, l.wrap, l.text_color, l.font orelse fonts.normal, l.relief != .flat, l.text, l.alignment, l.image, l.image_position, 0);
    drawRelief(v, pal, 0, 0, l.rect.w, l.rect.h, l.relief);
}
