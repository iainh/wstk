//! The system font and its bold form at the configured size, other sizes
//! of them, and the scale base that fixed layouts are sized from.
//! Ported from WINGs' WMScreen fonts (wfont.c, wmisc.c).

const std = @import("std");
const c = @import("c");
const font = @import("../render/font.zig");
const FontConfig = @import("FontConfig.zig");

const Fonts = @This();

lib: *font.Library,
config: FontConfig,
/// The system font and the bold system font at the default size.
normal: *font.WMFont,
bold: *font.WMFont,
/// The width of the alphabet and the height of a line in `normal`:
/// what `scaleX` and `scaleY` measure by.
scale_width: i32,
scale_height: i32,

pub fn init(lib: *font.Library, config: FontConfig) !Fonts {
    var s: Fonts = undefined;
    s.lib = lib;
    s.config = config;
    s.normal = try s.ofSize(0);
    s.bold = s.boldOfSize(0) catch s.normal.retain();
    s.scale_width = try s.normal.widthOfString("abcdefghijklmnopqrstuvwxyz");
    s.scale_height = @intCast(s.normal.height);
    return s;
}

pub fn deinit(s: *Fonts) void {
    s.normal.release();
    s.bold.release();
}

/// `v` pixels of a layout drawn for WINGs' 177-pixel alphabet, in this
/// font's.
pub fn scaleX(s: *const Fonts, v: i32) i32 {
    return @intFromFloat(@as(f64, @floatFromInt(v)) / 177.0 * @as(f64, @floatFromInt(s.scale_width)) + 0.5);
}

/// `v` pixels of a layout drawn for WINGs' 15-pixel line, in this font's.
pub fn scaleY(s: *const Fonts, v: i32) i32 {
    return @intFromFloat(@as(f64, @floatFromInt(v)) / 15.0 * @as(f64, @floatFromInt(s.scale_height)) + 0.5);
}

/// The system font at `size` pixels, or at the default size for 0.
pub fn ofSize(s: *Fonts, size: i32) !*font.WMFont {
    return s.fontOfSize(s.config.system_font, size);
}

/// The bold system font at `size` pixels, or at the default size for 0.
pub fn boldOfSize(s: *Fonts, size: i32) !*font.WMFont {
    return s.fontOfSize(s.config.bold_system_font, size);
}

/// The font `name` at `size` pixels, or at the default size for 0.
fn fontOfSize(s: *Fonts, name: []const u8, size: i32) !*font.WMFont {
    const spec = try makeFontOfSize(s.lib.gpa, name, size, s.config.default_font_size);
    defer c.FcStrFree(spec);
    return (try s.lib.createFont(std.mem.span(spec))) orelse error.NoFont;
}

pub fn createFont(s: *Fonts, name: []const u8) !*font.WMFont {
    return (try s.lib.createFont(name)) orelse error.NoFont;
}

/// makeFontOfSize (wfont.c): the font name with its pixel size replaced
/// (size > 0) or defaulted (size 0), unparsed by fontconfig, which the
/// caller frees with FcStrFree.
fn makeFontOfSize(gpa: std.mem.Allocator, name: []const u8, size: i32, default_size: i32) ![*:0]u8 {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    const pattern = c.FcNameParse(z.ptr) orelse return error.BadFontName;
    defer c.FcPatternDestroy(pattern);
    var v: c.FcValue = undefined;
    if (size > 0) {
        _ = c.FcPatternDel(pattern, c.FC_PIXEL_SIZE);
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(size));
    } else if (size == 0 and c.FcPatternGet(pattern, "size", 0, &v) != c.FcResultMatch and
        c.FcPatternGet(pattern, c.FC_PIXEL_SIZE, 0, &v) != c.FcResultMatch)
    {
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(default_size));
    }
    const out = c.FcNameUnparse(pattern) orelse return error.OutOfMemory;
    return @ptrCast(out);
}
