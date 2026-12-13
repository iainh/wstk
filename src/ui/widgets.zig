//! What the immediate-mode widgets (Context.zig) share with programs
//! that draw their own: events, ids, scrollers.
//!
//! WINGs has WMList, WMScroller, WMSlider and WMColorWell, which wings.zig
//! lacks; they are drawn here the way wlist.c, wscroller.c, wslider.c and
//! wcolorwell.c draw them.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");

const Allocator = std.mem.Allocator;

pub const Rect = wings.Rect;
pub const Rgb = wings.Rgb;
pub const Point = wings.Point;

/// A widget's name from one pass to the next, for the widget that has
/// the pointer captured or the keyboard.
pub const Id = enum(u64) {
    _,

    /// The widget called `name`, the `index`th of that name.
    pub fn of(name: []const u8, index: usize) Id {
        return @enumFromInt(std.hash.Wyhash.hash(index, name));
    }

    /// A part of this widget, such as a list's scroller or a scroller's
    /// arrow.
    pub fn child(id: Id, comptime part: @EnumLiteral()) Id {
        return @enumFromInt(std.hash.Wyhash.hash(@intFromEnum(id), @tagName(part)));
    }
};

pub const Mods = keys.Mods;
pub const Key = keys.Key;

pub const Event = union(enum) {
    none,
    motion,
    press: struct { button: u32, time: u32 },
    release: u32,
    scroll: i32,
    key: struct { key: Key, mods: Mods = .{} },
};

pub const Context = @import("Context.zig");

/// The width of a vertical scroller, and the height of a horizontal one.
pub const scroller_width = 18;

pub const ScrollerParts = struct { trough: Rect, knob: ?Rect, less: Rect, more: Rect };

/// A scroller's arrow, such as the one held down.
pub const ScrollerArrow = enum { none, less, more };

/// A scroller's parts in `r` when it shows `visible` of `total` from
/// `pos`: an arrow at each end, as Haiku puts them, the trough between,
/// and the knob in it (none when all of it shows). The knob travels the
/// whole trough; the arrows, knob and trough share their outlines.
pub fn scrollerParts(r: Rect, axis: wings.Axis, pos: i32, visible: i32, total: i32) ScrollerParts {
    const vertical = axis == .vertical;
    const a = scroller_width - 1;
    var p: ScrollerParts = undefined;
    if (vertical) {
        p.less = .{ .x = r.x, .y = r.y, .w = r.w, .h = a };
        p.more = .{ .x = r.x, .y = r.y + r.h - a, .w = r.w, .h = a };
        p.trough = .{ .x = r.x, .y = r.y + a, .w = r.w, .h = r.h - 2 * a };
    } else {
        p.less = .{ .x = r.x, .y = r.y, .w = a, .h = r.h };
        p.more = .{ .x = r.x + r.w - a, .y = r.y, .w = a, .h = r.h };
        p.trough = .{ .x = r.x + a, .y = r.y, .w = r.w - 2 * a, .h = r.h };
    }
    p.knob = null;
    if (total > visible and visible > 0) {
        const len = if (vertical) p.trough.h else p.trough.w;
        const kl = @max(a, @divTrunc(len * visible, total));
        const span = len - kl;
        const off = @divTrunc(span * std.math.clamp(pos, 0, total - visible), total - visible);
        p.knob = if (vertical)
            .{ .x = r.x, .y = p.trough.y + off, .w = r.w, .h = kl }
        else
            .{ .x = p.trough.x + off, .y = r.y, .w = kl, .h = r.h };
    }
    return p;
}

/// Paints the scroller `scrollerParts` lays out: a light trough in an
/// outline, a knob with grip lines, and arrow buttons whose arrows are
/// dimmed when there is nothing to scroll; the `pressed` arrow is drawn
/// pushed in. Each arrow's face reaches a pixel into the trough, so its
/// edge is the knob's when they meet.
pub fn paintScroller(cv: font.Canvas, pal: *const wings.Palette, r: Rect, axis: wings.Axis, pos: i32, visible: i32, total: i32, pressed: ScrollerArrow) void {
    const vertical = axis == .vertical;
    const p = scrollerParts(r, axis, pos, visible, total);
    wings.gradient(cv, r.x, r.y, r.w, r.h, pal.trough.top, pal.trough.bottom, axis.cross());
    wings.rectangle(cv, r.x, r.y, r.w - 1, r.h - 1, pal.outline);
    if (p.knob) |k| {
        wings.controlFace(cv, pal, k.x, k.y, k.w, k.h, .normal, axis.cross());
        if ((if (vertical) k.h else k.w) >= 14) wings.grip(cv, pal, k, axis, 3);
    }
    const col = if (p.knob != null) pal.mark else pal.disabled;
    inline for (.{ p.less, p.more }, .{ true, false }) |ar, less| {
        var f = ar;
        if (vertical) f.h += 1 else f.w += 1;
        if (!less) {
            if (vertical) f.y -= 1 else f.x -= 1;
        }
        const held = pressed == (if (less) ScrollerArrow.less else ScrollerArrow.more);
        wings.controlFace(cv, pal, f.x, f.y, f.w, f.h, if (held) .pushed else .normal, axis.cross());
        const dir: wings.Direction = if (vertical) (if (less) .up else .down) else (if (less) .left else .right);
        wings.arrow(cv, f, dir, 8, col);
    }
}

/// `s`, or as much of it as fits in `w` followed by an ellipsis.
pub fn fit(f: *font.WMFont, s: []const u8, w: i32, buf: *[256]u8) []const u8 {
    if (wings.textWidth(f, s) <= w) return s;
    // A usize: @min with buf.len - 3 alone would make it a u8, which
    // n + 3 overflows.
    var n: usize = @min(s.len, buf.len - 3);
    while (n > 0) : (n -= 1) {
        // Cut only between UTF-8 characters.
        if (n < s.len and s[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], s[0..n]);
        @memcpy(buf[n..][0..3], "\u{2026}");
        if (wings.textWidth(f, buf[0 .. n + 3]) <= w) return buf[0 .. n + 3];
    }
    return "";
}

test "the widgets compile" {
    std.testing.refAllDecls(Context);
}
