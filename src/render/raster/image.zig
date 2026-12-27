//! RImage and the whole-image operations of wrlib's raster.c,
//! alpha_combine.c and misc.c (Window Maker 0.96.0).
//!
//! The arithmetic, including wrlib's bugs, is kept exactly so that output
//! matches libwraster byte for byte.

const std = @import("std");
const builtin = @import("builtin");
const draw = @import("draw.zig");

pub const Format = enum(u8) { rgb, rgba };

/// RColor. Byte layout matches the C struct.
pub const Color = extern struct {
    red: u8 = 0,
    green: u8 = 0,
    blue: u8 = 0,
    alpha: u8 = 0,

    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .red = r, .green = g, .blue = b, .alpha = 255 };
    }
};

pub const Error = error{ OutOfMemory, InvalidSize };

/// RCreateImage refuses larger images (20000² × 4 stays under 2 GiB).
const max_size = 20000;

/// gcc fuses a*b+c into one multiply-add on aarch64 (-ffp-contract=fast is
/// its default for GNU C), so libwraster's float results there differ from
/// x86-64 builds. Follow the build the reference runs.
pub const fp_contract = builtin.cpu.arch.isAARCH64();

pub inline fn madd(comptime T: type, a: T, b: T, c: T) T {
    return if (fp_contract) @mulAdd(T, a, b, c) else a * b + c;
}

pub const Image = struct {
    allocator: std.mem.Allocator,
    /// RGB or RGBA rows, then 4 slack bytes like RCreateImage (some wrlib
    /// operations write one byte past the last pixel).
    data: []u8,
    width: u32,
    height: u32,
    format: Format,
    background: Color = .{},
    ref_count: u32 = 1,
    /// The file the image was loaded from, when it is an icon file
    /// (owned), and its copy at `device_scale` for HiDPI outputs (owned
    /// reference). waystep's own: wrlib has neither.
    source: ?[:0]u8 = null,
    device: ?*Image = null,
    device_scale: f32 = 0,

    /// RCreateImage. The pixels start zeroed (C leaves them undefined).
    pub fn create(gpa: std.mem.Allocator, width: u32, height: u32, alpha: bool) Error!*Image {
        if (width == 0 or height == 0) return error.InvalidSize;
        if (width > max_size or height > max_size) return error.OutOfMemory;
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        const ch: usize = if (alpha) 4 else 3;
        const data = try gpa.alloc(u8, @as(usize, width) * height * ch + 4);
        @memset(data, 0);
        img.* = .{
            .allocator = gpa,
            .data = data,
            .width = width,
            .height = height,
            .format = if (alpha) .rgba else .rgb,
        };
        return img;
    }

    pub fn retain(self: *Image) *Image {
        self.ref_count += 1;
        return self;
    }

    pub fn release(self: *Image) void {
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            const gpa = self.allocator;
            if (self.source) |src| gpa.free(src);
            if (self.device) |d| d.release();
            gpa.free(self.data);
            gpa.destroy(self);
        }
    }

    pub fn hasAlpha(self: *const Image) bool {
        return self.format == .rgba;
    }

    pub fn channels(self: *const Image) u32 {
        return if (self.format == .rgba) 4 else 3;
    }

    /// The pixel bytes without the slack.
    pub fn pixels(self: *const Image) []u8 {
        return self.data[0 .. @as(usize, self.width) * self.height * self.channels()];
    }

    pub fn getPixel(self: *const Image, x: i32, y: i32) ?Color {
        return draw.getPixel(self, x, y);
    }
};

/// RCloneImage.
pub fn cloneImage(image: *const Image) Error!*Image {
    const n = try Image.create(image.allocator, image.width, image.height, image.hasAlpha());
    n.background = image.background;
    @memcpy(n.pixels(), image.pixels());
    return n;
}

/// RGetSubImage.
pub fn getSubImage(image: *const Image, x: u32, y: u32, width_in: u32, height_in: u32) Error!*Image {
    std.debug.assert(x < image.width and y < image.height);
    var width = width_in;
    var height = height_in;
    if (x + width > image.width) width = image.width - x;
    if (y + height > image.height) height = image.height - y;
    const n = try Image.create(image.allocator, width, height, image.hasAlpha());
    n.background = image.background;
    const ch: usize = image.channels();
    const total_line: usize = image.width * ch;
    const line: usize = width * ch;
    const ofs: usize = x * ch + y * total_line;
    for (0..height) |i| {
        @memcpy(n.data[i * line ..][0..line], image.data[i * total_line + ofs ..][0..line]);
    }
    return n;
}

/// RCombineAlpha: blends src over d, with s_has_alpha choosing whether s
/// carries an alpha byte. dwi and swi are the bytes to skip after each row.
pub fn combineAlpha(d: []u8, d_start: usize, s: []const u8, s_start: usize, s_has_alpha: bool, width: u32, height: u32, dwi: usize, swi: usize, opacity: i32) void {
    var di = d_start;
    var si = s_start;
    for (0..height) |_| {
        for (0..width) |_| {
            var sa: i32 = if (s_has_alpha) s[si + 3] else 255;
            if (opacity != 255) {
                const t = sa * opacity + 0x80;
                sa = ((t >> 8) + t) >> 8;
            }
            const t = @as(i32, d[di + 3]) * (255 - sa) + 0x80;
            const alpha = sa + (((t >> 8) + t) >> 8);

            var ratio: f32 = undefined;
            var cratio: f32 = undefined;
            if (sa == 0 or alpha == 0) {
                ratio = 0;
                cratio = 1.0;
            } else if (sa == alpha) {
                ratio = 1.0;
                cratio = 0;
            } else {
                ratio = @as(f32, @floatFromInt(sa)) / @as(f32, @floatFromInt(alpha));
                cratio = 1.0 - ratio;
            }
            inline for (0..3) |c| {
                const dv: f32 = @floatFromInt(d[di + c]);
                const sv: f32 = @floatFromInt(s[si + c]);
                d[di + c] = toByte(madd(f32, dv, cratio, sv * ratio));
            }
            d[di + 3] = @truncate(@as(u32, @bitCast(alpha)));
            di += 4;
            si += if (s_has_alpha) 4 else 3;
        }
        di += dwi;
        si += swi;
    }
}

/// C's float to unsigned char conversion for values in [0, 256).
inline fn toByte(v: f32) u8 {
    return @truncate(@as(u32, @intFromFloat(v)));
}

inline fn blend(dv: u8, cop: i32, sv: u8, op: i32) u8 {
    return @intCast(@divTrunc(@as(i32, dv) * cop + @as(i32, sv) * op, 256));
}

/// RCombineImages: places src on top of the equal-sized image.
pub fn combineImages(image: *Image, src: *const Image) void {
    std.debug.assert(image.width == src.width and image.height == src.height);
    const n: usize = @as(usize, image.width) * image.height;
    const d = image.data;
    const s = src.data;
    if (!src.hasAlpha()) {
        if (!image.hasAlpha()) {
            @memcpy(d[0 .. n * 3], s[0 .. n * 3]);
        } else {
            for (0..n) |i| {
                d[i * 4 ..][0..3].* = s[i * 3 ..][0..3].*;
                d[i * 4 + 3] = 255;
            }
        }
    } else if (!image.hasAlpha()) {
        for (0..n) |i| {
            const alpha: i32 = s[i * 4 + 3];
            for (0..3) |c| d[i * 3 + c] = blend(d[i * 3 + c], 255 - alpha, s[i * 4 + c], alpha);
        }
    } else {
        combineAlpha(d, 0, s, 0, true, image.width, image.height, 0, 0, 255);
    }
}

/// RCombineImagesWithOpaqueness.
pub fn combineImagesWithOpaqueness(image: *Image, src: *const Image, opaqueness: i32) void {
    std.debug.assert(image.width == src.width and image.height == src.height);
    const n: usize = @as(usize, image.width) * image.height;
    const d = image.data;
    const s = src.data;
    const cop = 255 - opaqueness;
    if (!src.hasAlpha()) {
        if (!image.hasAlpha()) {
            for (0..n * 3) |i| d[i] = blend(d[i], cop, s[i], opaqueness);
        } else {
            combineAlpha(d, 0, s, 0, false, image.width, image.height, 0, 0, opaqueness);
        }
    } else if (!image.hasAlpha()) {
        for (0..n) |i| {
            const tmp = @divTrunc(@as(i32, s[i * 4 + 3]) * opaqueness, 256);
            for (0..3) |c| d[i * 3 + c] = blend(d[i * 3 + c], 255 - tmp, s[i * 4 + c], tmp);
        }
    } else {
        combineAlpha(d, 0, s, 0, true, image.width, image.height, 0, 0, opaqueness);
    }
}

const Area = struct { sx: i32, sy: i32, width: u32, height: u32, dx: i32, dy: i32 };

/// calculateCombineArea. A negative destination origin replaces sx/sy
/// instead of adding to them, as in C.
fn combineArea_(des: *const Image, a: *Area) bool {
    var width: i32 = @bitCast(a.width);
    var height: i32 = @bitCast(a.height);
    const dw: i32 = @intCast(des.width);
    const dh: i32 = @intCast(des.height);
    if (a.dx < 0) {
        a.sx = -a.dx;
        width = width + a.dx;
        a.dx = 0;
    }
    if (a.dx + width > dw) width = dw - a.dx;
    if (a.dy < 0) {
        a.sy = -a.dy;
        height = height + a.dy;
        a.dy = 0;
    }
    if (a.dy + height > dh) height = dh - a.dy;
    if (height > 0 and width > 0) {
        a.width = @intCast(width);
        a.height = @intCast(height);
        return true;
    }
    return false;
}

fn offset(img: *const Image, x: i32, y: i32, ch: usize) usize {
    return @as(usize, @intCast(y * @as(i32, @intCast(img.width)) + x)) * ch;
}

/// RCombineArea.
pub fn combineArea(image: *Image, src: *const Image, sx: i32, sy: i32, width: u32, height: u32, dx: i32, dy: i32) void {
    var a = Area{ .sx = sx, .sy = sy, .width = width, .height = height, .dx = dx, .dy = dy };
    if (!combineArea_(image, &a)) return;
    const d = image.data;
    const s = src.data;
    if (!src.hasAlpha()) {
        var si = offset(src, a.sx, a.sy, 3);
        if (!image.hasAlpha()) {
            var di = offset(image, a.dx, a.dy, 3);
            for (0..a.height) |_| {
                @memcpy(d[di..][0 .. a.width * 3], s[si..][0 .. a.width * 3]);
                di += image.width * 3;
                si += src.width * 3;
            }
        } else {
            var di = offset(image, a.dx, a.dy, 4);
            for (0..a.height) |_| {
                for (0..a.width) |_| {
                    d[di..][0..3].* = s[si..][0..3].*;
                    d[di + 3] = 255;
                    di += 4;
                    si += 3;
                }
                di += (image.width - a.width) * 4;
                si += (src.width - a.width) * 3;
            }
        }
    } else {
        const swi: usize = (src.width - a.width) * 4;
        var si = offset(src, a.sx, a.sy, 4);
        if (!image.hasAlpha()) {
            var di = offset(image, a.dx, a.dy, 3);
            for (0..a.height) |_| {
                for (0..a.width) |_| {
                    const alpha: i32 = s[si + 3];
                    for (0..3) |c| d[di + c] = blend(d[di + c], 255 - alpha, s[si + c], alpha);
                    di += 3;
                    si += 4;
                }
                di += (image.width - a.width) * 3;
                si += swi;
            }
        } else {
            const di = offset(image, a.dx, a.dy, 4);
            combineAlpha(d, di, s, si, true, a.width, a.height, (image.width - a.width) * 4, swi, 255);
        }
    }
}

/// RCopyArea. Copying RGBA onto RGB advances both images by an extra row
/// per row in C, so it runs past them; this port stops at the end of
/// either image instead.
pub fn copyArea(image: *Image, src: *const Image, sx: i32, sy: i32, width: u32, height: u32, dx: i32, dy: i32) void {
    var a = Area{ .sx = sx, .sy = sy, .width = width, .height = height, .dx = dx, .dy = dy };
    if (!combineArea_(image, &a)) return;
    const d = image.data;
    const s = src.data;
    if (!src.hasAlpha()) {
        var si = offset(src, a.sx, a.sy, 3);
        if (!image.hasAlpha()) {
            var di = offset(image, a.dx, a.dy, 3);
            for (0..a.height) |_| {
                @memcpy(d[di..][0 .. a.width * 3], s[si..][0 .. a.width * 3]);
                di += image.width * 3;
                si += src.width * 3;
            }
        } else {
            var di = offset(image, a.dx, a.dy, 4);
            for (0..a.height) |_| {
                for (0..a.width) |_| {
                    d[di..][0..3].* = s[si..][0..3].*;
                    di += 4;
                    si += 3;
                }
                di += (image.width - a.width) * 4;
                si += (src.width - a.width) * 3;
            }
        }
    } else {
        var si = offset(src, a.sx, a.sy, 4);
        if (image.hasAlpha()) {
            var di = offset(image, a.dx, a.dy, 4);
            for (0..a.height) |_| {
                @memcpy(d[di..][0 .. a.width * 4], s[si..][0 .. a.width * 4]);
                di += image.width * 4;
                si += src.width * 4;
            }
        } else {
            var di = offset(image, a.dx, a.dy, 3);
            const src_end = src.pixels().len;
            for (0..a.height) |_| {
                if (si + a.width * 4 > src_end or di + a.width * 3 > image.pixels().len) return;
                for (0..a.width) |_| {
                    d[di..][0..3].* = s[si..][0..3].*;
                    di += 3;
                    si += 4;
                }
                di += image.width * 3;
                si += src.width * 4;
            }
        }
    }
}

/// RCombineAreaWithOpaqueness.
pub fn combineAreaWithOpaqueness(image: *Image, src: *const Image, sx: i32, sy: i32, width: u32, height: u32, dx: i32, dy: i32, opaqueness: i32) void {
    var a = Area{ .sx = sx, .sy = sy, .width = width, .height = height, .dx = dx, .dy = dy };
    if (!combineArea_(image, &a)) return;
    const dch: usize = image.channels();
    const d = image.data;
    const s = src.data;
    var di = offset(image, a.dx, a.dy, dch);
    const dwi: usize = (image.width - a.width) * dch;
    const cop = 255 - opaqueness;
    if (!src.hasAlpha()) {
        var si = offset(src, a.sx, a.sy, 3);
        const swi: usize = (src.width - a.width) * 3;
        if (!image.hasAlpha()) {
            for (0..a.height) |_| {
                for (0..a.width * 3) |_| {
                    d[di] = blend(d[di], cop, s[si], opaqueness);
                    di += 1;
                    si += 1;
                }
                di += dwi;
                si += swi;
            }
        } else {
            combineAlpha(d, di, s, si, false, a.width, a.height, dwi, swi, opaqueness);
        }
    } else {
        var si = offset(src, a.sx, a.sy, 4);
        const swi: usize = (src.width - a.width) * 4;
        if (!image.hasAlpha()) {
            for (0..a.height) |_| {
                for (0..a.width) |_| {
                    const tmp = @divTrunc(@as(i32, s[si + 3]) * opaqueness, 256);
                    for (0..3) |c| d[di + c] = blend(d[di + c], 255 - tmp, s[si + c], tmp);
                    di += 3;
                    si += 4;
                }
                di += dwi;
                si += swi;
            }
        } else {
            combineAlpha(d, di, s, si, true, a.width, a.height, dwi, swi, opaqueness);
        }
    }
}

/// RCombineImageWithColor: fills the transparent parts of an RGBA image.
pub fn combineImageWithColor(image: *Image, color: Color) void {
    if (!image.hasAlpha()) return;
    const d = image.data;
    const n: usize = @as(usize, image.width) * image.height;
    const cv = [3]u8{ color.red, color.green, color.blue };
    for (0..n) |i| {
        const alpha: i32 = d[i * 4 + 3];
        for (0..3) |c| d[i * 4 + c] = blend(d[i * 4 + c], alpha, cv[c], 255 - alpha);
    }
}

/// RMakeTiledImage.
pub fn makeTiledImage(tile: *const Image, width: u32, height: u32) Error!*Image {
    if (width == tile.width and height == tile.height) return cloneImage(tile);
    if (width <= tile.width and height <= tile.height) return getSubImage(tile, 0, 0, width, height);
    const ch: usize = tile.channels();
    const image = try Image.create(tile.allocator, width, height, tile.hasAlpha());
    const tile_size: usize = @as(usize, tile.width) * tile.height;
    var tx: usize = 0;
    var di: usize = 0;
    for (0..height) |_| {
        var x: u32 = 0;
        while (x < width) : (x += tile.width) {
            const w: usize = @min(width - x, tile.width) * ch;
            @memcpy(image.data[di..][0..w], tile.data[tx * ch ..][0..w]);
            di += w;
        }
        tx = (tx + tile.width) % tile_size;
    }
    return image;
}

/// RMakeCenteredImage.
pub fn makeCenteredImage(image: *const Image, width: u32, height: u32, color: Color) Error!*Image {
    const tmp = try Image.create(image.allocator, width, height, image.hasAlpha());
    fillImage(tmp, color);
    var x: u32 = 0;
    var y: u32 = 0;
    var w: u32 = width;
    var h: u32 = height;
    var sx: u32 = 0;
    var sy: u32 = 0;
    if (image.height < height) {
        h = image.height;
        y = (height - h) / 2;
    } else {
        sy = (image.height - height) / 2;
    }
    if (image.width < width) {
        w = image.width;
        x = (width - w) / 2;
    } else {
        sx = (image.width - width) / 2;
    }
    combineArea(tmp, image, @intCast(sx), @intCast(sy), w, h, @intCast(x), @intCast(y));
    return tmp;
}

/// RFillImage.
pub fn fillImage(image: *Image, color: Color) void {
    fillPixels(image.pixels(), image.format, color);
}

pub fn fillPixels(bytes: []u8, format: Format, color: Color) void {
    switch (format) {
        .rgba => @memset(std.mem.bytesAsSlice(u32, bytes), @bitCast([4]u8{ color.red, color.green, color.blue, color.alpha })),
        .rgb => @memset(std.mem.bytesAsSlice([3]u8, bytes), .{ color.red, color.green, color.blue }),
    }
}

/// RClearImage: an opaque colour replaces the image; otherwise it is
/// blended into the colour channels and alpha is left alone.
pub fn clearImage(image: *Image, color: Color) void {
    if (color.alpha == 255) {
        fillImage(image, color);
        return;
    }
    const alpha: i32 = color.alpha;
    const cv = [3]i32{ @as(i32, color.red) * alpha, @as(i32, color.green) * alpha, @as(i32, color.blue) * alpha };
    const nalpha = 255 - alpha;
    const s: usize = image.channels();
    const n: usize = @as(usize, image.width) * image.height;
    for (0..n) |i| {
        for (0..3) |c| {
            const p = &image.data[i * s + c];
            p.* = @intCast(@divTrunc(@as(i32, p.*) * nalpha + cv[c], 256));
        }
    }
}

/// RLightImage.
pub fn lightImage(image: *Image, color: Color) void {
    const s: usize = image.channels();
    const n: usize = @as(usize, image.width) * image.height;
    const alpha: i32 = color.alpha;
    const black = color.red == 0 and color.green == 0 and color.blue == 0;
    const cv = [3]i32{ color.red, color.green, color.blue };
    for (0..n) |i| {
        for (0..3) |c| {
            const p = &image.data[i * s + c];
            const v = if (black) @divTrunc(@as(i32, p.*) * alpha, 128) else @divTrunc(@as(i32, p.*) * alpha + cv[c], 128);
            p.* = @intCast(@min(v, 255));
        }
    }
}

/// RConvertImage on a 24-bit TrueColor screen followed by XCopyArea:
/// writes the image at (x, y) onto RGBA pixels with packed rows (the
/// layout of font.Canvas), clipped to them. As on the X server, the image's
/// alpha channel is ignored and the result is opaque.
pub fn toCanvas(image: *const Image, pixels: []u8, canvas_width: u32, canvas_height: u32, x: i32, y: i32) void {
    const ch: usize = image.channels();
    const cw: i32 = @intCast(canvas_width);
    const chh: i32 = @intCast(canvas_height);
    const x0 = @max(x, 0);
    const x1 = @min(x + @as(i32, @intCast(image.width)), cw);
    const y0 = @max(y, 0);
    const y1 = @min(y + @as(i32, @intCast(image.height)), chh);
    if (x0 >= x1 or y0 >= y1) return;
    const n: usize = @intCast(x1 - x0);
    var cy = y0;
    while (cy < y1) : (cy += 1) {
        const s = (@as(usize, @intCast(cy - y)) * image.width + @as(usize, @intCast(x0 - x))) * ch;
        const d = (@as(usize, @intCast(cy)) * canvas_width + @as(usize, @intCast(x0))) * 4;
        opaqueRow(pixels[d..][0 .. n * 4], image.data[s..][0 .. n * ch], ch);
    }
}

/// Expand packed RGB or replace RGBA's alpha, 16 pixels at a time.
pub fn opaqueRow(dst: []u8, src: []const u8, ch: usize) void {
    const V = @Vector(64, u8);
    const from_rgb, const alpha: V = comptime blk: {
        var m: [64]i32 = undefined;
        var a: [64]u8 = @splat(0);
        for (0..16) |k| {
            m[k * 4 ..][0..4].* = .{ k * 3, k * 3 + 1, k * 3 + 2, 0 };
            a[k * 4 + 3] = 0xff;
        }
        break :blk .{ m, a };
    };
    const n = dst.len / 4;
    var i: usize = 0;
    while (i + 16 <= n) : (i += 16) {
        const v: V = if (ch == 4) src[i * 4 ..][0..64].* else @shuffle(u8, @as(@Vector(48, u8), src[i * 3 ..][0..48].*), undefined, from_rgb);
        dst[i * 4 ..][0..64].* = v | alpha;
    }
    while (i < n) : (i += 1) {
        const s = src[i * ch ..];
        dst[i * 4 ..][0..4].* = .{ s[0], s[1], s[2], 255 };
    }
}

pub const Bevel = enum(i32) { sunken = -1, none = 0, raised = 1, raised2 = 2, raised3 = 3 };

/// RBevelImage. The lines use colours with alpha 0, so on RGBA images the
/// edges become fully transparent, as in C.
pub fn bevelImage(image: *Image, bevel: Bevel) void {
    bevelImageThick(image, bevel, 1);
}

/// `bevelImage` with each of its lines `t` pixels thick, for an image
/// rendered at `t` times its logical size: every line keeps its place
/// counted from the edges, in bands of `t`.
pub fn bevelImageThick(image: *Image, bevel: Bevel, t: i32) void {
    const w: i32 = @intCast(image.width);
    const h: i32 = @intCast(image.height);
    if (w < 3 * t or h < 3 * t) return;
    const kind = @backingInt(bevel);
    // The pixels from (x0, y0) up to (x1, y1), as one line of the bevel.
    const band = struct {
        fn f(img: *Image, op: draw.PixelOperation, x0: i32, y0: i32, x1: i32, y1: i32, col: Color) void {
            if (x1 <= x0 or y1 <= y0) return;
            draw.operateRectangle(img, op, x0, y0, x1 - 1, y1 - 1, col);
        }
    }.f;
    if (kind > 0) {
        var cdelta = Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
        band(image, .add, 0, 0, w, t, cdelta);
        if (bevel == .raised3 and w > 3 * t) band(image, .add, t, t, w - 2 * t, 2 * t, cdelta);
        band(image, .add, 0, t, t, h, cdelta);
        if (bevel == .raised3 and h > 3 * t) {
            // From the third row to the third from the bottom; a line
            // drawn backwards when there are fewer rows, as in C.
            const y0 = 2 * t;
            const y1 = h - 2 * t;
            if (y1 > y0) band(image, .add, t, y0, 2 * t, y1, cdelta) else band(image, .add, t, y1 - t, 2 * t, y0 + t, cdelta);
        }

        const black = Color{ .alpha = 255 };
        cdelta.red = 40;
        cdelta.green = 40;
        cdelta.blue = 40;
        const two = bevel == .raised2 or bevel == .raised3;
        if (two) {
            band(image, .subtract, 0, h - 2 * t, w - 2 * t, h - t, cdelta);
            band(image, .normal, 0, h - t, w, h, black);
            band(image, .subtract, w - 2 * t, 0, w - t, h - t, cdelta);
            band(image, .normal, w - t, 0, w, h - t, black);
        } else {
            band(image, .subtract, 0, h - t, w, h, cdelta);
            band(image, .subtract, w - t, 0, w, h - t, cdelta);
        }
    } else {
        var cdelta = Color{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
        band(image, .subtract, 0, 0, w, t, cdelta);
        band(image, .subtract, 0, t, t, h, cdelta);
        cdelta.red = 80;
        cdelta.green = 80;
        cdelta.blue = 80;
        band(image, .add, 0, h - t, w, h, cdelta);
        band(image, .add, w - t, 0, w, h - t, cdelta);
    }
}
