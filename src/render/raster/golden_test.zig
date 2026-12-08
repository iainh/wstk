const std = @import("std");
const raster = @import("../raster.zig");

test "smoke" {
    const gpa = std.testing.allocator;
    const img = try raster.renderGradient(gpa, 17, 9, raster.Color.rgb(0, 0, 0), raster.Color.rgb(255, 255, 255), .diagonal);
    defer img.release();
    raster.bevelImage(img, .raised2);
    const s = try raster.smoothScaleImage(img, 5, 5, .mitchell);
    defer s.release();
    try std.testing.expect(raster.parseColor("rgb:aa/aa/aa").?.red == 0xaa);
    const x = try raster.getImageFromXpmData(gpa, &.{ "2 1 2 1", "a c None", "b c red", "ab" });
    defer x.release();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 0, 0, 255 }, x.pixels());
}
