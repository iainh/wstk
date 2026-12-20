//! The files that draw icons in the user's icon theme, found as the
//! freedesktop icon theme specification finds them: the theme, the themes
//! it inherits, any fallbacks the program names, then hicolor, each
//! searched in $XDG_DATA_HOME/icons, ~/.icons and every
//! $XDG_DATA_DIRS/icons, then in the pixmaps directories. Each theme's
//! files are listed once, on its first lookup, so later lookups are hash
//! lookups. Loading and drawing the files is left to the program.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const gtk_settings = @import("gtk_settings.zig");

const Kind = enum { fixed, scalable, threshold };

const SubDir = struct {
    path: []const u8,
    size: u32,
    min: u32,
    max: u32,
    threshold: u32,
    scale: u32,
    kind: Kind,

    /// DirectorySizeDistance, in device pixels.
    fn distance(d: SubDir, px: u32) u32 {
        const s = d.size * d.scale;
        return switch (d.kind) {
            .fixed => if (s > px) s - px else px - s,
            .scalable => if (px < d.min * d.scale) d.min * d.scale - px else if (px > d.max * d.scale) px - d.max * d.scale else 0,
            .threshold => if (px + d.threshold * d.scale < s) s - d.threshold * d.scale - px else if (px > s + d.threshold * d.scale) px - s - d.threshold * d.scale else 0,
        };
    }
};

const Ext = enum { svg, png, xpm };
const Hit = struct { root: u16, dir: u16, ext: Ext };

const Theme = struct {
    name: []const u8,
    roots: std.ArrayList([]const u8) = .empty,
    dirs: std.ArrayList(SubDir) = .empty,
    inherits: std.ArrayList([]const u8) = .empty,
    /// Icon name to where it is, filled on the first lookup.
    index: ?std.StringHashMapUnmanaged(std.ArrayList(Hit)) = null,
};

pub const Lookup = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    /// The themes to search, in order, ending with hicolor.
    chain: std.ArrayList(*Theme) = .empty,
    pixmap_dirs: std.ArrayList([]const u8) = .empty,

    /// A lookup in `theme`, the themes it inherits, then `fallbacks` and
    /// hicolor.
    pub fn init(gpa: Allocator, io: Io, env: *const Environ.Map, home: []const u8, theme: []const u8, fallbacks: []const []const u8) Lookup {
        var l: Lookup = .{ .arena = .init(gpa), .io = io };
        const a = l.arena.allocator();
        var bases: std.ArrayList([]const u8) = .empty;
        if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0) bases.append(a, std.fs.path.join(a, &.{ d, "icons" }) catch d) catch {};
        if (bases.items.len == 0) bases.append(a, std.fs.path.join(a, &.{ home, ".local/share/icons" }) catch "") catch {};
        bases.append(a, std.fs.path.join(a, &.{ home, ".icons" }) catch "") catch {};
        const dd = env.get("XDG_DATA_DIRS") orelse "";
        var it = std.mem.tokenizeScalar(u8, if (dd.len > 0) dd else "/usr/local/share:/usr/share", ':');
        while (it.next()) |d| {
            bases.append(a, std.fs.path.join(a, &.{ d, "icons" }) catch continue) catch {};
            l.pixmap_dirs.append(a, std.fs.path.join(a, &.{ d, "pixmaps" }) catch continue) catch {};
        }
        l.addTheme(bases.items, theme, 0);
        for (fallbacks) |n| l.addTheme(bases.items, n, 0);
        l.addTheme(bases.items, "hicolor", 0);
        return l;
    }

    pub fn deinit(l: *Lookup) void {
        l.arena.deinit();
    }

    fn addTheme(l: *Lookup, bases: []const []const u8, name: []const u8, depth: u32) void {
        if (depth > 6 or name.len == 0) return;
        for (l.chain.items) |t| if (std.mem.eql(u8, t.name, name)) return;
        const a = l.arena.allocator();
        const t = a.create(Theme) catch return;
        t.* = .{ .name = a.dupe(u8, name) catch return };
        var have_index = false;
        for (bases) |b| {
            const root = std.fs.path.join(a, &.{ b, name }) catch continue;
            const st = Io.Dir.cwd().statFile(l.io, root, .{}) catch continue;
            if (st.kind != .directory) continue;
            t.roots.append(a, root) catch continue;
            if (have_index) continue;
            const ip = std.fs.path.join(a, &.{ root, "index.theme" }) catch continue;
            const data = Io.Dir.cwd().readFileAlloc(l.io, ip, a, .limited(1 << 20)) catch continue;
            parseIndex(a, t, data);
            have_index = true;
        }
        if (!have_index) return;
        l.chain.append(a, t) catch return;
        // Inherited themes come right after; hicolor always last.
        for (t.inherits.items) |p| if (!std.mem.eql(u8, p, "hicolor")) l.addTheme(bases, p, depth + 1);
    }

    /// The file of icon `name` nearest `px` device pixels, written to
    /// `buf`; null when no theme has it.
    pub fn find(l: *Lookup, name: []const u8, px: u32, buf: []u8) ?[:0]const u8 {
        for (l.chain.items) |t| {
            const idx = l.indexOf(t);
            const hits = idx.get(name) orelse continue;
            var best: ?Hit = null;
            var best_d: u32 = std.math.maxInt(u32);
            for (hits.items) |h| {
                const d = t.dirs.items[h.dir];
                var dist = d.distance(px);
                // Icons drawn for a bigger scale are drawn for a smaller
                // size, with less detail: of two equally near, the
                // unscaled one. But one with the pixels asked for beats
                // a smaller one that would have to be enlarged.
                dist = dist *| 2 +| @intFromBool(d.scale != 1);
                // Equally far: a vector icon, then a bigger one.
                if (h.ext != .svg) dist = dist *| 2 +| 1;
                if (dist < best_d or (dist == best_d and best != null and d.size > t.dirs.items[best.?.dir].size)) {
                    best = h;
                    best_d = dist;
                }
            }
            const h = best orelse continue;
            return std.fmt.bufPrintSentinel(buf, "{s}/{s}/{s}.{t}", .{ t.roots.items[h.root], t.dirs.items[h.dir].path, name, h.ext }, 0) catch null;
        }
        for (l.pixmap_dirs.items) |d| for ([_][]const u8{ "svg", "png", "xpm" }) |ext| {
            const p = std.fmt.bufPrintSentinel(buf, "{s}/{s}.{s}", .{ d, name, ext }, 0) catch continue;
            const st = Io.Dir.cwd().statFile(l.io, p, .{}) catch continue;
            if (st.kind == .file) return p;
        };
        return null;
    }

    fn indexOf(l: *Lookup, t: *Theme) *std.StringHashMapUnmanaged(std.ArrayList(Hit)) {
        if (t.index) |*i| return i;
        const a = l.arena.allocator();
        t.index = .empty;
        const idx = &t.index.?;
        for (t.roots.items, 0..) |root, ri| for (t.dirs.items, 0..) |sd, di| {
            var pbuf: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ root, sd.path }) catch continue;
            var dir = Io.Dir.cwd().openDir(l.io, p, .{ .iterate = true }) catch continue;
            defer dir.close(l.io);
            var it = dir.iterate();
            while (it.next(l.io) catch null) |de| {
                const dot = std.mem.lastIndexOfScalar(u8, de.name, '.') orelse continue;
                const ext = std.meta.stringToEnum(Ext, de.name[dot + 1 ..]) orelse continue;
                const gop = idx.getOrPut(a, de.name[0..dot]) catch continue;
                if (!gop.found_existing) {
                    gop.key_ptr.* = a.dupe(u8, de.name[0..dot]) catch {
                        idx.removeByPtr(gop.key_ptr);
                        continue;
                    };
                    gop.value_ptr.* = .empty;
                }
                gop.value_ptr.append(a, .{ .root = @intCast(ri), .dir = @intCast(di), .ext = ext }) catch {};
            }
        };
        return idx;
    }
};

fn parseIndex(a: Allocator, t: *Theme, data: []const u8) void {
    var dir_names: std.ArrayList([]const u8) = .empty;
    var group: []const u8 = "";
    // Values per group, read in one pass.
    const Info = struct { size: u32 = 0, min: u32 = 0, max: u32 = 0, threshold: u32 = 2, scale: u32 = 1, kind: Kind = .threshold };
    var infos: std.StringHashMapUnmanaged(Info) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            group = std.mem.trim(u8, line, "[]");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " ");
        const v = std.mem.trim(u8, line[eq + 1 ..], " ");
        if (std.mem.eql(u8, group, "Icon Theme")) {
            if (std.mem.eql(u8, k, "Directories") or std.mem.eql(u8, k, "ScaledDirectories")) {
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |d| dir_names.append(a, a.dupe(u8, d) catch continue) catch {};
            } else if (std.mem.eql(u8, k, "Inherits")) {
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |d| t.inherits.append(a, a.dupe(u8, std.mem.trim(u8, d, " ")) catch continue) catch {};
            }
            continue;
        }
        const gop = infos.getOrPut(a, group) catch continue;
        if (!gop.found_existing) {
            gop.key_ptr.* = a.dupe(u8, group) catch continue;
            gop.value_ptr.* = .{};
        }
        const n = std.fmt.parseInt(u32, v, 10) catch 0;
        const info = gop.value_ptr;
        if (std.mem.eql(u8, k, "Size")) info.size = n else if (std.mem.eql(u8, k, "MinSize")) info.min = n else if (std.mem.eql(u8, k, "MaxSize")) info.max = n else if (std.mem.eql(u8, k, "Threshold")) info.threshold = n else if (std.mem.eql(u8, k, "Scale")) info.scale = @max(1, n) else if (std.mem.eql(u8, k, "Type")) {
            info.kind = if (std.ascii.eqlIgnoreCase(v, "Fixed")) .fixed else if (std.ascii.eqlIgnoreCase(v, "Scalable")) .scalable else .threshold;
        }
    }
    for (dir_names.items) |d| {
        const info = infos.get(d) orelse continue;
        if (info.size == 0) continue;
        t.dirs.append(a, .{
            .path = d,
            .size = info.size,
            .min = if (info.min > 0) info.min else info.size,
            .max = if (info.max > 0) info.max else info.size,
            .threshold = info.threshold,
            .scale = info.scale,
            .kind = info.kind,
        }) catch {};
    }
}

/// The icon theme the user chose, copied with `gpa`: $WAYSTEP_ICON_THEME,
/// GTK's gtk-icon-theme-name, KDE's [Icons] Theme, else Adwaita.
pub fn userTheme(gpa: Allocator, io: Io, env: *const Environ.Map, home: []const u8) ![]u8 {
    if (env.get("WAYSTEP_ICON_THEME")) |t| if (t.len > 0) return gpa.dupe(u8, t);
    const cfg = try gtk_settings.configHome(gpa, env, home);
    defer gpa.free(cfg);
    const files = gtk_settings.files ++ .{"kdeglobals"};
    for (files) |f| {
        const p = try std.fs.path.join(gpa, &.{ cfg, f });
        defer gpa.free(p);
        const data = Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(data);
        const kde = std.mem.eql(u8, f, "kdeglobals");
        const v = gtk_settings.iniValue(data, if (kde) "Icons" else "Settings", if (kde) "Theme" else "gtk-icon-theme-name") orelse continue;
        if (v.len > 0) return gpa.dupe(u8, v);
    }
    return gpa.dupe(u8, "Adwaita");
}

test "size distance" {
    const fixed: SubDir = .{ .path = "", .size = 32, .min = 32, .max = 32, .threshold = 2, .scale = 1, .kind = .fixed };
    try std.testing.expectEqual(@as(u32, 16), fixed.distance(48));
    const sc: SubDir = .{ .path = "", .size = 128, .min = 8, .max = 512, .threshold = 2, .scale = 1, .kind = .scalable };
    try std.testing.expectEqual(@as(u32, 0), sc.distance(48));
    const th: SubDir = .{ .path = "", .size = 32, .min = 32, .max = 32, .threshold = 2, .scale = 1, .kind = .threshold };
    try std.testing.expectEqual(@as(u32, 0), th.distance(34));
    try std.testing.expectEqual(@as(u32, 1), th.distance(35));
    try std.testing.expectEqual(@as(u32, 1), th.distance(29));
}

test "icons come from the theme, then the themes it inherits, then hicolor" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const index =
        \\[Icon Theme]
        \\Inherits={s}
        \\Directories=16x16/apps,16x16@2/apps,48x48/apps
        \\[16x16/apps]
        \\Size=16
        \\Type=Fixed
        \\[16x16@2/apps]
        \\Size=16
        \\Scale=2
        \\Type=Fixed
        \\[48x48/apps]
        \\Size=48
        \\Type=Fixed
        \\
    ;
    var buf: [256]u8 = undefined;
    var ibuf: [512]u8 = undefined;
    for ([_][2][]const u8{ .{ "Mine", "Base" }, .{ "Base", "hicolor" }, .{ "hicolor", "" } }) |th| {
        try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "icons/{s}/16x16/apps", .{th[0]}));
        try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "icons/{s}/16x16@2/apps", .{th[0]}));
        try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "icons/{s}/48x48/apps", .{th[0]}));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "icons/{s}/index.theme", .{th[0]}), .data = try std.fmt.bufPrint(&ibuf, index, .{th[1]}) });
    }
    for ([_][]const u8{
        "Mine/16x16/apps/both.png", "Mine/48x48/apps/both.png", // the theme's own, at each size
        "Base/48x48/apps/both.svg", "Base/48x48/apps/inherited.png", // its parent's
        "hicolor/16x16/apps/inherited.png", "hicolor/16x16/apps/last.png",
        "Mine/16x16/apps/sharp.png", "Mine/16x16@2/apps/sharp.png", // a 2x copy
        "Mine/48x48/apps/sharp.png",
    }) |f| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "icons/{s}", .{f}), .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    var env: Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", "/nonexistent");
    var l: Lookup = .init(t.allocator, io, &env, "/nonexistent", "Mine", &.{});
    defer l.deinit();

    var out: [std.fs.max_path_bytes]u8 = undefined;
    const tail = struct {
        fn of(p: ?[:0]const u8, r: []const u8) []const u8 {
            return p.?[r.len + "/icons/".len ..];
        }
    }.of;
    // The theme's own icon at the size nearest the one asked for, though
    // its parent draws one as a vector.
    try t.expectEqualStrings("Mine/48x48/apps/both.png", tail(l.find("both", 40, &out), root));
    try t.expectEqualStrings("Mine/16x16/apps/both.png", tail(l.find("both", 20, &out), root));
    // The parent before hicolor, even at a farther size.
    try t.expectEqualStrings("Base/48x48/apps/inherited.png", tail(l.find("inherited", 16, &out), root));
    try t.expectEqualStrings("hicolor/16x16/apps/last.png", tail(l.find("last", 48, &out), root));
    try t.expect(l.find("missing", 48, &out) == null);
    // 32 device pixels: the icon drawn at 2x, not 16 pixels enlarged.
    try t.expectEqualStrings("Mine/16x16@2/apps/sharp.png", tail(l.find("sharp", 32, &out), root));
    // 16: the one drawn for that size, not the 2x one shrunk.
    try t.expectEqualStrings("Mine/16x16/apps/sharp.png", tail(l.find("sharp", 16, &out), root));
}

test "the user's icon theme: GTK 4's, then GTK 3's, then KDE's" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    try tmp.dir.createDirPath(io, "gtk-3.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = "[Settings]\ngtk-icon-theme-name=Papirus\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kdeglobals", .data = "[Icons]\nTheme=breeze\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    var env: Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", root);
    const name = try userTheme(t.allocator, io, &env, "/nonexistent");
    defer t.allocator.free(name);
    try t.expectEqualStrings("Papirus", name);
    try env.put("WAYSTEP_ICON_THEME", "Mine");
    const forced = try userTheme(t.allocator, io, &env, "/nonexistent");
    defer t.allocator.free(forced);
    try t.expectEqualStrings("Mine", forced);
}
