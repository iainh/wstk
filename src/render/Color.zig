//! An opaque colour, 8 bits a channel: what canvases and the toolkit's
//! widgets draw in.

const Color = @This();

r: u8,
g: u8,
b: u8,

/// The colour 0xRRGGBB.
pub fn hex(v: u24) Color {
    return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
}

/// A gray of `v` on every channel.
pub fn gray(v: u8) Color {
    return .{ .r = v, .g = v, .b = v };
}

/// `num`/`den` of the way from `a` to `b`, rounding each channel toward `a`.
pub fn mix(a: Color, b: Color, num: i32, den: i32) Color {
    const f = struct {
        fn ch(x: u8, y: u8, n: i32, d: i32) u8 {
            return @intCast(@as(i32, x) + @divTrunc((@as(i32, y) - @as(i32, x)) * n, d));
        }
    };
    return .{ .r = f.ch(a.r, b.r, num, den), .g = f.ch(a.g, b.g, num, den), .b = f.ch(a.b, b.b, num, den) };
}

test "hex reads red, green and blue from the high byte down" {
    try @import("std").testing.expectEqual(Color{ .r = 0x12, .g = 0x34, .b = 0x56 }, hex(0x123456));
}
