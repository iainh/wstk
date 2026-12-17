//! Tabs over a page, as Activity Monitor switches between Applications,
//! Processes and Performance, a browser between its pages and a
//! terminal between its shells, drawn in the toolkit's look: the tabs
//! behind are control faces, and the chosen one is the page's gray, a
//! little taller, joined to the page's raised frame.
//!
//! What the page shows lies inside the frame, so the tabs look the same
//! whatever it is: controls on the panel's gray, or a terminal in its
//! own colours in a sunken well.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const widgets = @import("widgets.zig");
const look = @import("look.zig");
const Context = @import("Context.zig");
const Rect = wings.Rect;
const Rgb = wings.Rgb;
const Id = widgets.Id;

pub const Options = struct {
    /// Between the page's frame and its contents.
    inset: i32 = 8,
    /// A sunken edge around the contents, for a view in colours of its
    /// own such as a terminal's or a web page's.
    well: bool = false,
    /// Each tab has a close button.
    closable: bool = true,
    /// `fill` shares the width out evenly, up to `max_width` each, as a
    /// browser does; `fit` sizes each tab to its title.
    widths: enum { fill, fit } = .fill,
    max_width: i32 = 220,
    /// A button at the right end that asks for a new tab.
    new_button: bool = false,
};

/// What the tabs keep between passes.
pub const State = struct {
    /// The first tab shown when they do not all fit.
    first: usize = 0,
    /// What the pointer was over, to repaint when it moves off.
    hot: ?u64 = null,
};

pub const Action = union(enum) { none, select: usize, close: usize, new };

/// The narrowest a tab gets before the tabs scroll.
const min_width = 100;
/// A tab this wide or wider shows its close button even when the
/// pointer is not over it.
const close_width = 120;

const more_hot = 1 << 62;
const new_hot = more_hot + 1;

/// How tall the tabs are.
pub fn height(ui: *const Context) i32 {
    return ui.theme.metrics.button_height;
}

/// Where a page in `r` lays out its contents, inside its frame and
/// `o.inset` from it, and inside the well when it has one.
pub fn content(ui: *const Context, r: Rect, o: Options) Rect {
    const e = o.inset + @intFromBool(o.well);
    const top = r.y + height(ui) - 1;
    return .{ .x = r.x + 1 + e, .y = top + 1 + e, .w = r.w - 2 - 2 * e, .h = r.y + r.h - top - 2 - 2 * e };
}

/// Tabs titled `titles` across the top of `r`, with tab `selected`
/// chosen, and the page below them; the caller draws the page's contents
/// in `content` afterwards. Returns what the user asked for: a press
/// chooses a tab, its close button or a middle click closes it.
pub fn tabs(ui: *Context, id: Id, r: Rect, titles: []const []const u8, selected: usize, state: *State, o: Options) Action {
    const pal = &ui.theme.palette;
    const f = ui.theme.fonts.normal;
    const n = titles.len;
    const th = height(ui);
    var action: Action = .none;
    var hot: ?u64 = null;

    // The overflow menu's choice, made as this pass began.
    const menu_id = id.child(.overflow);
    if (ui.chosen) |ch| if (ch.id == menu_id) {
        ui.chosen = null;
        if (ch.index < n) action = .{ .select = ch.index };
    };

    // Lay out: the buttons at the right end, as tabs behind are, and the
    // tabs in the rest.
    const button_w = th;
    var right = r.x + r.w - 4;
    const new_r: Rect = .{ .x = right - button_w, .y = r.y + 2, .w = button_w, .h = th - 2 };
    if (o.new_button) right = new_r.x - 3;
    const more_r: Rect = .{ .x = right - button_w, .y = r.y + 2, .w = button_w, .h = th - 2 };
    var widths_buf: [256]i32 = undefined;
    const widths = widths_buf[0..@min(n, widths_buf.len)];
    var room = right - (r.x + 4);
    const tw = if (n == 0) o.max_width else std.math.clamp(@divTrunc(room - 1, @as(i32, @intCast(widths.len))) + 1, min_width, o.max_width);
    for (widths, titles[0..widths.len]) |*w, t| w.* = switch (o.widths) {
        .fill => tw,
        .fit => ui.textWidth(f, t) + 24 + if (o.closable) @as(i32, 20) else 0,
    };
    var count = widths.len;
    if (widths.len > 0 and (widths.len < n or span(widths) > room)) {
        // They do not fit: a menu of them all at the end, and as many as
        // fit from `first`, which follows the chosen tab (or the last
        // tab shown, when the chosen one is past it).
        room = more_r.x - 3 - (r.x + 4);
        const follow = @min(selected, widths.len - 1);
        state.first = @min(state.first, follow);
        while (true) {
            count = 1;
            while (state.first + count < widths.len and span(widths[state.first .. state.first + count + 1]) <= room) count += 1;
            if (follow < state.first + count) break;
            state.first += 1;
        }
        // Back to fill the room, when tabs before fit.
        const end = state.first + count;
        while (state.first > 0 and span(widths[state.first - 1 .. end]) <= room) state.first -= 1;
        count = end - state.first;
    } else state.first = 0;
    const overflow = count < n;

    // Handle the pointer, tab by tab.
    var x = r.x + 4;
    var chosen_r: ?Rect = null;
    for (state.first..state.first + count) |i| {
        const chosen = i == selected;
        const w = widths_buf[i];
        const tr = tabRect(r, x, w, th, chosen);
        const close_r = closeRect(tr);
        const over = ui.hovers(tabId(id, i), tr);
        const closable = o.closable and (chosen or over or w >= close_width);
        if (over) hot = 2 * i;
        if (closable and over and close_r.contains(ui.pointer)) hot = 2 * i + 1;
        if (o.closable and ui.event == .press and ui.event.press.button == c.BTN_MIDDLE and over) {
            ui.event = .none;
            action = .{ .close = i };
        }
        if (closable and ui.pressIn(id.child(.close), close_r) != null and action == .none) {
            action = .{ .close = i };
        } else if (ui.pressIn(tabId(id, i), tr) != null and !chosen and action == .none) {
            action = .{ .select = i };
        }
        _ = ui.released(tabId(id, i));
        if (chosen) chosen_r = tr;
        x += w - 1;
    }
    _ = ui.released(id.child(.close));
    if (overflow) {
        if (ui.hovers(menu_id, more_r)) hot = more_hot;
        if (ui.pressIn(menu_id, more_r) != null) openMenu(ui, menu_id, more_r, titles, selected);
    }
    if (o.new_button) {
        const new_id = id.child(.new);
        if (ui.hovers(new_id, new_r)) hot = new_hot;
        _ = ui.pressIn(new_id, new_r);
        if (ui.released(new_id) and new_r.contains(ui.pointer)) action = .new;
    }
    // Only close buttons and the buttons at the end change under the
    // pointer: repaint for those alone.
    if (hot != state.hot) {
        state.hot = hot;
        if (o.closable or overflow or o.new_button) ui.changed = true;
    }
    if (!ui.painting()) return action;

    // Paint: a darker band behind the tabs, as WayStep for Firefox draws
    // its tab strip, the page raised under them, the tabs behind, then
    // the chosen one over the page's top edge.
    const cv = ui.canvas();
    cv.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = th - 1 }, pal.shade);
    const page: Rect = .{ .x = r.x, .y = r.y + th - 1, .w = r.w, .h = r.h - th + 1 };
    cv.fill(page, pal.gray);
    cv.outline(page, pal.outline);
    cv.fill(.{ .x = page.x + 1, .y = page.y + 1, .w = page.w - 2, .h = 1 }, pal.white);
    cv.fill(.{ .x = page.x + 1, .y = page.y + 1, .w = 1, .h = page.h - 2 }, pal.white);
    if (o.well) {
        const inner = content(ui, r, o);
        cv.outline(.{ .x = inner.x - 1, .y = inner.y - 1, .w = inner.w + 2, .h = inner.h + 2 }, pal.outline);
    }
    const centre = !o.closable;
    x = r.x + 4;
    for (state.first..state.first + count) |i| {
        const w = widths_buf[i];
        defer x += w - 1;
        if (i == selected) continue;
        const tr = tabRect(r, x, w, th, false);
        look.face(cv, pal, tr, .normal, .vertical);
        const over = state.hot != null and state.hot.? / 2 == i and state.hot.? < more_hot;
        const closable = o.closable and (over or w >= close_width);
        label(ui, tr, titles[i], pal.black, closable, centre);
        if (closable) close(cv, closeRect(tr), pal, state.hot == 2 * i + 1);
    }
    if (chosen_r) |s| {
        // Open to the page below it.
        cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h + 1 }, pal.gray);
        cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = 1 }, pal.outline);
        cv.fill(.{ .x = s.x, .y = s.y, .w = 1, .h = s.h }, pal.outline);
        cv.fill(.{ .x = s.x + s.w - 1, .y = s.y, .w = 1, .h = s.h }, pal.outline);
        cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = s.w - 2, .h = 1 }, pal.white);
        cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = 1, .h = s.h }, pal.white);
        label(ui, s, titles[selected], pal.black, o.closable, centre);
        if (o.closable) close(cv, closeRect(s), pal, state.hot == 2 * selected + 1);
    }
    if (overflow) {
        const pushed = ui.active == menu_id or ui.menu != null and ui.menu.?.id == menu_id;
        look.face(cv, pal, more_r, if (pushed) .pushed else .normal, .vertical);
        look.arrow(cv, .{ .x = more_r.x, .y = more_r.y, .w = more_r.w, .h = more_r.h - 1 }, .down, 8, pal.mark);
    }
    if (o.new_button) {
        const pushed = ui.active == id.child(.new) and new_r.contains(ui.pointer);
        look.face(cv, pal, new_r, if (pushed) .pushed else .normal, .vertical);
        // Two crisp bars, so the plus sits in the middle at any size.
        const ix = new_r.x + 1;
        const iy = new_r.y + 1;
        const iw = new_r.w - 2;
        const ih = new_r.h - 2;
        cv.fill(.{ .x = ix + @divTrunc(iw - 10, 2), .y = iy + @divTrunc(ih - 2, 2), .w = 10, .h = 2 }, pal.mark);
        cv.fill(.{ .x = ix + @divTrunc(iw - 2, 2), .y = iy + @divTrunc(ih - 10, 2), .w = 2, .h = 10 }, pal.mark);
    }
    return action;
}

/// A tab at `x`, `w` wide: the chosen one from the top, the tabs behind
/// two lower, all down to the page's top edge.
fn tabRect(r: Rect, x: i32, w: i32, th: i32, chosen: bool) Rect {
    return if (chosen) .{ .x = x, .y = r.y, .w = w, .h = th } else .{ .x = x, .y = r.y + 2, .w = w, .h = th - 2 };
}

/// Tab `i` of the tabs `id`.
fn tabId(id: Id, i: usize) Id {
    return @fromBackingInt(@intCast(std.hash.Wyhash.hash(i, std.mem.asBytes(&id))));
}

/// The width tabs of `widths` take side by side, sharing their edges.
fn span(widths: []const i32) i32 {
    var w: i32 = 1;
    for (widths) |x| w += x - 1;
    return w;
}

/// Where a tab's close button is: 16 pixels square, at its right end,
/// in the middle of the tab above the page's edge.
fn closeRect(tr: Rect) Rect {
    return .{ .x = tr.x + tr.w - 21, .y = tr.y + @divTrunc(tr.h - 16, 2), .w = 16, .h = 16 };
}

fn label(ui: *Context, r: Rect, title: []const u8, col: Rgb, closable: bool, centre: bool) void {
    const f = ui.theme.fonts.normal;
    var buf: [256]u8 = undefined;
    const room = r.w - 16 - if (closable) @as(i32, 20) else 0;
    const s = widgets.fit(f, title, room, &buf);
    const tx = if (centre) r.x + @divTrunc(r.w - ui.textWidth(f, s), 2) else r.x + 8;
    ui.text(f, tx, r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2), col, s);
}

/// A close button's cross, darker with a square behind it while the
/// pointer is over it.
fn close(cv: wings.Canvas, r: Rect, pal: *const wings.Palette, over: bool) void {
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    const col = if (over) pal.black else pal.dark_gray;
    if (over) cv.box(x, y, x + 16, y + 16, .{ .radius = 3, .fill = pal.menu_highlight, .edge = pal.menu_highlight, .edge_width = 0 });
    cv.line(x + 4.5, y + 4.5, x + 11.5, y + 11.5, 1.5, .round, col);
    cv.line(x + 11.5, y + 4.5, x + 4.5, y + 11.5, 1.5, .round, col);
}

/// A menu of every tab under `r`, the chosen one checked.
fn openMenu(ui: *Context, menu_id: Id, r: Rect, titles: []const []const u8, selected: usize) void {
    const f = ui.theme.fonts.normal;
    var items: std.ArrayList([]u8) = .empty;
    var w: i32 = 0;
    for (titles) |t| {
        var buf: [256]u8 = undefined;
        const s = widgets.fit(f, t, 320, &buf);
        const copy = ui.gpa.dupe(u8, s) catch break;
        items.append(ui.gpa, copy) catch {
            ui.gpa.free(copy);
            break;
        };
        w = @max(w, ui.textWidth(f, s));
    }
    if (items.items.len == 0) return items.deinit(ui.gpa);
    if (ui.menu) |*old| {
        for (old.items.items) |s| ui.gpa.free(s);
        old.items.deinit(ui.gpa);
    }
    w += 22 + 24;
    // Under the button, its right edges lined up, inside the window.
    const item_h = ui.theme.metrics.row_height;
    var y = r.y + r.h;
    if (ui.window_height) |wh| y = @max(0, @min(y, wh - Context.menuHeight(item_h, items.items)));
    ui.menu = .{
        .id = menu_id,
        .rect = .{ .x = @max(0, r.x + r.w - w), .y = y, .w = w, .h = item_h },
        .items = items,
        .selected = @min(selected, items.items.len - 1),
        .highlighted = null,
    };
}

test "the chosen tab stays in view when the tabs overflow, and the buttons answer" {
    const gpa = std.testing.allocator;
    const font = @import("../render/font.zig");
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const titles: [14][]const u8 = @splat("shell");
    const th = height(&ui);
    // Too short by ten for the tabs' menu under its button.
    const h = th + @as(i32, titles.len) * ui.theme.metrics.row_height - 10;
    const r: Rect = .{ .w = 400, .h = h };
    const o: Options = .{ .new_button = true };
    var st: State = .{};
    const px = try gpa.alloc(u8, 400 * @as(usize, @intCast(h)) * 4);
    defer gpa.free(px);
    const surface: Context.Surface = .{ .canvas = .{ .width = 400, .height = @intCast(h), .pixels = px }, .images = .none };
    const at = struct {
        fn pass(u: *Context, ev: widgets.Event, p: wings.Point, sf: ?Context.Surface, rr: Rect, t: []const []const u8, sel: usize, s: *State, opts: Options) Action {
            u.pointer = p;
            u.begin(ev, sf);
            defer u.end();
            return tabs(u, .of("t", 0), rr, t, sel, s, opts);
        }
    }.pass;
    const none: wings.Point = .{ .x = -1, .y = -1 };
    // Painted, overflowing: fourteen tabs at the narrowest, 100, in 400.
    _ = at(&ui, .none, none, surface, r, &titles, 10, &st, o);
    // As many as fit between the left end and the menu button, the
    // chosen tab 10 the last of them.
    const room = r.w - 4 - th - 3 - th - 3 - 4;
    const fit = @divTrunc(room - 1, min_width - 1);
    try std.testing.expectEqual(@as(usize, @intCast(10 + 1 - fit)), st.first);
    // A press on the first tab shown chooses it.
    const press: widgets.Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    const release: widgets.Event = .{ .release = c.BTN_LEFT };
    const first: wings.Point = .{ .x = 10, .y = 10 };
    try std.testing.expectEqual(Action{ .select = st.first }, at(&ui, press, first, null, r, &titles, 10, &st, o));
    _ = at(&ui, release, first, null, r, &titles, 10, &st, o);
    // A middle click closes a tab, unless tabs cannot be closed.
    const middle: widgets.Event = .{ .press = .{ .button = c.BTN_MIDDLE, .time = 0 } };
    try std.testing.expectEqual(Action{ .close = st.first }, at(&ui, middle, first, null, r, &titles, 10, &st, o));
    try std.testing.expectEqual(Action.none, at(&ui, middle, first, null, r, &titles, 10, &st, .{ .closable = false }));
    // The new tab button asks on its release, not its press.
    const plus: wings.Point = .{ .x = r.w - 4 - @divTrunc(th, 2), .y = @divTrunc(th, 2) };
    try std.testing.expectEqual(Action.none, at(&ui, press, plus, null, r, &titles, 10, &st, o));
    try std.testing.expectEqual(Action.new, at(&ui, release, plus, null, r, &titles, 10, &st, o));
    // The menu button lists every tab, inside the window; choosing one
    // reaches the caller.
    const more: wings.Point = .{ .x = plus.x - th - 3, .y = plus.y };
    _ = at(&ui, press, more, null, r, &titles, 10, &st, o);
    const m = ui.menu orelse return error.NoMenu;
    try std.testing.expectEqual(titles.len, m.items.items.len);
    try std.testing.expect(m.rect.x >= 0 and m.rect.y >= 0 and m.rect.y + Context.menuHeight(m.rect.h, m.items.items) <= r.h);
    _ = at(&ui, release, more, null, r, &titles, 10, &st, o);
    const item2: wings.Point = .{ .x = m.rect.x + 10, .y = m.rect.y + 2 * m.rect.h + @divTrunc(m.rect.h, 2) };
    try std.testing.expectEqual(Action{ .select = 2 }, at(&ui, press, item2, null, r, &titles, 10, &st, o));
    try std.testing.expect(ui.menu == null);
    // Scrolled to the end, the tabs fill the room rather than leave a
    // gap, all of them shown: the one before the last is there to press.
    st.first = titles.len - 1;
    const before_last: wings.Point = .{ .x = 4 + (fit - 2) * (min_width - 1) + 10, .y = 10 };
    try std.testing.expectEqual(Action{ .select = titles.len - 2 }, at(&ui, press, before_last, null, r, &titles, titles.len - 1, &st, o));
    try std.testing.expectEqual(titles.len - @as(usize, @intCast(fit)), st.first);
    _ = at(&ui, release, before_last, null, r, &titles, titles.len - 1, &st, o);
    // A chosen tab past the last, and no tabs, still lay out and paint.
    _ = at(&ui, .none, none, surface, r, &titles, titles.len, &st, o);
    try std.testing.expect(st.first < titles.len);
    _ = at(&ui, .none, none, surface, .{ .w = 4, .h = h }, &.{}, 0, &st, o);
}
