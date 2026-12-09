//! Where waystep keeps its files, following the XDG Base Directory
//! Specification:
//!
//!   $XDG_CONFIG_HOME/waystep  the defaults domains (WindowMaker,
//!                             WMWindowAttributes, WMRootMenu, WMGLOBAL),
//!                             menu files, autostart and exitscript
//!   $XDG_STATE_HOME/waystep   the saved session (WMState) and the dialogs'
//!                             command history
//!   $XDG_CACHE_HOME/waystep   CachedPixmaps, the docked applications' icons
//!   $XDG_DATA_HOME/waystep    Icons, Pixmaps, Backgrounds, Themes, Styles
//!                             and IconSets
//!
//! The homes default to ~/.config, ~/.local/state, ~/.cache and
//! ~/.local/share; a value that is empty or not absolute is ignored, as the
//! specification says. Global defaults come from each directory of
//! $XDG_CONFIG_DIRS (default /etc/xdg) with "/waystep", then the install
//! prefix's etc/waystep. Data is also searched for in each directory of
//! $XDG_DATA_DIRS (default /usr/local/share:/usr/share) with "/waystep".
//!
//! The environment and home directory are parameters so tests never look
//! at the real ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const app = "waystep";

pub const Kind = enum {
    config,
    state,
    cache,
    data,

    fn variable(k: Kind) []const u8 {
        return switch (k) {
            .config => "XDG_CONFIG_HOME",
            .state => "XDG_STATE_HOME",
            .cache => "XDG_CACHE_HOME",
            .data => "XDG_DATA_HOME",
        };
    }

    fn fallback(k: Kind) []const u8 {
        return switch (k) {
            .config => "/.config",
            .state => "/.local/state",
            .cache => "/.cache",
            .data => "/.local/share",
        };
    }
};

fn absolute(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len > 0 and s[0] == '/') s else null;
}

/// waystep's directory of `kind` under the user's home, such as
/// ~/.config/waystep.
pub fn userDir(gpa: Allocator, env: *const Environ.Map, home: []const u8, kind: Kind) ![]u8 {
    if (absolute(env.get(kind.variable()))) |base| return std.mem.concat(gpa, u8, &.{ std.mem.trimEnd(u8, base, "/"), "/", app });
    return std.mem.concat(gpa, u8, &.{ home, kind.fallback(), "/", app });
}

/// The user file of a defaults domain: WMState is saved state, every other
/// domain is configuration.
pub fn userDefaultsPath(gpa: Allocator, env: *const Environ.Map, home: []const u8, domain: []const u8) ![]u8 {
    const kind: Kind = if (std.mem.eql(u8, domain, "WMState")) .state else .config;
    const dir = try userDir(gpa, env, home, kind);
    defer gpa.free(dir);
    return std.mem.concat(gpa, u8, &.{ dir, "/", domain });
}

/// The system directories of $XDG_CONFIG_DIRS or $XDG_DATA_DIRS that are
/// absolute, or the specification's defaults.
fn systemDirs(env: *const Environ.Map, comptime which: enum { config, data }) std.mem.TokenIterator(u8, .scalar) {
    const name, const default = switch (which) {
        .config => .{ "XDG_CONFIG_DIRS", "/etc/xdg" },
        .data => .{ "XDG_DATA_DIRS", "/usr/local/share:/usr/share" },
    };
    const list = env.get(name) orelse "";
    return std.mem.tokenizeScalar(u8, if (list.len > 0) list else default, ':');
}

fn exists(gpa: Allocator, path: []const u8) bool {
    const z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(z);
    return std.c.access(z.ptr, std.c.F_OK) == 0;
}

/// The global file `name` (a defaults domain or GlobalMenu.pre/post): the
/// first $XDG_CONFIG_DIRS/waystep/<name> that exists, else
/// <pkgconfdir>/<name>.
pub fn globalDefaultsPath(gpa: Allocator, env: *const Environ.Map, pkgconfdir: []const u8, name: []const u8) ![]u8 {
    var it = systemDirs(env, .config);
    while (it.next()) |dir| {
        if (dir[0] != '/') continue;
        const path = try std.mem.concat(gpa, u8, &.{ dir, "/", app, "/", name });
        if (exists(gpa, path)) return path;
        gpa.free(path);
    }
    return std.mem.concat(gpa, u8, &.{ pkgconfdir, "/", name });
}

/// A ':'-separated search path for images: `subdirs` of the user data
/// directory, the icon cache, `configured` (IconPath or PixmapPath), then
/// `subdirs` of each $XDG_DATA_DIRS/waystep.
pub fn searchPath(gpa: Allocator, env: *const Environ.Map, home: []const u8, subdirs: []const []const u8, configured: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const data = try userDir(gpa, env, home, .data);
    defer gpa.free(data);
    for (subdirs) |sub| try out.print(gpa, "{s}/{s}:", .{ data, sub });
    const cache = try userDir(gpa, env, home, .cache);
    defer gpa.free(cache);
    try out.print(gpa, "{s}/CachedPixmaps", .{cache});
    if (configured.len > 0) try out.print(gpa, ":{s}", .{configured});
    var it = systemDirs(env, .data);
    while (it.next()) |dir| {
        if (dir[0] != '/') continue;
        const base = std.mem.trimEnd(u8, dir, "/");
        for (subdirs) |sub| try out.print(gpa, ":{s}/{s}/{s}", .{ base, app, sub });
    }
    return out.toOwnedSlice(gpa);
}

/// The subdirectories IconPath and PixmapPath search, as Window Maker's
/// defaults list them under ~/GNUstep/Library.
pub const icon_dirs = [_][]const u8{ "Icons", "Pixmaps" };
pub const pixmap_dirs = [_][]const u8{ "Pixmaps", "Backgrounds" };

const testing = std.testing;

test "the user directories without the XDG variables" {
    const gpa = testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const home = "/home/test";
    const expected = [_]struct { Kind, []const u8 }{
        .{ .config, "/home/test/.config/waystep" },
        .{ .state, "/home/test/.local/state/waystep" },
        .{ .cache, "/home/test/.cache/waystep" },
        .{ .data, "/home/test/.local/share/waystep" },
    };
    for (expected) |e| {
        const p = try userDir(gpa, &env, home, e[0]);
        defer gpa.free(p);
        try testing.expectEqualStrings(e[1], p);
    }
    const wm = try userDefaultsPath(gpa, &env, home, "WindowMaker");
    defer gpa.free(wm);
    try testing.expectEqualStrings("/home/test/.config/waystep/WindowMaker", wm);
    const st = try userDefaultsPath(gpa, &env, home, "WMState");
    defer gpa.free(st);
    try testing.expectEqualStrings("/home/test/.local/state/waystep/WMState", st);
}

test "the user directories follow the XDG variables, ignoring relative and empty ones" {
    const gpa = testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/cfg");
    try env.put("XDG_STATE_HOME", "relative/state");
    try env.put("XDG_CACHE_HOME", "");
    try env.put("XDG_DATA_HOME", "/data/");
    const home = "/h";
    const expected = [_]struct { Kind, []const u8 }{
        .{ .config, "/cfg/waystep" },
        .{ .state, "/h/.local/state/waystep" },
        .{ .cache, "/h/.cache/waystep" },
        .{ .data, "/data/waystep" },
    };
    for (expected) |e| {
        const p = try userDir(gpa, &env, home, e[0]);
        defer gpa.free(p);
        try testing.expectEqualStrings(e[1], p);
    }
    const menu = try userDefaultsPath(gpa, &env, home, "WMRootMenu");
    defer gpa.free(menu);
    try testing.expectEqualStrings("/cfg/waystep/WMRootMenu", menu);
}

test "global defaults come from XDG_CONFIG_DIRS before the install prefix" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "b/waystep");
    try tmp.dir.writeFile(io, .{ .sub_path = "b/waystep/WindowMaker", .data = "{}" });

    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const dirs = try std.fmt.allocPrint(gpa, "{s}/a:relative:{s}/b", .{ root, root });
    defer gpa.free(dirs);
    try env.put("XDG_CONFIG_DIRS", dirs);

    const found = try globalDefaultsPath(gpa, &env, "/prefix/etc/waystep", "WindowMaker");
    defer gpa.free(found);
    const want = try std.fmt.allocPrint(gpa, "{s}/b/waystep/WindowMaker", .{root});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, found);

    const missing = try globalDefaultsPath(gpa, &env, "/prefix/etc/waystep", "WMRootMenu");
    defer gpa.free(missing);
    try testing.expectEqualStrings("/prefix/etc/waystep/WMRootMenu", missing);
}

test "image search paths surround the configured list with the XDG data directories" {
    const gpa = testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const plain = try searchPath(gpa, &env, "/h", &icon_dirs, "~/pixmaps");
    defer gpa.free(plain);
    try testing.expectEqualStrings("/h/.local/share/waystep/Icons:/h/.local/share/waystep/Pixmaps:/h/.cache/waystep/CachedPixmaps:" ++
        "~/pixmaps:/usr/local/share/waystep/Icons:/usr/local/share/waystep/Pixmaps:/usr/share/waystep/Icons:/usr/share/waystep/Pixmaps", plain);

    try env.put("XDG_DATA_HOME", "/d");
    try env.put("XDG_CACHE_HOME", "/c");
    try env.put("XDG_DATA_DIRS", "/s1/:rel");
    const set = try searchPath(gpa, &env, "/h", &pixmap_dirs, "");
    defer gpa.free(set);
    try testing.expectEqualStrings("/d/waystep/Pixmaps:/d/waystep/Backgrounds:/c/waystep/CachedPixmaps:" ++
        "/s1/waystep/Pixmaps:/s1/waystep/Backgrounds", set);
}
