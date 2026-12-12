//! WMPopUpButton (not pulling down) and its pop-up menu.

const std = @import("std");
const wings = @import("wings.zig");
const gpa = @import("../alloc.zig").gpa;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Screen = wings.Screen;
const arrow = wings.arrow;
const black = wings.black;
const buttonFace = wings.buttonFace;
const checkMark = wings.checkMark;
const disabled = wings.disabled;
const fill = wings.fill;
const line = wings.line;
const mark = wings.mark;
const menu_back = wings.menu_back;
const menu_highlight = wings.menu_highlight;
const menu_indent = wings.menu_indent;
const outline = wings.outline;
const paintText = wings.paintText;
const rectangle = wings.rectangle;
const shade = wings.shade;
const white = wings.white;

const PopUpButton = @This();

pub const Item = struct { title: []const u8, enabled: bool = true };

rect: Rect,
items: std.ArrayList(Item) = .empty,
/// The chosen item, if any.
selected: ?usize = null,
enabled: bool = true,
hidden: bool = false,
balloon: ?[]const u8 = null,

pub fn deinit(p: *PopUpButton) void {
    p.items.deinit(gpa);
}

/// WMAddPopUpButtonItem; `title` must outlive the button.
pub fn add(p: *PopUpButton, title: []const u8) void {
    p.items.append(gpa, .{ .title = title }) catch {};
}

pub fn count(p: *const PopUpButton) i32 {
    return @intCast(p.items.items.len);
}

/// The width of the part at the right that holds the arrow.
pub const arrow_w = 20;

/// paintPopUpButton, as Haiku draws a menu field: a button face with
/// the choice, and a down arrow behind a divider at the right.
pub fn paint(p: *const PopUpButton, scr: *const Screen, cv: Canvas) void {
    const v = cv.view(p.rect.x, p.rect.y, p.rect.w, p.rect.h);
    const w = p.rect.w;
    const h = p.rect.h;
    buttonFace(v, 0, 0, w, h, if (p.enabled) .normal else .disabled);
    if (p.selected) |sel| if (sel < p.items.items.len) {
        const fh: i32 = @intCast(scr.normal_font.height);
        const t = v.clipped(0, 0, w - arrow_w - 2, h);
        paintText(t, scr.normal_font, 6, @divTrunc(h - fh, 2), w, .left, if (p.enabled) black else disabled, false, p.items.items[sel].title);
    };
    const dx = w - arrow_w;
    line(v, dx, 4, dx, h - 5, shade);
    line(v, dx + 1, 4, dx + 1, h - 5, white);
    arrow(v, .{ .x = dx + 1, .y = 0, .w = arrow_w - 1, .h = h }, .down, 8, if (p.enabled) mark else disabled);
}

/// The menu's size: the button's width, one button height per item.
pub fn menuHeight(p: *const PopUpButton) i32 {
    return p.rect.h * p.count();
}

/// The menu, into a canvas of the menu's size: a light panel in an
/// outline, the item under the pointer (`highlighted`) on a
/// darker band, and a check mark beside the selected item.
pub fn paintMenu(p: *const PopUpButton, scr: *const Screen, cv: Canvas, highlighted: ?usize) void {
    const w = p.rect.w;
    const ih = p.rect.h;
    const f = scr.normal_font;
    const yo = @divTrunc(ih - @as(i32, @intCast(f.height)), 2);
    fill(cv, 0, 0, w, p.menuHeight(), menu_back);
    for (p.items.items, 0..) |it, index| {
        const i: i32 = @intCast(index);
        if (index == highlighted) fill(cv, 1, i * ih + 1, w - 2, ih - 2, menu_highlight);
        paintText(cv, f, menu_indent, i * ih + yo, w - menu_indent, .left, if (it.enabled) black else disabled, false, it.title);
        if (index == p.selected) checkMark(cv, 4, i * ih + @divTrunc(ih - 14, 2), 14, mark);
    }
    rectangle(cv, 0, 0, w - 1, p.menuHeight() - 1, outline);
}
