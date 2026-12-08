//! Textures: Window Maker's texture.c. A texture comes from a parsed
//! defaults value (config/defaults.zig's Texture, which ports
//! parse_texture) and renders into a raster image with a bevel.
//!
//! The X colour allocation is folded in: on a 24-bit TrueColor screen
//! XAllocColor keeps the top 8 bits of each component, so every colour
//! here is the 8-bit pixel value the X server would draw.

const std = @import("std");
const raster = @import("../render/raster.zig");
const defaults = @import("../config/defaults.zig");
const Allocator = std.mem.Allocator;
const Image = raster.Image;
const Color = raster.Color;

/// WREL_*.
pub const Relief = enum { raised, sunken, flat, icon, menu_entry };

/// wPreferences.new_style, which changes wDrawBevel's colours.
pub const TitleStyle = enum { new, old, next };

pub const PixmapMode = defaults.PixmapStyle;

pub const Kind = union(enum) {
    solid,
    gradient: struct { style: raster.GradientStyle, from: Color, to: Color },
    igradient: struct { colors1: [2]Color, thickness1: i32, colors2: [2]Color, thickness2: i32 },
    /// All colours as written; rendering skips the first (wmaker passes
    /// &colors[1] to RRenderMultiGradient).
    mgradient: struct { style: raster.GradientStyle, colors: []Color },
    pixmap: struct { mode: PixmapMode, image: *Image },
    tgradient: struct { style: raster.GradientStyle, from: Color, to: Color, image: *Image, opacity: i32 },
};

/// Finds and loads a texture image (FindImage on PixmapPath, then
/// RLoadImage), or returns null when it cannot.
pub const ImageLoader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, gpa: Allocator, file: []const u8) ?*Image,
};

pub const Texture = struct {
    kind: Kind,
    /// The background colour (texture->any.color).
    normal: Color,
    /// Bevel colours of a solid texture (wDrawBevel).
    light: Color = .{},
    dim: Color = .{},
    dark: Color = Color.rgb(0, 0, 0),

    /// wTextureMakeSolid.
    pub fn makeSolid(color: defaults.Color) Texture {
        const c = pixel(color);
        var t = Texture{ .kind = .solid, .normal = c };
        if (c.red == 0 and c.green == 0 and c.blue == 0) {
            t.light = Color.rgb(0xb6, 0xb6, 0xb6);
            t.dim = Color.rgb(0x61, 0x61, 0x61);
        } else {
            var hsv = raster.rgbToHsv(c);
            var hsv2 = hsv;
            hsv.value = @intCast(@min(@as(u32, hsv.value) * 16 / 10, 255));
            t.light = raster.hsvToRgb(hsv, 255);
            hsv2.value /= 2;
            t.dim = raster.hsvToRgb(hsv2, 255);
        }
        return t;
    }

    /// Builds the texture a defaults value describes (the wTextureMake*
    /// functions). Pixmap and textured gradients load their image through
    /// `loader`; null means the image could not be found or loaded, which
    /// wmaker treats like a bad texture specification.
    pub fn fromDefaults(gpa: Allocator, spec: defaults.Texture, loader: ImageLoader) !?Texture {
        switch (spec) {
            .solid => |c| return makeSolid(c),
            .gradient => |g| return .{
                .kind = .{ .gradient = .{ .style = style(g.direction), .from = rcolor(g.from), .to = rcolor(g.to) } },
                .normal = mid(g.from, g.to),
            },
            .igradient => |g| {
                var k: @FieldType(Kind, "igradient") = .{ .colors1 = undefined, .thickness1 = g.thickness1, .colors2 = undefined, .thickness2 = g.thickness2 };
                for (0..2) |i| {
                    k.colors1[i] = rcolor(g.colors1[i]);
                    k.colors2[i] = rcolor(g.colors2[i]);
                }
                const n = if (g.thickness1 >= g.thickness2) g.colors1 else g.colors2;
                return .{ .kind = .{ .igradient = k }, .normal = mid(n[0], n[1]) };
            },
            .mgradient => |g| {
                const colors = try gpa.alloc(Color, g.colors.len);
                // wmaker's RColor here comes from wmalloc and never gets an
                // alpha; gradients ignore it.
                for (colors, g.colors) |*d, s| d.* = .{ .red = s.red, .green = s.green, .blue = s.blue, .alpha = 0 };
                const first = g.colors[0];
                return .{
                    .kind = .{ .mgradient = .{ .style = style(g.direction), .colors = colors } },
                    .normal = Color.rgb(first.red, first.green, first.blue),
                };
            },
            .pixmap => |p| {
                const image = loader.load(loader.ctx, gpa, p.file) orelse return null;
                return .{ .kind = .{ .pixmap = .{ .mode = p.style, .image = image } }, .normal = pixel(p.color) };
            },
            .tgradient => |g| {
                const image = loader.load(loader.ctx, gpa, g.file) orelse return null;
                return .{
                    .kind = .{ .tgradient = .{ .style = style(g.direction), .from = rcolor(g.from), .to = rcolor(g.to), .image = image, .opacity = g.opacity } },
                    .normal = mid(g.from, g.to),
                };
            },
        }
    }

    pub fn deinit(self: *Texture, gpa: Allocator) void {
        switch (self.kind) {
            .mgradient => |m| gpa.free(m.colors),
            .pixmap => |p| p.image.release(),
            .tgradient => |g| g.image.release(),
            else => {},
        }
        self.* = undefined;
    }

    pub fn isSolid(self: *const Texture) bool {
        return self.kind == .solid;
    }

    /// wTextureRenderImage. When rendering fails the image is plain grey
    /// 190, as in wmaker. A sunken relief adds no bevel: wmaker maps it to
    /// RBEV_SUNKEN, whose negative value goes to the menu-entry bevel
    /// helper, which only knows WREL_MENUENTRY.
    pub fn render(self: *const Texture, gpa: Allocator, width: u32, height: u32, relief: Relief) !*Image {
        const image = self.renderPlain(gpa, width, height) catch |err| switch (err) {
            error.InvalidSize => return err,
            else => blk: {
                const img = try Image.create(gpa, width, height, false);
                raster.clearImage(img, Color.rgb(190, 190, 190));
                break :blk img;
            },
        };
        switch (relief) {
            .icon => raster.bevelImage(image, .raised3),
            .raised => raster.bevelImage(image, .raised2),
            .sunken, .flat => {},
            .menu_entry => menuEntryBevel(image),
        }
        return image;
    }

    fn renderPlain(self: *const Texture, gpa: Allocator, width: u32, height: u32) raster.Error!*Image {
        switch (self.kind) {
            .solid => {
                const image = try Image.create(gpa, width, height, false);
                raster.clearImage(image, self.normal);
                return image;
            },
            .pixmap => |p| return switch (p.mode) {
                .tile => raster.makeTiledImage(p.image, width, height),
                .center => raster.makeCenteredImage(p.image, width, height, self.normal),
                .scale => raster.scaleImage(p.image, width, height),
            },
            .igradient => |g| return raster.renderInterwovenGradient(gpa, width, height, g.colors1, g.thickness1, g.colors2, g.thickness2),
            .gradient => |g| return raster.renderGradient(gpa, width, height, g.from, g.to, g.style),
            .mgradient => |g| return raster.renderMultiGradient(gpa, width, height, g.colors[1..], g.style),
            .tgradient => |g| {
                const image = try raster.makeTiledImage(g.image, width, height);
                errdefer image.release();
                const grad = try raster.renderGradient(gpa, width, height, g.from, g.to, g.style);
                defer grad.release();
                raster.combineImagesWithOpaqueness(image, grad, g.opacity);
                return image;
            },
        }
    }

    /// wDrawBevel: the X-drawn bevel of a solid texture, on RGBA pixels
    /// with packed rows (font.Canvas), for the width x height area at
    /// (x, y).
    pub fn drawBevel(self: *const Texture, pixels: []u8, canvas_width: u32, canvas_height: u32, x: i32, y: i32, width: u32, height: u32, relief: Relief, title_style: TitleStyle) void {
        if (relief == .flat or relief == .sunken) return;
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        const next = title_style == .next;
        const cv = Canvas{ .pixels = pixels, .width = canvas_width, .height = canvas_height, .x = x, .y = y };
        // bottom and right, inner
        const inner = if (next) self.dark else self.dim;
        cv.hline(1, w - 2, h - 2, inner);
        cv.vline(w - 2, 1, h - 2, inner);
        // bottom and right, outer
        const outer = if (next) self.light else self.dark;
        cv.hline(0, w - 1, h - 1, outer);
        cv.vline(w - 1, 0, h - 1, outer);
        // top and left
        const top = if (next) self.dark else self.light;
        cv.hline(0, w - 2, 0, top);
        cv.vline(0, 0, h - 2, top);
        if (relief == .icon) {
            cv.hline(1, w - 2, 1, self.light);
            cv.vline(1, 1, h - 2, self.light);
        }
    }
};

/// Thin X lines (CapButt draws both end points) on an RGBA canvas.
const Canvas = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    x: i32,
    y: i32,

    fn put(self: Canvas, px: i32, py: i32, c: Color) void {
        const ax = px + self.x;
        const ay = py + self.y;
        if (ax < 0 or ay < 0 or ax >= self.width or ay >= self.height) return;
        const o = (@as(usize, @intCast(ay)) * self.width + @as(usize, @intCast(ax))) * 4;
        self.pixels[o..][0..4].* = .{ c.red, c.green, c.blue, 0xff };
    }

    fn hline(self: Canvas, x1: i32, x2: i32, y: i32, c: Color) void {
        var px = @min(x1, x2);
        while (px <= @max(x1, x2)) : (px += 1) self.put(px, y, c);
    }

    fn vline(self: Canvas, x: i32, y1: i32, y2: i32, c: Color) void {
        var py = @min(y1, y2);
        while (py <= @max(y1, y2)) : (py += 1) self.put(x, py, c);
    }
};

/// texture.c's static bevelImage for WREL_MENUENTRY.
fn menuEntryBevel(image: *Image) void {
    const w: i32 = @intCast(image.width);
    const h: i32 = @intCast(image.height);
    var c = Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
    raster.operateLine(image, .add, 1, 0, w - 2, 0, c);
    raster.operateLine(image, .add, 0, 0, 0, h - 1, c);
    c = .{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
    raster.operateLine(image, .subtract, w - 1, 0, w - 1, h - 1, c);
    raster.operateLine(image, .subtract, 1, h - 2, w - 2, h - 2, c);
    raster.drawLine(image, 0, h - 1, w - 1, h - 1, Color.rgb(0, 0, 0));
}

fn style(d: defaults.GradientDirection) raster.GradientStyle {
    return switch (d) {
        .horizontal => .horizontal,
        .vertical => .vertical,
        .diagonal => .diagonal,
    };
}

fn rcolor(c: defaults.RColor) Color {
    return Color.rgb(c.red, c.green, c.blue);
}

/// The pixel XAllocColor gives a 16-bit colour on a 24-bit screen.
fn pixel(c: defaults.Color) Color {
    return Color.rgb(@intCast(c.red >> 8), @intCast(c.green >> 8), @intCast(c.blue >> 8));
}

/// A gradient's background: ((a + b) << 7) allocated, so (a + b) >> 1.
fn mid(a: defaults.RColor, b: defaults.RColor) Color {
    return Color.rgb(
        @intCast((@as(u32, a.red) + b.red) >> 1),
        @intCast((@as(u32, a.green) + b.green) >> 1),
        @intCast((@as(u32, a.blue) + b.blue) >> 1),
    );
}
