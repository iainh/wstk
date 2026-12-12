//! Lays a page out in rows, columns, forms and groups, so its controls
//! follow the font and the window's size without arithmetic in the page.
//!
//! A page builds the tree on every pass, calls `solve`, then calls its
//! widgets at `rect(handle)`. Each item has a minimum, preferred and
//! maximum size, as in Haiku's layout kit and Qt's size hints. A row or
//! column gives each item its preferred size, shares out the room left
//! by stretch factors up to each item's maximum (Qt's qGeomCalc), and
//! shrinks items towards their minimums when there is too little. Widths
//! are settled first and heights after, so a wrapping label is as tall as
//! its final width needs (GTK's height for width). Spacing and insets are
//! named by role and come from the theme, as Haiku's be_control_look
//! gives them.

const std = @import("std");
const font = @import("../render/font.zig");
const wings = @import("wings.zig");
const Theme = @import("Theme.zig");
const Allocator = std.mem.Allocator;
const Rect = wings.Rect;
const Axis = wings.Axis;

const Layout = @This();

/// Where the tree's nodes live: the pass's arena.
gpa: Allocator,
theme: *const Theme,
nodes: std.ArrayList(Node) = .empty,
/// The column the page is laid out in, filling the area.
root: Handle,
area: Rect,

/// A node of the tree, for its rectangle once solved.
pub const Handle = enum(u32) { _ };

/// No limit on a size.
pub const unlimited: i32 = std.math.maxInt(i32) / 4;

/// A gap between items or around a container's contents, by role.
pub const Gap = union(enum) {
    none,
    /// Between closely related items, such as a label and its field.
    half,
    /// Between items.
    item,
    /// Inside a group's frame, and between groups.
    wide,
    px: i32,
};

/// Where an item sits across its row or column when it is given more
/// room than it takes. `fill` takes the room, up to the item's maximum.
pub const Align = enum { fill, start, center, end };

pub const Options = struct {
    min_width: ?i32 = null,
    min_height: ?i32 = null,
    max_width: ?i32 = null,
    max_height: ?i32 = null,
    /// The item's share of the room left over along its row or column;
    /// 0 takes none.
    stretch: u16 = 0,
    /// Takes room left over, as a stretch of 1, and may grow past its
    /// preferred size however large it is.
    expand: bool = false,
    @"align": Align = .fill,
    /// Containers only: between their items; else `.item`.
    spacing: ?Gap = null,
    /// Containers only: around their contents; else none, or `.wide`
    /// for a group.
    inset: ?Gap = null,
};

/// The sizes an item can take along one axis.
pub const Range = struct {
    min: i32 = 0,
    pref: i32 = 0,
    max: i32 = unlimited,

    pub fn fixed(v: i32) Range {
        return .{ .min = v, .pref = v, .max = v };
    }
};

/// The fonts a label can be in.
pub const TextFont = enum { normal, bold, small, title };

const none = std.math.maxInt(u32);

const Node = struct {
    kind: Kind,
    o: Options,
    first: u32 = none,
    last: u32 = none,
    next: u32 = none,
    w: Range = .{},
    h: Range = .{},
    rect: Rect = .{},
    /// What a row or column gave the node along its axis.
    size: i32 = 0,
};

const Kind = union(enum) {
    box: struct { axis: Axis, group: bool = false },
    form: struct { label_w: i32 = 0, trailing_w: i32 = 0 },
    form_row,
    either: struct { chosen: u1 = 0 },
    leaf,
    wrap: struct { font: *font.WMFont, text: []const u8 },
};

/// A layout of `area`, its root a column with `o`. Its nodes live in
/// `gpa`, which is meant to be an arena freed with the pass.
pub fn init(gpa: Allocator, theme: *const Theme, area: Rect, o: Options) Allocator.Error!Layout {
    var l: Layout = .{ .gpa = gpa, .theme = theme, .root = undefined, .area = area };
    l.root = try l.add(null, .{ .box = .{ .axis = .vertical } }, o);
    return l;
}

// ---- containers ----

/// Items side by side.
pub fn row(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .{ .box = .{ .axis = .horizontal } }, o);
}

/// Items one above the other.
pub fn column(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .{ .box = .{ .axis = .vertical } }, o);
}

/// A column inside a titled frame: its contents start below the title
/// and `.wide` in from the frame. Draw the frame with `frameBox` at its
/// rect.
pub fn group(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .{ .box = .{ .axis = .vertical, .group = true } }, o);
}

/// Rows of a label and a field, the labels in one column as wide as the
/// widest, the fields in the next, and each row's optional trailing item
/// (such as a unit or a value) in a third. Add rows with `formRow`.
pub fn form(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .{ .form = .{} }, o);
}

pub const FormRow = struct {
    /// Add the field to it, then the trailing item if there is one.
    row: Handle,
    label: Handle,
};

/// A row of `form_` labelled `text`, centred on the row's height.
pub fn formRow(l: *Layout, form_: Handle, text: []const u8) Allocator.Error!FormRow {
    const r = try l.add(form_, .form_row, .{});
    return .{ .row = r, .label = try l.label(r, text, .normal, .{}) };
}

/// Two arrangements of the same items: the first while its minimum width
/// fits, else the second. Add exactly two children; `chosen` says which
/// was laid out, and the other's rects are empty.
pub fn either(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .{ .either = .{} }, o);
}

// ---- items ----

/// An item of the given sizes.
pub fn leaf(l: *Layout, parent: Handle, w: Range, h: Range, o: Options) Allocator.Error!Handle {
    const i = try l.add(parent, .leaf, o);
    l.node(i).w = w;
    l.node(i).h = h;
    return i;
}

/// A control of its natural sizes, which grows past them when it is
/// asked to take room left over (as a GTK widget with hexpand does).
fn control(l: *Layout, parent: Handle, w: Range, h: Range, o: Options) Allocator.Error!Handle {
    const grows = o.expand or o.stretch > 0;
    return l.leaf(parent, if (grows) .{ .min = w.min, .pref = w.pref } else w, if (grows) .{ .min = h.min, .pref = h.pref } else h, o);
}

/// A fixed gap of `px` both ways.
pub fn space(l: *Layout, parent: Handle, px: i32) Allocator.Error!Handle {
    return l.leaf(parent, .fixed(px), .fixed(px), .{});
}

/// A gap that takes the room left over, pushing the items after it to
/// the far end (Haiku's glue).
pub fn glue(l: *Layout, parent: Handle) Allocator.Error!Handle {
    return l.leaf(parent, .{}, .{}, .{ .expand = true });
}

/// A `label` showing `text` on one line. It takes the height it is given
/// and centres its text in it.
pub fn label(l: *Layout, parent: Handle, text: []const u8, f: TextFont, o: Options) Allocator.Error!Handle {
    const w = wings.textWidth(l.fontOf(f), text) + 8;
    return l.control(parent, .{ .min = w, .pref = w }, .{ .min = l.lineOf(f), .pref = l.lineOf(f) }, o);
}

/// A `label` with `.wrap`: as tall as its text needs at the width it is
/// given, and no narrower than its longest word.
pub fn wrapLabel(l: *Layout, parent: Handle, text: []const u8, f: TextFont, o: Options) Allocator.Error!Handle {
    const fnt = l.fontOf(f);
    var longest: i32 = 0;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| longest = @max(longest, wings.textWidth(fnt, word));
    const i = try l.add(parent, .{ .wrap = .{ .font = fnt, .text = text } }, o);
    l.node(i).w = .{ .min = longest + 8, .pref = wings.textWidth(fnt, text) + 8 };
    return i;
}

/// A command button: its label and 12 pixels each side.
pub fn button(l: *Layout, parent: Handle, text: []const u8, o: Options) Allocator.Error!Handle {
    const w = wings.textWidth(l.theme.fonts.normal, text) + 24;
    return l.control(parent, .fixed(w), .fixed(l.theme.metrics.button_height), o);
}

/// A check box or radio button with its label.
pub fn checkBox(l: *Layout, parent: Handle, text: []const u8, o: Options) Allocator.Error!Handle {
    const w = 16 + 5 + 8 + wings.textWidth(l.theme.fonts.normal, text);
    return l.control(parent, .{ .min = w, .pref = w }, .fixed(l.theme.metrics.row_height), o);
}

/// A pop-up button as wide as its widest item.
pub fn popUp(l: *Layout, parent: Handle, items: []const []const u8, o: Options) Allocator.Error!Handle {
    var w: i32 = 0;
    for (items) |s| w = @max(w, 6 + wings.textWidth(l.theme.fonts.normal, s) + 4 + wings.PopUpButton.arrow_width + 2);
    return l.control(parent, .fixed(w), .fixed(l.theme.metrics.field_height), o);
}

/// A text field: about ten lines' height wide, and narrower if need be.
pub fn field(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    const line = l.theme.metrics.line_height;
    return l.control(parent, .{ .min = 4 * line, .pref = 10 * line, .max = unlimited }, .fixed(l.theme.metrics.field_height), o);
}

/// A slider, growing as wide as it is let.
pub fn slider(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    const line = l.theme.metrics.line_height;
    return l.control(parent, .{ .min = 6 * line, .pref = 10 * line, .max = unlimited }, .fixed(slider_height), o);
}

/// The height the slider is drawn at.
pub const slider_height = 20;

/// A list showing `rows` rows, growing both ways as it is let.
pub fn list(l: *Layout, parent: Handle, rows: i32, o: Options) Allocator.Error!Handle {
    const line = l.theme.metrics.line_height;
    const h = rows * l.theme.metrics.row_height + 4;
    return l.control(parent, .{ .min = 6 * line, .pref = 12 * line, .max = unlimited }, .{ .min = h, .pref = h, .max = unlimited }, o);
}

// ---- results ----

/// Lays the tree out in `area`.
pub fn solve(l: *Layout) void {
    const r: u32 = @intFromEnum(l.root);
    l.measureWidth(r);
    l.arrangeWidth(r, l.area.x, l.area.w);
    l.measureHeight(r);
    l.arrangeHeight(r, l.area.y, l.area.h);
}

/// Where `h` was laid out; empty for an `either`'s unchosen side.
pub fn rect(l: *const Layout, h: Handle) Rect {
    return l.nodes.items[@intFromEnum(h)].rect;
}

/// Which of an `either`'s two children was laid out: 0 or 1.
pub fn chosen(l: *const Layout, h: Handle) u1 {
    return l.nodes.items[@intFromEnum(h)].kind.either.chosen;
}

// ---- building ----

fn add(l: *Layout, parent: ?Handle, kind: Kind, o: Options) Allocator.Error!Handle {
    const i: u32 = @intCast(l.nodes.items.len);
    try l.nodes.append(l.gpa, .{ .kind = kind, .o = o });
    if (parent) |p| {
        const pn = l.node(p);
        if (pn.last == none) pn.first = i else l.nodes.items[pn.last].next = i;
        pn.last = i;
    }
    return @enumFromInt(i);
}

fn node(l: *Layout, h: Handle) *Node {
    return &l.nodes.items[@intFromEnum(h)];
}

fn fontOf(l: *const Layout, f: TextFont) *font.WMFont {
    return switch (f) {
        .normal => l.theme.fonts.normal,
        .bold => l.theme.fonts.bold,
        .small => l.theme.small,
        .title => l.theme.title,
    };
}

fn lineOf(l: *const Layout, f: TextFont) i32 {
    return switch (f) {
        .normal, .bold => l.theme.metrics.line_height,
        .small => l.theme.metrics.small_height,
        .title => @as(i32, @intCast(l.theme.title.height)) + 1,
    };
}

fn gap(l: *const Layout, g: Gap) i32 {
    const m = l.theme.metrics;
    return switch (g) {
        .none => 0,
        .half => @divTrunc(m.item_spacing, 2),
        .item => m.item_spacing,
        .wide => m.group_inset,
        .px => |v| v,
    };
}

const Insets = struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };

fn insets(l: *const Layout, n: *const Node) Insets {
    const is_group = n.kind == .box and n.kind.box.group;
    const g = l.gap(n.o.inset orelse if (is_group) Gap.wide else Gap.none);
    return .{ .left = g, .right = g, .bottom = g, .top = if (is_group) l.theme.metrics.frame_top else g };
}

fn spacing(l: *const Layout, n: *const Node) i32 {
    return l.gap(n.o.spacing orelse .item);
}

/// The children of node `i`.
const Children = struct {
    nodes: []Node,
    at: u32,

    fn next(it: *Children) ?u32 {
        if (it.at == none) return null;
        const i = it.at;
        it.at = it.nodes[i].next;
        return i;
    }
};

fn children(l: *Layout, i: u32) Children {
    return .{ .nodes = l.nodes.items, .at = l.nodes.items[i].first };
}

fn count(l: *Layout, i: u32) u32 {
    var it = l.children(i);
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// `r` with the node's own minimum and maximum applied.
fn constrain(r: Range, min: ?i32, max: ?i32) Range {
    var out = r;
    if (min) |v| out.min = v;
    if (max) |v| out.max = v;
    out.min = @min(out.min, out.max);
    out.pref = std.math.clamp(out.pref, out.min, out.max);
    return out;
}

/// `a + b`, not past `unlimited`.
fn sum(a: i32, b: i32) i32 {
    return @min(unlimited, a + b);
}

const Dim = enum { width, height };

fn range(n: *Node, comptime d: Dim) *Range {
    return if (d == .width) &n.w else &n.h;
}

/// The sizes of a row or column along `d`: summed along its axis, the
/// largest across it.
fn measureBox(l: *Layout, i: u32, comptime d: Dim) Range {
    const n = &l.nodes.items[i];
    const along = (n.kind.box.axis == .horizontal) == (d == .width);
    const sp = l.spacing(n);
    var r: Range = .{};
    var first = true;
    var it = l.children(i);
    while (it.next()) |ci| {
        const cr = range(&l.nodes.items[ci], d).*;
        if (along) {
            const g: i32 = if (first) 0 else sp;
            r.min = sum(r.min, cr.min + g);
            r.pref = sum(r.pref, cr.pref + g);
        } else {
            r.min = @max(r.min, cr.min);
            r.pref = @max(r.pref, cr.pref);
        }
        first = false;
    }
    // A container grows as far as it is let (its default maximum); its
    // items keep to their own maximums inside it.
    return r;
}

fn padded(r: Range, before: i32, after: i32) Range {
    return .{ .min = r.min + before + after, .pref = r.pref + before + after, .max = r.max };
}

fn measureWidth(l: *Layout, i: u32) void {
    var it = l.children(i);
    while (it.next()) |ci| l.measureWidth(ci);
    const n = &l.nodes.items[i];
    const in = l.insets(n);
    var r = n.w;
    switch (n.kind) {
        .leaf, .wrap => {},
        .box => r = padded(l.measureBox(i, .width), in.left, in.right),
        .form => |*f| {
            f.* = .{};
            var field_r: Range = .{};
            var rows = l.children(i);
            while (rows.next()) |ri| {
                var cells = l.children(ri);
                var k: u32 = 0;
                while (cells.next()) |ci| : (k += 1) {
                    const cr = l.nodes.items[ci].w;
                    switch (k) {
                        0 => f.label_w = @max(f.label_w, cr.pref),
                        1 => field_r = .{ .min = @max(field_r.min, cr.min), .pref = @max(field_r.pref, cr.pref) },
                        else => f.trailing_w = @max(f.trailing_w, cr.pref),
                    }
                }
            }
            const half = l.gap(.half);
            const fixed = f.label_w + half + if (f.trailing_w > 0) half + f.trailing_w else 0;
            r = padded(.{ .min = fixed + field_r.min, .pref = fixed + field_r.pref }, in.left, in.right);
        },
        .form_row => {},
        .either => {
            std.debug.assert(l.count(i) == 2);
            const a = l.nodes.items[n.first].w;
            const b = l.nodes.items[l.nodes.items[n.first].next].w;
            r = .{ .min = @min(a.min, b.min), .pref = a.pref };
        },
    }
    n.w = constrain(r, n.o.min_width, n.o.max_width);
}

fn measureHeight(l: *Layout, i: u32) void {
    // Only an either's chosen side was given a width.
    if (l.nodes.items[i].kind == .either) {
        l.measureHeight(l.side(i, l.nodes.items[i].kind.either.chosen));
    } else {
        var it = l.children(i);
        while (it.next()) |ci| l.measureHeight(ci);
    }
    const n = &l.nodes.items[i];
    const in = l.insets(n);
    var r = n.h;
    switch (n.kind) {
        .leaf => {},
        .wrap => |t| {
            const h = @max(wings.textHeight(t.font, t.text, n.rect.w - 8, true), @as(i32, @intCast(t.font.height)) + 1);
            r = .{ .min = h, .pref = h };
        },
        .box => r = padded(l.measureBox(i, .height), in.top, in.bottom),
        .form_row => {
            r = .{};
            var cells = l.children(i);
            while (cells.next()) |ci| {
                const cr = l.nodes.items[ci].h;
                r.min = @max(r.min, cr.min);
                r.pref = @max(r.pref, cr.pref);
            }
        },
        .form => {
            r = .{};
            const sp = l.spacing(n);
            var first = true;
            var rows = l.children(i);
            while (rows.next()) |ri| {
                const g: i32 = if (first) 0 else sp;
                r.min += l.nodes.items[ri].h.min + g;
                r.pref += l.nodes.items[ri].h.pref + g;
                first = false;
            }
            r = padded(r, in.top, in.bottom);
        },
        .either => |e| r = l.nodes.items[l.side(i, e.chosen)].h,
    }
    n.h = constrain(r, n.o.min_height, n.o.max_height);
}

fn side(l: *Layout, i: u32, which: u1) u32 {
    const a = l.nodes.items[i].first;
    return if (which == 0) a else l.nodes.items[a].next;
}

/// Where an item `r` long sits in `avail` from `at`, aligned by `a`.
fn place(r: Range, a: Align, at: i32, avail: i32) struct { at: i32, size: i32 } {
    const size = @max(0, @min(avail, if (a == .fill) r.max else r.pref));
    const off = switch (a) {
        .fill, .start => 0,
        .center => @divTrunc(avail - size, 2),
        .end => avail - size,
    };
    return .{ .at = at + off, .size = size };
}

fn weight(n: *const Node) i64 {
    return if (n.o.stretch > 0) n.o.stretch else if (n.o.expand) 1 else 0;
}

/// Shares `total` between node `i`'s children along `d`, gaps of `sp`
/// between them, into each child's `size`: preferred sizes, then the
/// room left by weight up to each maximum, or shrunk towards the
/// minimums when there is too little.
fn distribute(l: *Layout, i: u32, total: i32, sp: i32, comptime d: Dim) void {
    const nodes = l.nodes.items;
    const n = l.count(i);
    if (n == 0) return;
    const avail = total - sp * @as(i32, @intCast(n - 1));
    var sum_min: i64 = 0;
    var sum_pref: i64 = 0;
    var it = l.children(i);
    while (it.next()) |ci| {
        const r = range(&nodes[ci], d).*;
        sum_min += r.min;
        sum_pref += r.pref;
        nodes[ci].size = r.pref;
    }
    if (avail >= sum_pref) {
        var extra: i64 = avail - sum_pref;
        while (extra > 0) {
            var total_w: i64 = 0;
            it = l.children(i);
            while (it.next()) |ci| {
                if (nodes[ci].size < range(&nodes[ci], d).max) total_w += weight(&nodes[ci]);
            }
            if (total_w == 0) break;
            var given: i64 = 0;
            it = l.children(i);
            while (it.next()) |ci| {
                const c = &nodes[ci];
                const room: i64 = range(c, d).max - c.size;
                if (room <= 0 or weight(c) == 0) continue;
                // Rounding can leave a few pixels too few to share;
                // they go one each to the first items that take any.
                var share = @divTrunc(extra * weight(c), total_w);
                if (share == 0 and given < extra) share = 1;
                share = @min(share, room, extra - given);
                c.size += @intCast(share);
                given += share;
            }
            extra -= given;
        }
    } else if (avail > sum_min) {
        var deficit: i64 = sum_pref - avail;
        const shrinkable = sum_pref - sum_min;
        it = l.children(i);
        while (it.next()) |ci| {
            const r = range(&nodes[ci], d).*;
            const cut = @divTrunc((sum_pref - avail) * (r.pref - r.min), shrinkable);
            nodes[ci].size -= @intCast(cut);
            deficit -= cut;
        }
        it = l.children(i);
        while (it.next()) |ci| {
            if (deficit == 0) break;
            if (nodes[ci].size > range(&nodes[ci], d).min) {
                nodes[ci].size -= 1;
                deficit -= 1;
            }
        }
    } else {
        it = l.children(i);
        while (it.next()) |ci| nodes[ci].size = range(&nodes[ci], d).min;
    }
}

/// Lays a row or column's children out along `d` in `at`..`at + len`.
fn arrangeBox(l: *Layout, i: u32, at: i32, len: i32, comptime d: Dim) void {
    const n = &l.nodes.items[i];
    const along = (n.kind.box.axis == .horizontal) == (d == .width);
    const sp = l.spacing(n);
    if (along) l.distribute(i, len, sp, d);
    var pos = at;
    var it = l.children(i);
    while (it.next()) |ci| {
        const c = &l.nodes.items[ci];
        if (along) {
            l.arrange(ci, pos, c.size, d);
            pos += c.size + sp;
        } else {
            const p = place(range(c, d).*, c.o.@"align", at, len);
            l.arrange(ci, p.at, p.size, d);
        }
    }
}

fn arrange(l: *Layout, i: u32, at: i32, len: i32, comptime d: Dim) void {
    if (d == .width) l.arrangeWidth(i, at, len) else l.arrangeHeight(i, at, len);
}

fn arrangeWidth(l: *Layout, i: u32, x: i32, w: i32) void {
    const n = &l.nodes.items[i];
    n.rect.x = x;
    n.rect.w = w;
    const in = l.insets(n);
    const ix = x + in.left;
    const iw = w - in.left - in.right;
    switch (n.kind) {
        .leaf, .wrap, .form_row => {},
        .box => l.arrangeBox(i, ix, iw, .width),
        .form => |f| {
            const half = l.gap(.half);
            const trailing_w = if (f.trailing_w > 0) half + f.trailing_w else 0;
            const field_w = iw - f.label_w - half - trailing_w;
            var rows = l.children(i);
            while (rows.next()) |ri| {
                l.nodes.items[ri].rect.x = ix;
                l.nodes.items[ri].rect.w = iw;
                var cells = l.children(ri);
                var k: u32 = 0;
                while (cells.next()) |ci| : (k += 1) {
                    const c = &l.nodes.items[ci];
                    switch (k) {
                        0 => l.arrangeWidth(ci, ix, f.label_w),
                        1 => {
                            const p = place(c.w, c.o.@"align", ix + f.label_w + half, field_w);
                            l.arrangeWidth(ci, p.at, p.size);
                        },
                        else => l.arrangeWidth(ci, ix + iw - f.trailing_w, f.trailing_w),
                    }
                }
            }
        },
        .either => |*e| {
            e.chosen = if (l.nodes.items[n.first].w.min <= w) 0 else 1;
            l.arrangeWidth(l.side(i, e.chosen), x, w);
        },
    }
}

fn arrangeHeight(l: *Layout, i: u32, y: i32, h: i32) void {
    const n = &l.nodes.items[i];
    n.rect.y = y;
    n.rect.h = h;
    const in = l.insets(n);
    const iy = y + in.top;
    const ih = h - in.top - in.bottom;
    switch (n.kind) {
        .leaf, .wrap => {},
        .box => l.arrangeBox(i, iy, ih, .height),
        .form_row => {
            var cells = l.children(i);
            while (cells.next()) |ci| {
                const c = &l.nodes.items[ci];
                const p = place(c.h, c.o.@"align", y, h);
                l.arrangeHeight(ci, p.at, p.size);
            }
        },
        .form => {
            const sp = l.spacing(n);
            var pos = iy;
            var rows = l.children(i);
            while (rows.next()) |ri| {
                const rh = l.nodes.items[ri].h.pref;
                l.arrangeHeight(ri, pos, rh);
                pos += rh + sp;
            }
        },
        .either => |e| l.arrangeHeight(l.side(i, e.chosen), y, h),
    }
}

// ---- tests ----

const testing = std.testing;

/// Metrics without fonts, for items of given sizes: 8 pixels between
/// items, 12 inside groups and 22 below a group's top.
const test_theme: Theme = .{
    .fonts = undefined,
    .title = undefined,
    .small = undefined,
    .metrics = .{ .line_height = 16, .small_height = 14, .row_height = 20, .field_height = 22, .button_height = 24, .frame_top = 22, .item_spacing = 8, .group_inset = 12 },
};

test "a row shares the room left by stretch, past items at their maximum" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .x = 5, .y = 0, .w = 300, .h = 40 }, .{});
    const r = try l.row(l.root, .{ .spacing = .{ .px = 10 } });
    const a = try l.leaf(r, .fixed(50), .fixed(20), .{});
    const b = try l.leaf(r, .{ .min = 10, .pref = 10, .max = 40 }, .fixed(20), .{ .stretch = 1 });
    const c = try l.leaf(r, .{ .min = 10, .pref = 10 }, .fixed(20), .{ .stretch = 2 });
    l.solve();
    // 280 to share after the gaps: 50 and 10 and 10 preferred, then
    // b's third of the 210 left stops at its maximum and c takes the rest.
    try testing.expectEqual(Rect{ .x = 5, .y = 0, .w = 50, .h = 20 }, l.rect(a));
    try testing.expectEqual(Rect{ .x = 65, .y = 0, .w = 40, .h = 20 }, l.rect(b));
    try testing.expectEqual(Rect{ .x = 115, .y = 0, .w = 190, .h = 20 }, l.rect(c));
}

test "a row too narrow shrinks its items towards their minimums by how much they can give" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 100, .h = 40 }, .{});
    const r = try l.row(l.root, .{ .spacing = .none });
    const a = try l.leaf(r, .{ .min = 20, .pref = 80 }, .fixed(20), .{});
    const b = try l.leaf(r, .{ .min = 40, .pref = 60 }, .fixed(20), .{});
    l.solve();
    // 40 too wide: a can give 60 and b 20, so a gives 30 and b 10.
    try testing.expectEqual(@as(i32, 50), l.rect(a).w);
    try testing.expectEqual(Rect{ .x = 50, .y = 0, .w = 50, .h = 20 }, l.rect(b));
}

test "a group's items start below its title, aligned across the column" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .x = 10, .y = 10, .w = 200, .h = 300 }, .{});
    const g = try l.group(l.root, .{});
    const wide = try l.leaf(g, .{ .min = 30, .pref = 60 }, .fixed(20), .{});
    const right = try l.leaf(g, .fixed(30), .fixed(24), .{ .@"align" = .end });
    l.solve();
    // The column fills; the group is as tall as its items, 12 in from
    // its sides and 22 below its top.
    try testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 200, .h = 22 + 20 + 8 + 24 + 12 }, l.rect(g));
    try testing.expectEqual(Rect{ .x = 22, .y = 32, .w = 176, .h = 20 }, l.rect(wide));
    try testing.expectEqual(Rect{ .x = 168, .y = 60, .w = 30, .h = 24 }, l.rect(right));
}

test "either lays out its second side when the first's minimum does not fit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]i32{ 300, 150 }) |width| {
        _ = arena.reset(.retain_capacity);
        var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = width, .h = 200 }, .{});
        const e = try l.either(l.root, .{});
        const beside = try l.row(e, .{});
        const a1 = try l.leaf(beside, .fixed(100), .fixed(20), .{});
        _ = try l.leaf(beside, .{ .min = 100, .pref = 150 }, .fixed(20), .{ .expand = true });
        const below = try l.column(e, .{});
        const b1 = try l.leaf(below, .fixed(100), .fixed(20), .{});
        const b2 = try l.leaf(below, .{ .min = 100, .pref = 150 }, .fixed(20), .{ .expand = true });
        const after = try l.leaf(l.root, .fixed(10), .fixed(10), .{});
        l.solve();
        if (width == 300) {
            try testing.expectEqual(0, l.chosen(e));
            try testing.expectEqual(Rect{ .w = 100, .h = 20 }, l.rect(a1));
            try testing.expectEqual(Rect{}, l.rect(b1));
            try testing.expectEqual(@as(i32, 28), l.rect(after).y);
        } else {
            try testing.expectEqual(1, l.chosen(e));
            try testing.expectEqual(Rect{}, l.rect(a1));
            try testing.expectEqual(Rect{ .x = 0, .y = 28, .w = 150, .h = 20 }, l.rect(b2));
            try testing.expectEqual(@as(i32, 56), l.rect(after).y);
        }
    }
}

test "a form's labels share a column, and a wrapping label grows taller as it narrows" {
    var lib = font.Library.init(testing.allocator, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var theme = Theme.init(&lib, .{}) catch return error.SkipZigTest;
    defer theme.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "Changes apply at once to every keyboard that is connected.";
    var heights: [2]i32 = undefined;
    for ([_]i32{ 600, 120 }, &heights) |width, *height| {
        _ = arena.reset(.retain_capacity);
        var l: Layout = try .init(arena.allocator(), &theme, .{ .x = 10, .w = width, .h = 400 }, .{});
        const f = try l.form(l.root, .{});
        const delay = try l.formRow(f, "Delay");
        const s1 = try l.slider(delay.row, .{ .expand = true });
        const value = try l.label(delay.row, "2000 ms", .small, .{});
        const rate = try l.formRow(f, "Repeat rate");
        const s2 = try l.slider(rate.row, .{ .expand = true });
        const note = try l.wrapLabel(l.root, text, .normal, .{});
        l.solve();
        height.* = l.rect(note).h;
        if (width != 600) continue;
        const m = theme.metrics;
        const label_w = wings.textWidth(theme.fonts.normal, "Repeat rate") + 8;
        const value_w = wings.textWidth(theme.small, "2000 ms") + 8;
        const half = @divTrunc(m.item_spacing, 2);
        // Both sliders start after the wider label and end before the
        // value column, which the row without a value leaves empty.
        const slider_x = 10 + label_w + half;
        const slider_w = 600 - label_w - half - half - value_w;
        const row_h = @max(m.line_height, slider_height);
        try testing.expectEqual(Rect{ .x = slider_x, .y = 0, .w = slider_w, .h = slider_height }, l.rect(s1));
        try testing.expectEqual(Rect{ .x = slider_x, .y = row_h + m.item_spacing, .w = slider_w, .h = slider_height }, l.rect(s2));
        try testing.expectEqual(Rect{ .x = 10 + 600 - value_w, .y = 0, .w = value_w, .h = row_h }, l.rect(value));
        try testing.expectEqual(label_w, l.rect(rate.label).w);
    }
    const line: i32 = @intCast(theme.fonts.normal.height);
    try testing.expect(heights[0] < 2 * line);
    try testing.expect(heights[1] >= 3 * line);
}
