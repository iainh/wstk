//! Byte-for-byte comparison with the real libwraster. Each case here
//! repeats one in tools/raster-golden/golden.c, in the same order and with
//! the same name; golden.zig holds the C results.

const std = @import("std");
const raster = @import("../raster.zig");
const golden = @import("golden.zig");
const Image = raster.Image;
const Color = raster.Color;
const gpa = std.testing.allocator;

fn fnv(h0: u64, bytes: []const u8) u64 {
    var h = h0;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}
const fnv0: u64 = 0xcbf29ce484222325;

/// golden.zig was captured from libwraster built by gcc on aarch64, where it
/// fuses multiply-adds (see fp_contract in image.zig). Combining at
/// partial opacity goes through those float paths, so on other
/// architectures its results legitimately differ from the golden hashes.
fn fusedOnly(name: []const u8) bool {
    if (@import("image.zig").fp_contract) return false;
    const op = std.mem.startsWith(u8, name, "careaop ") or std.mem.startsWith(u8, name, "combineop ");
    return op and !std.mem.endsWith(u8, name, " o0") and !std.mem.endsWith(u8, name, " o255");
}

/// Where WayStep differs from wrlib on purpose: smooth scaling samples
/// pixel centres with weights that sum to 1 and keeps an image's alpha,
/// where wrlib shifted, darkened and dropped it (scale.zig tests it
/// instead).
fn intended(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "smooth ");
}

const Checker = struct {
    i: usize = 0,
    failures: usize = 0,
    name_buf: [256]u8 = undefined,

    fn next(self: *Checker, name: []const u8) !golden.Case {
        if (self.i >= golden.cases.len) {
            std.debug.print("extra case {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
        const g = golden.cases[self.i];
        self.i += 1;
        if (!std.mem.eql(u8, g.name, name)) {
            std.debug.print("case order differs: golden \"{s}\", test \"{s}\"\n", .{ g.name, name });
            return error.TestUnexpectedResult;
        }
        return g;
    }

    fn image(self: *Checker, comptime fmt: []const u8, args: anytype, img: ?*Image) !void {
        const name = try std.fmt.bufPrint(&self.name_buf, fmt, args);
        const g = try self.next(name);
        const ok = if (img) |m|
            g.w == m.width and g.h == m.height and g.alpha == m.hasAlpha() and g.hash == fnv(fnv0, m.pixels())
        else
            g.w == 0;
        if (!ok and !fusedOnly(name) and !intended(name)) {
            self.failures += 1;
            if (img) |m|
                std.debug.print("mismatch {s}: got {}x{} alpha={} {x}\n", .{ name, m.width, m.height, m.hasAlpha(), fnv(fnv0, m.pixels()) })
            else
                std.debug.print("mismatch {s}: got failure\n", .{name});
        }
    }

    fn release(self: *Checker, comptime fmt: []const u8, args: anytype, img: anytype) !void {
        const m: ?*Image = switch (@typeInfo(@TypeOf(img))) {
            .error_union => img catch null,
            else => img,
        };
        defer if (m) |x| x.release();
        try self.image(fmt, args, m);
    }

    fn bytes(self: *Checker, name: []const u8, b: []const u8) !void {
        const g = try self.next(name);
        if (g.w != b.len or g.hash != fnv(fnv0, b)) {
            self.failures += 1;
            std.debug.print("mismatch {s}\n", .{name});
        }
    }
};

var lcg: u32 = 0;
fn rnd() u8 {
    lcg = lcg *% 1103515245 +% 12345;
    return @truncate(lcg >> 16);
}

fn mk(w: u32, h: u32, alpha: bool, seed: u32) !*Image {
    const img = try Image.create(gpa, w, h, alpha);
    lcg = seed;
    for (img.pixels()) |*b| b.* = rnd();
    return img;
}

fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return .{ .red = r, .green = g, .blue = b, .alpha = a };
}

const grad_sizes = [_][2]u32{ .{ 1, 1 }, .{ 1, 7 }, .{ 7, 1 }, .{ 2, 2 }, .{ 3, 5 }, .{ 17, 9 }, .{ 64, 20 }, .{ 300, 19 }, .{ 5, 300 }, .{ 2, 9 } };

fn gradients(ck: *Checker) !void {
    const pairs = [2][2]Color{ .{ rgba(0, 0, 0, 255), rgba(255, 255, 255, 255) }, .{ rgba(200, 10, 90, 255), rgba(5, 250, 30, 255) } };
    for (2..5) |s| for (grad_sizes) |sz| for (pairs, 0..) |p, pi| {
        try ck.release("grad s{} w{} h{} p{}", .{ s, sz[0], sz[1], pi }, raster.renderGradient(gpa, sz[0], sz[1], p[0], p[1], @fromBackingInt(@intCast(s))));
    };
    const lists = [_][]const Color{
        &.{rgba(10, 20, 30, 255)},
        &.{ rgba(255, 0, 0, 255), rgba(0, 0, 255, 255) },
        &.{ rgba(255, 0, 0, 255), rgba(0, 255, 0, 255), rgba(0, 0, 255, 255) },
        &.{ rgba(0, 0, 0, 255), rgba(255, 255, 255, 255), rgba(128, 64, 32, 255), rgba(1, 2, 3, 255), rgba(250, 128, 5, 255) },
    };
    for (2..5) |s| for (grad_sizes) |sz| for (lists, 0..) |l, li| {
        try ck.release("mgrad s{} w{} h{} l{}", .{ s, sz[0], sz[1], li }, raster.renderMultiGradient(gpa, sz[0], sz[1], l, @fromBackingInt(@intCast(s))));
    };
    const isz = [_][2]u32{ .{ 1, 1 }, .{ 5, 9 }, .{ 20, 33 }, .{ 64, 64 } };
    const th = [_][2]i32{ .{ 1, 1 }, .{ 2, 3 }, .{ 5, 1 }, .{ 3, 0 } };
    const c1 = [2]Color{ rgba(10, 200, 30, 255), rgba(240, 5, 100, 255) };
    const c2 = [2]Color{ rgba(0, 0, 0, 255), rgba(255, 255, 255, 255) };
    for (isz) |sz| for (th, 0..) |t, ti| {
        try ck.release("igrad w{} h{} t{}", .{ sz[0], sz[1], ti }, raster.renderInterwovenGradient(gpa, sz[0], sz[1], c1, t[0], c2, t[1]));
    };
}

fn bevels(ck: *Checker) !void {
    const sz = [_][2]u32{ .{ 2, 2 }, .{ 3, 3 }, .{ 4, 4 }, .{ 10, 7 }, .{ 30, 18 } };
    const types = [_]i32{ -1, 1, 2, 3 };
    for (sz, 0..) |s, i| for (types) |t| {
        var img = try raster.renderGradient(gpa, s[0], s[1], rgba(200, 10, 90, 255), rgba(5, 250, 30, 255), .horizontal);
        raster.bevelImage(img, @fromBackingInt(@intCast(t)));
        try ck.release("bevel rgb w{} h{} t{}", .{ s[0], s[1], t }, img);
        img = try mk(s[0], s[1], true, @intCast(11 + i));
        raster.bevelImage(img, @fromBackingInt(@intCast(t)));
        try ck.release("bevel rgba w{} h{} t{}", .{ s[0], s[1], t }, img);
    };
}

const P = raster.Point;
const segs = [_]raster.Segment{
    .{ .x1 = 0, .y1 = 0, .x2 = 22, .y2 = 16 },   .{ .x1 = 22, .y1 = 0, .x2 = 0, .y2 = 16 },   .{ .x1 = -5, .y1 = 3, .x2 = 30, .y2 = 10 },
    .{ .x1 = 3, .y1 = -4, .x2 = 10, .y2 = 40 },  .{ .x1 = -10, .y1 = -10, .x2 = 5, .y2 = 8 }, .{ .x1 = 5, .y1 = 5, .x2 = 5, .y2 = 5 },
    .{ .x1 = 11, .y1 = 2, .x2 = 11, .y2 = 14 },  .{ .x1 = 1, .y1 = 8, .x2 = 21, .y2 = 8 },    .{ .x1 = 30, .y1 = 30, .x2 = 40, .y2 = 40 },
    .{ .x1 = -3, .y1 = 16, .x2 = 25, .y2 = -2 }, .{ .x1 = 22, .y1 = 16, .x2 = 0, .y2 = 0 },   .{ .x1 = 0, .y1 = 16, .x2 = 22, .y2 = 0 },
};
const pts = [_]P{ .{ .x = 0, .y = 0 }, .{ .x = 22, .y = 16 }, .{ .x = 5, .y = 9 }, .{ .x = -1, .y = 3 }, .{ .x = 23, .y = 2 }, .{ .x = 7, .y = 17 }, .{ .x = 12, .y = 8 } };
const inpts = [_]P{ .{ .x = 0, .y = 0 }, .{ .x = 22, .y = 16 }, .{ .x = 5, .y = 9 }, .{ .x = 12, .y = 8 }, .{ .x = 5, .y = 9 }, .{ .x = 22, .y = 0 } };
const relpts = [_]P{ .{ .x = 1, .y = 1 }, .{ .x = 3, .y = 2 }, .{ .x = 2, .y = 3 }, .{ .x = 4, .y = 0 }, .{ .x = 0, .y = 4 }, .{ .x = 1, .y = 1 } };
const poly = [_]P{ .{ .x = 2, .y = 2 }, .{ .x = 20, .y = 3 }, .{ .x = 15, .y = 15 }, .{ .x = 2, .y = 2 } };
const polyrel = [_]P{ .{ .x = 2, .y = 2 }, .{ .x = 5, .y = 1 }, .{ .x = 0, .y = 6 }, .{ .x = -4, .y = 0 }, .{ .x = 3, .y = 3 } };
const single = [_]P{.{ .x = 4, .y = 5 }};

fn drawing(ck: *Checker) !void {
    const alphas = [_]u8{ 255, 128, 0 };
    for (0..2) |ai| {
        const a = ai == 1;
        const ia: u32 = @intCast(ai);
        for (0..5) |op| for (alphas) |al| {
            const img = try mk(23, 17, a, 7 + ia);
            for (segs) |s| raster.operateLine(img, @fromBackingInt(@intCast(op)), s.x1, s.y1, s.x2, s.y2, rgba(200, 100, 50, al));
            try ck.release("line a{} op{} al{}", .{ ai, op, al }, img);
        };
        for (0..2) |al| {
            const c = rgba(30, 60, 220, if (al == 1) 100 else 255);
            var img = try mk(23, 17, a, 9 + ia);
            for (segs) |s| raster.drawLine(img, s.x1, s.y1, s.x2, s.y2, c);
            try ck.release("drawline a{} al{}", .{ ai, al }, img);
            img = try mk(23, 17, a, 13 + ia);
            for (pts) |p| raster.putPixel(img, p.x, p.y, c);
            try ck.release("putpixel a{} al{}", .{ ai, al }, img);
            for (0..2) |mode| {
                img = try mk(23, 17, a, 15 + ia);
                raster.putPixels(img, if (mode == 1) &relpts else &pts, @fromBackingInt(@intCast(mode)), c);
                try ck.release("putpixels a{} m{} al{}", .{ ai, mode, al }, img);
            }
        }
        for (0..5) |op| for (0..2) |mode| {
            const img = try mk(23, 17, a, 17 + ia);
            raster.operatePixels(img, @fromBackingInt(@intCast(op)), if (mode == 1) &relpts else &inpts, @fromBackingInt(@intCast(mode)), rgba(90, 180, 20, 77));
            try ck.release("operatepixels a{} op{} m{}", .{ ai, op, mode }, img);
        };
        for (0..2) |mode| for (0..3) |l| {
            if (l == 2 and mode == 1) continue;
            const img = try mk(23, 17, a, 19 + ia);
            const p: []const P = switch (l) {
                0 => &poly,
                1 => &polyrel,
                else => &single,
            };
            raster.drawLines(img, p, @fromBackingInt(@intCast(mode)), rgba(250, 250, 0, 255));
            try ck.release("drawlines a{} m{} l{}", .{ ai, mode, l }, img);
        };
        for (0..5) |op| for (0..2) |mode| {
            const img = try mk(23, 17, a, 21 + ia);
            raster.operateLines(img, @fromBackingInt(@intCast(op)), if (mode == 1) &polyrel else &poly, @fromBackingInt(@intCast(mode)), rgba(40, 80, 160, 150));
            try ck.release("operatelines a{} op{} m{}", .{ ai, op, mode }, img);
        };
        for (0..5) |op| for (0..2) |r| {
            const img = try mk(23, 17, a, 23 + ia);
            if (r == 0)
                raster.operateRectangle(img, @fromBackingInt(@intCast(op)), 2, 3, 15, 9, rgba(40, 80, 160, 99))
            else
                raster.operateRectangle(img, @fromBackingInt(@intCast(op)), -2, -2, 30, 4, rgba(40, 80, 160, 99));
            try ck.release("rect a{} op{} r{}", .{ ai, op, r }, img);
        };
        {
            const img = try mk(23, 17, a, 25 + ia);
            raster.drawSegments(img, &segs, rgba(1, 2, 3, 200));
            try ck.release("segs a{}", .{ai}, img);
        }
        for (0..5) |op| {
            const img = try mk(23, 17, a, 27 + ia);
            raster.operateSegments(img, @fromBackingInt(@intCast(op)), &segs, rgba(100, 2, 255, 255));
            try ck.release("osegs a{} op{}", .{ ai, op }, img);
        }
        {
            const img = try mk(23, 17, a, 29 + ia);
            defer img.release();
            var buf: [35]u8 = undefined;
            var k: usize = 0;
            for (pts) |p| {
                if (raster.getPixel(img, p.x, p.y)) |c| {
                    buf[k..][0..5].* = .{ 1, c.red, c.green, c.blue, c.alpha };
                    k += 5;
                } else {
                    buf[k] = 0;
                    k += 1;
                }
            }
            try ck.bytes(try std.fmt.bufPrint(&ck.name_buf, "getpixel a{}", .{ai}), buf[0..k]);
        }
    }
}

const areas = [_][6]i32{ .{ 0, 0, 13, 11, 0, 0 }, .{ 2, 3, 5, 4, 6, 5 }, .{ 0, 0, 13, 11, -3, -2 }, .{ 1, 1, 8, 8, 9, 7 }, .{ 4, 2, 6, 6, -2, 3 }, .{ 0, 0, 20, 20, 5, 5 }, .{ 3, 3, 4, 4, 20, 20 } };
const copy_areas_rgba_rgb = [_][6]i32{ .{ 0, 0, 3, 1, 0, 0 }, .{ 2, 1, 4, 3, 1, 1 } };

fn combining(ck: *Checker) !void {
    const ops = [_]i32{ 0, 77, 128, 255 };
    for (0..2) |dai| for (0..2) |sai| {
        const da = dai == 1;
        const sa = sai == 1;
        const s = try mk(13, 11, sa, 2);
        defer s.release();
        var d = try mk(13, 11, da, 1);
        raster.combineImages(d, s);
        try ck.release("combine d{} s{}", .{ dai, sai }, d);
        for (ops) |o| {
            d = try mk(13, 11, da, 1);
            raster.combineImagesWithOpaqueness(d, s, o);
            try ck.release("combineop d{} s{} o{}", .{ dai, sai, o }, d);
        }
        for (areas, 0..) |a, i| {
            d = try mk(13, 11, da, 1);
            raster.combineArea(d, s, a[0], a[1], @intCast(a[2]), @intCast(a[3]), a[4], a[5]);
            try ck.release("carea d{} s{} i{}", .{ dai, sai, i }, d);
            for (ops) |o| {
                d = try mk(13, 11, da, 1);
                raster.combineAreaWithOpaqueness(d, s, a[0], a[1], @intCast(a[2]), @intCast(a[3]), a[4], a[5], o);
                try ck.release("careaop d{} s{} i{} o{}", .{ dai, sai, i, o }, d);
            }
        }
        const list: []const [6]i32 = if (sa and !da) &copy_areas_rgba_rgb else &areas;
        for (list, 0..) |a, i| {
            d = try mk(13, 11, da, 1);
            raster.copyArea(d, s, a[0], a[1], @intCast(a[2]), @intCast(a[3]), a[4], a[5]);
            try ck.release("copy d{} s{} i{}", .{ dai, sai, i }, d);
        }
    };

    const tsz = [_][2]u32{ .{ 7, 5 }, .{ 3, 2 }, .{ 20, 13 }, .{ 7, 12 }, .{ 30, 4 } };
    const csz = [_][2]u32{ .{ 7, 5 }, .{ 3, 2 }, .{ 20, 13 }, .{ 4, 12 } };
    for (0..2) |ai| {
        const a = ai == 1;
        var img = try mk(13, 11, a, 3);
        raster.combineImageWithColor(img, rgba(9, 99, 199, 50));
        try ck.release("withcolor a{}", .{ai}, img);
        const tile = try mk(7, 5, a, 3);
        defer tile.release();
        for (tsz) |t| try ck.release("tiled a{} w{} h{}", .{ ai, t[0], t[1] }, raster.makeTiledImage(tile, t[0], t[1]));
        for (csz) |t| try ck.release("centered a{} w{} h{}", .{ ai, t[0], t[1] }, raster.makeCenteredImage(tile, t[0], t[1], rgba(10, 20, 30, 40)));
        img = try mk(6, 4, a, 4);
        raster.fillImage(img, rgba(1, 2, 3, 4));
        try ck.release("fill a{}", .{ai}, img);
        for (0..2) |al| {
            img = try mk(6, 4, a, 5);
            raster.clearImage(img, rgba(250, 128, 3, if (al == 1) 100 else 255));
            try ck.release("clear a{} al{}", .{ ai, al }, img);
        }
        const lights = [_]Color{ rgba(0, 0, 0, 200), rgba(0, 0, 0, 64), rgba(10, 20, 30, 150) };
        for (lights, 0..) |l, i| {
            img = try mk(6, 4, a, 6);
            raster.lightImage(img, l);
            try ck.release("light a{} i{}", .{ ai, i }, img);
        }
        const sub = [_][4]u32{ .{ 0, 0, 13, 11 }, .{ 3, 2, 4, 5 }, .{ 10, 9, 20, 20 } };
        img = try mk(13, 11, a, 7);
        defer img.release();
        for (sub, 0..) |r, i| try ck.release("sub a{} i{}", .{ ai, i }, raster.getSubImage(img, r[0], r[1], r[2], r[3]));
        try ck.release("clone a{}", .{ai}, raster.cloneImage(img));
    }
}

fn scaling(ck: *Checker) !void {
    const ssz = [_][2]u32{ .{ 40, 30 }, .{ 13, 9 }, .{ 100, 77 }, .{ 1, 1 }, .{ 40, 7 }, .{ 3, 90 } };
    const big = [_][2]u32{ .{ 13, 9 }, .{ 100, 77 }, .{ 40, 7 }, .{ 20, 30 } };
    const small = [_][2]u32{ .{ 40, 30 }, .{ 26, 18 } };
    for (0..2) |ai| {
        const src = try mk(40, 30, ai == 1, 6);
        defer src.release();
        for (ssz) |s| try ck.release("scale a{} w{} h{}", .{ ai, s[0], s[1] }, raster.scaleImage(src, s[0], s[1]));
    }
    for (0..6) |f| {
        const filter: raster.ScalingFilter = @fromBackingInt(@intCast(f));
        for (0..2) |ai| {
            var src = try mk(40, 30, ai == 1, 6);
            for (big) |s| try ck.release("smooth f{} a{} src0 w{} h{}", .{ f, ai, s[0], s[1] }, raster.smoothScaleImage(src, s[0], s[1], filter));
            src.release();
            src = try mk(13, 9, ai == 1, 8);
            for (small) |s| try ck.release("smooth f{} a{} src1 w{} h{}", .{ f, ai, s[0], s[1] }, raster.smoothScaleImage(src, s[0], s[1], filter));
            src.release();
        }
    }
}

fn hsv(ck: *Checker) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var r: u32 = 0;
    while (r < 256) : (r += 17) {
        var g: u32 = 0;
        while (g < 256) : (g += 17) {
            var b: u32 = 0;
            while (b < 256) : (b += 17) {
                const h = raster.rgbToHsv(rgba(@intCast(r), @intCast(g), @intCast(b), 255));
                const back = raster.hsvToRgb(h, 9);
                try buf.appendSlice(gpa, &.{ @truncate(h.hue), @truncate(h.hue >> 8), h.saturation, h.value, back.red, back.green, back.blue });
            }
        }
    }
    try ck.bytes("rgb to hsv", buf.items);
    buf.clearRetainingCapacity();
    for (0..720) |hue| for ([_]u8{ 0, 1, 100, 255 }) |s| for ([_]u8{ 0, 77, 255 }) |v| {
        const c = raster.hsvToRgb(.{ .hue = @intCast(hue), .saturation = s, .value = v }, 0);
        try buf.appendSlice(gpa, &.{ c.red, c.green, c.blue });
    };
    try ck.bytes("hsv to rgb", buf.items);
}

const files = [_][]const u8{
    "p_g1.png",        "p_g2.png",        "p_g4.png",               "p_g8.png",        "p_g16.png",        "p_ga8.png",      "p_ga16.png",      "p_rgb8.png",
    "p_rgb16.png",     "p_rgba8.png",     "p_rgba16.png",           "p_pal1.png",      "p_pal4.png",       "p_pal8.png",     "p_pal8_trns.png", "p_g8_trns.png",
    "p_rgb8_trns.png", "p_rgb8_gama.png", "p_rgba8_interlaced.png", "p_rgb8_bkgd.png", "p_trunc.png",      "j_rgb.jpg",      "j_gray.jpg",      "j_prog.jpg",
    "j_444.jpg",       "j_trunc.jpg",     "j_bad.jpg",              "n_p1.pbm",        "n_p1_bad.pbm",     "n_p2.pgm",       "n_p3.ppm",        "n_p4.pbm",
    "n_p5.pgm",        "n_p6.ppm",        "n_p6_hex.ppm",           "n_p6_short.ppm",  "n_p3_comment.ppm", "n_p7.ppm",       "n_short.ppm",     "x_cpp1.xpm",
    "x_cpp2.xpm",      "x_cpp3.xpm",      "x_words.xpm",            "x_none.xpm",      "x_keys.xpm",       "x_comments.xpm", "x_badpixel.xpm",  "x_dup.xpm",
    "x_dup3.xpm",      "x_rgb.xpm",       "x_empty.xpm",            "x_hotspot.xpm",   "GNUstepGlow.xpm",  "tile.xpm",       "swtile.png",      "Shell.png",
    "unknown.bin",
};

fn loaders(ck: *Checker, dir: []const u8) !void {
    for (0..2) |g| {
        for (files) |f| {
            if (g == 1 and !std.mem.startsWith(u8, f, "p_")) continue;
            const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, f }, 0);
            defer gpa.free(path);
            const img = raster.loadImage(gpa, path, .{ .png_screen_gamma = if (g == 1) 1.0 else 2.2 }) catch null;
            defer if (img) |m| m.release();
            try ck.image("load g{} {s}", .{ g, f }, img);
            if (img) |m| {
                const name = try std.fmt.bufPrint(&ck.name_buf, "bg g{} {s}", .{ g, f });
                const bg = try ck.next(name);
                if (bg.w != m.background.red or bg.h != @as(u32, m.background.green) * 256 + m.background.blue) {
                    ck.failures += 1;
                    std.debug.print("mismatch {s}\n", .{name});
                }
            }
        }
    }
}

const texture = @import("../../wm/texture.zig");
const theme = @import("../../wm/theme.zig");
const defaults = @import("../../config/defaults.zig");

fn loadFrom(ctx: ?*anyopaque, a: std.mem.Allocator, file: []const u8) ?*Image {
    const dir: *const []const u8 = @ptrCast(@alignCast(ctx.?));
    const path = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir.*, file }, 0) catch return null;
    defer a.free(path);
    return raster.loadImage(a, path, .{}) catch null;
}

fn c16(r: u8, g: u8, b: u8) defaults.Color {
    return .{ .red = @as(u16, r) * 0x101, .green = @as(u16, g) * 0x101, .blue = @as(u16, b) * 0x101 };
}

fn textures(ck: *Checker, dir: []const u8) !void {
    var dir_copy = dir;
    const loader = texture.ImageLoader{ .ctx = @ptrCast(&dir_copy), .load = loadFrom };
    const a6 = defaults.RColor{ .red = 0xa6, .green = 0xa6, .blue = 0xb6 };
    const c51 = defaults.RColor{ .red = 0x51, .green = 0x55, .blue = 0x61 };
    var mcolors = [_]defaults.RColor{ .{ .red = 1, .green = 2, .blue = 3 }, .{ .red = 200, .green = 30, .blue = 30 }, .{ .red = 30, .green = 200, .blue = 30 }, .{ .red = 30, .green = 30, .blue = 200 } };
    const ig1 = [2]defaults.RColor{ .{ .red = 10, .green = 20, .blue = 30 }, .{ .red = 200, .green = 100, .blue = 0 } };
    const ig2 = [2]defaults.RColor{ .{ .red = 255, .green = 255, .blue = 255 }, .{ .red = 0, .green = 0, .blue = 0 } };
    const file = try gpa.dupe(u8, "tile.xpm");
    defer gpa.free(file);
    const specs = [_]struct { []const u8, defaults.Texture, u32, u32 }{
        .{ "solid black", .{ .solid = c16(0, 0, 0) }, 300, 22 },
        .{ "solid aa", .{ .solid = c16(0xaa, 0xaa, 0xaa) }, 37, 6 },
        .{ "dgradient", .{ .gradient = .{ .direction = .diagonal, .from = a6, .to = c51 } }, 64, 64 },
        .{ "mvgradient", .{ .mgradient = .{ .direction = .vertical, .colors = &mcolors } }, 40, 30 },
        .{ "mhgradient2", .{ .mgradient = .{ .direction = .horizontal, .colors = mcolors[1..] } }, 40, 30 },
        .{ "igradient", .{ .igradient = .{ .colors1 = ig1, .thickness1 = 2, .colors2 = ig2, .thickness2 = 3 } }, 30, 20 },
        .{ "tvgradient", .{ .tgradient = .{ .direction = .vertical, .file = file, .opacity = 100, .from = a6, .to = c51 } }, 150, 70 },
        .{ "tpixmap", .{ .pixmap = .{ .style = .tile, .file = file, .color = c16(0, 0, 0) } }, 100, 30 },
        .{ "cpixmap", .{ .pixmap = .{ .style = .center, .file = file, .color = c16(0x12, 0x34, 0x56) } }, 100, 30 },
        .{ "spixmap", .{ .pixmap = .{ .style = .scale, .file = file, .color = c16(0, 0, 0) } }, 20, 10 },
    };
    const reliefs = [_]struct { texture.Relief, u32 }{ .{ .raised, 0 }, .{ .sunken, 1 }, .{ .flat, 2 }, .{ .icon, 4 }, .{ .menu_entry, 6 } };
    for (reliefs) |r| for (specs) |sp| {
        var t = (try texture.Texture.fromDefaults(gpa, sp[1], loader)).?;
        defer t.deinit(gpa);
        try ck.release("tex {s} r{}", .{ sp[0], r[1] }, t.render(gpa, sp[2], sp[3], r[0]));
    };

    var th = try theme.Theme.initDefaults(gpa);
    defer th.deinit();
    const dock = try th.renderIconTile();
    const glow = loadFrom(@ptrCast(&dir_copy), gpa, "GNUstepGlow.xpm").?;
    defer glow.release();
    raster.combineArea(dock, glow, 0, 0, 64, 64, 0, 0);
    try ck.release("dock tile", .{}, dock);
}

fn colors(ck: *Checker) !void {
    for (golden.specs) |s| {
        const got = raster.parseColor16(s.spec);
        const want = s.rgb;
        const ok = if (got) |c| want != null and c.red == want.?[0] and c.green == want.?[1] and c.blue == want.?[2] else want == null;
        if (!ok) {
            ck.failures += 1;
            std.debug.print("colour \"{s}\": got {any}, want {any}\n", .{ s.spec, got, want });
        }
    }
    const names = @import("color_names.zig").entries;
    try std.testing.expectEqual(golden.name_count, names.len);
    var h = fnv0;
    for (names) |e| for (0..2) |upper| {
        var buf: [64]u8 = undefined;
        const s = if (upper == 1) std.ascii.upperString(&buf, e.name) else e.name;
        var rec: [7]u8 = @splat(0);
        if (raster.parseColor16(s)) |c| rec = .{ 1, @truncate(c.red >> 8), @truncate(c.red), @truncate(c.green >> 8), @truncate(c.green), @truncate(c.blue >> 8), @truncate(c.blue) };
        h = fnv(h, &rec);
    };
    if (h != golden.names_hash) {
        ck.failures += 1;
        std.debug.print("colour names differ\n", .{});
    }
}

test "raster output matches libwraster" {
    var ck = Checker{};
    try gradients(&ck);
    try bevels(&ck);
    try drawing(&ck);
    try combining(&ck);
    try scaling(&ck);
    try hsv(&ck);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (files) |f| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = @embedFile("testdata/" ++ f) });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    try loaders(&ck, dir_buf[0..dir_len]);
    try textures(&ck, dir_buf[0..dir_len]);
    try std.testing.expectEqual(golden.cases.len, ck.i);
    try colors(&ck);
    if (ck.failures != 0) {
        std.debug.print("{} of {} cases differ from libwraster\n", .{ ck.failures, ck.i });
        return error.TestUnexpectedResult;
    }
}

test "savePng keeps partial alpha through a load" {
    // XPM, which the icon cache used to write, had 1-bit transparency.
    const img = try Image.create(gpa, 2, 1, true);
    defer img.release();
    @memcpy(img.pixels(), &[_]u8{ 200, 10, 30, 100, 0, 128, 255, 255 });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    var full: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&full, "{s}/i.png", .{buf[0..len]}, 0);
    try std.testing.expect(raster.savePng(img, p));
    const back = try raster.loadImage(gpa, p, .{});
    defer back.release();
    try std.testing.expectEqualSlices(u8, img.pixels(), back.pixels());
}

test "TIFF, WebP and SVG load with straight alpha" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const names = .{ "t_alpha.tiff", "t_alpha.webp", "t_rgb.tiff", "t_rgb.webp", "t_rect.svg" };
    inline for (names) |f| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = @embedFile("testdata/" ++ f) });

    // Opaque red, green and blue; transparent; half-transparent white and
    // magenta, which a decoder that leaves alpha premultiplied darkens.
    const want = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 0, 255, 255, 255, 128, 255, 0, 255, 128 };
    inline for (.{ "t_alpha.tiff", "t_alpha.webp" }) |f| {
        const img = try raster.loadImage(gpa, try std.fmt.bufPrintSentinel(&buf, "{s}/" ++ f, .{dir}, 0), .{});
        defer img.release();
        try std.testing.expect(img.hasAlpha());
        const px = img.pixels();
        // A transparent pixel's colour does not matter.
        try std.testing.expectEqualSlices(u8, want[0..12], px[0..12]);
        try std.testing.expectEqual(@as(u8, 0), px[15]);
        try std.testing.expectEqualSlices(u8, want[16..], px[16..]);
    }
    inline for (.{ "t_rgb.tiff", "t_rgb.webp" }) |f| {
        const img = try raster.loadImage(gpa, try std.fmt.bufPrintSentinel(&buf, "{s}/" ++ f, .{dir}, 0), .{});
        defer img.release();
        try std.testing.expect(!img.hasAlpha());
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0, 0, 0, 255 }, img.pixels()[0..9]);
    }

    // A 16x8 SVG: red on the left, half-transparent blue on the right.
    const svg = try std.fmt.bufPrintSentinel(&buf, "{s}/t_rect.svg", .{dir}, 0);
    const big = try raster.loadImage(gpa, svg, .{});
    defer big.release();
    try std.testing.expectEqual(@as(u32, 128), big.width);
    try std.testing.expectEqual(@as(u32, 64), big.height);
    const img = try raster.loadImage(gpa, svg, .{ .svg_size = 32 });
    defer img.release();
    try std.testing.expectEqual(@as(u32, 32), img.width);
    try std.testing.expectEqual(@as(u32, 16), img.height);
    const px = img.pixels();
    const right = (8 * 32 + 24) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[(8 * 32 + 4) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, px[right..][0..3]);
    try std.testing.expect(px[right + 3] >= 127 and px[right + 3] <= 128);
}

test "decodeImage reads a file in memory as loadImage reads it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ "p_rgb8_bkgd.png", "p_pal8_trns.png", "j_prog.jpg", "t_alpha.tiff", "t_rgb.webp", "t_rect.svg", "n_p6.ppm", "tile.xpm" }) |f| {
        const data = @embedFile("testdata/" ++ f);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = data });
        const want = try raster.loadImage(gpa, try std.fmt.bufPrintSentinel(&buf, "{s}/" ++ f, .{dir}, 0), .{ .png_screen_gamma = 2.2 });
        defer want.release();
        const got = try raster.decodeImage(gpa, data, .{ .png_screen_gamma = 2.2 });
        defer got.release();
        try std.testing.expectEqual(want.width, got.width);
        try std.testing.expectEqual(want.height, got.height);
        try std.testing.expectEqual(want.hasAlpha(), got.hasAlpha());
        try std.testing.expectEqual(want.background, got.background);
        try std.testing.expectEqualSlices(u8, want.pixels(), got.pixels());
    }
    try std.testing.expectError(error.BadFormat, raster.decodeImage(gpa, @embedFile("testdata/unknown.bin"), .{}));
    try std.testing.expectError(error.Internal, raster.decodeImage(gpa, @embedFile("testdata/p_trunc.png"), .{}));
    try std.testing.expectError(error.BadImageFile, raster.decodeImage(gpa, "\x89PNG", .{}));
}
