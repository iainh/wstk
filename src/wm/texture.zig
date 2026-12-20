//! Textures: Window Maker's texture.c. A texture comes from a parsed
//! defaults value (config/defaults.zig's Texture, which ports
//! parse_texture) and renders into a raster image with a bevel.
//!
//! The X colour allocation is folded in: on a 24-bit TrueColor screen
//! XAllocColor keeps the top 8 bits of each component, so every colour
//! here is the 8-bit pixel value the X server would draw.

const std = @import("std");
const raster = @import("../render/raster.zig");
const font = @import("../render/font.zig");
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
        return self.renderAt(gpa, width, height, relief, 1);
    }

    /// `render` of a `width` x `height` logical area for an output at
    /// `scale`: an image of its device pixels, its gradients drawn at
    /// that size, its pictures as big as at scale 1 and resampled, and
    /// its bevel lines a hairline thick.
    pub fn renderAt(self: *const Texture, gpa: Allocator, width: u32, height: u32, relief: Relief, scale: f32) !*Image {
        return self.renderDevice(gpa, devSize(width, scale), devSize(height, scale), relief, scale);
    }

    /// Like `renderAt`, `dw` x `dh` device pixels: the size a canvas
    /// placed inside a surface (`Canvas.base_x`) is at a fractional scale.
    pub fn renderDevice(self: *const Texture, gpa: Allocator, dw: u32, dh: u32, relief: Relief, scale: f32) !*Image {
        const image = self.renderPlain(gpa, dw, dh, scale) catch |err| switch (err) {
            error.InvalidSize => return err,
            else => blk: {
                const img = try Image.create(gpa, dw, dh, false);
                raster.clearImage(img, Color.rgb(190, 190, 190));
                break :blk img;
            },
        };
        const t = hairline(scale);
        switch (relief) {
            .icon => raster.bevelImageThick(image, .raised3, t),
            .raised => raster.bevelImageThick(image, .raised2, t),
            .sunken, .flat => {},
            .menu_entry => menuEntryBevel(image, t),
        }
        return image;
    }

    /// `width` x `height` device pixels; pictures are scaled by `scale`
    /// first, so a tile keeps its logical size.
    fn renderPlain(self: *const Texture, gpa: Allocator, width: u32, height: u32, scale: f32) raster.Error!*Image {
        switch (self.kind) {
            .solid => {
                const image = try Image.create(gpa, width, height, false);
                raster.clearImage(image, self.normal);
                return image;
            },
            .pixmap => |p| {
                if (p.mode == .scale) return if (scale == 1) raster.scaleImage(p.image, width, height) else raster.smoothScaleImage(p.image, width, height, .mitchell);
                const pic = try scaledPicture(p.image, scale);
                defer pic.release();
                return switch (p.mode) {
                    .tile => raster.makeTiledImage(pic, width, height),
                    .center => raster.makeCenteredImage(pic, width, height, self.normal),
                    .scale => unreachable,
                };
            },
            .igradient => |g| return raster.renderInterwovenGradient(gpa, width, height, g.colors1, g.thickness1, g.colors2, g.thickness2),
            .gradient => |g| return raster.renderGradient(gpa, width, height, g.from, g.to, g.style),
            .mgradient => |g| return raster.renderMultiGradient(gpa, width, height, g.colors[1..], g.style),
            .tgradient => |g| {
                const pic = try scaledPicture(g.image, scale);
                defer pic.release();
                const image = try raster.makeTiledImage(pic, width, height);
                errdefer image.release();
                const grad = try raster.renderGradient(gpa, width, height, g.from, g.to, g.style);
                defer grad.release();
                raster.combineImagesWithOpaqueness(image, grad, g.opacity);
                return image;
            },
        }
    }

    /// wDrawBevel: the X-drawn bevel of a solid texture, on `cv` around
    /// the logical rectangle `r`, its lines a hairline thick and in
    /// place counted from `r`'s edges.
    pub fn drawBevel(self: *const Texture, cv: font.Canvas, r: font.Rect, relief: Relief, title_style: TitleStyle) void {
        if (relief == .flat or relief == .sunken) return;
        if (r.w <= 0 or r.h <= 0) return;
        const d = cv.deviceRect(r);
        const t = cv.hairline();
        const next = title_style == .next;
        const fill = struct {
            fn f(c: font.Canvas, x0: i32, y0: i32, x1: i32, y1: i32, col: Color) void {
                c.fillDevice(x0, y0, x1, y1, .{ .r = col.red, .g = col.green, .b = col.blue });
            }
        }.f;
        // bottom and right, inner
        const inner = if (next) self.dark else self.dim;
        fill(cv, d.x0 + t, d.y1 - 2 * t, d.x1 - t, d.y1 - t, inner);
        fill(cv, d.x1 - 2 * t, d.y0 + t, d.x1 - t, d.y1 - t, inner);
        // bottom and right, outer
        const outer = if (next) self.light else self.dark;
        fill(cv, d.x0, d.y1 - t, d.x1, d.y1, outer);
        fill(cv, d.x1 - t, d.y0, d.x1, d.y1, outer);
        // top and left
        const top = if (next) self.dark else self.light;
        fill(cv, d.x0, d.y0, d.x1 - t, d.y0 + t, top);
        fill(cv, d.x0, d.y0, d.x0 + t, d.y1 - t, top);
        if (relief == .icon) {
            fill(cv, d.x0 + t, d.y0 + t, d.x1 - t, d.y0 + 2 * t, self.light);
            fill(cv, d.x0 + t, d.y0 + t, d.x0 + 2 * t, d.y1 - t, self.light);
        }
    }
};

fn devSize(v: u32, scale: f32) u32 {
    if (scale == 1) return v;
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale))));
}

/// How many device pixels a one-pixel line is at `scale`, as
/// `font.Canvas.hairline` makes it.
fn hairline(scale: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(@floor(scale))));
}

/// `img` resampled to `scale` times its size; at scale 1 another
/// reference to it.
fn scaledPicture(img: *Image, scale: f32) raster.Error!*Image {
    if (scale == 1) return img.retain();
    return raster.smoothScaleImage(img, devSize(img.width, scale), devSize(img.height, scale), .mitchell);
}

/// texture.c's static bevelImage for WREL_MENUENTRY.
fn menuEntryBevel(image: *Image, t: i32) void {
    const w: i32 = @intCast(image.width);
    const h: i32 = @intCast(image.height);
    const band = struct {
        fn f(img: *Image, op: raster.PixelOperation, x0: i32, y0: i32, x1: i32, y1: i32, col: Color) void {
            if (x1 <= x0 or y1 <= y0) return;
            raster.operateRectangle(img, op, x0, y0, x1 - 1, y1 - 1, col);
        }
    }.f;
    var c = Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
    band(image, .add, t, 0, w - t, t, c);
    band(image, .add, 0, 0, t, h, c);
    c = .{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
    band(image, .subtract, w - t, 0, w, h, c);
    band(image, .subtract, t, h - 2 * t, w - t, h - t, c);
    band(image, .normal, 0, h - t, w, h, Color.rgb(0, 0, 0));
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
