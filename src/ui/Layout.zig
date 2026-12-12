//! Lays a page out in rows, columns, grids, forms, groups and stacks, so
//! its controls follow the font and the window's size without arithmetic
//! in the page.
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
//!
//! A grid sizes its columns and rows as a row sizes its items: each
//! column is as wide as its widest cell, cells spanning several columns
//! widen them evenly when they need more, and a column takes room left
//! over when one of its cells stretches or expands. `homogeneous` makes
//! a row's items, or a grid's columns, all the same size, as GTK's boxes
//! and column-homogeneous grids do; a grid's rows keep their own
//! heights, so a row of buttons under a list stays a button high.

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
/// Where `solve` notes the tree's sizes, the largest of every layout
/// reporting there: how a window learns how large its contents want to
/// be (see `Context.beginMeasure`).
report: ?*Measured = null,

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
    /// Rows, columns and grids only: gives every item, or every column
    /// of a grid, the same size, that of the largest.
    homogeneous: bool = false,
    /// In a grid only: how many columns and rows the item covers.
    span: Span = .{},
    /// In a grid only: the cell the item starts in. Else the first free
    /// cell after the last item placed, left to right and down.
    at: ?Cell = null,
};

pub const Span = struct { columns: u16 = 1, rows: u16 = 1 };
pub const Cell = struct { column: u16, row: u16 };

/// The minimum and preferred sizes of what was measured: the height at
/// the width the layout was given, so wrapped text counts.
pub const Measured = struct {
    width: Range = .{ .max = 0 },
    height: Range = .{ .max = 0 },

    fn note(m: *Measured, w: Range, h: Range) void {
        m.width = .{ .min = @max(m.width.min, w.min), .pref = @max(m.width.pref, w.pref), .max = 0 };
        m.height = .{ .min = @max(m.height.min, h.min), .pref = @max(m.height.pref, h.pref), .max = 0 };
    }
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
    /// Where a grid placed the node: its first column and row, and how
    /// many of each it covers.
    cell: struct { column: u32 = 0, row: u32 = 0, columns: u32 = 1, rows: u32 = 1 } = .{},
};

const Kind = union(enum) {
    box: struct { axis: Axis, group: bool = false },
    form: struct { label_w: i32 = 0, trailing_w: i32 = 0 },
    form_row,
    either: struct { chosen: u1 = 0 },
    grid: Grid,
    stack,
    leaf,
    wrap: Wrap,
};

/// Text wrapped to the width it is given: a wrapping label, or a check
/// box's label `indent` in, after its mark. Its height is the text's and
/// `pad`, and at least `min_h`.
const Wrap = struct { font: *font.WMFont, text: []const u8, indent: i32 = 0, pad: i32 = 0, min_h: i32 = 0 };

/// A grid's columns and rows are nodes outside the tree, which `distribute`
/// sizes as it does a row's items. The columns are `columns` nodes from
/// `first_column`; the rows are added as items reach them.
const Grid = struct {
    columns: u32,
    first_column: u32,
    rows: std.ArrayList(u32) = .empty,
    /// Which cells are covered, a row at a time.
    taken: std.ArrayList(bool) = .empty,
    /// The cell the next item without `at` starts looking from.
    cursor: u32 = 0,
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

/// Items in `columns` columns, as many rows as they fill. Items take the
/// next free cell unless they say where with `at`, and cover more than
/// one cell with `span`.
pub fn grid(l: *Layout, parent: Handle, columns: u16, o: Options) Allocator.Error!Handle {
    std.debug.assert(columns > 0);
    const g = try l.add(parent, .{ .grid = .{ .columns = columns, .first_column = undefined } }, o);
    const first = try l.addTrack();
    for (1..columns) |_| {
        const t = try l.addTrack();
        l.nodes.items[t - 1].next = t;
    }
    l.node(g).kind.grid.first_column = first;
    return g;
}

/// Items on top of one another in the same rectangle, such as a note
/// over an empty list. Each is aligned both ways by its `align`.
pub fn stack(l: *Layout, parent: Handle, o: Options) Allocator.Error!Handle {
    return l.add(parent, .stack, o);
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
    return l.wrapped(parent, .{ .font = fnt, .text = text, .min_h = @as(i32, @intCast(fnt.height)) + 1 }, o);
}

/// A check box or radio button whose label wraps: one row high while
/// its label fits on a line, taller as its width shrinks, and no
/// narrower than its longest word, as Qt's and GTK's wrapping check
/// buttons are.
pub fn wrapCheckBox(l: *Layout, parent: Handle, text: []const u8, o: Options) Allocator.Error!Handle {
    const fnt = l.theme.fonts.normal;
    const row_h = l.theme.metrics.row_height;
    return l.wrapped(parent, .{ .font = fnt, .text = text, .indent = check_indent, .pad = row_h - @as(i32, @intCast(fnt.height)), .min_h = row_h }, o);
}

/// Where a check box's label starts: the 16-pixel slot its mark is
/// drawn in and 5 after it.
const check_indent = 16 + 5;

fn wrapped(l: *Layout, parent: Handle, w: Wrap, o: Options) Allocator.Error!Handle {
    var longest: i32 = 0;
    var words = std.mem.tokenizeScalar(u8, w.text, ' ');
    while (words.next()) |word| longest = @max(longest, wings.textWidth(w.font, word));
    const i = try l.add(parent, .{ .wrap = w }, o);
    l.node(i).w = .{ .min = w.indent + longest + 8, .pref = w.indent + wings.textWidth(w.font, w.text) + 8 };
    return i;
}

/// A command button: its label and 12 pixels each side.
pub fn button(l: *Layout, parent: Handle, text: []const u8, o: Options) Allocator.Error!Handle {
    const w = wings.textWidth(l.theme.fonts.normal, text) + 24;
    return l.control(parent, .fixed(w), .fixed(l.theme.metrics.button_height), o);
}

/// A check box or radio button with its label.
pub fn checkBox(l: *Layout, parent: Handle, text: []const u8, o: Options) Allocator.Error!Handle {
    const w = check_indent + 8 + wings.textWidth(l.theme.fonts.normal, text);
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
    if (l.report) |m| m.note(l.nodes.items[r].w, l.nodes.items[r].h);
    l.arrangeHeight(r, l.area.y, l.area.h);
}

/// The tree's preferred width, its insets included: the width it takes
/// when nothing is squeezed (GTK's natural width, Qt's sizeHint). Needs
/// no `solve`.
pub fn preferredWidth(l: *Layout) i32 {
    const r: u32 = @intFromEnum(l.root);
    l.measureWidth(r);
    return l.nodes.items[r].w.pref;
}

/// The tree's preferred height at the area's width, its insets included,
/// so wrapping labels and `either`s count as they would be laid out
/// there: for sizing a window to its contents. The area's height is not
/// used, and `solve` is not needed before or after.
pub fn preferredHeight(l: *Layout) i32 {
    const r: u32 = @intFromEnum(l.root);
    l.measureWidth(r);
    l.arrangeWidth(r, l.area.x, l.area.w);
    l.measureHeight(r);
    return l.nodes.items[r].h.pref;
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
        if (pn.kind == .grid) try l.placeCell(@intFromEnum(p), i, o);
    }
    return @enumFromInt(i);
}

/// A grid's column or row, outside the tree.
fn addTrack(l: *Layout) Allocator.Error!u32 {
    return @intFromEnum(try l.add(null, .leaf, .{}));
}

/// Puts item `ci` of grid `gi` in its cells.
fn placeCell(l: *Layout, gi: u32, ci: u32, o: Options) Allocator.Error!void {
    const columns = l.nodes.items[gi].kind.grid.columns;
    const span_c = @min(@max(o.span.columns, 1), columns);
    const span_r: u32 = @max(o.span.rows, 1);
    var left: u32 = undefined;
    var top: u32 = undefined;
    if (o.at) |at| {
        left = @min(at.column, columns - span_c);
        top = at.row;
    } else {
        var at = l.nodes.items[gi].kind.grid.cursor;
        while (true) : (at += 1) {
            left = at % columns;
            top = at / columns;
            if (left + span_c <= columns and l.cellsFree(gi, left, top, span_c, span_r)) break;
        }
        l.nodes.items[gi].kind.grid.cursor = at + span_c;
    }
    // Adding rows adds nodes, so the grid is looked up again after.
    while (l.nodes.items[gi].kind.grid.rows.items.len < top + span_r) {
        const t = try l.addTrack();
        const g = &l.nodes.items[gi].kind.grid;
        if (g.rows.getLastOrNull()) |prev| l.nodes.items[prev].next = t;
        try g.rows.append(l.gpa, t);
        try g.taken.appendNTimes(l.gpa, false, columns);
    }
    const g = &l.nodes.items[gi].kind.grid;
    for (top..top + span_r) |r| for (left..left + span_c) |c| {
        g.taken.items[r * columns + c] = true;
    };
    l.nodes.items[ci].cell = .{ .column = left, .row = top, .columns = span_c, .rows = span_r };
}

fn cellsFree(l: *Layout, gi: u32, left: u32, top: u32, cols: u32, rows: u32) bool {
    const g = &l.nodes.items[gi].kind.grid;
    for (top..top + rows) |r| for (left..left + cols) |c| {
        const k = r * g.columns + c;
        if (k < g.taken.items.len and g.taken.items[k]) return false;
    };
    return true;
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
    return l.chain(l.nodes.items[i].first);
}

/// Node `first` and the nodes after it.
fn chain(l: *Layout, first: u32) Children {
    return .{ .nodes = l.nodes.items, .at = first };
}

fn count(l: *Layout, i: u32) u32 {
    return l.chainLength(l.nodes.items[i].first);
}

fn chainLength(l: *Layout, first: u32) u32 {
    var it = l.chain(first);
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// `r` with the node's own minimum and maximum applied. A minimum given
/// without a maximum widens a fixed-size control, such as a button, to it.
fn constrain(r: Range, min: ?i32, max: ?i32) Range {
    var out = r;
    if (min) |v| out.min = v;
    if (max) |v| out.max = v else out.max = @max(out.max, out.min);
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
    if (!along) return l.largest(i, d);
    const n_items: i32 = @intCast(l.count(i));
    if (n_items == 0) return .{};
    if (n.o.homogeneous) {
        const big = l.largest(i, d);
        return .{ .min = sum(big.min * n_items, sp * (n_items - 1)), .pref = sum(big.pref * n_items, sp * (n_items - 1)) };
    }
    var r: Range = .{ .min = sp * (n_items - 1), .pref = sp * (n_items - 1) };
    var it = l.children(i);
    while (it.next()) |ci| {
        const cr = range(&l.nodes.items[ci], d).*;
        r.min = sum(r.min, cr.min);
        r.pref = sum(r.pref, cr.pref);
    }
    // A container grows as far as it is let (its default maximum); its
    // items keep to their own maximums inside it.
    return r;
}

/// The largest minimum and preferred size of node `i`'s children along
/// `d`: a row's height, or a stack's size.
fn largest(l: *Layout, i: u32, comptime d: Dim) Range {
    var r: Range = .{};
    var it = l.children(i);
    while (it.next()) |ci| {
        const cr = range(&l.nodes.items[ci], d).*;
        r.min = @max(r.min, cr.min);
        r.pref = @max(r.pref, cr.pref);
    }
    return r;
}

/// A grid's `k`th column (`d` width) or row (`d` height).
fn track(l: *Layout, g: *const Grid, k: u32, comptime d: Dim) *Node {
    return &l.nodes.items[if (d == .width) g.first_column + k else g.rows.items[k]];
}

fn trackCount(g: *const Grid, comptime d: Dim) u32 {
    return if (d == .width) g.columns else @intCast(g.rows.items.len);
}

fn firstTrack(g: *const Grid, comptime d: Dim) u32 {
    return if (d == .width) g.first_column else if (g.rows.items.len > 0) g.rows.items[0] else none;
}

fn start(n: *const Node, comptime d: Dim) u32 {
    return if (d == .width) n.cell.column else n.cell.row;
}

fn spanOf(n: *const Node, comptime d: Dim) u32 {
    return if (d == .width) n.cell.columns else n.cell.rows;
}

/// Sizes grid `i`'s columns or rows from its items along `d`, and
/// returns the grid's sizes.
fn measureGrid(l: *Layout, i: u32, comptime d: Dim) Range {
    const n = &l.nodes.items[i];
    const g = &n.kind.grid;
    const sp = l.spacing(n);
    const tracks = trackCount(g, d);
    if (tracks == 0) return .{};
    for (0..tracks) |k| {
        const t = l.track(g, @intCast(k), d);
        range(t, d).* = .{};
        t.o.stretch = 0;
    }
    // Items in one column or row first, then the ones spanning several
    // widen theirs evenly when they need more.
    for ([_]bool{ false, true }) |spanning| {
        var it = l.children(i);
        while (it.next()) |ci| {
            const c = &l.nodes.items[ci];
            const span = spanOf(c, d);
            if ((span > 1) != spanning) continue;
            const cr = range(c, d).*;
            const s0 = start(c, d);
            const gaps = sp * @as(i32, @intCast(span - 1));
            var have: Range = .{ .min = gaps, .pref = gaps };
            var stretches = false;
            for (s0..s0 + span) |k| {
                const t = l.track(g, @intCast(k), d);
                have.min += range(t, d).min;
                have.pref += range(t, d).pref;
                stretches = stretches or t.o.stretch > 0;
            }
            const each: i32 = @intCast(span);
            const more_min = @max(0, cr.min - have.min);
            const more_pref = @max(0, cr.pref - have.pref);
            for (s0..s0 + span, 0..) |k, j| {
                const t = l.track(g, @intCast(k), d);
                const tr = range(t, d);
                const extra: i32 = if (j == 0) 1 else 0;
                tr.min += @divTrunc(more_min, each) + extra * @rem(more_min, each);
                tr.pref = @max(tr.min, tr.pref + @divTrunc(more_pref, each) + extra * @rem(more_pref, each));
                if (span == 1 or !stretches) t.o.stretch = @intCast(@max(t.o.stretch, @min(weight(c), std.math.maxInt(u16))));
            }
        }
    }
    var r: Range = .{ .min = sp * @as(i32, @intCast(tracks - 1)), .pref = sp * @as(i32, @intCast(tracks - 1)) };
    var big: Range = .{};
    for (0..tracks) |k| {
        const tr = range(l.track(g, @intCast(k), d), d).*;
        big = .{ .min = @max(big.min, tr.min), .pref = @max(big.pref, tr.pref) };
        r.min = sum(r.min, tr.min);
        r.pref = sum(r.pref, tr.pref);
    }
    if (!n.o.homogeneous or d == .height) return r;
    const tn: i32 = @intCast(tracks);
    for (0..tracks) |k| range(l.track(g, @intCast(k), d), d).* = .{ .min = big.min, .pref = big.pref };
    return .{ .min = sum(big.min * tn, sp * (tn - 1)), .pref = sum(big.pref * tn, sp * (tn - 1)) };
}

/// Lays grid `i`'s columns or rows out along `d` in `at`..`at + len`,
/// then its items in the cells they cover.
fn arrangeGrid(l: *Layout, i: u32, at: i32, len: i32, comptime d: Dim) void {
    const n = &l.nodes.items[i];
    const g = &n.kind.grid;
    const sp = l.spacing(n);
    const tracks = trackCount(g, d);
    if (tracks == 0) return;
    if (n.o.homogeneous and d == .width) l.equal(firstTrack(g, d), len, sp) else l.distribute(firstTrack(g, d), len, sp, d);
    var pos = at;
    for (0..tracks) |k| {
        const t = l.track(g, @intCast(k), d);
        if (d == .width) t.rect.x = pos else t.rect.y = pos;
        pos += t.size + sp;
    }
    var it = l.children(i);
    while (it.next()) |ci| {
        const c = &l.nodes.items[ci];
        const first = l.track(g, start(c, d), d);
        const last = l.track(g, start(c, d) + spanOf(c, d) - 1, d);
        const from = if (d == .width) first.rect.x else first.rect.y;
        const to = (if (d == .width) last.rect.x else last.rect.y) + last.size;
        const p = place(range(c, d).*, c.o.@"align", from, to - from);
        l.arrange(ci, p.at, p.size, d);
    }
}

/// Lays a stack's children out along `d`, each aligned in all of it.
fn arrangeStack(l: *Layout, i: u32, at: i32, len: i32, comptime d: Dim) void {
    var it = l.children(i);
    while (it.next()) |ci| {
        const c = &l.nodes.items[ci];
        const p = place(range(c, d).*, c.o.@"align", at, len);
        l.arrange(ci, p.at, p.size, d);
    }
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
        .grid => r = padded(l.measureGrid(i, .width), in.left, in.right),
        .stack => r = padded(l.largest(i, .width), in.left, in.right),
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
            const h = @max(wings.textHeight(t.font, t.text, n.rect.w - t.indent - 8, true) + t.pad, t.min_h);
            r = .{ .min = h, .pref = h };
        },
        .box => r = padded(l.measureBox(i, .height), in.top, in.bottom),
        .grid => r = padded(l.measureGrid(i, .height), in.top, in.bottom),
        .stack => r = padded(l.largest(i, .height), in.top, in.bottom),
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

/// Shares `total` between node `first` and the nodes after it along `d`,
/// gaps of `sp` between them, into each node's `size`: preferred sizes,
/// then the room left by weight up to each maximum, or shrunk towards
/// the minimums when there is too little.
fn distribute(l: *Layout, first: u32, total: i32, sp: i32, comptime d: Dim) void {
    const nodes = l.nodes.items;
    const n = l.chainLength(first);
    if (n == 0) return;
    const avail = total - sp * @as(i32, @intCast(n - 1));
    var sum_min: i64 = 0;
    var sum_pref: i64 = 0;
    var it = l.chain(first);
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
            it = l.chain(first);
            while (it.next()) |ci| {
                if (nodes[ci].size < range(&nodes[ci], d).max) total_w += weight(&nodes[ci]);
            }
            if (total_w == 0) break;
            var given: i64 = 0;
            it = l.chain(first);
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
        it = l.chain(first);
        while (it.next()) |ci| {
            const r = range(&nodes[ci], d).*;
            const cut = @divTrunc((sum_pref - avail) * (r.pref - r.min), shrinkable);
            nodes[ci].size -= @intCast(cut);
            deficit -= cut;
        }
        it = l.chain(first);
        while (it.next()) |ci| {
            if (deficit == 0) break;
            if (nodes[ci].size > range(&nodes[ci], d).min) {
                nodes[ci].size -= 1;
                deficit -= 1;
            }
        }
    } else {
        it = l.chain(first);
        while (it.next()) |ci| nodes[ci].size = range(&nodes[ci], d).min;
    }
}

/// Shares `total` equally between node `first` and the nodes after it,
/// gaps of `sp` between them, the pixels left over one each to the first.
fn equal(l: *Layout, first: u32, total: i32, sp: i32) void {
    const n: i32 = @intCast(l.chainLength(first));
    if (n == 0) return;
    const avail = @max(0, total - sp * (n - 1));
    var left = @rem(avail, n);
    var it = l.chain(first);
    while (it.next()) |ci| {
        l.nodes.items[ci].size = @divTrunc(avail, n) + @intFromBool(left > 0);
        left -= 1;
    }
}

/// Lays a row or column's children out along `d` in `at`..`at + len`.
fn arrangeBox(l: *Layout, i: u32, at: i32, len: i32, comptime d: Dim) void {
    const n = &l.nodes.items[i];
    const along = (n.kind.box.axis == .horizontal) == (d == .width);
    const sp = l.spacing(n);
    const same = along and n.o.homogeneous;
    if (same) l.equal(n.first, len, sp) else if (along) l.distribute(n.first, len, sp, d);
    var pos = at;
    var it = l.children(i);
    while (it.next()) |ci| {
        const c = &l.nodes.items[ci];
        if (same) {
            // An equal share each, the item placed in it as it is
            // across the row.
            const p = place(range(c, d).*, c.o.@"align", pos, c.size);
            l.arrange(ci, p.at, p.size, d);
            pos += c.size + sp;
        } else if (along) {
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
        .grid => l.arrangeGrid(i, ix, iw, .width),
        .stack => l.arrangeStack(i, ix, iw, .width),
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
        .grid => l.arrangeGrid(i, iy, ih, .height),
        .stack => l.arrangeStack(i, iy, ih, .height),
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

test "homogeneous gives every item of a row the same size, that of the largest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 300, .h = 100 }, .{ .spacing = .none });
    // Filling the width: 280 after the gaps, the pixel left to the first.
    const wide = try l.row(l.root, .{ .homogeneous = true, .spacing = .{ .px = 10 } });
    var w: [3]Handle = undefined;
    for ([_]i32{ 30, 60, 10 }, &w) |pref, *h| h.* = try l.leaf(wide, .{ .min = pref, .pref = pref }, .fixed(20), .{});
    // At its own width: three of the widest, 60, and the gaps.
    const own = try l.row(l.root, .{ .homogeneous = true, .spacing = .{ .px = 10 }, .@"align" = .start });
    var o: [3]Handle = undefined;
    for ([_]i32{ 30, 60, 10 }, &o) |pref, *h| h.* = try l.leaf(own, .{ .min = pref, .pref = pref }, .fixed(20), .{});
    // A button keeps its width in its share.
    const fixed = try l.row(l.root, .{ .homogeneous = true, .spacing = .none });
    _ = try l.leaf(fixed, .fixed(100), .fixed(20), .{});
    const small = try l.leaf(fixed, .fixed(40), .fixed(20), .{ .@"align" = .center });
    l.solve();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 94, .h = 20 }, l.rect(w[0]));
    try testing.expectEqual(Rect{ .x = 104, .y = 0, .w = 93, .h = 20 }, l.rect(w[1]));
    try testing.expectEqual(Rect{ .x = 207, .y = 0, .w = 93, .h = 20 }, l.rect(w[2]));
    try testing.expectEqual(@as(i32, 200), l.rect(own).w);
    try testing.expectEqual(Rect{ .x = 140, .y = 20, .w = 60, .h = 20 }, l.rect(o[2]));
    try testing.expectEqual(Rect{ .x = 205, .y = 40, .w = 40, .h = 20 }, l.rect(small));
}

test "a minimum widens a fixed-size item, and a maximum given with it still caps it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 300, .h = 100 }, .{});
    const wide = try l.leaf(l.root, .fixed(40), .fixed(20), .{ .min_width = 100, .@"align" = .start });
    const capped = try l.leaf(l.root, .fixed(40), .fixed(20), .{ .min_width = 100, .max_width = 60, .@"align" = .start });
    const tall = try l.leaf(l.root, .fixed(40), .fixed(20), .{ .min_height = 30 });
    l.solve();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 20 }, l.rect(wide));
    try testing.expectEqual(@as(i32, 60), l.rect(capped).w);
    try testing.expectEqual(@as(i32, 30), l.rect(tall).h);
}

test "a grid sizes columns by their cells, widening spanned ones and stretching expanding ones" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 300, .h = 200 }, .{});
    const g = try l.grid(l.root, 3, .{ .spacing = .{ .px = 10 } });
    const a = try l.leaf(g, .fixed(40), .fixed(20), .{});
    const b = try l.leaf(g, .fixed(60), .fixed(20), .{});
    const c = try l.leaf(g, .fixed(30), .fixed(30), .{});
    const d = try l.leaf(g, .{ .min = 150, .pref = 150 }, .fixed(20), .{ .span = .{ .columns = 2 } });
    const e = try l.leaf(g, .{ .min = 10, .pref = 10 }, .fixed(20), .{ .expand = true });
    l.solve();
    // Columns of 40, 60 and 30; the item over the first two needs 150,
    // 40 more than their 110, so each widens by 20. The last column
    // takes the 110 left over, as its item expands. Rows of 30 and 20.
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 40, .h = 20 }, l.rect(a));
    try testing.expectEqual(Rect{ .x = 70, .y = 0, .w = 60, .h = 20 }, l.rect(b));
    try testing.expectEqual(Rect{ .x = 160, .y = 0, .w = 30, .h = 30 }, l.rect(c));
    try testing.expectEqual(Rect{ .x = 0, .y = 40, .w = 150, .h = 20 }, l.rect(d));
    try testing.expectEqual(Rect{ .x = 160, .y = 40, .w = 140, .h = 20 }, l.rect(e));
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 300, .h = 60 }, l.rect(g));
}

test "a grid's items flow around one spanning two rows, and homogeneous makes only its columns equal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 200, .h = 200 }, .{ .spacing = .none });
    const g = try l.grid(l.root, 2, .{ .spacing = .none, .@"align" = .start });
    const x = try l.leaf(g, .fixed(20), .fixed(20), .{ .span = .{ .rows = 2 } });
    const y = try l.leaf(g, .fixed(20), .fixed(20), .{});
    const z = try l.leaf(g, .fixed(20), .fixed(20), .{});
    const at = try l.leaf(g, .fixed(20), .fixed(20), .{ .at = .{ .column = 0, .row = 3 } });
    const h = try l.grid(l.root, 2, .{ .homogeneous = true, .spacing = .none });
    const narrow = try l.leaf(h, .fixed(20), .fixed(20), .{});
    const wide = try l.leaf(h, .fixed(60), .fixed(20), .{});
    const short = try l.leaf(h, .fixed(20), .fixed(10), .{});
    l.solve();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 20, .h = 20 }, l.rect(x));
    try testing.expectEqual(Rect{ .x = 20, .y = 0, .w = 20, .h = 20 }, l.rect(y));
    // The first column of the second row is the spanning item's.
    try testing.expectEqual(Rect{ .x = 20, .y = 20, .w = 20, .h = 20 }, l.rect(z));
    // Row 2 is empty, so it takes no height.
    try testing.expectEqual(Rect{ .x = 0, .y = 40, .w = 20, .h = 20 }, l.rect(at));
    try testing.expectEqual(Rect{ .x = 0, .y = 60, .w = 20, .h = 20 }, l.rect(narrow));
    try testing.expectEqual(Rect{ .x = 100, .y = 60, .w = 60, .h = 20 }, l.rect(wide));
    // Its rows keep their own heights.
    try testing.expectEqual(Rect{ .x = 0, .y = 80, .w = 20, .h = 10 }, l.rect(short));
    try testing.expectEqual(30, l.rect(h).h);
}

test "a stack lays its items over one another, each aligned in all of it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = 200, .h = 100 }, .{});
    const s = try l.stack(l.root, .{ .expand = true, .inset = .{ .px = 5 } });
    const back = try l.leaf(s, .{ .min = 10, .pref = 10 }, .{ .min = 10, .pref = 10 }, .{});
    const note = try l.leaf(s, .fixed(40), .fixed(20), .{ .@"align" = .center });
    l.solve();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 100 }, l.rect(s));
    try testing.expectEqual(Rect{ .x = 5, .y = 5, .w = 190, .h = 90 }, l.rect(back));
    try testing.expectEqual(Rect{ .x = 80, .y = 40, .w = 40, .h = 20 }, l.rect(note));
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

test "a layout reports its preferred size, its height as laid out at the area's width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]i32{ 300, 150 }) |width| {
        _ = arena.reset(.retain_capacity);
        var l: Layout = try .init(arena.allocator(), &test_theme, .{ .w = width, .h = 0 }, .{ .inset = .{ .px = 5 }, .spacing = .{ .px = 3 } });
        _ = try l.leaf(l.root, .{ .min = 40, .pref = 120 }, .fixed(20), .{});
        const inner = try l.column(l.root, .{ .inset = .{ .px = 4 } });
        _ = try l.leaf(inner, .fixed(30), .fixed(10), .{});
        // Side by side at 300, one above the other at 150.
        const e = try l.either(l.root, .{});
        const beside = try l.row(e, .{});
        _ = try l.leaf(beside, .fixed(100), .fixed(20), .{});
        _ = try l.leaf(beside, .fixed(100), .fixed(20), .{});
        const below = try l.column(e, .{});
        _ = try l.leaf(below, .fixed(100), .fixed(20), .{});
        _ = try l.leaf(below, .fixed(100), .fixed(20), .{});
        // The insets, the first leaf, the inner column and the either,
        // with the gaps between them.
        const either_h: i32 = if (width == 300) 20 else 20 + 8 + 20;
        try testing.expectEqual(5 + 20 + 3 + (4 + 10 + 4) + 3 + either_h + 5, l.preferredHeight());
        // The either's first side is the wider, 208.
        try testing.expectEqual(5 + 208 + 5, l.preferredWidth());
        // Solving after gives the same height.
        l.solve();
        try testing.expectEqual(5 + 20 + 3 + 18 + 3 + either_h + 5, l.nodes.items[@intFromEnum(l.root)].h.pref);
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

test "a wrapping check box is a row high while its label fits, and taller as it wraps" {
    const gpa = testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var theme = Theme.init(&lib, .{}) catch return error.SkipZigTest;
    defer theme.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = "Show the pointer's position when Control is pressed and released";
    const f = theme.fonts.normal;
    const fh: i32 = @intCast(f.height);
    const row_h = theme.metrics.row_height;
    // Wide enough for one line: a row, as a plain check box.
    const wide_w = check_indent + 8 + wings.textWidth(f, text);
    var wide: Layout = try .init(arena.allocator(), &theme, .{ .w = wide_w, .h = 500 }, .{ .@"align" = .start });
    const one = try wide.wrapCheckBox(wide.root, text, .{ .@"align" = .start });
    wide.solve();
    try testing.expectEqual(row_h, wide.rect(one).h);
    // A third as wide: the label, 21 pixels in after the mark and 4 from
    // each side, takes its wrapped lines and the row's padding.
    const narrow_w = @divTrunc(wide_w, 3);
    var narrow: Layout = try .init(arena.allocator(), &theme, .{ .w = narrow_w, .h = 500 }, .{ .@"align" = .start });
    const many = try narrow.wrapCheckBox(narrow.root, text, .{ .@"align" = .start });
    narrow.solve();
    const lines = @divTrunc(wings.textHeight(f, text, narrow_w - 29, true), fh);
    try testing.expect(lines >= 3);
    try testing.expectEqual(lines * fh + row_h - fh, narrow.rect(many).h);
    try testing.expectEqual(narrow_w, narrow.rect(many).w);
}
