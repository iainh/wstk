//! WMFrame: an etched square border, with its title at the top left in
//! `font` (the screen's bold font, for a group of options).

const wings = @import("wings.zig");
const WMFont = @import("../render/font.zig").WMFont;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Relief = wings.Relief;
const Sub = wings.Sub;
const black = wings.black;
const drawRelief = wings.drawRelief;
const drawString = wings.drawString;
const fill = wings.fill;
const gray = wings.gray;
const textWidth = wings.textWidth;

const Frame = @This();

rect: Rect,
relief: Relief = .groove,
title: ?[]const u8 = null,
font: ?*WMFont = null,
hidden: bool = false,
/// WMSetBalloonTextForView.
balloon: ?[]const u8 = null,

pub fn paint(f: *const Frame, cv: Canvas) void {
    const s = Sub.begin(cv, f.rect) catch return;
    defer s.commit();
    const title = f.title orelse "";
    const fnt = f.font orelse {
        drawRelief(s.cv, 0, 0, f.rect.w, f.rect.h, f.relief);
        return;
    };
    const th: i32 = if (title.len > 0) @intCast(fnt.height) else 0;
    const fy = @divTrunc(th, 2);
    drawRelief(s.cv, 0, fy, f.rect.w, f.rect.h - fy, f.relief);
    if (title.len == 0) return;
    // The border is broken where the title is drawn on the background.
    const tw = textWidth(fnt, title);
    const tx = 10;
    fill(s.cv, tx - 4, 0, tw + 8, th, gray);
    drawString(s.cv, fnt, black, tx, 0, title);
}
