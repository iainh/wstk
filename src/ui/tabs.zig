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
const raster = @import("../render/raster.zig");
const Rect = wings.Rect;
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
    /// What each tab shows beside its title; missing ones show nothing.
    marks: []const Mark = &.{},
    /// A tab dragged along the others changes places with them, a right
    /// click asks for a menu, and a click on a tab's speaker silences it:
    /// `State.asked` says so.
    asks: bool = false,
};

/// What a tab shows beside its title.
pub const Mark = struct {
    /// At the title's start, 16 pixels square.
    icon: ?*raster.Image = null,
    /// How far what it shows has loaded, from 0 to 1, along its foot.
    progress: ?f32 = null,
    /// A speaker before the close button.
    sound: enum { none, playing, muted } = .none,
    /// A microphone, then a camera, before the speaker, while the page
    /// records from them. They show; they are not buttons.
    microphone: bool = false,
    camera: bool = false,
    /// Only as wide as its icon, without a close button. Tabs pinned come
    /// before the others. Its speaker, microphone and camera show in
    /// place of its icon, the tab wide enough for them.
    pinned: bool = false,

    /// How many of the speaker, microphone and camera it shows.
    fn indicators(mk: Mark) i32 {
        return @as(i32, @intFromBool(mk.sound != .none)) + @intFromBool(mk.microphone) + @intFromBool(mk.camera);
    }
};

/// What the tabs keep between passes.
pub const State = struct {
    /// The first tab shown when they do not all fit.
    first: usize = 0,
    /// What the pointer was over, to repaint when it moves off.
    hot: ?u64 = null,
    /// What the last pass asked for besides its `Action`, with
    /// `Options.asks`.
    asked: ?Ask = null,
};

pub const Ask = union(enum) {
    /// Tab `from`, being dragged, goes to `to`'s place, those between
    /// moving over.
    move: struct { from: usize, to: usize },
    /// A menu at the pointer for a tab, or for the strip after them.
    menu: ?usize,
    /// Tab's speaker was clicked.
    sound: usize,
};

pub const Action = union(enum) { none, select: usize, close: usize, new };

/// The narrowest a tab gets before the tabs scroll.
const min_width = 100;
/// A tab this wide or wider shows its close button even when the
/// pointer is not over it.
const close_width = 120;

/// The width of a pinned tab: its icon and a margin.
const pinned_width = 34;
/// How far apart the speaker, microphone and camera are, each 16 wide.
const indicator_pitch = 18;

/// A pinned tab's width: its icon's, or its speaker, microphone and
/// camera side by side in its place, with the same margin.
fn pinnedWidth(mk: Mark) i32 {
    return pinned_width + indicator_pitch * @max(mk.indicators() - 1, 0);
}
/// How far a tab pressed moves before it is dragged.
const drag_slop = 5;

/// What is hot of tab i: 4 * i for the tab, then its close button and its
/// speaker.
const hot_close = 1;
const hot_sound = 2;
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

    // Lay out: the tabs from the left, the new tab button just after the
    // last tab shown and the menu button at the right end, both square in
    // the middle of the band; the tabs keep room for them.
    const button_w = th - 5;
    const button_y = r.y + @divTrunc(th - 1 - button_w, 2);
    const right = r.x + r.w - 4;
    const more_r: Rect = .{ .x = right - button_w, .y = button_y, .w = button_w, .h = button_w };
    const new_room = if (o.new_button) 3 + button_w else 0;
    var widths_buf: [256]i32 = undefined;
    const widths = widths_buf[0..@min(n, widths_buf.len)];
    var room = right - new_room - (r.x + 4);
    var pinned: i32 = 0;
    var pinned_span: i32 = 0;
    for (0..widths.len) |i| if (mark(o, i).pinned) {
        pinned += 1;
        pinned_span += pinnedWidth(mark(o, i)) - 1;
    };
    const wide = @as(i32, @intCast(widths.len)) - pinned;
    const tw = if (wide == 0) o.max_width else std.math.clamp(@divTrunc(room - 1 - pinned_span, wide) + 1, min_width, o.max_width);
    for (widths, titles[0..widths.len], 0..) |*w, t, i| {
        const mk = mark(o, i);
        w.* = if (mk.pinned) pinnedWidth(mk) else switch (o.widths) {
            .fill => tw,
            .fit => ui.textWidth(f, t) + 24 + (if (o.closable) @as(i32, 20) else 0) +
                (if (mk.icon != null) @as(i32, icon_space) else 0) + 20 * mk.indicators(),
        };
    }
    var count = widths.len;
    if (widths.len > 0 and (widths.len < n or span(widths) > room)) {
        // They do not fit: a menu of them all at the end, and as many as
        // fit from `first`, which follows the chosen tab (or the last
        // tab shown, when the chosen one is past it).
        room = more_r.x - 3 - new_room - (r.x + 4);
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
    const new_r: Rect = .{
        .x = r.x + 4 + span(widths[state.first .. state.first + count]) - 1 + 3,
        .y = button_y,
        .w = button_w,
        .h = button_w,
    };

    // A tab held and moved past the slop is dragged: it stays in its
    // place while a faded copy follows the pointer and a line shows the
    // gap it drops into. Let go there, it moves.
    state.asked = null;
    const x0 = r.x + 4;
    var held: ?usize = null;
    if (o.asks) for (state.first..state.first + count) |i| {
        if (ui.active == tabId(id, i)) held = i;
    };
    const dragged = held != null and @abs(ui.pointer.x - ui.press.x) > drag_slop;
    const drop = if (dragged) dropSlot(widths, state.first, count, x0, ui.pointer.x, o, held.?) else null;
    if (held != null and ui.event == .motion) ui.changed = true;
    if (drop) |s| if (ui.event == .release) {
        const from = held.?;
        state.asked = .{ .move = .{ .from = from, .to = if (s > from) s - 1 else s } };
    };

    // Handle the pointer, tab by tab.
    var x = x0;
    var chosen_r: ?Rect = null;
    for (state.first..state.first + count) |i| {
        const chosen = i == selected;
        const w = widths_buf[i];
        const mk = mark(o, i);
        const tr = tabRect(r, x, w, th, chosen);
        const close_r = closeRect(tr);
        const over = ui.hovers(tabId(id, i), tr);
        const closable = o.closable and !mk.pinned and (chosen or over or w >= close_width);
        const sound_r = soundRect(tr, closable);
        const speaks = o.asks and mk.sound != .none and !mk.pinned;
        if (over) hot = 4 * i;
        if (closable and over and close_r.contains(ui.pointer)) hot = 4 * i + hot_close;
        if (speaks and over and sound_r.contains(ui.pointer)) hot = 4 * i + hot_sound;
        if (o.closable and ui.event == .press and ui.event.press.button == c.BTN_MIDDLE and over) {
            ui.event = .none;
            action = .{ .close = i };
        }
        if (o.asks and ui.event == .press and ui.event.press.button == c.BTN_RIGHT and over) {
            ui.event = .none;
            state.asked = .{ .menu = i };
        }
        if (closable and ui.pressIn(id.child(.close), close_r) != null and action == .none) {
            action = .{ .close = i };
        } else if (speaks and ui.pressIn(id.child(.sound), sound_r) != null) {
            state.asked = .{ .sound = i };
        } else if (ui.pressIn(tabId(id, i), tr) != null and !chosen and action == .none) {
            action = .{ .select = i };
        }
        _ = ui.released(tabId(id, i));
        if (chosen) chosen_r = tr;
        x += w - 1;
    }
    _ = ui.released(id.child(.close));
    _ = ui.released(id.child(.sound));
    if (o.asks and ui.event == .press and ui.event.press.button == c.BTN_RIGHT and (Rect{ .x = r.x, .y = r.y, .w = r.w, .h = th }).contains(ui.pointer)) {
        ui.event = .none;
        state.asked = .{ .menu = null };
    }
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
    // The tab dragged fades where it stands, to show which one moves.
    const moving: ?usize = if (dragged) held else null;
    x = r.x + 4;
    for (state.first..state.first + count) |i| {
        const w = widths_buf[i];
        defer x += w - 1;
        if (i == selected) continue;
        const tr = tabRect(r, x, w, th, false);
        const under = if (moving == i) Under.of(ui, tr) else null;
        look.face(cv, pal, tr, .normal, .vertical);
        const over = state.hot != null and state.hot.? / 4 == i and state.hot.? < more_hot;
        paintInside(ui, tr, titles[i], i, o, state.hot, !mark(o, i).pinned and o.closable and (over or w >= close_width), centre);
        if (under) |u| u.fade(cv, moving_opacity);
    }
    if (chosen_r) |s| {
        // Open to the page below it.
        const under = if (moving == selected) Under.of(ui, .{ .x = s.x, .y = s.y, .w = s.w, .h = s.h + 1 }) else null;
        cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h + 1 }, pal.gray);
        cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = 1 }, pal.outline);
        cv.fill(.{ .x = s.x, .y = s.y, .w = 1, .h = s.h }, pal.outline);
        cv.fill(.{ .x = s.x + s.w - 1, .y = s.y, .w = 1, .h = s.h }, pal.outline);
        cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = s.w - 2, .h = 1 }, pal.white);
        cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = 1, .h = s.h }, pal.white);
        paintInside(ui, s, titles[selected], selected, o, state.hot, o.closable and !mark(o, selected).pinned, centre);
        if (under) |u| u.fade(cv, moving_opacity);
    }
    if (overflow) {
        const pushed = ui.active == menu_id or ui.menu != null and ui.menu.?.id == menu_id;
        look.face(cv, pal, more_r, if (pushed) .pushed else .normal, .vertical);
        // A crisp arrow of rows two narrower each, as wide as the face is
        // odd or even across, so it sits in the middle at any size.
        const iw = more_r.w - 2;
        const top = more_r.y + 1 + @divTrunc(iw - 5, 2);
        var k: i32 = 0;
        while (k < 5) : (k += 1) {
            const w = 8 + @mod(iw, 2) - 2 * k;
            cv.fill(.{ .x = more_r.x + 1 + @divTrunc(iw - w, 2), .y = top + k, .w = w, .h = 1 }, pal.mark);
        }
    }
    if (o.new_button) {
        const pushed = ui.active == id.child(.new) and new_r.contains(ui.pointer);
        look.face(cv, pal, new_r, if (pushed) .pushed else .normal, .vertical);
        // Two crisp bars, as thick as the face is odd or even across, so
        // the plus sits in the middle at any size.
        const ix = new_r.x + 1;
        const iy = new_r.y + 1;
        const iw = new_r.w - 2;
        const t = 2 + @mod(iw, 2);
        const l = 8 + t;
        cv.fill(.{ .x = ix + @divTrunc(iw - l, 2), .y = iy + @divTrunc(iw - t, 2), .w = l, .h = t }, pal.mark);
        cv.fill(.{ .x = ix + @divTrunc(iw - t, 2), .y = iy + @divTrunc(iw - l, 2), .w = t, .h = l }, pal.mark);
    }
    if (dragged) {
        // The copy keeps the offset it was held at, within the strip: a
        // tab as the chosen one looks, closed at its foot, standing above
        // the tabs behind.
        const from = held.?;
        const w = widths_buf[from];
        const held_x = edgeX(widths, state.first, from, x0);
        const gx = std.math.clamp(held_x + ui.pointer.x - ui.press.x, r.x, @max(r.x, r.x + r.w - w));
        const gr: Rect = .{ .x = gx, .y = r.y, .w = w, .h = th - 1 };
        if (Under.of(ui, gr)) |under| {
            cv.fill(gr, pal.gray);
            cv.outline(gr, pal.outline);
            cv.fill(.{ .x = gr.x + 1, .y = gr.y + 1, .w = gr.w - 2, .h = 1 }, pal.white);
            cv.fill(.{ .x = gr.x + 1, .y = gr.y + 1, .w = 1, .h = gr.h - 2 }, pal.white);
            paintInside(ui, gr, titles[from], from, o, null, false, centre);
            under.fade(cv, drag_opacity);
        }
    }
    if (drop) |s| cv.fill(.{ .x = edgeX(widths, state.first, s, x0) - 1, .y = r.y, .w = 2, .h = th - 1 }, pal.focus);
    return action;
}

/// How much of a dragged tab's copy shows over what is under it, in
/// percent.
const drag_opacity = 75;
/// How much of the tab dragged shows where it stands.
const moving_opacity = 40;

/// The gap tab `from`, dragged with the pointer at `px`, drops into
/// among the tabs shown, `count` of `widths` from `first` starting at
/// `x0`: before the first whose middle is right of the pointer, or after
/// the last, kept among the tabs pinned as it is. Null where it would
/// stay where it is.
fn dropSlot(widths: []const i32, first: usize, count: usize, x0: i32, px: i32, o: Options, from: usize) ?usize {
    var slot = first + count;
    var x = x0;
    for (first..first + count) |k| {
        if (px < x + @divTrunc(widths[k], 2)) {
            slot = k;
            break;
        }
        x += widths[k] - 1;
    }
    var pinned: usize = 0;
    for (0..widths.len) |k| pinned += @intFromBool(mark(o, k).pinned);
    slot = if (mark(o, from).pinned) @min(slot, pinned) else @max(slot, pinned);
    return if (slot == from or slot == from + 1) null else slot;
}

/// Where tab `k` starts, or the last shown ends, among those shown from
/// `first` at `x0`: the edge it shares with the one before.
fn edgeX(widths: []const i32, first: usize, k: usize, x0: i32) i32 {
    return x0 + span(widths[first..k]) - 1;
}

/// The device pixels under a rectangle, kept to fade what is then
/// painted over them back toward them.
const Under = struct {
    d: wings.Canvas.Clip,
    px: []u8,

    /// What is under `r` on the canvas, or null when none of it is on
    /// the canvas or there is no memory to keep it.
    fn of(ui: *Context, r: Rect) ?Under {
        const cv = ui.canvas();
        var d = cv.deviceRect(r);
        d.x0 = @max(d.x0, 0);
        d.y0 = @max(d.y0, 0);
        d.x1 = @min(d.x1, @as(i32, @intCast(cv.width)));
        d.y1 = @min(d.y1, @as(i32, @intCast(cv.height)));
        if (d.x0 >= d.x1 or d.y0 >= d.y1) return null;
        const u: Under = .{ .d = d, .px = ui.arena.allocator().alloc(u8, @intCast((d.x1 - d.x0) * (d.y1 - d.y0) * 4)) catch return null };
        for (0..@intCast(d.y1 - d.y0)) |k| @memcpy(u.kept(k), u.row(cv, k));
        return u;
    }

    /// Mixes what was painted since `of` with what was under it, keeping
    /// `percent` of what was painted.
    fn fade(u: Under, cv: wings.Canvas, percent: u16) void {
        for (0..@intCast(u.d.y1 - u.d.y0)) |k| for (u.row(cv, k), u.kept(k), 0..) |*p, was, i| {
            if (i % 4 != 3) p.* = @intCast((p.* * percent + @as(u16, was) * (100 - percent) + 50) / 100);
        };
    }

    /// Row `k` of the canvas under the rectangle, from its top.
    fn row(u: Under, cv: wings.Canvas, k: usize) []u8 {
        const n: usize = @intCast((u.d.x1 - u.d.x0) * 4);
        const y = @as(usize, @intCast(u.d.y0)) + k;
        return cv.pixels[(y * cv.width + @as(usize, @intCast(u.d.x0))) * 4 ..][0..n];
    }

    /// Row `k` of what was under it.
    fn kept(u: Under, k: usize) []u8 {
        const n: usize = @intCast((u.d.x1 - u.d.x0) * 4);
        return u.px[k * n ..][0..n];
    }
};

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

/// Where a tab's speaker is: left of its close button, or at its right
/// end without one.
fn soundRect(tr: Rect, closable: bool) Rect {
    var r = closeRect(tr);
    if (closable) r.x -= 18;
    return r;
}

fn mark(o: Options, i: usize) Mark {
    return if (i < o.marks.len) o.marks[i] else .{};
}

/// What an icon takes of a tab's width before the title.
const icon_space = 21;

/// What tab `i` in `r` shows: its icon, title, speaker and close button,
/// and how far it has loaded. A pinned one without an icon shows its
/// title's first letter.
fn paintInside(ui: *Context, r: Rect, title: []const u8, i: usize, o: Options, hot: ?u64, closable: bool, centre: bool) void {
    const cv = ui.canvas();
    const pal = &ui.theme.palette;
    const mk = mark(o, i);
    const f = ui.theme.fonts.normal;
    const ty = r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2);
    const iy = r.y + @divTrunc(r.h - 16, 2);
    if (mk.progress) |p| {
        const w: i32 = @intFromFloat(@as(f32, @floatFromInt(r.w - 2)) * std.math.clamp(p, 0, 1));
        cv.fill(.{ .x = r.x + 1, .y = r.y + r.h - 3, .w = w, .h = 2 }, pal.focus);
    }
    var buf: [256]u8 = undefined;
    if (mk.pinned) {
        if (mk.indicators() > 0) {
            // Left to right as they are right to left on other tabs:
            // camera, microphone, speaker.
            var ix = r.x + @divTrunc(r.w - (indicator_pitch * mk.indicators() - 2), 2);
            if (mk.camera) {
                camera(cv, .{ .x = ix, .y = iy, .w = 16, .h = 16 }, pal);
                ix += indicator_pitch;
            }
            if (mk.microphone) {
                microphone(cv, .{ .x = ix, .y = iy, .w = 16, .h = 16 }, pal);
                ix += indicator_pitch;
            }
            if (mk.sound != .none) speaker(cv, .{ .x = ix, .y = iy, .w = 16, .h = 16 }, pal, mk.sound == .muted, false);
        } else if (mk.icon) |img| {
            ui.image(img, .{ .x = r.x + @divTrunc(r.w - 16, 2), .y = iy, .w = 16, .h = 16 });
        } else {
            const n = if (title.len > 0) std.unicode.utf8ByteSequenceLength(title[0]) catch 1 else 0;
            const s = title[0..@min(n, title.len)];
            ui.text(f, r.x + @divTrunc(r.w - ui.textWidth(f, s), 2), ty, pal.black, s);
        }
        return;
    }
    const lead: i32 = if (mk.icon != null) icon_space else 0;
    const trail: i32 = (if (closable) @as(i32, 20) else 0) + indicator_pitch * mk.indicators();
    const s = widgets.fit(f, title, r.w - 16 - lead - trail, &buf);
    const tx = if (centre) r.x + @divTrunc(r.w - lead - ui.textWidth(f, s), 2) else r.x + 8;
    if (mk.icon) |img| ui.image(img, .{ .x = tx, .y = iy, .w = 16, .h = 16 });
    ui.text(f, tx + lead, ty, pal.black, s);
    // Right to left from the close button: the speaker, the microphone,
    // the camera, each in the place of the one before when it is not
    // there.
    var at = soundRect(r, closable);
    if (mk.sound != .none) {
        speaker(cv, at, pal, mk.sound == .muted, hot == 4 * i + hot_sound);
        at.x -= indicator_pitch;
    }
    if (mk.microphone) {
        microphone(cv, at, pal);
        at.x -= indicator_pitch;
    }
    if (mk.camera) camera(cv, at, pal);
    if (closable) close(cv, closeRect(r), pal, hot == 4 * i + hot_close);
}

/// A microphone on its stand, 16 pixels square at `r`.
fn microphone(cv: wings.Canvas, r: Rect, pal: *const wings.Palette) void {
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    const col = pal.mark;
    cv.box(x + 5.5, y + 1.5, x + 10.5, y + 10.5, .{ .radius = 2.5, .fill = col, .edge = col, .edge_width = 0 });
    // The holder curving under it, the stem and the foot.
    cv.line(x + 3.5, y + 7, x + 3.5, y + 9, 1.5, .round, col);
    cv.line(x + 12.5, y + 7, x + 12.5, y + 9, 1.5, .round, col);
    cv.line(x + 3.5, y + 9, x + 6, y + 12, 1.5, .round, col);
    cv.line(x + 12.5, y + 9, x + 10, y + 12, 1.5, .round, col);
    cv.line(x + 6, y + 12, x + 10, y + 12, 1.5, .round, col);
    cv.line(x + 8, y + 12, x + 8, y + 14.5, 1.5, .square, col);
    cv.line(x + 5.5, y + 14.5, x + 10.5, y + 14.5, 1.5, .round, col);
}

/// A video camera, its lens to the right, 16 pixels square at `r`.
fn camera(cv: wings.Canvas, r: Rect, pal: *const wings.Palette) void {
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    const col = pal.mark;
    cv.box(x + 1, y + 4, x + 11, y + 12, .{ .radius = 2, .fill = col, .edge = col, .edge_width = 0 });
    cv.triangle(.{ .{ x + 10, y + 8 }, .{ x + 15, y + 4.5 }, .{ x + 15, y + 11.5 } }, col);
}

/// A tab's speaker, with waves while it plays and struck out when muted,
/// darker with a square behind it while the pointer is over it.
fn speaker(cv: wings.Canvas, r: Rect, pal: *const wings.Palette, muted: bool, over: bool) void {
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    const col = if (over) pal.black else pal.mark;
    if (over) cv.box(x, y, x + 16, y + 16, .{ .radius = 3, .fill = pal.menu_highlight, .edge = pal.menu_highlight, .edge_width = 0 });
    // The magnet, then the cone, its tip hidden in the magnet.
    cv.fill(.{ .x = r.x + 2, .y = r.y + 6, .w = 3, .h = 4 }, col);
    cv.triangle(.{ .{ x + 2, y + 8 }, .{ x + 9, y + 2 }, .{ x + 9, y + 14 } }, col);
    if (muted) {
        cv.line(x + 10.5, y + 6, x + 14.5, y + 10, 1.5, .round, col);
        cv.line(x + 14.5, y + 6, x + 10.5, y + 10, 1.5, .round, col);
    } else {
        cv.line(x + 11, y + 6, x + 11, y + 10, 1.5, .round, col);
        cv.line(x + 13.5, y + 4, x + 13.5, y + 12, 1.5, .round, col);
    }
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
    const room = r.w - 4 - (th - 5) - 3 - (3 + th - 5) - 4;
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
    // The new tab button, just after the last tab shown, asks on its
    // release, not its press.
    const plus: wings.Point = .{ .x = 4 + fit * (min_width - 1) + 3 + @divTrunc(th - 5, 2), .y = @divTrunc(th - 1, 2) };
    try std.testing.expectEqual(Action.none, at(&ui, press, plus, null, r, &titles, 10, &st, o));
    try std.testing.expectEqual(Action.new, at(&ui, release, plus, null, r, &titles, 10, &st, o));
    // The menu button lists every tab, inside the window; choosing one
    // reaches the caller.
    const more: wings.Point = .{ .x = r.w - 4 - @divTrunc(th - 5, 2), .y = plus.y };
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

test "with asks, tabs are dragged past each other, silenced and give menus; pinned ones keep to their own" {
    const gpa = std.testing.allocator;
    const font = @import("../render/font.zig");
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const titles = [_][]const u8{ "pinned", "one", "two" };
    const marks = [_]Mark{ .{ .pinned = true }, .{ .sound = .playing }, .{} };
    const o: Options = .{ .marks = &marks, .asks = true };
    var st: State = .{};
    const at = struct {
        fn pass(u: *Context, ev: widgets.Event, x: i32, s: *State, opts: Options) Action {
            u.pointer = .{ .x = x, .y = 12 };
            u.begin(ev, null);
            defer u.end();
            return tabs(u, .of("t", 0), .{ .w = 800, .h = 200 }, &titles, 1, s, opts);
        }
    }.pass;
    const left: widgets.Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    const right: widgets.Event = .{ .press = .{ .button = c.BTN_RIGHT, .time = 0 } };
    const up: widgets.Event = .{ .release = c.BTN_LEFT };
    // The pinned tab from 4, then two of 220 sharing their edges.
    const one = 4 + pinned_width - 1;
    const two = one + 220 - 1;
    // The pinned tab has no close button to press by mistake.
    try std.testing.expectEqual(Action{ .select = 0 }, at(&ui, left, 4 + pinned_width - 10, &st, o));
    _ = at(&ui, up, 10, &st, o);
    // Right clicks: on a tab, and past the last.
    try std.testing.expectEqual(Action.none, at(&ui, right, two + 20, &st, o));
    try std.testing.expectEqual(Ask{ .menu = 2 }, st.asked.?);
    _ = at(&ui, right, 780, &st, o);
    try std.testing.expectEqual(Ask{ .menu = null }, st.asked.?);
    // The speaker, left of the close button; asked once.
    try std.testing.expectEqual(Action.none, at(&ui, left, one + 220 - 30, &st, o));
    try std.testing.expectEqual(Ask{ .sound = 1 }, st.asked.?);
    _ = at(&ui, up, one + 220 - 30, &st, o);
    try std.testing.expect(st.asked == null);
    // Dragged right, tab 1 moves only once let go, and only past the
    // middle of tab 2: short of it, it drops back where it was.
    _ = at(&ui, left, one + 50, &st, o);
    _ = at(&ui, .motion, two + 100, &st, o);
    _ = at(&ui, up, two + 100, &st, o);
    try std.testing.expect(st.asked == null);
    _ = at(&ui, left, one + 50, &st, o);
    _ = at(&ui, .motion, two + 115, &st, o);
    try std.testing.expect(st.asked == null);
    _ = at(&ui, up, two + 115, &st, o);
    try std.testing.expectEqual(Ask{ .move = .{ .from = 1, .to = 2 } }, st.asked.?);
    // Tab 2 dragged left goes before tab 1, but never before the pinned
    // tab.
    _ = at(&ui, left, two + 50, &st, o);
    _ = at(&ui, .motion, one + 100, &st, o);
    _ = at(&ui, up, one + 100, &st, o);
    try std.testing.expectEqual(Ask{ .move = .{ .from = 2, .to = 1 } }, st.asked.?);
    _ = at(&ui, left, two + 50, &st, o);
    _ = at(&ui, .motion, 6, &st, o);
    _ = at(&ui, up, 6, &st, o);
    try std.testing.expectEqual(Ask{ .move = .{ .from = 2, .to = 1 } }, st.asked.?);
    // Held, the line in the accent marks the gap after tab 2, and the
    // copy of tab 1 under the pointer shows the band through it.
    const px = try gpa.alloc(u8, 800 * 200 * 4);
    defer gpa.free(px);
    const surface: Context.Surface = .{ .canvas = .{ .width = 800, .height = 200, .pixels = px }, .images = .none };
    _ = at(&ui, left, one + 50, &st, o);
    ui.pointer = .{ .x = two + 200, .y = 12 };
    ui.begin(.none, surface);
    _ = tabs(&ui, .of("t", 0), .{ .w = 800, .h = 200 }, &titles, 1, &st, o);
    ui.end();
    const pal = &ui.theme.palette;
    const edge = two + 220 - 1;
    try std.testing.expectEqual(pal.focus, surface.canvas.get(.{ .x = edge, .y = 1 }));
    try std.testing.expectEqual(pal.focus, surface.canvas.get(.{ .x = edge - 1, .y = 1 }));
    // Its top edge, above the tabs behind, over the band: neither
    // outline nor band.
    const ghost = surface.canvas.get(.{ .x = edge + 100, .y = 0 });
    try std.testing.expect(ghost.r > pal.outline.r and ghost.r < pal.shade.r);
    // Tab 1 itself fades where it stands: its left edge shows the band.
    const left_edge = surface.canvas.get(.{ .x = one, .y = 1 });
    try std.testing.expect(left_edge.r > pal.outline.r and left_edge.r < pal.shade.r);
    _ = at(&ui, up, two + 200, &st, o);
    // Without `asks`, a drag and a right click do nothing.
    _ = at(&ui, left, one + 50, &st, .{});
    _ = at(&ui, .motion, two + 200, &st, .{});
    try std.testing.expect(st.asked == null);
    _ = at(&ui, up, 6, &st, .{});
}

test "a pinned tab grows for its microphone and camera, which leave the speaker where it was" {
    const gpa = std.testing.allocator;
    const font = @import("../render/font.zig");
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const titles = [_][]const u8{ "pinned", "one", "two" };
    const marks = [_]Mark{ .{ .pinned = true, .microphone = true, .camera = true }, .{ .sound = .playing, .camera = true }, .{} };
    const o: Options = .{ .marks = &marks, .asks = true };
    var st: State = .{};
    const px = try gpa.alloc(u8, 800 * 200 * 4);
    defer gpa.free(px);
    const surface: Context.Surface = .{ .canvas = .{ .width = 800, .height = 200, .pixels = px }, .images = .none };
    const at = struct {
        fn pass(u: *Context, ev: widgets.Event, x: i32, sf: ?Context.Surface, s: *State, opts: Options) Action {
            u.pointer = .{ .x = x, .y = 12 };
            u.begin(ev, sf);
            defer u.end();
            return tabs(u, .of("t", 0), .{ .w = 800, .h = 200 }, &titles, 2, s, opts);
        }
    }.pass;
    const left: widgets.Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    const up: widgets.Event = .{ .release = c.BTN_LEFT };
    _ = at(&ui, .none, -1, surface, &st, o);
    // Two glyphs side by side: the pinned tab is one pitch wider than its
    // icon would make it, and a press past where that would end is still
    // on it.
    const pw = pinned_width + indicator_pitch;
    try std.testing.expectEqual(Action{ .select = 0 }, at(&ui, left, 4 + pw - 6, null, &st, o));
    _ = at(&ui, up, 4 + pw - 6, null, &st, o);
    const one = 4 + pw - 1;
    try std.testing.expectEqual(Action{ .select = 1 }, at(&ui, left, one + 6, null, &st, o));
    _ = at(&ui, up, one + 6, null, &st, o);
    // Tab 1's speaker is still left of its close button and silences it;
    // its camera, left of the speaker, is no button.
    try std.testing.expectEqual(Action.none, at(&ui, left, one + 220 - 30, null, &st, o));
    try std.testing.expectEqual(Ask{ .sound = 1 }, st.asked.?);
    _ = at(&ui, up, one + 220 - 30, null, &st, o);
    _ = at(&ui, left, one + 220 - 30 - indicator_pitch, null, &st, o);
    try std.testing.expect(st.asked == null);
    _ = at(&ui, up, one + 220 - 30 - indicator_pitch, null, &st, o);
}
