//! Colour helpers: wrlib's color.c (RGB <-> HSV) and an XParseColor
//! equivalent for the colour specifications Window Maker accepts.
//!
//! parseColor16 returns what XParseColor returns on Xwayland 24.1 with
//! libX11 1.8: "#rgb" style hex (shifted, not scaled), "rgb:r/g/b" with
//! 1 to 4 hex digits per channel (scaled to 16 bits), and rgb.txt names
//! (case-insensitive, spaces significant). Xcms colour spaces such as
//! "rgbi:" and "CIEXYZ:" and the Xcms.txt names depend on the screen's
//! colour characterisation and return null here.

const std = @import("std");
const names = @import("color_names.zig");
const Color = @import("image.zig").Color;

pub const Rgb16 = struct { red: u16, green: u16, blue: u16 };

pub const HsvColor = extern struct {
    hue: u16 = 0, // 0-359
    saturation: u8 = 0,
    value: u8 = 0,
};

/// RHSVtoRGB. Alpha is left as it was.
pub fn hsvToRgb(hsv: HsvColor, alpha: u8) Color {
    const h: i32 = hsv.hue % 360;
    const s: i32 = hsv.saturation;
    const v: i32 = hsv.value;
    if (s == 0) {
        const b: u8 = @intCast(v);
        return .{ .red = b, .green = b, .blue = b, .alpha = alpha };
    }
    const i = @divTrunc(h, 60);
    const f = @rem(h, 60);
    const p: u8 = @intCast(@divTrunc(v * (255 - s), 255));
    const q: u8 = @intCast(@divTrunc(v * (255 - @divTrunc(s * f, 60)), 255));
    const t: u8 = @intCast(@divTrunc(v * (255 - @divTrunc(s * (60 - f), 60)), 255));
    const vv: u8 = @intCast(v);
    return switch (i) {
        0 => .{ .red = vv, .green = t, .blue = p, .alpha = alpha },
        1 => .{ .red = q, .green = vv, .blue = p, .alpha = alpha },
        2 => .{ .red = p, .green = vv, .blue = t, .alpha = alpha },
        3 => .{ .red = p, .green = q, .blue = vv, .alpha = alpha },
        4 => .{ .red = t, .green = p, .blue = vv, .alpha = alpha },
        else => .{ .red = vv, .green = p, .blue = q, .alpha = alpha },
    };
}

/// RRGBtoHSV.
pub fn rgbToHsv(rgb: Color) HsvColor {
    const r: i32 = rgb.red;
    const g: i32 = rgb.green;
    const b: i32 = rgb.blue;
    const max = @max(@max(r, g), b);
    const min = @min(@min(r, g), b);
    const s: i32 = if (max == 0) 0 else @divTrunc((max - min) * 255, max);
    var h: i32 = 0;
    if (s != 0) {
        const rc = @divTrunc((max - r) * 255, max - min);
        const gc = @divTrunc((max - g) * 255, max - min);
        const bc = @divTrunc((max - b) * 255, max - min);
        if (r == max) {
            h = @divTrunc((bc - gc) * 60, 255);
        } else if (g == max) {
            h = 2 * 60 + @divTrunc((rc - bc) * 60, 255);
        } else {
            h = 4 * 60 + @divTrunc((gc - rc) * 60, 255);
        }
        if (h < 0) h += 360;
    }
    return .{ .hue = @intCast(h), .saturation = @intCast(s), .value = @intCast(max) };
}

fn hexDigit(c: u8) ?u16 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// XParseColor's "#" syntax: 3, 6, 9 or 12 hex digits, shifted left to 16
/// bits ("#abc" is a000/b000/c000).
fn parseHash(spec: []const u8) ?Rgb16 {
    const n = spec.len;
    if (n != 3 and n != 6 and n != 9 and n != 12) return null;
    const per = n / 3;
    var v: [3]u16 = undefined;
    for (0..3) |c| {
        var x: u16 = 0;
        for (spec[c * per ..][0..per]) |ch| x = (x << 4) | (hexDigit(ch) orelse return null);
        v[c] = x << @intCast(16 - per * 4);
    }
    return .{ .red = v[0], .green = v[1], .blue = v[2] };
}

/// Xcms "rgb:" syntax: 1 to 4 hex digits per channel, scaled to 16 bits.
/// Anything after the third channel's '/' is ignored, as in libX11.
fn parseRgbPrefix(spec: []const u8) ?Rgb16 {
    var v: [3]u16 = undefined;
    var i: usize = 0;
    for (0..3) |c| {
        var n: u5 = 0;
        var x: u32 = 0;
        while (i < spec.len and spec[i] != '/') : (i += 1) {
            n += 1;
            if (n > 4) return null;
            x = (x << 4) | (hexDigit(spec[i]) orelse return null);
        }
        if (n == 0) return null;
        if (n < 4) x = x * 0xffff / ((@as(u32, 1) << (@as(u5, n) * 4)) - 1);
        v[c] = @intCast(x);
        // libX11 reads past the end when a channel is missing; treat that
        // as a failure.
        if (c < 2 and i >= spec.len) return null;
        i += 1;
    }
    return .{ .red = v[0], .green = v[1], .blue = v[2] };
}

fn lookupName(spec: []const u8) ?Rgb16 {
    var buf: [64]u8 = undefined;
    if (spec.len > buf.len) return null;
    const key = std.ascii.lowerString(&buf, spec);
    const i = std.sort.binarySearch(names.Entry, &names.entries, key, struct {
        fn cmp(k: []const u8, e: names.Entry) std.math.Order {
            return std.mem.order(u8, k, e.name);
        }
    }.cmp) orelse return null;
    const e = names.entries[i];
    return .{ .red = @as(u16, e.r) * 0x101, .green = @as(u16, e.g) * 0x101, .blue = @as(u16, e.b) * 0x101 };
}

/// XParseColor: the 16-bit channels, or null when X would fail.
pub fn parseColor16(spec: []const u8) ?Rgb16 {
    if (spec.len == 0) return null;
    if (spec[0] == '#') return parseHash(spec[1..]);
    if (std.mem.indexOfScalar(u8, spec, ':')) |colon| {
        if (std.ascii.eqlIgnoreCase(spec[0..colon], "rgb")) return parseRgbPrefix(spec[colon + 1 ..]);
        return null;
    }
    return lookupName(spec);
}

/// XParseColor reduced to 8 bits as Window Maker does (channel >> 8), with
/// alpha 255.
pub fn parseColor(spec: []const u8) ?Color {
    const c = parseColor16(spec) orelse return null;
    return .{
        .red = @intCast(c.red >> 8),
        .green = @intCast(c.green >> 8),
        .blue = @intCast(c.blue >> 8),
        .alpha = 255,
    };
}
