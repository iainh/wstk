//! convertFont from util/fontconv.c: turns an X logical font description
//! into a fontconfig name, as setstyle and getstyle do with the fonts of
//! a style. The tools never call setlocale, so MB_CUR_MAX is 1 and the
//! family comes from the description.

const std = @import("std");
const Allocator = std.mem.Allocator;

const default_font = "sans serif:pixelsize=12";

const family_name = 1;
const weight_name = 2;
const slant = 3;
const pixel_size = 6;
const point_size = 7;
const xlfd_tokens = 14;

/// getXLFDTokens: the 14 fields, or null unless `xlfd` starts with '-'
/// and has exactly 14 of them.
fn tokens(xlfd: []const u8) ?[xlfd_tokens][]const u8 {
    if (xlfd.len == 0 or xlfd[0] != '-' or std.mem.count(u8, xlfd, "-") != xlfd_tokens) return null;
    var out: [xlfd_tokens][]const u8 = @splat("");
    var p: usize = 0;
    var i: usize = 0;
    while (i < xlfd_tokens and p < xlfd.len) : (i += 1) {
        p += 1;
        if (p >= xlfd.len) break;
        const size = std.mem.indexOfAny(u8, xlfd[p..], "-,") orelse xlfd.len - p;
        out[i] = xlfd[p .. p + size];
        p += size;
    }
    return out;
}

/// strtol on the start of `s`, as an int.
fn strtol(s: []const u8) i32 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    var v: i64 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        v = std.math.mul(i64, v, 10) catch std.math.maxInt(i64);
        v = std.math.add(i64, v, s[i] - '0') catch std.math.maxInt(i64);
    }
    if (neg) v = if (v == std.math.maxInt(i64)) std.math.minInt(i64) else -v;
    return @truncate(v);
}

/// strToInt: -1 for an empty, `*` or overlong field.
fn toInt(token: []const u8) i32 {
    if (token.len == 0 or token[0] == '*' or token.len >= 32) return -1;
    return strtol(token);
}

/// mapWeightToName, including its inverted comparison: a weight as long
/// as "medium", "normal" or "regular" maps to nothing unless it equals
/// every one of that length it is compared with.
fn weightName(buf: *[32]u8, weight: []const u8) []const u8 {
    if (weight.len == 0) return "";
    for ([_][]const u8{ "medium", "normal", "regular" }) |n| {
        if (n.len == weight.len and !std.mem.eql(u8, n, weight)) return "";
    }
    // snprintf into 32 bytes.
    const full = std.fmt.bufPrint(buf, ":{s}", .{weight[0..@min(weight.len, 30)]}) catch unreachable;
    return full;
}

fn slantName(s: []const u8) []const u8 {
    if (s.len == 0) return "";
    return switch (s[0]) {
        'i' => ":italic",
        'o' => ":oblique",
        else => "",
    };
}

/// convertFont(font, False): the fontconfig name for an XLFD (one starting
/// with '-'), or null when `font` needs no conversion.
pub fn convert(gpa: Allocator, font: []const u8) !?[]u8 {
    if (font.len == 0 or font[0] != '-') return null;
    const t = tokens(font) orelse return try gpa.dupe(u8, default_font);
    const family = t[family_name];
    if (family.len == 0 or family[0] == '*') return try gpa.dupe(u8, default_font);
    const pixelsize = toInt(t[pixel_size]);
    const size = toInt(t[point_size]);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // snprintf into 64 bytes.
    try out.appendSlice(gpa, family[0..@min(family.len, 63)]);
    if (size > 0 and pixelsize <= 0) try out.print(gpa, "-{d}", .{@divTrunc(size, 10)});
    var wbuf: [32]u8 = undefined;
    try out.appendSlice(gpa, weightName(&wbuf, t[weight_name]));
    try out.appendSlice(gpa, slantName(t[slant]));
    if (size <= 0 and pixelsize <= 0) {
        try out.appendSlice(gpa, ":pixelsize=12");
    } else if (pixelsize > 0) {
        try out.print(gpa, ":pixelsize={d}", .{pixelsize});
    }
    return try out.toOwnedSlice(gpa);
}

test "XLFDs become fontconfig names as fontconv.c makes them" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "Sans:bold:pixelsize=12", null },
        .{ "-*-helvetica-bold-r-normal-*-12-*-*-*-*-*-*-*", "helvetica:bold:pixelsize=12" },
        .{ "-adobe-times-medium-i-normal--0-140-75-75-p-0-iso8859-1", "times-14:italic" },
        .{ "-misc-fixed-light-o-normal--*-*-*-*-c-*-iso8859-1", "fixed:light:oblique:pixelsize=12" },
        // Six letters but not "medium" or "normal": the weight is dropped.
        .{ "-b&h-lucida-heavy1-r-normal-*-10-*-*-*-*-*-*-*", "lucida:pixelsize=10" },
        .{ "-*-*-bold-r-normal-*-12-*-*-*-*-*-*-*", default_font },
        .{ "-too-few-fields", default_font },
        .{ "-x-fam-bold-r-normal-*-*-120-*-*-*-*-*-*", "fam-12:bold" },
    };
    for (cases) |c| {
        const got = try convert(gpa, c[0]);
        defer if (got) |g| gpa.free(g);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}
