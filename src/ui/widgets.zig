//! The widgets WayStep's client programs (the control centre, the file
//! manager) are built from, drawn with the WINGs port in wings.zig and run
//! immediate mode: a window calls `button`, `popUp`, `list` and the rest
//! on every pass, each call handles the event of the pass and paints, and
//! the caller keeps the values in its own fields.
//!
//! Each input event runs one pass that only handles it (nothing is
//! painted), then the window paints with a second pass. Widgets that
//! capture the pointer (a pushed button, a dragged slider) are named by
//! an id, `Ui.id`.
//!
//! `Ui` is generic over the program's window frame, which has a `cv:
//! font.Canvas` field to paint on and an `image(frame, cv, img, x, y, w,
//! h)` method that draws a picture scaled to a logical rectangle of `cv`
//! (the frame's canvas or one cut from it), sharp on scaled outputs.
//!
//! WINGs has WMList, WMScroller, WMSlider and WMColorWell, which wings.zig
//! lacks; they are drawn here the way wlist.c, wscroller.c, wslider.c and
//! wcolorwell.c draw them.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");

const gpa = @import("../alloc.zig").gpa;

pub const Rect = wings.Rect;
pub const Rgb = wings.Rgb;

pub const Id = u64;

/// The modifiers held with a key.
pub const Mods = struct { shift: bool = false, ctrl: bool = false, alt: bool = false };

pub const Event = union(enum) {
    none,
    motion,
    press: struct { button: u32, time: u32 },
    release: u32,
    scroll: i32,
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
};

pub fn Ui(comptime Frame: type) type {
    return struct {
        const Self = @This();

        scr: wings.Screen,
        /// Bold system fonts for titles: the page title and the sidebar.
        title_font: *font.WMFont,
        small_font: *font.WMFont,

        /// The pass: its event (`.none` once a widget took it), whether it
        /// paints, and where.
        ev: Event = .none,
        painting: bool = false,
        frame: ?*Frame = null,
        mx: i32 = -1,
        my: i32 = -1,

        /// The widget that has the pointer captured since a press, if any,
        /// and where the press was.
        active: ?Id = null,
        press_x: i32 = 0,
        press_y: i32 = 0,
        /// The text field with the keyboard.
        focus: ?Id = null,
        /// The open pop-up menu, painted over everything at the end of a pass.
        menu: ?Menu = null,
        /// A choice made in a pop-up menu, given to its button on the next
        /// pass.
        chosen: ?struct { id: Id, index: usize } = null,
        /// Double clicks: the last press's widget and time.
        last_click_id: ?Id = null,
        last_click_time: u32 = 0,
        double_click: bool = false,
        /// Set by a widget when its state changed during an event pass in a
        /// way the paint must show.
        changed: bool = false,

        pub const Menu = struct {
            id: Id,
            rect: Rect,
            items: std.ArrayList([]u8) = .empty,
            selected: usize,
            highlighted: ?usize = null,
            /// The press that opened it is still down: a release on an item
            /// chooses it, as in WINGs.
            dragging: bool = true,

            fn deinit(m: *Menu) void {
                for (m.items.items) |s| gpa.free(s);
                m.items.deinit(gpa);
            }

            fn itemRect(m: *const Menu, i: usize) Rect {
                return .{ .x = m.rect.x, .y = m.rect.y + @as(i32, @intCast(i)) * m.rect.h, .w = m.rect.w, .h = m.rect.h };
            }

            fn itemAt(m: *const Menu, x: i32, y: i32) ?usize {
                for (0..m.items.items.len) |i| if (m.itemRect(i).contains(x, y)) return i;
                return null;
            }
        };

        pub fn id(name: []const u8, index: usize) Id {
            return std.hash.Wyhash.hash(index, name);
        }

        pub fn init(lib: *font.Library, config: wings.FontConfig) !Self {
            var scr = try wings.Screen.init(lib, config);
            errdefer scr.deinit();
            return .{
                .scr = scr,
                .title_font = try scr.boldSystemFontOfSize(18),
                .small_font = try scr.systemFontOfSize(10),
            };
        }

        /// A Ui on `scr`, whose fonts it shares.
        pub fn shared(scr: wings.Screen, title_font: *font.WMFont, small_font: *font.WMFont) Self {
            return .{ .scr = scr, .title_font = title_font, .small_font = small_font };
        }

        pub fn cv(ui: *const Self) font.Canvas {
            return ui.frame.?.cv;
        }

        pub fn hover(ui: *const Self, r: Rect) bool {
            return r.contains(ui.mx, ui.my);
        }

        /// Starts a pass for `ev` at the pointer (x, y). The open menu takes
        /// pointer events first.
        pub fn begin(ui: *Self, ev: Event, frame: ?*Frame) void {
            ui.ev = ev;
            ui.frame = frame;
            ui.painting = frame != null;
            ui.double_click = false;
            if (ui.menu) |*m| switch (ev) {
                .motion => {
                    const h = m.itemAt(ui.mx, ui.my);
                    if (h != m.highlighted) ui.changed = true;
                    m.highlighted = h;
                    ui.ev = .none;
                },
                .press => {
                    if (m.itemAt(ui.mx, ui.my)) |i| {
                        ui.chosen = .{ .id = m.id, .index = i };
                    }
                    ui.closeMenu();
                    ui.ev = .none;
                },
                .release => {
                    if (m.itemAt(ui.mx, ui.my)) |i| {
                        ui.chosen = .{ .id = m.id, .index = i };
                        ui.closeMenu();
                    } else if (m.dragging and !m.rect.contains(ui.mx, ui.my)) {
                        // Released off the menu after pressing the button:
                        // the menu stays open for a click, as WINGs does when
                        // the release is on the button itself.
                        m.dragging = false;
                    }
                    if (ui.menu) |*mm| mm.dragging = false;
                    ui.active = null;
                    ui.ev = .none;
                },
                .key => |k| {
                    if (k.sym == c.XKB_KEY_Escape) ui.closeMenu() else if (k.sym == c.XKB_KEY_Return or k.sym == c.XKB_KEY_KP_Enter) {
                        if (m.highlighted) |i| ui.chosen = .{ .id = m.id, .index = i };
                        ui.closeMenu();
                    } else if (k.sym == c.XKB_KEY_Down or k.sym == c.XKB_KEY_Up) {
                        const n = m.items.items.len;
                        const cur = m.highlighted orelse m.selected;
                        m.highlighted = if (k.sym == c.XKB_KEY_Down) @min(cur + 1, n - 1) else cur -| 1;
                    }
                    ui.changed = true;
                    ui.ev = .none;
                },
                .scroll => ui.ev = .none,
                .none => {},
            };
            if (ui.ev == .press) {
                // A press outside the focused field takes its focus away; the
                // field the press is on takes it back in the same pass.
                ui.focus = null;
            }
        }

        /// Ends the pass: drops the pointer capture on a release nobody took.
        pub fn end(ui: *Self) void {
            if (ui.ev == .release) ui.active = null;
        }

        /// Paints the open menu, which lies over everything (the window's
        /// overlay), and returns its rectangle.
        pub fn overlay(ui: *Self, frame: *Frame) ?[4]i32 {
            if (ui.menu == null) return null;
            const m = &ui.menu.?;
            ui.frame = frame;
            ui.painting = true;
            ui.paintMenu(m);
            return .{ m.rect.x, m.rect.y, m.rect.w, m.rect.h * @as(i32, @intCast(m.items.items.len)) };
        }

        fn closeMenu(ui: *Self) void {
            if (ui.menu) |*m| m.deinit();
            ui.menu = null;
            ui.changed = true;
        }

        /// Whether this pass's event is a left press on `r`; takes it and
        /// captures the pointer for `wid`.
        fn pressOn(ui: *Self, wid: Id, r: Rect) bool {
            const p = switch (ui.ev) {
                .press => |p| p,
                else => return false,
            };
            if (p.button != c.BTN_LEFT or !r.contains(ui.mx, ui.my)) return false;
            ui.ev = .none;
            ui.active = wid;
            ui.press_x = ui.mx;
            ui.press_y = ui.my;
            ui.double_click = ui.last_click_id == wid and p.time -% ui.last_click_time < 400;
            ui.last_click_id = wid;
            ui.last_click_time = p.time;
            ui.changed = true;
            return true;
        }

        /// Whether this pass's event releases the capture `wid` holds; takes
        /// it.
        fn releaseOf(ui: *Self, wid: Id) bool {
            if (ui.ev != .release or ui.active != wid) return false;
            ui.ev = .none;
            ui.active = null;
            ui.changed = true;
            return true;
        }

        // ---- static widgets ----

        pub const LabelOpts = struct {
            font: ?*font.WMFont = null,
            alignment: wings.Alignment = .left,
            color: Rgb = wings.black,
            wrap: bool = false,
            back: ?Rgb = null,
        };

        pub fn label(ui: *Self, r: Rect, s: []const u8, o: LabelOpts) void {
            if (!ui.painting) return;
            const l: wings.Label = .{ .rect = r, .text = s, .font = o.font, .alignment = o.alignment, .text_color = o.color, .wrap = o.wrap, .back = o.back };
            l.paint(&ui.scr, ui.cv());
        }

        /// A groove frame with an optional title, as WPrefs groups options.
        pub fn frameBox(ui: *Self, r: Rect, title: ?[]const u8) void {
            if (!ui.painting) return;
            const f: wings.Frame = .{ .rect = r, .title = title, .font = ui.scr.normal_font };
            f.paint(ui.cv());
        }

        pub fn fill(ui: *Self, r: Rect, col: Rgb) void {
            if (ui.painting) wings.fill(ui.cv(), r.x, r.y, r.w, r.h, col);
        }

        pub fn relief(ui: *Self, r: Rect, rel: wings.Relief) void {
            if (ui.painting) wings.drawRelief(ui.cv(), r.x, r.y, r.w, r.h, rel);
        }

        pub fn text(ui: *Self, f: *font.WMFont, x: i32, y: i32, col: Rgb, s: []const u8) void {
            if (ui.painting) wings.drawString(ui.cv(), f, col, x, y, s);
        }

        pub fn image(ui: *Self, img: *raster.Image, r: Rect) void {
            if (ui.painting) ui.frame.?.image(ui.cv(), img, r.x, r.y, r.w, r.h);
        }

        // ---- buttons ----

        /// A command button. Returns true when it is clicked.
        pub fn button(ui: *Self, wid: Id, r: Rect, label_text: []const u8, enabled: bool) bool {
            var clicked = false;
            if (enabled) {
                _ = ui.pressOn(wid, r);
                if (ui.releaseOf(wid)) clicked = r.contains(ui.mx, ui.my);
                if (ui.active == wid and ui.ev == .motion) ui.changed = true;
            }
            if (ui.painting) {
                var b = wings.Button.command(r, label_text);
                b.enabled = enabled;
                b.pushed = ui.active == wid and r.contains(ui.mx, ui.my);
                b.paint(&ui.scr, ui.cv());
            }
            return clicked;
        }

        /// A switch (check box). Returns true when it changed `on`.
        pub fn checkBox(ui: *Self, wid: Id, r: Rect, label_text: []const u8, on: *bool) bool {
            var changed = false;
            _ = ui.pressOn(wid, r);
            if (ui.releaseOf(wid) and r.contains(ui.mx, ui.my)) {
                on.* = !on.*;
                changed = true;
            }
            if (ui.painting) {
                var b = wings.Button.switchButton(&ui.scr, r, label_text);
                b.selected = on.*;
                b.paint(&ui.scr, ui.cv());
            }
            return changed;
        }

        /// A radio button. Returns true when it is chosen.
        pub fn radio(ui: *Self, wid: Id, r: Rect, label_text: []const u8, on: bool) bool {
            var chosen = false;
            _ = ui.pressOn(wid, r);
            if (ui.releaseOf(wid) and r.contains(ui.mx, ui.my) and !on) chosen = true;
            if (ui.painting) {
                var b = wings.Button.radio(&ui.scr, r, label_text);
                b.selected = on or chosen;
                b.paint(&ui.scr, ui.cv());
            }
            return chosen;
        }

        /// A pop-up button over `items`. Returns true when `selected` changed.
        pub fn popUp(ui: *Self, wid: Id, r: Rect, items: []const []const u8, selected: *usize, enabled: bool) bool {
            var changed = false;
            if (ui.chosen) |ch| if (ch.id == wid) {
                ui.chosen = null;
                if (ch.index < items.len and ch.index != selected.*) {
                    selected.* = ch.index;
                    changed = true;
                }
            };
            if (enabled and items.len > 0 and ui.pressOn(wid, r)) {
                // The menu opens with the selected item over the button.
                const sel = @min(selected.*, items.len - 1);
                var m: Menu = .{
                    .id = wid,
                    .rect = .{ .x = r.x, .y = r.y - @as(i32, @intCast(sel)) * r.h, .w = r.w, .h = r.h },
                    .selected = sel,
                    .highlighted = sel,
                };
                // Keep it inside the window.
                const total = r.h * @as(i32, @intCast(items.len));
                const wh: i32 = if (ui.frame) |f| @intCast(f.cv.height) else 10000;
                if (m.rect.y + total > wh) m.rect.y = wh - total;
                if (m.rect.y < 0) m.rect.y = 0;
                for (items) |s| m.items.append(gpa, gpa.dupe(u8, s) catch "") catch {};
                if (ui.menu) |*old| old.deinit();
                ui.menu = m;
            }
            if (ui.painting) {
                var p: wings.PopUpButton = .{ .rect = r, .enabled = enabled };
                defer p.deinit();
                for (items) |s| p.add(s);
                p.selected = if (items.len > 0) @intCast(@min(selected.*, items.len - 1)) else -1;
                p.paint(&ui.scr, ui.cv());
            }
            return changed;
        }

        fn paintMenu(ui: *Self, m: *Menu) void {
            var p: wings.PopUpButton = .{ .rect = .{ .w = m.rect.w, .h = m.rect.h } };
            defer p.deinit();
            for (m.items.items) |s| p.add(s);
            p.selected = @intCast(m.selected);
            const r: Rect = .{ .x = m.rect.x, .y = m.rect.y, .w = m.rect.w, .h = m.rect.h * @as(i32, @intCast(m.items.items.len)) };
            const s = wings.Sub.begin(ui.cv(), r) catch return;
            defer s.commit();
            p.paintMenu(&ui.scr, s.cv, if (m.highlighted) |h| @intCast(h) else -1);
        }

        // ---- text fields ----

        pub const FieldResult = enum { none, edited, submitted };

        /// A text field. Clicking gives it the keyboard; Return submits.
        pub fn textField(ui: *Self, wid: Id, t: *wings.TextField, r: Rect) FieldResult {
            t.rect = r;
            var result: FieldResult = .none;
            if (ui.pressOn(wid, r)) {
                ui.focus = wid;
                t.press(ui.mx - r.x);
                if (ui.double_click) t.selectClicks(2);
            }
            if (ui.active == wid and ui.ev == .motion) {
                t.drag(ui.mx - r.x);
                ui.changed = true;
            }
            _ = ui.releaseOf(wid);
            t.focused = ui.focus == wid;
            if (t.focused) switch (ui.ev) {
                .key => |k| {
                    if (k.sym == c.XKB_KEY_Return or k.sym == c.XKB_KEY_KP_Enter) {
                        result = .submitted;
                        ui.ev = .none;
                    } else if (k.sym != c.XKB_KEY_Escape and k.sym != c.XKB_KEY_Tab) {
                        const before = t.text.items.len;
                        const before_hash = std.hash.Wyhash.hash(0, t.text.items);
                        switch (t.key(k.sym, .{ .shift = k.mods.shift, .ctrl = k.mods.ctrl }, k.utf8)) {
                            .handled => ui.ev = .none,
                            else => {},
                        }
                        if (t.text.items.len != before or std.hash.Wyhash.hash(0, t.text.items) != before_hash) result = .edited;
                        ui.changed = true;
                    }
                },
                else => {},
            };
            if (ui.painting) t.paint(ui.cv());
            return result;
        }

        // ---- lists ----

        pub const GridShape = struct { cols: usize, rows: usize, visible: usize, scrolls: bool };

        /// How `grid` lays out `count` cells in `r`: room for the scroller
        /// is made only when the rows do not fit.
        pub fn gridShape(r: Rect, count: usize, cell_w: i32, cell_h: i32) GridShape {
            const visible: usize = @intCast(@max(1, @divTrunc(r.h - 4, cell_h)));
            const w = r.w - 4;
            var cols: usize = @intCast(@max(1, @divTrunc(w, cell_w)));
            var rows = std.math.divCeil(usize, count, cols) catch 0;
            const scrolls = rows > visible;
            if (scrolls) {
                cols = @intCast(@max(1, @divTrunc(w - scroller_width - 1, cell_w)));
                rows = std.math.divCeil(usize, count, cols) catch 0;
            }
            return .{ .cols = cols, .rows = rows, .visible = visible, .scrolls = scrolls };
        }

        pub const ListState = struct {
            selected: ?usize = null,
            /// The first row shown.
            top: usize = 0,
        };

        pub const ListResult = struct {
            /// A row was clicked (the selection may be the same as before).
            clicked: bool = false,
            double_clicked: bool = false,
        };

        /// A WMList of `count` rows, each `row_h` high, with a scroller on
        /// the left when they do not fit, as WINGs puts it. `drawRow(ctx, ui,
        /// index, rect, selected)` paints a row's contents on its background.
        pub fn list(ui: *Self, wid: Id, r: Rect, count: usize, row_h: i32, st: *ListState, ctx: anytype, comptime drawRow: anytype) ListResult {
            var res: ListResult = .{};
            const visible: usize = @intCast(@max(1, @divTrunc(r.h - 4, row_h)));
            const scrolls = count > visible;
            const sw: i32 = if (scrolls) scroller_width + 1 else 0;
            const inner: Rect = .{ .x = r.x + 2 + sw, .y = r.y + 2, .w = r.w - 4 - sw, .h = r.h - 4 };
            const max_top = count -| visible;
            if (ui.painting) {
                ui.fill(r, wings.gray);
                wings.drawRelief(ui.cv(), r.x, r.y, r.w, r.h, .sunken);
            }
            if (scrolls) {
                const sr: Rect = .{ .x = r.x + 2, .y = r.y + 2, .w = scroller_width, .h = r.h - 4 };
                ui.scroller(wid +% 1, sr, &st.top, max_top, visible, count);
            }
            if (ui.ev == .scroll and r.contains(ui.mx, ui.my)) {
                const s = ui.ev.scroll * 3;
                st.top = if (s < 0) st.top -| @as(usize, @intCast(-s)) else @min(max_top, st.top + @as(usize, @intCast(s)));
                ui.ev = .none;
                ui.changed = true;
            }
            st.top = @min(st.top, max_top);
            if (ui.pressOn(wid, inner)) {
                const row = st.top + @as(usize, @intCast(@divTrunc(ui.my - inner.y, row_h)));
                if (row < count) {
                    st.selected = row;
                    res.clicked = true;
                    res.double_clicked = ui.double_click;
                }
            }
            _ = ui.releaseOf(wid);
            if (ui.focus == null and ui.ev == .key) {
                // Arrow keys move the selection of the list under the pointer.
                const k = ui.ev.key;
                if (r.contains(ui.mx, ui.my) and count > 0 and (k.sym == c.XKB_KEY_Up or k.sym == c.XKB_KEY_Down)) {
                    const cur = st.selected orelse 0;
                    st.selected = if (k.sym == c.XKB_KEY_Down) @min(cur + 1, count - 1) else cur -| 1;
                    if (st.selected.? < st.top) st.top = st.selected.?;
                    if (st.selected.? >= st.top + visible) st.top = st.selected.? + 1 - visible;
                    res.clicked = true;
                    ui.ev = .none;
                }
            }
            if (ui.painting) {
                var i = st.top;
                while (i < count and i < st.top + visible + 1) : (i += 1) {
                    const y = inner.y + @as(i32, @intCast(i - st.top)) * row_h;
                    if (y >= inner.y + inner.h) break;
                    const rr: Rect = .{ .x = inner.x, .y = y, .w = inner.w, .h = @min(row_h, inner.y + inner.h - y) };
                    const sel = st.selected == i;
                    const s = wings.Sub.begin(ui.cv(), rr) catch continue;
                    const saved = ui.frame.?.cv;
                    ui.frame.?.cv = s.cv;
                    wings.fill(s.cv, 0, 0, rr.w, rr.h, if (sel) wings.white else wings.gray);
                    drawRow(ctx, ui, i, Rect{ .w = rr.w, .h = row_h }, sel);
                    ui.frame.?.cv = saved;
                    s.commit();
                }
            }
            return res;
        }

        /// A grid of `count` cells of at least `cell_w` x `cell_h`, as many
        /// to a row as fit, in a sunken frame that scrolls by rows with a
        /// scroller on the left, as `list` does. `st.top` is the first row
        /// shown and `st.selected` a cell. Only whole rows show; `drawCell(ctx,
        /// ui, index, rect, selected)` paints a cell, which keeps to its rect.
        pub fn grid(ui: *Self, wid: Id, r: Rect, count: usize, cell_w: i32, cell_h: i32, st: *ListState, ctx: anytype, comptime drawCell: anytype) ListResult {
            var res: ListResult = .{};
            const g = gridShape(r, count, cell_w, cell_h);
            const visible = g.visible;
            const sw: i32 = if (g.scrolls) scroller_width + 1 else 0;
            const inner: Rect = .{ .x = r.x + 2 + sw, .y = r.y + 2, .w = r.w - 4 - sw, .h = r.h - 4 };
            const cols: i32 = @intCast(g.cols);
            const pitch = @divTrunc(inner.w, cols);
            const max_top = g.rows -| visible;
            if (ui.painting) {
                ui.fill(r, wings.gray);
                wings.drawRelief(ui.cv(), r.x, r.y, r.w, r.h, .sunken);
            }
            if (g.scrolls) {
                const sr: Rect = .{ .x = r.x + 2, .y = r.y + 2, .w = scroller_width, .h = r.h - 4 };
                ui.scroller(wid +% 1, sr, &st.top, max_top, visible, g.rows);
            }
            if (ui.ev == .scroll and r.contains(ui.mx, ui.my)) {
                const s = ui.ev.scroll;
                st.top = if (s < 0) st.top -| @as(usize, @intCast(-s)) else @min(max_top, st.top + @as(usize, @intCast(s)));
                ui.ev = .none;
                ui.changed = true;
            }
            st.top = @min(st.top, max_top);
            const shown: Rect = .{ .x = inner.x, .y = inner.y, .w = pitch * cols, .h = @as(i32, @intCast(visible)) * cell_h };
            if (ui.pressOn(wid, shown)) {
                const col: usize = @intCast(@divTrunc(ui.mx - inner.x, pitch));
                const i = (st.top + @as(usize, @intCast(@divTrunc(ui.my - inner.y, cell_h)))) * g.cols + col;
                if (i < count) {
                    st.selected = i;
                    res.clicked = true;
                    res.double_clicked = ui.double_click;
                }
            }
            _ = ui.releaseOf(wid);
            if (ui.focus == null and ui.ev == .key and r.contains(ui.mx, ui.my) and count > 0) {
                // Arrow keys move the selection of the grid under the pointer.
                const k = ui.ev.key;
                const cur = st.selected orelse 0;
                const next: ?usize = switch (k.sym) {
                    c.XKB_KEY_Left => cur -| 1,
                    c.XKB_KEY_Right => @min(cur + 1, count - 1),
                    c.XKB_KEY_Up => if (cur >= g.cols) cur - g.cols else cur,
                    c.XKB_KEY_Down => if (cur + g.cols < count) cur + g.cols else cur,
                    else => null,
                };
                if (next) |n| {
                    st.selected = n;
                    const row = n / g.cols;
                    if (row < st.top) st.top = row;
                    if (row >= st.top + visible) st.top = row + 1 - visible;
                    res.clicked = true;
                    ui.ev = .none;
                }
            }
            if (ui.painting) {
                var i = st.top * g.cols;
                while (i < count and i < (st.top + visible) * g.cols) : (i += 1) {
                    const row: i32 = @intCast(i / g.cols - st.top);
                    const col: i32 = @intCast(i % g.cols);
                    const cr: Rect = .{ .x = inner.x + col * pitch, .y = inner.y + row * cell_h, .w = pitch, .h = cell_h };
                    const sel = st.selected == i;
                    if (sel) ui.fill(cr, wings.white);
                    drawCell(ctx, ui, i, cr, sel);
                }
            }
            return res;
        }


        /// A vertical WMScroller: the knob shows `visible` of `total` rows,
        /// starting at `top` (0 to `max_top`). Clicking the trough pages,
        /// dragging the knob scrolls; the arrows sit at the bottom, as in
        /// WINGs' default.
        pub fn scroller(ui: *Self, wid: Id, r: Rect, top: *usize, max_top: usize, visible: usize, total: usize) void {
            const p = scrollerParts(r, true, @intCast(top.*), @intCast(visible), @intCast(total));
            if (ui.pressOn(wid +% 2, p.less)) top.* -|= 1;
            if (ui.pressOn(wid +% 3, p.more)) top.* = @min(max_top, top.* + 1);
            if (p.knob) |knob| {
                const span = p.trough.h - 2 - knob.h;
                if (ui.pressOn(wid, knob)) ui.press_y = ui.my - knob.y;
                if (ui.pressOn(wid +% 4, p.trough)) {
                    top.* = if (ui.my < knob.y) top.* -| visible else @min(max_top, top.* + visible);
                }
                if (ui.active == wid and ui.ev == .motion and span > 0) {
                    const pos = std.math.clamp(ui.my - ui.press_y - p.trough.y - 1, 0, span);
                    top.* = @intCast(@divTrunc(pos * @as(i32, @intCast(max_top)) + @divTrunc(span, 2), span));
                    ui.changed = true;
                }
            }
            inline for (.{ wid, wid +% 2, wid +% 3, wid +% 4 }) |w| _ = ui.releaseOf(w);
            if (ui.painting) paintScroller(ui.cv(), r, true, @intCast(top.*), @intCast(visible), @intCast(total));
        }

        // ---- sliders ----

        /// A horizontal WMSlider from `min` to `max`. Returns true while
        /// `value` changes; `releasedChange` tells whether a drag just ended.
        pub fn slider(ui: *Self, wid: Id, r: Rect, value: *f32, min: f32, max: f32) bool {
            const knob_w: i32 = 20;
            const span = r.w - 4 - knob_w;
            var changed = false;
            if (ui.pressOn(wid, r)) {
                changed = ui.slideTo(r, span, knob_w, value, min, max);
            }
            if (ui.active == wid and ui.ev == .motion) changed = ui.slideTo(r, span, knob_w, value, min, max);
            if (ui.ev == .scroll and r.contains(ui.mx, ui.my)) {
                const step = (max - min) / 50;
                value.* = std.math.clamp(value.* - @as(f32, @floatFromInt(ui.ev.scroll)) * step, min, max);
                ui.ev = .none;
                changed = true;
            }
            if (changed) ui.changed = true;
            if (ui.painting) {
                const cvs = ui.cv();
                wings.fill(cvs, r.x, r.y, r.w, r.h, wings.dark_gray);
                wings.drawRelief(cvs, r.x, r.y, r.w, r.h, .sunken);
                const t = if (max > min) (value.* - min) / (max - min) else 0;
                const kx = r.x + 2 + @as(i32, @intFromFloat(@round(t * @as(f32, @floatFromInt(span)))));
                wings.fill(cvs, kx, r.y + 2, knob_w, r.h - 4, wings.gray);
                wings.drawRelief(cvs, kx, r.y + 2, knob_w, r.h - 4, .raised);
                wings.line(cvs, kx + @divTrunc(knob_w, 2) - 1, r.y + 4, kx + @divTrunc(knob_w, 2) - 1, r.y + r.h - 6, wings.dark_gray);
                wings.line(cvs, kx + @divTrunc(knob_w, 2), r.y + 4, kx + @divTrunc(knob_w, 2), r.y + r.h - 6, wings.white);
            }
            return changed;
        }

        /// A slider for a setting: returns true when `value` should be saved,
        /// when a drag ends or the wheel turns it, not on every step of a drag.
        pub fn settingSlider(ui: *Self, wid: Id, r: Rect, value: *f32, min: f32, max: f32) bool {
            const ends = ui.dragEnds(wid);
            const moved = ui.slider(wid, r, value, min, max);
            return ends or (moved and ui.active != wid);
        }

        /// Whether `wid`'s drag ended in this pass. Call before the widget.
        pub fn dragEnds(ui: *const Self, wid: Id) bool {
            return ui.ev == .release and ui.active == wid;
        }

        fn slideTo(ui: *Self, r: Rect, span: i32, knob_w: i32, value: *f32, min: f32, max: f32) bool {
            const pos = std.math.clamp(ui.mx - r.x - 2 - @divTrunc(knob_w, 2), 0, span);
            const v = min + (max - min) * @as(f32, @floatFromInt(pos)) / @as(f32, @floatFromInt(@max(span, 1)));
            if (v == value.*) return false;
            value.* = v;
            return true;
        }

        // ---- colour wells ----

        /// A WMColorWell: a raised button with the colour in a sunken box,
        /// drawn pushed while `selected`. Returns true when clicked.
        pub fn colorWell(ui: *Self, wid: Id, r: Rect, col: Rgb, selected: bool) bool {
            _ = ui.pressOn(wid, r);
            const clicked = ui.releaseOf(wid) and r.contains(ui.mx, ui.my);
            if (ui.painting) {
                const cvs = ui.cv();
                wings.fill(cvs, r.x, r.y, r.w, r.h, if (selected) wings.white else wings.gray);
                wings.drawRelief(cvs, r.x, r.y, r.w, r.h, if (selected) .pushed else .raised);
                const inset: i32 = 6;
                wings.fill(cvs, r.x + inset, r.y + inset, r.w - 2 * inset, r.h - 2 * inset, col);
                wings.drawRelief(cvs, r.x + inset - 2, r.y + inset - 2, r.w - 2 * inset + 4, r.h - 2 * inset + 4, .sunken);
            }
            return clicked;
        }

        /// A press on `r` that a page handles itself (such as the display
        /// arrangement): returns the press position, and captures the pointer
        /// for `wid` until the release.
        pub fn pressIn(ui: *Self, wid: Id, r: Rect) ?[2]i32 {
            if (!ui.pressOn(wid, r)) return null;
            return .{ ui.mx, ui.my };
        }

        /// Whether `wid` holds the pointer and it moved in this pass.
        pub fn dragging(ui: *const Self, wid: Id) bool {
            return ui.active == wid and ui.ev == .motion;
        }

        /// Whether `wid`'s capture ends in this pass; takes the release.
        pub fn released(ui: *Self, wid: Id) bool {
            return ui.releaseOf(wid);
        }
    };
}

/// The width of a vertical scroller, and the height of a horizontal one.
pub const scroller_width = 18;

pub const ScrollerParts = struct { trough: Rect, knob: ?Rect, less: Rect, more: Rect };

/// A WINGs scroller's parts in `r` when it shows `visible` of `total`
/// from `pos`: the trough, the knob (none when all of it shows) and the
/// two arrows at the end, as WINGs puts them.
pub fn scrollerParts(r: Rect, vertical: bool, pos: i32, visible: i32, total: i32) ScrollerParts {
    const a = scroller_width - 2;
    var p: ScrollerParts = undefined;
    if (vertical) {
        p.trough = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h - 2 * a };
        p.less = .{ .x = r.x + 1, .y = r.y + r.h - 2 * a, .w = r.w - 2, .h = a };
        p.more = .{ .x = r.x + 1, .y = r.y + r.h - a, .w = r.w - 2, .h = a };
    } else {
        p.trough = .{ .x = r.x, .y = r.y, .w = r.w - 2 * a, .h = r.h };
        p.less = .{ .x = r.x + r.w - 2 * a, .y = r.y + 1, .w = a, .h = r.h - 2 };
        p.more = .{ .x = r.x + r.w - a, .y = r.y + 1, .w = a, .h = r.h - 2 };
    }
    p.knob = null;
    if (total > visible and visible > 0) {
        const len = (if (vertical) p.trough.h else p.trough.w) - 2;
        const kl = @max(a, @divTrunc(len * visible, total));
        const span = len - kl;
        const off = @divTrunc(span * std.math.clamp(pos, 0, total - visible), total - visible);
        p.knob = if (vertical)
            .{ .x = r.x + 1, .y = p.trough.y + 1 + off, .w = r.w - 2, .h = kl }
        else
            .{ .x = p.trough.x + 1 + off, .y = r.y + 1, .w = kl, .h = r.h - 2 };
    }
    return p;
}

/// Paints the scroller `scrollerParts` lays out; its arrows are grayed
/// when there is nothing to scroll.
pub fn paintScroller(cv: font.Canvas, r: Rect, vertical: bool, pos: i32, visible: i32, total: i32) void {
    const p = scrollerParts(r, vertical, pos, visible, total);
    wings.fill(cv, r.x, r.y, r.w, r.h, wings.dark_gray);
    if (p.knob) |k| {
        wings.fill(cv, k.x, k.y, k.w, k.h, wings.gray);
        wings.drawRelief(cv, k.x, k.y, k.w, k.h, .raised);
        // The dimple in the knob's middle.
        const dx = k.x + @divTrunc(k.w, 2) - 3;
        const dy = k.y + @divTrunc(k.h, 2) - 3;
        wings.drawRelief(cv, dx, dy, 6, 6, .sunken);
    }
    inline for (.{ p.less, p.more }, .{ true, false }) |ar, less| {
        wings.fill(cv, ar.x, ar.y, ar.w, ar.h, wings.gray);
        wings.drawRelief(cv, ar.x, ar.y, ar.w, ar.h, .raised);
        const cx = ar.x + @divTrunc(ar.w, 2);
        const cy = ar.y + @divTrunc(ar.h, 2);
        const col = if (p.knob != null) wings.black else wings.dark_gray;
        var i: i32 = 0;
        while (i < 4) : (i += 1) {
            if (vertical) {
                const y = if (less) cy - 2 + i else cy + 1 - i;
                wings.fill(cv, cx - i, y, 2 * i + 1, 1, col);
            } else {
                const x = if (less) cx - 2 + i else cx + 1 - i;
                wings.fill(cv, x, cy - i, 1, 2 * i + 1, col);
            }
        }
    }
}

/// `s`, or as much of it as fits in `w` followed by an ellipsis.
pub fn fit(f: *font.WMFont, s: []const u8, w: i32, buf: *[256]u8) []const u8 {
    if (wings.textWidth(f, s) <= w) return s;
    var n = @min(s.len, buf.len - 3);
    while (n > 0) : (n -= 1) {
        // Cut only between UTF-8 characters.
        if (n < s.len and s[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], s[0..n]);
        @memcpy(buf[n..][0..3], "\u{2026}");
        if (wings.textWidth(f, buf[0 .. n + 3]) <= w) return buf[0 .. n + 3];
    }
    return "";
}

test "the widgets compile on a window frame" {
    const Frame = struct {
        cv: font.Canvas,
        pub fn image(_: *@This(), _: font.Canvas, _: *raster.Image, _: i32, _: i32, _: i32, _: i32) void {}
    };
    std.testing.refAllDecls(Ui(Frame));
}
