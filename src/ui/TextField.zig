//! WMTextField: single-line editing, left aligned, bordered and beveled.
//! The selection runs from `anchor` to `cursor` (WINGs' selection.position
//! and selection.count, with the cursor at position + count); it is empty
//! when they are equal.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const Library = @import("../render/font.zig").Library;
const WMFont = @import("../render/font.zig").WMFont;
const Allocator = std.mem.Allocator;
const Canvas = wings.Canvas;
const Corners = wings.Corners;
const Rect = wings.Rect;
const black = wings.black;
const drawString = wings.drawString;
const fill = wings.fill;
const focus = wings.focus;
const get = wings.get;
const outline = wings.outline;
const put = wings.put;
const selection_back = wings.selection_back;
const textWidth = wings.textWidth;
const well = wings.well;
const white = wings.white;

const TextField = @This();

rect: Rect,
font: *WMFont,
text: std.ArrayList(u8) = .empty,
cursor: usize = 0,
anchor: usize = 0,
view_position: usize = 0,
/// offsetWidth, computed from the default height at creation and
/// again on resize.
offset_width: i32 = 1,
focused: bool = false,
cursor_on: bool = true,
hidden: bool = false,
/// WMSetTextFieldSecure: each character is drawn as an asterisk, and
/// the text cannot be copied or cut.
secure: bool = false,

pub fn init(f: *WMFont, rect: Rect) TextField {
    var t: TextField = .{ .rect = rect, .font = f };
    t.offset_width = @max(@divTrunc(rect.h - @as(i32, @intCast(f.height)), 2), 1);
    return t;
}

pub fn deinit(t: *TextField, gpa: Allocator) void {
    t.text.deinit(gpa);
}

/// Draws the text in `f` from now on (WMSetTextFieldFont).
pub fn setFont(t: *TextField, f: *WMFont) void {
    t.font = f;
    t.offset_width = @max(@divTrunc(t.rect.h - @as(i32, @intCast(f.height)), 2), 1);
}

pub const Range = struct { start: usize, end: usize };

/// The selection, start first.
pub fn selection(t: *const TextField) Range {
    return .{ .start = @min(t.anchor, t.cursor), .end = @max(t.anchor, t.cursor) };
}

pub fn selectedText(t: *const TextField) []const u8 {
    const s = t.selection();
    return t.text.items[s.start..s.end];
}

/// WMSelectTextFieldRange, scrolled to show the cursor.
pub fn select(t: *TextField, start: usize, end: usize) void {
    t.anchor = @min(start, t.text.items.len);
    t.cursor = @min(end, t.text.items.len);
    if (t.cursor < t.view_position) t.view_position = t.cursor else t.incrToFit2();
}

/// The release of a double click (`clicks` 2) or triple click (3):
/// the word around the selection, else the whole text.
pub fn selectClicks(t: *TextField, clicks: u32) void {
    const items = t.text.items;
    if (clicks >= 3) return t.select(0, items.len);
    // The word: back from the selection's start to a space or tab,
    // then on to the next one.
    var p: isize = @intCast(@min(t.anchor, items.len));
    while (p >= 0) : (p -= 1) {
        const i: usize = @intCast(p);
        if (i < items.len and (items[i] == ' ' or items[i] == '\t')) break;
    }
    const start: usize = @intCast(p + 1);
    var end = start + (t.cursor -| t.anchor);
    while (end < items.len and items[end] != ' ' and items[end] != '\t') end += 1;
    t.select(start, @min(end, items.len));
}

/// A Button1 press `x` pixels into the field: the cursor goes there
/// and a new selection starts.
pub fn press(t: *TextField, x: i32) void {
    t.cursor = t.pointToCursor(x);
    t.anchor = t.cursor;
}

/// Motion with Button1 held, `x` pixels into the field (outside it
/// too): the text scrolls one character past either edge and the
/// selection follows the pointer.
pub fn drag(t: *TextField, x: i32) void {
    const items = t.text.items;
    if (t.view_position < items.len and x > t.usableWidth()) {
        if (t.cursor >= t.view_position and t.widthFrom(t.view_position, t.cursor) > t.usableWidth())
            t.view_position += charForward(items, t.view_position, items.len);
    } else if (t.view_position > 0 and x < 0) {
        t.view_position -= charBackward(items, t.view_position);
    }
    t.cursor = t.pointToCursor(x);
}

fn usableWidth(t: *const TextField) i32 {
    return t.rect.w - 2 * t.offset_width;
}

fn widthFrom(t: *const TextField, start: usize, end: usize) i32 {
    var buf: [256]u8 = undefined;
    return textWidth(t.font, t.shown(start, end, &buf));
}

/// The text from `start` to `end` as drawn: in a secure field, an
/// asterisk for each character (at most `buf.len`).
fn shown(t: *const TextField, start: usize, end: usize, buf: *[256]u8) []const u8 {
    const s = t.text.items[start..end];
    if (!t.secure) return s;
    var n: usize = 0;
    for (s) |ch| {
        if (ch & 0xc0 != 0x80) n += 1;
    }
    n = @min(n, buf.len);
    @memset(buf[0..n], '*');
    return buf[0..n];
}

fn charForward(s: []const u8, pos: usize, limit: usize) usize {
    var p = pos + 1;
    while (p < limit and s[p] & 0xc0 == 0x80) p += 1;
    return @min(p, limit) - pos;
}

fn charBackward(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and s[p] & 0xc0 == 0x80) p -= 1;
    return pos - p;
}

/// incrToFit.
fn incrToFit(t: *TextField) void {
    const len = t.text.items.len;
    while (t.view_position < len and t.widthFrom(t.view_position, len) > t.usableWidth())
        t.view_position += charForward(t.text.items, t.view_position, len);
}

/// incrToFit2.
fn incrToFit2(t: *TextField) void {
    while (t.view_position < t.cursor and t.widthFrom(t.view_position, t.cursor) >= t.usableWidth())
        t.view_position += charForward(t.text.items, t.view_position, t.cursor);
}

/// decrToFit.
fn decrToFit(t: *TextField) void {
    var vp = t.view_position;
    while (vp > 0) {
        vp -= charBackward(t.text.items, vp);
        if (t.widthFrom(vp, t.text.items.len) >= t.usableWidth()) break;
        t.view_position = vp;
    }
}

/// WMSetTextFieldText. On failure the field is left empty.
pub fn setText(t: *TextField, gpa: Allocator, text: []const u8) Allocator.Error!void {
    t.text.clearRetainingCapacity();
    t.cursor = 0;
    t.anchor = 0;
    t.view_position = 0;
    try t.text.appendSlice(gpa, text);
    t.cursor = t.text.items.len;
    t.anchor = t.cursor;
    t.view_position = 0;
}

/// WMInsertTextFieldText at the cursor; the selection is dropped.
pub fn insert(t: *TextField, gpa: Allocator, text: []const u8) Allocator.Error!void {
    const pos = t.cursor;
    defer t.anchor = t.cursor;
    if (pos >= t.text.items.len) {
        try t.text.appendSlice(gpa, text);
        t.cursor += text.len;
        t.incrToFit();
    } else {
        try t.text.insertSlice(gpa, pos, text);
        t.cursor += text.len;
        t.incrToFit2();
    }
}

/// Typed or pasted text: it replaces the selection.
pub fn replaceSelection(t: *TextField, gpa: Allocator, text: []const u8) Allocator.Error!void {
    const s = t.selection();
    if (s.end > s.start) t.delete(s.start, s.end - s.start);
    try t.insert(gpa, text);
}

/// Pasted text on one line: line breaks and tabs become spaces, other
/// control characters go.
pub fn paste(t: *TextField, gpa: Allocator, text: []const u8) Allocator.Error!void {
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(gpa);
    for (std.mem.trimEnd(u8, text, "\r\n")) |ch| switch (ch) {
        '\n', '\r', '\t' => try one.append(gpa, ' '),
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => {},
        else => try one.append(gpa, ch),
    };
    try t.replaceSelection(gpa, one.items);
}

/// WMDeleteTextFieldRange.
pub fn delete(t: *TextField, pos: usize, count: usize) void {
    if (count == 0 or pos >= t.text.items.len) return;
    const n = @min(count, t.text.items.len - pos);
    t.text.replaceRangeAssumeCapacity(pos, n, "");
    // A deleted selection can start before the view.
    t.view_position = @min(t.view_position, pos);
    if (t.cursor > pos) t.view_position -|= charBackward(t.text.items, t.view_position);
    t.cursor = pos;
    t.anchor = pos;
    t.decrToFit();
}

/// pointToCursorPosition: the cursor position for a click `x` pixels
/// into the field.
pub fn pointToCursor(t: *const TextField, x_: i32) usize {
    const x = x_ - 2;
    const items = t.text.items;
    if (t.widthFrom(t.view_position, items.len) <= x) return items.len;
    var prev = t.view_position;
    var pos = t.view_position;
    while (pos <= items.len) {
        if (t.widthFrom(t.view_position, pos) > x) return prev;
        if (pos == items.len) break;
        prev = pos;
        pos += charForward(items, pos, items.len);
    }
    return items.len;
}

pub fn setCursor(t: *TextField, pos: usize) void {
    t.cursor = @min(pos, t.text.items.len);
    t.anchor = t.cursor;
}

pub const Mods = struct { shift: bool = false, ctrl: bool = false };

/// What a key did. The clipboard keys ask the caller to copy the
/// selection, cut it (copy, then `replaceSelection("")`) or paste.
pub const KeyResult = enum { ignored, handled, copy, cut, paste };

/// The editing keys of handleTextFieldKeyPress: Shift with a cursor
/// movement extends the selection, any other key ends it. WINGs has no
/// clipboard keys; these are the usual Control-A, C, X and V, and
/// Control-Insert, Shift-Insert and Shift-Delete.
pub fn key(t: *TextField, gpa: Allocator, sym: u32, mods: Mods, utf8: []const u8) Allocator.Error!KeyResult {
    const items = t.text.items;
    const modified = mods.shift or mods.ctrl;
    var keep = false;
    switch (sym) {
        c.XKB_KEY_Left, c.XKB_KEY_KP_Left => {
            if (t.cursor > 0) {
                var i = t.cursor - charBackward(items, t.cursor);
                if (mods.ctrl) {
                    // Back to the end of the previous word.
                    while (i > 0 and items[i] != ' ') i -= 1;
                    while (i > 0 and items[i] == ' ') i -= 1;
                    i = if (i > 0) i + 1 else 0;
                }
                t.cursor = i;
                if (t.cursor < t.view_position) t.view_position = t.cursor;
            }
            keep = mods.shift;
        },
        c.XKB_KEY_Right, c.XKB_KEY_KP_Right => {
            if (t.cursor < items.len) {
                var i = t.cursor;
                if (mods.ctrl) {
                    while (i < items.len and items[i] != ' ') i += 1;
                    while (i < items.len and items[i] == ' ') i += 1;
                } else i += charForward(items, i, items.len);
                t.cursor = i;
                t.incrToFit2();
            }
            keep = mods.shift;
        },
        c.XKB_KEY_Home, c.XKB_KEY_KP_Home => {
            if (mods.ctrl) return .ignored;
            t.cursor = 0;
            t.view_position = 0;
            keep = mods.shift;
        },
        c.XKB_KEY_End, c.XKB_KEY_KP_End => {
            if (mods.ctrl) return .ignored;
            if (t.cursor < items.len) {
                t.cursor = items.len;
                t.view_position = 0;
                t.incrToFit();
            }
            keep = mods.shift;
        },
        c.XKB_KEY_BackSpace => {
            if (modified) return .ignored;
            const s = t.selection();
            if (s.end > s.start) {
                t.delete(s.start, s.end - s.start);
            } else if (t.cursor > 0) {
                const n = charBackward(items, t.cursor);
                t.delete(t.cursor - n, n);
            }
        },
        c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => {
            if (mods.shift and !mods.ctrl) return if (t.secure) .ignored else .cut;
            if (modified) return .ignored;
            const s = t.selection();
            if (s.end > s.start) {
                t.delete(s.start, s.end - s.start);
            } else if (t.cursor < items.len) {
                t.delete(t.cursor, charForward(items, t.cursor, items.len));
            }
        },
        c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => {
            if (mods.ctrl and !mods.shift) return if (t.secure) .ignored else .copy;
            if (mods.shift and !mods.ctrl) return .paste;
            return .ignored;
        },
        else => {
            if (mods.ctrl) {
                if (mods.shift) return .ignored;
                switch (sym) {
                    c.XKB_KEY_a, c.XKB_KEY_A => t.select(0, items.len),
                    c.XKB_KEY_c, c.XKB_KEY_C => return if (t.secure) .ignored else .copy,
                    c.XKB_KEY_x, c.XKB_KEY_X => return if (t.secure) .ignored else .cut,
                    c.XKB_KEY_v, c.XKB_KEY_V => return .paste,
                    else => return .ignored,
                }
                return .handled;
            }
            if (utf8.len == 0 or utf8[0] < 0x20 or utf8[0] == 0x7f) return .ignored;
            try t.replaceSelection(gpa, utf8);
        },
    }
    if (!keep) t.anchor = t.cursor;
    return .handled;
}

/// paintTextField, then paintCursor when the cursor is showing.
pub fn paint(t: *const TextField, cv: Canvas) void {
    const v = cv.view(t.rect.x, t.rect.y, t.rect.w, t.rect.h);
    const w = t.rect.w;
    const h = t.rect.h;
    const corners = Corners.save(v, 0, 0, w, h);
    fill(v, 0, 0, w, h, white);
    var buf: [256]u8 = undefined;
    const visible = t.shown(t.view_position, t.text.items.len, &buf);
    const tx = t.offset_width + 1;
    const ty = t.offset_width;
    if (visible.len > 0) drawString(v, t.font, black, tx, ty, visible);
    // The selection, from the view's start at most: its text again,
    // on gray (WMDrawImageString with screen->gray).
    const sel = t.selection();
    const start = @max(sel.start, t.view_position);
    if (sel.end > start) {
        const rx = tx + t.widthFrom(t.view_position, start);
        fill(v, rx, ty, t.widthFrom(start, sel.end), @intCast(t.font.height), selection_back);
        drawString(v, t.font, black, rx, ty, t.shown(start, sel.end, &buf));
    }
    well(v, 0, 0, w, h, t.focused);
    corners.round(v, if (t.focused) focus else outline);
    if (t.focused and t.cursor_on) {
        // XOR with white.
        const cx = t.widthFrom(t.view_position, t.cursor) + t.offset_width + 1;
        var y = t.offset_width;
        while (y <= h - t.offset_width - 1) : (y += 1) {
            if (cx < 0 or cx >= w or y < 0 or y >= h) continue;
            const p = get(v, cx, y);
            put(v, cx, y, .{ .r = p.r ^ 0xff, .g = p.g ^ 0xff, .b = p.b ^ 0xff });
        }
    }
}

const test_gpa = std.testing.allocator;

/// A text field `w` pixels wide in the system's sans serif, or a skipped
/// test when there is none.
const TestField = struct {
    lib: Library,
    f: *WMFont = undefined,
    t: TextField = undefined,

    fn init(tf: *TestField, w: i32, text: []const u8) !void {
        tf.* = .{ .lib = Library.init(std.testing.allocator, .{ .system_config_only = true }) catch return error.SkipZigTest };
        errdefer tf.lib.deinit();
        tf.f = (try tf.lib.createFont("sans serif:pixelsize=12")) orelse return error.SkipZigTest;
        tf.t = TextField.init(tf.f, .{ .w = w, .h = 20 });
        try tf.t.setText(test_gpa, text);
    }

    fn deinit(tf: *TestField) void {
        tf.t.deinit(test_gpa);
        tf.f.release();
        tf.lib.deinit();
    }
};

const shift: TextField.Mods = .{ .shift = true };
const ctrl: TextField.Mods = .{ .ctrl = true };

test "Shift with the cursor keys selects, and typing replaces the selection" {
    var tf: TestField = undefined;
    try tf.init(1000, "ls -l /tmp");
    defer tf.deinit();
    const t = &tf.t;
    // Two to the left from the end, then on to the start: the anchor
    // stays at the end.
    _ = try t.key(test_gpa, c.XKB_KEY_Left, shift, "");
    _ = try t.key(test_gpa, c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("mp", t.selectedText());
    _ = try t.key(test_gpa, c.XKB_KEY_Home, shift, "");
    try std.testing.expectEqualStrings("ls -l /tmp", t.selectedText());
    // Shift-Right from the start shrinks it from the left.
    _ = try t.key(test_gpa, c.XKB_KEY_Right, shift, "");
    try std.testing.expectEqualStrings("s -l /tmp", t.selectedText());
    // An unshifted movement ends it where the cursor went.
    _ = try t.key(test_gpa, c.XKB_KEY_Right, .{}, "");
    try std.testing.expectEqualStrings("", t.selectedText());
    try std.testing.expectEqual(2, t.cursor);
    // Shift-End, then a typed character replaces the selection.
    _ = try t.key(test_gpa, c.XKB_KEY_End, shift, "");
    try std.testing.expectEqualStrings(" -l /tmp", t.selectedText());
    try std.testing.expectEqual(.handled, try t.key(test_gpa, c.XKB_KEY_x, .{}, "x"));
    try std.testing.expectEqualStrings("lsx", t.text.items);
    try std.testing.expectEqualStrings("", t.selectedText());
}

test "Backspace and Delete remove the selection, not a character beside it" {
    var tf: TestField = undefined;
    try tf.init(1000, "abcdef");
    defer tf.deinit();
    const t = &tf.t;
    t.select(4, 2);
    _ = try t.key(test_gpa, c.XKB_KEY_BackSpace, .{}, "");
    try std.testing.expectEqualStrings("abef", t.text.items);
    try std.testing.expectEqual(2, t.cursor);
    t.select(1, 3);
    _ = try t.key(test_gpa, c.XKB_KEY_Delete, .{}, "");
    try std.testing.expectEqualStrings("af", t.text.items);
    try std.testing.expectEqual(1, t.cursor);
    _ = try t.key(test_gpa, c.XKB_KEY_Delete, .{}, "");
    try std.testing.expectEqualStrings("a", t.text.items);
}

test "a selection moves over whole UTF-8 characters" {
    var tf: TestField = undefined;
    try tf.init(1000, "caf\xc3\xa9 \xe2\x82\xac");
    defer tf.deinit();
    const t = &tf.t;
    _ = try t.key(test_gpa, c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("\xe2\x82\xac", t.selectedText());
    _ = try t.key(test_gpa, c.XKB_KEY_Left, shift, "");
    _ = try t.key(test_gpa, c.XKB_KEY_Left, shift, "");
    try std.testing.expectEqualStrings("\xc3\xa9 \xe2\x82\xac", t.selectedText());
}

test "the control keys select all and ask for the clipboard" {
    var tf: TestField = undefined;
    try tf.init(1000, "one two");
    defer tf.deinit();
    const t = &tf.t;
    try std.testing.expectEqual(.handled, try t.key(test_gpa, c.XKB_KEY_a, ctrl, ""));
    try std.testing.expectEqualStrings("one two", t.selectedText());
    try std.testing.expectEqual(.copy, try t.key(test_gpa, c.XKB_KEY_c, ctrl, ""));
    try std.testing.expectEqual(.cut, try t.key(test_gpa, c.XKB_KEY_x, ctrl, ""));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, c.XKB_KEY_v, ctrl, ""));
    try std.testing.expectEqual(.copy, try t.key(test_gpa, c.XKB_KEY_Insert, ctrl, ""));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, c.XKB_KEY_Insert, shift, ""));
    try std.testing.expectEqual(.cut, try t.key(test_gpa, c.XKB_KEY_Delete, shift, ""));
    // Asking leaves the text and the selection alone.
    try std.testing.expectEqualStrings("one two", t.selectedText());
    // Other control keys are not text.
    try std.testing.expectEqual(.ignored, try t.key(test_gpa, c.XKB_KEY_q, ctrl, "\x11"));
    try std.testing.expectEqualStrings("one two", t.text.items);
    // A secure field's text cannot be copied or cut, only pasted over.
    t.secure = true;
    for ([_]struct { u32, TextField.Mods }{ .{ c.XKB_KEY_c, ctrl }, .{ c.XKB_KEY_x, ctrl }, .{ c.XKB_KEY_Insert, ctrl }, .{ c.XKB_KEY_Delete, shift } }) |k|
        try std.testing.expectEqual(.ignored, try t.key(test_gpa, k[0], k[1], ""));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, c.XKB_KEY_v, ctrl, ""));
    try std.testing.expectEqualStrings("one two", t.text.items);
}

test "Control with Left and Right moves by words as WINGs does" {
    var tf: TestField = undefined;
    try tf.init(1000, "ab  cd ef");
    defer tf.deinit();
    const t = &tf.t;
    _ = try t.key(test_gpa, c.XKB_KEY_Left, ctrl, "");
    // Back past "ef" to the end of the word before it.
    try std.testing.expectEqual(6, t.cursor);
    _ = try t.key(test_gpa, c.XKB_KEY_Left, ctrl, "");
    try std.testing.expectEqual(2, t.cursor);
    // From the end of "ab", over the spaces to the start of "cd".
    _ = try t.key(test_gpa, c.XKB_KEY_Right, .{ .ctrl = true, .shift = true }, "");
    try std.testing.expectEqual(4, t.cursor);
    try std.testing.expectEqualStrings("  ", t.selectedText());
}

test "double and triple clicks select the word and the whole field" {
    var tf: TestField = undefined;
    try tf.init(1000, "run foo-bar baz");
    defer tf.deinit();
    const t = &tf.t;
    t.setCursor(6);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("foo-bar", t.selectedText());
    // At the end of the text: the last word.
    t.setCursor(15);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("baz", t.selectedText());
    // On the space before a word, WINGs takes the word after it.
    t.setCursor(3);
    t.selectClicks(2);
    try std.testing.expectEqualStrings("foo-bar", t.selectedText());
    t.selectClicks(3);
    try std.testing.expectEqualStrings("run foo-bar baz", t.selectedText());
}

test "dragging past the right edge selects to the end and scrolls" {
    var tf: TestField = undefined;
    try tf.init(60, "abcdefghijklmnopqrstuvwxyz0123456789");
    defer tf.deinit();
    const t = &tf.t;
    t.view_position = 0;
    t.press(-10);
    try std.testing.expectEqual(0, t.cursor);
    var i: usize = 0;
    while (i < 50) : (i += 1) t.drag(200);
    try std.testing.expectEqual(t.text.items.len, t.cursor);
    try std.testing.expect(t.view_position > 0);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz0123456789", t.selectedText());
    // Deleting it all brings the view back to the start.
    _ = try t.key(test_gpa, c.XKB_KEY_BackSpace, .{}, "");
    try std.testing.expectEqual(0, t.view_position);
    try std.testing.expectEqualStrings("", t.text.items);
}

test "pasted text goes on one line and replaces the selection" {
    var tf: TestField = undefined;
    try tf.init(1000, "echo X");
    defer tf.deinit();
    const t = &tf.t;
    t.select(5, 6);
    try t.paste(test_gpa, "a\tb\nc\x07d\r\n");
    try std.testing.expectEqualStrings("echo a b cd", t.text.items);
    try std.testing.expectEqual(t.text.items.len, t.cursor);
}

test "the selection is drawn on the selection colour and the rest on white" {
    var tf: TestField = undefined;
    try tf.init(200, "aaaa bbbb");
    defer tf.deinit();
    const t = &tf.t;
    t.select(5, 9);
    const px = try test_gpa.alloc(u8, 200 * 20 * 4);
    defer test_gpa.free(px);
    const cv: Canvas = .{ .width = 200, .height = 20, .pixels = px };
    t.paint(cv);
    // The bottom row of the text, where neither word has ink.
    const y = t.offset_width + @as(i32, @intCast(t.font.height)) - 1;
    const tx = t.offset_width + 1;
    const a_mid = tx + @divTrunc(t.widthFrom(0, 4), 2);
    const b_mid = tx + t.widthFrom(0, 5) + @divTrunc(t.widthFrom(5, 9), 2);
    try std.testing.expectEqual(white, get(cv, a_mid, y));
    try std.testing.expectEqual(selection_back, get(cv, b_mid, y));
    // Past the selection's end it is white again.
    try std.testing.expectEqual(white, get(cv, tx + t.widthFrom(0, 9) + 2, y));
}
