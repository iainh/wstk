//! The immediate-mode widgets: a window calls `button`, `popUp`, `list`
//! and the rest on every pass, each call handles the pass's event and
//! paints, and the caller keeps the values in its own fields.
//!
//! Each input event runs one pass that only handles it (nothing is
//! painted), then the window paints with a second pass. Widgets that
//! capture the pointer (a pushed button, a dragged slider) or have the
//! keyboard are named by an `Id`.

const std = @import("std");
const c = @import("c");
const wings = @import("wings.zig");
const widgets = @import("widgets.zig");
const look = @import("look.zig");
const PopUpButton = @import("PopUpButton.zig");
const Theme = @import("Theme.zig");
const Layout = @import("Layout.zig");
const Extents = @import("Extents.zig");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");
const Allocator = std.mem.Allocator;
const Rect = wings.Rect;
const Rgb = wings.Rgb;
const Point = wings.Point;
const Id = widgets.Id;
const Event = widgets.Event;
const scroller_width = widgets.scroller_width;
const scrollerParts = widgets.scrollerParts;
const paintScroller = widgets.paintScroller;
const ScrollerArrow = widgets.ScrollerArrow;

const Context = @This();

/// Where a pass paints: the window's canvas, and how its pictures are
/// drawn.
/// The pointer shapes a pass can ask for: cursor-shape-v1's, with its
/// numbers, so a window passes `@intFromEnum` to set_shape. Version 1's
/// only, as WayStep offers. `none`, which is not one of them, hides the
/// pointer.
pub const Cursor = enum(u32) {
    none = 0,
    default = 1,
    context_menu,
    help,
    /// Over a link.
    pointer,
    /// Busy, but still taking input.
    progress,
    /// Busy, not taking input.
    wait,
    cell,
    crosshair,
    /// Over text that can be edited or selected.
    text,
    vertical_text,
    alias,
    copy,
    move,
    no_drop,
    not_allowed,
    /// Over something that can be dragged, and while it is.
    grab,
    grabbing,
    e_resize,
    n_resize,
    ne_resize,
    nw_resize,
    s_resize,
    se_resize,
    sw_resize,
    w_resize,
    ew_resize,
    ns_resize,
    nesw_resize,
    nwse_resize,
    /// Over the edge between two columns, such as a table's titles.
    col_resize,
    row_resize,
    all_scroll,
    zoom_in,
    zoom_out,

    /// Its name in a cursor theme, such as "col-resize".
    pub fn name(cur: Cursor) []const u8 {
        return switch (cur) {
            inline else => |t| comptime blk: {
                const n = @tagName(t);
                var buf: [n.len]u8 = n[0..n.len].*;
                std.mem.replaceScalar(u8, &buf, '_', '-');
                const out = buf;
                break :blk &out;
            },
        };
    }
};

pub const Surface = struct {
    canvas: font.Canvas,
    images: Images,
};

/// Draws pictures for the widgets, as the program's window can: `img`
/// scaled to the logical rectangle `r` of `cv`, sharp on scaled outputs.
/// `cv` is the surface's canvas or a view of it (see `Canvas.view`):
/// `r` is in its coordinates, which start at (origin_x, origin_y) on
/// the window, and the picture stays inside its clip.
pub const Images = struct {
    ptr: *anyopaque,
    drawFn: *const fn (ptr: *anyopaque, cv: font.Canvas, img: *raster.Image, r: Rect) void,

    pub fn draw(i: Images, cv: font.Canvas, img: *raster.Image, r: Rect) void {
        i.drawFn(i.ptr, cv, img, r);
    }

    /// Images drawn by `T.drawImage(ptr, cv, img, r)`.
    pub fn of(comptime T: type, ptr: *T) Images {
        const f = struct {
            fn draw(p: *anyopaque, cv: font.Canvas, img: *raster.Image, r: Rect) void {
                T.drawImage(@ptrCast(@alignCast(p)), cv, img, r);
            }
        };
        return .{ .ptr = ptr, .drawFn = f.draw };
    }

    /// Images that are not drawn, for windows without pictures.
    pub const none: Images = .{ .ptr = undefined, .drawFn = struct {
        fn draw(_: *anyopaque, _: font.Canvas, _: *raster.Image, _: Rect) void {}
    }.draw };
};

/// For the open menu's items.
gpa: Allocator,
/// The fonts, sizes and colours the widgets draw with.
theme: Theme,
/// What a pass's layout is built in, freed when the next pass begins.
arena: std.heap.ArenaAllocator,

/// The pass: its event (`.none` once a widget took it), and where it
/// paints, if it does.
event: Event = .none,
surface: ?Surface = null,
/// Where the pointer is.
pointer: Point = .{ .x = -1, .y = -1 },
/// Device pixels per logical pixel of the window last painted: ask for
/// icons, pictures and thumbnails `devicePixels` big so they stay sharp.
scale: f32 = 1,
/// Whether the pointer was over the widget held down when it was last
/// drawn: a held button changes only when the pointer crosses its edge.
active_inside: bool = false,
/// The pointer's shape the pass asks for: the default unless a widget
/// under the pointer, or one being dragged, sets another. A text field
/// asks for `text` on its own; a program may set any shape, such as
/// `progress` while it is busy. The window shows it after each pass
/// (see client.zig).
cursor: Cursor = .default,
/// The part of the window a scroll view shows, which the pointer must
/// be in for its contents to be under it.
hover_clip: ?Rect = null,
/// The window's height in logical pixels at the last painting pass,
/// for keeping a menu that an event pass opens inside the window.
window_height: ?i32 = null,

/// The widget that has the pointer captured since a press, if any,
/// and where the press was.
active: ?Id = null,
press: Point = .{},
/// The widget with the keyboard.
focus: ?Id = null,
/// The button whose pop-up menu is open: it shows pushed until the menu
/// closes, which clears it (see menu.zig).
menu_button: ?Id = null,
/// The clipboard the text fields' clipboard keys use: the display gives
/// a window's context its own (see client.zig). Without one, they do
/// nothing, and the program may handle them itself.
clipboard: ?Clipboard = null,
/// The text field a paste was asked for, and the text once it arrives,
/// which the field takes on its next pass if it still has the keyboard.
paste_to: ?Id = null,
pasted: ?[]u8 = null,
/// The open pop-up menu, painted over everything at the end of a pass.
menu: ?Menu = null,
/// A choice made in a pop-up menu, given to its button on the next
/// pass.
chosen: ?struct { id: Id, index: usize } = null,
/// The flat button lit under the pointer, to draw it again when the
/// pointer leaves it.
flat_hot: ?Id = null,
/// Double clicks: the last press's widget and time.
last_click_id: ?Id = null,
last_click_time: u32 = 0,
double_click: bool = false,
/// How many presses in a row the last press made on its widget, each
/// soon after the one before: 2 for a double click, 3 for a triple.
clicks: u32 = 0,
/// The widget that had the keyboard when this pass's press came, before
/// the press took it away.
focus_at_press: ?Id = null,
/// Set by a widget when its state changed during an event pass in a
/// way the paint must show.
changed: bool = false,
/// The pass only measures (see `beginMeasure`): a page should start
/// nothing, such as a search for devices, that only showing it starts.
measuring: bool = false,
/// The largest sizes of the layouts solved since the pass began.
measured: Layout.Measured = .{},

pub const Clipboard = struct {
    ctx: *anyopaque,
    /// Puts `data`, text, on the clipboard.
    set: *const fn (ctx: *anyopaque, data: []const u8) void,
    /// Asks for the clipboard's text, which comes to `received` on `ui`
    /// later, or at once, with the window drawn again.
    request: *const fn (ctx: *anyopaque, ui: *Context) void,
};

pub const Menu = struct {
    id: Id,
    /// Where the first item is, and how large each is.
    rect: Rect,
    /// An empty item is a separator, which cannot be highlighted or
    /// chosen.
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

    /// Item `i`'s rectangle: `rect.h` high, or a separator's height for
    /// an empty item.
    fn itemRect(m: *const Menu, i: usize) Rect {
        const y = m.rect.y + PopUpButton.itemsHeight(m.rect.h, m.items.items[0..i]);
        const h = if (PopUpButton.isSeparator(m.items.items[i])) PopUpButton.separatorHeight(m.rect.h) else m.rect.h;
        return .{ .x = m.rect.x, .y = y, .w = m.rect.w, .h = h };
    }

    /// The item under `p`; never a separator.
    fn itemAt(m: *const Menu, p: Point) ?usize {
        for (0..m.items.items.len) |i| if (m.itemRect(i).contains(p)) {
            return if (PopUpButton.isSeparator(m.items.items[i])) null else i;
        };
        return null;
    }

    /// The whole menu's rectangle.
    fn bounds(m: *const Menu) Rect {
        return .{ .x = m.rect.x, .y = m.rect.y, .w = m.rect.w, .h = PopUpButton.itemsHeight(m.rect.h, m.items.items) };
    }

    /// The item a step up or down from `from`, past separators; `from`
    /// at an end.
    fn step(m: *const Menu, from: usize, down: bool) usize {
        var i = from;
        while (true) {
            if (down) {
                if (i + 1 >= m.items.items.len) return from;
                i += 1;
            } else {
                if (i == 0) return from;
                i -= 1;
            }
            if (!PopUpButton.isSeparator(m.items.items[i])) return i;
        }
    }
};

/// A Context with `config`'s fonts in the default palette.
pub fn init(gpa: Allocator, lib: *font.Library, config: wings.FontConfig) !Context {
    return .{ .gpa = gpa, .theme = try .init(lib, config), .arena = .init(gpa) };
}

pub fn deinit(ui: *Context) void {
    if (ui.menu) |*m| m.deinit(ui.gpa);
    if (ui.pasted) |p| ui.gpa.free(p);
    ui.theme.deinit();
    ui.arena.deinit();
    ui.* = undefined;
}

/// A layout of `area` in the theme's sizes, for this pass: build it,
/// `solve` it, then call the widgets at its rects. Call it after
/// `begin`; the next `begin` frees it.
pub fn layout(ui: *Context, area: Rect, o: Layout.Options) Allocator.Error!Layout {
    var l: Layout = try .init(ui.arena.allocator(), &ui.theme, area, o);
    l.report = &ui.measured;
    return l;
}

/// `logical` pixels at the window's scale: the size to load an icon or
/// a picture at to draw it `logical` pixels big.
pub fn devicePixels(ui: *const Context, logical: u32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * ui.scale))));
}

/// `s`'s width in `f`, else the system font.
pub fn textWidth(ui: *const Context, f: ?*font.WMFont, s: []const u8) i32 {
    return wings.textWidth(f orelse ui.theme.fonts.normal, s);
}

/// The width of a `label` showing `s` in `f`, else the system
/// font: its text and the 4 pixels a label leaves on each side.
pub fn labelWidth(ui: *const Context, f: ?*font.WMFont, s: []const u8) i32 {
    return ui.textWidth(f, s) + 8;
}

/// The widest `label` of `labels` in the system font: a column of
/// labels before their controls.
pub fn labelsWidth(ui: *const Context, labels: []const []const u8) i32 {
    var w: i32 = 0;
    for (labels) |s| w = @max(w, ui.labelWidth(null, s));
    return w;
}

/// A check box or radio button's width with its label: the slot the
/// mark is drawn in, which grows with the font, 5 after it, and the 4
/// a label leaves on each side of its text.
pub fn checkWidth(ui: *const Context, label_text: []const u8) i32 {
    return wings.Button.labelIndent(&ui.theme.fonts) + 8 + ui.textWidth(null, label_text);
}

/// A command button's width for its label, at least `min`.
pub fn buttonWidth(ui: *const Context, label_text: []const u8, min: i32) i32 {
    return @max(min, ui.textWidth(null, label_text) + 24);
}

/// A pop-up button's width for its widest item, at least `min`:
/// the text starts 6 pixels in and ends at least 2 pixels before the
/// arrow.
pub fn popUpWidth(ui: *const Context, items: []const []const u8, min: i32) i32 {
    var w = min;
    for (items) |s| w = @max(w, 6 + ui.textWidth(null, s) + 4 + wings.PopUpButton.arrow_width + 2);
    return w;
}

/// The height a wrapping `label` `w` wide needs for `s` in `f`,
/// else the system font.
pub fn wrapHeight(ui: *const Context, f: ?*font.WMFont, w: i32, s: []const u8) i32 {
    return wings.textHeight(f orelse ui.theme.fonts.normal, s, w - 8, true);
}

/// The canvas a painting pass draws on: the surface's, or a list row's
/// view of it while the row is drawn.
pub fn canvas(ui: *const Context) font.Canvas {
    return ui.surface.?.canvas;
}

/// Whether the widget `id` has the keyboard.
pub fn focused(ui: *const Context, id: Id) bool {
    return ui.focus == id;
}

/// Whether this pass paints.
pub fn painting(ui: *const Context) bool {
    return ui.surface != null;
}

pub fn hover(ui: *const Context, r: Rect) bool {
    return r.contains(ui.pointer);
}

/// Starts a pass for `event` at the pointer. The open menu takes
/// pointer events first.
pub fn begin(ui: *Context, event: Event, surface: ?Surface) void {
    _ = ui.arena.reset(.retain_capacity);
    ui.event = event;
    ui.surface = surface;
    ui.measuring = false;
    ui.measured = .{};
    if (surface) |sf| {
        ui.window_height = @intFromFloat(@as(f32, @floatFromInt(sf.canvas.height)) / sf.canvas.scale);
        ui.scale = sf.canvas.scale;
    }
    ui.double_click = false;
    ui.cursor = .default;
    ui.hover_clip = null;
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
            } else if (m.dragging and !m.bounds().contains(ui.pointer)) {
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
            switch (k.key) {
                .escape => ui.closeMenu(),
                .enter => {
                    if (m.highlighted) |i| ui.chosen = .{ .id = m.id, .index = i };
                    ui.closeMenu();
                },
                .down, .up => {
                    const cur = m.highlighted orelse m.selected;
                    m.highlighted = m.step(cur, k.key == .down);
                },
                else => {},
            }
            ui.changed = true;
            ui.event = .none;
        },
        .scroll => ui.event = .none,
        .none => {},
    };
    if (ui.event == .press) {
        // The widget under the press can take focus in the same pass.
        if (ui.focus != null) ui.changed = true;
        ui.focus_at_press = ui.focus;
        ui.focus = null;
    }
}

/// Starts a pass that handles no event and paints nothing, to learn how
/// large its layouts want to be from `measured` after it: as a window sizes
/// itself to its contents (GTK's natural size).
pub fn beginMeasure(ui: *Context) void {
    ui.begin(.none, null);
    ui.measuring = true;
}

/// Ends the pass: drops the pointer capture on a release nobody took.
pub fn end(ui: *Context) void {
    if (ui.event == .release) ui.active = null;
}

/// Whether the pointer is over `r` for widget `id`: in it, in the
/// scroll view showing it, not over an open menu, and not captured by
/// another widget.
pub fn hovers(ui: *const Context, id: Id, r: Rect) bool {
    if (ui.active != null and ui.active != id) return false;
    if (!r.contains(ui.pointer)) return false;
    if (ui.hover_clip) |k| if (!k.contains(ui.pointer)) return false;
    if (ui.menu) |m| if (m.bounds().contains(ui.pointer)) return false;
    return true;
}

/// Paints the open menu, which lies over everything (the window's
/// overlay), and returns its rectangle.
pub fn overlay(ui: *Context, surface: Surface) ?Rect {
    if (ui.menu == null) return null;
    const m = &ui.menu.?;
    ui.surface = surface;
    ui.paintMenu(m);
    return m.bounds();
}

fn closeMenu(ui: *Context) void {
    if (ui.menu) |*m| m.deinit(ui.gpa);
    ui.menu = null;
    ui.changed = true;
}

/// Whether this pass's event is a left press on `r`; takes it and
/// captures the pointer for `id`.
fn pressOn(ui: *Context, id: Id, r: Rect) bool {
    const p = switch (ui.event) {
        .press => |p| p,
        else => return false,
    };
    if (p.button != c.BTN_LEFT or !r.contains(ui.pointer)) return false;
    ui.event = .none;
    ui.active = id;
    ui.active_inside = true;
    ui.press = ui.pointer;
    const again = ui.last_click_id == id and p.time -% ui.last_click_time < 400;
    ui.clicks = if (again) ui.clicks + 1 else 1;
    ui.double_click = again;
    ui.last_click_id = id;
    ui.last_click_time = p.time;
    ui.changed = true;
    return true;
}

/// Whether this pass's event releases the capture `id` holds; takes
/// it.
fn releaseOf(ui: *Context, id: Id) bool {
    if (ui.event != .release or ui.active != id) return false;
    ui.event = .none;
    ui.active = null;
    ui.changed = true;
    return true;
}

// ---- static widgets ----

pub const LabelOpts = look.LabelOptions;

pub fn label(ui: *Context, r: Rect, s: []const u8, o: LabelOpts) void {
    if (!ui.painting()) return;
    look.label(ui.canvas(), &ui.theme, r, s, o);
}

/// A groove frame with an optional title, as WPrefs groups options.
pub fn frameBox(ui: *Context, r: Rect, title: ?[]const u8) void {
    if (!ui.painting()) return;
    look.frame(ui.canvas(), &ui.theme, r, title);
}

pub fn fill(ui: *Context, r: Rect, col: Rgb) void {
    if (ui.painting()) wings.fill(ui.canvas(), r.x, r.y, r.w, r.h, col);
}

pub fn relief(ui: *Context, r: Rect, rel: wings.Relief) void {
    if (ui.painting()) wings.drawRelief(ui.canvas(), &ui.theme.palette, r.x, r.y, r.w, r.h, rel);
}

pub fn text(ui: *Context, f: *font.WMFont, x: i32, y: i32, col: Rgb, s: []const u8) void {
    if (ui.painting()) wings.drawString(ui.canvas(), f, col, x, y, s);
}

pub fn image(ui: *Context, img: *raster.Image, r: Rect) void {
    if (ui.painting()) ui.surface.?.images.draw(ui.canvas(), img, r);
}

// ---- buttons ----

pub const ButtonOptions = struct {
    enabled: bool = true,
    /// It opens a pop-up menu: it is clicked on the press, as menus open
    /// then, and stays pushed while the menu is open.
    menu: bool = false,
    /// Shown alone in the middle of a button no wider than it is high,
    /// and before the label in a wider one. A program fades it itself
    /// for a button that is not `enabled`.
    icon: ?*raster.Image = null,
    icon_size: i32 = 16,
    /// Without a face, as on a bar of bookmarks or folders: only outlined
    /// while the pointer is over it, and pushed in while pressed.
    flat: bool = false,
    /// The button Return presses, drawn with a ring. The program answers
    /// the key itself.
    default: bool = false,
};

/// A command button. Returns true when it is clicked.
pub fn button(ui: *Context, id: Id, r: Rect, label_text: []const u8, o: ButtonOptions) bool {
    const enabled = o.enabled;
    var clicked = false;
    if (enabled and o.menu) {
        if (ui.pressOn(id, r)) {
            // The menu has the pointer from now on, and its release.
            ui.active = null;
            ui.menu_button = id;
            clicked = true;
        }
    } else if (enabled) {
        _ = ui.pressOn(id, r);
        if (ui.releaseOf(id)) clicked = r.contains(ui.pointer);
        ui.trackHeld(id, r);
    }
    if (o.flat) {
        // The pass that moves the pointer on or off it draws it again.
        const hot = enabled and ui.hovers(id, r);
        if (hot != (ui.flat_hot == id)) {
            ui.flat_hot = if (hot) id else null;
            ui.changed = true;
        }
    }
    if (ui.painting()) ui.paintButton(r, label_text, o, ui.pushed(id, r), ui.flat_hot == id);
    return clicked;
}

fn paintButton(ui: *Context, r: Rect, label_text: []const u8, o: ButtonOptions, pressed: bool, hot: bool) void {
    const cv = ui.canvas();
    const pal = &ui.theme.palette;
    if (!o.flat) {
        look.button(cv, &ui.theme, r, .{ .enabled = o.enabled, .pressed = pressed, .default = o.default }, if (o.icon == null) label_text else "");
        if (o.icon == null) return;
    } else if (pressed) {
        look.buttonFace(cv, pal, r, .pushed);
    } else if (hot) {
        // An outline as rounded as a button's.
        const corners = wings.Corners.save(cv, r.x, r.y, r.w, r.h);
        cv.outline(r, pal.outline);
        corners.round(cv, pal.outline);
    }
    // Pushed in a pixel while pressed, as the face is.
    const d: i32 = @intFromBool(pressed);
    const n = o.icon_size;
    const iy = r.y + @divTrunc(r.h - n, 2) + d;
    if (o.icon) |img| if (r.w <= r.h) return ui.image(img, .{ .x = r.x + @divTrunc(r.w - n, 2) + d, .y = iy, .w = n, .h = n });
    const f = ui.theme.fonts.normal;
    const ty = r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2) + d;
    const col = if (o.enabled) pal.black else pal.disabled;
    var buf: [256]u8 = undefined;
    const img = o.icon orelse {
        const s = widgets.fit(f, label_text, r.w - 8, &buf);
        return ui.text(f, r.x + @divTrunc(r.w - ui.textWidth(f, s), 2) + d, ty, col, s);
    };
    const ix = r.x + @divTrunc(r.h - n, 2) + d;
    ui.image(img, .{ .x = ix, .y = iy, .w = n, .h = n });
    const tx = ix + n + icon_gap;
    ui.text(f, tx, ty, col, widgets.fit(f, label_text, r.x + r.w - 6 - tx, &buf));
}

/// Between a button's icon and its label.
const icon_gap = 5;

/// How wide a button `h` high is that shows all of `label_text` after an
/// icon `icon_size` square.
pub fn iconButtonWidth(ui: *const Context, label_text: []const u8, icon_size: i32, h: i32) i32 {
    return @divTrunc(h - icon_size, 2) + icon_size + icon_gap + ui.textWidth(ui.theme.fonts.normal, label_text) + 8;
}

// ---- dialogs over a window's contents ----

/// Where a dialog `w` wide and `h` high goes over `area`: a third of the
/// way down it, and never wider than it.
pub fn dialogRect(area: Rect, w: i32, h: i32) Rect {
    const dw = @min(w, area.w - 24);
    return .{ .x = area.x + @divTrunc(area.w - dw, 2), .y = area.y + @max(12, @divTrunc(area.h - h, 3)), .w = dw, .h = h };
}

/// Between a dialog's edge and what it holds.
pub const dialog_margin = 16;

/// A dialog's raised box at `r`, for one that draws a header of its own.
/// What lies under the dialog no longer shapes the pointer.
pub fn dialogBox(ui: *Context, r: Rect) void {
    ui.cursor = .default;
    if (!ui.painting()) return;
    ui.fill(r, ui.theme.palette.gray);
    ui.canvas().outline(r, ui.theme.palette.black);
    ui.relief(r.inset(1), .raised);
}

/// A dialog's box at `r` with its title in bold; returns where what it
/// holds begins under the title.
pub fn dialogFrame(ui: *Context, r: Rect, title: []const u8) i32 {
    ui.dialogBox(r);
    if (ui.painting()) {
        const f = ui.theme.fonts.bold;
        var buf: [256]u8 = undefined;
        ui.text(f, r.x + dialog_margin, r.y + dialog_margin, ui.theme.palette.black, widgets.fit(f, title, r.w - 2 * dialog_margin, &buf));
    }
    return r.y + dialog_margin + ui.theme.metrics.line_height;
}

pub const DialogAnswer = enum { none, ok, cancel };

pub const DialogOptions = struct {
    /// Else `ok` cannot be pressed yet, by Return either.
    ok_enabled: bool = true,
};

/// The buttons at the foot of the dialog `id` in `r`: `ok` at the right
/// end, ringed as Return also presses it, and `cancel` before it, which Escape
/// does; without one, Escape presses `ok`. Call it last, as it takes the
/// pass's event, so nothing under the dialog sees it.
pub fn dialogButtons(ui: *Context, id: Id, r: Rect, ok: []const u8, cancel: ?[]const u8, o: DialogOptions) DialogAnswer {
    var out: DialogAnswer = .none;
    const h = ui.theme.metrics.button_height;
    const y = r.y + r.h - dialog_margin - h;
    const ok_w = ui.buttonWidth(ok, 84);
    const x = r.x + r.w - dialog_margin - ok_w;
    if (ui.button(id.child(.ok), .{ .x = x, .y = y, .w = ok_w, .h = h }, ok, .{ .enabled = o.ok_enabled, .default = true })) out = .ok;
    if (cancel) |s| {
        const w = ui.buttonWidth(s, 84);
        if (ui.button(id.child(.cancel), .{ .x = x - 8 - w, .y = y, .w = w, .h = h }, s, .{})) out = .cancel;
    }
    if (ui.event == .key) switch (ui.event.key.key) {
        .escape => out = if (cancel == null) .ok else .cancel,
        .enter => if (o.ok_enabled) {
            out = .ok;
        },
        else => {},
    };
    if (ui.event != .motion) ui.event = .none;
    return out;
}

/// Whether button `id` at `r` shows pushed: held down with the pointer
/// over it, or its menu open. For a program's own buttons.
pub fn pushed(ui: *const Context, id: Id, r: Rect) bool {
    return (ui.active == id and r.contains(ui.pointer)) or ui.menu_button == id;
}

/// Draws the window again when the pointer moves on or off `r` while
/// `id` is held down there: it shows pushed only under the pointer.
fn trackHeld(ui: *Context, id: Id, r: Rect) void {
    if (ui.active == id and ui.event == .motion and r.contains(ui.pointer) != ui.active_inside) {
        ui.active_inside = !ui.active_inside;
        ui.changed = true;
    }
}

/// A switch (check box). Returns true when it changed `on`.
pub fn checkBox(ui: *Context, id: Id, r: Rect, label_text: []const u8, on: *bool) bool {
    var changed = false;
    _ = ui.pressOn(id, r);
    if (ui.releaseOf(id) and r.contains(ui.pointer)) {
        on.* = !on.*;
        changed = true;
    }
    ui.trackHeld(id, r);
    if (ui.painting()) {
        look.checkBox(ui.canvas(), &ui.theme, r, .{ .on = on.*, .pressed = ui.pushed(id, r) }, label_text);
    }
    return changed;
}

/// A radio button. Returns true when it is chosen.
pub fn radio(ui: *Context, id: Id, r: Rect, label_text: []const u8, on: bool) bool {
    var chosen = false;
    _ = ui.pressOn(id, r);
    if (ui.releaseOf(id) and r.contains(ui.pointer) and !on) chosen = true;
    ui.trackHeld(id, r);
    if (ui.painting()) {
        look.radio(ui.canvas(), &ui.theme, r, .{ .on = on or chosen, .pressed = ui.pushed(id, r) }, label_text);
    }
    return chosen;
}

pub const PopUpOptions = struct {
    items: []const []const u8 = &.{},
    enabled: bool = true,
};

/// A pop-up button over `o.items`. Returns true when `selected`
/// changed.
pub fn popUp(ui: *Context, id: Id, r: Rect, selected: *usize, o: PopUpOptions) Allocator.Error!bool {
    const items = o.items;
    const enabled = o.enabled;
    var changed = false;
    if (!ui.measuring) if (ui.chosen) |ch| if (ch.id == id) {
        ui.chosen = null;
        if (ch.index < items.len and ch.index != selected.*) {
            selected.* = ch.index;
            changed = true;
        }
    };
    const available = enabled and items.len > 0;
    if (!available and !ui.measuring and ui.focus == id) ui.focus = null;
    const space = ui.focus == id and ui.event == .key and ui.event.key.key == .char and
        ui.event.key.key.char == ' ' and !ui.event.key.mods.ctrl and !ui.event.key.mods.alt and !ui.event.key.mods.super;
    if (available and (ui.pressOn(id, r) or space)) {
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
        const wh = ui.window_height orelse std.math.maxInt(i32) / 2;
        if (m.rect.y + total > wh) m.rect.y = wh - total;
        if (m.rect.y < 0) m.rect.y = 0;
        errdefer m.deinit(ui.gpa);
        try m.items.ensureTotalCapacity(ui.gpa, items.len);
        for (items) |s| m.items.appendAssumeCapacity(try ui.gpa.dupe(u8, s));
        if (ui.menu) |*old| old.deinit(ui.gpa);
        ui.menu = m;
        ui.focus = id;
        ui.event = .none;
        ui.changed = true;
    }
    if (ui.painting()) {
        const choice = if (items.len > 0) items[@min(selected.*, items.len - 1)] else null;
        const cv = ui.canvas();
        const ring = ui.focus == id;
        look.popUp(if (ring) cv.within(r.inset(2)) else cv, &ui.theme, r, .{ .enabled = enabled }, choice);
        if (ring) look.well(cv, &ui.theme.palette, r, true);
    }
    return changed;
}

/// How tall a menu of `items` is when each is `item_h` high, counting
/// separators (empty items) as less: to place one inside a window.
pub fn menuHeight(item_h: i32, items: []const []const u8) i32 {
    return PopUpButton.itemsHeight(item_h, items);
}

fn paintMenu(ui: *Context, m: *Menu) void {
    const r = m.bounds();
    look.popUpMenu(ui.canvas().view(r), &ui.theme, m.rect.w, m.rect.h, m.items.items, m.selected, m.highlighted);
}

// ---- text fields ----

pub const FieldResult = enum { none, edited, submitted };

pub const FieldOptions = struct {
    /// Else it takes no input, gives up the keyboard and rests as a
    /// faint outline.
    enabled: bool = true,
    /// Shown dimmed while the field is empty and does not have the
    /// keyboard, such as "Search".
    placeholder: ?[]const u8 = null,
    /// Shown with the keyboard too, until something is typed: for a
    /// field that always has it.
    placeholder_focused: bool = false,
};

/// Puts `t`'s selection on the clipboard, and takes it out of the field
/// when `cut`; nothing for a secure field. Returns whether `t`'s text
/// changed. The clipboard keys do this themselves; it is for a field's
/// menu.
pub fn copySelection(ui: *Context, t: *wings.TextField, cut: bool) bool {
    const cb = ui.clipboard orelse return false;
    const s = t.selectedText();
    if (s.len == 0 or t.secure) return false;
    cb.set(cb.ctx, s);
    if (!cut) return false;
    t.replaceSelection(ui.gpa, "") catch return false;
    return true;
}

/// Pastes the clipboard's text into text field `id` once it arrives: on
/// its next pass, the field takes it over its selection and reports
/// `.edited`, as typing would. The clipboard keys do this themselves;
/// it is for a field's menu.
pub fn pasteInto(ui: *Context, id: Id) void {
    const cb = ui.clipboard orelse return;
    ui.paste_to = id;
    cb.request(cb.ctx, ui);
}

/// The clipboard's text, which `pasteInto` asked for.
pub fn received(ui: *Context, data: []const u8) void {
    if (ui.paste_to == null) return;
    if (ui.pasted) |p| ui.gpa.free(p);
    ui.pasted = null;
    if (data.len == 0) {
        ui.paste_to = null;
        return;
    }
    ui.pasted = ui.gpa.dupe(u8, data) catch {
        ui.paste_to = null;
        return;
    };
    ui.changed = true;
}

/// A text field. Clicking gives it the keyboard; Return submits. Its
/// clipboard keys use the context's clipboard, when it has one.
pub fn textField(ui: *Context, id: Id, t: *wings.TextField, r: Rect, o: FieldOptions) Allocator.Error!FieldResult {
    t.rect = r;
    if (!o.enabled) {
        if (ui.focus == id) ui.focus = null;
        if (ui.active == id) ui.active = null;
        if (ui.painting()) look.textField(ui.canvas(), &ui.theme.palette, t, .{ .enabled = false });
        return .none;
    }
    var result: FieldResult = .none;
    // Shift with a click in the field with the keyboard extends its
    // selection, in standard editing.
    const extend = t.editing == .standard and ui.focus_at_press == id and ui.event == .press and ui.event.press.mods.shift;
    if (ui.pressOn(id, r)) {
        ui.focus = id;
        if (extend) {
            t.extend(ui.pointer.x - r.x);
        } else {
            t.press(ui.pointer.x - r.x);
            if (ui.clicks >= 2) t.selectClicks(ui.clicks);
        }
    }
    if (ui.active == id and ui.event == .motion) {
        const was = .{ t.cursor, t.anchor, t.view_position };
        t.drag(ui.pointer.x - r.x);
        if (!std.meta.eql(was, .{ t.cursor, t.anchor, t.view_position })) ui.changed = true;
    }
    _ = ui.releaseOf(id);
    // An I-beam over the field, and while a selection is dragged.
    if (ui.active == id or ui.hovers(id, r)) ui.cursor = .text;
    const has_focus = ui.focus == id;
    // A paste it asked for: taken while it still has the keyboard.
    if (!ui.measuring and ui.paste_to == id) if (ui.pasted) |data| {
        ui.paste_to = null;
        ui.pasted = null;
        defer ui.gpa.free(data);
        if (has_focus) {
            try t.paste(ui.gpa, data);
            result = .edited;
            ui.changed = true;
        }
    };
    if (has_focus) switch (ui.event) {
        .key => |k| {
            if (k.key == .enter) {
                result = .submitted;
                ui.event = .none;
            } else if (k.key != .escape and k.key != .tab) {
                const before = t.text.items.len;
                const before_hash = std.hash.Wyhash.hash(0, t.text.items);
                switch (try t.key(ui.gpa, k.key, k.mods)) {
                    .handled => ui.event = .none,
                    .copy, .cut => |what| if (ui.clipboard != null) {
                        ui.event = .none;
                        _ = ui.copySelection(t, what == .cut);
                    },
                    .paste => if (ui.clipboard != null) {
                        ui.event = .none;
                        ui.pasteInto(id);
                    },
                    .ignored => {},
                }
                if (t.text.items.len != before or std.hash.Wyhash.hash(0, t.text.items) != before_hash) result = .edited;
                ui.changed = true;
            }
        },
        else => {},
    };
    if (ui.painting()) look.textField(ui.canvas(), &ui.theme.palette, t, .{ .focused = has_focus, .placeholder = o.placeholder, .placeholder_focused = o.placeholder_focused });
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

/// A delegate for `list` and `grid` that calls `f(ctx, ui, row)`, for a
/// page with more than one list: `ui.list(id, r, n, &st,
/// Context.delegate(page, Page.drawUsed), .{})`.
pub fn delegate(ctx: anytype, comptime f: anytype) Delegate(@TypeOf(ctx), f) {
    return .{ .ctx = ctx };
}

pub fn Delegate(comptime T: type, comptime f: anytype) type {
    return struct {
        ctx: T,
        pub fn drawRow(d: @This(), ui: *Context, row: Row) void {
            f(d.ctx, ui, row);
        }
        pub fn drawCell(d: @This(), ui: *Context, cell: Row) void {
            f(d.ctx, ui, cell);
        }
    };
}

/// A row of a list or a cell of a grid, for its delegate to paint.
pub const Row = struct {
    index: usize,
    /// In the row's own coordinates for a list, so `x` and `y` are 0;
    /// in the window's for a grid.
    rect: Rect,
    selected: bool,
};

pub const ListOptions = struct {
    /// Each row's height; null for the theme's row height.
    row_height: ?i32 = null,
    /// Leave the box's corners square, as when the list is part of a
    /// larger box that rounds its own, such as a table under a header.
    square: bool = false,
};

/// A list of `count` rows with a scroller on the left when they do
/// not fit. `rows.drawRow(ui, row)` paints a row's contents on its
/// background, clipped to the row.
pub fn list(ui: *Context, id: Id, r: Rect, count: usize, st: *ListState, rows: anytype, o: ListOptions) ListResult {
    const row_h = o.row_height orelse ui.theme.metrics.row_height;
    var res: ListResult = .{};
    const visible: usize = @intCast(@max(1, @divTrunc(r.h - 4, row_h)));
    const scrolls = count > visible;
    const sw: i32 = if (scrolls) scroller_width - 1 else 0;
    const inner = r.inset(2).cutLeft(sw);
    const max_top = count -| visible;
    const pressed = ui.pressOn(id, inner);
    // With no keyboard owner, the first arrow still targets the list
    // under the pointer. Further arrows follow its focus.
    const arrow = ui.event == .key and (ui.event.key.key == .up or ui.event.key.key == .down);
    if (pressed or (arrow and count > 0 and ui.focus == null and r.contains(ui.pointer))) ui.focus = id;
    // Keep the scroller and selection inside the stroke, then draw it
    // over their corners. Tables under a header keep their square ends.
    const outer = if (ui.painting() and ui.focus == id) ui.canvas() else null;
    const corners = if (ui.painting() and outer == null and !o.square) wings.Corners.save(ui.canvas(), r.x, r.y, r.w, r.h) else null;
    defer if (outer) |cv| {
        ui.surface.?.canvas = cv;
        if (o.square) {
            cv.view(r).box(0, 0, @floatFromInt(r.w), @floatFromInt(r.h), .{
                .edge = ui.theme.palette.focus,
                .edge_width = 2,
                .fill = ui.theme.palette.white,
                .fill_alpha = 0,
            });
        } else look.well(cv, &ui.theme.palette, r, true);
    } else if (corners) |k| k.round(ui.canvas(), ui.theme.palette.outline);
    if (ui.painting()) {
        if (outer) |cv| ui.surface.?.canvas = cv.within(r.inset(2));
        ui.fill(r, ui.theme.palette.white);
        if (outer == null) look.well(ui.canvas(), &ui.theme.palette, r, false);
    }
    if (scrolls) {
        // On the list's outline, sharing it.
        const sr: Rect = .{ .x = r.x, .y = r.y, .w = scroller_width, .h = r.h };
        ui.scroller(id.child(.scroller), sr, &st.top, .{ .visible = visible, .total = count });
    }
    if (ui.event == .scroll and r.contains(ui.pointer)) {
        const s = ui.event.scroll * 3;
        st.top = if (s < 0) st.top -| @as(usize, @intCast(-s)) else @min(max_top, st.top + @as(usize, @intCast(s)));
        ui.event = .none;
        ui.changed = true;
    }
    st.top = @min(st.top, max_top);
    if (pressed) {
        const row = st.top + @as(usize, @intCast(@divTrunc(ui.pointer.y - inner.y, row_h)));
        if (row < count) {
            st.selected = row;
            res.clicked = true;
            res.double_clicked = ui.double_click;
        }
    }
    _ = ui.releaseOf(id);
    if (arrow and ui.focus == id and count > 0) {
        const k = ui.event.key;
        const cur = st.selected orelse 0;
        st.selected = if (k.key == .down) @min(cur + 1, count - 1) else cur -| 1;
        if (st.selected.? < st.top) st.top = st.selected.?;
        if (st.selected.? >= st.top + visible) st.top = st.selected.? + 1 - visible;
        res.clicked = true;
        ui.event = .none;
        ui.changed = true;
    }
    if (ui.painting()) {
        var i = st.top;
        while (i < count and i < st.top + visible + 1) : (i += 1) {
            const y = inner.y + @as(i32, @intCast(i - st.top)) * row_h;
            if (y >= inner.y + inner.h) break;
            const rr: Rect = .{ .x = inner.x, .y = y, .w = inner.w, .h = @min(row_h, inner.y + inner.h - y) };
            const sel = st.selected == i;
            const saved = ui.surface.?.canvas;
            // The selection reaches the outline, or the scroller, on
            // both sides, over the pixel of white or shadow inside them.
            // Other rows are on the list's white, filled above.
            if (sel) wings.fill(saved, rr.x - 1, rr.y, rr.w + 2, rr.h, ui.theme.palette.selection);
            const row = saved.view(rr);
            ui.surface.?.canvas = row;
            defer ui.surface.?.canvas = saved;
            rows.drawRow(ui, .{ .index = i, .rect = .{ .w = rr.w, .h = row_h }, .selected = sel });
        }
    }
    return res;
}

pub const GridOptions = struct {
    /// The smallest size of a cell; cells widen to fill each row.
    cell_width: i32,
    cell_height: i32,
};

/// A grid of `count` cells, as many to a row as fit, in a sunken
/// frame that scrolls by rows with a scroller on the left, as `list`
/// does. `st.top` is the first row shown and `st.selected` a cell.
/// Only whole rows show; `cells.drawCell(ui, cell)` paints a cell,
/// which keeps to its rect.
pub fn grid(ui: *Context, id: Id, r: Rect, count: usize, st: *ListState, cells: anytype, o: GridOptions) ListResult {
    const cell_w = o.cell_width;
    const cell_h = o.cell_height;
    var res: ListResult = .{};
    const g = gridShape(r, count, cell_w, cell_h);
    const visible = g.visible;
    const sw: i32 = if (g.scrolls) scroller_width - 1 else 0;
    const inner = r.inset(2).cutLeft(sw);
    const cols: i32 = @intCast(g.cols);
    const pitch = @divTrunc(inner.w, cols);
    const max_top = g.rows -| visible;
    // The box's corners, rounded once its rows and scroller are drawn.
    const corners: ?wings.Corners = if (ui.painting()) wings.Corners.save(ui.canvas(), r.x, r.y, r.w, r.h) else null;
    defer if (corners) |k| k.round(ui.canvas(), ui.theme.palette.outline);
    if (ui.painting()) {
        ui.fill(r, ui.theme.palette.white);
        wings.well(ui.canvas(), &ui.theme.palette, r.x, r.y, r.w, r.h, false);
    }
    if (g.scrolls) {
        // On the list's outline, sharing it.
        const sr: Rect = .{ .x = r.x, .y = r.y, .w = scroller_width, .h = r.h };
        ui.scroller(id.child(.scroller), sr, &st.top, .{ .visible = visible, .total = g.rows });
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
        const next: ?usize = switch (k.key) {
            .left => cur -| 1,
            .right => @min(cur + 1, count - 1),
            .up => if (cur >= g.cols) cur - g.cols else cur,
            .down => if (cur + g.cols < count) cur + g.cols else cur,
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
    if (ui.painting()) {
        var i = st.top * g.cols;
        while (i < count and i < (st.top + visible) * g.cols) : (i += 1) {
            const row: i32 = @intCast(i / g.cols - st.top);
            const col: i32 = @intCast(i % g.cols);
            const cr: Rect = .{ .x = inner.x + col * pitch, .y = inner.y + row * cell_h, .w = pitch, .h = cell_h };
            const sel = st.selected == i;
            if (sel) ui.fill(cr, ui.theme.palette.selection);
            cells.drawCell(ui, .{ .index = i, .rect = cr, .selected = sel });
        }
    }
    return res;
}

pub const ScrollerOptions = struct {
    /// How many rows show at once.
    visible: usize,
    /// How many rows there are.
    total: usize,
    /// How far an arrow steps.
    step: usize = 1,
    /// Round all four corners: a scroller standing on its own, not on
    /// a list's outline, whose box rounds the corners it shares.
    rounded: bool = false,
};

/// A vertical scroller: the knob shows `o.visible` of `o.total` rows,
/// starting at `top`. Clicking the trough pages, dragging the knob
/// scrolls, and an arrow at each end steps.
pub fn scroller(ui: *Context, id: Id, r: Rect, top: *usize, o: ScrollerOptions) void {
    const visible = o.visible;
    const total = o.total;
    const max_top = total -| visible;
    const p = scrollerParts(r, .vertical, @intCast(top.*), @intCast(visible), @intCast(total));
    if (ui.pressOn(id.child(.less), p.less)) top.* -|= o.step;
    if (ui.pressOn(id.child(.more), p.more)) top.* = @min(max_top, top.* + o.step);
    if (p.knob) |knob| {
        const span = p.trough.h - knob.h;
        if (ui.pressOn(id, knob)) ui.press.y = ui.pointer.y - knob.y;
        if (ui.pressOn(id.child(.trough), p.trough)) {
            top.* = if (ui.pointer.y < knob.y) top.* -| visible else @min(max_top, top.* + visible);
        }
        if (ui.active == id and ui.event == .motion and span > 0) {
            const pos = std.math.clamp(ui.pointer.y - ui.press.y - p.trough.y, 0, span);
            const was = top.*;
            top.* = @intCast(@divTrunc(pos * @as(i32, @intCast(max_top)) + @divTrunc(span, 2), span));
            if (top.* != was) ui.changed = true;
        }
    }
    inline for (.{ id, id.child(.less), id.child(.more), id.child(.trough) }) |part| _ = ui.releaseOf(part);
    if (ui.painting()) {
        const held: ScrollerArrow = if (ui.active == id.child(.less) and p.less.contains(ui.pointer))
            .less
        else if (ui.active == id.child(.more) and p.more.contains(ui.pointer))
            .more
        else
            .none;
        const corners = wings.Corners.save(ui.canvas(), r.x, r.y, r.w, r.h);
        paintScroller(ui.canvas(), &ui.theme.palette, r, .vertical, @intCast(top.*), @intCast(visible), @intCast(total), held);
        const pal = &ui.theme.palette;
        if (o.rounded) corners.round(ui.canvas(), if (p.knob != null) pal.outline else pal.face_disabled.edge);
    }
}

// ---- scroll views ----

/// A scroll view in progress, from `beginScroll` to `endScroll`.
pub const Scroll = struct {
    id: Id,
    /// The whole view, its scroller included.
    rect: Rect,
    /// Where to lay the contents out: as tall as they asked for, moved up
    /// by the scroll position, in the view's part right of the scroller.
    /// The view's own rect when the contents fit.
    content: Rect,
    top: *usize,
    /// In steps of `step` pixels.
    visible: usize = 0,
    total: usize = 0,
    step: i32 = 1,
    held: Held = .{},

    pub fn scrolls(s: *const Scroll) bool {
        return s.total > 0;
    }
};

/// Begins a view of `r` onto contents `content_h` tall, scrolled to
/// `top` (in rows of the theme's row height), as Qt's QScrollArea and
/// GTK's GtkScrolledWindow show a page taller than their window. Lay
/// the contents out in `content` of the result and call the widgets
/// there, then call `endScroll`. While it is open the contents paint
/// only inside the view, and presses and the wheel outside it do not
/// reach them. When the contents fit, `content` is `r` and nothing
/// scrolls.
pub fn beginScroll(ui: *Context, id: Id, r: Rect, content_h: i32, top: *usize) Scroll {
    var s: Scroll = .{ .id = id, .rect = r, .content = r, .top = top };
    if (content_h <= r.h) {
        top.* = 0;
        return s;
    }
    const step = ui.theme.metrics.row_height;
    s.step = step;
    s.total = @intCast(@divTrunc(content_h + step - 1, step));
    s.visible = @intCast(@max(1, @divTrunc(r.h, step)));
    top.* = @min(top.*, s.total -| s.visible);
    const view = scrollView(r);
    // The last step stops where the contents end.
    const offset = @min(@as(i32, @intCast(top.*)) * step, content_h - view.h);
    s.content = .{ .x = view.x, .y = view.y - offset, .w = view.w, .h = content_h };
    s.held = ui.holdOutside(view);
    return s;
}

/// What `holdOutside` set aside, for `giveBack`.
const Held = struct {
    canvas: ?font.Canvas = null,
    event: ?Event = null,
    hover_clip: ?Rect = null,
};

/// Where `a` and `b` overlap, empty when they do not.
fn clipRect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x0), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y0) };
}

/// Until `giveBack`, the pass paints only inside `view`, and a press or
/// wheel turn outside it does not reach the widgets called meanwhile.
fn holdOutside(ui: *Context, view: Rect) Held {
    var h: Held = .{ .hover_clip = ui.hover_clip };
    ui.hover_clip = if (ui.hover_clip) |k| clipRect(k, view) else view;
    switch (ui.event) {
        .press, .scroll => if (!view.contains(ui.pointer)) {
            h.event = ui.event;
            ui.event = .none;
        },
        else => {},
    }
    if (ui.surface) |*sf| {
        h.canvas = sf.canvas;
        sf.canvas = sf.canvas.within(view);
    }
    return h;
}

/// Paints the whole window again, and gives back the event held outside
/// the view, such as a press on the view's own scroller.
fn giveBack(ui: *Context, h: Held) void {
    ui.hover_clip = h.hover_clip;
    if (h.canvas) |cv| ui.surface.?.canvas = cv;
    if (h.event) |e| if (ui.event == .none) {
        ui.event = e;
    };
}

/// How far one turn of the wheel scrolls a view `page` pixels tall:
/// GTK's step, the page to the power of 2/3, which is more of a small
/// page than of a large one.
fn wheelStep(page: i32) i32 {
    return @intFromFloat(@round(std.math.pow(f32, @floatFromInt(@max(1, page)), 2.0 / 3.0)));
}

/// Where a scrolling view's contents show: right of its scroller, a
/// little apart from it, as NeXTSTEP puts a scroller at a view's left.
fn scrollView(r: Rect) Rect {
    return .{ .x = r.x + scroller_width + 4, .y = r.y, .w = r.w - scroller_width - 4, .h = r.h };
}

/// Ends the view `s`: the wheel over it scrolls it when its contents did
/// not take the turn, and its scroller is drawn at its left.
pub fn endScroll(ui: *Context, s: Scroll) void {
    ui.giveBack(s.held);
    if (s.scrolls()) {
        const max_top = s.total -| s.visible;
        if (ui.event == .scroll and s.rect.contains(ui.pointer)) {
            const n = ui.event.scroll * 3;
            s.top.* = if (n < 0) s.top.* -| @as(usize, @intCast(-n)) else @min(max_top, s.top.* + @as(usize, @intCast(n)));
            ui.event = .none;
            ui.changed = true;
        }
        const sr: Rect = .{ .x = s.rect.x, .y = s.rect.y, .w = scroller_width, .h = s.rect.h };
        ui.scroller(s.id, sr, s.top, .{ .visible = s.visible, .total = s.total, .rounded = true });
    }
}

// ---- long lists of rows ----

/// The scroll position and row heights of a `beginRows` view, kept by the
/// caller from pass to pass.
pub const RowView = struct {
    extents: Extents,
    /// The row at the view's top, and how far down that row the view
    /// starts. As GTK anchors its lists, the position is kept by row, so
    /// rows above it measured at last do not move what shows.
    anchor: usize = 0,
    offset: i32 = 0,
    /// The width the rows were measured at; another width measures
    /// them again.
    width: i32 = -1,

    /// A row shown, and where, in the window's coordinates.
    pub const Item = struct { index: usize, rect: Rect };

    /// Rows `estimate` tall until they are measured.
    pub fn init(estimate: i32) RowView {
        return .{ .extents = .init(estimate) };
    }

    pub fn deinit(v: *RowView, gpa: Allocator) void {
        v.extents.deinit(gpa);
    }

    /// How far down the rows the view's top is, in pixels.
    pub fn top(v: *const RowView) i32 {
        return v.extents.offsetOf(v.anchor) + v.offset;
    }

    /// Scrolls the view's top to `y` pixels down the rows.
    pub fn scrollTo(v: *RowView, y: i32) void {
        const t = @max(0, y);
        v.anchor = v.extents.indexAt(t);
        v.offset = t - v.extents.offsetOf(v.anchor);
    }

    /// Scrolls the least that shows row `i` whole in a view `h` tall, or
    /// its top when it is taller.
    pub fn reveal(v: *RowView, i: usize, h: i32) void {
        const y = v.extents.offsetOf(i);
        const bottom = y + v.extents.height(i);
        const t = v.top();
        if (y < t) v.scrollTo(y) else if (bottom > t + h) v.scrollTo(@min(y, bottom - h));
    }

    /// The rows' heights may have changed, as when their contents did:
    /// each is measured again when it next shows.
    pub fn invalidate(v: *RowView) void {
        v.extents.forget();
    }
};

/// Rows all `h` tall, for `beginRows`.
pub fn fixedRows(h: i32) FixedRows {
    return .{ .h = h };
}

pub const FixedRows = struct {
    h: i32,
    pub fn rowHeight(f: FixedRows, _: *Context, _: usize, _: i32) i32 {
        return f.h;
    }
};

/// A view of `r` onto `count` rows, of any height, with a scroller at
/// its right when they do not fit; as GTK's GtkListView and Qt's
/// QListView, it costs only the rows that show, so it holds thousands.
/// `heights.rowHeight(ui, i, width)` measures row `i` laid out `width`
/// wide, the first time it shows. Call the row's widgets in each rect
/// `next` gives, then `end`:
///
///     var rows = try ui.beginRows(id, r, items.len, &page.view, Context.fixedRows(48));
///     while (rows.next()) |row| drawRow(ui, items[row.index], row.rect);
///     rows.end();
///
/// While it is open the rows paint only inside the view, and presses and
/// the wheel outside it do not reach them.
pub fn beginRows(ui: *Context, id: Id, r: Rect, count: usize, state: *RowView, heights: anytype) Allocator.Error!Rows(@TypeOf(heights)) {
    state.anchor = @min(state.anchor, count);
    try state.extents.resize(ui.gpa, count);
    const scrolls = state.extents.total() > r.h;
    const view = if (scrolls) scrollView(r) else r;
    if (view.w != state.width) {
        state.invalidate();
        state.width = view.w;
    }
    state.scrollTo(std.math.clamp(state.top(), 0, @max(0, state.extents.total() - view.h)));
    return .{
        .ui = ui,
        .id = id,
        .rect = r,
        .view = view,
        .state = state,
        .heights = heights,
        .count = count,
        .i = state.anchor,
        .y = view.y - state.offset,
        .scrolls = scrolls,
        .held = ui.holdOutside(view),
    };
}

pub fn Rows(comptime Heights: type) type {
    return struct {
        ui: *Context,
        id: Id,
        /// The whole view, its scroller included.
        rect: Rect,
        /// Where the rows show.
        view: Rect,
        state: *RowView,
        heights: Heights,
        count: usize,
        /// The next row, and where it starts.
        i: usize,
        y: i32,
        scrolls: bool,
        held: Held,

        /// The next row that shows, measured if it was not.
        pub fn next(it: *@This()) ?RowView.Item {
            const v = it.state;
            while (it.i < it.count and it.y < it.view.y + it.view.h) {
                const i = it.i;
                if (!v.extents.measured(i)) v.extents.set(i, it.heights.rowHeight(it.ui, i, it.view.w));
                const h = v.extents.height(i);
                const y = it.y;
                it.i += 1;
                it.y += h;
                if (it.y <= it.view.y) {
                    // Measured shorter than its estimate, it no longer
                    // reaches the view: the view starts in the next.
                    v.anchor = it.i;
                    v.offset = it.view.y - it.y;
                    continue;
                }
                return .{ .index = i, .rect = .{ .x = it.view.x, .y = y, .w = it.view.w, .h = h } };
            }
            return null;
        }

        /// Ends the view: the wheel over it scrolls it when its rows did
        /// not take the turn, and its scroller is drawn at its right.
        pub fn end(it: *@This()) void {
            const ui = it.ui;
            const v = it.state;
            ui.giveBack(it.held);
            if (!it.scrolls) return;
            const total = v.extents.total();
            const max_top = @max(0, total - it.view.h);
            var top: usize = @intCast(std.math.clamp(v.top(), 0, max_top));
            const before = top;
            if (ui.event == .scroll and it.rect.contains(ui.pointer)) {
                const d = ui.event.scroll * wheelStep(it.view.h);
                top = @intCast(std.math.clamp(@as(i32, @intCast(top)) + d, 0, max_top));
                ui.event = .none;
                ui.changed = true;
            }
            const sr: Rect = .{ .x = it.rect.x + it.rect.w - scroller_width, .y = it.rect.y, .w = scroller_width, .h = it.rect.h };
            ui.scroller(it.id, sr, &top, .{
                .visible = @intCast(it.view.h),
                .total = @intCast(total),
                // A row, as Qt's and Haiku's lists step.
                .step = @intCast(@max(1, v.extents.estimate)),
                .rounded = true,
            });
            if (top != before) v.scrollTo(@intCast(top));
        }
    };
}

// ---- sliders ----

pub const SliderOptions = struct {
    min: f32 = 0,
    max: f32 = 1,
};

/// A horizontal slider from `o.min` to `o.max`, as Haiku draws one: a
/// slim track filled up to the thumb, with tick marks under it. At
/// either end of its travel the thumb is flush with the track's end.
/// Returns true while `value` changes; `dragEnds` tells whether a
/// drag just ended.
pub fn slider(ui: *Context, id: Id, r: Rect, value: *f32, o: SliderOptions) bool {
    const min = o.min;
    const max = o.max;
    // Odd, so its point, its grip and the tick under it share a middle column.
    const knob_w: i32 = 13;
    const span = r.w - knob_w;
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
    if (ui.painting()) {
        const cvs = ui.canvas();
        const pal = ui.theme.palette;
        const t = if (max > min) (value.* - min) / (max - min) else 0;
        const kx = r.x + @as(i32, @intFromFloat(@round(t * @as(f32, @floatFromInt(span)))));
        // The thumb and track leave room for the ticks below them.
        const tick_h: i32 = 4;
        const body_h = r.h - tick_h;
        const ty = r.y + @divTrunc(body_h - track_h, 2);
        const mid = kx + @divTrunc(knob_w, 2);
        groove(cvs, &pal, r.x, ty, r.w, mid);
        var i: i32 = 0;
        while (i <= 4) : (i += 1) {
            const x = r.x + @divTrunc(knob_w, 2) + @divTrunc(span * i, 4);
            wings.line(cvs, x, r.y + r.h - tick_h + 1, x, r.y + r.h - 1, pal.outline);
        }
        indicator(cvs, &pal, kx, r.y, knob_w, body_h, ui.active == id);
    }
    return changed;
}

/// A slider for a setting: returns true when `value` should be saved,
/// when a drag ends or the wheel turns it, not on every step of a drag.
pub fn settingSlider(ui: *Context, id: Id, r: Rect, value: *f32, o: SliderOptions) bool {
    const ends = ui.dragEnds(id);
    const moved = ui.slider(id, r, value, o);
    return ends or (moved and ui.active != id);
}

/// Whether `id`'s drag ended in this pass. Call before the widget.
pub fn dragEnds(ui: *const Context, id: Id) bool {
    return ui.event == .release and ui.active == id;
}

/// The height of a slider's track.
const track_h = 7;

/// A slider's track, as Mac OS 8's Platinum cuts it into the window: a
/// groove with a shadow along its top and light along its bottom, and
/// no outline. Up to `fill_to` it holds the accent, shading from light
/// at its top to deep at its bottom. Everything is drawn at device pixels, so it stays
/// smooth on a scaled output.
fn groove(cvs: font.Canvas, pal: *const wings.Palette, x_: i32, y_: i32, w_: i32, fill_to: i32) void {
    const x: f32 = @floatFromInt(x_);
    const y: f32 = @floatFromInt(y_);
    const x1 = x + @as(f32, @floatFromInt(w_));
    const h: f32 = track_h;
    const r = h / 2;
    const flat = struct {
        fn box(cv: font.Canvas, x0: f32, y0: f32, x1_: f32, y1: f32, radius: f32, col: wings.Rgb, alpha: u8) void {
            cv.box(x0, y0, x1_, y1, .{ .radius = radius, .fill = col, .fill_alpha = alpha, .edge = col, .edge_width = 0 });
        }
    };
    // The light below the groove, its shadow above, then its floor.
    flat.box(cvs, x, y + 1, x1, y + h, r, pal.white, 0xff);
    flat.box(cvs, x, y, x1, y + h - 1, r, Rgb.mix(pal.trough.top, pal.black, 22, 100), 0xff);
    flat.box(cvs, x + 0.5, y + 1, x1 - 0.5, y + h - 1, r - 1, pal.trough.bottom, 0xff);
    const f1: f32 = @floatFromInt(fill_to);
    if (f1 <= x + 1) return;
    // The accent, light along its top and deepening to its bottom.
    const accent = pal.accent_bottom;
    cvs.box(x + 0.5, y + 1, f1, y + h - 1, .{
        .radius = r - 1,
        .fill = Rgb.mix(accent, pal.white, 50, 100),
        .fill_bottom = Rgb.mix(accent, pal.black, 15, 100),
        .edge = accent,
        .edge_width = 0,
    });
}

/// A slider's indicator, as Platinum draws one beside tick marks: a
/// grey tab, light along its top and left and shaded along its bottom
/// and right, pointing down at the ticks. `pressed` darkens its face.
fn indicator(cvs: font.Canvas, pal: *const wings.Palette, x_: i32, y_: i32, w_: i32, h_: i32, pressed: bool) void {
    const x: f32 = @floatFromInt(x_);
    const y: f32 = @floatFromInt(y_);
    const w: f32 = @floatFromInt(w_);
    const h: f32 = @floatFromInt(h_);
    // The point's height, and how its sloping sides move when the shape
    // is inset by one pixel.
    const point = w / 2 - 1;
    const slope = point / (w / 2);
    const tip_in = @sqrt(1 + slope * slope);
    const shoulder_in = tip_in - slope;
    const Shape = struct {
        fn draw(cv: font.Canvas, l: f32, t: f32, rt: f32, b: f32, col: wings.Rgb, sx: f32, pt: f32, tin: f32, shin: f32) void {
            const sh = b - pt - shin;
            const tip = b - tin;
            cv.box(l, t, rt, sh, .{ .radius = 1.5, .fill = col, .edge = col, .edge_width = 0 });
            cv.triangle(.{ .{ l, sh - 0.5 }, .{ rt, sh - 0.5 }, .{ sx, tip } }, col);
        }
    };
    const cx = x + w / 2;
    const face = if (pressed) pal.face_pushed else pal.face;
    const edge = face.edge;
    // Its edge; shade below and right, light above and left; its face.
    Shape.draw(cvs, x, y, x + w, y + h, edge, cx, point, 0, 0);
    Shape.draw(cvs, x + 1, y + 1, x + w - 1, y + h, if (pressed) face.bottom else Rgb.mix(face.bottom, pal.black, 18, 100), cx, point, tip_in, shoulder_in);
    Shape.draw(cvs, x + 1, y + 1, x + w - 2, y + h, if (pressed) face.top else pal.white, cx - 0.5, point, tip_in + 0.5, shoulder_in);
    Shape.draw(cvs, x + 2, y + 2, x + w - 2, y + h, if (pressed) Rgb.mix(face.top, face.bottom, 1, 2) else face.bottom, cx, point, 2 * tip_in, 2 * shoulder_in);
    // The scroller knob's grip, across the tab's body above its point.
    const body_h: i32 = h_ - @as(i32, @intFromFloat(@ceil(point)));
    wings.grip(cvs, pal, .{ .x = x_, .y = y_ + 1, .w = w_ - 2, .h = body_h }, .horizontal, 2);
}

fn slideTo(ui: *Context, r: Rect, span: i32, knob_w: i32, value: *f32, min: f32, max: f32) bool {
    const pos = std.math.clamp(ui.pointer.x - r.x - @divTrunc(knob_w, 2), 0, span);
    const v = min + (max - min) * @as(f32, @floatFromInt(pos)) / @as(f32, @floatFromInt(@max(span, 1)));
    if (v == value.*) return false;
    value.* = v;
    return true;
}

// ---- colour wells ----

pub const ColorWellOptions = struct {
    /// Rings the well in the focus colour.
    selected: bool = false,
};

/// A button with the colour in a box. Returns true when clicked.
pub fn colorWell(ui: *Context, id: Id, r: Rect, col: Rgb, o: ColorWellOptions) bool {
    const selected = o.selected;
    _ = ui.pressOn(id, r);
    const clicked = ui.releaseOf(id) and r.contains(ui.pointer);
    if (ui.painting()) {
        const cvs = ui.canvas();
        const pal = ui.theme.palette;
        const down = ui.active == id and r.contains(ui.pointer);
        const face: wings.Face = if (down) .pushed else .normal;
        if (selected) {
            wings.controlFace(cvs.within(r.inset(2)), &pal, r.x, r.y, r.w, r.h, face, .vertical);
            look.well(cvs, &pal, r, true);
        } else wings.buttonFace(cvs, &pal, r.x, r.y, r.w, r.h, face);
        const swatch = r.inset(5);
        wings.fill(cvs, swatch.x, swatch.y, swatch.w, swatch.h, col);
        wings.rectangle(cvs, swatch.x, swatch.y, swatch.w - 1, swatch.h - 1, pal.outline);
    }
    return clicked;
}

/// A press on `r` that a page handles itself (such as the display
/// arrangement): returns the press position, and captures the pointer
/// for `id` until the release.
pub fn pressIn(ui: *Context, id: Id, r: Rect) ?Point {
    if (!ui.pressOn(id, r)) return null;
    return ui.pointer;
}

/// Whether `id` holds the pointer and it moved in this pass.
pub fn dragging(ui: *const Context, id: Id) bool {
    return ui.active == id and ui.event == .motion;
}

/// Whether `id`'s capture ends in this pass; takes the release.
pub fn released(ui: *Context, id: Id) bool {
    return ui.releaseOf(id);
}

test "keyboard focus follows a list click and returns to a pop-up after its menu closes" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const rows = struct {
        pub fn drawRow(_: *Context, _: Row) void {}
    };
    const r: Rect = .{ .w = 80, .h = 70 };
    const l: Id = .of("list", 0);
    const p: Id = .of("popup", 0);
    const press: Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    var st: ListState = .{};
    ui.pointer = .{ .x = 40, .y = 8 };
    ui.begin(press, null);
    _ = ui.list(l, r, 3, &st, rows, .{ .row_height = 20 });
    ui.pointer.y = 90;
    ui.begin(.{ .release = c.BTN_LEFT }, null);
    _ = ui.list(l, r, 3, &st, rows, .{});
    ui.begin(.{ .key = .{ .key = .down } }, null);
    _ = ui.list(l, r, 3, &st, rows, .{});
    try std.testing.expect(ui.focused(l));
    try std.testing.expectEqual(@as(?usize, 1), st.selected);

    const popup_rect: Rect = .{ .y = 80, .w = 80, .h = 24 };
    const opts: PopUpOptions = .{ .items = &.{ "Blue", "Green" } };
    var choice: usize = 0;
    ui.begin(press, null);
    _ = try ui.popUp(p, popup_rect, &choice, opts);
    ui.begin(.{ .release = c.BTN_LEFT }, null);
    _ = try ui.popUp(p, popup_rect, &choice, opts);
    try std.testing.expect(ui.focused(p) and ui.menu == null);
    ui.begin(.{ .key = .{ .key = .{ .char = ' ' } } }, null);
    _ = try ui.popUp(p, popup_rect, &choice, opts);
    ui.begin(.{ .key = .{ .key = .down } }, null);
    ui.begin(.{ .key = .{ .key = .enter } }, null);
    try std.testing.expect(try ui.popUp(p, popup_rect, &choice, opts));
    try std.testing.expectEqual(@as(usize, 1), choice);
    ui.begin(.none, null);
    _ = try ui.popUp(p, popup_rect, &choice, .{ .items = opts.items, .enabled = false });
    try std.testing.expect(ui.focus == null);
}

test "a list row's picture reaches the window at the row, inside it" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const img = try raster.Image.create(gpa, 4, 4, false);
    defer img.release();
    const Window = struct {
        // Where each picture lands on the window, and the part shown.
        at: Rect = .{},
        shown: font.Canvas.Clip = undefined,
        fn drawImage(w: *@This(), cv: font.Canvas, _: *raster.Image, r: Rect) void {
            w.at = .{ .x = r.x + cv.origin_x, .y = r.y + cv.origin_y, .w = r.w, .h = r.h };
            const k = cv.clip.?;
            w.shown = .{ .x0 = k.x0 + cv.origin_x, .y0 = k.y0 + cv.origin_y, .x1 = k.x1 + cv.origin_x, .y1 = k.y1 + cv.origin_y };
        }
    };
    var window: Window = .{};
    var px: [100 * 100 * 4]u8 = @splat(0);
    const surface: Surface = .{ .canvas = .{ .width = 100, .height = 100, .pixels = &px }, .images = .of(Window, &window) };
    const Pictures = struct {
        picture: *raster.Image,
        pub fn drawRow(rows: @This(), cx: *Context, row: Row) void {
            if (row.index == 1) cx.image(rows.picture, .{ .x = 3, .y = 2, .w = row.rect.w, .h = 8 });
        }
    };
    var st: ListState = .{};
    ui.begin(.none, surface);
    // Rows 20 high from (12, 12), inside the list's 2-pixel well.
    _ = ui.list(.of("l", 0), .{ .x = 10, .y = 10, .w = 50, .h = 80 }, 3, &st, Pictures{ .picture = img }, .{ .row_height = 20 });
    ui.end();
    try std.testing.expectEqual(Rect{ .x = 15, .y = 34, .w = 46, .h = 8 }, window.at);
    try std.testing.expectEqual(font.Canvas.Clip{ .x0 = 12, .y0 = 32, .x1 = 58, .y1 = 52 }, window.shown);
}

test "a grid puts cells in whole rows beside its scroller, and a press selects one" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const Cells = struct {
        drawn: usize = 0,
        third: Rect = .{},
        pub fn drawCell(cells: *@This(), _: *Context, cell: Row) void {
            cells.drawn += 1;
            if (cell.index == 3) cells.third = cell.rect;
        }
    };
    var px: [100 * 70 * 4]u8 = @splat(0);
    const surface: Surface = .{ .canvas = .{ .width = 100, .height = 70, .pixels = &px }, .images = .none };
    const r: Rect = .{ .w = 100, .h = 70 };
    const o: GridOptions = .{ .cell_width = 30, .cell_height = 30 };
    var st: ListState = .{};
    // Two rows of 30 fit in the 66 inside the well. Three columns would
    // need five rows, so the scroller takes 17 of the width and two
    // columns of 39 share the 79 left.
    var cells: Cells = .{};
    ui.begin(.none, surface);
    _ = ui.grid(.of("g", 0), r, 10, &st, &cells, o);
    ui.end();
    try std.testing.expectEqual(4, cells.drawn);
    try std.testing.expectEqual(Rect{ .x = 58, .y = 32, .w = 39, .h = 30 }, cells.third);
    ui.pointer = .{ .x = 60, .y = 40 };
    ui.begin(.{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, null);
    const res = ui.grid(.of("g", 0), r, 10, &st, &cells, o);
    ui.end();
    try std.testing.expect(res.clicked);
    try std.testing.expectEqual(3, st.selected);
}

test "a measuring pass notes the widest of the layouts it solves" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    ui.beginMeasure();
    try std.testing.expect(ui.measuring);
    var a = try ui.layout(.{ .w = 50, .h = 50 }, .{});
    _ = try a.leaf(a.root, .{ .min = 120, .pref = 200 }, .fixed(10), .{});
    a.solve();
    var b = try ui.layout(.{ .w = 50, .h = 50 }, .{});
    _ = try b.leaf(b.root, .{ .min = 150, .pref = 160 }, .fixed(10), .{});
    b.solve();
    ui.end();
    try std.testing.expectEqual(150, ui.measured.width.min);
    try std.testing.expectEqual(200, ui.measured.width.pref);
    // The next pass starts again.
    ui.begin(.none, null);
    try std.testing.expect(!ui.measuring);
    try std.testing.expectEqual(0, ui.measured.width.pref);
}

test "a scroll view moves its contents up, and keeps presses outside it from them" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const step = ui.theme.metrics.row_height;
    const r: Rect = .{ .x = 10, .y = 20, .w = 200, .h = 100 };
    var top: usize = 0;

    // Contents that fit are laid out in the view itself.
    ui.begin(.none, null);
    var s = ui.beginScroll(Id.of("v", 0), r, 80, &top);
    try std.testing.expectEqual(r, s.content);
    ui.endScroll(s);

    // Taller ones scroll by rows; the wheel turns them.
    ui.pointer = .{ .x = 50, .y = 50 };
    ui.begin(.{ .scroll = 1 }, null);
    s = ui.beginScroll(Id.of("v", 0), r, 400, &top);
    try std.testing.expectEqual(@as(i32, 20), s.content.y);
    try std.testing.expectEqual(@as(i32, 400), s.content.h);
    try std.testing.expect(s.content.w < r.w - scroller_width);
    ui.endScroll(s);
    try std.testing.expectEqual(@as(usize, 3), top);
    ui.begin(.none, null);
    s = ui.beginScroll(Id.of("v", 0), r, 400, &top);
    try std.testing.expectEqual(20 - 3 * step, s.content.y);
    ui.endScroll(s);

    // A press above the view does not reach a button scrolled up there,
    // and is given back after the view.
    ui.pointer = .{ .x = 50, .y = 10 };
    ui.begin(.{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, null);
    s = ui.beginScroll(Id.of("v", 0), r, 400, &top);
    _ = ui.button(Id.of("b", 0), .{ .x = 10, .y = s.content.y, .w = 100, .h = step }, "Hidden", .{});
    try std.testing.expect(ui.active == null);
    ui.endScroll(s);
    try std.testing.expect(ui.event == .press);
}

test "a press on a scroll view's own scroller steps it" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const r: Rect = .{ .x = 10, .y = 20, .w = 200, .h = 100 };
    // A scroll view's lower arrow, at its left, outside the part its
    // contents show in.
    const arrow: Point = .{ .x = r.x + 9, .y = r.y + r.h - 5 };
    const press: Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    var top: usize = 0;
    ui.pointer = arrow;
    ui.begin(press, null);
    const s = ui.beginScroll(Id.of("v", 0), r, 400, &top);
    ui.endScroll(s);
    try std.testing.expectEqual(@as(usize, 1), top);

    // A rows view's arrow, at its right, steps a row.
    var view: RowView = .init(10);
    defer view.deinit(gpa);
    ui.pointer = .{ .x = r.x + r.w - 9, .y = arrow.y };
    ui.begin(press, null);
    var rs = try ui.beginRows(Id.of("r", 0), r, 100, &view, fixedRows(37));
    while (rs.next()) |_| {}
    rs.end();
    try std.testing.expectEqual(37, view.top());
}

test "a rows view measures only the rows it shows, and keeps its top row when rows above change" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const Heights = struct {
        calls: usize = 0,
        tall: bool = false,
        pub fn rowHeight(h: *@This(), _: *Context, i: usize, _: i32) i32 {
            h.calls += 1;
            const base: i32 = if (i % 3 == 0) 30 else 10;
            return if (h.tall) base + 20 else base;
        }
    };
    const Shown = struct {
        first: usize,
        first_y: i32,
        n: usize,
    };
    const pass = struct {
        fn run(cx: *Context, v: *RowView, hs: *Heights, ev: Event) !Shown {
            var out: Shown = .{ .first = 0, .first_y = 0, .n = 0 };
            cx.begin(ev, null);
            var rs = try cx.beginRows(Id.of("r", 0), .{ .x = 0, .y = 0, .w = 200, .h = 100 }, 10_000, v, hs);
            while (rs.next()) |row| {
                if (out.n == 0) {
                    out.first = row.index;
                    out.first_y = row.rect.y;
                }
                out.n += 1;
            }
            rs.end();
            return out;
        }
    }.run;
    var hs: Heights = .{};
    var view: RowView = .init(10);
    defer view.deinit(gpa);

    // Rows 0 to 5 fill the 100 pixels: 30, 10, 10, 30, 10, 10.
    var s = try pass(&ui, &view, &hs, .none);
    try std.testing.expectEqual(Shown{ .first = 0, .first_y = 0, .n = 6 }, s);
    try std.testing.expectEqual(@as(usize, 6), hs.calls);

    // Far down, only the rows shown are measured.
    view.scrollTo(view.extents.offsetOf(5000) + 4);
    s = try pass(&ui, &view, &hs, .none);
    try std.testing.expectEqual(@as(usize, 5000), s.first);
    try std.testing.expectEqual(@as(i32, -4), s.first_y);
    try std.testing.expect(hs.calls < 20);

    // Every row grows: the row at the top stays where it was, though
    // the 5000 rows above it moved its offset.
    const before = view.top();
    hs.tall = true;
    view.invalidate();
    s = try pass(&ui, &view, &hs, .none);
    try std.testing.expectEqual(@as(usize, 5000), s.first);
    try std.testing.expectEqual(@as(i32, -4), s.first_y);
    try std.testing.expect(view.top() != before);

    // The wheel scrolls by pixels, GTK's step for a 100-pixel page.
    const t = view.top();
    ui.pointer = .{ .x = 50, .y = 50 };
    _ = try pass(&ui, &view, &hs, .{ .scroll = 1 });
    try std.testing.expectEqual(t + 22, view.top());
}

test "a menu's separator is shorter than an item, and cannot be highlighted or chosen" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const id: Id = .of("m", 0);
    const open = struct {
        fn f(u: *Context, mid: Id) !void {
            var m: Menu = .{ .id = mid, .rect = .{ .x = 10, .y = 100, .w = 80, .h = 21 }, .selected = 0 };
            for ([_][]const u8{ "One", "", "Two" }) |s| try m.items.append(u.gpa, try u.gpa.dupe(u8, s));
            u.menu = m;
        }
    }.f;
    // One at 100 to 121, the separator a third of 21 to 128, Two to 149.
    try std.testing.expectEqual(@as(i32, 49), menuHeight(21, &.{ "One", "", "Two" }));
    try open(&ui, id);
    ui.pointer = .{ .x = 50, .y = 124 };
    ui.begin(.motion, null);
    try std.testing.expectEqual(@as(?usize, null), ui.menu.?.highlighted);
    ui.begin(.{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, null);
    try std.testing.expect(ui.chosen == null);
    try std.testing.expect(ui.menu == null);

    // Down from One steps over the separator to Two, and no further.
    try open(&ui, id);
    ui.begin(.{ .key = .{ .key = .down } }, null);
    try std.testing.expectEqual(@as(?usize, 2), ui.menu.?.highlighted);
    ui.begin(.{ .key = .{ .key = .down } }, null);
    try std.testing.expectEqual(@as(?usize, 2), ui.menu.?.highlighted);
    ui.pointer = .{ .x = 50, .y = 129 };
    ui.begin(.{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, null);
    try std.testing.expectEqual(@as(usize, 2), ui.chosen.?.index);
}

test "a check box's mark and the room for it grow with the font" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    // At WINGs' default 12 a 14-pixel mark in a 16-pixel slot, as ever.
    var small = try Context.init(gpa, &lib, .{});
    defer small.deinit();
    try std.testing.expectEqual(@as(i32, 14), wings.Button.markSize(&small.theme.fonts));
    try std.testing.expectEqual(16 + 8 + small.textWidth(null, "Nice"), small.checkWidth("Nice"));

    // At 29 pixels a mark of 14 * 29 / 12, and its label after it.
    var ui = try Context.init(gpa, &lib, .{ .default_font_size = 29 });
    defer ui.deinit();
    const n = wings.Button.markSize(&ui.theme.fonts);
    try std.testing.expectEqual(@as(i32, 34), n);
    try std.testing.expectEqual(n + 2 + 8 + ui.textWidth(null, "Nice"), ui.checkWidth("Nice"));

    // Painted that size: its outline's right edge at n - 1, the panel
    // just past it, where a 14-pixel mark would have left the panel.
    const w = 120;
    const h = n + 6;
    var px: [120 * 64 * 4]u8 = @splat(0);
    const surface: Surface = .{ .canvas = .{ .width = w, .height = @intCast(h), .pixels = px[0 .. w * @as(usize, @intCast(h)) * 4] }, .images = .none };
    var on = false;
    ui.begin(.none, surface);
    _ = ui.checkBox(.of("c", 0), .{ .w = w, .h = h }, "", &on);
    ui.end();
    const at = struct {
        fn f(p: []const u8, x: i32, y: i32) [4]u8 {
            const i: usize = @intCast((y * w + x) * 4);
            return p[i..][0..4].*;
        }
    }.f;
    const mid = @divTrunc(h, 2);
    const panel = at(&px, n + 1, mid);
    try std.testing.expect(!std.mem.eql(u8, &panel, &at(&px, n - 1, mid)));
    try std.testing.expect(std.mem.eql(u8, &panel, &at(&px, 14, 0)));
}

test "fit cuts a string longer than its buffer to the width, with an ellipsis" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const f = ui.theme.fonts.normal;
    const long: [300]u8 = @splat('a');
    var buf: [256]u8 = undefined;
    const t = widgets.fit(f, &long, 100, &buf);
    try std.testing.expect(std.mem.endsWith(u8, t, "\u{2026}"));
    try std.testing.expect(ui.textWidth(null, t) <= 100);
    // Wide enough for all the buffer holds but not the whole string.
    const most = widgets.fit(f, &long, ui.textWidth(null, long[0..280]), &buf);
    try std.testing.expectEqual(@as(usize, 256), most.len);
}

test "a text field asks for the I-beam where the pointer is over it" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    var t = wings.TextField.init(ui.theme.fonts.normal, .{});
    defer t.text.deinit(gpa);
    const field: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 20 };
    const ok_rect: Rect = .{ .x = 10, .y = 40, .w = 80, .h = 24 };
    const Pass = struct {
        fn run(u: *Context, tf: *wings.TextField, ev: Event, at: Point) !Cursor {
            u.pointer = at;
            u.begin(ev, null);
            _ = try u.textField(.of("field", 0), tf, field, .{});
            _ = u.button(.of("button", 0), ok_rect, "OK", .{});
            u.end();
            return u.cursor;
        }
    };
    const press: Event = .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } };
    const release: Event = .{ .release = c.BTN_LEFT };
    const in_field: Point = .{ .x = 50, .y = 20 };
    const outside: Point = .{ .x = 300, .y = 300 };

    try std.testing.expectEqual(Cursor.default, try Pass.run(&ui, &t, .motion, outside));
    try std.testing.expectEqual(Cursor.text, try Pass.run(&ui, &t, .motion, in_field));

    // A selection dragged out of the field keeps the I-beam until release.
    _ = try Pass.run(&ui, &t, press, in_field);
    try std.testing.expectEqual(Cursor.text, try Pass.run(&ui, &t, .motion, outside));
    try std.testing.expectEqual(Cursor.default, try Pass.run(&ui, &t, release, outside));

    // A button held down owns the pointer: dragged over the field, no I-beam.
    _ = try Pass.run(&ui, &t, press, .{ .x = 20, .y = 50 });
    try std.testing.expectEqual(Cursor.default, try Pass.run(&ui, &t, .motion, in_field));
    _ = try Pass.run(&ui, &t, release, in_field);

    // In a scroll view, a field scrolled out of sight is not under the
    // pointer, though its rectangle is.
    const view: Rect = .{ .x = 0, .y = 100, .w = 200, .h = 50 };
    var top: usize = 0;
    ui.pointer = .{ .x = 50, .y = 170 };
    ui.begin(.motion, null);
    const s = ui.beginScroll(.of("scroll", 0), view, 400, &top);
    _ = try ui.textField(.of("below", 0), &t, .{ .x = 10, .y = 160, .w = 100, .h = 20 }, .{});
    ui.endScroll(s);
    ui.end();
    try std.testing.expectEqual(Cursor.default, ui.cursor);
}

test "a text field's clipboard keys copy, cut and paste through the context's clipboard" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    // A clipboard that answers later, as another program's does.
    const Board = struct {
        text: std.ArrayList(u8) = .empty,
        asked: ?*Context = null,
        fn set(ctx: *anyopaque, data: []const u8) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.text.clearRetainingCapacity();
            b.text.appendSlice(std.testing.allocator, data) catch {};
        }
        fn request(ctx: *anyopaque, u: *Context) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.asked = u;
        }
    };
    var board: Board = .{};
    defer board.text.deinit(gpa);
    ui.clipboard = .{ .ctx = &board, .set = Board.set, .request = Board.request };
    var a = wings.TextField.init(ui.theme.fonts.normal, .{});
    defer a.text.deinit(gpa);
    var b = wings.TextField.init(ui.theme.fonts.normal, .{});
    defer b.text.deinit(gpa);
    try a.setText(gpa, "hello world");
    const Pass = struct {
        fn run(u: *Context, fa: *wings.TextField, fb: *wings.TextField, ev: Event) ![2]FieldResult {
            u.begin(ev, null);
            defer u.end();
            return .{ try u.textField(.of("a", 0), fa, .{ .w = 100, .h = 20 }, .{}), try u.textField(.of("b", 0), fb, .{ .y = 30, .w = 100, .h = 20 }, .{}) };
        }
    };
    const ctrl: widgets.Mods = .{ .ctrl = true };
    ui.focus = .of("a", 0);
    a.select(6, 11);
    // Copying leaves the field as it was; cutting is an edit.
    try std.testing.expectEqual([2]FieldResult{ .none, .none }, try Pass.run(&ui, &a, &b, .{ .key = .{ .key = .{ .char = 'c' }, .mods = ctrl } }));
    try std.testing.expectEqualStrings("world", board.text.items);
    a.select(0, 5);
    try std.testing.expectEqual([2]FieldResult{ .edited, .none }, try Pass.run(&ui, &a, &b, .{ .key = .{ .key = .delete, .mods = .{ .shift = true } } }));
    try std.testing.expectEqualStrings("hello", board.text.items);
    try std.testing.expectEqualStrings(" world", a.text.items);
    // A paste goes to the field that asked once the text comes, as an
    // edit of it on that pass.
    ui.focus = .of("b", 0);
    _ = try Pass.run(&ui, &a, &b, .{ .key = .{ .key = .{ .char = 'v' }, .mods = ctrl } });
    try std.testing.expectEqual(&ui, board.asked.?);
    try std.testing.expectEqualStrings("", b.text.items);
    ui.received("hello");
    try std.testing.expectEqual([2]FieldResult{ .none, .edited }, try Pass.run(&ui, &a, &b, .none));
    try std.testing.expectEqualStrings("hello", b.text.items);
    try std.testing.expectEqual([2]FieldResult{ .none, .none }, try Pass.run(&ui, &a, &b, .none));
    // Not into a field that lost the keyboard meanwhile.
    _ = try Pass.run(&ui, &a, &b, .{ .key = .{ .key = .insert, .mods = .{ .shift = true } } });
    ui.focus = .of("a", 0);
    ui.received("late");
    _ = try Pass.run(&ui, &a, &b, .none);
    try std.testing.expectEqualStrings("hello", b.text.items);
    try std.testing.expectEqualStrings(" world", a.text.items);
    // A secure field's text is not copied.
    b.secure = true;
    ui.focus = .of("b", 0);
    b.select(0, 5);
    _ = try Pass.run(&ui, &a, &b, .{ .key = .{ .key = .{ .char = 'c' }, .mods = ctrl } });
    try std.testing.expectEqualStrings("hello", board.text.items);
    try std.testing.expect(!ui.copySelection(&b, true));
    try std.testing.expectEqualStrings("hello", b.text.items);
}

test "a triple click selects the whole field, and Shift with a click extends the selection" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    var t = wings.TextField.init(ui.theme.fonts.normal, .{});
    defer t.text.deinit(gpa);
    t.editing = .standard;
    try t.setText(gpa, "example.org/page");
    const id: Id = .of("field", 0);
    const Pass = struct {
        fn click(u: *Context, f: *wings.TextField, x: i32, time: u32, mods: widgets.Mods) !void {
            u.pointer = .{ .x = x, .y = 10 };
            for ([_]Event{ .{ .press = .{ .button = c.BTN_LEFT, .time = time, .mods = mods } }, .{ .release = c.BTN_LEFT } }) |ev| {
                u.begin(ev, null);
                defer u.end();
                _ = try u.textField(.of("field", 0), f, .{ .w = 400, .h = 20 }, .{});
            }
        }
    };
    // Over "org": one click puts the cursor there, two take the word,
    // three the whole text.
    const x = t.offsetWidth() + 1 + t.widthFrom(0, 9);
    try Pass.click(&ui, &t, x, 1000, .{});
    try std.testing.expectEqual(id, ui.focus.?);
    try std.testing.expectEqualStrings("", t.selectedText());
    try Pass.click(&ui, &t, x, 1100, .{});
    try std.testing.expectEqualStrings("org", t.selectedText());
    try Pass.click(&ui, &t, x, 1200, .{});
    try std.testing.expectEqualStrings("example.org/page", t.selectedText());
    // Later, a click before "page" and Shift with a click at the end.
    try Pass.click(&ui, &t, t.offsetWidth() + 1 + t.widthFrom(0, 12), 5000, .{});
    try Pass.click(&ui, &t, 399, 6000, .{ .shift = true });
    try std.testing.expectEqualStrings("page", t.selectedText());
    // In a WINGs field, Shift with a click starts afresh.
    t.editing = .wings;
    try Pass.click(&ui, &t, t.offsetWidth() + 1 + t.widthFrom(0, 12), 8000, .{ .shift = true });
    try std.testing.expectEqualStrings("", t.selectedText());
}

test "a menu button is clicked on the press, and stays pushed while its menu is open" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const r: Rect = .{ .x = 10, .y = 10, .w = 30, .h = 24 };
    const id: Id = .of("menu", 0);
    const Pass = struct {
        fn run(u: *Context, ev: Event, at: Point) bool {
            u.pointer = at;
            u.begin(ev, null);
            defer u.end();
            return u.button(.of("menu", 0), .{ .x = 10, .y = 10, .w = 30, .h = 24 }, "≡", .{ .menu = true });
        }
    };
    const on: Point = .{ .x = 20, .y = 20 };
    try std.testing.expect(Pass.run(&ui, .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, on));
    try std.testing.expect(ui.pushed(id, r));
    // The release, which the menu has, clicks nothing more, and the
    // button stays pushed with the pointer gone, until the menu closes.
    try std.testing.expect(!Pass.run(&ui, .{ .release = c.BTN_LEFT }, on));
    try std.testing.expect(!Pass.run(&ui, .motion, .{ .x = 300, .y = 300 }));
    try std.testing.expect(ui.pushed(id, r));
    ui.menu_button = null;
    try std.testing.expect(!ui.pushed(id, r));
}

test "cursors are numbered as cursor-shape-v1 numbers them, and named as themes name them" {
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(Cursor.default));
    try std.testing.expectEqual(@as(u32, 9), @intFromEnum(Cursor.text));
    try std.testing.expectEqual(@as(u32, 30), @intFromEnum(Cursor.col_resize));
    try std.testing.expectEqual(@as(u32, 34), @intFromEnum(Cursor.zoom_out));
    try std.testing.expectEqualStrings("col-resize", Cursor.col_resize.name());
    try std.testing.expectEqualStrings("default", Cursor.default.name());
    try std.testing.expectEqualStrings("nesw-resize", Cursor.nesw_resize.name());
}

test "a dialog's buttons answer Return, Escape and clicks, and take the event" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    const r = dialogRect(.{ .w = 800, .h = 600 }, 400, 150);
    try std.testing.expectEqual(Rect{ .x = 200, .y = 150, .w = 400, .h = 150 }, r);
    const pass = struct {
        fn pass(u: *Context, ev: Event, at: Point, dr: Rect, cancel: ?[]const u8, o: DialogOptions) !DialogAnswer {
            u.pointer = at;
            u.begin(ev, null);
            defer u.end();
            const a = u.dialogButtons(.of("d", 0), dr, "OK", cancel, o);
            try std.testing.expect(u.event == .none);
            return a;
        }
    }.pass;
    const out: Point = .{ .x = 5, .y = 5 };
    try std.testing.expectEqual(.ok, try pass(&ui, .{ .key = .{ .key = .enter } }, out, r, "Cancel", .{}));
    try std.testing.expectEqual(.cancel, try pass(&ui, .{ .key = .{ .key = .escape } }, out, r, "Cancel", .{}));
    try std.testing.expectEqual(.ok, try pass(&ui, .{ .key = .{ .key = .escape } }, out, r, null, .{}));
    // While OK cannot be pressed, Return does nothing and Escape cancels.
    try std.testing.expectEqual(.none, try pass(&ui, .{ .key = .{ .key = .enter } }, out, r, "Cancel", .{ .ok_enabled = false }));
    try std.testing.expectEqual(.cancel, try pass(&ui, .{ .key = .{ .key = .escape } }, out, r, "Cancel", .{ .ok_enabled = false }));
    // OK at the right end, Cancel left of it; a press beside them is lost.
    const y = r.y + r.h - dialog_margin - 5;
    for ([_]struct { i32, DialogAnswer }{ .{ 30, .ok }, .{ 130, .cancel }, .{ 300, .none } }) |k| {
        const p: Point = .{ .x = r.x + r.w - k[0], .y = y };
        try std.testing.expectEqual(.none, try pass(&ui, .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, p, r, "Cancel", .{}));
        try std.testing.expectEqual(k[1], try pass(&ui, .{ .release = c.BTN_LEFT }, p, r, "Cancel", .{}));
    }
}

test "a disabled text field gives up the keyboard and takes no keys or clicks" {
    const gpa = std.testing.allocator;
    var lib = font.Library.init(gpa, .{ .system_config_only = true }) catch return error.SkipZigTest;
    defer lib.deinit();
    var ui = try Context.init(gpa, &lib, .{});
    defer ui.deinit();
    var t = wings.TextField.init(ui.theme.fonts.normal, .{});
    defer t.deinit(gpa);
    try t.setText(gpa, "abc");
    const id: Id = .of("f", 0);
    const r: Rect = .{ .x = 10, .y = 10, .w = 200, .h = 20 };
    ui.pointer = .{ .x = 50, .y = 20 };
    for ([_]Event{ .{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, .{ .key = .{ .key = .backspace } }, .{ .key = .{ .key = .enter } } }) |ev| {
        ui.focus = id;
        ui.begin(ev, null);
        try std.testing.expectEqual(.none, try ui.textField(id, &t, r, .{ .enabled = false }));
        ui.end();
        try std.testing.expect(ui.focus == null);
        try std.testing.expectEqualStrings("abc", t.text.items);
    }
    // Enabled again, a click gives it the keyboard.
    ui.begin(.{ .press = .{ .button = c.BTN_LEFT, .time = 0 } }, null);
    _ = try ui.textField(id, &t, r, .{});
    ui.end();
    try std.testing.expect(ui.focused(id));
}
