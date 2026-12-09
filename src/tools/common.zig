//! What WayStep's configuration tools (waystep-setstyle and the others,
//! Window Maker's util/ programs) share: where the defaults domains and
//! data are, reading and writing property lists, GNU getopt_long, and
//! wfindfile.
//!
//! Each tool has `run(ctx, args)`, with `args` the arguments after the
//! program name; src/wtools.zig calls it from main, and the unit tests
//! call it with a temporary HOME and their own writers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const proplist = @import("../config/proplist.zig");
pub const PropList = proplist.PropList;
pub const xdg_paths = @import("../config/xdg_paths.zig");
pub const gnustep_paths = @import("../config/gnustep_paths.zig");

pub const Env = std.process.Environ.Map;

pub const Ctx = struct {
    gpa: Allocator,
    io: Io,
    env: *const Env,
    /// argv[0], which the messages start with, as Window Maker's do.
    prog: []const u8,
    out: *Io.Writer,
    err: *Io.Writer,
    /// The install prefix's etc/waystep (or $WAYSTEP_PKGCONFDIR).
    pkgconfdir: []const u8,
    version: []const u8,

    pub fn print(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
        ctx.out.print(fmt, args) catch {};
    }

    pub fn warn(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
        ctx.err.print("{s}: " ++ fmt ++ "\n", .{ctx.prog} ++ args) catch {};
    }

    /// `PROG (WayStep VERSION)`, for -v.
    pub fn printVersion(ctx: *Ctx) u8 {
        ctx.print("{s} (WayStep {s})\n", .{ ctx.prog, ctx.version });
        return 0;
    }

    pub fn home(ctx: *const Ctx) []const u8 {
        return gnustep_paths.homeDir(ctx.env);
    }

    /// wdefaultspathfordomain: the user file of `domain` in the XDG
    /// directories.
    pub fn userPath(ctx: *const Ctx, domain: []const u8) ![]u8 {
        return xdg_paths.userDefaultsPath(ctx.gpa, ctx.env, ctx.home(), domain);
    }

    /// wglobaldefaultspathfordomain
    pub fn globalPath(ctx: *const Ctx, domain: []const u8) ![]u8 {
        return xdg_paths.globalDefaultsPath(ctx.gpa, ctx.env, ctx.pkgconfdir, domain);
    }

    /// waystep's directory of `kind`, such as ~/.local/share/waystep.
    pub fn dir(ctx: *const Ctx, kind: xdg_paths.Kind) ![]u8 {
        return xdg_paths.userDir(ctx.gpa, ctx.env, ctx.home(), kind);
    }

    /// WMReadPropListFromFile: null when the file is missing (silently,
    /// as WINGs) or unreadable or invalid (with a warning).
    pub fn read(ctx: *Ctx, path: []const u8) ?*PropList {
        var diag: proplist.Diagnostic = .{};
        return proplist.parseFile(ctx.gpa, ctx.io, .cwd(), path, &diag) catch |e| {
            switch (e) {
                error.FileNotFound => {},
                error.InvalidPropList => if (diag.complaints > 0)
                    ctx.warn("syntax error in file {s}, line {d}: {s}", .{ path, diag.line, diag.message }),
                else => ctx.warn("could not read {s}: {t}", .{ path, e }),
            }
            return null;
        };
    }

    /// The user's `domain` as Window Maker's tools read it from
    /// ~/GNUstep/Defaults: the user file, or, when there is none, the
    /// global one, which is what wmaker.inst copies there. waystep only
    /// writes a user file once something changes.
    pub fn readDomain(ctx: *Ctx, domain: []const u8, user_path: []const u8) ?*PropList {
        if (ctx.read(user_path)) |pl| return pl;
        if (exists(ctx.gpa, user_path)) return null;
        const global = ctx.globalPath(domain) catch return null;
        defer ctx.gpa.free(global);
        return ctx.read(global);
    }

    /// WMWritePropListToFile, creating the directories on the way.
    pub fn write(ctx: *Ctx, pl: *const PropList, path: []const u8) bool {
        pl.writeToFile(ctx.io, .cwd(), path) catch |e| {
            ctx.warn("could not write {s}: {t}", .{ path, e });
            return false;
        };
        return true;
    }
};

/// WMPLSetCaseSensitive for one run: setstyle and getstyle ignore the case
/// of keys and the other tools do not. Returns the mode to restore.
pub fn setCaseSensitive(on: bool) bool {
    const old = proplist.case_sensitive;
    proplist.setCaseSensitive(on);
    return old;
}

/// What perror would print for the errors of opening a file.
pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.NotDir => "Not a directory",
        error.NameTooLong => "File name too long",
        error.SymLinkLoop => "Too many levels of symbolic links",
        else => @errorName(e),
    };
}

pub fn exists(gpa: Allocator, path: []const u8) bool {
    const z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(z);
    return std.c.access(z.ptr, std.c.F_OK) == 0;
}

/// The value of `pl` as a string, or null.
pub fn str(pl: ?*const PropList) ?[]const u8 {
    return (pl orelse return null).getString();
}

pub fn eqlIgnoreCase(a: ?[]const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a orelse return false, b);
}

/// A string PropList from formatted text.
pub fn createStringFmt(gpa: Allocator, comptime fmt: []const u8, args: anytype) !*PropList {
    const s = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(s);
    return PropList.createString(gpa, s);
}

/// Replaces item `index` of `array` (WMDeleteFromPLArray and
/// WMInsertInPLArray).
pub fn replaceItem(array: *PropList, index: usize, value: *PropList) !void {
    defer value.release();
    array.delete(index);
    try array.insert(index, value);
}

// ---- wfindfile ----

/// wfindfile: `file` in the ':'-separated `paths`, each expanded with
/// wexpandpath. An absolute name, one starting with `~` or `$`, or an empty
/// `paths` is only checked as it is and expanded. The caller owns the
/// result.
pub fn findFile(gpa: Allocator, env: *const Env, home: []const u8, paths: []const u8, file: []const u8) !?[]u8 {
    if (file.len > 0 and (file[0] == '/' or file[0] == '~' or file[0] == '$') or paths.len == 0) {
        if (exists(gpa, file)) return try gpa.dupe(u8, file);
        const full = try gnustep_paths.expandPath(gpa, env, home, file) orelse return null;
        if (exists(gpa, full)) return full;
        gpa.free(full);
        return null;
    }
    var it = std.mem.tokenizeScalar(u8, paths, ':');
    while (it.next()) |p| {
        const sep: []const u8 = if (p[p.len - 1] == '/') "" else "/";
        const joined = try std.mem.concat(gpa, u8, &.{ p, sep, file });
        defer gpa.free(joined);
        const full = try gnustep_paths.expandPath(gpa, env, home, joined) orelse continue;
        if (exists(gpa, full)) return full;
        gpa.free(full);
    }
    return null;
}

/// PixmapPath as waystep searches it: the user's Pixmaps and Backgrounds,
/// the icon cache, the strings of `pixmap_path` (a PixmapPath array or
/// null), then the system data directories (xdg_paths.searchPath).
pub fn pixmapSearchPath(ctx: *const Ctx, pixmap_path: ?*const PropList) ![]u8 {
    var configured: std.ArrayList(u8) = .empty;
    defer configured.deinit(ctx.gpa);
    if (pixmap_path) |pp| if (pp.isArray()) for (pp.items()) |item| {
        const s = item.getString() orelse continue;
        if (configured.items.len > 0) try configured.append(ctx.gpa, ':');
        try configured.appendSlice(ctx.gpa, s);
    };
    return xdg_paths.searchPath(ctx.gpa, ctx.env, ctx.home(), &xdg_paths.pixmap_dirs, configured.items);
}

// ---- getopt_long ----

pub const LongOption = struct {
    name: []const u8,
    has_arg: bool = false,
    /// What `next` returns for it.
    code: u8,
};

/// GNU getopt_long over `args` (without the program name): options may
/// come after operands, short options cluster (-tp), long options may be
/// abbreviated to a unique prefix and take `--name=value` or
/// `--name value`, and `--` ends the options. Errors are reported as
/// glibc reports them, and `next` returns '?'.
pub const Getopt = struct {
    ctx: *Ctx,
    args: []const []const u8,
    /// Short options; a ':' after one means it takes an argument.
    shorts: []const u8,
    longs: []const LongOption,
    index: usize = 0,
    /// Position in the short option cluster args[index], or 0.
    sub: usize = 0,
    optarg: ?[]const u8 = null,
    operands: std.ArrayList([]const u8) = .empty,

    pub fn deinit(g: *Getopt) void {
        g.operands.deinit(g.ctx.gpa);
    }

    pub fn next(g: *Getopt) !?u8 {
        g.optarg = null;
        if (g.sub == 0) {
            while (true) {
                if (g.index >= g.args.len) return null;
                const a = g.args[g.index];
                if (std.mem.eql(u8, a, "--")) {
                    try g.operands.appendSlice(g.ctx.gpa, g.args[g.index + 1 ..]);
                    g.index = g.args.len;
                    return null;
                }
                if (a.len < 2 or a[0] != '-') {
                    try g.operands.append(g.ctx.gpa, a);
                    g.index += 1;
                    continue;
                }
                if (a[1] == '-') return g.long(a[2..]);
                g.sub = 1;
                break;
            }
        }
        const a = g.args[g.index];
        const ch = a[g.sub];
        g.sub += 1;
        const last = g.sub >= a.len;
        const pos = std.mem.indexOfScalar(u8, g.shorts, ch);
        if (pos == null or ch == ':') {
            g.ctx.err.print("{s}: invalid option -- '{c}'\n", .{ g.ctx.prog, ch }) catch {};
            g.endCluster(last);
            return '?';
        }
        const wants = pos.? + 1 < g.shorts.len and g.shorts[pos.? + 1] == ':';
        if (!wants) {
            g.endCluster(last);
            return ch;
        }
        if (!last) {
            g.optarg = a[g.sub..];
            g.endCluster(true);
            return ch;
        }
        g.endCluster(true);
        if (g.index >= g.args.len) {
            g.ctx.err.print("{s}: option requires an argument -- '{c}'\n", .{ g.ctx.prog, ch }) catch {};
            return '?';
        }
        g.optarg = g.args[g.index];
        g.index += 1;
        return ch;
    }

    fn endCluster(g: *Getopt, last: bool) void {
        if (!last) return;
        g.sub = 0;
        g.index += 1;
    }

    fn long(g: *Getopt, text: []const u8) ?u8 {
        g.index += 1;
        const eq = std.mem.indexOfScalar(u8, text, '=');
        const name = text[0 .. eq orelse text.len];
        var found: ?LongOption = null;
        var ambiguous = false;
        for (g.longs) |o| {
            if (std.mem.eql(u8, o.name, name)) {
                found = o;
                ambiguous = false;
                break;
            }
            if (!std.mem.startsWith(u8, o.name, name)) continue;
            if (found) |f| {
                if (f.has_arg != o.has_arg or f.code != o.code) ambiguous = true;
            } else found = o;
        }
        if (ambiguous) {
            g.ctx.err.print("{s}: option '--{s}' is ambiguous; possibilities:", .{ g.ctx.prog, name }) catch {};
            for (g.longs) |o| if (std.mem.startsWith(u8, o.name, name)) g.ctx.err.print(" '--{s}'", .{o.name}) catch {};
            g.ctx.err.writeAll("\n") catch {};
            return '?';
        }
        const o = found orelse {
            g.ctx.err.print("{s}: unrecognized option '--{s}'\n", .{ g.ctx.prog, text }) catch {};
            return '?';
        };
        if (eq) |i| {
            if (!o.has_arg) {
                g.ctx.err.print("{s}: option '--{s}' doesn't allow an argument\n", .{ g.ctx.prog, o.name }) catch {};
                return '?';
            }
            g.optarg = text[i + 1 ..];
        } else if (o.has_arg) {
            if (g.index >= g.args.len) {
                g.ctx.err.print("{s}: option '--{s}' requires an argument\n", .{ g.ctx.prog, o.name }) catch {};
                return '?';
            }
            g.optarg = g.args[g.index];
            g.index += 1;
        }
        return o.code;
    }
};

// ---- tests ----

const testing = std.testing;

/// A temporary HOME for running a tool, with its output captured.
pub const TestHome = struct {
    tmp: testing.TmpDir,
    root: []u8,
    env: Env,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    ctx: Ctx,

    pub fn init(t: *TestHome) !void {
        const gpa = testing.allocator;
        t.tmp = testing.tmpDir(.{});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        t.root = try gpa.dupe(u8, buf[0..try t.tmp.dir.realPath(testing.io, &buf)]);
        t.env = .init(gpa);
        try t.env.put("HOME", t.root);
        const etc = try std.fmt.allocPrint(gpa, "{s}/etc", .{t.root});
        defer gpa.free(etc);
        try t.env.put("XDG_CONFIG_DIRS", etc);
        t.out = .init(gpa);
        t.err = .init(gpa);
        t.ctx = .{
            .gpa = gpa,
            .io = testing.io,
            .env = &t.env,
            .prog = "tool",
            .out = &t.out.writer,
            .err = &t.err.writer,
            .pkgconfdir = "/nonexistent",
            .version = "1.0",
        };
    }

    pub fn deinit(t: *TestHome) void {
        t.out.deinit();
        t.err.deinit();
        t.env.deinit();
        testing.allocator.free(t.root);
        t.tmp.cleanup();
    }

    pub fn put(t: *TestHome, sub_path: []const u8, data: []const u8) !void {
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data, .flags = .{} });
    }

    pub fn putDir(t: *TestHome, sub_path: []const u8) !void {
        try t.tmp.dir.createDirPath(testing.io, sub_path);
    }

    pub fn get(t: *TestHome, sub_path: []const u8) ![]u8 {
        return t.tmp.dir.readFileAlloc(testing.io, sub_path, testing.allocator, .unlimited);
    }

    pub fn expectFile(t: *TestHome, sub_path: []const u8, expected: []const u8) !void {
        const got = try t.get(sub_path);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(expected, got);
    }

    /// `text` with @H@ replaced by the HOME directory.
    pub fn sub(t: *TestHome, text: []const u8) ![]u8 {
        return std.mem.replaceOwned(u8, testing.allocator, text, "@H@", t.root);
    }
};

fn parseAll(t: *TestHome, args: []const []const u8, shorts: []const u8, longs: []const LongOption) ![]u8 {
    var g: Getopt = .{ .ctx = &t.ctx, .args = args, .shorts = shorts, .longs = longs };
    defer g.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try g.next()) |c| {
        try out.append(testing.allocator, c);
        if (g.optarg) |a| try out.print(testing.allocator, "[{s}]", .{a});
    }
    for (g.operands.items) |o| try out.print(testing.allocator, " {s}", .{o});
    return out.toOwnedSlice(testing.allocator);
}

test "getopt_long permutes, clusters, abbreviates and reports like glibc" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const longs = [_]LongOption{
        .{ .name = "no-fonts", .code = 1 },
        .{ .name = "no-cursors", .code = 2 },
        .{ .name = "ignore", .has_arg = true, .code = 3 },
        .{ .name = "help", .code = 'h' },
    };
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "file", "--no-f", "-hv", "--ignore=A", "--ignore", "B", "--", "-x" }, "\x01hv\x03[A]\x03[B] file -x" },
        .{ &.{ "-", "--he", "x" }, "h - x" },
        .{ &.{"--no"}, "?" },
        .{ &.{"--nope=1"}, "?" },
        .{ &.{"--help=1"}, "?" },
        .{ &.{"--ignore"}, "?" },
        .{ &.{"-hq"}, "h?" },
    };
    for (cases) |cs| {
        const got = try parseAll(&t, cs[0], "hv", &longs);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(cs[1], got);
    }
    try testing.expectEqualStrings(
        "tool: option '--no' is ambiguous; possibilities: '--no-fonts' '--no-cursors'\n" ++
            "tool: unrecognized option '--nope=1'\n" ++
            "tool: option '--help' doesn't allow an argument\n" ++
            "tool: option '--ignore' requires an argument\n" ++
            "tool: invalid option -- 'q'\n",
        t.err.written(),
    );

    const arg = try parseAll(&t, &.{ "-wfoo", "-w", "bar", "x" }, "w:", &.{});
    defer testing.allocator.free(arg);
    try testing.expectEqualStrings("w[foo]w[bar] x", arg);
}

test "wfindfile searches each directory, expanding ~ and variables" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir("b");
    try t.put("b/img.png", "");
    const gpa = testing.allocator;
    const found = (try findFile(gpa, &t.env, t.root, "/nonexistent:~/a:$HOME/b/", "img.png")).?;
    defer gpa.free(found);
    const want = try t.sub("@H@/b/img.png");
    defer gpa.free(want);
    try testing.expectEqualStrings(want, found);
    try testing.expect(try findFile(gpa, &t.env, t.root, "~/a", "img.png") == null);
    const tilde = (try findFile(gpa, &t.env, t.root, "~/a", "~/b/img.png")).?;
    defer gpa.free(tilde);
    try testing.expectEqualStrings(want, tilde);
}
