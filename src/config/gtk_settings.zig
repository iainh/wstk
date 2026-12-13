//! The desktop's font as GTK keeps it, so WayStep's programs draw text
//! in the font GTK and Qt programs use: gtk-font-name in GTK's
//! settings.ini ($XDG_CONFIG_HOME/gtk-4.0, then gtk-3.0), a Pango name
//! such as "Noto Sans Bold 10" with its size in points. A point is
//! 96/72 of a logical pixel, as GTK takes it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const linux = std.os.linux;
const wings = @import("../ui/wings.zig");

/// GTK's settings files, in the order GTK 4 and then GTK 3 programs
/// read them.
pub const files = [_][]const u8{ "gtk-4.0/settings.ini", "gtk-3.0/settings.ini" };

/// A Pango font name read: slices of the text it was read from.
pub const PangoFont = struct {
    family: []const u8,
    bold: bool = false,
    italic: bool = false,
    /// In points; null when the name gives none.
    points: ?f64 = null,

    /// The size in logical pixels, rounded.
    pub fn pixels(f: PangoFont) ?u32 {
        const pt = f.points orelse return null;
        return @intFromFloat(@max(1, @round(pt * 96 / 72)));
    }
};

/// Reads a Pango font name: the family, then style words (Bold, Italic,
/// Oblique; Regular and Normal are ignored), then the size in points or
/// in pixels ("13px"). A comma may end the family, as KDE writes it.
pub fn parsePango(text: []const u8) ?PangoFont {
    var rest = std.mem.trim(u8, text, " \t");
    var f: PangoFont = .{ .family = "" };
    if (std.mem.lastIndexOfAny(u8, rest, " ,")) |i| {
        const last = rest[i + 1 ..];
        const px = std.mem.endsWith(u8, last, "px");
        if (std.fmt.parseFloat(f64, if (px) last[0 .. last.len - 2] else last)) |n| {
            // Sizes past 1000 points (or inf) are taken as no size.
            if (n > 0 and n <= 1000) f.points = if (px) n * 72 / 96 else n;
            rest = std.mem.trimEnd(u8, rest[0..i], " ,");
        } else |_| {}
    }
    while (std.mem.lastIndexOfScalar(u8, rest, ' ')) |i| {
        const word = rest[i + 1 ..];
        if (std.ascii.eqlIgnoreCase(word, "bold")) {
            f.bold = true;
        } else if (std.ascii.eqlIgnoreCase(word, "italic") or std.ascii.eqlIgnoreCase(word, "oblique")) {
            f.italic = true;
        } else if (!std.ascii.eqlIgnoreCase(word, "regular") and !std.ascii.eqlIgnoreCase(word, "normal")) break;
        rest = std.mem.trimEnd(u8, rest[0..i], " ,");
    }
    if (rest.len == 0) return null;
    f.family = rest;
    return f;
}

/// The value of `key` in `group` of an ini file.
pub fn iniValue(data: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, std.mem.trim(u8, line, "[]"), group);
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key)) return std.mem.trim(u8, line[eq + 1 ..], " \t\"");
    }
    return null;
}

/// The user's configuration directory: $XDG_CONFIG_HOME when absolute,
/// else ~/.config.
pub fn configHome(gpa: Allocator, env: *const Environ.Map, home: []const u8) ![]u8 {
    if (env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0 and d[0] == '/') return gpa.dupe(u8, d);
    return std.fs.path.join(gpa, &.{ home, ".config" });
}

/// GTK's gtk-font-name, from the first settings file that sets it,
/// copied with `gpa`; null when none does.
pub fn readFontName(gpa: Allocator, io: std.Io, env: *const Environ.Map, home: []const u8) ?[]u8 {
    const cfg = configHome(gpa, env, home) catch return null;
    defer gpa.free(cfg);
    for (files) |sub| {
        const path = std.fs.path.join(gpa, &.{ cfg, sub }) catch continue;
        defer gpa.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(data);
        const v = iniValue(data, "Settings", "gtk-font-name") orelse continue;
        if (parsePango(v) == null) continue;
        return gpa.dupe(u8, v) catch null;
    }
    return null;
}

/// WINGs' fonts from a Pango name: SystemFont and BoldSystemFont as the
/// family and style without a size, so programs can still ask for larger
/// and smaller text, and DefaultFontSize as the size in pixels. The
/// names are allocated with `gpa`.
pub fn fontConfigFrom(gpa: Allocator, pango: []const u8) ?wings.FontConfig {
    const f = parsePango(pango) orelse return null;
    var cfg: wings.FontConfig = .{
        .system_font = fontconfigName(gpa, f.family, f.bold, f.italic) catch return null,
        .bold_system_font = fontconfigName(gpa, f.family, true, f.italic) catch return null,
    };
    if (f.pixels()) |px| cfg.default_font_size = @intCast(px);
    return cfg;
}

/// WINGs' fonts from GTK's font, or null when GTK's settings set none.
pub fn fontConfig(gpa: Allocator, io: std.Io, env: *const Environ.Map, home: []const u8) ?wings.FontConfig {
    const name = readFontName(gpa, io, env, home) orelse return null;
    defer gpa.free(name);
    return fontConfigFrom(gpa, name);
}

/// Watches GTK's settings files, so a program can follow a change to the
/// font while it runs, as GTK programs do. Poll `fd`; when it is
/// readable, `changed` says whether the font is different.
pub const Watcher = struct {
    fd: i32 = -1,
    cfg: []u8 = &.{},
    /// gtk-font-name when last read.
    last: ?[]u8 = null,

    pub fn init(gpa: Allocator, io: std.Io, env: *const Environ.Map, home: []const u8) Watcher {
        var w: Watcher = .{ .last = readFontName(gpa, io, env, home) };
        w.cfg = configHome(gpa, env, home) catch return w;
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return w;
        w.fd = @intCast(rc);
        w.addWatches(gpa);
        return w;
    }

    pub fn deinit(w: *Watcher, gpa: Allocator) void {
        if (w.fd >= 0) _ = linux.close(w.fd);
        gpa.free(w.cfg);
        if (w.last) |l| gpa.free(l);
        w.* = .{};
    }

    /// The configuration directory, for the GTK directories being made,
    /// and the GTK directories that exist, for their files being written
    /// (GTK and this toolkit write a new file and rename it over).
    fn addWatches(w: *Watcher, gpa: Allocator) void {
        const dir_mask = linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.ONLYDIR;
        const file_mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE | linux.IN.ONLYDIR;
        const top = gpa.dupeSentinel(u8, w.cfg, 0) catch return;
        defer gpa.free(top);
        _ = linux.inotify_add_watch(w.fd, top.ptr, dir_mask);
        for (files) |f| {
            const dir = std.fs.path.dirname(f).?;
            const p = std.fs.path.joinZ(gpa, &.{ w.cfg, dir }) catch continue;
            defer gpa.free(p);
            _ = linux.inotify_add_watch(w.fd, p.ptr, file_mask);
        }
    }

    /// Reads the events waiting, and whether gtk-font-name is now
    /// different from when last read.
    pub fn changed(w: *Watcher, gpa: Allocator, io: std.Io, env: *const Environ.Map, home: []const u8) bool {
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const rc = linux.read(w.fd, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        }
        // A GTK directory may have been made since.
        w.addWatches(gpa);
        const now = readFontName(gpa, io, env, home);
        const same = if (now != null and w.last != null) std.mem.eql(u8, now.?, w.last.?) else now == null and w.last == null;
        if (same) {
            if (now) |n| gpa.free(n);
            return false;
        }
        if (w.last) |l| gpa.free(l);
        w.last = now;
        return true;
    }
};

/// A fontconfig name for the family and style, with the family's special
/// characters escaped.
fn fontconfigName(gpa: Allocator, family: []const u8, bold: bool, italic: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (family) |ch| {
        if (ch == '\\' or ch == '-' or ch == ':' or ch == ',') try out.append(gpa, '\\');
        try out.append(gpa, ch);
    }
    if (bold) try out.appendSlice(gpa, ":bold");
    if (italic) try out.appendSlice(gpa, ":italic");
    return out.toOwnedSlice(gpa);
}

test "Pango names as GTK and KDE write them" {
    const t = std.testing;
    // KDE: a comma and two spaces before the size.
    const kde = parsePango("Noto Sans,  10").?;
    try t.expectEqualStrings("Noto Sans", kde.family);
    try t.expectEqual(@as(?u32, 13), kde.pixels());
    try t.expect(!kde.bold and !kde.italic);

    const styled = parsePango("DejaVu Sans Mono Bold Italic 12").?;
    try t.expectEqualStrings("DejaVu Sans Mono", styled.family);
    try t.expectEqual(@as(?u32, 16), styled.pixels());
    try t.expect(styled.bold and styled.italic);

    // A family ending in a number keeps it when a size follows.
    const num = parsePango("Source Han Sans 2 11px").?;
    try t.expectEqualStrings("Source Han Sans 2", num.family);
    try t.expectEqual(@as(?u32, 11), num.pixels());

    const bare = parsePango("Cantarell").?;
    try t.expectEqualStrings("Cantarell", bare.family);
    try t.expectEqual(@as(?u32, null), bare.pixels());
}

test "GTK's font becomes WINGs' system fonts" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const cfg = fontConfigFrom(arena.allocator(), "Noto-Sans: X Italic 9").?;
    try t.expectEqualStrings("Noto\\-Sans\\: X:italic", cfg.system_font);
    try t.expectEqualStrings("Noto\\-Sans\\: X:bold:italic", cfg.bold_system_font);
    try t.expectEqual(@as(i32, 12), cfg.default_font_size);
    // Without a size, WINGs' default size stays.
    try t.expectEqual(@as(i32, 12), fontConfigFrom(arena.allocator(), "Cantarell").?.default_font_size);
}

test "the first settings file that names a font wins" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    try tmp.dir.createDirPath(io, "cfg/gtk-4.0");
    try tmp.dir.createDirPath(io, "cfg/gtk-3.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/gtk-4.0/settings.ini", .data = "[Settings]\ngtk-icon-theme-name=x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/gtk-3.0/settings.ini", .data = "[Settings]\ngtk-font-name = Sans 14\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    const cfg_dir = try std.fs.path.join(t.allocator, &.{ root, "cfg" });
    defer t.allocator.free(cfg_dir);
    var env: Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", cfg_dir);
    const name = readFontName(t.allocator, io, &env, "/nonexistent").?;
    defer t.allocator.free(name);
    try t.expectEqualStrings("Sans 14", name);

    try env.put("XDG_CONFIG_HOME", "/nonexistent");
    try t.expect(readFontName(t.allocator, io, &env, "/nonexistent") == null);
}

test "the watcher sees the font change, even in a directory made later" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    var env: Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", root);
    var w: Watcher = .init(t.allocator, io, &env, "/nonexistent");
    defer w.deinit(t.allocator);
    try t.expect(w.fd >= 0 and w.last == null);

    // GTK's directory does not exist yet: making it is seen.
    try tmp.dir.createDirPath(io, "gtk-3.0");
    try t.expect(!w.changed(t.allocator, io, &env, "/nonexistent"));
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = "[Settings]\ngtk-font-name=Sans 12\n" });
    var pfd = [_]linux.pollfd{.{ .fd = w.fd, .events = linux.POLL.IN, .revents = 0 }};
    try t.expectEqual(@as(usize, 1), linux.poll(&pfd, 1, 1000));
    try t.expect(w.changed(t.allocator, io, &env, "/nonexistent"));
    try t.expectEqualStrings("Sans 12", w.last.?);

    // Written again unchanged: no change.
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = "[Settings]\ngtk-font-name=Sans 12\n" });
    try t.expect(!w.changed(t.allocator, io, &env, "/nonexistent"));
}
