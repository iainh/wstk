//! WMPopUpButton (not pulling down) and its pop-up menu.

const std = @import("std");
const wings = @import("wings.zig");
const Allocator = std.mem.Allocator;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Fonts = wings.Fonts;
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

pub fn deinit(p: *PopUpButton, gpa: Allocator) void {
    p.items.deinit(gpa);
}

/// WMAddPopUpButtonItem; `title` must outlive the button.
pub fn add(p: *PopUpButton, gpa: Allocator, title: []const u8) Allocator.Error!void {
    try p.items.append(gpa, .{ .title = title });
}

pub fn count(p: *const PopUpButton) i32 {
    return @intCast(p.items.items.len);
}

/// The width of the part at the right that holds the arrow.
pub const arrow_width = 20;

/// paintPopUpButton, as Haiku draws a menu field: a button face with
/// the choice, and a down arrow behind a divider at the right.
pub fn paint(p: *const PopUpButton, fonts: *const Fonts, cv: Canvas) void {
    const choice = if (p.selected) |sel| (if (sel < p.items.items.len) p.items.items[sel].title else null) else null;
    paintButton(fonts, cv, p.rect, choice, p.enabled);
}

/// A pop-up button at `r` showing `choice`, without a PopUpButton.
pub fn paintButton(fonts: *const Fonts, cv: Canvas, r: Rect, choice: ?[]const u8, enabled: bool) void {
    const v = cv.view(r.x, r.y, r.w, r.h);
    const w = r.w;
    const h = r.h;
    buttonFace(v, 0, 0, w, h, if (enabled) .normal else .disabled);
    if (choice) |title| {
        const fh: i32 = @intCast(fonts.normal.height);
        const t = v.clipped(0, 0, w - arrow_width - 2, h);
        paintText(t, fonts.normal, 6, @divTrunc(h - fh, 2), w, .left, if (enabled) black else disabled, false, title);
    }
    const dx = w - arrow_width;
    line(v, dx, 4, dx, h - 5, shade);
    line(v, dx + 1, 4, dx + 1, h - 5, white);
    arrow(v, .{ .x = dx + 1, .y = 0, .w = arrow_width - 1, .h = h }, .down, 8, if (enabled) mark else disabled);
}

/// The menu's size: the button's width, one button height per item.
pub fn menuHeight(p: *const PopUpButton) i32 {
    return p.rect.h * p.count();
}

/// The menu, into a canvas of the menu's size: a light panel in an
/// outline, the item under the pointer (`highlighted`) on a
/// darker band, and a check mark beside the selected item.
pub fn paintMenu(p: *const PopUpButton, fonts: *const Fonts, cv: Canvas, highlighted: ?usize) void {
    paintItems(fonts, cv, p.rect.w, p.rect.h, p.items.items, p.selected, highlighted);
}

/// A menu of `items`, each an Item or a title, `w` wide and `item_h`
/// high each, without a PopUpButton.
pub fn paintItems(fonts: *const Fonts, cv: Canvas, w: i32, item_h: i32, items: anytype, selected: ?usize, highlighted: ?usize) void {
    const ih = item_h;
    const menu_h = ih * @as(i32, @intCast(items.len));
    const f = fonts.normal;
    const yo = @divTrunc(ih - @as(i32, @intCast(f.height)), 2);
    fill(cv, 0, 0, w, menu_h, menu_back);
    for (items, 0..) |entry, index| {
        const it: Item = if (@TypeOf(entry) == Item) entry else .{ .title = entry };
        const i: i32 = @intCast(index);
        if (index == highlighted) fill(cv, 1, i * ih + 1, w - 2, ih - 2, menu_highlight);
        paintText(cv, f, menu_indent, i * ih + yo, w - menu_indent, .left, if (it.enabled) black else disabled, false, it.title);
        if (index == selected) checkMark(cv, 4, i * ih + @divTrunc(ih - 14, 2), 14, mark);
    }
    rectangle(cv, 0, 0, w - 1, menu_h - 1, outline);
}
