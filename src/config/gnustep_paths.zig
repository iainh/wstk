//! Window Maker's path helpers: wexpandpath and wgethomedir from
//! WINGs/findfile.c, which defaults values such as IconPath still use, and
//! wusergnusteppath from WINGs/userdefaults.c, which finds the ~/GNUstep
//! directory waystep imports on its first start. waystep's own files are
//! in the XDG directories (xdg_paths.zig).
//!
//! The environment and home directory are parameters so tests never look
//! at the real ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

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

/// wusergnusteppath, for importing Window Maker's files on the first
/// start: $WMAKER_USER_ROOT expanded, else $GNUSTEP_USER_ROOT (which
/// Window Maker before 0.96 read), else <home>/GNUstep.
pub fn userGnustepPath(gpa: Allocator, env: *const Environ.Map, home: []const u8) ![]u8 {
    for ([_][]const u8{ "WMAKER_USER_ROOT", "GNUSTEP_USER_ROOT" }) |name| {
        if (env.get(name)) |root| if (root.len > 0) {
            if (try expandPath(gpa, env, home, root)) |p| return p;
        };
    }
    return std.fs.path.join(gpa, &.{ home, "GNUstep" });
}

test "the GNUstep user root" {
    const gpa = std.testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const home = "/home/test";

    const plain = try userGnustepPath(gpa, &env, home);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("/home/test/GNUstep", plain);

    try env.put("GNUSTEP_USER_ROOT", "~/gs");
    const gs = try userGnustepPath(gpa, &env, home);
    defer gpa.free(gs);
    try std.testing.expectEqualStrings("/home/test/gs", gs);

    try env.put("WMAKER_USER_ROOT", "~/wm/$(XDG)/$USER/$NOPE/$(NOPE)/$(open");
    try env.put("XDG", "x");
    try env.put("USER", "me");
    const wm = try userGnustepPath(gpa, &env, home);
    defer gpa.free(wm);
    try std.testing.expectEqualStrings("/home/test/wm/x/me/$NOPE/$(NOPE)/$(open", wm);
}
