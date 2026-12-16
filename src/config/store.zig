//! WayStep's settings as its programs read and write them: a defaults
//! domain read the way WayStep reads it (the user's file over the global
//! one), and written with the code of WayStep's own configuration tools,
//! so a change is exactly what `waystep-wdwrite` or `waystep-setstyle`
//! would write. A running WayStep sees the file change and applies it.
//!
//! The global defaults and data are found the same way in every program:
//! $WAYSTEP_PKGCONFDIR and $WAYSTEP_PKGDATADIR, the directories the
//! program was built for when they exist, else WayStep's installed ones
//! found through $XDG_DATA_DIRS, as when a program runs from its build
//! tree beside an installed WayStep.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const proplist = @import("proplist.zig");
const PropList = proplist.PropList;
const xdg_paths = @import("xdg_paths.zig");
const gnustep_paths = @import("gnustep_paths.zig");
const common = @import("../tools/common.zig");
const wdefaults = @import("../tools/wdefaults.zig");
const setstyle = @import("../tools/setstyle.zig");
const texture = @import("../wm/texture.zig");
const raster = @import("../render/raster.zig");

/// What a program was built with.
pub const Build = struct {
    /// The program's name, for the tools' messages.
    prog: []const u8,
    version: []const u8,
    /// WayStep's data and global defaults directories the program was
    /// built for, such as /usr/share/waystep and /etc/waystep.
    pkgdatadir: []const u8,
    pkgconfdir: []const u8,
};

pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const Env,
    build: Build,
    pkgdatadir: []const u8,
    pkgconfdir: []const u8,
    /// What the last write printed when it failed, for a status line.
    message: std.ArrayList(u8) = .empty,

    /// The directories found are kept for the program's lifetime.
    pub fn init(gpa: Allocator, io: std.Io, env: *const Env, build: Build) Store {
        const data = findDataDir(gpa, env, build.pkgdatadir);
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .build = build,
            .pkgdatadir = data,
            .pkgconfdir = findConfDir(gpa, env, build.pkgconfdir, data),
        };
    }

    pub fn deinit(s: *Store) void {
        s.message.deinit(s.gpa);
    }

    /// WayStep's data directory: $WAYSTEP_PKGDATADIR, `built` when it
    /// exists, else the first $XDG_DATA_DIRS/waystep.
    fn findDataDir(gpa: Allocator, env: *const Env, built: []const u8) []const u8 {
        if (env.get("WAYSTEP_PKGDATADIR")) |d| return d;
        if (common.exists(gpa, built)) return built;
        var it = dataDirIterator(env);
        while (it.next()) |d| {
            const p = std.fs.path.join(gpa, &.{ d, "waystep" }) catch continue;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        return built;
    }

    /// WayStep's global defaults: $WAYSTEP_PKGCONFDIR, `built` when it
    /// exists, else PREFIX/etc/waystep beside the data directory, else
    /// /etc/waystep (a /usr install).
    fn findConfDir(gpa: Allocator, env: *const Env, built: []const u8, datadir: []const u8) []const u8 {
        if (env.get("WAYSTEP_PKGCONFDIR")) |d| return d;
        if (common.exists(gpa, built)) return built;
        const suffix = "/share/waystep";
        if (std.mem.endsWith(u8, datadir, suffix)) {
            const p = std.mem.concat(gpa, u8, &.{ datadir[0 .. datadir.len - suffix.len], "/etc/waystep" }) catch return built;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        if (common.exists(gpa, "/etc/waystep")) return "/etc/waystep";
        return built;
    }

    fn dataDirIterator(env: *const Env) std.mem.TokenIterator(u8, .scalar) {
        const list = env.get("XDG_DATA_DIRS") orelse "";
        return std.mem.tokenizeScalar(u8, if (list.len > 0) list else "/usr/local/share:/usr/share", ':');
    }

    /// `sub` of each $XDG_DATA_DIRS directory, such as
    /// /usr/share/wallpapers, where it exists. The caller frees each.
    pub fn systemDataDirs(s: *Store, gpa: Allocator, sub: []const u8) std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        var it = dataDirIterator(s.env);
        while (it.next()) |d| {
            if (d[0] != '/') continue;
            const p = std.fs.path.join(gpa, &.{ d, sub }) catch continue;
            if (common.exists(gpa, p)) out.append(gpa, p) catch gpa.free(p) else gpa.free(p);
        }
        return out;
    }

    pub fn home(s: *const Store) []const u8 {
        return gnustep_paths.homeDir(s.env);
    }

    /// A tools context writing to `out`.
    fn ctx(s: *const Store, out: *std.Io.Writer) common.Ctx {
        return .{
            .gpa = s.gpa,
            .io = s.io,
            .env = s.env,
            .prog = s.build.prog,
            .out = out,
            .err = out,
            .pkgconfdir = s.pkgconfdir,
            .version = s.build.version,
        };
    }

    /// Runs `f(ctx, args...)` with a tools context whose output goes to
    /// `message`.
    fn withCtx(s: *Store, comptime f: anytype, args: anytype) !u8 {
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        var c = s.ctx(&out.writer);
        const code = try @call(.auto, f, .{&c} ++ args);
        s.message.clearRetainingCapacity();
        try s.message.appendSlice(s.gpa, std.mem.trim(u8, out.written(), " \n"));
        return code;
    }

    /// The domain's value of `key`: the user's, else the global one.
    /// The caller releases it.
    pub fn read(s: *Store, domain: []const u8, key: []const u8) ?*PropList {
        const user = xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return null;
        defer s.gpa.free(user);
        const global = xdg_paths.globalDefaultsPath(s.gpa, s.env, s.pkgconfdir, domain) catch return null;
        defer s.gpa.free(global);
        for ([_][]const u8{ user, global }) |path| {
            const d = proplist.parseFile(s.gpa, s.io, .cwd(), path, null) catch continue;
            defer d.release();
            if (!d.isDictionary()) continue;
            if (d.getStr(key)) |v| return v.retain();
        }
        return null;
    }

    /// A whole domain as WayStep reads it: the user's file merged over
    /// the global one. The caller releases it.
    pub fn readDomain(s: *Store, domain: []const u8) ?*PropList {
        const user = xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return null;
        defer s.gpa.free(user);
        const global = xdg_paths.globalDefaultsPath(s.gpa, s.env, s.pkgconfdir, domain) catch return null;
        defer s.gpa.free(global);
        const g = proplist.parseFile(s.gpa, s.io, .cwd(), global, null) catch null;
        const u = proplist.parseFile(s.gpa, s.io, .cwd(), user, null) catch null;
        if (g) |gd| if (!gd.isDictionary()) {
            gd.release();
            return u;
        };
        if (u) |ud| {
            if (!ud.isDictionary()) {
                ud.release();
                return g;
            }
            const base = g orelse return ud;
            defer ud.release();
            base.merge(ud, true) catch {};
            return base;
        }
        return g;
    }

    /// The string value of a key of `domain`, copied with `gpa`.
    pub fn readStringIn(s: *Store, gpa: Allocator, domain: []const u8, key: []const u8) ?[]u8 {
        const v = s.read(domain, key) orelse return null;
        defer v.release();
        return gpa.dupe(u8, v.getString() orelse return null) catch null;
    }

    /// The string value of a WindowMaker key, copied with `gpa`.
    pub fn readString(s: *Store, gpa: Allocator, key: []const u8) ?[]u8 {
        return s.readStringIn(gpa, "WindowMaker", key);
    }

    /// A WindowMaker boolean as WayStep reads it (YES, Y, TRUE or 1 is
    /// on), else `default`.
    pub fn readBool(s: *Store, key: []const u8, default: bool) bool {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        if (v.len == 0) return default;
        return switch (std.ascii.toLower(v[0])) {
            'y', 't', '1' => true,
            'n', 'f', '0' => false,
            else => default,
        };
    }

    /// A WindowMaker integer, else `default`.
    pub fn readInt(s: *Store, key: []const u8, default: i32) i32 {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        return std.fmt.parseInt(i32, std.mem.trim(u8, v, " "), 0) catch default;
    }

    /// The index in `names` of a WindowMaker enumeration's value, compared
    /// as WayStep compares them, else `default`.
    pub fn readChoice(s: *Store, key: []const u8, names: []const []const u8, default: usize) usize {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, v)) return i;
        return default;
    }

    /// Sets a WindowMaker boolean.
    pub fn writeBool(s: *Store, key: []const u8, on: bool) !void {
        try s.write(key, if (on) "YES" else "NO");
    }

    /// Sets a WindowMaker integer.
    pub fn writeInt(s: *Store, key: []const u8, n: i32) !void {
        var buf: [16]u8 = undefined;
        try s.write(key, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
    }

    /// Sets a WindowMaker key to `value`, property list text.
    pub fn write(s: *Store, key: []const u8, value: []const u8) !void {
        return s.writeIn("WindowMaker", key, value);
    }

    /// Sets a key of `domain` to `value`, property list text.
    pub fn writeIn(s: *Store, domain: []const u8, key: []const u8, value: []const u8) !void {
        if (s.userHas(domain, key, value)) return;
        if (try s.withCtx(wdefaults.writeKey, .{ domain, key, value }) != 0) return error.WriteFailed;
    }

    /// Whether the user's own file sets `key` to `value` already, so
    /// writing it would only cost a sync to disk. Compared as writeKey
    /// writes: key and strings case-sensitively.
    fn userHas(s: *Store, domain: []const u8, key: []const u8, value: []const u8) bool {
        const path = xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return false;
        defer s.gpa.free(path);
        const want = proplist.parse(s.gpa, value, null) catch return false;
        defer want.release();
        const d = proplist.parseFile(s.gpa, s.io, .cwd(), path, null) catch return false;
        defer d.release();
        const saved = common.setCaseSensitive(true);
        defer _ = common.setCaseSensitive(saved);
        if (!d.isDictionary()) return false;
        const have = d.getStr(key) orelse return false;
        return have.isEqual(want);
    }

    /// Sets a key of `domain` to a property list.
    pub fn writePlIn(s: *Store, domain: []const u8, key: []const u8, value: *const PropList) !void {
        const text = try value.description(s.gpa, false);
        defer s.gpa.free(text);
        try s.writeIn(domain, key, text);
    }

    /// Sets a WindowMaker key to a property list.
    pub fn writePl(s: *Store, key: []const u8, value: *const PropList) !void {
        return s.writePlIn("WindowMaker", key, value);
    }

    /// Loads a style file or theme pack, as `waystep-setstyle PATH`, with
    /// --no-fonts when `keep_fonts`.
    pub fn setStyle(s: *Store, path: []const u8, keep_fonts: bool) !void {
        const args: []const []const u8 = if (keep_fonts) &.{ "--no-fonts", path } else &.{path};
        if (try s.withCtx(setstyle.run, .{args}) != 0) return error.WriteFailed;
    }

    /// PixmapPath as WayStep searches it. The caller frees it.
    pub fn pixmapPath(s: *Store) ![]u8 {
        const pp = s.read("WindowMaker", "PixmapPath");
        defer if (pp) |p| p.release();
        var out: std.Io.Writer.Discarding = .init(&.{});
        const c = s.ctx(&out.writer);
        return common.pixmapSearchPath(&c, pp);
    }

    /// The full path of an image a texture names: absolute, or found on
    /// PixmapPath. The caller frees it.
    pub fn findImage(s: *Store, file: []const u8) ?[:0]u8 {
        const paths = s.pixmapPath() catch return null;
        defer s.gpa.free(paths);
        const found = (common.findFile(s.gpa, s.env, s.home(), paths, file) catch return null) orelse return null;
        defer s.gpa.free(found);
        return s.gpa.dupeSentinel(u8, found, 0) catch null;
    }

    /// The loader textures and backgrounds use: findImage, then the
    /// raster loader.
    pub fn imageLoader(s: *Store) texture.ImageLoader {
        return .{ .ctx = s, .load = loadImage };
    }

    fn loadImage(c: ?*anyopaque, alloc: Allocator, file: []const u8) ?*raster.Image {
        const s: *Store = @ptrCast(@alignCast(c));
        const path = s.findImage(file) orelse return null;
        defer s.gpa.free(path);
        return raster.loadImage(alloc, path, .{}) catch null;
    }

    /// The user's WayStep data directory, ~/.local/share/waystep.
    pub fn userDataDir(s: *Store, gpa: Allocator) ![]u8 {
        return xdg_paths.userDir(gpa, s.env, s.home(), .data);
    }

    /// The directories `sub` (such as "Themes") is looked for in: the
    /// user's first, then WayStep's installed data.
    pub fn dataDirs(s: *Store, gpa: Allocator, sub: []const u8) ![2][]u8 {
        const user = try s.userDataDir(gpa);
        defer gpa.free(user);
        return .{
            try std.fs.path.join(gpa, &.{ user, sub }),
            try std.fs.path.join(gpa, &.{ s.pkgdatadir, sub }),
        };
    }
};

test "finds an installed WayStep from XDG_DATA_DIRS and reads the user's value over the global one" {
    const testing = std.testing;
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    // An install under PREFIX = t.root/usr, not where the program was built for.
    try t.putDir("usr/share/waystep");
    try t.putDir("usr/etc/waystep");
    try t.put("usr/etc/waystep/Settings", "{ A = global; B = global; }");
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/Settings", "{ A = user; }");
    const share = try std.fmt.allocPrint(testing.allocator, "/nonexistent/share:{s}/usr/share", .{t.root});
    defer testing.allocator.free(share);
    try t.env.put("XDG_DATA_DIRS", share);
    _ = t.env.swapRemove("XDG_CONFIG_DIRS");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s = Store.init(arena.allocator(), testing.io, &t.env, .{ .prog = "test", .version = "1", .pkgdatadir = "/nonexistent/share/waystep", .pkgconfdir = "/nonexistent/etc/waystep" });
    defer s.deinit();
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/usr/etc/waystep", .{t.root});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, s.pkgconfdir);

    const a = s.readString(testing.allocator, "A").?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("user", a);
    const b = s.readString(testing.allocator, "B").?;
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("global", b);

    // $WAYSTEP_PKGCONFDIR wins over everything.
    try t.env.put("WAYSTEP_PKGCONFDIR", "/override");
    const o = Store.init(arena.allocator(), testing.io, &t.env, s.build);
    try testing.expectEqualStrings("/override", o.pkgconfdir);
}
