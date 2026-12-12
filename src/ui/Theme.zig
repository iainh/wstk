//! What the widgets draw with: the fonts, the sizes worked out from
//! them once, and the colours.

const std = @import("std");
const font = @import("../render/font.zig");
const Fonts = @import("Fonts.zig");
const FontConfig = @import("FontConfig.zig");

const Theme = @This();

pub const Palette = @import("Palette.zig");

fonts: Fonts,
/// Bold, six pixels larger than the system font: page titles and
/// sidebars.
title: *font.WMFont,
/// Two pixels smaller than the system font: small print.
small: *font.WMFont,
metrics: Metrics,
palette: Palette = .default,

/// Sizes of controls, as GTK and Qt size widgets by their text: each is
/// the size the pages were laid out with for a 15-pixel font (10
/// points), and larger for a larger one.
pub const Metrics = struct {
    /// A line of text in the system font.
    line_height: i32,
    /// A line of small print.
    small_height: i32,
    /// A list row.
    row_height: i32,
    /// A text field or pop-up button.
    field_height: i32,
    /// A command button.
    button_height: i32,
    /// From a group frame's top to its contents, past its title.
    frame_top: i32,
    /// Between items in a layout; half of it between a label and its
    /// field.
    item_spacing: i32,
    /// Inside a group's frame, and between groups.
    group_inset: i32,

    pub fn of(fonts: *const Fonts, small: *font.WMFont) Metrics {
        const h = height(fonts.normal);
        return .{
            .line_height = @max(16, h + 1),
            .small_height = @max(14, height(small) + 1),
            .row_height = @max(20, h + 5),
            .field_height = @max(22, h + 7),
            .button_height = @max(24, h + 9),
            .frame_top = @max(22, height(fonts.bold) + 7),
            .item_spacing = @max(8, @divTrunc(h + 1, 2)),
            .group_inset = @max(12, @divTrunc(h * 4, 5)),
        };
    }

    fn height(f: *font.WMFont) i32 {
        return @intCast(f.height);
    }
};

/// The fonts of `config` (the title and small print follow the system
/// font's size: 18 and 10 at WINGs' default 12), in the default palette.
pub fn init(lib: *font.Library, config: FontConfig) !Theme {
    var fonts = try Fonts.init(lib, config);
    errdefer fonts.deinit();
    const size = config.default_font_size;
    const title = try fonts.boldOfSize(size + 6);
    errdefer title.release();
    const small = try fonts.ofSize(@max(9, size - 2));
    return .{ .fonts = fonts, .title = title, .small = small, .metrics = .of(&fonts, small) };
}

pub fn deinit(t: *Theme) void {
    t.fonts.deinit();
    t.title.release();
    t.small.release();
    t.* = undefined;
}

/// Changes the fonts to `config`'s and works out the sizes again,
/// keeping the palette. The old fonts are released.
pub fn setFonts(t: *Theme, lib: *font.Library, config: FontConfig) !void {
    var new = try init(lib, config);
    new.palette = t.palette;
    t.deinit();
    t.* = new;
}
