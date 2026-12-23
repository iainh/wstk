//! Pop-up menus in the toolkit's look: the menu colours and system font,
//! separators, check marks, icons, shortcuts on the right, group titles,
//! submenus cascading to the right (to the left in menus opened with
//! `Placement.end`, at the end of a toolbar), and a list too long for the screen
//! scrolled by the wheel or the keys. A submenu may also be built when it
//! opens, from a folder's contents (`Item.nav`): the navigation menus of
//! BeOS's Tracker. Each menu is an xdg pop-up that grabs the pointer, so a
//! click anywhere else closes them all.
//!
//! The compositor leaves the keyboard with the window under the menus, so
//! the program passes keys on with `key`. Like `client`, this needs the
//! client headers in "c" (wstk-client.h).

const std = @import("std");
const c = @import("c");
const ui = @import("ui/public.zig");
const raster = @import("render/raster.zig");
const client = @import("client.zig");

const gpa = std.heap.c_allocator;

pub const Item = struct {
    label: []const u8 = "",
    /// What `Target.choose` is told. On an entry with `nav`, 0 means it
    /// only opens its submenu.
    id: usize = 0,
    /// Told to `Target.choose` with `id`.
    arg: ?[]const u8 = null,
    /// A shortcut or note, shown on the right.
    key: ?[]const u8 = null,
    enabled: bool = true,
    /// A check mark: on, off, or none for an entry that is not a switch.
    check: ?bool = null,
    separator: bool = false,
    /// A group's title, which cannot be chosen, and the entries under
    /// one, indented.
    group: bool = false,
    indent: bool = false,
    icon: ?*raster.Image = null,
    sub: ?[]const Item = null,
    /// A folder whose contents `Menus.nav` makes the submenu of.
    nav: ?[]const u8 = null,
    /// Pressed and moved, it is dragged: `Target.drag` is told, then the
    /// menus close.
    drags: bool = false,
};

/// Told what the menus came to: an entry chosen, or closed with none.
pub const Target = struct {
    ctx: *anyopaque,
    /// `arg` is valid only during the call.
    choose: *const fn (ctx: *anyopaque, id: usize, arg: ?[]const u8) void,
    dismissed: ?*const fn (ctx: *anyopaque) void = null,
    /// An entry that `drags` is dragged out of menu `from`, which still
    /// has the pointer, so the program can start its drag there with
    /// `Display.startDrag`; the menus close after. The compositor sends
    /// the button's release to the drag, not to the windows it moves
    /// over: a release after the pointer has left the surface it was
    /// pressed on is never sent.
    drag: ?*const fn (ctx: *anyopaque, id: usize, from: *client.Surface) void = null,
    /// The program's drag was dropped at entry `id` of menus opened with
    /// `openForDrop`, which have closed: before or after it, or into it
    /// when it has a submenu or is a disabled entry with an id, such as
    /// a placeholder in an empty folder.
    drop: ?*const fn (ctx: *anyopaque, id: usize, where: Where) void = null,
};

/// Where on an entry a drag drops.
pub const Where = enum { before, into, after };

/// How far a held entry moves before it is dragged.
const drag_slop = 4;

/// Builds a folder's entries in `arena`.
pub const NavFn = *const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) []const Item;

/// The most entries a menu shows at once, fewer on a screen without the
/// room; more scroll.
const max_rows = 30;
const check_space = 16;
/// A check mark's square, as in a pop-up button's menu.
const check_px = 14;
const icon_px = 16;
const arrow_space = 14;
/// How far labels sit inside the border at the sides; the first and last
/// sit as far inside it at the top and bottom.
const text_inset = 8;

const Win = struct {
    menus: *Menus,
    surface: *client.Surface,
    items: []const Item,
    level: usize,
    width: i32,
    entry_h: i32,
    sep_h: i32,
    /// The room above the first entry and below the last, inside the
    /// border.
    pad: i32,
    /// The first entry shown, when they scroll.
    top: usize = 0,
    /// How many entries show at once.
    rows: usize,
    has_check: bool,
    has_icon: bool,
    /// The width of the shortcuts on the right.
    key_w: i32,
    highlighted: ?usize = null,
    /// The entry whose submenu is open.
    open_sub: ?usize = null,
    /// Where the drag over a menu opened to drop on would drop: a line
    /// shows it before or after an entry.
    drop_at: ?struct { i: usize, where: Where } = null,

    fn height(w: *const Win, i: usize) i32 {
        return if (w.items[i].separator) w.sep_h else w.entry_h;
    }

    /// Entry `i`'s top, inside the border, or null when scrolled out.
    fn itemY(w: *const Win, i: usize) ?i32 {
        if (i < w.top or i >= w.top + w.rows) return null;
        var y: i32 = 1 + w.pad;
        for (w.top..i) |k| y += w.height(k);
        return y;
    }

    fn itemAt(w: *const Win, x: i32, y: i32) ?usize {
        const i = w.rowAt(x, y) orelse return null;
        return if (choosable(w.items[i])) i else null;
    }

    /// The entry at (x, y), whatever it is.
    fn rowAt(w: *const Win, x: i32, y: i32) ?usize {
        if (x < 1 or x >= w.width + 1) return null;
        var top: i32 = 1 + w.pad;
        for (w.top..@min(w.items.len, w.top + w.rows)) |i| {
            const h = w.height(i);
            if (y >= top and y < top + h) return i;
            top += h;
        }
        return null;
    }

    /// Keeps entry `i` in view.
    fn reveal(w: *Win, i: usize) void {
        if (i < w.top) w.top = i;
        if (i >= w.top + w.rows) w.top = i + 1 - w.rows;
    }

    fn scroll(w: *Win, by: i32) void {
        const last = w.items.len - w.rows;
        const t: i64 = std.math.clamp(@as(i64, @intCast(w.top)) + by, 0, @as(i64, @intCast(last)));
        w.top = @intCast(t);
        w.surface.redraw();
    }
};

fn choosable(it: Item) bool {
    return it.enabled and !it.separator and !it.group;
}

/// Whether a drag can drop on the entry: any it could choose, and a
/// disabled one with an id, which takes the drop into what it stands for.
fn droppable(it: Item) bool {
    return choosable(it) or (!it.separator and !it.group and it.id != 0);
}

fn cascades(it: Item) bool {
    return it.sub != null or it.nav != null;
}

/// Whether choosing the entry only opens its submenu.
fn onlyOpens(it: Item) bool {
    return it.sub != null or (it.nav != null and it.id == 0);
}

/// The next entry that can be chosen after `from` (or from the start or
/// end when null), round the ends when `wrap`.
fn nextChoosable(items: []const Item, from: ?usize, down: bool, wrap: bool) ?usize {
    const n = items.len;
    var i: usize = from orelse (if (down) n - 1 else 0);
    var first = from == null;
    for (0..n) |_| {
        if (down) {
            if (i + 1 == n and !(wrap or first)) return null;
            i = if (first) 0 else (i + 1) % n;
        } else {
            if (i == 0 and !(wrap or first)) return null;
            i = if (first) n - 1 else (i + n - 1) % n;
        }
        first = false;
        if (choosable(items[i])) return i;
    }
    return null;
}

test nextChoosable {
    const items = [_]Item{
        .{ .label = "Fruit", .group = true },
        .{ .label = "Apple", .indent = true },
        .{ .separator = true },
        .{ .label = "Pear", .enabled = false },
        .{ .label = "Plum" },
    };
    // From nothing: the first and last that can be chosen.
    try std.testing.expectEqual(@as(?usize, 1), nextChoosable(&items, null, true, false));
    try std.testing.expectEqual(@as(?usize, 4), nextChoosable(&items, null, false, false));
    // Over the separator and the disabled entry.
    try std.testing.expectEqual(@as(?usize, 4), nextChoosable(&items, 1, true, false));
    try std.testing.expectEqual(@as(?usize, 1), nextChoosable(&items, 4, false, false));
    // Round the ends only when asked.
    try std.testing.expectEqual(@as(?usize, 1), nextChoosable(&items, 4, true, true));
    try std.testing.expectEqual(@as(?usize, null), nextChoosable(&items, 4, true, false));
    try std.testing.expectEqual(@as(?usize, null), nextChoosable(&items, 1, false, false));
}

/// `label` without the underscores that mark a GTK mnemonic, "__" being
/// an underscore, allocated in `a`.
pub fn withoutMnemonic(a: std.mem.Allocator, label: []const u8) ![]u8 {
    const out = try a.alloc(u8, label.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < label.len) : (i += 1) {
        if (label[i] == '_' and i + 1 < label.len) i += 1;
        out[n] = label[i];
        n += 1;
    }
    return out[0..n];
}

test withoutMnemonic {
    const a = std.testing.allocator;
    for ([_][2][]const u8{ .{ "_Back", "Back" }, .{ "Open _Link", "Open Link" }, .{ "snake__case", "snake_case" }, .{ "trailing_", "trailing_" }, .{ "Plain", "Plain" } }) |pair| {
        const s = try withoutMnemonic(a, pair[0]);
        defer a.free(s.ptr[0..pair[0].len]);
        try std.testing.expectEqualStrings(pair[1], s);
    }
}

pub const Menus = struct {
    disp: *client.Display,
    theme: *const ui.Theme,
    /// Owns the open menus' entries and text.
    arena: std.heap.ArenaAllocator,
    stack: std.ArrayList(*Win) = .empty,
    target: ?Target = null,
    /// The window the menus opened on, and the toolkit button there that
    /// opened them, which shows pushed until they close.
    parent: ?*client.Surface = null,
    button: ?ui.Id = null,
    /// Makes the submenus of entries with `nav`.
    nav: ?struct { ctx: *anyopaque, f: NavFn } = null,
    /// The pointer moved onto an entry since the menus opened, so a release
    /// chooses: the press that opened them may still be held.
    armed: bool = false,
    /// The entry the button was pressed on in a menu, and where, until
    /// it is let go.
    held: ?struct { level: usize, i: usize, x: i32, y: i32 } = null,
    /// Opened with `openForDrop`.
    dropping: bool = false,
    /// The menus opened growing to the left (`Placement.end`), so their
    /// submenus open to the left too.
    end: bool = false,

    pub fn init(disp: *client.Display, theme: *const ui.Theme) Menus {
        return .{ .disp = disp, .theme = theme, .arena = .init(gpa) };
    }

    pub fn isOpen(m: *const Menus) bool {
        return m.stack.items.len > 0;
    }

    /// An allocator for entries that live while the menus are open.
    pub fn alloc(m: *Menus) std.mem.Allocator {
        return m.arena.allocator();
    }

    /// Opens `items` at `place` on `parent`, at least `min_w` wide, with
    /// `highlighted` lit and in view; an open menu is dismissed first.
    /// The items may live in `alloc`.
    pub fn open(m: *Menus, parent: *client.Surface, place: client.Display.Placement, items: []const Item, min_w: i32, highlighted: ?usize, target: Target) void {
        m.openAs(false, parent, place, items, min_w, highlighted, target);
    }

    /// Opens `items` as `open` does, for the program's own drag to drop
    /// on: they take no grab, which would end the drag, and the entry
    /// under the drag is lit and opens its submenu. A drop on an entry
    /// tells `Target.drop`.
    pub fn openForDrop(m: *Menus, parent: *client.Surface, place: client.Display.Placement, items: []const Item, min_w: i32, target: Target) void {
        m.openAs(true, parent, place, items, min_w, null, target);
    }

    fn openAs(m: *Menus, dropping: bool, parent: *client.Surface, place: client.Display.Placement, items: []const Item, min_w: i32, highlighted: ?usize, target: Target) void {
        if (m.target) |t| {
            m.target = null;
            m.closeWindows(0);
            m.releaseButton();
            if (t.dismissed) |d| d(t.ctx);
        }
        m.target = target;
        m.parent = parent;
        m.button = if (parent.handler.ui) |u| u.menu_button else null;
        m.armed = false;
        m.held = null;
        m.dropping = dropping;
        m.end = place.end;
        const w = m.openAt(parent, place, items, 0, min_w) orelse return m.close();
        if (highlighted) |h| if (h < items.len) {
            w.highlighted = h;
            w.reveal(h);
        };
    }

    fn openAt(m: *Menus, parent: *client.Surface, place: client.Display.Placement, items: []const Item, level: usize, min_w: i32) ?*Win {
        if (items.len == 0) return null;
        const f = m.theme.fonts.normal;
        const w = gpa.create(Win) catch return null;
        w.* = .{
            .menus = m,
            .surface = undefined,
            .items = items,
            .level = level,
            .width = 0,
            .entry_h = m.theme.metrics.row_height,
            .sep_h = 7,
            .pad = 0,
            .rows = 0,
            .has_check = false,
            .has_icon = false,
            .key_w = 0,
        };
        var lw: i32 = 0;
        var has_sub = false;
        for (items) |it| {
            if (it.check != null) w.has_check = true;
            if (it.icon != null) w.has_icon = true;
            if (cascades(it)) has_sub = true;
            if (it.key) |k| w.key_w = @max(w.key_w, ui.textWidth(f, k) + 16);
            lw = @max(lw, ui.textWidth(f, it.label) + if (it.indent) @as(i32, 12) else 0);
        }
        if (w.has_icon) w.entry_h = @max(w.entry_h, icon_px + 4);
        // From the plain row height, so every menu, and its submenus'
        // first entries beside their own, has the same.
        w.pad = @max(0, text_inset - @divTrunc(m.theme.metrics.row_height - @as(i32, @intCast(f.height)), 2));
        const right = @max(w.key_w, if (has_sub) @as(i32, arrow_space) else 0);
        const left = (if (w.has_check) @as(i32, check_space) else 0) + (if (w.has_icon) @as(i32, icon_px + 4) else 0);
        w.width = @max(min_w - 2, lw + 24 + left + right);
        w.width = @max(w.width, 80);
        var h: i32 = 0;
        const room = if (parent.room()) |r| r[1] - 2 - 2 * w.pad else std.math.maxInt(i32);
        while (w.rows < @min(items.len, max_rows)) : (w.rows += 1) {
            const next = h + w.height(w.rows);
            if (next > room and w.rows > 0) break;
            h = next;
        }
        w.surface = m.disp.popup(parent, .{
            .ctx = w,
            .paint = paint,
            .input = input,
            .close = onClose,
            .dnd = dnd,
        }, w.width + 2, h + 2 + 2 * w.pad, place, !m.dropping) catch {
            gpa.destroy(w);
            return null;
        };
        m.stack.append(gpa, w) catch {};
        return w;
    }

    /// Lets the button that opened the menus up, unless another one has
    /// opened menus since, and draws its window again.
    fn releaseButton(m: *Menus) void {
        const p = m.parent orelse return;
        m.parent = null;
        const b = m.button orelse return;
        m.button = null;
        if (!m.disp.alive(p)) return;
        const u = p.handler.ui orelse return;
        if (u.menu_button != b) return;
        u.menu_button = null;
        p.redraw();
    }

    /// Closes every menu, telling the target none was chosen.
    pub fn close(m: *Menus) void {
        m.closeWindows(0);
        m.releaseButton();
        _ = m.arena.reset(.retain_capacity);
        const t = m.target orelse return;
        m.target = null;
        if (t.dismissed) |d| d(t.ctx);
    }

    /// Closes the menus from `level` up, the deepest first.
    fn closeWindows(m: *Menus, level: usize) void {
        if (m.held) |h| if (h.level >= level) {
            m.held = null;
        };
        while (m.stack.items.len > level) {
            const w = m.stack.pop().?;
            if (m.disp.alive(w.surface)) w.surface.destroy();
            gpa.destroy(w);
        }
        if (level > 0 and m.stack.items.len == level) {
            const top = m.stack.items[level - 1];
            top.open_sub = null;
            top.surface.redraw();
        }
    }

    fn openSub(m: *Menus, w: *Win, i: usize) void {
        if (w.open_sub == i) return;
        m.closeWindows(w.level + 1);
        const it = w.items[i];
        if (!it.enabled) return;
        const items: []const Item = if (it.sub) |sub| sub else if (it.nav) |path| blk: {
            const n = m.nav orelse return;
            break :blk n.f(n.ctx, m.alloc(), path);
        } else return;
        const empty = [_]Item{.{ .label = "(empty)", .enabled = false }};
        const shown: []const Item = if (items.len == 0) m.alloc().dupe(Item, &empty) catch return else items;
        const y = w.itemY(i) orelse return;
        // Beside the entry, the borders overlapping on either side, and
        // its first entry level with this one.
        const ay = y - 1 - w.pad;
        const anchor: [4]i32 = if (m.end) .{ 1, ay, w.width, w.entry_h } else .{ 0, ay, w.width + 1, w.entry_h };
        if (m.openAt(w.surface, .{ .anchor = anchor, .beside = true, .end = m.end }, shown, w.level + 1, 0) != null) w.open_sub = i;
    }

    fn choose(m: *Menus, w: *Win, i: usize) void {
        const it = w.items[i];
        if (!choosable(it)) return;
        if (onlyOpens(it)) return m.openSub(w, i);
        const t = m.target orelse return m.close();
        // The entry lives in the arena, which closing resets.
        const arg: ?[]u8 = if (it.arg) |a| gpa.dupe(u8, a) catch null else null;
        defer if (arg) |a| gpa.free(a);
        const id = it.id;
        m.target = null;
        m.closeWindows(0);
        m.releaseButton();
        _ = m.arena.reset(.retain_capacity);
        t.choose(t.ctx, id, arg);
    }

    /// Entry `i` of `w`, held, is dragged out; the menus close.
    fn dragOut(m: *Menus, w: *Win, i: usize) void {
        m.held = null;
        const t = m.target orelse return;
        const drag = t.drag orelse return;
        m.target = null;
        drag(t.ctx, w.items[i].id, w.surface);
        m.closeWindows(0);
        m.releaseButton();
        _ = m.arena.reset(.retain_capacity);
    }

    /// A key typed while the menus are open: true when they took it.
    pub fn key(m: *Menus, sym: u32) bool {
        if (m.stack.items.len == 0) return false;
        const w = m.stack.items[m.stack.items.len - 1];
        switch (sym) {
            c.XKB_KEY_Escape => m.close(),
            c.XKB_KEY_Down, c.XKB_KEY_Up, c.XKB_KEY_Home, c.XKB_KEY_End, c.XKB_KEY_Page_Down, c.XKB_KEY_Page_Up => {
                const h = w.highlighted;
                const to: ?usize = switch (sym) {
                    c.XKB_KEY_Down => nextChoosable(w.items, h, true, true),
                    c.XKB_KEY_Up => nextChoosable(w.items, h, false, true),
                    c.XKB_KEY_Home => nextChoosable(w.items, null, true, false),
                    c.XKB_KEY_End => nextChoosable(w.items, null, false, false),
                    else => blk: {
                        // A page of entries on, stopping at the end.
                        const down = sym == c.XKB_KEY_Page_Down;
                        var i = h;
                        for (0..w.rows - 1) |_| i = nextChoosable(w.items, i, down, false) orelse break;
                        break :blk i;
                    },
                };
                const i = to orelse return true;
                w.highlighted = i;
                w.reveal(i);
                w.surface.redraw();
            },
            c.XKB_KEY_Right => if (w.highlighted) |i| {
                m.openSub(w, i);
                if (m.stack.items.len > w.level + 1) {
                    const sub = m.stack.items[w.level + 1];
                    sub.highlighted = nextChoosable(sub.items, null, true, false);
                    sub.surface.redraw();
                }
            },
            c.XKB_KEY_Left => if (w.level > 0) m.closeWindows(w.level),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (w.highlighted) |i| m.choose(w, i),
            else => {},
        }
        return true;
    }

    // ---- surface handlers ----

    fn onClose(ctx: *anyopaque) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        w.menus.close();
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const m = w.menus;
        switch (ev) {
            .motion => |p| {
                if (m.held) |h| if (h.level == w.level and (@abs(p.x - h.x) > drag_slop or @abs(p.y - h.y) > drag_slop)) {
                    return m.dragOut(w, h.i);
                };
                const i = w.itemAt(p.x, p.y);
                if (i != null) m.armed = true;
                if (i == w.highlighted) return;
                w.highlighted = i;
                w.surface.redraw();
                if (i) |idx| {
                    if (cascades(w.items[idx])) m.openSub(w, idx) else m.closeWindows(w.level + 1);
                }
            },
            .leave => if (w.open_sub == null and w.highlighted != null) {
                // Keep the entry whose submenu is open lit.
                w.highlighted = null;
                w.surface.redraw();
            },
            .press => |p| {
                m.armed = true;
                const i = w.itemAt(p.x, p.y) orelse return;
                const takes = if (m.target) |t| t.drag != null else false;
                if (w.items[i].drags and takes) m.held = .{ .level = w.level, .i = i, .x = p.x, .y = p.y };
                if (onlyOpens(w.items[i])) m.openSub(w, i);
            },
            .release => |r| {
                m.held = null;
                if (!m.armed) return;
                const i = w.itemAt(r.x, r.y) orelse return;
                m.choose(w, i);
            },
            .scroll => |s| if (w.items.len > w.rows) w.scroll(s.steps * 3),
            .key => |k| _ = m.key(k.sym),
            .focus => {},
        }
    }

    /// The program's drag over a menu opened for it to drop on.
    fn dnd(ctx: *anyopaque, ev: client.Dnd) client.DndReply {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const m = w.menus;
        if (!m.dropping) return .none;
        switch (ev) {
            .enter => |p| return dragOver(w, p.x, p.y),
            .motion => |p| return dragOver(w, p.x, p.y),
            .leave => {
                w.drop_at = null;
                if (w.open_sub == null) w.highlighted = null;
                w.surface.redraw();
                return .none;
            },
            .drop => |p| {
                _ = dragOver(w, p.x, p.y);
                const at = w.drop_at orelse return .none;
                const t = m.target orelse return .none;
                const drop = t.drop orelse return .none;
                const id = w.items[at.i].id;
                m.target = null;
                m.close();
                drop(t.ctx, id, at.where);
                return .move;
            },
        }
    }

    /// Where the drag at (x, y) would drop: an entry with a submenu is
    /// lit, and opens it, over its middle half; otherwise a line shows
    /// which side of the entry under it.
    fn dragOver(w: *Win, x: i32, y: i32) client.DndReply {
        const m = w.menus;
        const before = w.drop_at;
        const row = w.rowAt(x, y);
        const at: ?usize = if (row) |r| (if (droppable(w.items[r])) r else null) else null;
        const i = at orelse {
            w.drop_at = null;
            if (before != null) w.surface.redraw();
            return .none;
        };
        const top = w.itemY(i).?;
        const h = w.height(i);
        const dy = y - top;
        const where: Where = if (!w.items[i].enabled)
            .into
        else if (!cascades(w.items[i]))
            (if (dy < @divTrunc(h, 2)) .before else .after)
        else if (dy < @divTrunc(h, 4))
            .before
        else if (dy >= h - @divTrunc(h, 4))
            .after
        else
            .into;
        w.drop_at = .{ .i = i, .where = where };
        const lit: ?usize = if (where == .into and cascades(w.items[i])) i else null;
        if (lit != w.highlighted or before == null or before.?.i != i or before.?.where != where) w.surface.redraw();
        if (lit != w.highlighted) {
            w.highlighted = lit;
            if (lit) |idx| m.openSub(w, idx) else m.closeWindows(w.level + 1);
        }
        return .move;
    }

    fn paint(ctx: *anyopaque, frame: *ui.Paint) ?ui.Rect {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const theme = w.menus.theme;
        const pal = &theme.palette;
        const f = theme.fonts.normal;
        const fh: i32 = @intCast(f.height);
        const cv = frame.canvas();
        const all: ui.Rect = .{ .x = 0, .y = 0, .w = @intCast(frame.width), .h = @intCast(frame.height) };
        cv.fill(all, pal.menu);
        cv.outline(all, pal.outline);
        for (w.top..@min(w.items.len, w.top + w.rows)) |i| {
            const it = w.items[i];
            const y = w.itemY(i).?;
            const r: ui.Rect = .{ .x = 1, .y = y, .w = w.width, .h = w.height(i) };
            if (it.separator) {
                cv.fill(.{ .x = r.x + 4, .y = r.y + 3, .w = r.w - 8, .h = 1 }, pal.shade);
                continue;
            }
            const lit = (w.highlighted == i or w.open_sub == i) and choosable(it);
            if (lit) cv.fill(r, pal.menu_highlight);
            const col = if (!it.enabled and !it.group) pal.disabled else pal.black;
            var tx = r.x + text_inset;
            if (w.has_check) {
                if (it.check == true) ui.look.checkMark(cv, .{ .x = tx, .y = r.y + @divTrunc(r.h - check_px, 2), .w = check_px, .h = check_px }, col);
                tx += check_space;
            }
            if (w.has_icon) {
                if (it.icon) |img| frame.drawImage(cv, img, .{ .x = tx, .y = r.y + @divTrunc(r.h - icon_px, 2), .w = icon_px, .h = icon_px });
                tx += icon_px + 4;
            }
            if (it.indent) tx += 12;
            const ty = r.y + @divTrunc(r.h - fh, 2);
            const right: i32 = if (it.key != null) w.key_w else if (cascades(it)) arrow_space else 0;
            var buf: [256]u8 = undefined;
            const font = if (it.group) theme.fonts.bold else f;
            cv.text(font, .{ .x = tx, .y = ty }, col, ui.fit(font, it.label, r.x + r.w - text_inset - tx - right, &buf));
            if (it.key) |k| {
                cv.text(f, .{ .x = r.x + r.w - text_inset - ui.textWidth(f, k), .y = ty }, col, k);
            } else if (cascades(it)) {
                // Pointing the way the submenu opens.
                const ax: f32 = @floatFromInt(r.x + r.w - 12);
                const ay: f32 = @floatFromInt(r.y + @divTrunc(r.h, 2));
                if (w.menus.end) {
                    cv.triangle(.{ .{ ax + 5, ay - 4 }, .{ ax, ay }, .{ ax + 5, ay + 4 } }, col);
                } else cv.triangle(.{ .{ ax, ay - 4 }, .{ ax + 5, ay }, .{ ax, ay + 4 } }, col);
            }
        }
        // Where a drag would drop, between two entries, or at the top
        // of a disabled entry that stands for where it goes, such as an
        // empty folder's.
        if (w.drop_at) |d| if (d.where != .into or !w.items[d.i].enabled) if (w.itemY(d.i)) |y| {
            const ly = if (d.where == .after) y + w.height(d.i) - 1 else y - 1;
            cv.fill(.{ .x = 4, .y = ly, .w = w.width - 6, .h = 2 }, pal.focus);
        };
        // Where a long list is scrolled to.
        if (w.items.len > w.rows) {
            const track_h = all.h - 4;
            const n: i32 = @intCast(w.items.len);
            const kh = @max(12, @divTrunc(track_h * @as(i32, @intCast(w.rows)), n));
            const ky = 2 + @divTrunc((track_h - kh) * @as(i32, @intCast(w.top)), n - @as(i32, @intCast(w.rows)));
            cv.fill(.{ .x = all.w - 5, .y = ky, .w = 3, .h = kh }, pal.dark_gray);
        }
        return null;
    }
};
