//! RLoadImage: identifies a file by its first 32 bytes, as wrlib's load.c
//! does, and hands it to the matching loader; decodeImage does the same
//! for a file already in memory. PNG, JPEG, TIFF and WebP go
//! through their libraries in codec.c, and so does SVG, which wrlib does
//! not read, through librsvg. GIF is not supported; wrlib's in-memory
//! image cache is not ported (it only saves time). A program built
//! without a format's decoder (see build.zig) gets error.BadFormat for
//! its files, and does not link its library.

const std = @import("std");
const c = @import("c");
const image_mod = @import("image.zig");
const Image = image_mod.Image;

pub const LoadError = error{ Open, Read, BadImageFile, BadFormat, OutOfMemory, InvalidSize, Internal };

pub const FileFormat = enum { xpm, tiff, png, ppm, jpeg, gif, webp, svg, unknown };

/// identFile on the first 32 bytes; wrlib refuses shorter files (RERR_READ).
pub fn identifyFormat(head: []const u8) ?FileFormat {
    if (head.len < 32) return null;
    const b = head;
    if (std.mem.startsWith(u8, b, "/* XPM */")) return .xpm;
    if (std.mem.startsWith(u8, b, "II*\x00") or std.mem.startsWith(u8, b, "MM\x00*")) return .tiff;
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return .png;
    if (b[0] == 'P' and b[1] > '0' and b[1] < '7' and (b[2] == 0x0a or b[2] == 0x20 or b[2] == 0x09 or b[2] == 0x0d)) return .ppm;
    if (b[0] == 0xff and b[1] == 0xd8) return .jpeg;
    if (std.mem.startsWith(u8, b, "GIF8") and (b[4] == '7' or b[4] == '9') and b[5] == 'a') return .gif;
    if (std.mem.startsWith(u8, b, "RIFF") and std.mem.eql(u8, b[8..15], "WEBPVP8") and (b[15] == ' ' or b[15] == 'L' or b[15] == 'X')) return .webp;
    return .unknown;
}

/// RGetImageFileFormat's names.
pub fn formatName(f: FileFormat) ?[]const u8 {
    return switch (f) {
        .xpm => "XPM",
        .png => "PNG",
        .jpeg => "JPEG",
        .ppm => "PPM",
        .tiff => "TIFF",
        .webp => "WEBP",
        .svg => "SVG",
        else => null,
    };
}

pub const LoadOptions = struct {
    /// Screen gamma for PNG decoding; wrlib uses $DISPLAY_GAMMA or 2.2.
    png_screen_gamma: ?f64 = null,
    /// The length in pixels of an SVG image's longer side; by default its
    /// own size, but at least 128.
    svg_size: ?u32 = null,
};

/// SVG has no signature in its first bytes, so it is known by its name.
fn isSvgPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".svg") or std.ascii.endsWithIgnoreCase(path, ".svgz");
}

/// wrlib's PNG screen gamma: atof($DISPLAY_GAMMA), 1 when below 0.001,
/// or 2.2 when unset. (WRASTER_GAMMA, which takes precedence in wrlib, is
/// not supported.)
pub fn pngScreenGammaFromEnv() f64 {
    const s = std.c.getenv("DISPLAY_GAMMA") orelse return 2.2;
    const g = c.atof(s);
    return if (g < 1.0E-3) 1 else g;
}

/// The largest file loadImage reads.
const max_file = 256 << 20;

/// RLoadImage(context, path, 0).
pub fn loadImage(gpa: std.mem.Allocator, path: [:0]const u8, opts: LoadOptions) LoadError!*Image {
    const data = try readFile(gpa, path);
    defer gpa.free(data);
    const known = identifyFormat(data);
    const format: FileFormat = if ((known == null or known == .unknown) and isSvgPath(path)) .svg else known orelse return error.Read;
    return decodeAs(gpa, format, data, path, opts);
}

/// loadImage for a file already in memory, such as one received over a
/// socket. The format is known by its first bytes as loadImage knows it,
/// and an SVG, which has no signature, by its starting with an XML tag or
/// being gzipped.
pub fn decodeImage(gpa: std.mem.Allocator, data: []const u8, opts: LoadOptions) LoadError!*Image {
    const known = identifyFormat(data) orelse return error.BadImageFile;
    return decodeAs(gpa, if (known == .unknown and looksLikeSvg(data)) .svg else known, data, null, opts);
}

fn looksLikeSvg(data: []const u8) bool {
    if (std.mem.startsWith(u8, data, "\x1f\x8b")) return true;
    const text = std.mem.trimStart(u8, if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data, " \t\r\n");
    return std.mem.startsWith(u8, text, "<");
}

/// `path`, when known, is the file's, against which an SVG names others.
fn decodeAs(gpa: std.mem.Allocator, format: FileFormat, data: []const u8, path: ?[*:0]const u8, opts: LoadOptions) LoadError!*Image {
    var out: c.struct_ws_raster_decoded = undefined;
    return switch (format) {
        .png => decoded(gpa, c.ws_raster_decode_png(data.ptr, data.len, opts.png_screen_gamma orelse pngScreenGammaFromEnv(), &out), &out),
        .jpeg => decoded(gpa, c.ws_raster_decode_jpeg(data.ptr, data.len, &out), &out),
        .tiff => decoded(gpa, c.ws_raster_decode_tiff(data.ptr, data.len, &out), &out),
        .webp => decoded(gpa, c.ws_raster_decode_webp(data.ptr, data.len, &out), &out),
        .svg => decoded(gpa, c.ws_raster_decode_svg(data.ptr, data.len, path, opts.svg_size orelse 0, &out), &out),
        .xpm => @import("load_xpm.zig").loadXpm(gpa, data),
        .ppm => @import("load_ppm.zig").loadPpm(gpa, data),
        else => error.BadFormat,
    };
}

/// Writes the image as a PNG file, keeping its alpha channel.
pub fn savePng(img: *const Image, path: [:0]const u8) bool {
    return savePngText(img, path, &.{});
}

/// savePng with tEXt chunks, each a key and its text.
pub fn savePngText(img: *const Image, path: [:0]const u8, text: []const [2][*:0]const u8) bool {
    return c.ws_raster_save_png(path.ptr, img.width, img.height, @intFromBool(img.hasAlpha()), img.pixels().ptr, @ptrCast(text.ptr), @intCast(text.len)) == c.WS_RASTER_OK;
}

/// Copies a codec.c result into an Image and frees it.
fn decoded(gpa: std.mem.Allocator, rc: c_int, out: *c.struct_ws_raster_decoded) LoadError!*Image {
    switch (rc) {
        c.WS_RASTER_OK => {},
        c.WS_RASTER_OPEN => return error.Open,
        c.WS_RASTER_BADIMAGEFILE => return error.BadImageFile,
        c.WS_RASTER_NOMEMORY => return error.OutOfMemory,
        c.WS_RASTER_UNSUPPORTED => return error.BadFormat,
        else => return error.Internal,
    }
    defer c.free(out.data);
    const image = try Image.create(gpa, out.width, out.height, out.alpha != 0);
    const px = image.pixels();
    @memcpy(px, out.data[0..px.len]);
    if (out.has_background != 0) image.background = .{ .red = out.bg_red, .green = out.bg_green, .blue = out.bg_blue };
    return image;
}

fn readFile(gpa: std.mem.Allocator, path: [:0]const u8) LoadError![]u8 {
    const f = c.fopen(path.ptr, "rb") orelse return error.Open;
    defer _ = c.fclose(f);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        if (list.items.len + n > max_file) return error.OutOfMemory;
        try list.appendSlice(gpa, buf[0..n]);
    }
    if (c.ferror(f) != 0) return error.Read;
    return list.toOwnedSlice(gpa);
}
