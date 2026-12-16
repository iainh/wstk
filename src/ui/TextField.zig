//! WMTextField: single-line editing, left aligned, bordered and beveled.
//! The selection runs from `anchor` to `cursor` (WINGs' selection.position
//! and selection.count, with the cursor at position + count); it is empty
//! when they are equal. `look.textField` draws it. Ported from WINGs'
//! wtextfield.c.

const std = @import("std");
const wings = @import("wings.zig");
const keys = @import("keys.zig");
const Library = @import("../render/font.zig").Library;
const WMFont = @import("../render/font.zig").WMFont;
const Allocator = std.mem.Allocator;
const Canvas = wings.Canvas;
const Rect = wings.Rect;
const get = wings.get;
const selection_back = wings.selection_back;
const textWidth = wings.textWidth;
const white = wings.white;

const TextField = @This();

rect: Rect,
font: *WMFont,
text: std.ArrayList(u8) = .empty,
cursor: usize = 0,
anchor: usize = 0,
view_position: usize = 0,
hidden: bool = false,
/// WMSetTextFieldSecure: each character is drawn as an asterisk, and
/// the text cannot be copied or cut.
secure: bool = false,
/// The scale of the output it was last drawn on, which `look.textField`
/// sets: clicks and scrolling measure the text as it was drawn there.
scale: f32 = 1,

pub fn init(f: *WMFont, rect: Rect) TextField {
    return .{ .rect = rect, .font = f };
}

pub fn deinit(t: *TextField, gpa: Allocator) void {
    t.text.deinit(gpa);
}

/// Draws the text in `f` from now on (WMSetTextFieldFont).
pub fn setFont(t: *TextField, f: *WMFont) void {
    t.font = f;
}

/// offsetWidth: how far the text is inset from the field's top and,
/// with a pixel more, from its left, centring it top to bottom. Worked
/// out from the field's current rect, which an immediate-mode widget
/// sets on every pass.
pub fn offsetWidth(t: *const TextField) i32 {
    return @max(@divTrunc(t.rect.h - @as(i32, @intCast(t.font.height)), 2), 1);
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
    if (t.cursor < t.view_position) t.view_position = t.cursor else t.scrollToCursor();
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
    return t.rect.w - 2 * t.offsetWidth();
}

/// The width of the text from `start` to `end`, as it is drawn, to the
/// nearest logical pixel.
pub fn widthFrom(t: *const TextField, start: usize, end: usize) i32 {
    return @intFromFloat(@round(t.advance(start, end)));
}

/// The width of the text from `start` to `end` in logical pixels, as it
/// is drawn: on a scaled output, as the font at that scale lays it out,
/// which can differ from the 1x font by a pixel or more.
pub fn advance(t: *const TextField, start: usize, end: usize) f32 {
    if (t.secure) return @as(f32, @floatFromInt(charCount(t.text.items[start..end]))) * t.measure(t.mask());
    var buf: [256]u8 = undefined;
    return t.measure(t.shown(start, end, &buf));
}

fn measure(t: *const TextField, s: []const u8) f32 {
    if (t.scale != 1) if (t.font.scaled(t.scale)) |sf| {
        const e = sf.textExtentsUtf8(s) catch return 0;
        return @as(f32, @floatFromInt(e.x_off)) / t.scale;
    } else |_| {};
    return @floatFromInt(textWidth(t.font, s));
}

/// What a secure field shows for each character: a black circle, as
/// GTK and macOS show passwords, or an asterisk when the font has no
/// circle.
fn mask(t: *const TextField) []const u8 {
    const has = (t.font.font.charIndex(0x25CF) catch 0) != 0;
    return if (has) "\u{25CF}" else "*";
}

fn charCount(s: []const u8) usize {
    var n: usize = 0;
    for (s) |ch| {
        if (ch & 0xc0 != 0x80) n += 1;
    }
    return n;
}

/// The text from `start` to `end` as it is drawn: in a secure field, a
/// mask for each character, as many as `buf` holds.
pub fn shown(t: *const TextField, start: usize, end: usize, buf: *[256]u8) []const u8 {
    const s = t.text.items[start..end];
    if (!t.secure) return s;
    const m = t.mask();
    const n = @min(charCount(s), buf.len / m.len);
    for (0..n) |i| @memcpy(buf[i * m.len ..][0..m.len], m);
    return buf[0 .. n * m.len];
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

/// Scrolls right until the end of the text is in view.
fn scrollToEnd(t: *TextField) void {
    const len = t.text.items.len;
    while (t.view_position < len and t.widthFrom(t.view_position, len) > t.usableWidth())
        t.view_position += charForward(t.text.items, t.view_position, len);
}

/// Scrolls right until the cursor is in view.
fn scrollToCursor(t: *TextField) void {
    while (t.view_position < t.cursor and t.widthFrom(t.view_position, t.cursor) >= t.usableWidth())
        t.view_position += charForward(t.text.items, t.view_position, t.cursor);
}

/// Scrolls left while the text up to its end still fits, after text
/// was deleted.
fn scrollBackToFill(t: *TextField) void {
    var vp = t.view_position;
    while (vp > 0) {
        vp -= charBackward(t.text.items, vp);
        if (t.widthFrom(vp, t.text.items.len) >= t.usableWidth()) break;
        t.view_position = vp;
    }
}

/// Replaces the text and puts the cursor at its end. On failure the
/// field is left empty.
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
        t.scrollToEnd();
    } else {
        try t.text.insertSlice(gpa, pos, text);
        t.cursor += text.len;
        t.scrollToCursor();
    }
}

/// Typed or pasted text: it replaces the selection. When there is no
/// memory for the text, the selection stays.
pub fn replaceSelection(t: *TextField, gpa: Allocator, text: []const u8) Allocator.Error!void {
    try t.text.ensureUnusedCapacity(gpa, text.len);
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

/// Removes `count` bytes from `pos`, and the selection with them.
pub fn delete(t: *TextField, pos: usize, count: usize) void {
    if (count == 0 or pos >= t.text.items.len) return;
    const n = @min(count, t.text.items.len - pos);
    t.text.replaceRangeAssumeCapacity(pos, n, "");
    // A deleted selection can start before the view.
    t.view_position = @min(t.view_position, pos);
    if (t.cursor > pos) t.view_position -|= charBackward(t.text.items, t.view_position);
    t.cursor = pos;
    t.anchor = pos;
    t.scrollBackToFill();
}

/// pointToCursorPosition: the cursor position for a click `x` pixels
/// into the field.
pub fn pointToCursor(t: *const TextField, x_: i32) usize {
    const x = x_ - t.offsetWidth() - 1;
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

pub const Mods = keys.Mods;
pub const Key = keys.Key;

/// What a key did. The clipboard keys ask the caller to copy the
/// selection, cut it (copy, then `replaceSelection("")`) or paste.
pub const KeyResult = enum { ignored, handled, copy, cut, paste };

/// The editing keys of handleTextFieldKeyPress: Shift with a cursor
/// movement extends the selection, any other key ends it. WINGs has no
/// clipboard keys; these are the usual Control-A, C, X and V, and
/// Control-Insert, Shift-Insert and Shift-Delete.
pub fn key(t: *TextField, gpa: Allocator, k: Key, mods: Mods) Allocator.Error!KeyResult {
    const items = t.text.items;
    const modified = mods.shift or mods.ctrl;
    var keep = false;
    switch (k) {
        .left => {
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
        .right => {
            if (t.cursor < items.len) {
                var i = t.cursor;
                if (mods.ctrl) {
                    while (i < items.len and items[i] != ' ') i += 1;
                    while (i < items.len and items[i] == ' ') i += 1;
                } else i += charForward(items, i, items.len);
                t.cursor = i;
                t.scrollToCursor();
            }
            keep = mods.shift;
        },
        .home => {
            if (mods.ctrl) return .ignored;
            t.cursor = 0;
            t.view_position = 0;
            keep = mods.shift;
        },
        .end => {
            if (mods.ctrl) return .ignored;
            if (t.cursor < items.len) {
                t.cursor = items.len;
                t.view_position = 0;
                t.scrollToEnd();
            }
            keep = mods.shift;
        },
        .backspace => {
            if (modified) return .ignored;
            const s = t.selection();
            if (s.end > s.start) {
                t.delete(s.start, s.end - s.start);
            } else if (t.cursor > 0) {
                const n = charBackward(items, t.cursor);
                t.delete(t.cursor - n, n);
            }
        },
        .delete => {
            if (mods.shift and !mods.ctrl) return if (t.secure) .ignored else .cut;
            if (modified) return .ignored;
            const s = t.selection();
            if (s.end > s.start) {
                t.delete(s.start, s.end - s.start);
            } else if (t.cursor < items.len) {
                t.delete(t.cursor, charForward(items, t.cursor, items.len));
            }
        },
        .insert => {
            if (mods.ctrl and !mods.shift) return if (t.secure) .ignored else .copy;
            if (mods.shift and !mods.ctrl) return .paste;
            return .ignored;
        },
        .char => |ch| {
            if (mods.ctrl) {
                if (mods.shift) return .ignored;
                switch (ch) {
                    'a', 'A' => t.select(0, items.len),
                    'c', 'C' => return if (t.secure) .ignored else .copy,
                    'x', 'X' => return if (t.secure) .ignored else .cut,
                    'v', 'V' => return .paste,
                    else => return .ignored,
                }
                return .handled;
            }
            if (ch < 0x20 or ch == 0x7f) return .ignored;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ch, &buf) catch return .ignored;
            try t.replaceSelection(gpa, buf[0..n]);
        },
        else => return .ignored,
    }
    if (!keep) t.anchor = t.cursor;
    return .handled;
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
    _ = try t.key(test_gpa, .left, shift);
    _ = try t.key(test_gpa, .left, shift);
    try std.testing.expectEqualStrings("mp", t.selectedText());
    _ = try t.key(test_gpa, .home, shift);
    try std.testing.expectEqualStrings("ls -l /tmp", t.selectedText());
    // Shift-Right from the start shrinks it from the left.
    _ = try t.key(test_gpa, .right, shift);
    try std.testing.expectEqualStrings("s -l /tmp", t.selectedText());
    // An unshifted movement ends it where the cursor went.
    _ = try t.key(test_gpa, .right, .{});
    try std.testing.expectEqualStrings("", t.selectedText());
    try std.testing.expectEqual(2, t.cursor);
    // Shift-End, then a typed character replaces the selection.
    _ = try t.key(test_gpa, .end, shift);
    try std.testing.expectEqualStrings(" -l /tmp", t.selectedText());
    try std.testing.expectEqual(.handled, try t.key(test_gpa, .{ .char = 'x' }, .{}));
    try std.testing.expectEqualStrings("lsx", t.text.items);
    try std.testing.expectEqualStrings("", t.selectedText());
}

test "Backspace and Delete remove the selection, not a character beside it" {
    var tf: TestField = undefined;
    try tf.init(1000, "abcdef");
    defer tf.deinit();
    const t = &tf.t;
    t.select(4, 2);
    _ = try t.key(test_gpa, .backspace, .{});
    try std.testing.expectEqualStrings("abef", t.text.items);
    try std.testing.expectEqual(2, t.cursor);
    t.select(1, 3);
    _ = try t.key(test_gpa, .delete, .{});
    try std.testing.expectEqualStrings("af", t.text.items);
    try std.testing.expectEqual(1, t.cursor);
    _ = try t.key(test_gpa, .delete, .{});
    try std.testing.expectEqualStrings("a", t.text.items);
}

test "a selection moves over whole UTF-8 characters" {
    var tf: TestField = undefined;
    try tf.init(1000, "caf\xc3\xa9 \xe2\x82\xac");
    defer tf.deinit();
    const t = &tf.t;
    _ = try t.key(test_gpa, .left, shift);
    try std.testing.expectEqualStrings("\xe2\x82\xac", t.selectedText());
    _ = try t.key(test_gpa, .left, shift);
    _ = try t.key(test_gpa, .left, shift);
    try std.testing.expectEqualStrings("\xc3\xa9 \xe2\x82\xac", t.selectedText());
}

test "the control keys select all and ask for the clipboard" {
    var tf: TestField = undefined;
    try tf.init(1000, "one two");
    defer tf.deinit();
    const t = &tf.t;
    try std.testing.expectEqual(.handled, try t.key(test_gpa, .{ .char = 'a' }, ctrl));
    try std.testing.expectEqualStrings("one two", t.selectedText());
    try std.testing.expectEqual(.copy, try t.key(test_gpa, .{ .char = 'c' }, ctrl));
    try std.testing.expectEqual(.cut, try t.key(test_gpa, .{ .char = 'x' }, ctrl));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, .{ .char = 'v' }, ctrl));
    try std.testing.expectEqual(.copy, try t.key(test_gpa, .insert, ctrl));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, .insert, shift));
    try std.testing.expectEqual(.cut, try t.key(test_gpa, .delete, shift));
    // Asking leaves the text and the selection alone.
    try std.testing.expectEqualStrings("one two", t.selectedText());
    // Other control keys are not text.
    try std.testing.expectEqual(.ignored, try t.key(test_gpa, .{ .char = 'q' }, ctrl));
    try std.testing.expectEqualStrings("one two", t.text.items);
    // A secure field's text cannot be copied or cut, only pasted over.
    t.secure = true;
    for ([_]struct { TextField.Key, TextField.Mods }{ .{ .{ .char = 'c' }, ctrl }, .{ .{ .char = 'x' }, ctrl }, .{ .insert, ctrl }, .{ .delete, shift } }) |k|
        try std.testing.expectEqual(.ignored, try t.key(test_gpa, k[0], k[1]));
    try std.testing.expectEqual(.paste, try t.key(test_gpa, .{ .char = 'v' }, ctrl));
    try std.testing.expectEqualStrings("one two", t.text.items);
}

test "a secure field shows a circle for each character, and long passwords keep their width" {
    var tf: TestField = undefined;
    try tf.init(200, "aé€1");
    defer tf.deinit();
    const t = &tf.t;
    t.secure = true;
    // DejaVu and Noto Sans have the circle; a font without it shows
    // asterisks rather than empty boxes.
    const circle = (t.font.font.charIndex(0x25CF) catch 0) != 0;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(if (circle) "●●●●" else "****", t.shown(0, t.text.items.len, &buf));
    // Past what a 256-byte buffer could draw, the width still counts
    // every character, so the field scrolls to the cursor.
    const long: [120]u8 = @splat('x');
    try t.setText(test_gpa, &long);
    const one = t.widthFrom(0, 1);
    try std.testing.expect(one > 0);
    try std.testing.expectEqual(120 * one, t.widthFrom(0, long.len));
}

test "Control with Left and Right moves by words as WINGs does" {
    var tf: TestField = undefined;
    try tf.init(1000, "ab  cd ef");
    defer tf.deinit();
    const t = &tf.t;
    _ = try t.key(test_gpa, .left, ctrl);
    // Back past "ef" to the end of the word before it.
    try std.testing.expectEqual(6, t.cursor);
    _ = try t.key(test_gpa, .left, ctrl);
    try std.testing.expectEqual(2, t.cursor);
    // From the end of "ab", over the spaces to the start of "cd".
    _ = try t.key(test_gpa, .right, .{ .ctrl = true, .shift = true });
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
    _ = try t.key(test_gpa, .backspace, .{});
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

test "the text is centred in the field's rect as it is now, not as it was made" {
    var tf: TestField = undefined;
    try tf.init(200, "Hg Hg Hg");
    defer tf.deinit();
    const t = &tf.t;
    // As an immediate-mode widget sets it on each pass, after creation.
    t.rect = .{ .w = 200, .h = 40 };
    const px = try test_gpa.alloc(u8, 200 * 40 * 4);
    defer test_gpa.free(px);
    const cv: Canvas = .{ .width = 200, .height = 40, .pixels = px };
    @import("look.zig").textField(cv, &.default, t, .{});
    // The rows below the inner shadow and above the centred text are
    // white; the middle rows have ink.
    var inked_middle = false;
    for (3..100) |x| {
        for (3..8) |y| try std.testing.expectEqual(white, get(cv, @intCast(x), @intCast(y)));
        for (15..26) |y| if (!std.meta.eql(get(cv, @intCast(x), @intCast(y)), white)) {
            inked_middle = true;
        };
    }
    try std.testing.expect(inked_middle);
    // A click just past the first "Hg" puts the cursor after it.
    t.press(t.offsetWidth() + 1 + t.widthFrom(0, 2) + 1);
    try std.testing.expectEqual(@as(usize, 2), t.cursor);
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
    @import("look.zig").textField(cv, &.default, t, .{});
    // The bottom row of the text, where neither word has ink.
    const y = t.offsetWidth() + @as(i32, @intCast(t.font.height)) - 1;
    const tx = t.offsetWidth() + 1;
    const a_mid = tx + @divTrunc(t.widthFrom(0, 4), 2);
    const b_mid = tx + t.widthFrom(0, 5) + @divTrunc(t.widthFrom(5, 9), 2);
    try std.testing.expectEqual(white, get(cv, a_mid, y));
    try std.testing.expectEqual(selection_back, get(cv, b_mid, y));
    // Past the selection's end it is white again.
    try std.testing.expectEqual(white, get(cv, tx + t.widthFrom(0, 9) + 2, y));
}

test "on a scaled output the selection and cursor sit on the glyphs, drawn once" {
    const Paint = @import("Paint.zig");
    var tf: TestField = undefined;
    try tf.init(200, "aaaa bbbb cccc");
    defer tf.deinit();
    const t = &tf.t;
    var cache: Paint.ImageCache = .{ .gpa = test_gpa };
    defer cache.deinit();
    // The field painted at twice the size in device pixels (B, G, R, X):
    // plain, with "bbbb" selected, and with the cursor after "aaaa".
    var shots: [3][]u8 = .{ &.{}, &.{}, &.{} };
    defer for (shots) |s| test_gpa.free(s);
    for (&shots, 0..) |*shot, i| {
        t.select(if (i == 1) 5 else 4, if (i == 1) 9 else 4);
        var p = try Paint.init(test_gpa, 200, 20, 2, &cache);
        defer p.deinit();
        @import("look.zig").textField(p.canvas(), &.default, t, .{ .focused = i == 2 });
        p.flush(null);
        shot.* = try test_gpa.alloc(u8, @as(usize, p.deviceWidth()) * p.deviceHeight() * 4);
        p.output(shot.*);
    }
    const px = struct {
        fn at(s: []const u8, x: i32, y: i32) [3]u8 {
            const o = (@as(usize, @intCast(y)) * 400 + @as(usize, @intCast(x))) * 4;
            return .{ s[o + 2], s[o + 1], s[o] };
        }
    }.at;
    const sel: [3]u8 = .{ selection_back.r, selection_back.g, selection_back.b };
    const paper: [3]u8 = .{ 0xff, 0xff, 0xff };
    // Where the glyphs end, as the font at twice the size lays them out.
    const sf = try tf.f.scaled(2);
    const ox = 2 * (t.offsetWidth() + 1);
    const left = ox + (try sf.textExtentsUtf8("aaaa ")).x_off;
    const right = ox + (try sf.textExtentsUtf8("aaaa bbbb")).x_off;
    const cursor = ox + (try sf.textExtentsUtf8("aaaa")).x_off;
    // The bottom row of the text, where no glyph has ink.
    const yb = 2 * (t.offsetWidth() + @as(i32, @intCast(t.font.height))) - 1;
    try std.testing.expectEqual(paper, px(shots[1], left - 1, yb));
    try std.testing.expectEqual(sel, px(shots[1], left, yb));
    try std.testing.expectEqual(sel, px(shots[1], right - 1, yb));
    try std.testing.expectEqual(paper, px(shots[1], right, yb));
    try std.testing.expectEqual(paper, px(shots[2], cursor - 1, yb));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, px(shots[2], cursor, yb));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, px(shots[2], cursor + 1, yb));
    try std.testing.expectEqual(paper, px(shots[2], cursor + 2, yb));
    // Inside the selection, where the plain field is white the selected
    // one is the selection colour: no ink of the text drawn twice.
    var y = 2 * t.offsetWidth();
    while (y <= yb) : (y += 1) {
        var x = left;
        while (x < right) : (x += 1) {
            if (std.mem.eql(u8, &px(shots[0], x, y), &paper)) try std.testing.expectEqual(sel, px(shots[1], x, y));
        }
    }
}
