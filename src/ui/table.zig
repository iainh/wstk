//! A list with columns, as Task Manager shows processes: a header of
//! column titles over the toolkit's `list`. Clicking a title sorts by it,
//! again the other way; dragging the edge between two titles resizes the
//! column before it. The header lines up with the rows whether or not the
//! list's scroller shows. Columns wider than the table scroll sideways,
//! with a scroller under the rows. When the cells have `icon(row)`, the
//! first column shows each row's picture before its text.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const widgets = @import("widgets.zig");
const look = @import("look.zig");
const Ui = @import("Context.zig");
const Id = widgets.Id;
const Rect = wings.Rect;

/// What a cell shows for a value that is not known, drawn in grey.
pub const none = "\u{2013}";

pub const Column = struct {
    title: []const u8,
    width: i32,
    /// Numbers line up on the right.
    right: bool = false,
    /// It takes what width the others leave, until one is resized.
    fill: bool = false,
};

pub const State = struct {
    list: Ui.ListState = .{},
    /// The column sorted by, and which way.
    sort: usize = 0,
    descending: bool = false,
    /// The column whose edge is dragged, and its width when the drag
    /// began.
    resizing: ?usize = null,
    start_width: i32 = 0,
    /// A column was resized: the widths stay as they are.
    sized: bool = false,
    /// How far the columns are scrolled left, in pixels.
    left: i32 = 0,
    /// Where the sideways scroller's knob was pressed, from its start.
    grab: i32 = 0,
};

pub const Result = struct {
    list: Ui.ListResult = .{},
    /// The sort changed: the caller sorts its rows again.
    sorted: bool = false,
    /// A right press on a row selected it: the caller may show a menu
    /// for it at the pointer.
    context: bool = false,
};

/// How tall the header is.
pub fn headerHeight(u: *const Ui) i32 {
    return u.theme.metrics.row_height + 2;
}

const edge_grab = 3;
/// How far each level of a tree is indented.
const indent_step = 12;
const min_width = 24;

/// A table `name` in `r` of `count` rows. `cells.text(row, column, buf)`
/// gives each cell's text, written in `buf` or not. When `cells` has
/// `depth(row)`, the first column is a tree: each row indented by its
/// depth, with guides from its parent and past it to later siblings,
/// at the depths whose bits `siblings(row)` sets. A row for which
/// `heading(row)` gives a title is a band with that title, over the
/// rows of a group. `tag(row, column)` gives the colour of a tag
/// behind a cell's text.
pub fn table(u: *Ui, comptime name: []const u8, r: Rect, columns: []Column, st: *State, count: usize, cells: anytype) Result {
    var res: Result = .{};
    // The header, rows and sideways scroller make one box, its outer
    // corners rounded once all are drawn.
    const corners: ?look.Corners = if (u.painting()) .save(u.canvas(), r.x, r.y, r.w, r.h) else null;
    defer if (corners) |k| k.round(u.canvas(), u.theme.palette.outline);
    const hh = headerHeight(u);
    var lr: Rect = .{ .x = r.x, .y = r.y + hh - 1, .w = r.w, .h = r.h - hh + 1 };
    const row_h = u.theme.metrics.row_height;
    var total: i32 = 0;
    for (columns) |col| total += col.width;
    // Where the list's rows start, as `list` places them; a sideways
    // scroller under the rows, sharing their outline, when the columns
    // are wider than the rows.
    var visible: usize = @intCast(@max(1, @divTrunc(lr.h - 4, row_h)));
    var sw: i32 = if (count > visible) widgets.scroller_width - 1 else 0;
    const sideways = total > lr.w - 4 - sw;
    if (sideways) {
        lr.h -= widgets.scroller_width - 1;
        visible = @intCast(@max(1, @divTrunc(lr.h - 4, row_h)));
        sw = if (count > visible) widgets.scroller_width - 1 else 0;
    }
    const shown_w = lr.w - 4 - sw;
    // The width to spare goes to the column that fills, and stays its
    // own once a column is resized, so none jumps under the pointer.
    const spare = if (st.sized) 0 else @max(0, shown_w - total);
    for (columns) |*col| if (col.fill) {
        col.width += spare;
        total += spare;
    };
    defer if (!st.sized) for (columns) |*col| if (col.fill) {
        col.width -= spare;
    };
    st.left = std.math.clamp(st.left, 0, @max(0, total - shown_w));
    if (sideways) scrollSideways(u, name, .{ .x = r.x, .y = lr.y + lr.h - 1, .w = r.w, .h = widgets.scroller_width }, st, shown_w, total);
    const left0 = lr.x + 2 + sw;
    const left = left0 - st.left;
    // The part of the header over the rows. With no scroller beside them
    // it starts at the table's edge, over the rows' frame, and the first
    // title reaches it, its text still in line with the rows'.
    const titles_x = if (sw > 0) left0 else r.x;
    const titles: Rect = .{ .x = titles_x, .y = r.y, .w = r.x + r.w - titles_x, .h = hh };
    const lead = left0 - titles_x;

    // The header: a face over the scroller's place, then each title.
    const pal = &u.theme.palette;
    if (u.painting()) {
        const cv = u.canvas();
        cv.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = hh }, pal.gray);
        if (sw > 0) look.face(cv, pal, .{ .x = r.x, .y = r.y, .w = sw + 3, .h = hh }, .normal, .vertical);
    }
    var x = left;
    for (columns, 0..) |*col, i| {
        const cell: Rect = .{ .x = x, .y = r.y, .w = col.width, .h = hh };
        // The title's face, the first reaching the table's edge, and the
        // last too when only the rows' frame is left beside it.
        const rest = r.x + r.w - x - col.width;
        const tail = if (i == columns.len - 1 and rest <= 2) @max(0, rest - 1) else 0;
        const face: Rect = if (i == 0) .{ .x = x - lead, .y = r.y, .w = col.width + lead + tail, .h = hh } else .{ .x = x, .y = r.y, .w = col.width + tail, .h = hh };
        const edge: Rect = .{ .x = x + col.width - edge_grab, .y = r.y, .w = 2 * edge_grab, .h = hh };
        if (u.pressIn(Id.of(name ++ ".edge", i), clip(edge, titles)) != null) {
            st.resizing = i;
            st.start_width = col.width;
            st.sized = true;
        }
        if (st.resizing == i and u.dragging(Id.of(name ++ ".edge", i))) {
            col.width = @max(min_width, st.start_width + u.pointer.x - u.press.x);
            u.changed = true;
        }
        if (u.released(Id.of(name ++ ".edge", i))) st.resizing = null;
        // The resizing pointer over an edge, and all through its drag.
        const edge_id = Id.of(name ++ ".edge", i);
        if (u.active == edge_id or u.hovers(edge_id, clip(edge, titles))) u.cursor = .col_resize;
        const title_id = Id.of(name ++ ".title", i);
        _ = u.pressIn(title_id, clip(.{ .x = face.x, .y = face.y, .w = face.w - edge_grab, .h = face.h }, titles));
        const held = u.active == title_id and face.contains(u.pointer);
        if (u.released(title_id) and face.contains(u.pointer)) {
            if (st.sort == i) st.descending = !st.descending else {
                st.sort = i;
                // Numbers sort largest first, as Task Manager does.
                st.descending = col.right;
            }
            res.sorted = true;
        }
        if (u.painting()) {
            // Clipped to the part over the rows, so a wide or scrolled
            // column ends at its edges.
            const shown = u.canvas().view(titles);
            const at: Rect = .{ .x = cell.x - titles.x, .y = 0, .w = cell.w + 1, .h = hh };
            look.face(shown, pal, .{ .x = face.x - titles.x, .y = 0, .w = face.w + 1, .h = hh }, if (held) .pushed else .normal, .vertical);
            const f = u.theme.fonts.normal;
            const arrow_w: i32 = if (st.sort == i) 12 else 0;
            var buf: [256]u8 = undefined;
            const t = widgets.fit(f, col.title, cell.w - 8 - arrow_w, &buf);
            const tw = wings.textWidth(f, t);
            const tx = if (col.right) at.x + at.w - 5 - arrow_w - tw else at.x + 4;
            const ty = @divTrunc(hh - @as(i32, @intCast(f.height)), 2);
            shown.clipped(at.x, 0, at.x + at.w - 1, hh).text(f, .{ .x = tx, .y = ty }, pal.black, t);
            if (st.sort == i and cell.w > 20) {
                const ar: Rect = .{ .x = at.x + at.w - 15, .y = 0, .w = 10, .h = hh };
                look.arrow(shown, ar, if (st.descending) .down else .up, 7, pal.mark);
            }
        }
        x += col.width;
    }
    if (u.painting() and x + 2 < r.x + r.w) {
        const cv = u.canvas();
        look.face(cv, pal, .{ .x = x, .y = r.y, .w = r.x + r.w - x, .h = hh }, .normal, .vertical);
    }

    const Cells = switch (@typeInfo(@TypeOf(cells))) {
        .pointer => |pi| pi.child,
        else => @TypeOf(cells),
    };
    const tree = @hasDecl(Cells, "depth");
    const icons = @hasDecl(Cells, "icon");
    const headings = @hasDecl(Cells, "heading");
    const tags = @hasDecl(Cells, "tag");
    const Rows = struct {
        u: *Ui,
        left: i32,
        columns: []const Column,
        cells: @TypeOf(cells),
        pub fn drawRow(rows: @This(), cx: *Ui, row: Ui.Row) void {
            const f = cx.theme.fonts.normal;
            const ty = @divTrunc(row.rect.h - @as(i32, @intCast(f.height)), 2);
            const cv = cx.canvas();
            if (headings) if (rows.cells.heading(row.index)) |title| {
                // A band across the row with the group's name in bold.
                const hp = &cx.theme.palette;
                cv.fill(.{ .w = row.rect.w, .h = row.rect.h }, if (row.selected) hp.selection else hp.gray);
                cv.fill(.{ .y = row.rect.h - 1, .w = row.rect.w, .h = 1 }, hp.shade);
                const bf = cx.theme.fonts.bold;
                cv.text(bf, .{ .x = 4 - rows.left, .y = @divTrunc(row.rect.h - @as(i32, @intCast(bf.height)), 2) }, hp.secondary, title);
                return;
            };
            var cx_: i32 = -rows.left;
            for (rows.columns, 0..) |col, ci| {
                var raw: [256]u8 = undefined;
                var fitted: [256]u8 = undefined;
                const s = rows.cells.text(row.index, ci, &raw);
                var indent: i32 = 0;
                if (tree and ci == 0) {
                    const d: i32 = @intCast(rows.cells.depth(row.index));
                    indent = d * indent_step;
                    if (d > 0) {
                        // An elbow from the parent's column to the name,
                        // going on down to the next sibling, and a line
                        // for each parent above with more to come.
                        const gx = cx_ + indent - indent_step + 8;
                        const mid = @divTrunc(row.rect.h, 2);
                        const guide = cx.theme.palette.shade;
                        const more = rows.cells.siblings(row.index);
                        var up: i32 = 1;
                        while (up < d) : (up += 1) {
                            if (up < 64 and more >> @intCast(up) & 1 != 0) cv.fill(.{ .x = cx_ + (up - 1) * indent_step + 8, .y = 0, .w = 1, .h = row.rect.h }, guide);
                        }
                        const on = d < 64 and more >> @intCast(d) & 1 != 0;
                        cv.fill(.{ .x = gx, .y = 0, .w = 1, .h = if (on) row.rect.h else mid + 1 }, guide);
                        cv.fill(.{ .x = gx, .y = mid, .w = indent_step - 6, .h = 1 }, guide);
                    }
                }
                if (icons and ci == 0) if (rows.cells.icon(row.index)) |img| {
                    // A picture a row high, less a margin, before the text.
                    const n = row.rect.h - 4;
                    cx.image(img, .{ .x = cx_ + 4 + indent, .y = 2, .w = n, .h = n });
                    indent += n + 4;
                };
                const t = widgets.fit(f, s, col.width - 8 - indent, &fitted);
                if (tags) if (rows.cells.tag(row.index, ci)) |back| {
                    // A coloured tag behind the text, as wide as it.
                    const tw = wings.textWidth(f, t);
                    const tr: Rect = .{ .x = cx_ + 3 + indent, .y = 2, .w = @min(tw + 10, col.width - 6), .h = row.rect.h - 4 };
                    cv.fill(tr, back);
                    cv.outline(tr, wings.Rgb.mix(back, cx.theme.palette.black, 1, 3));
                    // The text in the middle of it.
                    indent += 4;
                };
                const tx = if (col.right) cx_ + col.width - 5 - wings.textWidth(f, t) else cx_ + 4 + indent;
                cv.clipped(cx_, 0, cx_ + col.width - 1, row.rect.h).text(f, .{ .x = tx, .y = ty }, if (std.mem.eql(u8, t, none)) cx.theme.palette.secondary else cx.theme.palette.black, t);
                cx_ += col.width;
            }
        }
    };
    // A right press selects the row under it, as the list does a left.
    if (u.event == .press and u.event.press.button == c.BTN_RIGHT) {
        const inner = lr.inset(2).cutLeft(sw);
        if (inner.contains(u.pointer)) {
            const row = @min(st.list.top, count) + @as(usize, @intCast(@divTrunc(u.pointer.y - inner.y, row_h)));
            if (row < count) {
                st.list.selected = row;
                res.context = true;
                res.list.clicked = true;
                u.event = .none;
                u.changed = true;
            }
        }
    }
    const context = res.context;
    res.list = u.list(Id.of(name, 0), lr, count, &st.list, Rows{ .u = u, .left = st.left, .columns = columns, .cells = cells }, .{ .square = true });
    if (context) res.list.clicked = true;
    return res;
}

/// `a`'s part inside `b`, empty when they do not meet.
fn clip(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

/// The sideways scroller in `r` over `total` pixels of columns, `shown`
/// of them at once: the arrows step by 20 pixels, the trough pages and
/// the knob drags, as the list's own scroller does by rows.
fn scrollSideways(u: *Ui, comptime name: []const u8, r: Rect, st: *State, shown: i32, total: i32) void {
    const id = Id.of(name ++ ".sideways", 0);
    const max = @max(0, total - shown);
    const step = 20;
    const p = widgets.scrollerParts(r, .horizontal, st.left, shown, total);
    const before = st.left;
    if (u.pressIn(id.child(.less), p.less) != null) st.left = @max(0, st.left - step);
    if (u.pressIn(id.child(.more), p.more) != null) st.left = @min(max, st.left + step);
    if (p.knob) |knob| {
        const span = p.trough.w - knob.w;
        if (u.pressIn(id, knob)) |at| st.grab = at.x - knob.x;
        if (u.pressIn(id.child(.trough), p.trough)) |at| {
            st.left = if (at.x < knob.x) @max(0, st.left - shown) else @min(max, st.left + shown);
        }
        if (u.dragging(id) and span > 0) {
            const pos = std.math.clamp(u.pointer.x - st.grab - p.trough.x, 0, span);
            st.left = @intCast(@divTrunc(@as(i64, pos) * max + @divTrunc(span, 2), span));
        }
    }
    inline for (.{ id, id.child(.less), id.child(.more), id.child(.trough) }) |part| _ = u.released(part);
    if (st.left != before) u.changed = true;
    if (u.painting()) {
        const held: widgets.ScrollerArrow = if (u.active == id.child(.less) and p.less.contains(u.pointer))
            .less
        else if (u.active == id.child(.more) and p.more.contains(u.pointer))
            .more
        else
            .none;
        widgets.paintScroller(u.canvas(), &u.theme.palette, r, .horizontal, st.left, shown, total, held);
    }
}

/// Opens a menu of `titles`, an empty title a separator, just off the
/// pointer, so the release that ends the click is not on an item, and
/// inside a window `window_width` wide. `checked` has a check mark
/// beside it; null for none.
pub fn openMenu(u: *Ui, id: Id, titles: []const []const u8, checked: ?usize, window_width: i32) !void {
    if (u.menu != null) return;
    const f = u.theme.fonts.normal;
    var w: i32 = 0;
    for (titles) |t| w = @max(w, wings.textWidth(f, t));
    w += 22 + 16;
    const ih = u.theme.metrics.field_height;
    const h = Ui.menuHeight(ih, titles);
    var x = u.pointer.x + 1;
    var y = u.pointer.y + 1;
    const wh = u.window_height orelse std.math.maxInt(i32) / 2;
    if (y + h > wh) y = @max(0, u.pointer.y - h - 1);
    if (window_width > 0 and x + w > window_width) x = @max(0, u.pointer.x - w - 1);
    // An index past the last item marks none.
    var m: Ui.Menu = .{ .id = id, .rect = .{ .x = x, .y = y, .w = w, .h = ih }, .selected = checked orelse titles.len };
    try m.items.ensureTotalCapacity(u.gpa, titles.len);
    for (titles) |t| m.items.appendAssumeCapacity(try u.gpa.dupe(u8, t));
    u.menu = m;
}

test "a column fills the width until one is resized, and titles sort" {
    const font = @import("../render/font.zig");
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Ui.init(gpa, &lib, .{});
    defer ui.deinit();
    const Cells = struct {
        pub fn text(_: @This(), _: usize, _: usize, _: []u8) []const u8 {
            return none;
        }
    };
    var columns = [_]Column{ .{ .title = "Name", .width = 100, .fill = true }, .{ .title = "Size", .width = 60, .right = true } };
    var st: State = .{};
    const r: Rect = .{ .w = 304, .h = 200 };
    const Pass = struct {
        fn run(u: *Ui, ev: widgets.Event, x: i32, cols: []Column, s: *State) Result {
            u.pointer = .{ .x = x, .y = 8 };
            u.begin(ev, null);
            defer u.end();
            return table(u, "t", r, cols, s, 3, Cells{});
        }
    };
    const press: widgets.Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    // Name takes the 140 left over, so Size's title starts at 242: a
    // click there sorts by it, largest first, then the other way.
    for ([_]bool{ true, false }) |descending| {
        _ = Pass.run(&ui, press, 260, &columns, &st);
        try std.testing.expect(Pass.run(&ui, .{ .release = c.BTN_LEFT }, 260, &columns, &st).sorted);
        try std.testing.expectEqual(1, st.sort);
        try std.testing.expectEqual(descending, st.descending);
    }
    try std.testing.expectEqual(100, columns[0].width);
    // Dragging the edge between them keeps the width it had, and the
    // widths stay as they are from then on.
    _ = Pass.run(&ui, press, 242, &columns, &st);
    _ = Pass.run(&ui, .motion, 222, &columns, &st);
    _ = Pass.run(&ui, .{ .release = c.BTN_LEFT }, 222, &columns, &st);
    try std.testing.expectEqual(220, columns[0].width);
    try std.testing.expectEqual(60, columns[1].width);
}
