//! waystep-setbg: wmsetbg's options (util/wmsetbg.c) for setting the
//! workspace background. waystep draws the background itself from the
//! WindowMaker domain, so this only writes WorkspaceBack (or, with -w,
//! WorkspaceSpecificBack) and SmoothWorkspaceBack, as `wmsetbg -u` does
//! through wdwrite; the running compositor reloads the domain and redraws.
//! Without -u the background is saved as well, since there is no root
//! window to paint for the rest of the session only. The rendering options
//! (-d, -m, -c, -X, -display) are accepted and have no effect.

const std = @import("std");
const common = @import("common.zig");
const wdefaults = @import("wdefaults.zig");
const Ctx = common.Ctx;
const PropList = common.PropList;

fn printHelp(ctx: *Ctx) void {
    ctx.print("Usage: {s} [options] [image]\n", .{ctx.prog});
    ctx.print(
        \\Sets the workspace background to the specified image or a texture and
        \\updates the WayStep configuration
        \\
        \\ -display <display>            ignored
        \\ -d, --dither                  ignored
        \\ -m, --match                   ignored
        \\ -S, --smooth                  smooth scaled image
        \\ -X, --xinerama                ignored
        \\ -b, --back-color <color>      background color
        \\ -t, --tile                    tile   image
        \\ -e, --center                  center image
        \\ -s, --scale                   scale  image (default)
        \\ -a, --maxscale                scale  image and keep aspect ratio
        \\ -f, --fillscale               scale  image to fill screen and keep aspect ratio
        \\ -u, --update-wmaker           update WindowMaker domain database (always done)
        \\ -D, --update-domain <domain>  update <domain> database
        \\ -c, --colors <cpc>            ignored
        \\ -p, --parse <texture>         proplist style texture specification
        \\ -w, --workspace <workspace>   update background for the specified workspace
        \\ -v, --version                 show version of waystep-setbg and exit
        \\ -h, --help                    show this help and exit
        \\
    , .{});
}

/// sscanf("%i"): a C integer with an optional sign and 0x or 0 prefix at
/// the start of `s`, after white space; anything after it is ignored.
fn scanInt(s: []const u8) ?i32 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X') and i + 2 < s.len and std.ascii.isHex(s[i + 2])) {
        base = 16;
        i += 2;
    } else if (i < s.len and s[i] == '0') base = 8;
    const start = i;
    var v: i64 = 0;
    while (i < s.len) : (i += 1) {
        const d = std.fmt.charToDigit(s[i], base) catch break;
        v = v *% base +% d;
    }
    if (i == start) return null;
    return @truncate(if (neg) -%v else v);
}

/// getValueForKey: `key` in the user's `domain`, else in the global one.
/// The caller owns a reference to the result.
fn valueForKey(ctx: *Ctx, domain: []const u8, key: []const u8) !?*PropList {
    const user = try ctx.userPath(domain);
    defer ctx.gpa.free(user);
    const global = try ctx.globalPath(domain);
    defer ctx.gpa.free(global);
    for ([_][]const u8{ user, global }) |path| {
        const d = ctx.read(path) orelse continue;
        defer d.release();
        if (!d.isDictionary()) continue;
        if (d.getStr(key)) |v| return v.retain();
    }
    return null;
}

/// updateDomain: `wdwrite DOMAIN SmoothWorkspaceBack YES|NO`, then
/// `wdwrite DOMAIN KEY TEXTURE`, whose status is the result.
fn updateDomain(ctx: *Ctx, domain: []const u8, key: []const u8, texture: []const u8, smooth: bool) !u8 {
    _ = try wdefaults.writeKey(ctx, domain, "SmoothWorkspaceBack", if (smooth) "YES" else "NO");
    return wdefaults.writeKey(ctx, domain, key, texture);
}

/// changeTextureForWorkspace: sets item `workspace` of the WindowMaker
/// domain's WorkspaceSpecificBack. Past the end it pads with empty
/// textures up to one before `workspace`, as wmsetbg does.
fn changeTextureForWorkspace(ctx: *Ctx, domain: []const u8, texture: []const u8, workspace: usize, smooth: bool) !u8 {
    const gpa = ctx.gpa;
    const val = common.proplist.parse(gpa, texture, null) catch |e| switch (e) {
        error.InvalidPropList => {
            ctx.warn("could not parse texture {s}", .{texture});
            return 1;
        },
        else => return e,
    };
    defer val.release();
    var array = try valueForKey(ctx, "WindowMaker", "WorkspaceSpecificBack") orelse try PropList.createArray(gpa);
    defer array.release();
    if (!array.isArray()) {
        array.release();
        array = try PropList.createArray(gpa);
    }
    var j = array.count();
    if (workspace >= j) {
        const empty = try PropList.createArray(gpa);
        defer empty.release();
        while (j + 1 < workspace) : (j += 1) try array.append(empty);
        try array.append(val);
    } else {
        array.delete(workspace);
        try array.insert(workspace, val);
    }
    const value = try array.description(gpa, false);
    defer gpa.free(value);
    return updateDomain(ctx, domain, "WorkspaceSpecificBack", value, smooth);
}

/// getFullPixmapPath: `file` as given when PixmapPath finds it, else
/// relative to the current directory.
fn fullPixmapPath(ctx: *Ctx, search: []const u8, file: []const u8) ![]u8 {
    if (try common.findFile(ctx.gpa, ctx.env, ctx.home(), search, file)) |found| {
        ctx.gpa.free(found);
        return ctx.gpa.dupe(u8, file);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.process.currentPath(ctx.io, &buf);
    return std.mem.concat(ctx.gpa, u8, &.{ buf[0..n], "/", file });
}

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    const saved = common.setCaseSensitive(true);
    defer _ = common.setCaseSensitive(saved);
    const gpa = ctx.gpa;
    var style: []const u8 = "spixmap";
    var back_color: []const u8 = "gray20";
    var image_name: ?[]const u8 = null;
    var domain: []const u8 = "WindowMaker";
    var texture: ?[]const u8 = null;
    var workspace: i32 = -1;
    var smooth = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const is = struct {
            fn f(arg: []const u8, short: []const u8, long: []const u8) bool {
                return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
            }
        }.f;
        const takes_value = is(a, "-display", "-display") or is(a, "-D", "--update-domain") or is(a, "-c", "--colors") or
            is(a, "-b", "--back-color") or is(a, "-p", "--parse") or is(a, "-w", "--workspace");
        var value: []const u8 = "";
        if (takes_value) {
            i += 1;
            if (i >= args.len) {
                ctx.warn("fatal error: too few arguments for {s}", .{a});
                return 1;
            }
            value = args[i];
        }
        if (std.mem.eql(u8, a, "-helper")) {
            ctx.warn("the -helper mode is not supported: WayStep draws the background itself", .{});
            return 1;
        } else if (is(a, "-display", "-display") or is(a, "-d", "--dither") or is(a, "-m", "--match") or
            is(a, "-X", "--xinerama") or is(a, "-u", "--update-wmaker"))
        {} else if (is(a, "-s", "--scale")) {
            style = "spixmap";
        } else if (is(a, "-t", "--tile")) {
            style = "tpixmap";
        } else if (is(a, "-e", "--center")) {
            style = "cpixmap";
        } else if (is(a, "-a", "--maxscale")) {
            style = "mpixmap";
        } else if (is(a, "-f", "--fillscale")) {
            style = "fpixmap";
        } else if (is(a, "-S", "--smooth")) {
            smooth = true;
        } else if (is(a, "-D", "--update-domain")) {
            domain = value;
        } else if (is(a, "-c", "--colors")) {
            if (scanInt(value) == null) {
                ctx.warn("fatal error: bad value for colors per channel: \"{s}\"", .{value});
                return 1;
            }
        } else if (is(a, "-b", "--back-color")) {
            back_color = value;
        } else if (is(a, "-p", "--parse")) {
            texture = value;
        } else if (is(a, "-w", "--workspace")) {
            workspace = scanInt(value) orelse {
                ctx.warn("fatal error: bad value for workspace number: \"{s}\"", .{value});
                return 1;
            };
        } else if (is(a, "-v", "--version")) {
            return ctx.printVersion();
        } else if (is(a, "-h", "--help")) {
            printHelp(ctx);
            return 0;
        } else if (a.len == 0 or a[0] != '-') {
            image_name = a;
        } else {
            ctx.print("{s}: invalid argument '{s}'\n", .{ ctx.prog, a });
            ctx.print("Try '{s} --help' for more information\n", .{ctx.prog});
            return 1;
        }
    }
    if (image_name == null and texture == null) {
        ctx.print("{s}: you must specify a image file name or a texture\n", .{ctx.prog});
        ctx.print("Try '{s} --help' for more information\n", .{ctx.prog});
        return 1;
    }

    if (!smooth) {
        if (try valueForKey(ctx, domain, "SmoothWorkspaceBack")) |v| {
            defer v.release();
            smooth = common.eqlIgnoreCase(v.getString(), "YES");
        }
    }

    var built: ?[]u8 = null;
    defer if (built) |b| gpa.free(b);
    if (texture == null) {
        const pixmap_path = try valueForKey(ctx, domain, "PixmapPath");
        defer if (pixmap_path) |p| p.release();
        const search = try common.pixmapSearchPath(ctx, pixmap_path);
        defer gpa.free(search);
        const image_path = try fullPixmapPath(ctx, search, image_name.?);
        defer gpa.free(image_path);
        built = try std.fmt.allocPrint(gpa, "({s}, \"{s}\", {s})", .{ style, image_path, back_color });
        texture = built;
    }
    if (workspace < 0) return updateDomain(ctx, domain, "WorkspaceBack", texture.?, smooth);
    return changeTextureForWorkspace(ctx, domain, texture.?, @intCast(workspace), smooth);
}

// ---- tests ----

const testing = std.testing;

test "sscanf %i" {
    try testing.expectEqual(@as(?i32, 12), scanInt(" 12x"));
    try testing.expectEqual(@as(?i32, 16), scanInt("0x10"));
    try testing.expectEqual(@as(?i32, 8), scanInt("010"));
    try testing.expectEqual(@as(?i32, -3), scanInt("-3"));
    try testing.expectEqual(@as(?i32, 0), scanInt("0x"));
    try testing.expectEqual(@as(?i32, null), scanInt("x1"));
}

test "an image becomes WorkspaceBack, found on PixmapPath or made absolute" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".local/share/waystep/Backgrounds");
    try t.put(".local/share/waystep/Backgrounds/sky.jpg", "");
    try testing.expectEqual(0, try run(&t.ctx, &.{ "-u", "-t", "sky.jpg", "-b", "black" }));
    try t.expectFile(".config/waystep/WindowMaker",
        \\{
        \\  SmoothWorkspaceBack = NO;
        \\  WorkspaceBack = (tpixmap, sky.jpg, black);
        \\}
        \\
    );

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try std.process.currentPath(testing.io, &buf)];
    try testing.expectEqual(0, try run(&t.ctx, &.{ "-S", "--fillscale", "nowhere.png" }));
    const dict = try common.proplist.parseFile(testing.allocator, testing.io, t.tmp.dir, ".config/waystep/WindowMaker", null);
    defer dict.release();
    try testing.expectEqualStrings("YES", common.str(dict.getStr("SmoothWorkspaceBack")).?);
    const back = dict.getStr("WorkspaceBack").?;
    try testing.expectEqualStrings("fpixmap", common.str(back.at(0)).?);
    const want = try std.mem.concat(testing.allocator, u8, &.{ cwd, "/nowhere.png" });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, common.str(back.at(1)).?);
}

test "-w sets one workspace's background, padding as wmsetbg does" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/WindowMaker", "{ SmoothWorkspaceBack = yes; WorkspaceSpecificBack = ((solid, red)); }");
    try testing.expectEqual(0, try run(&t.ctx, &.{ "-w", "3", "-p", "(solid, blue)" }));
    try testing.expectEqual(0, try run(&t.ctx, &.{ "-w", "0", "-p", "(solid, green)" }));
    const dict = try common.proplist.parseFile(testing.allocator, testing.io, t.tmp.dir, ".config/waystep/WindowMaker", null);
    defer dict.release();
    const want = try common.proplist.parse(testing.allocator, "((solid, green), (), (solid, blue))", null);
    defer want.release();
    try testing.expect(dict.getStr("WorkspaceSpecificBack").?.isEqual(want));
    try testing.expectEqualStrings("YES", common.str(dict.getStr("SmoothWorkspaceBack")).?);

    try testing.expectEqual(1, try run(&t.ctx, &.{"-u"}));
    try testing.expectEqual(1, try run(&t.ctx, &.{ "-w", "x", "a.png" }));
    try testing.expectEqual(1, try run(&t.ctx, &.{"-w"}));
}
