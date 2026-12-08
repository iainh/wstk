//! Where Window Maker 0.96.0 keeps its defaults: wusergnusteppath,
//! wuserdatapath, wdefaultspathfordomain and wglobaldefaultspathfordomain
//! from WINGs/userdefaults.c, plus wexpandpath and wgethomedir from
//! WINGs/findfile.c.
//!
//! The user root is $WMAKER_USER_ROOT (with ~ and $VAR expanded) or
//! <home>/GNUstep. Window Maker 0.96 no longer reads GNUSTEP_USER_ROOT
//! (see its NEWS), so neither does this. The environment and home directory
//! are parameters so tests never look at the real ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// PKGCONFDIR of a default `./configure`: the global defaults directory.
pub const default_pkgconfdir = "/usr/local/etc/WindowMaker";

const path_max = std.posix.PATH_MAX;

/// wgethomedir: $HOME, else the password entry's home, else "/".
pub fn homeDir(env: *const Environ.Map) []const u8 {
    if (env.get("HOME")) |h| return h;
    const pw = std.c.getpwuid(std.c.getuid()) orelse return "/";
    const dir = pw.dir orelse return "/";
    return std.mem.span(dir);
}

/// wexpandpath: expands a leading `~` or `~user`, and `$VAR` (up to the
/// next `/`) and `$(VAR)` anywhere. Unset variables are kept as written.
/// Returns null when the result would exceed PATH_MAX or `~user` is
/// unknown, as WINGs does.
pub fn expandPath(gpa: Allocator, env: *const Environ.Map, home: []const u8, path: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var p = path;
    if (p.len > 0 and p[0] == '~') {
        p = p[1..];
        const end = std.mem.indexOfScalar(u8, p, '/') orelse p.len;
        if (end == 0) {
            if (home.len > path_max) return fail(&out, gpa);
            try out.appendSlice(gpa, home);
        } else {
            const user = try gpa.dupeSentinel(u8, p[0..end], 0);
            defer gpa.free(user);
            const pw = std.c.getpwnam(user) orelse return fail(&out, gpa);
            const dir = pw.dir orelse return fail(&out, gpa);
            try out.appendSlice(gpa, std.mem.span(dir));
            p = p[end..];
        }
    }
    while (p.len > 0) {
        if (out.items.len > path_max) return fail(&out, gpa);
        if (p[0] != '$') {
            try out.append(gpa, p[0]);
            p = p[1..];
            continue;
        }
        p = p[1..];
        if (p.len > 0 and p[0] == '(') {
            p = p[1..];
            const end = std.mem.indexOfScalar(u8, p, ')');
            const name = p[0 .. end orelse p.len];
            p = p[(if (end) |e| e + 1 else p.len)..];
            if (end != null and env.get(name) != null) {
                try out.appendSlice(gpa, env.get(name).?);
            } else {
                try out.appendSlice(gpa, "$(");
                try out.appendSlice(gpa, name);
                if (end != null) try out.append(gpa, ')');
            }
        } else {
            const end = std.mem.indexOfScalar(u8, p, '/') orelse p.len;
            const name = p[0..end];
            p = p[end..];
            if (env.get(name)) |v| {
                try out.appendSlice(gpa, v);
            } else {
                try out.append(gpa, '$');
                try out.appendSlice(gpa, name);
            }
        }
    }
    if (out.items.len > path_max) return fail(&out, gpa);
    return try out.toOwnedSlice(gpa);
}

fn fail(out: *std.ArrayList(u8), gpa: Allocator) ?[]u8 {
    out.deinit(gpa);
    return null;
}

/// wusergnusteppath: $WMAKER_USER_ROOT expanded, or <home>/GNUstep when it
/// is unset or cannot be expanded.
pub fn userGnustepPath(gpa: Allocator, env: *const Environ.Map, home: []const u8) ![]u8 {
    if (env.get("WMAKER_USER_ROOT")) |root| {
        if (try expandPath(gpa, env, home, root)) |p| return p;
    }
    return std.fs.path.join(gpa, &.{ home, "GNUstep" }) catch |e| return e;
}

/// wuserdatapath: <user root>/Library
pub fn userDataPath(gpa: Allocator, env: *const Environ.Map, home: []const u8) ![]u8 {
    const root = try userGnustepPath(gpa, env, home);
    defer gpa.free(root);
    return std.mem.concat(gpa, u8, &.{ root, "/Library" });
}

/// wdefaultspathfordomain: <user root>/Defaults/<domain>
pub fn defaultsPathForDomain(gpa: Allocator, env: *const Environ.Map, home: []const u8, domain: []const u8) ![]u8 {
    const root = try userGnustepPath(gpa, env, home);
    defer gpa.free(root);
    return std.mem.concat(gpa, u8, &.{ root, "/Defaults/", domain });
}

/// wglobaldefaultspathfordomain: <pkgconfdir>/<domain>
pub fn globalDefaultsPathForDomain(gpa: Allocator, pkgconfdir: []const u8, domain: []const u8) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ pkgconfdir, "/", domain });
}

test "defaults paths" {
    const gpa = std.testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const home = "/home/test";

    const def = try defaultsPathForDomain(gpa, &env, home, "WindowMaker");
    defer gpa.free(def);
    try std.testing.expectEqualStrings("/home/test/GNUstep/Defaults/WindowMaker", def);

    try env.put("GNUSTEP_USER_ROOT", "/ignored");
    try env.put("WMAKER_USER_ROOT", "~/wm/$(XDG)/$USER/$NOPE/$(NOPE)/$(open");
    try env.put("XDG", "x");
    try env.put("USER", "me");
    const lib = try userDataPath(gpa, &env, home);
    defer gpa.free(lib);
    try std.testing.expectEqualStrings("/home/test/wm/x/me/$NOPE/$(NOPE)/$(open/Library", lib);

    const global = try globalDefaultsPathForDomain(gpa, default_pkgconfdir, "WMGLOBAL");
    defer gpa.free(global);
    try std.testing.expectEqualStrings("/usr/local/etc/WindowMaker/WMGLOBAL", global);
}
