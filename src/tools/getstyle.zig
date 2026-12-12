//! waystep-getstyle (util/getstyle.c): prints the style options of the
//! WindowMaker domain (the user's merged over the global one), writes them
//! to a file, or makes a theme pack of them, with the images they use, in
//! $XDG_DATA_HOME/waystep/Themes/NAME.themed.

const std = @import("std");
const common = @import("common.zig");
const fontconv = @import("fontconv.zig");
const Ctx = common.Ctx;
const PropList = common.PropList;
const str = common.str;

/// The style options; setstyle clears the ones a style leaves out.
pub const options = [_][]const u8{
    "TitleJustify",            "ClipTitleFont",            "WindowTitleFont",  "MenuTitleFont",
    "MenuTextFont",            "IconTitleFont",            "LargeDisplayFont", "HighlightColor",
    "HighlightTextColor",      "ClipTitleColor",           "CClipTitleColor",  "FTitleColor",
    "PTitleColor",             "UTitleColor",              "FTitleBack",       "PTitleBack",
    "UTitleBack",              "ResizebarBack",            "MenuTitleColor",   "MenuTextColor",
    "MenuDisabledColor",       "MenuTitleBack",            "MenuTextBack",     "IconBack",
    "IconTitleColor",          "IconTitleBack",            "FrameBorderWidth", "FrameBorderColor",
    "FrameFocusedBorderColor", "FrameSelectedBorderColor", "MenuStyle",        "WindowTitleExtendSpace",
    "MenuTitleExtendSpace",    "MenuTextExtendSpace",
};

/// The theme options, added with -t and -p.
const theme_options = [_][]const u8{
    "WorkspaceBack",           "NormalCursor",         "ArrowCursor",            "MoveCursor",
    "ResizeCursor",            "TopLeftResizeCursor",  "TopRightResizeCursor",   "BottomLeftResizeCursor",
    "BottomRightResizeCursor", "VerticalResizeCursor", "HorizontalResizeCursor", "WaitCursor",
    "QuestionCursor",          "TextCursor",           "SelectCursor",
};

const font_options = [_][]const u8{
    "ClipTitleFont", "WindowTitleFont", "MenuTitleFont", "MenuTextFont", "IconTitleFont", "LargeDisplayFont",
};

fn isFontOption(option: []const u8) bool {
    for (font_options) |o| if (std.ascii.eqlIgnoreCase(option, o)) return true;
    return false;
}

const Pack = struct {
    ctx: *Ctx,
    /// The theme directory, ending in '/'.
    dir: []const u8,
    /// PixmapPath as waystep searches it.
    search: []const u8,

    /// wcopy_file: copies regular file `src` to `name` in the pack.
    fn copy(p: *const Pack, src: []const u8, name: []const u8) void {
        const gpa = p.ctx.gpa;
        const from = common.gnustep_paths.expandPath(gpa, p.ctx.env, p.ctx.home(), src) catch null orelse return;
        defer gpa.free(from);
        const st = std.Io.Dir.cwd().statFile(p.ctx.io, from, .{ .follow_symlinks = false }) catch |e| {
            p.ctx.warn("Could not open input file \"{s}\": {s}", .{ from, common.describe(e) });
            return;
        };
        if (st.kind != .file) return;
        const to = std.mem.concat(gpa, u8, &.{ p.dir, name }) catch return;
        defer gpa.free(to);
        std.Io.Dir.copyFile(.cwd(), from, .cwd(), to, p.ctx.io, .{}) catch |e|
            p.ctx.warn("Could not copy \"{s}\" to \"{s}\": {t}", .{ from, to, e });
    }

    /// Copies the image in item `index` of `texture` into the pack. A
    /// path is replaced by its file name; a bare name is looked up in
    /// PixmapPath and kept.
    fn take(p: *const Pack, texture: *PropList, index: usize) !void {
        const file = str(texture.at(index)) orelse return;
        if (std.mem.lastIndexOfScalar(u8, file, '/')) |slash| {
            const name = try p.ctx.gpa.dupe(u8, file[slash + 1 ..]);
            defer p.ctx.gpa.free(name);
            p.copy(file, name);
            try common.replaceItem(texture, index, try PropList.createString(p.ctx.gpa, name));
        } else {
            // findCopyFile. Window Maker deletes the half-made pack when
            // an image is missing, and then cannot write the style; this
            // keeps the pack and warns.
            const full = try common.findFile(p.ctx.gpa, p.ctx.env, p.ctx.home(), p.search, file) orelse {
                p.ctx.warn("Could not find file {s}", .{file});
                return;
            };
            defer p.ctx.gpa.free(full);
            p.copy(full, file);
        }
    }
};

/// makeThemePack: copies the images the style's textures use into the
/// theme directory and points the textures at the copies.
fn makeThemePack(ctx: *Ctx, style: *PropList, dir: []const u8, search: []const u8) !bool {
    std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |e| {
        ctx.warn("Could not make theme dir {s}: {t}", .{ dir, e });
        return false;
    };
    const pack: Pack = .{ .ctx = ctx, .dir = dir, .search = search };
    const keys = try style.keys();
    defer keys.release();
    for (keys.items()) |key| {
        const value = style.get(key) orelse continue;
        if (!value.isArray() or value.count() <= 2) continue;
        const t = str(value.at(0)) orelse continue;
        for ([_][]const u8{ "tpixmap", "spixmap", "cpixmap", "mpixmap", "tdgradient", "tvgradient", "thgradient" }) |kind| {
            if (std.ascii.eqlIgnoreCase(t, kind)) try pack.take(value, 1);
        }
        if (std.ascii.eqlIgnoreCase(t, "bitmap")) {
            try pack.take(value, 1);
            try pack.take(value, 2);
        }
    }
    return true;
}

fn usage(ctx: *Ctx, full: bool, code: u8) u8 {
    ctx.print("Usage: {s} [-t] [-p] [-h] [-v] [file]\n", .{ctx.prog});
    if (full) ctx.print(
        \\Retrieves style/theme configuration and outputs to $XDG_DATA_HOME/waystep/Themes/file.themed/style or to stdout
        \\
        \\  -h, --help           display this help and exit
        \\  -v, --version        output version information and exit
        \\  -t, --theme-options  output theme related options when producing a style file
        \\  -p, --pack           produce output as a theme pack
        \\
    , .{});
    return code;
}

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var theme_too = false;
    var make_pack = false;
    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "ptvh", .longs = &.{
        .{ .name = "pack", .code = 'p' },
        .{ .name = "theme-options", .code = 't' },
        .{ .name = "version", .code = 'v' },
        .{ .name = "help", .code = 'h' },
    } };
    defer g.deinit();
    while (try g.next()) |ch| switch (ch) {
        'v' => return ctx.printVersion(),
        'h' => return usage(ctx, true, 0),
        'p' => {
            make_pack = true;
            theme_too = true;
        },
        't' => theme_too = true,
        else => return usage(ctx, false, 1),
    };
    const operands = g.operands.items;
    if (operands.len > 1) return usage(ctx, false, 1);
    const style_file: ?[]const u8 = if (operands.len == 1) operands[0] else null;
    if (make_pack and style_file == null) {
        ctx.print("{s}: you must supply a name for the theme pack\n", .{ctx.prog});
        return 1;
    }

    const saved = common.setCaseSensitive(false);
    defer _ = common.setCaseSensitive(saved);

    const path = try ctx.userPath("WindowMaker");
    defer gpa.free(path);
    var prop = ctx.readDomain("WindowMaker", path) orelse {
        ctx.print("{s}: could not load WindowMaker configuration file \"{s}\".\n", .{ ctx.prog, path });
        return 1;
    };
    defer prop.release();
    const global_path = try ctx.globalPath("WindowMaker");
    defer gpa.free(global_path);
    if (ctx.read(global_path)) |global| {
        if (global.isDictionary() and prop.isDictionary()) {
            try global.merge(prop, true);
            prop.release();
            prop = global;
        } else global.release();
    }
    if (!prop.isDictionary()) {
        ctx.print("{s}: could not load WindowMaker configuration file \"{s}\".\n", .{ ctx.prog, path });
        return 1;
    }

    const style = try PropList.createDictionary(gpa);
    defer style.release();
    for (options) |name| {
        const value = prop.getStr(name) orelse continue;
        var v = value.retain();
        defer v.release();
        if (isFontOption(name)) if (str(value)) |old| if (try fontconv.convert(gpa, old)) |new| {
            defer gpa.free(new);
            v.release();
            v = try PropList.createString(gpa, new);
        };
        try style.putStr(name, v);
    }
    if (theme_too) for (theme_options) |name| {
        if (prop.getStr(name)) |v| try style.putStr(name, v);
    };

    if (make_pack) {
        const data = try ctx.dir(.data);
        defer gpa.free(data);
        const dir = try std.fmt.allocPrint(gpa, "{s}/Themes/{s}.themed/", .{ data, style_file.? });
        defer gpa.free(dir);
        const search = try common.pixmapSearchPath(ctx, prop.getStr("PixmapPath"));
        defer gpa.free(search);
        if (!try makeThemePack(ctx, style, dir, search)) return 1;
        const out = try std.mem.concat(gpa, u8, &.{ dir, "style" });
        defer gpa.free(out);
        return if (ctx.write(style, out)) 0 else 1;
    }
    if (style_file) |f| return if (ctx.write(style, f)) 0 else 1;
    style.writeDescription(ctx.out, true) catch {};
    ctx.print("\n", .{});
    return 0;
}

// ---- tests ----

const testing = std.testing;

test "the style options come from the user domain over the global one" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir("etc/waystep");
    try t.put("etc/waystep/WindowMaker", "{ FTitleColor = black; MenuStyle = normal; IconSize = 64; WorkspaceBack = (solid, red); }");
    try t.putDir(".config/waystep");
    try t.put(".config/waystep/WindowMaker",
        \\{ ftitlecolor = white; WindowTitleFont = "-*-helvetica-bold-r-normal-*-12-*-*-*-*-*-*-*"; }
    );
    try testing.expectEqual(0, try run(&t.ctx, &.{}));
    try testing.expectEqualStrings(
        \\{
        \\  FTitleColor = white;
        \\  MenuStyle = normal;
        \\  WindowTitleFont = "helvetica:bold:pixelsize=12";
        \\}
        \\
    , t.out.written());

    // -t adds the theme options; the file is written as WINGs writes.
    const file = try t.sub("@H@/out.style");
    defer testing.allocator.free(file);
    try testing.expectEqual(0, try run(&t.ctx, &.{ file, "-t" }));
    const got = try common.proplist.parseFile(testing.allocator, testing.io, t.tmp.dir, "out.style", null);
    defer got.release();
    try testing.expect(got.getStr("WorkspaceBack") != null);
    try testing.expectEqual(4, got.count());
}

test "a theme pack copies the images into the data directory" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir(".config/waystep");
    try t.putDir("pics");
    try t.put("pics/back.png", "BACK");
    try t.putDir(".local/share/waystep/Backgrounds");
    try t.put(".local/share/waystep/Backgrounds/tile.png", "TILE");
    try t.put(".config/waystep/WindowMaker",
        \\{ WorkspaceBack = (spixmap, "~/pics/back.png", black);
        \\  FTitleBack = (tpixmap, tile.png, gray); UTitleBack = (tpixmap, missing.png, gray); }
    );
    try testing.expectEqual(0, try run(&t.ctx, &.{ "-p", "Mine" }));
    try t.expectFile(".local/share/waystep/Themes/Mine.themed/back.png", "BACK");
    try t.expectFile(".local/share/waystep/Themes/Mine.themed/tile.png", "TILE");
    const style = try common.proplist.parseFile(testing.allocator, testing.io, t.tmp.dir, ".local/share/waystep/Themes/Mine.themed/style", null);
    defer style.release();
    try testing.expectEqualStrings("back.png", str(style.getStr("WorkspaceBack").?.at(1)).?);
    try testing.expectEqualStrings("tile.png", str(style.getStr("FTitleBack").?.at(1)).?);
    try testing.expectEqualStrings("tool: Could not find file missing.png\n", t.err.written());

    try testing.expectEqual(1, try run(&t.ctx, &.{"-p"}));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), "tool: you must supply a name for the theme pack\n"));
}
