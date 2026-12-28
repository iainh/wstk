//! Xft-compatible text rendering.
//!
//! A port of what Window Maker's text goes through: libXft 2.3.9 (font
//! matching, glyph loading, extents) and the X server's XRender glyph
//! compositing in pixman, plus WINGs' WMFont name handling. HarfBuzz
//! positions proportional text before FreeType rasterizes its outlines.
//!
//! Not thread-safe: a Library and its fonts belong to one thread.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
pub const Rgb = @import("Color.zig");
pub const Rect = @import("Rect.zig");
pub const Point = @import("Point.zig");
const raster_image = @import("raster/image.zig");
const Image = raster_image.Image;
const ImageCache = @import("raster/cache.zig");
const raster_scale = @import("raster/scale.zig");
const Tiles = @import("Tiles.zig");

/// A plain RGBA image that text is drawn onto: 4 bytes per pixel (R, G, B,
/// A), rows packed. Colour values are premultiplied, as in an a8r8g8b8 X
/// picture; an opaque canvas behaves exactly like an X window.
pub const Canvas = struct {
    /// The size in device pixels.
    width: u32,
    height: u32,
    pixels: []u8,
    /// Device pixels per logical pixel. Painters lay out in logical
    /// pixels; `dev` turns a logical coordinate into a device one, and
    /// everything drawn on the canvas, text with the font at this scale,
    /// lands straight at device pixels.
    scale: f32 = 1,
    /// When set, text and lines are drawn only inside it (logical, like the window
    /// an X client draws into clips it).
    clip: ?Clip = null,
    /// Where this canvas's (0, 0) lies on the pixels, in logical pixels:
    /// a view's corner (see `view`). What is drawn on the canvas is moved
    /// by it, and `clip` is in its coordinates.
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    /// A view's rectangle on the pixels, in logical pixels from the
    /// pixels' corner: pixels set one at a time (WINGs' fills and lines)
    /// stay inside it, as text and lines stay inside `clip`.
    area: ?Clip = null,
    /// Where `image` keeps the images it scales, from one paint to the
    /// next; without it each is scaled again every time it is drawn.
    images: ?*ImageCache = null,
    /// Where the pixels' corner lies in the surface they are shown on, in
    /// logical pixels. Device coordinates are rounded from the surface's
    /// corner, as a compositor places the pixels, so pixels painted for
    /// one part of a surface meet the parts beside them at a fractional
    /// scale (see `devX`).
    base_x: i32 = 0,
    base_y: i32 = 0,
    /// When set, what is drawn is noted there, and drawn only in its
    /// parts, or nowhere while it is recording.
    tiles: ?*Tiles = null,
    /// The part being drawn, in device pixels.
    part: ?Clip = null,

    pub const Clip = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

    /// A direction on the screen: what a gradient runs along, which way a
    /// scroller or a box lays out.
    pub const Axis = enum {
        horizontal,
        vertical,

        /// The other axis.
        pub fn cross(a: Axis) Axis {
            return if (a == .horizontal) .vertical else .horizontal;
        }
    };

    /// The part of the canvas at `r`, as a canvas of its own: its (0, 0)
    /// is `r`'s corner, and nothing drawn on it leaves `r`. It shares the
    /// pixels, so drawing on it needs no copy.
    pub fn view(cv: Canvas, r: Rect) Canvas {
        const x = r.x;
        const y = r.y;
        const w = r.w;
        const h = r.h;
        var v = cv;
        v.origin_x += x;
        v.origin_y += y;
        const on: Clip = .{ .x0 = v.origin_x, .y0 = v.origin_y, .x1 = v.origin_x + w, .y1 = v.origin_y + h };
        v.area = if (cv.area) |a| .{ .x0 = @max(a.x0, on.x0), .y0 = @max(a.y0, on.y0), .x1 = @min(a.x1, on.x1), .y1 = @min(a.y1, on.y1) } else on;
        if (cv.clip) |k| v.clip = .{ .x0 = k.x0 - x, .y0 = k.y0 - y, .x1 = k.x1 - x, .y1 = k.y1 - y };
        return v.clipped(0, 0, w, h);
    }

    /// The canvas drawing only inside `r`, in the same coordinates: its
    /// pixels, text and pictures all stop at `r`'s edges, as a scrolled
    /// view's contents do.
    pub fn within(cv: Canvas, r: Rect) Canvas {
        var v = cv;
        const on: Clip = .{ .x0 = cv.origin_x + r.x, .y0 = cv.origin_y + r.y, .x1 = cv.origin_x + r.x + r.w, .y1 = cv.origin_y + r.y + r.h };
        v.area = if (cv.area) |a| .{ .x0 = @max(a.x0, on.x0), .y0 = @max(a.y0, on.y0), .x1 = @min(a.x1, on.x1), .y1 = @min(a.y1, on.y1) } else on;
        return v.clipped(r.x, r.y, r.x + r.w, r.y + r.h);
    }

    fn originF(cv: Canvas) [2]f32 {
        return .{ @floatFromInt(cv.origin_x), @floatFromInt(cv.origin_y) };
    }

    /// Whether the canvas is a view whose (0, 0) is not the pixels'.
    fn moved(cv: Canvas) bool {
        return cv.origin_x != 0 or cv.origin_y != 0;
    }

    /// The canvas with its (0, 0) at the pixels' corner: what is drawn on
    /// `cv` at (x, y) is drawn on it at (x + origin_x, y + origin_y).
    fn absolute(cv: Canvas) Canvas {
        var a = cv;
        a.origin_x = 0;
        a.origin_y = 0;
        if (cv.clip) |k| a.clip = .{ .x0 = k.x0 + cv.origin_x, .y0 = k.y0 + cv.origin_y, .x1 = k.x1 + cv.origin_x, .y1 = k.y1 + cv.origin_y };
        return a;
    }

    /// A logical length in device pixels.
    pub fn dev(cv: Canvas, v: i32) i32 {
        if (cv.scale == 1) return v;
        return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * cv.scale));
    }

    /// The device column logical x (from the pixels' corner) starts on:
    /// rounded from the surface's corner (`base_x`), so the canvas is
    /// `devX(w)` pixels wide where a compositor shows w logical pixels.
    pub fn devX(cv: Canvas, v: i32) i32 {
        return devFrom(cv.base_x, v, cv.scale);
    }

    /// The device row logical y starts on, as `devX`.
    pub fn devY(cv: Canvas, v: i32) i32 {
        return devFrom(cv.base_y, v, cv.scale);
    }

    /// Device pixels from `base` to `base + v`, each end rounded.
    pub fn devFrom(base: i32, v: i32, scale: f32) i32 {
        if (scale == 1) return v;
        const a: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(base + v)) * scale));
        const b: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(base)) * scale));
        return a - b;
    }

    /// Where logical x lies in device pixels, unrounded, as `devX`
    /// rounds it.
    fn fdevX(cv: Canvas, v: f32) f32 {
        return v * cv.scale + shift(cv.base_x, cv.scale);
    }

    fn fdevY(cv: Canvas, v: f32) f32 {
        return v * cv.scale + shift(cv.base_y, cv.scale);
    }

    fn shift(base: i32, scale: f32) f32 {
        const b = @as(f32, @floatFromInt(base)) * scale;
        return b - @round(b);
    }

    /// The device pixels text and lines may be drawn on: the canvas, within the clip.
    fn bounds(cv: Canvas) Clip {
        var b: Clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(cv.width), .y1 = @intCast(cv.height) };
        if (cv.clip) |k| {
            b.x0 = @max(b.x0, cv.devX(k.x0));
            b.y0 = @max(b.y0, cv.devY(k.y0));
            b.x1 = @min(b.x1, cv.devX(k.x1));
            b.y1 = @min(b.y1, cv.devY(k.y1));
        }
        return cv.inPart(b);
    }

    fn inPart(cv: Canvas, b: Clip) Clip {
        const p = cv.part orelse return b;
        return .{ .x0 = @max(b.x0, p.x0), .y0 = @max(b.y0, p.y0), .x1 = @min(b.x1, p.x1), .y1 = @min(b.y1, p.y1) };
    }

    /// Whether what is drawn now is only recorded, so the pixels, which
    /// are not there, are neither read nor set.
    pub fn recording(cv: Canvas) bool {
        return if (cv.tiles) |t| t.recording else false;
    }

    /// For a drawing on the device pixels of `area`, called before it sets
    /// any: false when the canvas has no tiles, and the caller draws. Else
    /// it is noted, as `key` beside its `name`, and drawn by calling `draw`
    /// again for each part it touches.
    fn tiled(cv: Canvas, comptime name: []const u8, area: Clip, key: anytype, comptime draw: anytype, args: anytype) bool {
        const t = cv.tiles orelse return false;
        if (area.x0 >= area.x1 or area.y0 >= area.y1) return true;
        t.note(area, .{ comptime std.hash.Wyhash.hash(0, name), key });
        if (t.recording) return true;
        var one = cv;
        one.tiles = null;
        for (t.parts.items) |p| {
            if (p.x0 >= area.x1 or p.y0 >= area.y1 or p.x1 <= area.x0 or p.y1 <= area.y0) continue;
            one.part = p;
            @call(.auto, draw, .{one} ++ args);
        }
        return true;
    }

    /// How a line ends: a half circle, or a square reaching half the
    /// line's width past its end point.
    pub const Cap = enum { round, square };

    /// An antialiased line `width` logical pixels wide between logical
    /// points (a pixel's centre is at +0.5), drawn at device pixels.
    /// Painters keep their pixel art at scale 1 and draw this one on a
    /// scaled canvas.
    pub fn line(cv: Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, cap: Cap, rgb: Rgb) void {
        if (cv.moved()) {
            const o = cv.originF();
            return cv.absolute().line(x0 + o[0], y0 + o[1], x1 + o[0], y1 + o[1], width, cap, rgb);
        }
        const s = cv.scale;
        const ax = cv.fdevX(x0);
        const ay = cv.fdevY(y0);
        const dx = cv.fdevX(x1) - ax;
        const dy = cv.fdevY(y1) - ay;
        const len2 = dx * dx + dy * dy;
        const r = width * s / 2;
        const b = cv.bounds();
        const px0: i32 = @max(b.x0, @as(i32, @intFromFloat(@floor(@min(ax, ax + dx) - r - 1))));
        const py0: i32 = @max(b.y0, @as(i32, @intFromFloat(@floor(@min(ay, ay + dy) - r - 1))));
        const px1: i32 = @min(b.x1, @as(i32, @intFromFloat(@ceil(@max(ax, ax + dx) + r + 1))));
        const py1: i32 = @min(b.y1, @as(i32, @intFromFloat(@ceil(@max(ay, ay + dy) + r + 1))));
        const src = [4]u8{ rgb.r, rgb.g, rgb.b, 0xff };
        if (cv.tiled("line", .{ .x0 = px0, .y0 = py0, .x1 = px1, .y1 = py1 }, .{ x0, y0, x1, y1, width, cap, rgb }, line, .{ x0, y0, x1, y1, width, cap, rgb })) return;
        var py = py0;
        while (py < py1) : (py += 1) {
            var px = px0;
            while (px < px1) : (px += 1) {
                // Coverage from the pixel centre's distance to the line.
                const cx = @as(f32, @floatFromInt(px)) + 0.5 - ax;
                const cy = @as(f32, @floatFromInt(py)) + 0.5 - ay;
                const a = switch (cap) {
                    .round => blk: {
                        const t = if (len2 == 0) 0 else std.math.clamp((cx * dx + cy * dy) / len2, 0, 1);
                        const ex = cx - t * dx;
                        const ey = cy - t * dy;
                        break :blk std.math.clamp(r + 0.5 - @sqrt(ex * ex + ey * ey), 0, 1);
                    },
                    // Inside a rectangle around the segment, r past
                    // each side and each end.
                    .square => blk: {
                        const len = @sqrt(len2);
                        const ux = if (len == 0) 1 else dx / len;
                        const uy = if (len == 0) 0 else dy / len;
                        const along = @abs(cx * ux + cy * uy - len / 2);
                        const across = @abs(cy * ux - cx * uy);
                        break :blk std.math.clamp(@min(r + 0.5 - across, len / 2 + r + 0.5 - along), 0, 1);
                    },
                };
                if (a == 0) continue;
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                over(cv.pixels[off..][0..4], src, @splat(@intFromFloat(@round(a * 255))));
            }
        }
    }

    /// An antialiased filled triangle with corners at logical points (a
    /// pixel's centre is at +0.5), drawn at device pixels, as `line` is.
    pub fn triangle(cv: Canvas, p: [3][2]f32, rgb: Rgb) void {
        if (cv.moved()) {
            const o = cv.originF();
            var q = p;
            for (&q) |*v| v.* = .{ v[0] + o[0], v[1] + o[1] };
            return cv.absolute().triangle(q, rgb);
        }
        var d: [3][2]f32 = undefined;
        for (p, 0..) |v, i| d[i] = .{ cv.fdevX(v[0]), cv.fdevY(v[1]) };
        // Corners in clockwise order on screen (y down), so every edge
        // has the inside on its right.
        const area = (d[1][0] - d[0][0]) * (d[2][1] - d[0][1]) - (d[1][1] - d[0][1]) * (d[2][0] - d[0][0]);
        if (area == 0) return;
        if (area < 0) std.mem.swap([2]f32, &d[1], &d[2]);
        const b = cv.bounds();
        const px0: i32 = @max(b.x0, @as(i32, @intFromFloat(@floor(@min(d[0][0], @min(d[1][0], d[2][0]))))) - 1);
        const py0: i32 = @max(b.y0, @as(i32, @intFromFloat(@floor(@min(d[0][1], @min(d[1][1], d[2][1]))))) - 1);
        const px1: i32 = @min(b.x1, @as(i32, @intFromFloat(@ceil(@max(d[0][0], @max(d[1][0], d[2][0]))))) + 1);
        const py1: i32 = @min(b.y1, @as(i32, @intFromFloat(@ceil(@max(d[0][1], @max(d[1][1], d[2][1]))))) + 1);
        const src = [4]u8{ rgb.r, rgb.g, rgb.b, 0xff };
        if (cv.tiled("triangle", .{ .x0 = px0, .y0 = py0, .x1 = px1, .y1 = py1 }, .{ p, rgb }, triangle, .{ p, rgb })) return;
        var py = py0;
        while (py < py1) : (py += 1) {
            var px = px0;
            while (px < px1) : (px += 1) {
                // Coverage from the pixel centre's distance outside the
                // nearest edge.
                const cx = @as(f32, @floatFromInt(px)) + 0.5;
                const cy = @as(f32, @floatFromInt(py)) + 0.5;
                var out: f32 = -std.math.inf(f32);
                for (0..3) |i| {
                    const a = d[i];
                    const e = d[(i + 1) % 3];
                    const ex = e[0] - a[0];
                    const ey = e[1] - a[1];
                    const len = @sqrt(ex * ex + ey * ey);
                    if (len == 0) continue;
                    out = @max(out, ((cx - a[0]) * ey - (cy - a[1]) * ex) / len);
                }
                const cov = std.math.clamp(0.5 - out, 0, 1);
                if (cov == 0) continue;
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                over(cv.pixels[off..][0..4], src, @splat(@intFromFloat(@round(cov * 255))));
            }
        }
    }

    /// A colour that runs diagonally: rgb0 where x + y <= s0, rgb1 where
    /// x + y >= s1 (logical coordinates), blended between. One colour
    /// when s1 <= s0.
    pub const Ramp = struct {
        rgb0: Rgb,
        rgb1: Rgb,
        s0: f32 = 0,
        s1: f32 = 0,

        pub fn flat(rgb: Rgb) Ramp {
            return .{ .rgb0 = rgb, .rgb1 = rgb };
        }

        fn at(r: Ramp, s: f32) Rgb {
            if (r.s1 <= r.s0) return r.rgb0;
            const t = std.math.clamp((s - r.s0) / (r.s1 - r.s0), 0, 1);
            const f = struct {
                fn ch(a: u8, b: u8, k: f32) u8 {
                    return @intFromFloat(@round(@as(f32, @floatFromInt(a)) * (1 - k) + @as(f32, @floatFromInt(b)) * k));
                }
            };
            return .{ .r = f.ch(r.rgb0.r, r.rgb1.r, t), .g = f.ch(r.rgb0.g, r.rgb1.g, t), .b = f.ch(r.rgb0.b, r.rgb1.b, t) };
        }
    };

    /// The logical rectangle from (x0, y0) to (x1, y1), filled with `ramp`
    /// and antialiased where its edges cross device pixels, drawn at
    /// device pixels as `line` is.
    pub fn rect(cv: Canvas, x0: f32, y0: f32, x1: f32, y1: f32, ramp: Ramp) void {
        if (cv.moved()) {
            const o = cv.originF();
            var r = ramp;
            r.s0 += o[0] + o[1];
            r.s1 += o[0] + o[1];
            return cv.absolute().rect(x0 + o[0], y0 + o[1], x1 + o[0], y1 + o[1], r);
        }
        const s = cv.scale;
        const dx0 = cv.fdevX(x0);
        const dy0 = cv.fdevY(y0);
        const dx1 = cv.fdevX(x1);
        const dy1 = cv.fdevY(y1);
        // A device pixel's logical position, for the ramp.
        const back = shift(cv.base_x, s) + shift(cv.base_y, s);
        const b = cv.bounds();
        const px0: i32 = @max(b.x0, @as(i32, @intFromFloat(@floor(dx0))));
        const py0: i32 = @max(b.y0, @as(i32, @intFromFloat(@floor(dy0))));
        const px1: i32 = @min(b.x1, @as(i32, @intFromFloat(@ceil(dx1))));
        const py1: i32 = @min(b.y1, @as(i32, @intFromFloat(@ceil(dy1))));
        if (cv.tiled("rect", .{ .x0 = px0, .y0 = py0, .x1 = px1, .y1 = py1 }, .{ x0, y0, x1, y1, ramp }, rect, .{ x0, y0, x1, y1, ramp })) return;
        var py = py0;
        while (py < py1) : (py += 1) {
            const fy: f32 = @floatFromInt(py);
            const cov_y = @min(fy + 1, dy1) - @max(fy, dy0);
            var px = px0;
            while (px < px1) : (px += 1) {
                const fx: f32 = @floatFromInt(px);
                const a = cov_y * (@min(fx + 1, dx1) - @max(fx, dx0));
                if (a <= 0) continue;
                const rgb = ramp.at((fx + fy + 1 - back) / s);
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                over(cv.pixels[off..][0..4], .{ rgb.r, rgb.g, rgb.b, 0xff }, @splat(@intFromFloat(@round(@min(a, 1) * 255))));
            }
        }
    }

    /// How `box` paints: a fill that may be see-through, and an edge
    /// along the inside, both following the rounded corners.
    pub const Box = struct {
        /// The corners' radius, in logical pixels.
        radius: f32 = 0,
        fill: Rgb,
        /// When set, the fill runs from `fill` at the box's top to this
        /// at its bottom, blended at each device pixel.
        fill_bottom: ?Rgb = null,
        /// How much the fill covers what is under it, 0 to 255.
        fill_alpha: u8 = 0xff,
        edge: Rgb,
        /// The edge's width in logical pixels; 0 for none.
        edge_width: f32 = 1,
    };

    /// The logical rectangle from (x0, y0) to (x1, y1) with rounded
    /// corners, antialiased and drawn at device pixels as `line` is.
    pub fn box(cv: Canvas, x0: f32, y0: f32, x1: f32, y1: f32, o: Box) void {
        if (cv.moved()) {
            const p = cv.originF();
            return cv.absolute().box(x0 + p[0], y0 + p[1], x1 + p[0], y1 + p[1], o);
        }
        if (x1 <= x0 or y1 <= y0) return;
        const s = cv.scale;
        const hx = (x1 - x0) * s / 2;
        const hy = (y1 - y0) * s / 2;
        const cx = (cv.fdevX(x0) + cv.fdevX(x1)) / 2;
        const cy = (cv.fdevY(y0) + cv.fdevY(y1)) / 2;
        const r = std.math.clamp(o.radius * s, 0, @min(hx, hy));
        const ew = o.edge_width * s;
        const b = cv.bounds();
        const px0: i32 = @max(b.x0, @as(i32, @intFromFloat(@floor(cv.fdevX(x0)))));
        const py0: i32 = @max(b.y0, @as(i32, @intFromFloat(@floor(cv.fdevY(y0)))));
        const px1: i32 = @min(b.x1, @as(i32, @intFromFloat(@ceil(cv.fdevX(x1)))));
        const py1: i32 = @min(b.y1, @as(i32, @intFromFloat(@ceil(cv.fdevY(y1)))));
        var fill_px = [4]u8{ o.fill.r, o.fill.g, o.fill.b, 0xff };
        const edge_px = [4]u8{ o.edge.r, o.edge.g, o.edge.b, 0xff };
        const ramp: Ramp = .{ .rgb0 = o.fill, .rgb1 = o.fill_bottom orelse o.fill, .s0 = cy - hy, .s1 = cy + hy };
        if (cv.tiled("box", .{ .x0 = px0, .y0 = py0, .x1 = px1, .y1 = py1 }, .{ x0, y0, x1, y1, o }, box, .{ x0, y0, x1, y1, o })) return;
        // Beyond both rounded ends and the side strokes, coverage depends
        // only on y. Leave a pixel for antialiasing at each end.
        const inset = @min(hx, @max(r, ew) + 1);
        const left = @max(px0, @as(i32, @intFromFloat(@ceil(cx - hx + inset))));
        const right = @min(px1, @as(i32, @intFromFloat(@floor(cx + hx - inset))));
        var py = py0;
        while (py < py1) : (py += 1) {
            if (o.fill_bottom != null) {
                const f = ramp.at(@as(f32, @floatFromInt(py)) + 0.5);
                fill_px = .{ f.r, f.g, f.b, 0xff };
            }
            const qy = @abs(@as(f32, @floatFromInt(py)) + 0.5 - cy) - (hy - r);
            var px = px0;
            while (px < px1) {
                const start = px;
                px = if (px == left and left < right) right else px + 1;
                // The pixel centre's distance outside the rounded
                // rectangle, negative inside it.
                const qx = @abs(@as(f32, @floatFromInt(start)) + 0.5 - cx) - (hx - r);
                const ox = @max(qx, 0);
                const oy = @max(qy, 0);
                const d = @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) - r;
                const outer = std.math.clamp(0.5 - d, 0, 1);
                if (outer == 0) continue;
                const inner = std.math.clamp(0.5 - (d + ew), 0, 1);
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(start))) * 4;
                const span = cv.pixels[off..][0..@intCast((px - start) * 4)];
                if (o.fill_alpha > 0 and inner > 0) blendSpan(span, fill_px, @intFromFloat(@round(inner * @as(f32, @floatFromInt(o.fill_alpha)))));
                if (outer > inner) blendSpan(span, edge_px, @intFromFloat(@round((outer - inner) * 255)));
            }
        }
    }

    fn blendSpan(dst: []u8, colour: [4]u8, alpha: u8) void {
        if (alpha == 0) return;
        if (dst.len == 4) return over(dst[0..4], colour, @splat(alpha));
        if (alpha == 255) return @memset(std.mem.bytesAsSlice(u32, dst), @bitCast(colour));
        const src: @Vector(64, u8) = @bitCast(@as([16][4]u8, @splat(colour)));
        var i: usize = 0;
        while (i + 64 <= dst.len) : (i += 64) overMasked(64, dst[i..][0..64], src, 255, @splat(alpha));
        while (i < dst.len) : (i += 4) over(dst[i..][0..4], colour, @splat(alpha));
    }

    /// How `corner` rounds a box's corner.
    pub const Corner = struct {
        /// The radius, in logical pixels.
        radius: f32,
        /// The box's outline, one logical pixel wide.
        edge: Rgb,
        /// What shows outside the curve, from `keepCorner` before the box
        /// was drawn, with a radius no smaller than this one.
        under: *const Kept,
    };

    /// The pixels under a box's corner, before the box is drawn.
    pub const Kept = struct {
        /// The device pixels kept, as many as a radius of 3 takes at a
        /// scale of 5; past them the nearest one stands in.
        const max = 16;

        x: i32 = 0,
        y: i32 = 0,
        px: [max * max][3]u8 = @splat(@splat(0)),

        fn at(k: *const Kept, x: i32, y: i32) *const [3]u8 {
            const i: usize = @intCast(std.math.clamp(x - k.x, 0, max - 1));
            const j: usize = @intCast(std.math.clamp(y - k.y, 0, max - 1));
            return &k.px[j * max + i];
        }
    };

    /// The device pixels in the square `radius` across at a box's corner,
    /// placed as `corner` places it.
    fn cornerBounds(cv: Canvas, x: f32, y: f32, sx: f32, sy: f32, radius: f32) Clip {
        const cx = cv.fdevX(x + sx * radius);
        const cy = cv.fdevY(y + sy * radius);
        const b = cv.bounds();
        return .{
            .x0 = @max(b.x0, @as(i32, @intFromFloat(@floor(@min(cv.fdevX(x), cx))))),
            .y0 = @max(b.y0, @as(i32, @intFromFloat(@floor(@min(cv.fdevY(y), cy))))),
            .x1 = @min(b.x1, @as(i32, @intFromFloat(@ceil(@max(cv.fdevX(x), cx))))),
            .y1 = @min(b.y1, @as(i32, @intFromFloat(@ceil(@max(cv.fdevY(y), cy))))),
        };
    }

    /// Keeps what is under the corner of a box about to be drawn, for
    /// `corner` to show again outside the curve.
    pub fn keepCorner(cv: Canvas, x: f32, y: f32, sx: f32, sy: f32, radius: f32) Kept {
        if (cv.moved()) {
            const p = cv.originF();
            return cv.absolute().keepCorner(x + p[0], y + p[1], sx, sy, radius);
        }
        if (cv.recording()) return .{};
        const b = cv.cornerBounds(x, y, sx, sy, radius);
        var k: Kept = .{ .x = b.x0, .y = b.y0 };
        var py = b.y0;
        while (py < @min(b.y1, b.y0 + Kept.max)) : (py += 1) {
            var px = b.x0;
            while (px < @min(b.x1, b.x0 + Kept.max)) : (px += 1) {
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                k.px[@intCast((py - b.y0) * Kept.max + px - b.x0)] = cv.pixels[off..][0..3].*;
            }
        }
        return k;
    }

    /// Rounds the corner of a box drawn with square corners: (x, y) is
    /// the box's outer corner in logical pixels and (sx, sy), each 1 or
    /// -1, the direction into the box. In the square `o.radius` across
    /// there, `o.under` shows outside the curve, `o.edge` along it, and
    /// what is already drawn inside it; antialiased and drawn at device
    /// pixels as `line` is.
    pub fn corner(cv: Canvas, x: f32, y: f32, sx: f32, sy: f32, o: Corner) void {
        if (cv.moved()) {
            const p = cv.originF();
            return cv.absolute().corner(x + p[0], y + p[1], sx, sy, o);
        }
        const s = cv.scale;
        const r = o.radius * s;
        if (r <= 0) return;
        // The curve's centre, in device pixels.
        const cx = cv.fdevX(x + sx * o.radius);
        const cy = cv.fdevY(y + sy * o.radius);
        const b = cv.cornerBounds(x, y, sx, sy, o.radius);
        if (cv.tiled("corner", b, .{ x, y, sx, sy, o }, corner, .{ x, y, sx, sy, o })) return;
        var py = b.y0;
        while (py < b.y1) : (py += 1) {
            const dy = @as(f32, @floatFromInt(py)) + 0.5 - cy;
            var px = b.x0;
            while (px < b.x1) : (px += 1) {
                const dx = @as(f32, @floatFromInt(px)) + 0.5 - cx;
                const d = @sqrt(dx * dx + dy * dy);
                // How much of the pixel is inside the curve, and inside
                // its edge.
                const outer = std.math.clamp(r + 0.5 - d, 0, 1);
                const inner = std.math.clamp(r - s + 0.5 - d, 0, 1);
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                const dst = cv.pixels[off..][0..4];
                const old: [3]u8 = .{ dst[0], dst[1], dst[2] };
                const edge: [3]u8 = .{ o.edge.r, o.edge.g, o.edge.b };
                const under = o.under.at(px, py);
                for (0..3) |i| {
                    const v = @as(f32, @floatFromInt(old[i])) * inner +
                        @as(f32, @floatFromInt(edge[i])) * (outer - inner) +
                        @as(f32, @floatFromInt(under[i])) * (1 - outer);
                    dst[i] = @intFromFloat(@round(std.math.clamp(v, 0, 255)));
                }
                dst[3] = 0xff;
            }
        }
    }

    /// The canvas with text and lines clipped to the logical rectangle as well.
    pub fn clipped(cv: Canvas, x0: i32, y0: i32, x1: i32, y1: i32) Canvas {
        var r = cv;
        r.clip = if (cv.clip) |k|
            .{ .x0 = @max(k.x0, x0), .y0 = @max(k.y0, y0), .x1 = @min(k.x1, x1), .y1 = @min(k.y1, y1) }
        else
            .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
        return r;
    }

    // ---- pixel art: laid out in logical pixels, set at device pixels ----
    //
    // A logical rectangle covers the device pixels from dev(x) to
    // dev(x + w), so rectangles side by side meet without a gap or an
    // overlap at any scale. A rectangle one logical pixel thin is a line:
    // it is `hairline` device pixels thick wherever it falls, so a
    // border is as thick on every side at a fractional scale.

    /// The pixels the canvas may set, in device pixels from the pixels'
    /// corner: all of them, or a view's area.
    fn drawable(cv: Canvas) Clip {
        var b: Clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(cv.width), .y1 = @intCast(cv.height) };
        if (cv.area) |a| b = .{ .x0 = @max(b.x0, cv.devX(a.x0)), .y0 = @max(b.y0, cv.devY(a.y0)), .x1 = @min(b.x1, cv.devX(a.x1)), .y1 = @min(b.y1, cv.devY(a.y1)) };
        return cv.inPart(b);
    }

    /// How many device pixels thick a one-pixel line is: as many as fit
    /// in every logical pixel, so it never spills into the next one.
    pub fn hairline(cv: Canvas) i32 {
        return @max(1, @as(i32, @intFromFloat(@floor(cv.scale))));
    }

    /// The device pixels from (x0, y0) to (x1, y1), counted from the
    /// pixels' corner, set to `col`, within the drawable pixels.
    pub fn fillDevice(cv: Canvas, x0_: i32, y0_: i32, x1_: i32, y1_: i32, col: Rgb) void {
        // Clipped once, then the first row is set and copied to the
        // rest: a window's background is millions of pixels.
        const b = cv.drawable();
        const x0 = @max(x0_, b.x0);
        const x1 = @min(x1_, b.x1);
        const y0 = @max(y0_, b.y0);
        const y1 = @min(y1_, b.y1);
        if (x0 >= x1 or y0 >= y1) return;
        if (cv.tiled("fill", .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, col, fillDevice, .{ x0, y0, x1, y1, col })) return;
        const n: usize = @intCast(x1 - x0);
        const first = (@as(usize, @intCast(y0)) * cv.width + @as(usize, @intCast(x0))) * 4;
        raster_image.fillPixels(cv.pixels[first..][0 .. n * 4], .rgba, .rgb(col.r, col.g, col.b));
        cv.repeatRow(first, n, y1 - y0);
    }

    fn repeatRow(cv: Canvas, first: usize, n: usize, height: i32) void {
        const stride: usize = cv.width * 4;
        const row = cv.pixels[first..][0 .. n * 4];
        var o = first + stride;
        var y: i32 = 1;
        while (y < height) : (y += 1) {
            @memcpy(cv.pixels[o..][0 .. n * 4], row);
            o += stride;
        }
    }

    /// `r` (logical, in the canvas's coordinates) in device pixels from
    /// the pixels' corner, a one-pixel side as a hairline.
    pub fn deviceRect(cv: Canvas, r: Rect) Clip {
        const x0 = cv.devX(r.x + cv.origin_x);
        const y0 = cv.devY(r.y + cv.origin_y);
        return .{
            .x0 = x0,
            .y0 = y0,
            .x1 = if (r.w == 1) x0 + cv.hairline() else cv.devX(r.x + r.w + cv.origin_x),
            .y1 = if (r.h == 1) y0 + cv.hairline() else cv.devY(r.y + r.h + cv.origin_y),
        };
    }

    /// Where logical pixel `p` starts in `pixels`, or null when the
    /// canvas may not set it.
    fn offset(cv: Canvas, p: Point) ?usize {
        const b = cv.drawable();
        const px = cv.devX(p.x + cv.origin_x);
        const py = cv.devY(p.y + cv.origin_y);
        if (px < b.x0 or py < b.y0 or px >= b.x1 or py >= b.y1) return null;
        return (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
    }

    /// Whether the canvas may set `p`: it is on the pixels, and in a
    /// view's area.
    pub fn sets(cv: Canvas, p: Point) bool {
        return cv.offset(p) != null;
    }

    /// Sets logical pixel `p`: every device pixel it covers. Dropped
    /// outside the canvas or a view's area.
    pub fn put(cv: Canvas, p: Point, col: Rgb) void {
        if (cv.scale == 1 and cv.tiles == null) {
            const o = cv.offset(p) orelse return;
            cv.pixels[o..][0..4].* = .{ col.r, col.g, col.b, 0xff };
            return;
        }
        const x = p.x + cv.origin_x;
        const y = p.y + cv.origin_y;
        cv.fillDevice(cv.devX(x), cv.devY(y), cv.devX(x + 1), cv.devY(y + 1), col);
    }

    /// Logical pixel `p` (its first device pixel); black outside the
    /// canvas or a view's area, and while the canvas is `recording`, so
    /// what is read may decide only the new colour of `p` itself.
    pub fn get(cv: Canvas, p: Point) Rgb {
        const o = cv.offset(p) orelse return .gray(0);
        if (cv.tiles) |t| if (t.recording) {
            const x = p.x + cv.origin_x;
            const y = p.y + cv.origin_y;
            t.noteRead(.{ .x0 = cv.devX(x), .y0 = cv.devY(y), .x1 = cv.devX(x + 1), .y1 = cv.devY(y + 1) });
            return .gray(0);
        };
        return .{ .r = cv.pixels[o], .g = cv.pixels[o + 1], .b = cv.pixels[o + 2] };
    }

    /// Fills `r` with `col`.
    pub fn fill(cv: Canvas, r: Rect, col: Rgb) void {
        if (r.w <= 0 or r.h <= 0) return;
        const d = cv.deviceRect(r);
        cv.fillDevice(d.x0, d.y0, d.x1, d.y1, col);
    }

    /// A one-pixel outline just inside `r`.
    pub fn outline(cv: Canvas, r: Rect, col: Rgb) void {
        if (r.w <= 0 or r.h <= 0) return;
        // The far sides end where `r` does, so they stay inside it.
        const d = cv.deviceRect(r);
        const t = cv.hairline();
        cv.fillDevice(d.x0, d.y0, d.x1, d.y0 + t, col);
        cv.fillDevice(d.x0, d.y1 - t, d.x1, d.y1, col);
        cv.fillDevice(d.x0, d.y0, d.x0 + t, d.y1, col);
        cv.fillDevice(d.x1 - t, d.y0, d.x1, d.y1, col);
    }

    /// Fills `r` with a gradient from `top` to `bottom` running `along`
    /// the axis: down the rectangle, or across it from the left, one
    /// colour per device row or column.
    pub fn gradient(cv: Canvas, r: Rect, top: Rgb, bottom: Rgb, along: Axis) void {
        if (r.w <= 0 or r.h <= 0) return;
        const d = cv.deviceRect(r);
        const b = cv.drawable();
        const x0 = @max(d.x0, b.x0);
        const x1 = @min(d.x1, b.x1);
        const y0 = @max(d.y0, b.y0);
        const y1 = @min(d.y1, b.y1);
        if (x0 >= x1 or y0 >= y1) return;
        // Clip the writes, but keep the full ramp for both colour and tile hashes.
        if (cv.tiled("gradient", .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, .{ d, top, bottom, along }, gradient, .{ r, top, bottom, along })) return;
        const n: usize = @intCast(x1 - x0);
        var off = (@as(usize, @intCast(y0)) * cv.width + @as(usize, @intCast(x0))) * 4;
        if (along == .horizontal) {
            const row = std.mem.bytesAsSlice([4]u8, cv.pixels[off..][0 .. n * 4]);
            for (row, 0..) |*pixel, i| {
                const col = Rgb.mix(top, bottom, x0 - d.x0 + @as(i32, @intCast(i)), @max(d.x1 - d.x0 - 1, 1));
                pixel.* = .{ col.r, col.g, col.b, 0xff };
            }
            cv.repeatRow(off, n, y1 - y0);
        } else {
            var y = y0;
            while (y < y1) : (y += 1) {
                const col = Rgb.mix(top, bottom, y - d.y0, @max(d.y1 - d.y0 - 1, 1));
                raster_image.fillPixels(cv.pixels[off..][0 .. n * 4], .rgba, .rgb(col.r, col.g, col.b));
                off += cv.width * 4;
            }
        }
    }

    /// `img` scaled to the logical `r`, its alpha blended, inside the
    /// view's area and the clip: resampled from the image itself to the
    /// device pixels `r` covers, through `images` when the canvas has
    /// one so it is not resampled on each paint.
    pub fn image(cv: Canvas, img: *Image, r: Rect) void {
        if (r.w <= 0 or r.h <= 0) return;
        const x = cv.devX(r.x + cv.origin_x);
        const y = cv.devY(r.y + cv.origin_y);
        const sw = cv.devX(r.x + r.w + cv.origin_x) - x;
        const sh = cv.devY(r.y + r.h + cv.origin_y) - y;
        if (sw <= 0 or sh <= 0) return;
        const a = cv.drawable();
        const k = cv.absolute().bounds();
        const x0 = @max(x, @max(a.x0, k.x0));
        const y0 = @max(y, @max(a.y0, k.y0));
        const x1 = @min(x + sw, @min(a.x1, k.x1));
        const y1 = @min(y + sh, @min(a.y1, k.y1));
        if (x0 >= x1 or y0 >= y1) return;
        const w: u32 = @intCast(sw);
        const h: u32 = @intCast(sh);
        if (cv.recording()) if (cv.images) |ic| ic.touch(img, w, h);
        if (cv.tiled("image", .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, .{ x, y, w, h, img }, image, .{ img, r })) return;
        var own: ?*Image = null;
        defer if (own) |o| o.release();
        const scaled = if (img.width == w and img.height == h) img else if (cv.images) |ic| ic.get(img, w, h) orelse return else blk: {
            own = raster_scale.smoothScaleImage(img, w, h, .mitchell) catch return;
            break :blk own.?;
        };
        const ch = scaled.channels();
        const n: usize = @intCast(x1 - x0);
        var py = y0;
        while (py < y1) : (py += 1) {
            const so = (@as(usize, @intCast(py - y)) * scaled.width + @as(usize, @intCast(x0 - x))) * ch;
            const o = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(x0))) * 4;
            imageRow(cv.pixels[o..][0 .. n * 4], scaled.pixels()[so..][0 .. n * ch], ch);
        }
    }

    /// Draws a row of an image with `ch` channels over `dst`, 16 pixels at a time.
    fn imageRow(dst: []u8, src: []const u8, ch: usize) void {
        if (ch == 3) return raster_image.opaqueRow(dst, src, 3);
        const V = @Vector(64, u8);
        const alpha: V, const spread = comptime blk: {
            var a: [64]u8 = @splat(0);
            var s: [64]i32 = undefined;
            for (0..16) |k| {
                a[k * 4 + 3] = 0xff;
                s[k * 4 ..][0..4].* = @splat(k * 4 + 3);
            }
            break :blk .{ a, s };
        };
        const n = dst.len / 4;
        var i: usize = 0;
        while (i + 16 <= n) : (i += 16) {
            const d = dst[i * 4 ..][0..64];
            const v: V = src[i * 4 ..][0..64].*;
            const opacity = v & alpha;
            if (@reduce(.And, opacity == alpha)) {
                d.* = v;
            } else if (@reduce(.Or, opacity != @as(V, @splat(0)))) {
                // Straight RGBA: use alpha as coverage of an opaque colour.
                overMasked(64, d, v | alpha, 255, @shuffle(u8, v, undefined, spread));
            }
        }
        while (i < n) : (i += 1) {
            const s = src[i * 4 ..];
            const d = dst[i * 4 ..][0..4];
            const al = s[3];
            if (al == 0xff) d.* = .{ s[0], s[1], s[2], 0xff } else if (al != 0) over(d, .{ s[0], s[1], s[2], 0xff }, @splat(al));
        }
    }

    /// `s` in `f` with its top left at `p`, clipped as text is. Text
    /// that cannot be drawn is left out.
    pub fn text(cv: Canvas, f: *WMFont, p: Point, col: Rgb, s: []const u8) void {
        f.drawString(cv, .of(col), p.x, p.y, s) catch {};
    }

    /// Fills the logical rectangle with one colour (alpha ignored),
    /// inside a view's area, at device pixels.
    pub fn fillRect(cv: Canvas, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const x0 = x + cv.origin_x;
        const y0 = y + cv.origin_y;
        cv.fillDevice(cv.devX(x0), cv.devY(y0), cv.devX(x0 + w), cv.devY(y0 + h), rgb);
    }

    /// Copies the device pixels of `d`, which are on the canvas, into
    /// `kept`, its rows packed, for `fade`.
    pub fn keep(cv: Canvas, d: Clip, kept: []u8) void {
        if (cv.recording()) return;
        const n: usize = @intCast((d.x1 - d.x0) * 4);
        for (0..@intCast(d.y1 - d.y0)) |k| {
            const off = ((@as(usize, @intCast(d.y0)) + k) * cv.width + @as(usize, @intCast(d.x0))) * 4;
            @memcpy(kept[k * n ..][0..n], cv.pixels[off..][0..n]);
        }
    }

    /// Mixes what was drawn on `d` since `keep` with what was kept of it,
    /// `percent` of it what was drawn.
    pub fn fade(cv: Canvas, d: Clip, kept: []const u8, percent: u16) void {
        const b = cv.inPart(d);
        if (cv.tiled("fade", b, .{ d, percent }, fade, .{ d, kept, percent })) return;
        var py = b.y0;
        while (py < b.y1) : (py += 1) {
            var px = b.x0;
            while (px < b.x1) : (px += 1) {
                const off = (@as(usize, @intCast(py)) * cv.width + @as(usize, @intCast(px))) * 4;
                const was = kept[@intCast(((py - d.y0) * (d.x1 - d.x0) + px - d.x0) * 4)..][0..3];
                for (cv.pixels[off..][0..3], was) |*v, k| v.* = @intCast((v.* * percent + @as(u16, k) * (100 - percent) + 50) / 100);
            }
        }
    }
};

test "clipping a gradient keeps its place in the full ramp" {
    var px: [7 * 5 * 4]u8 = undefined;
    const cv: Canvas = .{ .width = 7, .height = 5, .pixels = &px };
    const v = cv.view(.{ .x = 2, .y = 1, .w = 4, .h = 3 });
    for ([_]Canvas.Axis{ .horizontal, .vertical }) |axis| {
        @memset(&px, 0);
        v.gradient(.{ .x = -2, .y = -1, .w = 7, .h = 5 }, .hex(0xf00000), .hex(0x000078), axis);
        for (0..5) |y| for (0..7) |x| {
            const step: u8 = @intCast(if (axis == .horizontal) x * 20 else y * 30);
            const expected: [4]u8 = if (x >= 2 and x < 6 and y >= 1 and y < 4)
                .{ 240 - step * 2, 0, step, 255 }
            else
                @splat(0);
            try std.testing.expectEqual(expected, px[(y * 7 + x) * 4 ..][0..4].*);
        };
    }
}

test "an image drawn in runs is what it is drawn one column at a time" {
    const gpa = std.testing.allocator;
    const w = 75;
    const h = 6;
    for ([_]bool{ false, true }) |has_alpha| {
        const img = try Image.create(gpa, w, h, has_alpha);
        defer img.release();
        for (img.pixels(), 0..) |*v, i| v.* = @truncate(i * 37 + i / 256);
        // Exercise opaque, transparent and mixed runs, and a short tail.
        if (has_alpha) for (0..w * h) |i| {
            img.data[i * 4 + 3] = switch (i / w) {
                0 => 0xff,
                1 => 0,
                2 => if (i % 20 == 7) 123 else 0xff,
                else => @truncate(i * 37),
            };
        };
        var runs: [w * h * 4]u8 = undefined;
        for (&runs, 0..) |*v, i| v.* = backdrop(i);
        var columns = runs;
        var cv: Canvas = .{ .width = w, .height = h, .pixels = &runs };
        const at: Rect = .{ .x = -3, .y = 0, .w = w, .h = h };
        cv.image(img, at);
        cv.pixels = &columns;
        for (0..w) |x| cv.view(.{ .x = @intCast(x), .y = 0, .w = 1, .h = h }).image(img, .{ .x = -3 - @as(i32, @intCast(x)), .y = 0, .w = w, .h = h });
        try std.testing.expectEqualSlices(u8, &columns, &runs);
        // Its fourth pixel is the canvas's first.
        try std.testing.expectEqualSlices(u8, img.pixels()[3 * img.channels() ..][0..3], runs[0..3]);

        // A texture copy ignores source alpha, including in the last short run.
        raster_image.toCanvas(img, &runs, w, h, -3, 0);
        for (0..h) |y| for (0..w - 3) |x| {
            const s = img.pixels()[(y * w + x + 3) * img.channels() ..];
            try std.testing.expectEqual([4]u8{ s[0], s[1], s[2], 255 }, runs[(y * w + x) * 4 ..][0..4].*);
        };
    }
}

test "a translucent gradient box matches its clipped columns at fractional scale" {
    var whole: [87 * 25 * 4]u8 = undefined;
    for (&whole, 0..) |*v, i| v.* = backdrop(i);
    var parts = whole;
    var cv: Canvas = .{ .width = 87, .height = 25, .pixels = &whole, .scale = 1.5 };
    const style: Canvas.Box = .{ .radius = 4, .fill = .hex(0x3748cb), .fill_bottom = .gray(37), .fill_alpha = 91, .edge = .gray(201), .edge_width = 1.25 };
    cv.box(-2, 0.25, 56, 16, style);
    cv.pixels = &parts;
    for (0..87) |x| {
        cv.part = .{ .x0 = @intCast(x), .x1 = @intCast(x + 1), .y0 = 0, .y1 = 25 };
        cv.box(-2, 0.25, 56, 16, style);
    }
    try std.testing.expectEqualSlices(u8, &parts, &whole);
}

test "a box fills see-through inside an edge, and its round corners leave the corner pixels" {
    var px: [20 * 12 * 4]u8 = @splat(0xff);
    const cv: Canvas = .{ .width = 20, .height = 12, .pixels = &px };
    const blue: Rgb = .hex(0x0000ff);
    const red: Rgb = .hex(0xff0000);
    // Moved by a view, to check the box lands in the view's coordinates.
    cv.view(.{ .x = 2, .y = 1, .w = 18, .h = 11 }).box(0, 0, 16, 10, .{ .radius = 4, .fill = blue, .fill_alpha = 0x80, .edge = red });
    // Inside: half blue over white.
    try std.testing.expectEqual(Rgb{ .r = 0x7f, .g = 0x7f, .b = 0xff }, cv.get(.{ .x = 10, .y = 6 }));
    // The middle of each straight edge: the edge, whole.
    try std.testing.expectEqual(red, cv.get(.{ .x = 10, .y = 1 }));
    try std.testing.expectEqual(red, cv.get(.{ .x = 2, .y = 6 }));
    try std.testing.expectEqual(red, cv.get(.{ .x = 17, .y = 6 }));
    // A square box would cover its corner pixel; a round one leaves it.
    try std.testing.expectEqual(Rgb.gray(0xff), cv.get(.{ .x = 2, .y = 1 }));
    try std.testing.expectEqual(Rgb.gray(0xff), cv.get(.{ .x = 17, .y = 10 }));
    // Outside it nothing changes.
    try std.testing.expectEqual(Rgb.gray(0xff), cv.get(.{ .x = 18, .y = 6 }));
    try std.testing.expectEqual(Rgb.gray(0xff), cv.get(.{ .x = 1, .y = 6 }));
}

test "an outline is drawn inside its rectangle, in a view's coordinates" {
    var px: [8 * 8 * 4]u8 = @splat(0);
    const cv: Canvas = .{ .width = 8, .height = 8, .pixels = &px };
    const v = cv.view(.{ .x = 1, .y = 2, .w = 6, .h = 5 });
    const red: Rgb = .hex(0xff0000);
    v.outline(.{ .x = 1, .y = 1, .w = 3, .h = 2 }, red);
    // On the pixels: columns 2 to 4, rows 3 and 4, all edge.
    for (0..8) |y| for (0..8) |x| {
        const on = x >= 2 and x <= 4 and y >= 3 and y <= 4;
        const p = cv.get(.{ .x = @intCast(x), .y = @intCast(y) });
        try std.testing.expectEqual(if (on) red else Rgb.gray(0), p);
    };
}

test "a canvas placed inside a surface rounds from the surface's corner" {
    // Three logical pixels one in from the surface's corner at 1.5x land
    // on device pixels 2 to 6: four of them, where three logical pixels
    // alone round to five.
    try std.testing.expectEqual(4, Canvas.devFrom(1, 3, 1.5));
    var px: [4 * 1 * 4]u8 = @splat(0);
    const cv: Canvas = .{ .width = 4, .height = 1, .pixels = &px, .scale = 1.5, .base_x = 1 };
    const red: Rgb = .hex(0xff0000);
    // Logical pixel 1 is the surface's 2, which starts at device pixel
    // 3: the canvas's pixel 1, not round(1.5) = 2.
    cv.fill(.{ .x = 1, .y = 0, .w = 1, .h = 1 }, red);
    for (0..4) |x| try std.testing.expectEqual(x == 1, px[x * 4] == 0xff);
}

/// XRenderColor: 16 bits per channel, premultiplied by alpha.
pub const Color = struct {
    red: u16,
    green: u16,
    blue: u16,
    alpha: u16 = 0xffff,

    pub fn rgb8(r: u8, g: u8, b: u8) Color {
        return .{ .red = @as(u16, r) * 0x101, .green = @as(u16, g) * 0x101, .blue = @as(u16, b) * 0x101 };
    }

    pub fn of(col: Rgb) Color {
        return rgb8(col.r, col.g, col.b);
    }
};

/// XGlyphInfo: a glyph or string's ink box relative to its origin (x, y
/// are the offset from the box's top-left corner to the origin) and the pen
/// advance.
pub const GlyphInfo = struct {
    width: u16 = 0,
    height: u16 = 0,
    x: i16 = 0,
    y: i16 = 0,
    x_off: i16 = 0,
    y_off: i16 = 0,
};

pub const Error = error{
    OutOfMemory,
    FontconfigInit,
    FreetypeInit,
    InvalidName,
    NoMatch,
    BadPattern,
    OpenFailed,
    /// Neither the requested font nor "fixed" opened.
    NoUsableFont,
};

/// Xft's dpi when Xft.dpi is unset: the screen height over its height in
/// millimetres.
pub fn dpiFromScreen(height_px: u32, height_mm: u32) f64 {
    return @as(f64, @floatFromInt(height_px)) * 25.4 / @as(f64, @floatFromInt(height_mm));
}

// FreeType load flags and modes (the FT_LOAD_TARGET_* macros do not
// translate).
const load_no_hinting: i32 = 1 << 1;
const load_no_bitmap: i32 = 1 << 3;
const load_vertical_layout: i32 = 1 << 4;
const load_force_autohint: i32 = 1 << 5;
const load_ignore_global_advance_width: i32 = 1 << 9;
const load_color: i32 = 1 << 20;
fn loadTarget(mode: RenderMode) i32 {
    return @as(i32, @intCast(@backingInt(mode))) << 16;
}

const RenderMode = enum(c_uint) { normal = 0, light = 1, mono = 2, lcd = 3, lcd_v = 4 };

const pixel_mode_mono = 1;
const pixel_mode_gray = 2;
const pixel_mode_lcd = 5;
const pixel_mode_lcd_v = 6;
const pixel_mode_bgra = 7;

/// XFT_FONT_MAX_GLYPH_MEMORY, which XftDefaultSubstitute puts in the pattern.
const max_glyph_memory = 1024 * 1024;

pub const Library = struct {
    gpa: Allocator,
    config: *c.FcConfig,
    ft: c.FT_Library,
    opts: Options,
    wm_fonts: std.StringHashMapUnmanaged(*WMFont) = .empty,
    /// The buffer HarfBuzz shapes in, made on first need, and the space
    /// shaping reuses.
    hb_buffer: ?*c.hb_buffer_t = null,
    shaping: Shaping = .{},

    pub const Options = struct {
        /// Xft.dpi, or dpiFromScreen of the output.
        dpi: f64 = 96.0,
        /// Xft.scale.
        scale: f64 = 1.0,
        /// The screen's subpixel order as an FC_RGBA value (Xft asks
        /// XRender; Xwayland reports unknown).
        rgba: c_int = c.FC_RGBA_UNKNOWN,
        /// Ignore the user's fontconfig files (~/.config/fontconfig,
        /// ~/.fonts.conf, ~/.fonts), as a fresh HOME does.
        system_config_only: bool = false,
        /// WINGs' AntialiasedText; when false every WMFont name gets
        /// ":antialias=false".
        antialiased_text: bool = true,
        /// Draw a character the font lacks with the next font fontconfig
        /// ranks for it that has it, as Pango does. Xft draws the font's
        /// empty box instead.
        fallback_fonts: bool = true,
    };

    /// The library must stay at the same address while fonts are open.
    pub fn init(gpa: Allocator, opts: Options) Error!Library {
        const prev = c.FcConfigEnableHome(if (opts.system_config_only) c.FcFalse else c.FcTrue);
        const config = c.FcInitLoadConfigAndFonts();
        _ = c.FcConfigEnableHome(prev);
        if (config == null) return error.FontconfigInit;
        errdefer c.FcConfigDestroy(config);
        // FcDefaultSubstitute reads the current configuration, which
        // fontconfig would otherwise load a second time, scanning every
        // font directory again.
        if (c.FcConfigSetCurrent(config) == c.FcFalse) return error.FontconfigInit;
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0) return error.FreetypeInit;
        return .{ .gpa = gpa, .config = config.?, .ft = ft, .opts = opts };
    }

    pub fn deinit(lib: *Library) void {
        var it = lib.wm_fonts.valueIterator();
        while (it.next()) |f| f.*.destroy();
        lib.wm_fonts.deinit(lib.gpa);
        if (lib.hb_buffer) |b| c.hb_buffer_destroy(b);
        lib.shaping.deinit(lib.gpa);
        _ = c.FT_Done_FreeType(lib.ft);
        c.FcConfigDestroy(lib.config);
        lib.* = undefined;
    }

    fn hbBuffer(lib: *Library) Error!*c.hb_buffer_t {
        if (lib.hb_buffer) |b| return b;
        const b = c.hb_buffer_create() orelse return error.OutOfMemory;
        if (c.hb_buffer_allocation_successful(b) == 0) {
            c.hb_buffer_destroy(b);
            return error.OutOfMemory;
        }
        lib.hb_buffer = b;
        return b;
    }

    /// XftFontMatch of FcNameParse(name). The caller owns the result.
    pub fn match(lib: *Library, name: [*:0]const u8) Error!*c.FcPattern {
        const pat = c.FcNameParse(name) orelse return error.InvalidName;
        defer c.FcPatternDestroy(pat);
        return lib.matchPattern(pat);
    }

    /// XftFontMatch: config substitution, then Xft's defaults, then the
    /// best font. The caller owns the result.
    pub fn matchPattern(lib: *Library, pattern: *c.FcPattern) Error!*c.FcPattern {
        const new = c.FcPatternDuplicate(pattern) orelse return error.OutOfMemory;
        defer c.FcPatternDestroy(new);
        _ = c.FcConfigSubstitute(lib.config, new, c.FcMatchPattern);
        lib.defaultSubstitute(new);
        var result: c.FcResult = undefined;
        return c.FcFontMatch(lib.config, new, &result) orelse error.NoMatch;
    }

    /// XftDefaultSubstitute with no Xft.* resources set.
    fn defaultSubstitute(lib: *Library, p: *c.FcPattern) void {
        if (!has(p, "render")) _ = c.FcPatternAddBool(p, "render", c.FcTrue);
        if (!has(p, c.FC_ANTIALIAS)) _ = c.FcPatternAddBool(p, c.FC_ANTIALIAS, c.FcTrue);
        if (!has(p, c.FC_EMBOLDEN)) _ = c.FcPatternAddBool(p, c.FC_EMBOLDEN, c.FcFalse);
        if (!has(p, c.FC_HINTING)) _ = c.FcPatternAddBool(p, c.FC_HINTING, c.FcTrue);
        if (!has(p, c.FC_HINT_STYLE)) _ = c.FcPatternAddInteger(p, c.FC_HINT_STYLE, c.FC_HINT_FULL);
        if (!has(p, c.FC_AUTOHINT)) _ = c.FcPatternAddBool(p, c.FC_AUTOHINT, c.FcFalse);
        if (!has(p, c.FC_RGBA)) _ = c.FcPatternAddInteger(p, c.FC_RGBA, lib.opts.rgba);
        if (!has(p, c.FC_LCD_FILTER)) _ = c.FcPatternAddInteger(p, c.FC_LCD_FILTER, c.FC_LCD_DEFAULT);
        if (!has(p, c.FC_MINSPACE)) _ = c.FcPatternAddBool(p, c.FC_MINSPACE, c.FcFalse);
        if (!has(p, c.FC_DPI)) _ = c.FcPatternAddDouble(p, c.FC_DPI, lib.opts.dpi);
        if (!has(p, c.FC_SCALE)) _ = c.FcPatternAddDouble(p, c.FC_SCALE, lib.opts.scale);
        if (!has(p, "maxglyphmemory")) _ = c.FcPatternAddInteger(p, "maxglyphmemory", max_glyph_memory);
        c.FcDefaultSubstitute(p);
    }

    /// XftFontOpenName.
    pub fn openName(lib: *Library, name: [*:0]const u8) Error!*Font {
        const m = try lib.match(name);
        return Font.open(lib, m);
    }

    /// WMCreateFont: opens a font by fontconfig or XLFD name, sharing fonts
    /// opened under the same name. Null when the font cannot be opened.
    pub fn createFont(lib: *Library, font_name: []const u8) Error!?*WMFont {
        const gpa = lib.gpa;
        var fname: std.ArrayList(u8) = .empty;
        defer fname.deinit(gpa);
        if (font_name.len > 0 and font_name[0] == '-') {
            const pattern = try xlfdToFcPattern(gpa, font_name);
            defer c.FcPatternDestroy(pattern);
            const unparsed = c.FcNameUnparse(pattern) orelse return error.OutOfMemory;
            defer c.FcStrFree(unparsed);
            try fname.appendSlice(gpa, std.mem.span(@as([*:0]const u8, @ptrCast(unparsed))));
        } else try fname.appendSlice(gpa, font_name);
        if (!lib.opts.antialiased_text and std.mem.indexOf(u8, fname.items, ":antialias=") == null)
            try fname.appendSlice(gpa, ":antialias=false");

        if (lib.wm_fonts.get(fname.items)) |f| return f.retain();

        const name = try gpa.dupeSentinel(u8, fname.items, 0);
        errdefer gpa.free(name);
        const font = lib.openName(name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                gpa.free(name);
                return null;
            },
        };
        errdefer font.deinit();
        const wm = try gpa.create(WMFont);
        errdefer gpa.destroy(wm);
        wm.* = .{
            .lib = lib,
            .font = font,
            .name = name,
            .height = @intCast(font.ascent + font.descent),
            .y = font.ascent,
        };
        try lib.wm_fonts.put(gpa, name, wm);
        return wm;
    }

    /// Window Maker's getFont: the named font, else "fixed".
    pub fn getFont(lib: *Library, name: []const u8) Error!*WMFont {
        if (try lib.createFont(name)) |f| return f;
        if (try lib.createFont("fixed")) |f| return f;
        std.log.scoped(.font).err("could not load the font \"{s}\" or \"fixed\": fontconfig finds no usable font (see fc-list)", .{name});
        return error.NoUsableFont;
    }
};

/// ShrinkString (misc.c): keeps the first word and as much of the end as
/// fits, joined by "...". Works on bytes, as the C code does.
pub fn shrinkString(gpa: Allocator, fnt: *WMFont, string_: []const u8, width_: i32) ![]u8 {
    var width = width_;
    if (textWidth(fnt, string_) <= width) return gpa.dupe(u8, string_);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var string = string_;
    const pos = std.mem.indexOfScalar(u8, string, ' ') orelse std.mem.indexOfScalar(u8, string, ':');
    if (pos) |p| {
        const w1 = textWidth(fnt, string[0..p]);
        if (w1 <= width) {
            try text.appendSlice(gpa, string[0..p]);
            width -= w1;
            string = string[p + 1 ..];
        }
    }
    try text.appendSlice(gpa, "...");
    width -= textWidth(fnt, "...");
    const p: usize = string.len;
    var p1: usize = 0;
    var p2: usize = p;
    var t: usize = (p2 - p1) / 2;
    while (p2 > p1 and p1 != t) {
        const w = textWidth(fnt, string[clusterAt(string, p - t)..]);
        if (w > width) {
            p2 = t;
            t = p1 + (p2 - p1) / 2;
        } else if (w < width) {
            p1 = t;
            t = p1 + (p2 - p1) / 2;
        } else {
            p1 = t;
            p2 = t;
        }
    }
    try text.appendSlice(gpa, string[clusterAt(string, p - p1)..]);
    return text.toOwnedSlice(gpa);
}

/// `i`, or the first place after it where a cluster starts, so a kept end
/// of a string does not start with an accent.
fn clusterAt(s: []const u8, i: usize) usize {
    if (i == 0 or i >= s.len) return i;
    const before = clusterBefore(s, clusterAfter(s, i));
    return if (before == i) i else clusterAfter(s, before);
}

fn textWidth(fnt: *WMFont, s: []const u8) i32 {
    return fnt.widthOfString(s) catch 0;
}

/// A WINGs font (WMFont): an Xft font with its name and WINGs' metrics.
pub const WMFont = struct {
    lib: *Library,
    font: *Font,
    /// The fontconfig name it was opened with (WMGetFontName).
    name: [:0]u8,
    /// WMFontHeight: ascent + descent.
    height: u32,
    /// The baseline's offset from the top of the text: the ascent.
    y: i32,
    refs: u32 = 1,
    /// The font at the scales of scaled canvases: windows on outputs at
    /// different scales each keep theirs.
    scaled_fonts: [4]?Scaled = @splat(null),

    const Scaled = struct { font: *Font, scale: f32 };

    pub fn retain(f: *WMFont) *WMFont {
        f.refs += 1;
        return f;
    }

    pub fn release(f: *WMFont) void {
        f.refs -= 1;
        if (f.refs > 0) return;
        _ = f.lib.wm_fonts.remove(f.name);
        f.destroy();
    }

    fn destroy(f: *WMFont) void {
        const gpa = f.lib.gpa;
        for (f.scaled_fonts) |sf| if (sf) |x| x.font.deinit();
        f.font.deinit();
        gpa.free(f.name);
        gpa.destroy(f);
    }

    /// WMWidthOfString: the pen advance of the UTF-8 text.
    pub fn widthOfString(f: *WMFont, text: []const u8) Error!i32 {
        if (text.len == 0) return 0;
        return (try f.font.shape(text)).x_off;
    }

    /// The length of the longest start of `text` that ends between
    /// clusters and whose glyphs fit in `width` pixels where the whole
    /// text puts them. Text with right-to-left runs is measured start by
    /// start instead.
    pub fn fittingPrefix(f: *WMFont, text: []const u8, width: i32) Error!usize {
        const s = try f.font.shape(text);
        if (s.x_off <= width) return text.len;
        var best: usize = 0;
        var last: u32 = 0;
        for (s.glyphs, 0..) |p, i| {
            if (p.cluster < last) break;
            // Where a cluster starts, the pen has drawn everything before it.
            if (i == 0 or p.cluster != last) {
                if (p.x > width) return best;
                best = p.cluster;
            }
            last = p.cluster;
        } else return best;
        // Out of order: right-to-left text.
        best = 0;
        var at: usize = 0;
        while (at < text.len) {
            const next = clusterAfter(text, at);
            if (try f.widthOfString(text[0..next]) > width) break;
            best = next;
            at = next;
        }
        return best;
    }

    /// WMDrawString: draws with the top of the text at y. On a scaled
    /// canvas the glyphs come from the font at the canvas's scale and
    /// sit where the 1x font puts them, times the scale, so the text is
    /// exactly as wide as `widthOfString` measures it.
    pub fn drawString(f: *WMFont, canvas: Canvas, color: Color, x: i32, y: i32, text: []const u8) Error!void {
        if (canvas.moved()) return f.drawString(canvas.absolute(), color, x + canvas.origin_x, y + canvas.origin_y, text);
        if (canvas.scale == 1) return f.font.drawStringUtf8(canvas, color, x, y + f.y, text);
        if (text.len == 0) return;
        const s = canvas.scale;
        const sf = try f.scaled(s);
        const dx = canvas.devX(x);
        const dy = canvas.devY(y) + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(f.y)) * s)));
        const one = try f.font.shape(text);
        const big = try sf.shape(text);
        // Other glyphs at this size (another fallback font matched): the
        // scaled font's own layout.
        if (big.glyphs.len != one.glyphs.len) return drawPlaced(canvas, color, dx, dy, big.glyphs, null);
        try drawPlaced(canvas, color, x, dy, big.glyphs, one.glyphs);
    }

    /// The same font at `scale` times its pixel size, kept with the
    /// font; the one used longest ago makes way when all are taken.
    pub fn scaled(f: *WMFont, scale: f32) Error!*Font {
        for (f.scaled_fonts, 0..) |sf, i| if (sf) |x| if (x.scale == scale) {
            // Most recently used first.
            std.mem.copyBackwards(?Scaled, f.scaled_fonts[1 .. i + 1], f.scaled_fonts[0..i]);
            f.scaled_fonts[0] = x;
            return x.font;
        };
        const m = c.FcPatternDuplicate(f.font.pattern) orelse return error.OutOfMemory;
        var size: f64 = 0;
        if (c.FcPatternGetDouble(m, c.FC_PIXEL_SIZE, 0, &size) != c.FcResultMatch) {
            c.FcPatternDestroy(m);
            return error.BadPattern;
        }
        _ = c.FcPatternDel(m, c.FC_PIXEL_SIZE);
        _ = c.FcPatternAddDouble(m, c.FC_PIXEL_SIZE, size * scale);
        const sf = try Font.open(f.lib, m);
        if (f.scaled_fonts[f.scaled_fonts.len - 1]) |last| last.font.deinit();
        std.mem.copyBackwards(?Scaled, f.scaled_fonts[1..], f.scaled_fonts[0 .. f.scaled_fonts.len - 1]);
        f.scaled_fonts[0] = .{ .font = sf, .scale = scale };
        return sf;
    }
};

/// WINGs' fallback for unusable XLFD names.
const default_font = "sans serif:pixelsize=12";

/// WINGs' xlfdToFcPattern: XftXlfdParse of the first name in a
/// comma-separated list; names with '%' are no longer supported.
fn xlfdToFcPattern(gpa: Allocator, xlfd: []const u8) Error!*c.FcPattern {
    if (std.mem.indexOfScalar(u8, xlfd, '%') == null) {
        const first = xlfd[0 .. std.mem.indexOfScalar(u8, xlfd, ',') orelse xlfd.len];
        if (try xlfdParse(gpa, first)) |p| return p;
    }
    return c.FcNameParse(default_font) orelse error.OutOfMemory;
}

const Symbolic = struct { name: []const u8, value: c_int };
const xlfd_weights = [_]Symbolic{
    .{ .name = "light", .value = c.FC_WEIGHT_LIGHT },
    .{ .name = "medium", .value = c.FC_WEIGHT_MEDIUM },
    .{ .name = "regular", .value = c.FC_WEIGHT_MEDIUM },
    .{ .name = "demibold", .value = c.FC_WEIGHT_DEMIBOLD },
    .{ .name = "bold", .value = c.FC_WEIGHT_BOLD },
    .{ .name = "black", .value = c.FC_WEIGHT_BLACK },
};
const xlfd_slants = [_]Symbolic{
    .{ .name = "r", .value = c.FC_SLANT_ROMAN },
    .{ .name = "i", .value = c.FC_SLANT_ITALIC },
    .{ .name = "o", .value = c.FC_SLANT_OBLIQUE },
};

fn matchSymbolic(table: []const Symbolic, name: []const u8, default: c_int) c_int {
    for (table) |s| if (std.ascii.eqlIgnoreCase(s.name, name)) return s.value;
    return default;
}

/// XftGetInt: "*" is -1, otherwise decimal digits (none is 0).
fn xlfdInt(field: []const u8) ?i32 {
    if (std.mem.eql(u8, field, "*")) return -1;
    var v: i32 = 0;
    for (field) |ch| {
        if (ch < '0' or ch > '9') return null;
        v = v *% 10 +% (ch - '0');
    }
    return v;
}

/// XftXlfdParse: the pattern of a 14-field XLFD, or null.
fn xlfdParse(gpa: Allocator, xlfd: []const u8) Error!?*c.FcPattern {
    if (xlfd.len == 0 or xlfd[0] != '-') return null;
    var fields: [14][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, xlfd[1..], '-');
    for (&fields) |*f| f.* = it.next() orelse return null;
    if (it.next() != null) return null;
    const pixel = xlfdInt(fields[6]) orelse return null;
    const point = xlfdInt(fields[7]) orelse return null;
    _ = xlfdInt(fields[8]) orelse return null;
    const resy = xlfdInt(fields[9]) orelse return null;
    if (pixel == 0) return null;

    const pat = c.FcPatternCreate() orelse return error.OutOfMemory;
    errdefer c.FcPatternDestroy(pat);
    const orig = try gpa.dupeSentinel(u8, xlfd, 0);
    defer gpa.free(orig);
    if (c.FcPatternAddString(pat, "xlfd", orig.ptr) == c.FcFalse) return error.OutOfMemory;
    for ([_]struct { []const u8, [*:0]const u8 }{ .{ fields[0], c.FC_FOUNDRY }, .{ fields[1], c.FC_FAMILY } }) |f| {
        if (f[0].len == 0 or std.mem.eql(u8, f[0], "*")) continue;
        const s = try gpa.dupeSentinel(u8, f[0], 0);
        defer gpa.free(s);
        if (c.FcPatternAddString(pat, f[1], s.ptr) == c.FcFalse) return error.OutOfMemory;
    }
    if (c.FcPatternAddInteger(pat, c.FC_WEIGHT, matchSymbolic(&xlfd_weights, fields[2], c.FC_WEIGHT_MEDIUM)) == c.FcFalse) return error.OutOfMemory;
    if (c.FcPatternAddInteger(pat, c.FC_SLANT, matchSymbolic(&xlfd_slants, fields[3], c.FC_SLANT_ROMAN)) == c.FcFalse) return error.OutOfMemory;
    var dpixel: f64 = @floatFromInt(pixel);
    if (point > 0) {
        if (c.FcPatternAddDouble(pat, c.FC_SIZE, @as(f64, @floatFromInt(point)) / 10.0) == c.FcFalse) return error.OutOfMemory;
        if (pixel <= 0 and resy > 0) dpixel = @as(f64, @floatFromInt(point)) * @as(f64, @floatFromInt(resy)) / 720.0;
    }
    if (dpixel > 0 and c.FcPatternAddDouble(pat, c.FC_PIXEL_SIZE, dpixel) == c.FcFalse) return error.OutOfMemory;
    return pat;
}

fn has(p: *c.FcPattern, object: [*:0]const u8) bool {
    var v: c.FcValue = undefined;
    return c.FcPatternGet(p, object, 0, &v) != c.FcResultNoMatch;
}

fn getBool(p: *c.FcPattern, object: [*:0]const u8, default: bool) Error!bool {
    var v: c.FcBool = undefined;
    return switch (c.FcPatternGetBool(p, object, 0, &v)) {
        c.FcResultMatch => v != c.FcFalse,
        c.FcResultNoMatch => default,
        else => error.BadPattern,
    };
}

/// `v` in units of 1/`one`, as FreeType's fixed-point values; a size or
/// matrix element a font name sets to inf, NaN or something too large
/// to hold is a bad pattern.
fn fixedPoint(v: f64, one: f64) Error!c_long {
    const x = v * one;
    if (!(@abs(x) <= std.math.maxInt(i32))) return error.BadPattern;
    return @intFromFloat(x);
}

/// A transformed or scaled metric (26.6 fixed point) in whole pixels,
/// small enough that sums of two do not overflow.
fn metricPixels(v: c.FT_Pos) Error!i32 {
    const p = v >> 6;
    if (@abs(p) > std.math.maxInt(i32) / 2) return error.BadPattern;
    return @intCast(p);
}

fn getInt(p: *c.FcPattern, object: [*:0]const u8, default: c_int) Error!c_int {
    var v: c_int = undefined;
    return switch (c.FcPatternGetInteger(p, object, 0, &v)) {
        c.FcResultMatch => v,
        c.FcResultNoMatch => default,
        else => error.BadPattern,
    };
}

/// How glyph images reach the screen: Xft's glyph set format.
const Format = enum { a1, a8, argb32 };

const Glyph = struct {
    info: GlyphInfo = .{},
    kind: Kind = .empty,
    /// .alpha: one coverage byte per pixel.
    alpha: []u8 = &.{},
    /// .argb and .picture: native ARGB32 per pixel (premultiplied).
    argb: []u32 = &.{},

    const Kind = enum {
        /// Nothing to draw (or a glyph Xft could not upload).
        empty,
        /// Coverage for an A1/A8 glyph set.
        alpha,
        /// Per-channel coverage for an ARGB32 (subpixel) glyph set.
        argb,
        /// A colour glyph, which Xft composites on its own as a picture.
        picture,
    };
};

/// How many fonts were opened.
var serials: std.atomic.Value(u64) = .init(0);

/// An open font: XftFont plus the glyph cache Xft keeps for it.
pub const Font = struct {
    lib: *Library,
    /// Tells it from every other font, also from one opened later at the
    /// same address.
    serial: u64,
    pattern: *c.FcPattern,
    charset: ?*c.FcCharSet,
    face: c.FT_Face,

    ascent: i32,
    descent: i32,
    height: i32,
    max_advance_width: i32,

    antialias: bool,
    rgba: c_int,
    lcd_filter: c_int,
    matrix: c.FT_Matrix,
    load_flags: i32,
    embolden: bool,
    spacing: c_int,
    format: Format,
    mode: RenderMode,
    /// The matrix applies to rendered glyphs (Xft's `transform` in
    /// XftFontLoadGlyphs).
    transform: bool,

    /// Glyph indices below this are valid: one more than the face has,
    /// as in Xft.
    glyph_count: u32,
    /// The glyphs loaded, by glyph index and horizontal phase. A
    /// page is made when one of its glyphs first loads, so a font holds
    /// only the glyphs drawn, and a glyph never moves once loaded.
    pages: []?*[glyph_page]?Glyph,
    chars: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// The fonts for characters this font lacks, found on first need.
    fallback: ?Fallback = null,
    /// HarfBuzz's view of the face, made when the font first shapes.
    hb_font: ?*c.hb_font_t = null,
    /// Strings this font has shaped, by their text; emptied when
    /// `shaped_max` are kept. A table draws the same strings each frame.
    shaped: std.StringHashMapUnmanaged(Shaped) = .empty,

    const glyph_page = 64;
    const shaped_max = 1024;

    const Fallback = struct {
        /// The fonts fontconfig ranks for this font's family and style,
        /// best first.
        set: *c.FcFontSet,
        /// The set's fonts, each opened when a character first needs it.
        fonts: []?*Font,
        /// The font each character this font lacks is drawn with: this
        /// font itself when no font has the character.
        chars: std.AutoHashMapUnmanaged(u32, *Font) = .empty,
    };

    /// XftFontOpenPattern. Takes ownership of `pattern`, a matched pattern
    /// such as Library.matchPattern returns, even on failure.
    pub fn open(lib: *Library, pattern: *c.FcPattern) Error!*Font {
        errdefer c.FcPatternDestroy(pattern);
        const gpa = lib.gpa;

        // XftFontInfoFill.
        var file_name: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(pattern, c.FC_FILE, 0, &file_name) != c.FcResultMatch) return error.BadPattern;
        const id = try getInt(pattern, c.FC_INDEX, 0);

        var dsize: f64 = undefined;
        if (c.FcPatternGetDouble(pattern, c.FC_PIXEL_SIZE, 0, &dsize) != c.FcResultMatch) return error.BadPattern;
        var aspect: f64 = 1.0;
        switch (c.FcPatternGetDouble(pattern, c.FC_ASPECT, 0, &aspect)) {
            c.FcResultMatch => {},
            else => aspect = 1.0,
        }
        const ysize: c.FT_F26Dot6 = try fixedPoint(dsize, 64);
        const xsize: c.FT_F26Dot6 = try fixedPoint(dsize * aspect, 64);

        const fi_antialias = try getBool(pattern, c.FC_ANTIALIAS, true);
        const rgba = try getInt(pattern, c.FC_RGBA, c.FC_RGBA_UNKNOWN);
        const lcd_filter = try getInt(pattern, c.FC_LCD_FILTER, c.FC_LCD_DEFAULT);

        var matrix: c.FT_Matrix = .{ .xx = 0x10000, .xy = 0, .yx = 0, .yy = 0x10000 };
        var fm: [*c]c.FcMatrix = null;
        switch (c.FcPatternGetMatrix(pattern, c.FC_MATRIX, 0, &fm)) {
            c.FcResultMatch => matrix = .{
                .xx = try fixedPoint(fm.*.xx, 0x10000),
                .yy = try fixedPoint(fm.*.yy, 0x10000),
                .xy = try fixedPoint(fm.*.xy, 0x10000),
                .yx = try fixedPoint(fm.*.yx, 0x10000),
            },
            c.FcResultNoMatch => {},
            else => return error.BadPattern,
        }
        var mid: c_int = 1;
        while (c.FcPatternGetMatrix(pattern, c.FC_MATRIX, mid, &fm) == c.FcResultMatch) : (mid += 1) {
            var fm1: c.FcMatrix = .{
                .xx = @as(f64, @floatFromInt(matrix.xx)) / 0x10000,
                .yy = @as(f64, @floatFromInt(matrix.yy)) / 0x10000,
                .xy = @as(f64, @floatFromInt(matrix.xy)) / 0x10000,
                .yx = @as(f64, @floatFromInt(matrix.yx)) / 0x10000,
            };
            c.FcMatrixMultiply(&fm1, fm, &fm1);
            matrix = .{
                .xx = try fixedPoint(fm1.xx, 0x10000),
                .yy = try fixedPoint(fm1.yy, 0x10000),
                .xy = try fixedPoint(fm1.xy, 0x10000),
                .yx = try fixedPoint(fm1.yx, 0x10000),
            };
        }
        const fi_transform = matrix.xx != 0x10000 or matrix.xy != 0 or matrix.yx != 0 or matrix.yy != 0x10000;

        var load_flags: i32 = load_color;
        const bitmap = try getBool(pattern, "embeddedbitmap", false);
        if ((!bitmap and fi_antialias) or fi_transform) load_flags |= load_no_bitmap;
        const hinting = try getBool(pattern, c.FC_HINTING, true);
        const embolden = try getBool(pattern, c.FC_EMBOLDEN, false);
        const hint_style = try getInt(pattern, c.FC_HINT_STYLE, c.FC_HINT_FULL);
        if (!hinting or hint_style == c.FC_HINT_NONE) load_flags |= load_no_hinting;
        if (fi_antialias) {
            if (c.FC_HINT_NONE < hint_style and hint_style < c.FC_HINT_FULL) {
                load_flags |= loadTarget(.light);
            } else switch (rgba) {
                c.FC_RGBA_RGB, c.FC_RGBA_BGR => load_flags |= loadTarget(.lcd),
                c.FC_RGBA_VRGB, c.FC_RGBA_VBGR => load_flags |= loadTarget(.lcd_v),
                else => {},
            }
        } else load_flags |= loadTarget(.mono);
        if (try getBool(pattern, c.FC_VERTICAL_LAYOUT, false)) load_flags |= load_vertical_layout;
        if (try getBool(pattern, c.FC_AUTOHINT, false)) load_flags |= load_force_autohint;
        if (!try getBool(pattern, c.FC_GLOBAL_ADVANCE, true)) load_flags |= load_ignore_global_advance_width;
        var spacing = try getInt(pattern, c.FC_SPACING, c.FC_PROPORTIONAL);
        const minspace = try getBool(pattern, c.FC_MINSPACE, false);
        const char_width = try getInt(pattern, c.FC_CHAR_WIDTH, 0);
        if (char_width != 0) spacing = c.FC_MONO;

        // XftFontOpenInfo.
        var face: c.FT_Face = null;
        if (c.FT_New_Face(lib.ft, file_name, id, &face) != 0) return error.OpenFailed;
        errdefer _ = c.FT_Done_Face(face);
        const scalable = face.*.face_flags & c.FT_FACE_FLAG_SCALABLE != 0;
        if (!setFaceSize(face, scalable, xsize, ysize)) return error.OpenFailed;
        c.FT_Set_Transform(face, &matrix, null);

        var charset: ?*c.FcCharSet = null;
        if (c.FcPatternGetCharSet(pattern, c.FC_CHARSET, 0, &charset) == c.FcResultMatch)
            charset = c.FcCharSetCopy(charset)
        else
            charset = c.FcFreeTypeCharSet(face, null);
        errdefer if (charset) |cs| c.FcCharSetDestroy(cs);

        const antialias = fi_antialias and scalable;
        const color = face.*.face_flags & c.FT_FACE_FLAG_COLOR != 0 and face.*.face_flags & c.FT_FACE_FLAG_SVG == 0;
        const subpixel = switch (rgba) {
            c.FC_RGBA_RGB, c.FC_RGBA_BGR, c.FC_RGBA_VRGB, c.FC_RGBA_VBGR => true,
            else => false,
        };
        const format: Format = if (color) .argb32 else if (antialias) (if (subpixel) .argb32 else .a8) else .a1;

        const metrics = face.*.size.*.metrics;
        var ascent: i32 = undefined;
        var descent: i32 = undefined;
        var height: i32 = undefined;
        if (fi_transform) {
            var v: c.FT_Vector = .{ .x = 0, .y = metrics.descender };
            c.FT_Vector_Transform(&v, &matrix);
            descent = -(try metricPixels(v.y));
            v = .{ .x = 0, .y = metrics.ascender };
            c.FT_Vector_Transform(&v, &matrix);
            ascent = try metricPixels(v.y);
            if (minspace) height = ascent + descent else {
                v = .{ .x = 0, .y = metrics.height };
                c.FT_Vector_Transform(&v, &matrix);
                height = try metricPixels(v.y);
            }
        } else {
            descent = -(try metricPixels(metrics.descender));
            ascent = try metricPixels(metrics.ascender);
            height = if (minspace) ascent + descent else try metricPixels(metrics.height);
        }
        var max_advance_width: i32 = undefined;
        if (char_width != 0) {
            max_advance_width = char_width;
        } else if (fi_transform) {
            var v: c.FT_Vector = .{ .x = metrics.max_advance, .y = 0 };
            c.FT_Vector_Transform(&v, &matrix);
            max_advance_width = try metricPixels(v.x);
        } else max_advance_width = try metricPixels(metrics.max_advance);
        // A matrix that flips the text leaves no line height to draw in.
        if (ascent + descent <= 0) return error.BadPattern;

        // XftFontLoadGlyphs' render mode, which depends only on the font.
        var mode: RenderMode = .mono;
        if (color) mode = .normal;
        if (antialias) mode = switch (rgba) {
            c.FC_RGBA_RGB, c.FC_RGBA_BGR => .lcd,
            c.FC_RGBA_VRGB, c.FC_RGBA_VBGR => .lcd_v,
            else => .normal,
        };

        const glyph_count: u32 = @as(u32, @intCast(face.*.num_glyphs)) + 1;
        const page_count = std.math.divCeil(u32, glyph_count, glyph_page) catch unreachable;
        const pages = try gpa.alloc(?*[glyph_page]?Glyph, page_count * 4);
        errdefer gpa.free(pages);
        @memset(pages, null);
        const font = try gpa.create(Font);
        font.* = .{
            .serial = serials.fetchAdd(1, .monotonic),
            .lib = lib,
            .pattern = pattern,
            .charset = charset,
            .face = face,
            .ascent = ascent,
            .descent = descent,
            .height = height,
            .max_advance_width = max_advance_width,
            .antialias = antialias,
            .rgba = rgba,
            .lcd_filter = lcd_filter,
            .matrix = matrix,
            .load_flags = load_flags,
            .embolden = embolden,
            .spacing = spacing,
            .format = format,
            .mode = mode,
            .transform = fi_transform and mode != .mono,
            .glyph_count = glyph_count,
            .pages = pages,
        };
        return font;
    }

    pub fn deinit(font: *Font) void {
        const gpa = font.lib.gpa;
        for (font.pages) |p| if (p) |page| {
            for (page) |g| if (g) |gl| {
                gpa.free(gl.alpha);
                gpa.free(gl.argb);
            };
            gpa.destroy(page);
        };
        gpa.free(font.pages);
        font.chars.deinit(gpa);
        font.forgetShaped();
        font.shaped.deinit(gpa);
        if (font.hb_font) |h| c.hb_font_destroy(h);
        if (font.fallback) |*fb| {
            for (fb.fonts) |f| if (f) |o| o.deinit();
            gpa.free(fb.fonts);
            fb.chars.deinit(gpa);
            c.FcFontSetDestroy(fb.set);
        }
        if (font.charset) |cs| c.FcCharSetDestroy(cs);
        _ = c.FT_Done_Face(font.face);
        c.FcPatternDestroy(font.pattern);
        gpa.destroy(font);
    }

    /// The font file the pattern matched.
    pub fn file(font: *const Font) [:0]const u8 {
        var f: [*c]c.FcChar8 = null;
        _ = c.FcPatternGetString(font.pattern, c.FC_FILE, 0, &f);
        return std.mem.span(@as([*:0]const u8, @ptrCast(f)));
    }

    /// XftCharIndex: the glyph for a code point, or 0 (.notdef) when the
    /// font lacks it. Only this font is asked, not its fallbacks.
    pub fn charIndex(font: *Font, ucs4: u32) Error!u32 {
        if (!font.hasChar(ucs4)) return 0;
        const gop = try font.chars.getOrPut(font.lib.gpa, ucs4);
        if (!gop.found_existing) gop.value_ptr.* = c.FcFreeTypeCharIndex(font.face, ucs4);
        return gop.value_ptr.*;
    }

    fn hasChar(font: *const Font, ucs4: u32) bool {
        const cs = font.charset orelse return false;
        return c.FcCharSetHasChar(cs, ucs4) != c.FcFalse;
    }

    /// The font a character is drawn with: this font when it has the
    /// character, else the best ranked fallback that does, else this font,
    /// which draws its empty box.
    fn fontFor(font: *Font, ucs4: u32) Error!*Font {
        if (!font.lib.opts.fallback_fonts or font.hasChar(ucs4)) return font;
        const gpa = font.lib.gpa;
        const fb = try font.fallbacks();
        const gop = try fb.chars.getOrPut(gpa, ucs4);
        if (gop.found_existing) return gop.value_ptr.*;
        gop.value_ptr.* = font;
        for (fb.fonts, 0..) |*slot, i| {
            const candidate = fb.set.fonts[i];
            var cs: ?*c.FcCharSet = null;
            if (c.FcPatternGetCharSet(candidate, c.FC_CHARSET, 0, &cs) != c.FcResultMatch or
                c.FcCharSetHasChar(cs, ucs4) == c.FcFalse) continue;
            if (slot.* == null) {
                // The fallback keeps this font's size and rendering.
                const pattern = c.FcFontRenderPrepare(font.lib.config, font.pattern, candidate) orelse {
                    _ = fb.chars.remove(ucs4);
                    return error.OutOfMemory;
                };
                slot.* = Font.open(font.lib, pattern) catch |err| switch (err) {
                    error.OutOfMemory => {
                        _ = fb.chars.remove(ucs4);
                        return err;
                    },
                    else => continue,
                };
            }
            gop.value_ptr.* = slot.*.?;
            break;
        }
        return gop.value_ptr.*;
    }

    /// The fonts fontconfig ranks for this font's family, style and size,
    /// as it ranks them for a name that asks for them.
    fn fallbacks(font: *Font) Error!*Fallback {
        if (font.fallback) |*fb| return fb;
        const lib = font.lib;
        const request = c.FcPatternCreate() orelse return error.OutOfMemory;
        defer c.FcPatternDestroy(request);
        for ([_][*:0]const u8{ c.FC_FAMILY, c.FC_WEIGHT, c.FC_SLANT, c.FC_WIDTH, c.FC_PIXEL_SIZE }) |object| {
            var value: c.FcValue = undefined;
            var i: c_int = 0;
            while (c.FcPatternGet(font.pattern, object, i, &value) == c.FcResultMatch) : (i += 1)
                if (c.FcPatternAdd(request, object, value, c.FcTrue) == c.FcFalse) return error.OutOfMemory;
        }
        if (c.FcConfigSubstitute(lib.config, request, c.FcMatchPattern) == c.FcFalse) return error.OutOfMemory;
        c.FcDefaultSubstitute(request);
        var result: c.FcResult = undefined;
        const set = c.FcFontSort(lib.config, request, c.FcTrue, null, &result) orelse
            c.FcFontSetCreate() orelse return error.OutOfMemory;
        errdefer c.FcFontSetDestroy(set);
        const fonts = try lib.gpa.alloc(?*Font, @intCast(set.*.nfont));
        @memset(fonts, null);
        font.fallback = .{ .set = set, .fonts = fonts };
        return &font.fallback.?;
    }

    /// The glyphs of a UTF-8 string, shaped with HarfBuzz and laid out left
    /// to right. Decoding stops at the first invalid sequence, as Xft's
    /// does. The result is kept for the next time the text is drawn or
    /// measured, and is valid until this font shapes again.
    pub fn shape(font: *Font, text: []const u8) Error!Shaped {
        if (font.shaped.get(text)) |s| return s;
        const gpa = font.lib.gpa;
        const sh = &font.lib.shaping;
        try font.itemize(text);
        sh.glyphs.clearRetainingCapacity();
        var pen_x: i32 = 0;
        var pen_y: i32 = 0;
        const buf = try font.lib.hbBuffer();
        for (sh.order.items) |ri| {
            const r = sh.runs.items[ri];
            c.hb_buffer_clear_contents(buf);
            c.hb_buffer_add_codepoints(buf, sh.cps.items.ptr, @intCast(sh.cps.items.len), @intCast(r.start), @intCast(r.end - r.start));
            c.hb_buffer_set_direction(buf, if (r.level & 1 != 0) c.HB_DIRECTION_RTL else c.HB_DIRECTION_LTR);
            c.hb_buffer_set_script(buf, r.script);
            c.hb_buffer_set_language(buf, c.hb_language_get_default());
            const hf = r.font.hbFont();
            c.hb_shape(hf, buf, null, 0);
            var n: c_uint = 0;
            const infos = c.hb_buffer_get_glyph_infos(buf, &n);
            const positions = c.hb_buffer_get_glyph_positions(buf, &n);
            // Only the special layouts need the rasterizer's metrics.
            // For ordinary text keep the full shaped advance across runs.
            const free = r.font.spacing < c.FC_MONO and !r.font.transform and !r.font.embolden and
                r.font.load_flags & load_vertical_layout == 0 and
                r.font.matrix.xx == 0x10000 and r.font.matrix.xy == 0 and r.font.matrix.yx == 0 and r.font.matrix.yy == 0x10000;
            try sh.glyphs.ensureUnusedCapacity(gpa, n);
            for (infos[0..n], positions[0..n]) |info, pos| {
                const origin = pen_x + if (free) pos.x_offset else 0;
                sh.glyphs.appendAssumeCapacity(.{
                    .font = r.font,
                    .index = info.codepoint,
                    .x = pixels26(origin),
                    .x26 = origin,
                    .y = pixels26(pen_y - if (free) pos.y_offset else 0),
                    .cluster = sh.offsets.items[info.cluster],
                });
                if (free) {
                    pen_x += pos.x_advance;
                    pen_y -= pos.y_advance;
                } else {
                    const g = try r.font.glyph(info.codepoint, 0);
                    pen_x += @as(i32, g.info.x_off) * 64;
                    pen_y += @as(i32, g.info.y_off) * 64;
                }
            }
        }
        if (font.shaped.count() >= shaped_max) font.forgetShaped();
        const key = try gpa.dupe(u8, text);
        errdefer gpa.free(key);
        const glyphs = try gpa.dupe(Placed, sh.glyphs.items);
        errdefer gpa.free(glyphs);
        const result: Shaped = .{ .glyphs = glyphs, .x_off = pixels26(pen_x), .y_off = pixels26(pen_y) };
        try font.shaped.put(gpa, key, result);
        return result;
    }

    fn forgetShaped(font: *Font) void {
        const gpa = font.lib.gpa;
        var it = font.shaped.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.glyphs);
        }
        font.shaped.clearRetainingCapacity();
    }

    fn hbFont(font: *Font) *c.hb_font_t {
        if (font.hb_font) |h| return h;
        // HarfBuzz reads the face, and its hinted advances, through
        // FreeType with the flags the glyphs are loaded with.
        const h = c.hb_ft_font_create_referenced(font.face).?;
        c.hb_ft_font_set_load_flags(h, font.load_flags);
        font.hb_font = h;
        return h;
    }

    /// Splits the text into runs that each have one font, one script and
    /// one direction, in `lib.shaping`, and puts them in the order they
    /// are shown.
    fn itemize(font: *Font, text: []const u8) Error!void {
        const gpa = font.lib.gpa;
        const sh = &font.lib.shaping;
        sh.clear();
        var rest = text;
        var at: u32 = 0;
        var rtl_possible = false;
        while (rest.len > 0) {
            var ucs4: c.FcChar32 = undefined;
            const l = c.FcUtf8ToUcs4(rest.ptr, &ucs4, @intCast(@min(rest.len, std.math.maxInt(c_int))));
            if (l <= 0) break;
            try sh.cps.append(gpa, ucs4);
            try sh.offsets.append(gpa, at);
            if (ucs4 >= 0x0590) rtl_possible = true;
            at += @intCast(l);
            rest = rest[@intCast(l)..];
        }
        try sh.offsets.append(gpa, at);
        const cps = sh.cps.items;
        const n = cps.len;
        if (n == 0) return;

        // Fonts: a mark, joiner or selector stays with the character it
        // belongs to, so a sequence is shaped in one font.
        try sh.fonts.resize(gpa, n);
        for (cps, 0..) |cp, i| {
            sh.fonts.items[i] = if (i > 0 and extendsCluster(cps[i - 1], cp) and
                (sh.fonts.items[i - 1].hasChar(cp) or isFormat(cp) or cps[i - 1] == 0x200d))
                sh.fonts.items[i - 1]
            else
                try font.fontFor(cp);
        }

        // Scripts: a common or inherited character, such as a space or a
        // mark, takes the script of the text around it.
        const uf = c.hb_unicode_funcs_get_default();
        try sh.scripts.resize(gpa, n);
        var last: c.hb_script_t = c.HB_SCRIPT_COMMON;
        for (cps, 0..) |cp, i| {
            const sc = c.hb_unicode_script(uf, cp);
            if (sc != c.HB_SCRIPT_COMMON and sc != c.HB_SCRIPT_INHERITED and sc != c.HB_SCRIPT_UNKNOWN) last = sc;
            sh.scripts.items[i] = if (sc == c.HB_SCRIPT_COMMON or sc == c.HB_SCRIPT_INHERITED or sc == c.HB_SCRIPT_UNKNOWN) last else sc;
        }
        const first = for (sh.scripts.items) |sc| {
            if (sc != c.HB_SCRIPT_COMMON) break sc;
        } else c.HB_SCRIPT_COMMON;
        for (sh.scripts.items) |*sc| {
            if (sc.* != c.HB_SCRIPT_COMMON) break;
            sc.* = first;
        }

        // Levels: the Unicode bidirectional algorithm, with the paragraph's
        // direction from its first strong character. Text with nothing
        // right to left in it skips it.
        try sh.levels.resize(gpa, n);
        @memset(sh.levels.items, 0);
        if (rtl_possible) {
            try sh.types.resize(gpa, n);
            try sh.brackets.resize(gpa, n);
            c.fribidi_get_bidi_types(cps.ptr, @intCast(n), sh.types.items.ptr);
            c.fribidi_get_bracket_types(cps.ptr, @intCast(n), sh.types.items.ptr, sh.brackets.items.ptr);
            var dir: c.FriBidiParType = c.FRIBIDI_PAR_ON;
            if (c.fribidi_get_par_embedding_levels_ex(sh.types.items.ptr, sh.brackets.items.ptr, @intCast(n), &dir, sh.levels.items.ptr) == 0)
                @memset(sh.levels.items, 0);
        }

        var start: usize = 0;
        for (1..n + 1) |i| {
            if (i < n and sh.fonts.items[i] == sh.fonts.items[start] and sh.scripts.items[i] == sh.scripts.items[start] and
                sh.levels.items[i] == sh.levels.items[start]) continue;
            try sh.runs.append(gpa, .{ .start = start, .end = i, .font = sh.fonts.items[start], .script = sh.scripts.items[start], .level = sh.levels.items[start] });
            start = i;
        }

        // Rule L2: from the highest level down to the lowest odd one,
        // reverse each sequence of runs at that level or higher.
        try sh.order.resize(gpa, sh.runs.items.len);
        for (sh.order.items, 0..) |*o, i| o.* = i;
        var high: i8 = 0;
        var low_odd: i8 = std.math.maxInt(i8);
        for (sh.runs.items) |r| {
            high = @max(high, r.level);
            if (r.level & 1 != 0) low_odd = @min(low_odd, r.level);
        }
        var level = high;
        while (level >= low_odd) : (level -= 1) {
            const order = sh.order.items;
            var i: usize = 0;
            while (i < order.len) {
                if (sh.runs.items[order[i]].level < level) {
                    i += 1;
                    continue;
                }
                var j = i;
                while (j < order.len and sh.runs.items[order[j]].level >= level) j += 1;
                std.mem.reverse(usize, order[i..j]);
                i = j;
            }
        }
    }

    /// XftTextExtentsUtf8 of the shaped text: the box its glyphs' pictures
    /// cover, from the pen's start, and the pen's advance.
    pub fn textExtentsUtf8(font: *Font, text: []const u8) Error!GlyphInfo {
        const s = try font.shape(text);
        if (s.glyphs.len == 0) return .{};
        var left: i32 = std.math.maxInt(i32);
        var top: i32 = std.math.maxInt(i32);
        var right: i32 = std.math.minInt(i32);
        var bottom: i32 = std.math.minInt(i32);
        for (s.glyphs) |p| {
            const origin = p.font.rasterOrigin(p.x26);
            const info = (try p.font.glyph(p.index, origin.phase)).info;
            const l = origin.x - info.x;
            const t = p.y - info.y;
            left = @min(left, l);
            top = @min(top, t);
            right = @max(right, l + info.width);
            bottom = @max(bottom, t + info.height);
        }
        return .{
            .x = @truncate(-left),
            .y = @truncate(-top),
            .width = @truncate(@as(u32, @bitCast(right - left))),
            .height = @truncate(@as(u32, @bitCast(bottom - top))),
            .x_off = @truncate(s.x_off),
            .y_off = @truncate(s.y_off),
        };
    }

    /// XftDrawStringUtf8: draws the shaped text with the pen starting at
    /// the baseline point (x, y).
    pub fn drawStringUtf8(font: *Font, canvas: Canvas, color: Color, x: i32, y: i32, text: []const u8) Error!void {
        if (text.len == 0) return;
        const s = try font.shape(text);
        try drawPlaced(canvas, color, x, y, s.glyphs, null);
    }

    // Round only at the device. Four horizontal phases bound the cache
    // while keeping unhinted outlines within 1/8 pixel of their origin.
    fn rasterOrigin(font: *Font, x26: i32) struct { x: i32, phase: u2 } {
        if (!font.antialias or font.load_flags & load_no_hinting == 0 or font.spacing >= c.FC_MONO)
            return .{ .x = pixels26(x26), .phase = 0 };
        const quarter = @divFloor(x26 + 8, 16);
        return .{ .x = @divFloor(quarter, 4), .phase = @intCast(@mod(quarter, 4)) };
    }

    fn glyph(font: *Font, index: u32, phase: u2) Error!*const Glyph {
        const page = &font.pages[index / glyph_page * 4 + phase];
        if (page.* == null) {
            const p = try font.lib.gpa.create([glyph_page]?Glyph);
            @memset(p, null);
            page.* = p;
        }
        const slot = &page.*.?[index % glyph_page];
        if (slot.* == null) slot.* = try font.loadGlyph(index, phase);
        return &slot.*.?;
    }

    /// One glyph of XftFontLoadGlyphs: metrics and the image Xft uploads.
    fn loadGlyph(font: *Font, index: u32, phase: u2) Error!Glyph {
        const gpa = font.lib.gpa;
        const face = font.face;
        _ = c.FT_Library_SetLcdFilter(font.lib.ft, @intCast(font.lcd_filter));
        var err = c.FT_Load_Glyph(face, index, font.load_flags);
        if (err != 0 and font.load_flags & load_no_bitmap != 0)
            err = c.FT_Load_Glyph(face, index, font.load_flags & ~load_no_bitmap);
        // Xft leaves such a glyph's metrics uninitialised; it draws nothing.
        if (err != 0) return .{};

        const slot = face.*.glyph;
        if (font.embolden) c.FT_GlyphSlot_Embolden(slot);
        if (phase != 0 and slot.*.format == c.FT_GLYPH_FORMAT_OUTLINE)
            c.FT_Outline_Translate(&slot.*.outline, @as(c.FT_Pos, phase) * 16, 0);

        var glyph_transform = font.transform;
        if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP) {
            if (c.FT_Render_Glyph(slot, @backingInt(font.mode)) != 0) return .{};
            glyph_transform = false;
        }
        _ = c.FT_Library_SetLcdFilter(font.lib.ft, c.FT_LCD_FILTER_NONE);

        var g: Glyph = .{};
        const vertical = font.load_flags & load_vertical_layout != 0;
        if (font.spacing >= c.FC_MONO) {
            if (font.transform) {
                const max_advance = face.*.size.*.metrics.max_advance;
                var v: c.FT_Vector = if (vertical) .{ .x = 0, .y = -max_advance } else .{ .x = max_advance, .y = 0 };
                c.FT_Vector_Transform(&v, &font.matrix);
                g.info.x_off = roundPixels(v.x);
                g.info.y_off = -%roundPixels(v.y);
            } else {
                const maximum_x: i16 = @truncate(font.max_advance_width);
                const maximum_y: i16 = @truncate(-font.max_advance_width);
                const trimmed_x = roundPixels(slot.*.advance.x);
                const trimmed_y = -%roundPixels(slot.*.advance.y);
                if (vertical) {
                    g.info.y_off = @min(maximum_y, trimmed_y);
                } else {
                    g.info.x_off = @min(maximum_x, trimmed_x);
                }
            }
        } else {
            g.info.x_off = roundPixels(slot.*.advance.x);
            g.info.y_off = -%roundPixels(slot.*.advance.y);
        }

        var m = m3x3_uniform;
        const size = bitmapSize(slot, font.mode, if (glyph_transform) &font.matrix else null, &m) orelse return g;
        g.info.width = @truncate(@as(u32, @bitCast(size.width)));
        g.info.height = @truncate(@as(u32, @bitCast(size.height)));
        if (glyph_transform) {
            const mi = m3x3Invert(&m);
            var v: c.FT_Vector = .{ .x = -slot.*.bitmap_left, .y = slot.*.bitmap_top };
            m3x3Transform(&v, &mi);
            g.info.x = @truncate(v.x);
            g.info.y = @truncate(v.y);
        } else {
            g.info.x = @truncate(-slot.*.bitmap_left);
            g.info.y = @truncate(slot.*.bitmap_top);
        }

        const bit = &slot.*.bitmap;
        const w: usize = g.info.width;
        const h: usize = g.info.height;
        const subpixel = font.mode == .lcd or font.mode == .lcd_v;
        const bgra = bit.pixel_mode == pixel_mode_bgra;
        if (bgra or subpixel) {
            g.argb = try gpa.alloc(u32, w * h);
            @memset(g.argb, 0);
            g.kind = if (bgra) .picture else .argb;
        } else {
            // A colour font's glyph set is ARGB32; Xft uploads a grey
            // bitmap into it with the wrong size, which the server rejects.
            if (font.format == .argb32) return g;
            g.alpha = try gpa.alloc(u8, w * h);
            @memset(g.alpha, 0);
            g.kind = .alpha;
        }
        if (font.mode == .normal and glyph_transform)
            scaledFill(&g, bit, &m)
        else
            fill(&g, bit, font.rgba == c.FC_RGBA_BGR or font.rgba == c.FC_RGBA_VBGR);
        return g;
    }
};

/// _scaled_fill_xrender_bitmap: resamples a bitmap glyph through the
/// inverse of the font matrix.
fn scaledFill(g: *Glyph, src: *const c.FT_Bitmap, m: *const M3x3) void {
    const width: i32 = g.info.width;
    const height: i32 = g.info.height;
    var v: c.FT_Vector = .{ .x = 1, .y = 1 };
    m3x3Transform(&v, m);
    var v0: c.FT_Vector = .{ .x = 0, .y = 0 };
    m3x3Transform(&v0, m);
    const sampling_width: i32 = @intCast(@abs(@divTrunc(v.x - v0.x, 2)));
    const sampling_height: i32 = @intCast(@abs(@divTrunc(v.y - v0.y, 2)));
    const sample_count = (2 * sampling_width + 1) * (2 * sampling_height + 1);
    const src_w: i64 = src.width;
    const src_h: i64 = src.rows;

    var row: i32 = 0;
    while (row < height) : (row += 1) {
        var x: i32 = 0;
        while (x < width) : (x += 1) {
            v = .{ .x = x, .y = row };
            m3x3Transform(&v, m);
            const out: usize = @intCast(row * width + x);
            if (src.pixel_mode == pixel_mode_bgra) {
                if (v.x < -sampling_width or v.x > src_w + sampling_width) continue;
                if (v.y < -sampling_height or v.y > src_h + sampling_height) continue;
            } else {
                if (v.x < 0 or v.x >= src_w) continue;
                if (v.y < 0 or v.y >= src_h) continue;
            }
            switch (src.pixel_mode) {
                pixel_mode_mono => {
                    const line = bitmapRow(src, @intCast(v.y));
                    const sx: usize = @intCast(v.x);
                    if (line[sx >> 3] & (@as(u8, 0x80) >> @intCast(sx & 7)) != 0) g.alpha[out] = 0xff;
                },
                pixel_mode_gray => g.alpha[out] = bitmapRow(src, @intCast(v.y))[@intCast(v.x)],
                pixel_mode_bgra => {
                    var sum = [4]i32{ 0, 0, 0, 0 };
                    var sy = -sampling_height;
                    while (sy < sampling_height + 1) : (sy += 1) {
                        const src_y = v.y + sy;
                        if (src_y < 0 or src_y >= src_h) continue;
                        const line = bitmapRow(src, @intCast(src_y));
                        var sx = -sampling_width;
                        while (sx < sampling_width + 1) : (sx += 1) {
                            const src_x = v.x + sx;
                            if (src_x < 0 or src_x >= src_w) continue;
                            for (0..4) |i| sum[i] += line[@as(usize, @intCast(src_x)) * 4 + i];
                        }
                    }
                    var px: u32 = 0;
                    for (0..4) |i| px |= @as(u32, @as(u8, @truncate(@as(u32, @bitCast(@divTrunc(sum[i], sample_count)))))) << @intCast(8 * i);
                    g.argb[out] = px;
                },
                else => {},
            }
        }
    }
}

/// _fill_xrender_bitmap: converts a rendered bitmap to the glyph set's
/// format (coverage bytes, or ARGB32 with green as alpha for subpixel).
fn fill(g: *Glyph, src: *const c.FT_Bitmap, bgr: bool) void {
    const w: usize = g.info.width;
    const h: usize = g.info.height;
    if (w == 0 or src.buffer == null) return;
    for (0..h) |y| {
        switch (src.pixel_mode) {
            pixel_mode_mono => {
                const line = bitmapRow(src, y);
                for (0..w) |x| {
                    if (line[x >> 3] & (@as(u8, 0x80) >> @intCast(x & 7)) == 0) continue;
                    if (g.kind == .alpha) g.alpha[y * w + x] = 0xff else g.argb[y * w + x] = 0xffffffff;
                }
            },
            pixel_mode_gray => {
                const line = bitmapRow(src, y);
                for (0..w) |x| {
                    if (g.kind == .alpha) {
                        g.alpha[y * w + x] = line[x];
                    } else {
                        const p: u32 = line[x];
                        g.argb[y * w + x] = p * 0x01010101;
                    }
                }
            },
            pixel_mode_bgra => {
                const line = bitmapRow(src, y);
                for (0..w) |x| g.argb[y * w + x] = std.mem.readInt(u32, line[x * 4 ..][0..4], .little);
            },
            pixel_mode_lcd => {
                const line = bitmapRow(src, y);
                for (0..w) |x| {
                    const s = line[x * 3 ..][0..3];
                    const r: u32 = if (bgr) s[2] else s[0];
                    const b: u32 = if (bgr) s[0] else s[2];
                    g.argb[y * w + x] = r << 16 | @as(u32, s[1]) << 8 | b | @as(u32, s[1]) << 24;
                }
            },
            pixel_mode_lcd_v => {
                const l0 = bitmapRow(src, 3 * y);
                const l1 = bitmapRow(src, 3 * y + 1);
                const l2 = bitmapRow(src, 3 * y + 2);
                for (0..w) |x| {
                    const r: u32 = if (bgr) l2[x] else l0[x];
                    const b: u32 = if (bgr) l0[x] else l2[x];
                    g.argb[y * w + x] = r << 16 | @as(u32, l1[x]) << 8 | b | @as(u32, l1[x]) << 24;
                }
            },
            else => {},
        }
    }
}

const M3x3 = [3][3]f64;
const m3x3_uniform: M3x3 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

fn m3x3Transform(v: *c.FT_Vector, m: *const M3x3) void {
    const x: f64 = @floatFromInt(v.x);
    const y: f64 = @floatFromInt(v.y);
    v.x = @intFromFloat(x * m[0][0] + y * m[0][1] + m[0][2] + 0.5);
    v.y = @intFromFloat(x * m[1][0] + y * m[1][1] + m[1][2] + 0.5);
}

fn m3x3Invert(m: *const M3x3) M3x3 {
    var det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]);
    det -= m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]);
    det += m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
    det = 1.0 / det;
    var mi: M3x3 = undefined;
    mi[0][0] = det * (m[1][1] * m[2][2] - m[1][2] * m[2][1]);
    mi[1][0] = det * (m[1][2] * m[2][0] - m[1][0] * m[2][2]);
    mi[2][0] = det * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
    mi[0][1] = det * (m[0][2] * m[2][1] - m[0][1] * m[2][2]);
    mi[1][1] = det * (m[0][0] * m[2][2] - m[0][2] * m[2][0]);
    mi[2][1] = det * (m[0][1] * m[2][0] - m[0][0] * m[2][1]);
    mi[0][2] = det * (m[0][1] * m[1][2] - m[0][2] * m[1][1]);
    mi[1][2] = det * (m[0][2] * m[1][0] - m[0][0] * m[1][2]);
    mi[2][2] = det * (m[0][0] * m[1][1] - m[0][1] * m[1][0]);
    return mi;
}

/// TRUNC(ROUND(v)) of a 26.6 value, cast to short as Xft does.
fn roundPixels(v: c.FT_Pos) i16 {
    return @truncate(((v + 32) & -64) >> 6);
}

/// The size of the converted bitmap (_compute_xrender_bitmap_size), or null
/// when Xft cannot convert this bitmap for the render mode.
fn bitmapSize(slot: c.FT_GlyphSlot, mode: RenderMode, matrix: ?*const c.FT_Matrix, m: *M3x3) ?struct { width: i32, height: i32 } {
    if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP) return null;
    const bit = &slot.*.bitmap;
    var width: i32 = @intCast(bit.width);
    var height: i32 = @intCast(bit.rows);
    if (matrix != null and mode == .normal) {
        const mat = matrix.?;
        var left: i32 = 0;
        var right: i32 = 0;
        var top: i32 = 0;
        var bottom: i32 = 0;
        for (0..2) |xc| for (0..2) |yc| {
            var v: c.FT_Vector = .{ .x = @as(c.FT_Pos, @intCast(xc)) * width, .y = @as(c.FT_Pos, @intCast(yc)) * height };
            c.FT_Vector_Transform(&v, mat);
            const vx: i32 = @truncate(v.x);
            const vy: i32 = @truncate(v.y);
            if (xc == 0 and yc == 0) {
                left = vx;
                right = vx;
                top = vy;
                bottom = vy;
            } else {
                if (left > v.x) left = vx;
                if (right < v.x) right = vx;
                if (bottom > v.y) bottom = vy;
                if (top < v.y) top = vy;
            }
        };
        width = right - left;
        height = top - bottom;

        const mirror: c.FT_Matrix = .{ .xx = 0x10000, .yy = -0x10000, .xy = 0, .yx = 0 };
        var inverse = mat.*;
        c.FT_Matrix_Multiply(&mirror, &inverse);
        _ = c.FT_Matrix_Invert(&inverse);
        c.FT_Matrix_Multiply(&mirror, &inverse);

        var v: c.FT_Vector = .{ .x = 0, .y = 0 };
        c.FT_Vector_Transform(&v, &inverse);
        left = @truncate(v.x);
        bottom = @truncate(v.y);
        v = .{ .x = width, .y = height };
        c.FT_Vector_Transform(&v, &inverse);
        right = @truncate(v.x);
        top = @truncate(v.y);
        left = (right - left) - @as(i32, @intCast(bit.width));
        bottom = (top - bottom) - @as(i32, @intCast(bit.rows));

        m[0][0] = @as(f64, @floatFromInt(inverse.xx)) / 0x10000;
        m[0][1] = @as(f64, @floatFromInt(inverse.xy)) / 0x10000;
        m[1][0] = @as(f64, @floatFromInt(inverse.yx)) / 0x10000;
        m[1][1] = @as(f64, @floatFromInt(inverse.yy)) / 0x10000;
        m[0][2] = @as(f64, @floatFromInt(-left)) / 2;
        m[1][2] = @as(f64, @floatFromInt(-bottom)) / 2;
        m[2][0] = 0;
        m[2][1] = 0;
        m[2][2] = 1;
    }
    switch (bit.pixel_mode) {
        pixel_mode_mono, pixel_mode_gray, pixel_mode_bgra => {},
        pixel_mode_lcd => {
            if (mode != .lcd) return null;
            width = @divTrunc(width, 3);
        },
        pixel_mode_lcd_v => {
            if (mode != .lcd_v) return null;
            height = @divTrunc(height, 3);
        },
        else => return null,
    }
    return .{ .width = width, .height = height };
}

/// The bitmap's rows, top first (Xft assumes a positive pitch).
fn bitmapRow(bit: *const c.FT_Bitmap, y: usize) [*]const u8 {
    return @ptrCast(bit.buffer + @as(usize, @intCast(@as(isize, @intCast(y)) * bit.pitch)));
}

fn setFaceSize(face: c.FT_Face, scalable: bool, xsize: c.FT_F26Dot6, ysize: c.FT_F26Dot6) bool {
    if (scalable) return c.FT_Set_Char_Size(face, xsize, ysize, 0, 0) == 0;
    // Bitmap-only faces: the nearest strike, height first (_XftSetFace).
    const sizes = face.*.available_sizes;
    var best: usize = 0;
    var i: usize = 1;
    while (i < @as(usize, @intCast(face.*.num_fixed_sizes))) : (i += 1) {
        const dy = @abs(ysize - sizes[i].y_ppem);
        const dy_best = @abs(ysize - sizes[best].y_ppem);
        if (dy < dy_best or (dy == dy_best and @abs(xsize - sizes[i].x_ppem) < @abs(xsize - sizes[best].x_ppem)))
            best = i;
    }
    return c.FT_Set_Char_Size(face, sizes[best].x_ppem, sizes[best].y_ppem, 0, 0) == 0 or
        c.FT_Set_Char_Size(face, @as(c.FT_F26Dot6, sizes[best].width) << 6, @as(c.FT_F26Dot6, sizes[best].height) << 6, 0, 0) == 0;
}

/// A glyph placed by shaping: the font it is drawn with, its index in
/// that font, its origin from the pen's start in pixels (y down), and
/// the byte offset in the text of the first character it draws.
pub const Placed = struct {
    font: *Font,
    index: u32,
    x: i32,
    /// Unrounded horizontal origin in 26.6 pixels.
    x26: i32,
    y: i32,
    cluster: u32,
};

/// A string shaped with a font: its glyphs from left to right, and the
/// pen's advance.
pub const Shaped = struct {
    glyphs: []const Placed,
    x_off: i32,
    y_off: i32,
};

/// The scratch space shaping reuses from one string to the next.
const Shaping = struct {
    cps: std.ArrayList(u32) = .empty,
    /// Each code point's byte offset in the text, and the text's length.
    offsets: std.ArrayList(u32) = .empty,
    fonts: std.ArrayList(*Font) = .empty,
    scripts: std.ArrayList(c.hb_script_t) = .empty,
    levels: std.ArrayList(c.FriBidiLevel) = .empty,
    types: std.ArrayList(c.FriBidiCharType) = .empty,
    brackets: std.ArrayList(c.FriBidiBracketType) = .empty,
    runs: std.ArrayList(ShapeRun) = .empty,
    /// The runs' indices in the order they are shown, left to right.
    order: std.ArrayList(usize) = .empty,
    glyphs: std.ArrayList(Placed) = .empty,

    const ShapeRun = struct { start: usize, end: usize, font: *Font, script: c.hb_script_t, level: c.FriBidiLevel };

    fn clear(sh: *Shaping) void {
        inline for (.{ "cps", "offsets", "fonts", "scripts", "levels", "types", "brackets", "runs", "order" }) |f|
            @field(sh, f).clearRetainingCapacity();
    }

    fn deinit(sh: *Shaping, gpa: Allocator) void {
        inline for (.{ "cps", "offsets", "fonts", "scripts", "levels", "types", "brackets", "runs", "order", "glyphs" }) |f|
            @field(sh, f).deinit(gpa);
    }
};

/// 26.6 fixed point to the nearest pixel.
fn pixels26(v: i32) i32 {
    return @divFloor(v + 32, 64);
}

/// Whether `cp` is drawn with the character before it, `prev`: a mark, a
/// joiner or what one joins, a variation selector, an emoji modifier or
/// tag.
fn extendsCluster(prev: u32, cp: u32) bool {
    if (prev == 0x200d or isFormat(cp)) return true;
    if (cp >= 0x1f3fb and cp <= 0x1f3ff) return true;
    return switch (c.hb_unicode_general_category(c.hb_unicode_funcs_get_default(), cp)) {
        c.HB_UNICODE_GENERAL_CATEGORY_NON_SPACING_MARK, c.HB_UNICODE_GENERAL_CATEGORY_SPACING_MARK, c.HB_UNICODE_GENERAL_CATEGORY_ENCLOSING_MARK => true,
        else => false,
    };
}

/// A joiner, variation selector or tag, which no font need have.
fn isFormat(cp: u32) bool {
    return cp == 0x200d or cp == 0x200c or (cp >= 0xfe00 and cp <= 0xfe0f) or
        (cp >= 0xe0100 and cp <= 0xe01ef) or (cp >= 0xe0020 and cp <= 0xe007f);
}

fn decodeAt(s: []const u8, i: usize) struct { cp: u32, len: usize } {
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (i + n > s.len) return .{ .cp = 0xfffd, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..n]) catch return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// The byte offset of the next place after `pos` where the cursor may
/// stop: after a character and the marks, joined characters and
/// selectors that belong with it, so it never splits an accent from its
/// letter or an emoji sequence.
pub fn clusterAfter(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    var d = decodeAt(s, pos);
    var p = pos + d.len;
    var prev = d.cp;
    while (p < s.len) {
        d = decodeAt(s, p);
        if (!extendsCluster(prev, d.cp)) break;
        prev = d.cp;
        p += d.len;
    }
    return p;
}

/// The byte offset of the last place before `pos` where the cursor may
/// stop (see clusterAfter).
pub fn clusterBefore(s: []const u8, pos: usize) usize {
    var p: usize = 0;
    var last: usize = 0;
    while (p < pos and p < s.len) {
        last = p;
        p = clusterAfter(s, p);
    }
    return last;
}

/// With a logical layout, scale x and each fractional origin together.
/// Otherwise x and y are both device coordinates.
fn drawPlaced(canvas: Canvas, color: Color, x: i32, y: i32, glyphs: []const Placed, logical: ?[]const Placed) Error!void {
    const src = [4]u8{
        @truncate(color.red >> 8),
        @truncate(color.green >> 8),
        @truncate(color.blue >> 8),
        @truncate(color.alpha >> 8),
    };
    const b = canvas.bounds();
    for (glyphs, 0..) |p, i| {
        const origin = if (logical) |one| scaled: {
            const offset = @as(f32, @floatFromInt(one[i].x26)) / 64;
            const device = canvas.fdevX(@as(f32, @floatFromInt(x)) + offset);
            break :scaled p.font.rasterOrigin(@intFromFloat(@round(device * 64)));
        } else p.font.rasterOrigin(p.x26);
        const g = try p.font.glyph(p.index, origin.phase);
        if (g.kind == .empty) continue;
        const gx = (if (logical != null) origin.x else x + origin.x) - g.info.x;
        const gy = y + p.y - g.info.y;
        const on: Canvas.Clip = .{ .x0 = @max(b.x0, gx), .y0 = @max(b.y0, gy), .x1 = @min(b.x1, gx + g.info.width), .y1 = @min(b.y1, gy + g.info.height) };
        if (on.x0 >= on.x1 or on.y0 >= on.y1) continue;
        if (canvas.tiled("glyph", on, .{ p.font.serial, p.index, origin.phase, gx, gy, src }, drawGlyph, .{ g, gx, gy, src, on })) continue;
        drawGlyph(canvas, g, gx, gy, src, on);
    }
}

/// `on` is already clipped to the canvas. A tiled replay may narrow it further.
fn drawGlyph(canvas: Canvas, g: *const Glyph, x: i32, y: i32, src: [4]u8, on: Canvas.Clip) void {
    const b = canvas.inPart(on);
    const n: usize = @intCast(b.x1 - b.x0);
    const colours: @Vector(16, u8) = @bitCast(@as([4][4]u8, @splat(src)));
    switch (g.kind) {
        .empty => unreachable,
        inline else => |kind| {
            var row = b.y0;
            while (row < b.y1) : (row += 1) {
                const out = canvas.pixels[(@as(usize, @intCast(row)) * canvas.width + @as(usize, @intCast(b.x0))) * 4 ..];
                const gi = @as(usize, @intCast(row - y)) * g.info.width + @as(usize, @intCast(b.x0 - x));
                if (kind == .picture) {
                    // Colour glyphs supply premultiplied pixels rather than coverage.
                    for (0..n) |i| {
                        const s = glyphPixels(1, kind, g, gi + i);
                        if (@as(u32, @bitCast(s)) != 0) over(out[i * 4 ..][0..4], s, @splat(255));
                    }
                    continue;
                }
                var i: usize = 0;
                while (i + 4 <= n) : (i += 4) {
                    overMasked(16, out[i * 4 ..][0..16], colours, src[3], glyphPixels(4, kind, g, gi + i));
                }
                while (i < n) : (i += 1) {
                    const m = glyphPixels(1, kind, g, gi + i);
                    if (@as(u32, @bitCast(m)) != 0) over(out[i * 4 ..][0..4], src, m);
                }
            }
        },
    }
}

/// Glyph masks or colours in canvas channel order.
fn glyphPixels(comptime n: usize, comptime kind: Glyph.Kind, g: *const Glyph, i: usize) @Vector(n * 4, u8) {
    var mask: [n][4]u8 = undefined;
    if (kind == .alpha) {
        inline for (0..n) |k| mask[k] = @splat(g.alpha[i + k]);
    } else {
        inline for (0..n) |k| {
            const p = g.argb[i + k];
            mask[k] = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), @truncate(p >> 24) };
        }
    }
    return @bitCast(mask);
}

const golden = @import("font/golden.zig");

/// A library that matches fonts as the Xft the golden results came from,
/// with no fallback fonts.
fn testLibrary() !Library {
    return Library.init(std.testing.allocator, .{ .dpi = golden.dpi, .system_config_only = true, .fallback_fonts = false });
}

/// Whether the font file a golden result was recorded with is installed;
/// other machines resolve the same names to other fonts, so a result
/// whose file is missing is skipped.
fn installed(file: []const u8) bool {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{file}, 0) catch return false;
    return c.access(z.ptr, c.R_OK) == 0;
}

/// Skips a test whose expected results come from font/golden.zig unless
/// every font file it was recorded with is installed. Other machines
/// resolve the same names to other fonts.
pub fn skipWithoutGoldenFonts() !void {
    for (golden.patterns) |p| if (!installed(p.file)) return error.SkipZigTest;
}

test "fonts open the files Xft opens, with its metrics" {
    var lib = try testLibrary();
    defer lib.deinit();
    var checked: usize = 0;
    for (golden.patterns) |p| {
        if (!installed(p.file)) continue;
        const f = try lib.openName(p.name);
        defer f.deinit();
        try std.testing.expectEqualStrings(p.file, f.file());
        try std.testing.expectEqual(p.ascent, f.ascent);
        try std.testing.expectEqual(p.descent, f.descent);
        try std.testing.expectEqual(p.height, f.height);
        try std.testing.expectEqual(p.max_advance_width, f.max_advance_width);
        checked += 1;
    }
    if (checked == 0) return error.SkipZigTest;
}

test "characters the font lacks are drawn with the font fontconfig ranks next" {
    const gpa = std.testing.allocator;
    var lib = try Library.init(gpa, .{ .system_config_only = true });
    defer lib.deinit();
    // Liberation Sans has no Braille; DejaVu Sans is the first font after
    // it in fontconfig's ranking that does.
    const font = try lib.openName("Sans:bold:pixelsize=12");
    defer font.deinit();
    const dejavu = try lib.openName("DejaVu Sans:bold:pixelsize=12");
    defer dejavu.deinit();
    if (!std.mem.eql(u8, font.file(), "/usr/share/fonts/liberation-fonts/LiberationSans-Bold.ttf") or
        !std.mem.eql(u8, dejavu.file(), "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf")) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0), try font.charIndex(0x28F6));

    // The Braille cell advances and draws as DejaVu Sans Bold's does, at
    // the same size and weight, between Liberation's letters.
    const letter = (try font.shape("a")).glyphs[0];
    const cell = (try dejavu.shape("\u{28F6}")).glyphs[0];
    const a = c.hb_font_get_glyph_h_advance(font.hbFont(), letter.index);
    const braille = c.hb_font_get_glyph_h_advance(dejavu.hbFont(), cell.index);
    try std.testing.expectEqual(pixels26(a + braille + a), (try font.shape("a\u{28F6}a")).x_off);

    const w = 60;
    const h = 20;
    const got = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(got);
    const want = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(want);
    @memset(got, 0xff);
    @memset(want, 0xff);
    const black: Color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 0xffff };
    try font.drawStringUtf8(.{ .width = w, .height = h, .pixels = got }, black, 2, 14, "a\u{28F6}a");
    const want_canvas: Canvas = .{ .width = w, .height = h, .pixels = want };
    var expected = [_]Placed{ letter, cell, letter };
    expected[1].x26 = a;
    expected[2].x26 = a + braille;
    try drawPlaced(want_canvas, black, 2, 14, &expected, null);
    try std.testing.expectEqualSlices(u8, want, got);
}

test "WINGs font names resolve as WMCreateFont does" {
    var lib = try testLibrary();
    defer lib.deinit();
    for (golden.wm_names) |n| {
        lib.opts.antialiased_text = n.antialiased;
        const f = try lib.createFont(n.input);
        if (n.file != null) {
            const font = f orelse {
                std.debug.print("{s} did not open\n", .{n.input});
                return error.TestUnexpectedResult;
            };
            defer font.release();
            try std.testing.expectEqualStrings(n.name.?, font.name);
            // Fontconfig decides the file, and its choice changes with
            // the fonts installed: the font is the one the name matches.
            const m = try lib.match(font.name.ptr);
            defer c.FcPatternDestroy(m);
            var want: [*c]c.FcChar8 = null;
            try std.testing.expect(c.FcPatternGetString(m, c.FC_FILE, 0, &want) == c.FcResultMatch);
            try std.testing.expectEqualStrings(std.mem.span(@as([*:0]const u8, @ptrCast(want))), font.font.file());
        } else try std.testing.expectEqual(null, f);
    }

    // getFont falls back to "fixed"; fonts opened under one name are shared.
    if (!installed(golden.patterns[0].file)) return;
    lib.opts.antialiased_text = true;
    const fixed = try lib.getFont("Sans:weight=bogus");
    defer fixed.release();
    try std.testing.expectEqualStrings("fixed", fixed.name);
    const title = try lib.getFont("Sans:bold:pixelsize=12");
    defer title.release();
    const again = try lib.getFont("Sans:bold:pixelsize=12");
    defer again.release();
    try std.testing.expectEqual(title, again);
    try std.testing.expectEqual(14, title.height);
    try std.testing.expectEqual(11, title.y);
}

const shaping = @import("font/shaping.zig");

/// The tests' subset of DejaVu Sans (see tools/font-shaping), opened
/// from a file as fontconfig would open it: the glyph indices in
/// shaping.zig are this file's.
const SubsetTest = struct {
    tmp: std.testing.TmpDir,
    path_buf: [std.fs.max_path_bytes:0]u8 = undefined,
    path: [:0]const u8 = "",
    lib: Library,
    font: *Font,

    /// In place: the library must not move while its fonts are open.
    fn init(t: *SubsetTest, px: f64, opts: Library.Options) !void {
        t.tmp = std.testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "subset.ttf", .data = @embedFile("font/testdata/DejaVuSans-subset.ttf") });
        var dir: [std.fs.max_path_bytes]u8 = undefined;
        const n = try t.tmp.dir.realPath(std.testing.io, &dir);
        t.path = try std.fmt.bufPrintSentinel(&t.path_buf, "{s}/subset.ttf", .{dir[0..n]}, 0);
        t.lib = try Library.init(std.testing.allocator, opts);
        errdefer t.lib.deinit();
        t.font = try t.open(px);
    }

    fn open(t: *SubsetTest, px: f64) !*Font {
        const p = c.FcPatternCreate() orelse return error.OutOfMemory;
        _ = c.FcPatternAddString(p, c.FC_FILE, @ptrCast(t.path.ptr));
        _ = c.FcPatternAddDouble(p, c.FC_PIXEL_SIZE, px);
        _ = c.FcConfigSubstitute(t.lib.config, p, c.FcMatchPattern);
        t.lib.defaultSubstitute(p);
        return Font.open(&t.lib, p);
    }

    /// The font as a WMFont, as createFont would make it.
    fn wmFont(t: *SubsetTest) !*WMFont {
        const gpa = t.lib.gpa;
        const wm = try gpa.create(WMFont);
        wm.* = .{
            .lib = &t.lib,
            .font = try t.open(12),
            .name = try gpa.dupeSentinel(u8, "subset", 0),
            .height = @intCast(t.font.ascent + t.font.descent),
            .y = t.font.ascent,
        };
        return wm;
    }

    fn deinit(t: *SubsetTest) void {
        t.font.deinit();
        t.lib.deinit();
        t.tmp.cleanup();
    }
};

fn subsetTest(t: *SubsetTest) !void {
    try t.init(12, .{ .system_config_only = true, .fallback_fonts = false });
}

test "text shapes to the glyphs and clusters HarfBuzz gives" {
    var t: SubsetTest = undefined;
    try subsetTest(&t);
    defer t.deinit();
    for (shaping.shapes) |case| {
        errdefer std.debug.print("shaping \"{s}\"\n", .{case.text});
        const s = try t.font.shape(case.text);
        try std.testing.expectEqual(case.glyphs.len, s.glyphs.len);
        for (case.glyphs, s.glyphs) |want, got| {
            try std.testing.expectEqual(want[0], got.index);
            try std.testing.expectEqual(want[1], got.cluster);
            try std.testing.expectEqual(t.font, got.font);
        }
    }
}

test "text of both directions is laid out in the order fribidi gives" {
    var t: SubsetTest = undefined;
    try subsetTest(&t);
    defer t.deinit();
    for (shaping.bidi) |case| {
        errdefer std.debug.print("laying out \"{s}\"\n", .{case.text});
        // Each byte offset's code point index.
        var cp_at: [64]u16 = undefined;
        var n: u16 = 0;
        var it = std.unicode.Utf8View.initUnchecked(case.text).iterator();
        while (true) : (n += 1) {
            const at = it.i;
            if (it.nextCodepointSlice() == null) break;
            cp_at[at] = n;
        }
        try std.testing.expectEqual(case.ltov.len, n);
        const s = try t.font.shape(case.text);
        // Glyphs left to right are at fribidi's positions left to right; a
        // ligature takes its first character's place.
        try std.testing.expect(s.glyphs.len + 1 >= n);
        var last: u16 = 0;
        for (s.glyphs) |g| {
            const v = case.ltov[cp_at[g.cluster]];
            try std.testing.expect(v >= last);
            last = v;
        }
        try std.testing.expectEqual(n - 1, last);
    }
}

/// A canvas pixel the tests draw over: no two neighbours alike.
fn backdrop(i: usize) u8 {
    return @truncate(i *% 37 +% (i >> 5) *% 11);
}

test "glyphs are blended onto the canvas as FreeType renders them, inside the clip" {
    var t: SubsetTest = undefined;
    try subsetTest(&t);
    defer t.deinit();
    const gpa = std.testing.allocator;
    const f = t.font;
    f.load_flags |= load_no_hinting;
    // A second face of the file, for the reference.
    var face: c.FT_Face = null;
    try std.testing.expectEqual(0, c.FT_New_Face(t.lib.ft, t.path.ptr, 0, &face));
    defer _ = c.FT_Done_Face(face);
    try std.testing.expect(c.FT_Set_Char_Size(face, 12 * 64, 12 * 64, 0, 0) == 0);

    const w = 90;
    const h = 24;
    const got = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(got);
    const want = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(want);
    const colors = [_]Color{
        .{ .red = 0, .green = 0, .blue = 0, .alpha = 0xffff },
        .{ .red = 0xc000, .green = 0x2000, .blue = 0x8000, .alpha = 0xffff },
        // Premultiplied, half see-through.
        .{ .red = 0x6000, .green = 0x1000, .blue = 0x4000, .alpha = 0x8000 },
    };
    const clips = [_]?Canvas.Clip{ null, .{ .x0 = 10, .y0 = 6, .x1 = 47, .y1 = 15 }, .{ .x0 = -4, .y0 = -4, .x1 = 200, .y1 = 11 } };
    // Pens that put glyphs off each edge as well as inside.
    const pens = [_][2]i32{ .{ 3, 16 }, .{ -6, 9 }, .{ 40, 26 } };
    for ([_][]const u8{ "WAVE AV To Yo", "Привет, мир", "سلام عليكم", "q\u{301} ä ậ" }) |text| {
        for (colors) |col| for (clips) |clip| for (pens) |pen| {
            for (got, want, 0..) |*g, *x, i| {
                g.* = backdrop(i);
                x.* = backdrop(i);
            }
            var layers: [w * h]u8 = @splat(0);
            try f.drawStringUtf8(.{ .width = w, .height = h, .pixels = got, .clip = clip }, col, pen[0], pen[1], text);

            const b: Canvas.Clip = if (clip) |k| .{ .x0 = @max(0, k.x0), .y0 = @max(0, k.y0), .x1 = @min(w, k.x1), .y1 = @min(h, k.y1) } else .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h };
            const src = [4]f64{ @floatFromInt(col.red >> 8), @floatFromInt(col.green >> 8), @floatFromInt(col.blue >> 8), @floatFromInt(col.alpha >> 8) };
            for ((try f.shape(text)).glyphs) |p| {
                const q = @divFloor(p.x26 + 8, 16);
                var shift: c.FT_Vector = .{ .x = @mod(q, 4) * 16, .y = 0 };
                c.FT_Set_Transform(face, null, &shift);
                try std.testing.expectEqual(0, c.FT_Load_Glyph(face, p.index, f.load_flags));
                const slot = face.*.glyph;
                try std.testing.expectEqual(0, c.FT_Render_Glyph(slot, @backingInt(f.mode)));
                const bm = slot.*.bitmap;
                const ox = pen[0] + @divFloor(q, 4) + slot.*.bitmap_left;
                const oy = pen[1] + p.y - slot.*.bitmap_top;
                for (0..bm.rows) |r| for (0..bm.width) |col_i| {
                    const px = ox + @as(i32, @intCast(col_i));
                    const py = oy + @as(i32, @intCast(r));
                    if (px < b.x0 or px >= b.x1 or py < b.y0 or py >= b.y1) continue;
                    const cov = bm.buffer[r * @as(usize, @intCast(bm.pitch)) + col_i];
                    const at = @as(usize, @intCast(py)) * w + @as(usize, @intCast(px));
                    if (cov != 0) layers[at] += 1;
                    const m = @as(f64, @floatFromInt(cov)) / 255;
                    const d = want[at * 4 ..][0..4];
                    for (d, src) |*ch, s| {
                        const v = s * m + @as(f64, @floatFromInt(ch.*)) * (1 - src[3] / 255 * m);
                        ch.* = @intFromFloat(@min(255, @round(v)));
                    }
                };
            }
            // Each glyph over a pixel may round it one step apart.
            for (got, want, 0..) |g, x, i| {
                if (@abs(@as(i16, g) - x) > @max(1, layers[i / 4])) {
                    std.debug.print("\"{s}\" at ({}, {}), clip {any}: pixel ({}, {}) channel {} is {}, FreeType gives {}\n", .{ text, pen[0], pen[1], clip, i / 4 % w, i / 4 / w, i % 4, g, x });
                    return error.TestUnexpectedResult;
                }
            }
        };
    }
}

test "kerning pulls pairs together, and fixed-pitch fonts keep their cells" {
    var t: SubsetTest = undefined;
    try subsetTest(&t);
    defer t.deinit();
    const f = t.font;
    f.load_flags |= load_no_hinting;
    var kerned: usize = 0;
    for ([_][2][]const u8{ .{ "A", "V" }, .{ "T", "o" }, .{ "Y", "o" }, .{ "W", "A" } }) |pair| {
        var both: [2]u8 = undefined;
        both = .{ pair[0][0], pair[1][0] };
        const apart = (try f.textExtentsUtf8(pair[0])).x_off + (try f.textExtentsUtf8(pair[1])).x_off;
        const together = (try f.textExtentsUtf8(&both)).x_off;
        try std.testing.expect(together <= apart);
        if (together < apart) kerned += 1;
    }
    try std.testing.expect(kerned >= 2);

    // hb-shape --font-funcs=ft --font-size=768 on the 12 px subset.
    // Rounding each advance loses the fractional parts even without kern.
    const e = try f.textExtentsUtf8("WAVE AV");
    const s = try f.shape("WAVE AV");
    try std.testing.expectEqual(54, e.x_off);
    for (s.glyphs, [_]i32{ 0, 717, 1193, 1718, 2203, 2447, 2923 }) |p, expected| {
        try std.testing.expectEqual(expected, p.x26);
        const origin = f.rasterOrigin(p.x26);
        const g = (try f.glyph(p.index, origin.phase)).info;
        try std.testing.expect(origin.x - g.x >= -@as(i32, e.x));
        try std.testing.expect(origin.x - g.x + g.width <= @as(i32, e.width) - e.x);
    }

    const mono = t.lib.openName("monospace:pixelsize=12") catch return;
    defer mono.deinit();
    if (mono.spacing < c.FC_MONO) return;
    const cell = (try mono.textExtentsUtf8("i")).x_off;
    try std.testing.expectEqual(5 * cell, (try mono.textExtentsUtf8("AVToW")).x_off);
}

test "characters the font lacks split the text into runs of the fonts that have them" {
    const gpa = std.testing.allocator;
    var lib = try Library.init(gpa, .{ .system_config_only = true });
    defer lib.deinit();
    const font = try lib.openName("Sans:pixelsize=12");
    defer font.deinit();
    const text = "a\u{3042}b\u{1F600}c";
    const s = try font.shape(text);
    var clusters: [8]u32 = undefined;
    var n: usize = 0;
    for (s.glyphs) |p| {
        if (n == clusters.len) return error.TestUnexpectedResult;
        clusters[n] = p.cluster;
        n += 1;
        const cp = decodeAt(text, p.cluster).cp;
        // Skip where no installed font has the character.
        if (try p.font.charIndex(cp) == 0) return error.SkipZigTest;
        if (cp < 0x80) try std.testing.expectEqual(font, p.font);
        if (cp > 0x80) try std.testing.expect(p.font != font);
    }
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5, 9 }, clusters[0..n]);
    // The pen advances across the runs without a gap or overlap.
    for (s.glyphs[1..], s.glyphs[0 .. s.glyphs.len - 1]) |p, prev| {
        const advance = if (prev.font.spacing >= c.FC_MONO)
            @as(i32, (try prev.font.glyph(prev.index, 0)).info.x_off) * 64
        else
            c.hb_font_get_glyph_h_advance(prev.font.hbFont(), prev.index);
        try std.testing.expectEqual(prev.x26 + advance, p.x26);
    }
}

test "the cursor and cut text stop only between clusters" {
    // q and an acute, a precomposed a with diaeresis, a thumbs up with a
    // skin tone, x, and a family joined by ZWJs.
    const s = "q\u{301}\u{e4}\u{1F44D}\u{1F3FD}x\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    const stops = [_]usize{ 0, 3, 5, 13, 14, 32 };
    var p: usize = 0;
    for (stops[1..]) |want| {
        p = clusterAfter(s, p);
        try std.testing.expectEqual(want, p);
    }
    try std.testing.expectEqual(s.len, clusterAfter(s, s.len));
    var i = stops.len - 1;
    while (i > 0) : (i -= 1) try std.testing.expectEqual(stops[i - 1], clusterBefore(s, stops[i]));
    // From inside a cluster, the cluster's own start.
    try std.testing.expectEqual(0, clusterBefore(s, 2));
    try std.testing.expectEqual(5, clusterBefore(s, 10));

    var t: SubsetTest = undefined;
    try subsetTest(&t);
    defer t.deinit();
    const wm = try t.wmFont();
    defer wm.release();
    const marks = "Title q\u{301}q\u{301} a\u{308}\u{1EAD}q\u{301} \u{1EAD}\u{1EAD}";
    var bounds: [64]bool = @splat(false);
    p = 0;
    while (p < marks.len) : (p = clusterAfter(marks, p)) bounds[p] = true;
    bounds[marks.len] = true;
    const full = try wm.widthOfString(marks);
    var prev: usize = 0;
    var width: i32 = 0;
    while (width <= full + 1) : (width += 1) {
        const n = try wm.fittingPrefix(marks, width);
        try std.testing.expect(bounds[n]);
        try std.testing.expect(n >= prev);
        prev = n;
        const cut = try shrinkString(std.testing.allocator, wm, marks, width);
        defer std.testing.allocator.free(cut);
        if (std.mem.indexOf(u8, cut, "...")) |dots| {
            const rest = cut[dots + 3 ..];
            try std.testing.expect(rest.len == 0 or bounds[marks.len - rest.len]);
        }
    }
    try std.testing.expectEqual(marks.len, prev);
}

/// pixman's MUL_UN8: x * a / 255, rounded independently in each channel.
fn mul(comptime n: usize, x: @Vector(n, u8), a: @Vector(n, u8)) @Vector(n, u8) {
    const Wide = @Vector(n, u16);
    const t = @as(Wide, x) * @as(Wide, a) + @as(Wide, @splat(0x80));
    return @intCast((t + (t >> @splat(8))) >> @splat(8));
}

fn overMasked(comptime n: usize, d: *[n]u8, src: @Vector(n, u8), alpha: u8, mask: @Vector(n, u8)) void {
    const a = if (alpha == 255) mask else mul(n, @splat(alpha), mask);
    d.* = mul(n, d.*, ~a) +| mul(n, src, mask);
}

/// PictOpOver of src IN mask onto one RGBA pixel, with a per-channel
/// (component alpha) mask as pixman computes it.
fn over(d: *[4]u8, src: [4]u8, m: [4]u8) void {
    overMasked(4, d, src, src[3], m);
}
