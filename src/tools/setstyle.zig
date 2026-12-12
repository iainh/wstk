//! waystep-setstyle (util/setstyle.c): merges a style file or a theme
//! pack (a directory with a `style` file, such as Foo.themed) into the
//! user's WindowMaker domain. A running waystep sees the file change and
//! applies it, as Window Maker does on the Reconfigure message. Style
//! options the style leaves out are removed first, so they return to
//! their defaults instead of keeping an earlier style's values.

const std = @import("std");
const common = @import("common.zig");
const fontconv = @import("fontconv.zig");
const getstyle = @import("getstyle.zig");
const Ctx = common.Ctx;
const PropList = common.PropList;
const str = common.str;
const eqlIgnoreCase = common.eqlIgnoreCase;

const font_options = [_][]const u8{
    "IconTitleFont", "ClipTitleFont", "LargeDisplayFont", "MenuTextFont", "MenuTitleFont", "WindowTitleFont",
};

const cursor_options = [_][]const u8{
    "NormalCursor",         "ArrowCursor",            "MoveCursor",             "ResizeCursor",
    "TopLeftResizeCursor",  "TopRightResizeCursor",   "BottomLeftResizeCursor", "BottomRightResizeCursor",
    "VerticalResizeCursor", "HorizontalResizeCursor", "WaitCursor",             "QuestionCursor",
    "TextCursor",           "SelectCursor",
};

fn isOneOf(option: []const u8, list: []const []const u8) bool {
    for (list) |o| if (std.ascii.eqlIgnoreCase(option, o)) return true;
    return false;
}

fn isAnyOf(t: ?[]const u8, list: []const []const u8) bool {
    return isOneOf(t orelse return false, list);
}

/// "PREFIX/FILE" in place of item `index` of `texture`.
fn prefixItem(ctx: *Ctx, texture: *PropList, index: usize, prefix: []const u8) !void {
    // sprintf("%s/%s") prints a missing string as "(null)".
    const file = str(texture.at(index)) orelse "(null)";
    try common.replaceItem(texture, index, try common.createStringFmt(ctx.gpa, "{s}/{s}", .{ prefix, file }));
}

/// hackPathInTexture: makes the files of a texture from a theme pack
/// point into the pack.
fn hackPathInTexture(ctx: *Ctx, texture: *PropList, prefix: []const u8) !void {
    const t = str(texture.at(0)) orelse return;
    if (isOneOf(t, &.{ "tpixmap", "spixmap", "mpixmap", "cpixmap", "fpixmap", "tvgradient", "thgradient", "tdgradient" })) {
        try prefixItem(ctx, texture, 1, prefix);
    } else if (std.ascii.eqlIgnoreCase(t, "bitmap")) {
        try prefixItem(ctx, texture, 1, prefix);
        try prefixItem(ctx, texture, 2, prefix);
    }
}

fn hackPaths(ctx: *Ctx, style: *PropList, prefix: []const u8) !void {
    const keys = try style.keys();
    defer keys.release();
    for (keys.items()) |key| {
        const value = style.get(key) orelse continue;
        if (eqlIgnoreCase(key.getString(), "WorkspaceSpecificBack")) {
            if (!value.isArray()) continue;
            for (value.items()) |texture| {
                if (texture.isArray() and texture.count() > 2) try hackPathInTexture(ctx, texture, prefix);
            }
        } else if (value.isArray() and value.count() > 2) {
            try hackPathInTexture(ctx, value, prefix);
        }
    }
}

/// getColor: a colour for a texture, for the options a style may lack.
/// The caller owns a reference to the result.
fn getColor(ctx: *Ctx, texture: *PropList) !?*PropList {
    if (!texture.isArray()) return null;
    const t = str(texture.at(0)) orelse return null;
    if (std.ascii.eqlIgnoreCase(t, "solid")) return retained(texture.at(1));
    if (isOneOf(t, &.{ "dgradient", "hgradient", "vgradient" })) {
        // Without a display: the average of two #rrggbb colours.
        const c1 = texture.at(1);
        if (hexColor(str(c1))) |a| if (hexColor(str(texture.at(2)))) |b| {
            return try common.createStringFmt(ctx.gpa, "#{x:0>2}{x:0>2}{x:0>2}", .{
                (a[0] + b[0]) / 2, (a[1] + b[1]) / 2, (a[2] + b[2]) / 2,
            });
        };
        return retained(c1);
    }
    if (isOneOf(t, &.{ "mdgradient", "mhgradient", "mvgradient" })) return retained(texture.at(1));
    if (isOneOf(t, &.{ "tpixmap", "cpixmap", "spixmap" })) return retained(texture.at(2));
    return null;
}

fn retained(pl: ?*PropList) ?*PropList {
    return (pl orelse return null).retain();
}

/// sscanf("#%2x%2x%2x"): up to two hex digits for each of three values.
fn hexColor(s: ?[]const u8) ?[3]u32 {
    const text = s orelse return null;
    if (text.len == 0 or text[0] != '#') return null;
    var out: [3]u32 = undefined;
    var p: usize = 1;
    for (&out) |*v| {
        var n: usize = 0;
        var x: u32 = 0;
        while (n < 2 and p < text.len) : ({
            n += 1;
            p += 1;
        }) {
            x = x * 16 + (std.fmt.charToDigit(text[p], 16) catch break);
        }
        if (n == 0) return null;
        v.* = x;
    }
    return out;
}

/// hackStyle: drops ignored fonts and cursors, converts XLFD fonts, and
/// fills in IconTitleColor, IconTitleBack, ResizebarBack and MenuStyle
/// for styles made before they existed.
fn hackStyle(ctx: *Ctx, style: *PropList, ignore_fonts: bool, ignore_cursors: bool) !void {
    const gpa = ctx.gpa;
    var found_icon_title = false;
    var found_resizebar_back = false;
    const keys = try style.keys();
    defer keys.release();
    for (keys.items()) |key| {
        const name = key.getString() orelse continue;
        if (ignore_fonts and isOneOf(name, &font_options)) {
            style.remove(key);
            continue;
        }
        if (ignore_cursors and isOneOf(name, &cursor_options)) {
            style.remove(key);
            continue;
        }
        if (isOneOf(name, &font_options)) {
            if (str(style.get(key))) |old| if (try fontconv.convert(gpa, old)) |new| {
                defer gpa.free(new);
                const v = try PropList.createString(gpa, new);
                defer v.release();
                try style.put(key, v);
            };
        }
        if (isOneOf(name, &.{ "IconTitleColor", "IconTitleBack" })) {
            found_icon_title = true;
        } else if (std.ascii.eqlIgnoreCase(name, "ResizebarBack")) {
            found_resizebar_back = true;
        }
    }

    if (!found_icon_title) {
        if (style.getStr("FTitleColor")) |v| try style.putStr("IconTitleColor", v);
        if (style.getStr("FTitleBack")) |back| if (try getColor(ctx, back)) |v| {
            defer v.release();
            try style.putStr("IconTitleBack", v);
        };
    }
    if (!found_resizebar_back) {
        if (style.getStr("UTitleBack")) |back| if (try getColor(ctx, back)) |v| {
            defer v.release();
            const t = try PropList.createArray(gpa);
            defer t.release();
            const solid = try PropList.createString(gpa, "solid");
            defer solid.release();
            try t.append(solid);
            try t.append(v);
            try style.putStr("ResizebarBack", t);
        };
    }
    if (style.getStr("MenuStyle") == null) {
        const v = try PropList.createString(gpa, "normal");
        defer v.release();
        try style.putStr("MenuStyle", v);
    }
}

fn usage(ctx: *Ctx, full: bool, code: u8) u8 {
    ctx.print("Usage: {s} [OPTIONS] FILE\n", .{ctx.prog});
    if (full) ctx.print(
        \\Reads style/theme configuration from FILE and updates WayStep.
        \\
        \\  --no-fonts          ignore font related options
        \\  --no-cursors        ignore cursor related options
        \\  --ignore <option>   ignore changes in the specified option
        \\  -h, --help          display this help and exit
        \\  -v, --version       output version information and exit
        \\
    , .{});
    return code;
}

const max_options = 128;

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var ignore_fonts = false;
    var ignore_cursors = false;
    var ignore: std.ArrayList([]const u8) = .empty;
    defer ignore.deinit(gpa);

    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "hv", .longs = &.{
        .{ .name = "version", .code = 'v' },
        .{ .name = "help", .code = 'h' },
        .{ .name = "no-fonts", .code = 1 },
        .{ .name = "no-cursors", .code = 2 },
        .{ .name = "ignore", .has_arg = true, .code = 3 },
    } };
    defer g.deinit();
    while (try g.next()) |ch| switch (ch) {
        'v' => return ctx.printVersion(),
        'h' => return usage(ctx, true, 0),
        1 => ignore_fonts = true,
        2 => ignore_cursors = true,
        3 => {
            if (ignore.items.len >= max_options) {
                ctx.print("Maximum {d} `ignore' arguments\n", .{max_options});
                return 1;
            }
            try ignore.append(gpa, g.optarg.?);
        },
        else => return usage(ctx, false, 1),
    };
    if (g.operands.items.len != 1) return usage(ctx, false, 1);
    const file = g.operands.items[0];

    const saved = common.setCaseSensitive(false);
    defer _ = common.setCaseSensitive(saved);

    const path = try ctx.userPath("WindowMaker");
    defer gpa.free(path);
    const prop = ctx.readDomain("WindowMaker", path) orelse {
        ctx.print("{s}: could not load WindowMaker configuration file \"{s}\".\n", .{ ctx.prog, path });
        return 1;
    };
    defer prop.release();

    const st = std.Io.Dir.cwd().statFile(ctx.io, file, .{}) catch |e| {
        ctx.err.print("{s}: {s}\n", .{ file, common.describe(e) }) catch {};
        return 1;
    };
    var style: *PropList = undefined;
    if (st.kind == .directory) {
        // A theme pack: its files are referred to from the style with
        // the pack's real path, with ~ for the home directory.
        const real = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, file, gpa) catch |e| {
            ctx.err.print("{s}: {s}\n", .{ file, common.describe(e) }) catch {};
            return 1;
        };
        defer gpa.free(real);
        const style_path = try std.mem.concat(gpa, u8, &.{ real, "/style" });
        defer gpa.free(style_path);
        const is_file = if (std.Io.Dir.cwd().statFile(ctx.io, style_path, .{})) |s| s.kind == .file else |_| false;
        if (!is_file) {
            ctx.print("{s}: {s}: style file not found or not a file\n", .{ ctx.prog, style_path });
            return 1;
        }
        style = ctx.read(style_path) orelse {
            ctx.print("{s}: could not load style file.\n", .{ctx.prog});
            return 1;
        };
        const home = ctx.home();
        const prefix = if (home.len > 1 and std.mem.startsWith(u8, real, home))
            try std.mem.concat(gpa, u8, &.{ "~", real[home.len..] })
        else
            try gpa.dupe(u8, real);
        defer gpa.free(prefix);
        try hackPaths(ctx, style, prefix);
    } else {
        style = ctx.read(file) orelse {
            ctx.print("{s}:could not load style file.\n", .{ctx.prog});
            return 1;
        };
    }
    defer style.release();

    if (!style.isDictionary()) {
        ctx.print("{s}: '{s}' is not a style file/theme\n", .{ ctx.prog, file });
        return 1;
    }
    try hackStyle(ctx, style, ignore_fonts, ignore_cursors);
    for (ignore.items) |name| style.removeStr(name);

    if (!prop.isDictionary()) {
        ctx.print("{s}: could not load WindowMaker configuration file \"{s}\".\n", .{ ctx.prog, path });
        return 1;
    }
    // Unlike Window Maker, a style option the style leaves out goes back to
    // its default, so an earlier style's border colours and the like do not
    // stay behind. Ignored options keep the user's value.
    for (getstyle.options) |name| {
        if (style.getStr(name) != null) continue;
        if (ignore_fonts and isOneOf(name, &font_options)) continue;
        if (isOneOf(name, ignore.items)) continue;
        prop.removeStr(name);
    }
    try prop.merge(style, true);
    return if (ctx.write(prop, path)) 0 else 1;
}

// ---- tests ----

const testing = std.testing;

test "a style merges into the user's WindowMaker domain, filling in what old styles lack" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/WindowMaker", "{ IconSize = 64; FTitleBack = (solid, red); }");
    try t.put("old.style",
        \\{ FTitleBack = (dgradient, "#102030", "#305070"); FTitleColor = white;
        \\  UTitleBack = (solid, gray); WindowTitleFont = "-*-helvetica-bold-r-normal-*-12-*-*-*-*-*-*-*";
        \\  MenuTextFont = "Sans:pixelsize=10"; NormalCursor = (builtin, left_ptr); }
    );
    const file = try t.sub("@H@/old.style");
    defer testing.allocator.free(file);
    try testing.expectEqual(0, try run(&t.ctx, &.{ "--no-cursors", file }));
    // What Window Maker's setstyle writes for the same files.
    try t.expectFile(".config/waystep/WindowMaker",
        \\{
        \\  FTitleColor = white;
        \\  ResizebarBack = (solid, gray);
        \\  MenuStyle = normal;
        \\  IconTitleColor = white;
        \\  IconTitleBack = "#203850";
        \\  FTitleBack = (dgradient, "#102030", "#305070");
        \\  UTitleBack = (solid, gray);
        \\  WindowTitleFont = "helvetica:bold:pixelsize=12";
        \\  IconSize = 64;
        \\  MenuTextFont = "Sans:pixelsize=10";
        \\}
        \\
    );
}

test "style options a style leaves out return to their defaults, unless ignored" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/WindowMaker", "{ IconSize = 64; }");
    try t.put("grey.style",
        \\{ FrameBorderColor = "#b6b6b3"; FrameFocusedBorderColor = "#b6b6b3";
        \\  MenuTextFont = Cantarell; MenuStyle = flat; }
    );
    try t.put("plain.style", "{ FTitleColor = white; }");
    const grey = try t.sub("@H@/grey.style");
    defer testing.allocator.free(grey);
    const plain = try t.sub("@H@/plain.style");
    defer testing.allocator.free(plain);
    try testing.expectEqual(0, try run(&t.ctx, &.{grey}));
    try testing.expectEqual(0, try run(&t.ctx, &.{ "--no-fonts", "--ignore", "framefocusedbordercolor", plain }));
    try t.expectFile(".config/waystep/WindowMaker",
        \\{
        \\  FTitleColor = white;
        \\  MenuStyle = normal;
        \\  IconTitleColor = white;
        \\  FrameFocusedBorderColor = "#b6b6b3";
        \\  IconSize = 64;
        \\  MenuTextFont = Cantarell;
        \\}
        \\
    );
}

test "a theme pack's files are referred to inside the pack, with ~ for HOME" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/WindowMaker", "{}");
    try t.putDir("themes/Blue.themed");
    try t.put("themes/Blue.themed/style",
        \\{ WorkspaceBack = (spixmap, back.png, black); MenuStyle = flat;
        \\  WorkspaceSpecificBack = ((tpixmap, a.png, red), (solid, blue));
        \\  IconBack = (bitmap, b.xbm, m.xbm, red, blue); IconTitleBack = gray;
        \\  ResizebarBack = (solid, black); MenuTextFont = Sans; }
    );
    const pack = try t.sub("@H@/themes/../themes/Blue.themed");
    defer testing.allocator.free(pack);
    try testing.expectEqual(0, try run(&t.ctx, &.{ "--ignore", "MenuTextFont", pack }));
    // What Window Maker's setstyle writes for the same pack.
    try t.expectFile(".config/waystep/WindowMaker",
        \\{
        \\  MenuStyle = flat;
        \\  ResizebarBack = (solid, black);
        \\  IconTitleBack = gray;
        \\  IconBack = (
        \\    bitmap,
        \\    "~/themes/Blue.themed/b.xbm",
        \\    "~/themes/Blue.themed/m.xbm",
        \\    red,
        \\    blue
        \\  );
        \\  WorkspaceSpecificBack = ((tpixmap, "~/themes/Blue.themed/a.png", red), (solid, blue));
        \\  WorkspaceBack = (spixmap, "~/themes/Blue.themed/back.png", black);
        \\}
        \\
    );

    // Outside HOME the real path is kept.
    try t.env.put("HOME", "/nonexistent");
    try t.put(".config/waystep/WindowMaker", "{}");
    const config_home = try t.sub("@H@/.config");
    defer testing.allocator.free(config_home);
    try t.env.put("XDG_CONFIG_HOME", config_home);
    try testing.expectEqual(0, try run(&t.ctx, &.{pack}));
    const merged = try t.get(".config/waystep/WindowMaker");
    defer testing.allocator.free(merged);
    const real = try t.sub("\"@H@/themes/Blue.themed/back.png\"");
    defer testing.allocator.free(real);
    try testing.expect(std.mem.indexOf(u8, merged, real) != null);

    try testing.expectEqual(1, try run(&t.ctx, &.{t.root}));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), "/style: style file not found or not a file\n"));
}
