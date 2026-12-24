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
const proplist = @import("../config/proplist.zig");
const xdg_paths = @import("../config/xdg_paths.zig");
const gnustep_paths = @import("../config/gnustep_paths.zig");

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
        return @fromBackingInt(@intCast(std.hash.Wyhash.hash(index, name)));
    }

    /// A part of this widget, such as a list's scroller or a scroller's
    /// arrow.
    pub fn child(id: Id, comptime part: @EnumLiteral()) Id {
        return @fromBackingInt(@intCast(std.hash.Wyhash.hash(@backingInt(id), @tagName(part))));
    }
};

pub const Mods = keys.Mods;
pub const Key = keys.Key;

pub const Event = union(enum) {
    none,
    motion,
    /// `mods`: the modifier keys held, as for Shift with a click.
    press: struct { button: u32, time: u32, mods: Mods = .{} },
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

/// Where scrollers put their arrows: one at each end, as Haiku does, or
/// both together at the bottom of a vertical scroller and the left of a
/// horizontal one, as NeXTSTEP does.
pub const ArrowPlacement = enum {
    apart,
    together,

    /// The Global domain's key, with the value "Apart" or "Together".
    pub const key = "ScrollerArrows";

    pub fn parse(s: []const u8) ArrowPlacement {
        return if (std.ascii.eqlIgnoreCase(s, "Together")) .together else .apart;
    }

    pub fn name(a: ArrowPlacement) []const u8 {
        return if (a == .together) "Together" else "Apart";
    }

    /// The placement the user chose: `key` in their Global domain.
    pub fn read(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) ArrowPlacement {
        var buf: [32]u8 = undefined;
        return parse(readGlobal(gpa, io, env, key, &buf) orelse return .apart);
    }
};

/// The accent the user chose: `AccentColor` in their Global domain.
pub fn readAccent(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) wings.Palette.Accent {
    var buf: [32]u8 = undefined;
    return .parse(readGlobal(gpa, io, env, wings.Palette.Accent.key, &buf) orelse return .blue);
}

/// The string value of `name` in the user's Global domain, copied into
/// `buf`; null when it is not set or does not fit.
fn readGlobal(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8, buf: []u8) ?[]const u8 {
    const path = xdg_paths.userDefaultsPath(gpa, env, gnustep_paths.homeDir(env), "Global") catch return null;
    defer gpa.free(path);
    const d = proplist.parseFile(gpa, io, .cwd(), path, null) catch return null;
    defer d.release();
    if (!d.isDictionary()) return null;
    const s = (d.getStr(name) orelse return null).getString() orelse return null;
    if (s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

/// Where every scroller in the program puts its arrows. A program sets
/// it at start, from `ArrowPlacement.read`.
pub var scroller_arrows: ArrowPlacement = .apart;

/// A scroller's parts in `r` when it shows `visible` of `total` from
/// `pos`: the arrows placed as `scroller_arrows` says, the trough beside
/// them, and the knob in it (none when all of it shows). The knob
/// travels the whole trough; the arrows, knob and trough share their
/// outlines.
pub fn scrollerParts(r: Rect, axis: wings.Axis, pos: i32, visible: i32, total: i32) ScrollerParts {
    const vertical = axis == .vertical;
    const a: i32 = scroller_width - 1;
    const together = scroller_arrows == .together;
    var p: ScrollerParts = undefined;
    if (vertical) {
        // Together, both arrows at the bottom, the up arrow first.
        const less_y = if (together) r.y + r.h - 2 * a else r.y;
        p.less = .{ .x = r.x, .y = less_y, .w = r.w, .h = a };
        p.more = .{ .x = r.x, .y = r.y + r.h - a, .w = r.w, .h = a };
        p.trough = .{ .x = r.x, .y = if (together) r.y else r.y + a, .w = r.w, .h = r.h - 2 * a };
    } else {
        // Together, both arrows at the left, the left arrow first.
        const more_x = if (together) r.x + a else r.x + r.w - a;
        p.less = .{ .x = r.x, .y = r.y, .w = a, .h = r.h };
        p.more = .{ .x = more_x, .y = r.y, .w = a, .h = r.h };
        p.trough = .{ .x = r.x + if (together) 2 * a else a, .y = r.y, .w = r.w - 2 * a, .h = r.h };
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
/// outline, a knob with grip lines, and arrow buttons, the `pressed` one
/// drawn pushed in. With nothing to scroll it blends into the panel, as
/// Haiku draws a disabled scroll bar: a flat trough of the panel's gray,
/// light outlines, disabled arrow faces and faint arrows. Each arrow's
/// face reaches a pixel into what follows it towards the trough, so it
/// shares its edge with the knob, or with the other arrow when they are
/// together.
pub fn paintScroller(cv: font.Canvas, pal: *const wings.Palette, r: Rect, axis: wings.Axis, pos: i32, visible: i32, total: i32, pressed: ScrollerArrow) void {
    const vertical = axis == .vertical;
    const p = scrollerParts(r, axis, pos, visible, total);
    const enabled = p.knob != null;
    if (enabled) {
        wings.gradient(cv, r.x, r.y, r.w, r.h, pal.trough.top, pal.trough.bottom, axis.cross());
    } else wings.fill(cv, r.x, r.y, r.w, r.h, pal.gray);
    wings.rectangle(cv, r.x, r.y, r.w - 1, r.h - 1, if (enabled) pal.outline else pal.face_disabled.edge);
    if (p.knob) |k| {
        wings.controlFace(cv, pal, k.x, k.y, k.w, k.h, .normal, axis.cross());
        if ((if (vertical) k.h else k.w) >= 14) wings.grip(cv, pal, k, axis, 3);
    }
    const col = if (enabled) pal.mark else pal.shade;
    inline for (.{ p.less, p.more }, .{ true, false }) |ar, less| {
        var f = ar;
        if (vertical) f.h += 1 else f.w += 1;
        // Apart, the trough is after the less arrow and before the more
        // one. Together it is before both arrows of a vertical scroller
        // and after both of a horizontal one.
        const back = if (scroller_arrows == .together) vertical else !less;
        if (back) {
            if (vertical) f.y -= 1 else f.x -= 1;
        }
        const held = pressed == (if (less) ScrollerArrow.less else ScrollerArrow.more);
        const face: wings.Face = if (!enabled) .disabled else if (held) .pushed else .normal;
        wings.controlFace(cv, pal, f.x, f.y, f.w, f.h, face, axis.cross());
        const dir: wings.Direction = if (vertical) (if (less) .up else .down) else (if (less) .left else .right);
        wings.arrow(cv, f, dir, 8, col);
    }
}

/// `s`, or as much of it as fits in `w` followed by an ellipsis.
pub fn fit(f: *font.WMFont, s: []const u8, w: i32, buf: *[256]u8) []const u8 {
    if (wings.textWidth(f, s) <= w) return s;
    const ellipsis = "\u{2026}";
    // The longest start of the text that leaves room for the ellipsis,
    // cut only between clusters, and not after a space, which would
    // stand before the ellipsis.
    var n: usize = @min(f.fittingPrefix(s, w - wings.textWidth(f, ellipsis)) catch 0, buf.len - ellipsis.len);
    if (n < s.len and n > 0) n = font.clusterBefore(s, font.clusterAfter(s, n));
    while (n > 0) : (n = font.clusterBefore(s, n)) {
        if (s[n - 1] == ' ') continue;
        @memcpy(buf[0..n], s[0..n]);
        @memcpy(buf[n..][0..ellipsis.len], ellipsis);
        // Shaped on its own, the start can be a pixel wider than inside
        // the whole text.
        if (wings.textWidth(f, buf[0 .. n + ellipsis.len]) <= w) return buf[0 .. n + ellipsis.len];
    }
    return "";
}

test "together, a scroller's arrows are at its bottom or left, next to each other, and the knob starts at the far end" {
    const saved = scroller_arrows;
    defer scroller_arrows = saved;
    scroller_arrows = .together;
    const a = scroller_width - 1;
    const v = scrollerParts(.{ .x = 10, .y = 20, .w = scroller_width, .h = 200 }, .vertical, 0, 10, 40);
    try std.testing.expectEqual(@as(i32, 20 + 200 - 2 * a), v.less.y);
    try std.testing.expectEqual(v.less.y + a, v.more.y);
    try std.testing.expectEqual(@as(i32, 20 + 200), v.more.y + v.more.h);
    try std.testing.expectEqual(@as(i32, 20), v.trough.y);
    try std.testing.expectEqual(v.less.y, v.trough.y + v.trough.h);
    try std.testing.expectEqual(@as(i32, 20), v.knob.?.y);
    const h = scrollerParts(.{ .x = 10, .y = 20, .w = 200, .h = scroller_width }, .horizontal, 30, 10, 40);
    try std.testing.expectEqual(@as(i32, 10), h.less.x);
    try std.testing.expectEqual(@as(i32, 10 + a), h.more.x);
    try std.testing.expectEqual(@as(i32, 10 + 2 * a), h.trough.x);
    try std.testing.expectEqual(@as(i32, 10 + 200), h.trough.x + h.trough.w);
    // Scrolled to the end, the knob reaches the right end.
    try std.testing.expectEqual(@as(i32, 10 + 200), h.knob.?.x + h.knob.?.w);
}

test "the widgets compile" {
    std.testing.refAllDecls(Context);
}
