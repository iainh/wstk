//! Where waystep keeps its files, following the XDG Base Directory
//! Specification:
//!
//!   $XDG_CONFIG_HOME/waystep  the defaults domains (Settings,
//!                             WindowAttributes, RootMenu, Global), menu
//!                             files, autostart and exitscript
//!   $XDG_STATE_HOME/waystep   the saved session (State) and the dialogs'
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
const log = std.log.scoped(.config);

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

/// The defaults domains Window Maker named, with their WayStep names.
/// Configurations from before the rename, Window Maker's ~/GNUstep and
/// scripts written for its tools use the old names.
pub const renamed_domains = [_]struct { old: []const u8, new: []const u8 }{
    .{ .old = "WindowMaker", .new = "Settings" },
    .{ .old = "WMWindowAttributes", .new = "WindowAttributes" },
    .{ .old = "WMRootMenu", .new = "RootMenu" },
    .{ .old = "WMState", .new = "State" },
    .{ .old = "WMGLOBAL", .new = "Global" },
};

/// A domain's name, with Window Maker's names taken as the new ones.
pub fn domainName(domain: []const u8) []const u8 {
    for (renamed_domains) |r| if (std.mem.eql(u8, domain, r.old)) return r.new;
    return domain;
}

/// The user file of a defaults domain: State is saved state, every other
/// domain is configuration.
pub fn userDefaultsPath(gpa: Allocator, env: *const Environ.Map, home: []const u8, domain: []const u8) ![]u8 {
    const name = domainName(domain);
    const kind: Kind = if (std.mem.eql(u8, name, "State")) .state else .config;
    const dir = try userDir(gpa, env, home, kind);
    defer gpa.free(dir);
    return std.mem.concat(gpa, u8, &.{ dir, "/", name });
}

/// Gives the files of a configuration from before the rename their new
/// names: each user domain file under its Window Maker name moves to the
/// new name, unless a file already has it. WayStep and its tools run this
/// before they read a domain, so neither starts a new file beside an old
/// one.
pub fn renameOldDomains(gpa: Allocator, env: *const Environ.Map, home: []const u8) void {
    for (renamed_domains) |r| {
        const new = userDefaultsPath(gpa, env, home, r.new) catch return;
        defer gpa.free(new);
        const old = std.mem.concat(gpa, u8, &.{ std.fs.path.dirname(new).?, "/", r.old }) catch return;
        defer gpa.free(old);
        if (!exists(gpa, old) or exists(gpa, new)) continue;
        const old_z = gpa.dupeSentinel(u8, old, 0) catch return;
        defer gpa.free(old_z);
        const new_z = gpa.dupeSentinel(u8, new, 0) catch return;
        defer gpa.free(new_z);
        if (std.c.rename(old_z.ptr, new_z.ptr) == 0) {
            log.info("renamed {s} to {s}", .{ old, r.new });
        } else log.err("could not rename {s} to {s}", .{ old, r.new });
    }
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

/// The global file `file` (a defaults domain, by either name, or
/// GlobalMenu.pre/post): the first $XDG_CONFIG_DIRS/waystep/<name> that
/// exists, else <pkgconfdir>/<name>.
pub fn globalDefaultsPath(gpa: Allocator, env: *const Environ.Map, pkgconfdir: []const u8, file: []const u8) ![]u8 {
    const name = domainName(file);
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
    const settings = try userDefaultsPath(gpa, &env, home, "Settings");
    defer gpa.free(settings);
    try testing.expectEqualStrings("/home/test/.config/waystep/Settings", settings);
    const st = try userDefaultsPath(gpa, &env, home, "State");
    defer gpa.free(st);
    try testing.expectEqualStrings("/home/test/.local/state/waystep/State", st);
    // Window Maker's names find the renamed files.
    const old_wm = try userDefaultsPath(gpa, &env, home, "WindowMaker");
    defer gpa.free(old_wm);
    try testing.expectEqualStrings("/home/test/.config/waystep/Settings", old_wm);
    const old_st = try userDefaultsPath(gpa, &env, home, "WMState");
    defer gpa.free(old_st);
    try testing.expectEqualStrings("/home/test/.local/state/waystep/State", old_st);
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
    const menu = try userDefaultsPath(gpa, &env, home, "RootMenu");
    defer gpa.free(menu);
    try testing.expectEqualStrings("/cfg/waystep/RootMenu", menu);
}

test "global defaults come from XDG_CONFIG_DIRS before the install prefix" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "b/waystep");
    try tmp.dir.writeFile(io, .{ .sub_path = "b/waystep/Settings", .data = "{}" });

    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const dirs = try std.fmt.allocPrint(gpa, "{s}/a:relative:{s}/b", .{ root, root });
    defer gpa.free(dirs);
    try env.put("XDG_CONFIG_DIRS", dirs);

    const found = try globalDefaultsPath(gpa, &env, "/prefix/etc/waystep", "WindowMaker");
    defer gpa.free(found);
    const want = try std.fmt.allocPrint(gpa, "{s}/b/waystep/Settings", .{root});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, found);

    const missing = try globalDefaultsPath(gpa, &env, "/prefix/etc/waystep", "RootMenu");
    defer gpa.free(missing);
    try testing.expectEqualStrings("/prefix/etc/waystep/RootMenu", missing);
}

test "files from before the rename get their new names, unless a new one exists" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, ".config/waystep");
    try tmp.dir.createDirPath(io, ".local/state/waystep");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/WindowMaker", .data = "old settings" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/WMRootMenu", .data = "old menu" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/RootMenu", .data = "new menu" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".local/state/waystep/WMState", .data = "old state" });
    var env: Environ.Map = .init(gpa);
    defer env.deinit();

    renameOldDomains(gpa, &env, home);
    var rb: [64]u8 = undefined;
    try testing.expectEqualStrings("old settings", try tmp.dir.readFile(io, ".config/waystep/Settings", &rb));
    try testing.expectError(error.FileNotFound, tmp.dir.readFile(io, ".config/waystep/WindowMaker", &rb));
    try testing.expectEqualStrings("old state", try tmp.dir.readFile(io, ".local/state/waystep/State", &rb));
    // A new file is never replaced; the old one stays for the user.
    try testing.expectEqualStrings("new menu", try tmp.dir.readFile(io, ".config/waystep/RootMenu", &rb));
    try testing.expectEqualStrings("old menu", try tmp.dir.readFile(io, ".config/waystep/WMRootMenu", &rb));
    try testing.expectError(error.FileNotFound, tmp.dir.readFile(io, ".config/waystep/WindowAttributes", &rb));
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
