//! The WINGs configuration: SystemFont, BoldSystemFont and
//! DefaultFontSize (configuration.c's defaults).

const std = @import("std");

const FontConfig = @This();

system_font: []const u8 = "sans serif",
bold_system_font: []const u8 = "sans serif:bold",
default_font_size: i32 = 12,

/// The size, in pixels, programs with fixed layouts are laid out for.
pub const design_size = 12;

/// How much a fixed layout drawn for `design_size` is enlarged to fit
/// this font: in quarter steps, never below 1, so lines stay sharp.
pub fn zoom(cfg: FontConfig) f32 {
    const z = @round(@as(f32, @floatFromInt(cfg.default_font_size)) / design_size * 4) / 4;
    return @max(1, z);
}

/// The fonts to lay out in before a zoom of `z`, such as `zoom()`, so
/// the text is the size asked for once the layout is enlarged.
pub fn atZoom(cfg: FontConfig, z: f32) FontConfig {
    var out = cfg;
    out.default_font_size = @intFromFloat(@max(1, @round(@as(f32, @floatFromInt(cfg.default_font_size)) / z)));
    return out;
}

test "a fixed layout is zoomed in quarter steps, the font making up the rest" {
    const t = std.testing;
    // 10 points (13 pixels) needs no zoom.
    const small: FontConfig = .{ .default_font_size = 13 };
    try t.expectEqual(@as(f32, 1), small.zoom());
    try t.expectEqual(@as(i32, 13), small.atZoom(small.zoom()).default_font_size);
    // 12 points (16 pixels): a layout 1.25 times as large, text 13 * 1.25.
    const mid: FontConfig = .{ .default_font_size = 16 };
    try t.expectEqual(@as(f32, 1.25), mid.zoom());
    try t.expectEqual(@as(i32, 13), mid.atZoom(mid.zoom()).default_font_size);
    // 14 points (19 pixels): 1.5 times, text 13 * 1.5.
    const big: FontConfig = .{ .default_font_size = 19 };
    try t.expectEqual(@as(f32, 1.5), big.zoom());
    try t.expectEqual(@as(i32, 13), big.atZoom(big.zoom()).default_font_size);
    // Smaller fonts are never shrunk into a smaller layout.
    const tiny: FontConfig = .{ .default_font_size = 9 };
    try t.expectEqual(@as(f32, 1), tiny.zoom());
    try t.expectEqual(@as(i32, 9), tiny.atZoom(tiny.zoom()).default_font_size);
    // A zoom held back to fit the screen leaves more to the font.
    try t.expectEqual(@as(i32, 15), big.atZoom(1.25).default_font_size);
}
