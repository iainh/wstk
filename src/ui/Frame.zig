//! WMFrame: an etched square border, with its title at the top left in
//! `font` (the screen's bold font, for a group of options).

const wings = @import("wings.zig");
const WMFont = @import("../render/font.zig").WMFont;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Relief = wings.Relief;
const drawRelief = wings.drawRelief;
const drawString = wings.drawString;
const fill = wings.fill;
const Palette = wings.Palette;
const textWidth = wings.textWidth;

const Frame = @This();

rect: Rect,
relief: Relief = .groove,
title: ?[]const u8 = null,
font: ?*WMFont = null,
hidden: bool = false,
/// The help balloon shown while the pointer rests on it.
balloon: ?[]const u8 = null,

pub fn paint(f: *const Frame, pal: *const Palette, cv: Canvas) void {
    const v = cv.view(f.rect);
    const title = f.title orelse "";
    const fnt = f.font orelse {
        drawRelief(v, pal, 0, 0, f.rect.w, f.rect.h, f.relief);
        return;
    };
    const th: i32 = if (title.len > 0) @intCast(fnt.height) else 0;
    const fy = @divTrunc(th, 2);
    drawRelief(v, pal, 0, fy, f.rect.w, f.rect.h - fy, f.relief);
    if (title.len == 0) return;
    // The border is broken where the title is drawn on the background.
    const tw = textWidth(fnt, title);
    const tx = 10;
    fill(v, tx - 4, 0, tw + 8, th, pal.gray);
    drawString(v, fnt, pal.black, tx, 0, title);
}
