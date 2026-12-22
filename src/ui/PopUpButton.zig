//! WMPopUpButton (not pulling down) and its pop-up menu.

const std = @import("std");
const wings = @import("wings.zig");
const fit = @import("widgets.zig").fit;
const Allocator = std.mem.Allocator;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const Fonts = wings.Fonts;
const Palette = wings.Palette;
const arrow = wings.arrow;
const buttonFace = wings.buttonFace;
const checkMark = wings.checkMark;
const fill = wings.fill;
const line = wings.line;
const menu_indent = wings.menu_indent;
const paintText = wings.paintText;
const rectangle = wings.rectangle;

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
pub fn paint(p: *const PopUpButton, fonts: *const Fonts, pal: *const Palette, cv: Canvas) void {
    const choice = if (p.selected) |sel| (if (sel < p.items.items.len) p.items.items[sel].title else null) else null;
    paintButton(fonts, pal, cv, p.rect, choice, p.enabled);
}

/// A pop-up button at `r` showing `choice`, without a PopUpButton.
pub fn paintButton(fonts: *const Fonts, pal: *const Palette, cv: Canvas, r: Rect, choice: ?[]const u8, enabled: bool) void {
    const v = cv.view(r);
    const w = r.w;
    const h = r.h;
    buttonFace(v, pal, 0, 0, w, h, if (enabled) .normal else .disabled);
    if (choice) |title| {
        const fh: i32 = @intCast(fonts.normal.height);
        var buf: [256]u8 = undefined;
        paintText(v, fonts.normal, 6, @divTrunc(h - fh, 2), w, .left, if (enabled) pal.black else pal.disabled, false, fit(fonts.normal, title, w - arrow_width - 8, &buf));
    }
    const dx = w - arrow_width;
    line(v, dx, 4, dx, h - 5, pal.shade);
    line(v, dx + 1, 4, dx + 1, h - 5, pal.white);
    arrow(v, .{ .x = dx + 1, .y = 0, .w = arrow_width - 1, .h = h }, .down, 8, if (enabled) pal.mark else pal.disabled);
}

/// The menu's size: the button's width, one button height per item.
pub fn menuHeight(p: *const PopUpButton) i32 {
    return p.rect.h * p.count();
}

/// The menu, into a canvas of the menu's size: a light panel in an
/// outline, the item under the pointer (`highlighted`) on a
/// darker band, and a check mark beside the selected item.
pub fn paintMenu(p: *const PopUpButton, fonts: *const Fonts, pal: *const Palette, cv: Canvas, highlighted: ?usize) void {
    paintItems(fonts, pal, cv, p.rect.w, p.rect.h, p.items.items, p.selected, highlighted);
}

/// How tall a separator is in a menu of items `item_h` high: a third
/// of an item, so it grows with the font.
pub fn separatorHeight(item_h: i32) i32 {
    return @max(6, @divTrunc(item_h, 3));
}

/// Whether a menu's item is a separator: an empty title.
pub fn isSeparator(title: []const u8) bool {
    return title.len == 0;
}

/// The height of a menu of `items`, each an Item or a title, whose items
/// are `item_h` high.
pub fn itemsHeight(item_h: i32, items: anytype) i32 {
    var h: i32 = 0;
    for (items) |entry| {
        const it: Item = if (@TypeOf(entry) == Item) entry else .{ .title = entry };
        h += if (isSeparator(it.title)) separatorHeight(item_h) else item_h;
    }
    return h;
}

/// A menu of `items`, each an Item or a title, `w` wide and `item_h`
/// high each, without a PopUpButton. An empty title is a separator: an
/// etched line a third of an item high.
pub fn paintItems(fonts: *const Fonts, pal: *const Palette, cv: Canvas, w: i32, item_h: i32, items: anytype, selected: ?usize, highlighted: ?usize) void {
    const ih = item_h;
    const menu_h = itemsHeight(ih, items);
    const f = fonts.normal;
    const yo = @divTrunc(ih - @as(i32, @intCast(f.height)), 2);
    fill(cv, 0, 0, w, menu_h, pal.menu);
    var y: i32 = 0;
    for (items, 0..) |entry, index| {
        const it: Item = if (@TypeOf(entry) == Item) entry else .{ .title = entry };
        if (isSeparator(it.title)) {
            const sh = separatorHeight(ih);
            const ly = y + @divTrunc(sh, 2) - 1;
            line(cv, 4, ly, w - 5, ly, pal.shade);
            line(cv, 4, ly + 1, w - 5, ly + 1, pal.white);
            y += sh;
            continue;
        }
        if (index == highlighted) fill(cv, 1, y + 1, w - 2, ih - 2, pal.menu_highlight);
        var buf: [256]u8 = undefined;
        paintText(cv, f, menu_indent, y + yo, w - menu_indent, .left, if (it.enabled) pal.black else pal.disabled, false, fit(f, it.title, w - menu_indent - 6, &buf));
        if (index == selected) checkMark(cv, 4, y + @divTrunc(ih - 14, 2), 14, pal.mark);
        y += ih;
    }
    rectangle(cv, 0, 0, w - 1, menu_h - 1, pal.outline);
}
