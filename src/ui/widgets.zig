//! The widgets WayStep's client programs (the control centre, the file
//! manager) are built from, drawn with the WINGs port in wings.zig and run
//! immediate mode: a window calls `button`, `popUp`, `list` and the rest
//! on every pass, each call handles the event of the pass and paints, and
//! the caller keeps the values in its own fields.
//!
//! Each input event runs one pass that only handles it (nothing is
//! painted), then the window paints with a second pass. Widgets that
//! capture the pointer (a pushed button, a dragged slider) are named by
//! an `Id`.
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

        /// For the open menu's items.
        gpa: Allocator,
        fonts: wings.Fonts,
        /// Bold system fonts for titles: the page title and the sidebar.
        title_font: *font.WMFont,
        small_font: *font.WMFont,

        /// The pass: its event (`.none` once a widget took it), whether it
        /// paints, and where.
        event: Event = .none,
        painting: bool = false,
        frame: ?*Frame = null,
        /// Where the pointer is.
        pointer: Point = .{ .x = -1, .y = -1 },

        /// The widget that has the pointer captured since a press, if any,
        /// and where the press was.
        active: ?Id = null,
        press: Point = .{},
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

            fn deinit(m: *Menu, gpa: Allocator) void {
                for (m.items.items) |s| gpa.free(s);
                m.items.deinit(gpa);
            }

            fn itemRect(m: *const Menu, i: usize) Rect {
                return .{ .x = m.rect.x, .y = m.rect.y + @as(i32, @intCast(i)) * m.rect.h, .w = m.rect.w, .h = m.rect.h };
            }

            fn itemAt(m: *const Menu, p: Point) ?usize {
                for (0..m.items.items.len) |i| if (m.itemRect(i).contains(p)) return i;
                return null;
            }
        };

        /// A Ui with its own fonts: the system font, a title six pixels
        /// larger and small print two pixels smaller (18 and 10 at
        /// WINGs' default 12), so all of them follow the system font's
        /// size.
        pub fn init(gpa: Allocator, lib: *font.Library, config: wings.FontConfig) !Self {
            var fonts = try wings.Fonts.init(lib, config);
            errdefer fonts.deinit();
            const size = config.default_font_size;
            const title_font = try fonts.boldOfSize(size + 6);
            errdefer title_font.release();
            return .{
                .gpa = gpa,
                .fonts = fonts,
                .title_font = title_font,
                .small_font = try fonts.ofSize(@max(9, size - 2)),
            };
        }

        pub fn deinit(ui: *Self) void {
            if (ui.menu) |*m| m.deinit(ui.gpa);
            ui.fonts.deinit();
            ui.title_font.release();
            ui.small_font.release();
            ui.* = undefined;
        }

        /// Changes the fonts to `config`'s, as `init` makes them, keeping
        /// the rest. The old fonts are released: text fields made with
        /// them need `fonts.normal` again (see `TextField.setFont`).
        pub fn setFonts(ui: *Self, lib: *font.Library, config: wings.FontConfig) !void {
            const new = try init(ui.gpa, lib, config);
            ui.fonts.deinit();
            ui.title_font.release();
            ui.small_font.release();
            ui.fonts = new.fonts;
            ui.title_font = new.title_font;
            ui.small_font = new.small_font;
        }

        // ---- sizes from the fonts ----
        //
        // As GTK and Qt size widgets by their text: each is the size the
        // pages were laid out with for a 15-pixel font (10 points), and
        // larger for a larger one.

        /// A line of text in the system font.
        pub fn lineHeight(ui: *const Self) i32 {
            return @max(16, fontHeight(ui.fonts.normal) + 1);
        }

        /// A line of small print.
        pub fn smallHeight(ui: *const Self) i32 {
            return @max(14, fontHeight(ui.small_font) + 1);
        }

        /// A list row, check box or radio button.
        pub fn rowHeight(ui: *const Self) i32 {
            return @max(20, fontHeight(ui.fonts.normal) + 5);
        }

        /// A text field or pop-up button.
        pub fn fieldHeight(ui: *const Self) i32 {
            return @max(22, fontHeight(ui.fonts.normal) + 7);
        }

        /// A command button.
        pub fn buttonHeight(ui: *const Self) i32 {
            return @max(24, fontHeight(ui.fonts.normal) + 9);
        }

        /// From a `frameBox`'s top to its first row, below its title.
        pub fn frameTop(ui: *const Self) i32 {
            return @max(22, fontHeight(ui.fonts.bold) + 7);
        }

        /// `s`'s width in `f`, else the system font.
        pub fn textWidth(ui: *const Self, f: ?*font.WMFont, s: []const u8) i32 {
            return wings.textWidth(f orelse ui.fonts.normal, s);
        }

        /// The width of a `label` showing `s` in `f`, else the system
        /// font: its text and the 4 pixels a label leaves on each side.
        pub fn labelWidth(ui: *const Self, f: ?*font.WMFont, s: []const u8) i32 {
            return ui.textWidth(f, s) + 8;
        }

        /// The widest `label` of `labels` in the system font: a column of
        /// labels before their controls.
        pub fn labelsWidth(ui: *const Self, labels: []const []const u8) i32 {
            var w: i32 = 0;
            for (labels) |s| w = @max(w, ui.labelWidth(null, s));
            return w;
        }

        /// A check box or radio button's width with its label: the
        /// 16-pixel slot the mark is drawn in, 5 after it, and the 4 a
        /// label leaves on each side of its text.
        pub fn checkWidth(ui: *const Self, label_text: []const u8) i32 {
            return 16 + 5 + 8 + ui.textWidth(null, label_text);
        }

        /// A command button's width for its label, at least `min`.
        pub fn buttonWidth(ui: *const Self, label_text: []const u8, min: i32) i32 {
            return @max(min, ui.textWidth(null, label_text) + 24);
        }

        /// A pop-up button's width for its widest item, at least `min`:
        /// the text starts 6 pixels in and is clipped 2 pixels before the
        /// arrow.
        pub fn popUpWidth(ui: *const Self, items: []const []const u8, min: i32) i32 {
            var w = min;
            for (items) |s| w = @max(w, 6 + ui.textWidth(null, s) + 4 + wings.PopUpButton.arrow_width + 2);
            return w;
        }

        /// The height a wrapping `label` `w` wide needs for `s` in `f`,
        /// else the system font.
        pub fn wrapHeight(ui: *const Self, f: ?*font.WMFont, w: i32, s: []const u8) i32 {
            return wings.textHeight(f orelse ui.fonts.normal, s, w - 8, true);
        }

        fn fontHeight(f: *font.WMFont) i32 {
            return @intCast(f.height);
        }


        pub fn cv(ui: *const Self) font.Canvas {
            return ui.frame.?.cv;
        }

        pub fn hover(ui: *const Self, r: Rect) bool {
            return r.contains(ui.pointer);
        }

        /// Starts a pass for `event` at the pointer. The open menu takes
        /// pointer events first.
        pub fn begin(ui: *Self, event: Event, frame: ?*Frame) void {
            ui.event = event;
            ui.frame = frame;
            ui.painting = frame != null;
            ui.double_click = false;
            if (ui.menu) |*m| switch (event) {
                .motion => {
                    const h = m.itemAt(ui.pointer);
                    if (h != m.highlighted) ui.changed = true;
                    m.highlighted = h;
                    ui.event = .none;
                },
                .press => {
                    if (m.itemAt(ui.pointer)) |i| {
                        ui.chosen = .{ .id = m.id, .index = i };
                    }
                    ui.closeMenu();
                    ui.event = .none;
                },
                .release => {
                    if (m.itemAt(ui.pointer)) |i| {
                        ui.chosen = .{ .id = m.id, .index = i };
                        ui.closeMenu();
                    } else if (m.dragging and !m.rect.contains(ui.pointer)) {
                        // Released off the menu after pressing the button:
                        // the menu stays open for a click, as WINGs does when
                        // the release is on the button itself.
                        m.dragging = false;
                    }
                    if (ui.menu) |*mm| mm.dragging = false;
                    ui.active = null;
                    ui.event = .none;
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
                    ui.event = .none;
                },
                .scroll => ui.event = .none,
                .none => {},
            };
            if (ui.event == .press) {
                // A press outside the focused field takes its focus away; the
                // field the press is on takes it back in the same pass.
                ui.focus = null;
            }
        }

        /// Ends the pass: drops the pointer capture on a release nobody took.
        pub fn end(ui: *Self) void {
            if (ui.event == .release) ui.active = null;
        }

        /// Paints the open menu, which lies over everything (the window's
        /// overlay), and returns its rectangle.
        pub fn overlay(ui: *Self, frame: *Frame) ?Rect {
            if (ui.menu == null) return null;
            const m = &ui.menu.?;
            ui.frame = frame;
            ui.painting = true;
            ui.paintMenu(m);
            return .{ .x = m.rect.x, .y = m.rect.y, .w = m.rect.w, .h = m.rect.h * @as(i32, @intCast(m.items.items.len)) };
        }

        fn closeMenu(ui: *Self) void {
            if (ui.menu) |*m| m.deinit(ui.gpa);
            ui.menu = null;
            ui.changed = true;
        }

        /// Whether this pass's event is a left press on `r`; takes it and
        /// captures the pointer for `id`.
        fn pressOn(ui: *Self, id: Id, r: Rect) bool {
            const p = switch (ui.event) {
                .press => |p| p,
                else => return false,
            };
            if (p.button != c.BTN_LEFT or !r.contains(ui.pointer)) return false;
            ui.event = .none;
            ui.active = id;
            ui.press = ui.pointer;
            ui.double_click = ui.last_click_id == id and p.time -% ui.last_click_time < 400;
            ui.last_click_id = id;
            ui.last_click_time = p.time;
            ui.changed = true;
            return true;
        }

        /// Whether this pass's event releases the capture `id` holds; takes
        /// it.
        fn releaseOf(ui: *Self, id: Id) bool {
            if (ui.event != .release or ui.active != id) return false;
            ui.event = .none;
            ui.active = null;
            ui.changed = true;
            return true;
        }

        // ---- static widgets ----

        pub const LabelOpts = look.LabelOptions;

        pub fn label(ui: *Self, r: Rect, s: []const u8, o: LabelOpts) void {
            if (!ui.painting) return;
            look.label(ui.cv(), &ui.fonts, r, s, o);
        }

        /// A groove frame with an optional title, as WPrefs groups options.
        pub fn frameBox(ui: *Self, r: Rect, title: ?[]const u8) void {
            if (!ui.painting) return;
            look.frame(ui.cv(), &ui.fonts, r, title);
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
        pub fn button(ui: *Self, id: Id, r: Rect, label_text: []const u8, enabled: bool) bool {
            var clicked = false;
            if (enabled) {
                _ = ui.pressOn(id, r);
                if (ui.releaseOf(id)) clicked = r.contains(ui.pointer);
                if (ui.active == id and ui.event == .motion) ui.changed = true;
            }
            if (ui.painting) {
                look.button(ui.cv(), &ui.fonts, r, .{ .enabled = enabled, .pressed = ui.active == id and r.contains(ui.pointer) }, label_text);
            }
            return clicked;
        }

        /// A switch (check box). Returns true when it changed `on`.
        pub fn checkBox(ui: *Self, id: Id, r: Rect, label_text: []const u8, on: *bool) bool {
            var changed = false;
            _ = ui.pressOn(id, r);
            if (ui.releaseOf(id) and r.contains(ui.pointer)) {
                on.* = !on.*;
                changed = true;
            }
            if (ui.painting) {
                look.checkBox(ui.cv(), &ui.fonts, r, .{ .on = on.* }, label_text);
            }
            return changed;
        }

        /// A radio button. Returns true when it is chosen.
        pub fn radio(ui: *Self, id: Id, r: Rect, label_text: []const u8, on: bool) bool {
            var chosen = false;
            _ = ui.pressOn(id, r);
            if (ui.releaseOf(id) and r.contains(ui.pointer) and !on) chosen = true;
            if (ui.painting) {
                look.radio(ui.cv(), &ui.fonts, r, .{ .on = on or chosen }, label_text);
            }
            return chosen;
        }

        /// A pop-up button over `items`. Returns true when `selected` changed.
        pub fn popUp(ui: *Self, id: Id, r: Rect, items: []const []const u8, selected: *usize, enabled: bool) Allocator.Error!bool {
            var changed = false;
            if (ui.chosen) |ch| if (ch.id == id) {
                ui.chosen = null;
                if (ch.index < items.len and ch.index != selected.*) {
                    selected.* = ch.index;
                    changed = true;
                }
            };
            if (enabled and items.len > 0 and ui.pressOn(id, r)) {
                // The menu opens with the selected item over the button.
                const sel = @min(selected.*, items.len - 1);
                var m: Menu = .{
                    .id = id,
                    .rect = .{ .x = r.x, .y = r.y - @as(i32, @intCast(sel)) * r.h, .w = r.w, .h = r.h },
                    .selected = sel,
                    .highlighted = sel,
                };
                // Keep it inside the window.
                const total = r.h * @as(i32, @intCast(items.len));
                const wh: i32 = if (ui.frame) |f| @intCast(f.cv.height) else 10000;
                if (m.rect.y + total > wh) m.rect.y = wh - total;
                if (m.rect.y < 0) m.rect.y = 0;
                errdefer m.deinit(ui.gpa);
                try m.items.ensureTotalCapacity(ui.gpa, items.len);
                for (items) |s| m.items.appendAssumeCapacity(try ui.gpa.dupe(u8, s));
                if (ui.menu) |*old| old.deinit(ui.gpa);
                ui.menu = m;
            }
            if (ui.painting) {
                const choice = if (items.len > 0) items[@min(selected.*, items.len - 1)] else null;
                look.popUp(ui.cv(), &ui.fonts, r, .{ .enabled = enabled }, choice);
            }
            return changed;
        }

        fn paintMenu(ui: *Self, m: *Menu) void {
            const r: Rect = .{ .x = m.rect.x, .y = m.rect.y, .w = m.rect.w, .h = m.rect.h * @as(i32, @intCast(m.items.items.len)) };
            look.popUpMenu(ui.cv().view(r.x, r.y, r.w, r.h), &ui.fonts, m.rect.w, m.rect.h, m.items.items, m.selected, m.highlighted);
        }

        // ---- text fields ----

        pub const FieldResult = enum { none, edited, submitted };

        /// A text field. Clicking gives it the keyboard; Return submits.
        pub fn textField(ui: *Self, id: Id, t: *wings.TextField, r: Rect) Allocator.Error!FieldResult {
            t.rect = r;
            var result: FieldResult = .none;
            if (ui.pressOn(id, r)) {
                ui.focus = id;
                t.press(ui.pointer.x - r.x);
                if (ui.double_click) t.selectClicks(2);
            }
            if (ui.active == id and ui.event == .motion) {
                t.drag(ui.pointer.x - r.x);
                ui.changed = true;
            }
            _ = ui.releaseOf(id);
            const focused = ui.focus == id;
            if (focused) switch (ui.event) {
                .key => |k| {
                    if (k.sym == c.XKB_KEY_Return or k.sym == c.XKB_KEY_KP_Enter) {
                        result = .submitted;
                        ui.event = .none;
                    } else if (k.sym != c.XKB_KEY_Escape and k.sym != c.XKB_KEY_Tab) {
                        const before = t.text.items.len;
                        const before_hash = std.hash.Wyhash.hash(0, t.text.items);
                        switch (try t.key(ui.gpa, k.sym, .{ .shift = k.mods.shift, .ctrl = k.mods.ctrl }, k.utf8)) {
                            .handled => ui.event = .none,
                            else => {},
                        }
                        if (t.text.items.len != before or std.hash.Wyhash.hash(0, t.text.items) != before_hash) result = .edited;
                        ui.changed = true;
                    }
                },
                else => {},
            };
            if (ui.painting) look.textField(ui.cv(), t, .{ .focused = focused });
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
                cols = @intCast(@max(1, @divTrunc(w - scroller_width + 1, cell_w)));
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
        pub fn list(ui: *Self, id: Id, r: Rect, count: usize, row_h: i32, st: *ListState, ctx: anytype, comptime drawRow: anytype) Allocator.Error!ListResult {
            var res: ListResult = .{};
            const visible: usize = @intCast(@max(1, @divTrunc(r.h - 4, row_h)));
            const scrolls = count > visible;
            const sw: i32 = if (scrolls) scroller_width - 1 else 0;
            const inner = r.inset(2).cutLeft(sw);
            const max_top = count -| visible;
            if (ui.painting) {
                ui.fill(r, wings.white);
                wings.well(ui.cv(), r.x, r.y, r.w, r.h, false);
            }
            if (scrolls) {
                // On the list's outline, sharing it.
                const sr: Rect = .{ .x = r.x, .y = r.y, .w = scroller_width, .h = r.h };
                ui.scroller(id.child(.scroller), sr, &st.top, max_top, visible, count);
            }
            if (ui.event == .scroll and r.contains(ui.pointer)) {
                const s = ui.event.scroll * 3;
                st.top = if (s < 0) st.top -| @as(usize, @intCast(-s)) else @min(max_top, st.top + @as(usize, @intCast(s)));
                ui.event = .none;
                ui.changed = true;
            }
            st.top = @min(st.top, max_top);
            if (ui.pressOn(id, inner)) {
                const row = st.top + @as(usize, @intCast(@divTrunc(ui.pointer.y - inner.y, row_h)));
                if (row < count) {
                    st.selected = row;
                    res.clicked = true;
                    res.double_clicked = ui.double_click;
                }
            }
            _ = ui.releaseOf(id);
            if (ui.focus == null and ui.event == .key) {
                // Arrow keys move the selection of the list under the pointer.
                const k = ui.event.key;
                if (r.contains(ui.pointer) and count > 0 and (k.sym == c.XKB_KEY_Up or k.sym == c.XKB_KEY_Down)) {
                    const cur = st.selected orelse 0;
                    st.selected = if (k.sym == c.XKB_KEY_Down) @min(cur + 1, count - 1) else cur -| 1;
                    if (st.selected.? < st.top) st.top = st.selected.?;
                    if (st.selected.? >= st.top + visible) st.top = st.selected.? + 1 - visible;
                    res.clicked = true;
                    ui.event = .none;
                }
            }
            if (ui.painting) {
                var i = st.top;
                while (i < count and i < st.top + visible + 1) : (i += 1) {
                    const y = inner.y + @as(i32, @intCast(i - st.top)) * row_h;
                    if (y >= inner.y + inner.h) break;
                    const rr: Rect = .{ .x = inner.x, .y = y, .w = inner.w, .h = @min(row_h, inner.y + inner.h - y) };
                    const sel = st.selected == i;
                    // A copy, not a view: the frame's `image` may set the
                    // row's pixels itself, unaware of a view's origin.
                    const s = try wings.Sub.begin(ui.gpa, ui.cv(), rr);
                    const saved = ui.frame.?.cv;
                    ui.frame.?.cv = s.cv;
                    wings.fill(s.cv, 0, 0, rr.w, rr.h, if (sel) wings.selection_back else wings.white);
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
        pub fn grid(ui: *Self, id: Id, r: Rect, count: usize, cell_w: i32, cell_h: i32, st: *ListState, ctx: anytype, comptime drawCell: anytype) ListResult {
            var res: ListResult = .{};
            const g = gridShape(r, count, cell_w, cell_h);
            const visible = g.visible;
            const sw: i32 = if (g.scrolls) scroller_width - 1 else 0;
            const inner = r.inset(2).cutLeft(sw);
            const cols: i32 = @intCast(g.cols);
            const pitch = @divTrunc(inner.w, cols);
            const max_top = g.rows -| visible;
            if (ui.painting) {
                ui.fill(r, wings.white);
                wings.well(ui.cv(), r.x, r.y, r.w, r.h, false);
            }
            if (g.scrolls) {
                // On the list's outline, sharing it.
                const sr: Rect = .{ .x = r.x, .y = r.y, .w = scroller_width, .h = r.h };
                ui.scroller(id.child(.scroller), sr, &st.top, max_top, visible, g.rows);
            }
            if (ui.event == .scroll and r.contains(ui.pointer)) {
                const s = ui.event.scroll;
                st.top = if (s < 0) st.top -| @as(usize, @intCast(-s)) else @min(max_top, st.top + @as(usize, @intCast(s)));
                ui.event = .none;
                ui.changed = true;
            }
            st.top = @min(st.top, max_top);
            const shown: Rect = .{ .x = inner.x, .y = inner.y, .w = pitch * cols, .h = @as(i32, @intCast(visible)) * cell_h };
            if (ui.pressOn(id, shown)) {
                const col: usize = @intCast(@divTrunc(ui.pointer.x - inner.x, pitch));
                const i = (st.top + @as(usize, @intCast(@divTrunc(ui.pointer.y - inner.y, cell_h)))) * g.cols + col;
                if (i < count) {
                    st.selected = i;
                    res.clicked = true;
                    res.double_clicked = ui.double_click;
                }
            }
            _ = ui.releaseOf(id);
            if (ui.focus == null and ui.event == .key and r.contains(ui.pointer) and count > 0) {
                // Arrow keys move the selection of the grid under the pointer.
                const k = ui.event.key;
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
                    ui.event = .none;
                }
            }
            if (ui.painting) {
                var i = st.top * g.cols;
                while (i < count and i < (st.top + visible) * g.cols) : (i += 1) {
                    const row: i32 = @intCast(i / g.cols - st.top);
                    const col: i32 = @intCast(i % g.cols);
                    const cr: Rect = .{ .x = inner.x + col * pitch, .y = inner.y + row * cell_h, .w = pitch, .h = cell_h };
                    const sel = st.selected == i;
                    if (sel) ui.fill(cr, wings.selection_back);
                    drawCell(ctx, ui, i, cr, sel);
                }
            }
            return res;
        }

        /// A vertical scroller: the knob shows `visible` of `total` rows,
        /// starting at `top` (0 to `max_top`). Clicking the trough pages,
        /// dragging the knob scrolls, and an arrow at each end steps.
        pub fn scroller(ui: *Self, id: Id, r: Rect, top: *usize, max_top: usize, visible: usize, total: usize) void {
            const p = scrollerParts(r, .vertical, @intCast(top.*), @intCast(visible), @intCast(total));
            if (ui.pressOn(id.child(.less), p.less)) top.* -|= 1;
            if (ui.pressOn(id.child(.more), p.more)) top.* = @min(max_top, top.* + 1);
            if (p.knob) |knob| {
                const span = p.trough.h - knob.h;
                if (ui.pressOn(id, knob)) ui.press.y = ui.pointer.y - knob.y;
                if (ui.pressOn(id.child(.trough), p.trough)) {
                    top.* = if (ui.pointer.y < knob.y) top.* -| visible else @min(max_top, top.* + visible);
                }
                if (ui.active == id and ui.event == .motion and span > 0) {
                    const pos = std.math.clamp(ui.pointer.y - ui.press.y - p.trough.y, 0, span);
                    top.* = @intCast(@divTrunc(pos * @as(i32, @intCast(max_top)) + @divTrunc(span, 2), span));
                    ui.changed = true;
                }
            }
            inline for (.{ id, id.child(.less), id.child(.more), id.child(.trough) }) |part| _ = ui.releaseOf(part);
            if (ui.painting) {
                const held: ScrollerArrow = if (ui.active == id.child(.less) and p.less.contains(ui.pointer))
                    .less
                else if (ui.active == id.child(.more) and p.more.contains(ui.pointer))
                    .more
                else
                    .none;
                paintScroller(ui.cv(), r, .vertical, @intCast(top.*), @intCast(visible), @intCast(total), held);
            }
        }

        // ---- sliders ----

        /// A horizontal slider from `min` to `max`, as Haiku draws one: a
        /// slim track filled up to the thumb, with tick marks under it.
        /// Returns true while `value` changes; `dragEnds` tells whether a
        /// drag just ended.
        pub fn slider(ui: *Self, id: Id, r: Rect, value: *f32, min: f32, max: f32) bool {
            const knob_w: i32 = 12;
            const span = r.w - 4 - knob_w;
            var changed = false;
            if (ui.pressOn(id, r)) {
                changed = ui.slideTo(r, span, knob_w, value, min, max);
            }
            if (ui.active == id and ui.event == .motion) changed = ui.slideTo(r, span, knob_w, value, min, max);
            if (ui.event == .scroll and r.contains(ui.pointer)) {
                const step = (max - min) / 50;
                value.* = std.math.clamp(value.* - @as(f32, @floatFromInt(ui.event.scroll)) * step, min, max);
                ui.event = .none;
                changed = true;
            }
            if (changed) ui.changed = true;
            if (ui.painting) {
                const cvs = ui.cv();
                const t = if (max > min) (value.* - min) / (max - min) else 0;
                const kx = r.x + 2 + @as(i32, @intFromFloat(@round(t * @as(f32, @floatFromInt(span)))));
                // The thumb and track leave room for the ticks below them.
                const tick_h: i32 = 4;
                const body_h = r.h - tick_h;
                const ty = r.y + @divTrunc(body_h - track_h, 2);
                const mid = kx + @divTrunc(knob_w, 2);
                wings.gradient(cvs, r.x + 1, ty + 1, mid - r.x - 1, track_h - 2, wings.accent_top, wings.accent_bottom, .vertical);
                wings.gradient(cvs, mid, ty + 1, r.x + r.w - 1 - mid, track_h - 2, .gray(0xf4), wings.white, .vertical);
                wings.rectangle(cvs, r.x, ty, r.w - 1, track_h - 1, wings.outline);
                var i: i32 = 0;
                while (i <= 4) : (i += 1) {
                    const x = r.x + 2 + @divTrunc(knob_w, 2) + @divTrunc(span * i, 4);
                    wings.line(cvs, x, r.y + r.h - tick_h + 1, x, r.y + r.h - 1, wings.outline);
                }
                const knob: Rect = .{ .x = kx, .y = r.y, .w = knob_w, .h = body_h };
                wings.controlFace(cvs, knob.x, knob.y, knob.w, knob.h, if (ui.active == id) .pushed else .normal, .horizontal);
                wings.grip(cvs, .{ .x = knob.x + 1, .y = knob.y, .w = knob.w - 2, .h = knob.h }, .horizontal, 2);
            }
            return changed;
        }

        /// A slider for a setting: returns true when `value` should be saved,
        /// when a drag ends or the wheel turns it, not on every step of a drag.
        pub fn settingSlider(ui: *Self, id: Id, r: Rect, value: *f32, min: f32, max: f32) bool {
            const ends = ui.dragEnds(id);
            const moved = ui.slider(id, r, value, min, max);
            return ends or (moved and ui.active != id);
        }

        /// Whether `id`'s drag ended in this pass. Call before the widget.
        pub fn dragEnds(ui: *const Self, id: Id) bool {
            return ui.event == .release and ui.active == id;
        }

        /// The height of a slider's track.
        const track_h = 7;

        fn slideTo(ui: *Self, r: Rect, span: i32, knob_w: i32, value: *f32, min: f32, max: f32) bool {
            const pos = std.math.clamp(ui.pointer.x - r.x - 2 - @divTrunc(knob_w, 2), 0, span);
            const v = min + (max - min) * @as(f32, @floatFromInt(pos)) / @as(f32, @floatFromInt(@max(span, 1)));
            if (v == value.*) return false;
            value.* = v;
            return true;
        }

        // ---- colour wells ----

        /// A WMColorWell: a button with the colour in a box, ringed in the
        /// focus colour while `selected`. Returns true when clicked.
        pub fn colorWell(ui: *Self, id: Id, r: Rect, col: Rgb, selected: bool) bool {
            _ = ui.pressOn(id, r);
            const clicked = ui.releaseOf(id) and r.contains(ui.pointer);
            if (ui.painting) {
                const cvs = ui.cv();
                const down = ui.active == id and r.contains(ui.pointer);
                wings.controlFace(cvs, r.x, r.y, r.w, r.h, if (down) .pushed else .normal, .vertical);
                if (selected) {
                    wings.rectangle(cvs, r.x, r.y, r.w - 1, r.h - 1, wings.focus);
                    wings.rectangle(cvs, r.x + 1, r.y + 1, r.w - 3, r.h - 3, wings.focus);
                }
                const swatch = r.inset(5);
                wings.fill(cvs, swatch.x, swatch.y, swatch.w, swatch.h, col);
                wings.rectangle(cvs, swatch.x, swatch.y, swatch.w - 1, swatch.h - 1, wings.outline);
            }
            return clicked;
        }

        /// A press on `r` that a page handles itself (such as the display
        /// arrangement): returns the press position, and captures the pointer
        /// for `id` until the release.
        pub fn pressIn(ui: *Self, id: Id, r: Rect) ?Point {
            if (!ui.pressOn(id, r)) return null;
            return ui.pointer;
        }

        /// Whether `id` holds the pointer and it moved in this pass.
        pub fn dragging(ui: *const Self, id: Id) bool {
            return ui.active == id and ui.event == .motion;
        }

        /// Whether `id`'s capture ends in this pass; takes the release.
        pub fn released(ui: *Self, id: Id) bool {
            return ui.releaseOf(id);
        }
    };
}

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
pub fn paintScroller(cv: font.Canvas, r: Rect, axis: wings.Axis, pos: i32, visible: i32, total: i32, pressed: ScrollerArrow) void {
    const vertical = axis == .vertical;
    const p = scrollerParts(r, axis, pos, visible, total);
    const trough: Rgb = .gray(0xc8);
    wings.gradient(cv, r.x, r.y, r.w, r.h, .gray(0xbc), trough, axis.cross());
    wings.rectangle(cv, r.x, r.y, r.w - 1, r.h - 1, wings.outline);
    if (p.knob) |k| {
        wings.controlFace(cv, k.x, k.y, k.w, k.h, .normal, axis.cross());
        if ((if (vertical) k.h else k.w) >= 14) wings.grip(cv, k, axis, 3);
    }
    const col = if (p.knob != null) wings.mark else wings.disabled;
    inline for (.{ p.less, p.more }, .{ true, false }) |ar, less| {
        var f = ar;
        if (vertical) f.h += 1 else f.w += 1;
        if (!less) {
            if (vertical) f.y -= 1 else f.x -= 1;
        }
        const held = pressed == (if (less) ScrollerArrow.less else ScrollerArrow.more);
        wings.controlFace(cv, f.x, f.y, f.w, f.h, if (held) .pushed else .normal, axis.cross());
        const dir: wings.Direction = if (vertical) (if (less) .up else .down) else (if (less) .left else .right);
        wings.arrow(cv, f, dir, 8, col);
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
