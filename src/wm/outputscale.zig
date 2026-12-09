//! The scale an output starts at: KWin's automatic choice from the
//! screen's physical size and mode (OutputConfigurationStore::chooseScale
//! in kwin's src/outputconfigurationstore.cpp), or the output's entry in
//! the OutputScales default.

const std = @import("std");
const PropList = @import("../config/proplist.zig").PropList;

/// The lowest and highest scale an OutputScales entry, the control socket
/// or output management may set.
pub const min_scale: f32 = 0.25;
pub const max_scale: f32 = 8;

/// Whether the EDID's physical size can be believed. KWin rejects a side
/// under 3 mm. WayStep also rejects an aspect ratio given as the size
/// (projectors and TVs report 16x9 or 160x90; mutter keeps the same list)
/// and a density over 600 dpi, which no desktop or laptop screen has and
/// a 1x1 cm projector EDID gives.
pub fn physicalSizeKnown(w_mm: i32, h_mm: i32, mode_w: i32, mode_h: i32) bool {
    if (w_mm < 3 or h_mm < 3) return false;
    const aspect_sizes = [_][2]i32{ .{ 16, 9 }, .{ 16, 10 }, .{ 160, 90 }, .{ 160, 100 }, .{ 1600, 900 }, .{ 1600, 1000 } };
    for (aspect_sizes) |a| if (w_mm == a[0] and h_mm == a[1]) return false;
    const dpi_x = @as(f64, @floatFromInt(mode_w)) * 25.4 / @as(f64, @floatFromInt(w_mm));
    const dpi_y = @as(f64, @floatFromInt(mode_h)) * 25.4 / @as(f64, @floatFromInt(h_mm));
    return dpi_x <= 600 and dpi_y <= 600;
}

/// KWin's chooseScale. `internal` is a built-in panel (eDP, LVDS, DSI),
/// which KWin treats as a laptop's when there is a lid switch and as a
/// tablet's or phone's otherwise; WayStep treats every one as a laptop's.
pub fn choose(w_mm: i32, h_mm: i32, mode_w: i32, mode_h: i32, internal: bool) f32 {
    if (mode_w <= 0 or mode_h <= 0 or !physicalSizeKnown(w_mm, h_mm, mode_w, mode_h)) return 1;
    // Laptops sit closer than monitors; a screen over 50 cm tall is a TV,
    // seen from further away.
    const target_dpi: f64 = if (internal) 125 else if (h_mm > 500) 30.5 else 96;
    // Each side keeps at least this many logical pixels.
    const min_size: f64 = 800;
    const sx = axisScale(mode_w, w_mm, target_dpi, min_size);
    const sy = axisScale(mode_h, h_mm, target_dpi, min_size);
    var scale = @round(100 * @min(sx, sy) / 5) * 5 / 100;
    // Slightly fractional scales look blurry: under 1.2 is 1, and within
    // 0.06 of a whole number is that number.
    if (scale < 1.2) {
        scale = 1;
    } else if (@abs(@round(scale) - scale) < 0.06) {
        scale = @round(scale);
    }
    return @floatCast(scale);
}

fn axisScale(pixels: i32, mm: i32, target_dpi: f64, min_size: f64) f64 {
    const px: f64 = @floatFromInt(pixels);
    const dpi = px / (@as(f64, @floatFromInt(mm)) / 25.4);
    const max = std.math.clamp(px / min_size, 1, 3);
    return std.math.clamp(dpi / target_dpi, 1, max);
}

/// A built-in panel, by the connector type wlroots names a DRM output
/// after.
pub fn isInternal(output_name: []const u8) bool {
    for ([_][]const u8{ "eDP-", "LVDS-", "DSI-", "DPI-" }) |p| {
        if (std.mem.startsWith(u8, output_name, p)) return true;
    }
    return false;
}

/// The output's entry in OutputScales, a dictionary from output name to
/// scale such as { "DP-1" = 1.5; "eDP-1" = 2; }: its scale, or null for no
/// entry, "Auto", or a value that is not a scale (reported to `warn`).
pub fn lookup(dict: ?*const PropList, output_name: []const u8, warn: *const fn ([]const u8) void) ?f32 {
    const d = dict orelse return null;
    if (!d.isDictionary()) return null;
    const v = d.getStr(output_name) orelse return null;
    const text = v.getString() orelse {
        warnBad(warn, output_name, "(not a string)");
        return null;
    };
    if (std.ascii.eqlIgnoreCase(text, "Auto")) return null;
    const scale = std.fmt.parseFloat(f32, text) catch {
        warnBad(warn, output_name, text);
        return null;
    };
    if (!(scale >= min_scale and scale <= max_scale)) {
        warnBad(warn, output_name, text);
        return null;
    }
    return scale;
}

fn warnBad(warn: *const fn ([]const u8) void, output_name: []const u8, text: []const u8) void {
    var buf: [256]u8 = undefined;
    warn(std.fmt.bufPrint(&buf, "OutputScales: \"{s}\" for {s} is not Auto or a scale from 0.25 to 8; using the automatic scale", .{ text, output_name }) catch "OutputScales: bad entry");
}

const testing = std.testing;

// Expected values worked out by hand from KWin's rule (see the comments),
// not from this code. Sizes are what the EDID's detailed timing gives.
test "KWin's automatic scale" {
    // 27" 4K monitor, 597x336 mm: 163.4 and 163.3 dpi over 96 is 1.701,
    // which rounds to 1.70, too far from 2 to snap.
    try testing.expectEqual(@as(f32, 1.7), choose(597, 336, 3840, 2160, false));
    // 14" 2880x1800 laptop panel, 302x189 mm: 242.2 and 241.9 dpi over 125
    // is 1.935 (under the caps of 3 and 1800/800 = 2.25), which rounds to
    // 1.95 and snaps to 2.
    try testing.expectEqual(@as(f32, 2), choose(302, 189, 2880, 1800, true));
    // The same panel as an external monitor: 241.9 / 96 = 2.52, capped
    // at 2.25.
    try testing.expectEqual(@as(f32, 2.25), choose(302, 189, 2880, 1800, false));
    // 24" 1080p monitor, 531x299 mm: 91.8 dpi, under 1.
    try testing.expectEqual(@as(f32, 1), choose(531, 299, 1920, 1080, false));
    // 27" 1440p monitor: 108.9 / 96 = 1.134 rounds to 1.15, under 1.2.
    try testing.expectEqual(@as(f32, 1), choose(597, 336, 2560, 1440, false));
    // 65" 4K TV, 1429x804 mm: over 500 mm tall, so 30.5 dpi: 68.2 / 30.5
    // = 2.237 rounds to 2.25.
    try testing.expectEqual(@as(f32, 2.25), choose(1429, 804, 3840, 2160, false));
}

test "a missing or bogus physical size gives 1" {
    // No size in the EDID.
    try testing.expectEqual(@as(f32, 1), choose(0, 0, 3840, 2160, false));
    try testing.expectEqual(@as(f32, 1), choose(0, 0, 2880, 1800, true));
    // A projector claiming 1x1 cm at 1080p: KWin would give
    // min(2.4, 1080/800 = 1.35) = 1.35; at 4877 dpi it is not believed.
    try testing.expectEqual(@as(f32, 1), choose(10, 10, 1920, 1080, false));
    // The aspect ratio as the size: KWin would give 1.35 again.
    try testing.expectEqual(@as(f32, 1), choose(160, 90, 1920, 1080, false));
    try testing.expectEqual(@as(f32, 1), choose(16, 10, 1920, 1200, false));
    // Under 3 mm on one side.
    try testing.expectEqual(@as(f32, 1), choose(600, 2, 3840, 2160, false));
}

test "internal panels" {
    try testing.expect(isInternal("eDP-1"));
    try testing.expect(isInternal("LVDS-1"));
    try testing.expect(isInternal("DSI-1"));
    try testing.expect(!isInternal("DP-1"));
    try testing.expect(!isInternal("HDMI-A-1"));
    try testing.expect(!isInternal("HEADLESS-1"));
}

var warned: usize = 0;
fn countWarning(_: []const u8) void {
    warned += 1;
}

test "OutputScales entries" {
    const proplist = @import("../config/proplist.zig");
    const d = try proplist.parse(testing.allocator, "{ \"DP-1\" = 1.5; \"eDP-1\" = 2; \"HDMI-A-1\" = auto; \"DP-2\" = big; \"DP-3\" = 0; \"DP-4\" = (1); }", null);
    defer d.release();
    warned = 0;
    try testing.expectEqual(@as(?f32, 1.5), lookup(d, "DP-1", countWarning));
    try testing.expectEqual(@as(?f32, 2), lookup(d, "eDP-1", countWarning));
    try testing.expectEqual(@as(?f32, null), lookup(d, "HDMI-A-1", countWarning));
    try testing.expectEqual(@as(?f32, null), lookup(d, "DP-9", countWarning));
    try testing.expectEqual(@as(usize, 0), warned);
    try testing.expectEqual(@as(?f32, null), lookup(d, "DP-2", countWarning));
    try testing.expectEqual(@as(?f32, null), lookup(d, "DP-3", countWarning));
    try testing.expectEqual(@as(?f32, null), lookup(d, "DP-4", countWarning));
    try testing.expectEqual(@as(usize, 3), warned);
    try testing.expectEqual(@as(?f32, null), lookup(null, "DP-1", countWarning));
}
