//! The look of windows, menus and icons: the WPreferences and WScreen
//! fields Window Maker's drawing code reads. initDefaults gives the stock
//! values (WindowMaker defaults of 0.96.0); loading them from the user's
//! defaults is a matter of filling the same fields from
//! config/defaults.zig, whose Texture values `Texture.fromDefaults` takes.

const std = @import("std");
const raster = @import("../render/raster.zig");
const defaults = @import("../config/defaults.zig");
const texture = @import("texture.zig");
const pixmaps = @import("pixmaps.zig");
const Allocator = std.mem.Allocator;

pub const Texture = texture.Texture;
pub const Color = defaults.Color;

/// TITLEBAR_EXTEND_SPACE in wconfig.h.
pub const titlebar_extend_space = 4;

/// Title bar states, indexed like WS_FOCUSED, WS_UNFOCUSED and WS_PFOCUSED.
pub const State = enum(u2) { focused = 0, unfocused = 1, pfocused = 2 };

/// TitleJustify.
pub const Justify = enum { center, left, right };

pub const Theme = struct {
    gpa: Allocator,

    window_title_font: []const u8 = "Sans:bold:pixelsize=12",
    menu_title_font: []const u8 = "Sans:bold:pixelsize=12",
    menu_text_font: []const u8 = "Sans:pixelsize=12",
    icon_title_font: []const u8 = "Sans:pixelsize=9",
    clip_title_font: []const u8 = "Sans:bold:pixelsize=10",
    large_display_font: []const u8 = "Sans:pixelsize=24",
    /// The font names above were allocated (fromDefaults).
    fonts_owned: bool = false,

    /// FTitleBack, UTitleBack, PTitleBack.
    title_textures: [3]Texture,
    /// FTitleColor, UTitleColor, PTitleColor.
    title_colors: [3]Color,
    resizebar_texture: Texture,
    menu_title_texture: Texture,
    menu_text_texture: Texture,
    icon_back_texture: Texture,
    widget_texture: Texture,
    workspace_back: Texture,
    workspace_map_back: Texture,

    menu_title_color: Color,
    menu_text_color: Color,
    menu_disabled_color: Color,
    highlight_color: Color,
    highlight_text_color: Color,
    clip_title_color: Color,
    cclip_title_color: Color,
    icon_title_color: Color,
    icon_title_back: Color,

    justify: Justify = .center,
    title_style: texture.TitleStyle = .new,
    /// WindowTitleExtendSpace, WindowTitleMinHeight, WindowTitleMaxHeight.
    window_title_clearance: i32 = 0,
    window_title_min_height: i32 = 0,
    window_title_max_height: i32 = 0x7fffffff,
    menu_title_clearance: i32 = 0,
    menu_title_min_height: i32 = 0,
    menu_title_max_height: i32 = 0x7fffffff,
    menu_text_clearance: i32 = 0,
    icon_size: u32 = 64,

    frame_border_width: u32 = 1,
    /// WindowShadows: framed windows cast a drop shadow.
    window_shadows: bool = true,
    /// FrameCornerRadius: how round frames' outer corners are; 0 is square.
    frame_corner_radius: u32 = 6,
    frame_border_color: Color,
    frame_focused_border_color: Color,
    frame_selected_border_color: Color,

    /// WBUT_CLOSE, WBUT_BROKENCLOSE, WBUT_ICONIFY and WBUT_KILL
    /// (allocButtonPixmaps).
    button_close: pixmaps.Pixmap,
    button_broken_close: pixmaps.Pixmap,
    button_iconify: pixmaps.Pixmap,
    button_kill: pixmaps.Pixmap,

    /// The stock look: the defaults Window Maker 0.96.0 installs.
    pub fn initDefaults(gpa: Allocator) !Theme {
        var t: Theme = undefined;
        t = .{
            .gpa = gpa,
            .title_textures = .{ solid("black"), solid("rgb:aa/aa/aa"), solid("gray40") },
            .title_colors = .{ color("white"), color("black"), color("white") },
            .resizebar_texture = solid("rgb:aa/aa/aa"),
            .menu_title_texture = solid("black"),
            .menu_text_texture = (try Texture.fromDefaults(gpa, .{ .gradient = .{
                .direction = .vertical,
                .from = color("rgb:ee/ee/ee").rgb8(),
                .to = color("rgb:dc/dc/dc").rgb8(),
            } }, no_images)).?,
            .icon_back_texture = (try Texture.fromDefaults(gpa, .{ .gradient = .{
                .direction = .diagonal,
                .from = color("rgb:a6/a6/b6").rgb8(),
                .to = color("rgb:51/55/61").rgb8(),
            } }, no_images)).?,
            .widget_texture = solid("gray"),
            .workspace_back = solid("rgb:50/50/75"),
            .workspace_map_back = solid("black"),
            .menu_title_color = color("white"),
            .menu_text_color = color("black"),
            .menu_disabled_color = color("gray50"),
            .highlight_color = color("rgb:b4/b4/b4"),
            .highlight_text_color = color("black"),
            .clip_title_color = color("black"),
            .cclip_title_color = color("rgb:61/61/61"),
            .icon_title_color = color("white"),
            .icon_title_back = color("black"),
            .frame_border_color = color("black"),
            .frame_focused_border_color = color("black"),
            .frame_selected_border_color = color("white"),
            .button_close = undefined,
            .button_broken_close = undefined,
            .button_iconify = undefined,
            .button_kill = undefined,
        };
        try t.loadButtons();
        return t;
    }

    /// The look the Settings domain sets (the screen and preference
    /// fields wReadDefaults' update functions fill). Pixmap and textured
    /// gradient textures load their image through `loader`; one that does
    /// not load keeps the stock texture.
    pub fn fromDefaults(gpa: Allocator, d: *const defaults.Defaults, loader: texture.ImageLoader) !Theme {
        var t = try initDefaults(gpa);
        errdefer t.deinit();

        t.title_style = switch (d.enumeration("NewStyle", defaults.TitlebarStyle)) {
            .old => .old,
            .next => .next,
            else => .new,
        };
        if (t.title_style != .new) {
            inline for (.{ "button_close", "button_broken_close", "button_iconify", "button_kill" }) |f|
                @field(t, f).deinit(gpa);
            try t.loadButtons();
        }

        const textures = .{
            .{ "title_textures", 0, "FTitleBack" },
            .{ "title_textures", 1, "UTitleBack" },
            .{ "title_textures", 2, "PTitleBack" },
            .{ "resizebar_texture", null, "ResizebarBack" },
            .{ "menu_title_texture", null, "MenuTitleBack" },
            .{ "menu_text_texture", null, "MenuTextBack" },
            .{ "icon_back_texture", null, "IconBack" },
            .{ "widget_texture", null, "WidgetColor" },
            .{ "workspace_map_back", null, "WorkspaceMapBack" },
        };
        inline for (textures) |e| {
            const dst = if (comptime @TypeOf(e[1]) == @TypeOf(null)) &@field(t, e[0]) else &@field(t, e[0])[e[1]];
            if (d.texture(e[2])) |spec| if (try Texture.fromDefaults(gpa, spec, loader)) |tex| {
                dst.deinit(gpa);
                dst.* = tex;
            };
        }

        const colors = .{
            .{ "FTitleColor", "title_colors", 0 },
            .{ "UTitleColor", "title_colors", 1 },
            .{ "PTitleColor", "title_colors", 2 },
            .{ "MenuTitleColor", "menu_title_color", null },
            .{ "MenuTextColor", "menu_text_color", null },
            .{ "MenuDisabledColor", "menu_disabled_color", null },
            .{ "HighlightColor", "highlight_color", null },
            .{ "HighlightTextColor", "highlight_text_color", null },
            .{ "ClipTitleColor", "clip_title_color", null },
            .{ "CClipTitleColor", "cclip_title_color", null },
            .{ "IconTitleColor", "icon_title_color", null },
            .{ "IconTitleBack", "icon_title_back", null },
            .{ "FrameBorderColor", "frame_border_color", null },
            .{ "FrameFocusedBorderColor", "frame_focused_border_color", null },
            .{ "FrameSelectedBorderColor", "frame_selected_border_color", null },
        };
        inline for (colors) |e| if (d.color(e[0])) |col| {
            if (comptime @TypeOf(e[2]) == @TypeOf(null)) @field(t, e[1]) = col else @field(t, e[1])[e[2]] = col;
        };

        const fonts = .{
            .{ "window_title_font", "WindowTitleFont" },
            .{ "menu_title_font", "MenuTitleFont" },
            .{ "menu_text_font", "MenuTextFont" },
            .{ "icon_title_font", "IconTitleFont" },
            .{ "clip_title_font", "ClipTitleFont" },
            .{ "large_display_font", "LargeDisplayFont" },
        };
        inline for (fonts) |e| {
            const name = try gpa.dupe(u8, d.font(e[1]));
            if (t.fonts_owned) gpa.free(@field(t, e[0]));
            @field(t, e[0]) = name;
        }
        t.fonts_owned = true;

        t.justify = switch (d.enumeration("TitleJustify", defaults.Justification)) {
            .left => .left,
            .right => .right,
            else => .center,
        };
        t.window_title_clearance = d.int("WindowTitleExtendSpace");
        t.window_title_min_height = d.int("WindowTitleMinHeight");
        t.window_title_max_height = d.int("WindowTitleMaxHeight");
        t.menu_title_clearance = d.int("MenuTitleExtendSpace");
        t.menu_title_min_height = d.int("MenuTitleMinHeight");
        t.menu_title_max_height = d.int("MenuTitleMaxHeight");
        t.menu_text_clearance = d.int("MenuTextExtendSpace");
        // startup.c raises an IconSize below 16 to 16.
        t.icon_size = @intCast(@max(d.int("IconSize"), 16));
        t.frame_border_width = @intCast(@max(d.int("FrameBorderWidth"), 0));
        t.window_shadows = d.boolean("WindowShadows");
        t.frame_corner_radius = @intCast(@max(d.int("FrameCornerRadius"), 0));
        return t;
    }

    fn loadButtons(t: *Theme) !void {
        const next = t.title_style == .next;
        t.button_close = try pixmaps.Pixmap.fromArt(t.gpa, if (next) pixmaps.next_close else pixmaps.pred_close);
        errdefer t.button_close.deinit(t.gpa);
        t.button_broken_close = try pixmaps.Pixmap.fromArt(t.gpa, if (next) pixmaps.next_broken_close else pixmaps.pred_broken_close);
        errdefer t.button_broken_close.deinit(t.gpa);
        t.button_iconify = try pixmaps.Pixmap.fromArt(t.gpa, if (next) pixmaps.next_iconify else pixmaps.pred_iconify);
        errdefer t.button_iconify.deinit(t.gpa);
        t.button_kill = try pixmaps.Pixmap.fromArt(t.gpa, if (next) pixmaps.next_kill else pixmaps.pred_kill);
        if (!next) {
            t.button_close.strokes = &pixmaps.pred_close_strokes;
            t.button_broken_close.strokes = &pixmaps.pred_broken_close_strokes;
            t.button_kill.strokes = &pixmaps.pred_kill_strokes;
            t.button_iconify.strokes = &pixmaps.pred_iconify_strokes;
            t.button_iconify.square_caps = true;
        } else {
            t.button_close.shapes = &pixmaps.next_close_shapes;
            t.button_broken_close.shapes = &pixmaps.next_broken_close_shapes;
            t.button_kill.shapes = &pixmaps.next_kill_shapes;
            t.button_iconify.shapes = &pixmaps.next_iconify_shapes;
        }
    }

    pub fn deinit(t: *Theme) void {
        for (&t.title_textures) |*x| x.deinit(t.gpa);
        inline for (.{ "resizebar_texture", "menu_title_texture", "menu_text_texture", "icon_back_texture", "widget_texture", "workspace_back", "workspace_map_back" }) |f|
            @field(t, f).deinit(t.gpa);
        inline for (.{ "button_close", "button_broken_close", "button_iconify", "button_kill" }) |f|
            @field(t, f).deinit(t.gpa);
        if (t.fonts_owned) inline for (.{ "window_title_font", "menu_title_font", "menu_text_font", "icon_title_font", "clip_title_font", "large_display_font" }) |f|
            t.gpa.free(@field(t, f));
        t.* = undefined;
    }

    /// A window's title bar height for a title font of the given height
    /// (framewin.c).
    pub fn titleHeight(t: *const Theme, font_height: i32) i32 {
        var h = font_height + (t.window_title_clearance + titlebar_extend_space) * 2;
        if (h > t.window_title_max_height) h = t.window_title_max_height;
        if (h < t.window_title_min_height) h = t.window_title_min_height;
        return h;
    }

    /// The Dock, Clip and application icon background (scr->icon_tile):
    /// IconBack at the icon size, with the icon bevel unless the texture
    /// is a plain pixmap.
    pub fn renderIconTile(t: *const Theme) !*raster.Image {
        return t.renderIconTileAt(1);
    }

    /// The icon tile at the device pixels of an output at `scale`.
    pub fn renderIconTileAt(t: *const Theme, scale: f32) !*raster.Image {
        const relief: texture.Relief = if (t.icon_back_texture.kind == .pixmap) .flat else .icon;
        return t.icon_back_texture.renderAt(t.gpa, t.icon_size, t.icon_size, relief, scale);
    }
};

const no_images = texture.ImageLoader{ .load = struct {
    fn load(_: ?*anyopaque, _: Allocator, _: []const u8) ?*raster.Image {
        return null;
    }
}.load };

fn color(spec: []const u8) Color {
    const c = raster.parseColor16(spec).?;
    return .{ .red = c.red, .green = c.green, .blue = c.blue };
}

fn solid(spec: []const u8) Texture {
    return Texture.makeSolid(color(spec));
}

test "stock theme values" {
    var t = try Theme.initDefaults(std.testing.allocator);
    defer t.deinit();
    // Liberation Sans Bold 12 px is 14 px high: a 22 px title bar.
    try std.testing.expectEqual(@as(i32, 22), t.titleHeight(14));
    const f = t.title_textures[@backingInt(State.focused)];
    try std.testing.expectEqual(raster.Color.rgb(0, 0, 0), f.normal);
    try std.testing.expectEqual(raster.Color.rgb(0xb6, 0xb6, 0xb6), f.light);
    try std.testing.expectEqual(raster.Color.rgb(0x61, 0x61, 0x61), f.dim);
    const u = t.title_textures[@backingInt(State.unfocused)];
    try std.testing.expectEqual(raster.Color.rgb(0xff, 0xff, 0xff), u.light);
    try std.testing.expectEqual(raster.Color.rgb(0x55, 0x55, 0x55), u.dim);
    try std.testing.expectEqual(raster.Color.rgb((0xa6 + 0x51) >> 1, (0xa6 + 0x55) >> 1, (0xb6 + 0x61) >> 1), t.icon_back_texture.normal);
    try std.testing.expectEqual(raster.Color.rgb(0x66, 0x66, 0x66), t.title_textures[@backingInt(State.pfocused)].normal);
}

test "the look comes from the Settings domain" {
    const gpa = std.testing.allocator;
    const proplist = @import("../config/proplist.zig");
    var d = try defaults.Defaults.init(gpa, .{ .screen_width = 1024, .screen_height = 768 });
    defer d.deinit();
    const dict = try proplist.parse(gpa,
        \\{ FTitleBack = (hgradient, "rgb:20/40/a0", "rgb:a0/c0/ff"); UTitleColor = "rgb:20/20/40";
        \\  WindowTitleFont = "Serif:bold:pixelsize=14"; TitleJustify = right; FrameBorderWidth = 3;
        \\  FrameFocusedBorderColor = red; IconSize = 8; ResizebarBack = (tpixmap, missing.xpm, black); }
    , null);
    defer dict.release();
    try d.readStatic(dict);
    _ = try d.read(dict);
    var t = try Theme.fromDefaults(gpa, &d, no_images);
    defer t.deinit();

    const f = t.title_textures[@backingInt(State.focused)];
    try std.testing.expect(f.kind == .gradient);
    // The unfocused texture keeps its stock value; only its colour changed.
    try std.testing.expect(t.title_textures[@backingInt(State.unfocused)].isSolid());
    try std.testing.expectEqual(@as(u16, 0x2020), t.title_colors[@backingInt(State.unfocused)].red);
    try std.testing.expectEqual(@as(u16, 0xffff), t.frame_focused_border_color.red);
    try std.testing.expectEqual(@as(u16, 0), t.frame_border_color.red);
    try std.testing.expectEqualStrings("Serif:bold:pixelsize=14", t.window_title_font);
    try std.testing.expectEqualStrings("Sans:pixelsize=12", t.menu_text_font);
    try std.testing.expectEqual(Justify.right, t.justify);
    try std.testing.expectEqual(@as(u32, 3), t.frame_border_width);
    try std.testing.expectEqual(@as(u32, 16), t.icon_size);
    // A pixmap whose image does not load keeps the stock resizebar.
    try std.testing.expect(t.resizebar_texture.isSolid());
}
