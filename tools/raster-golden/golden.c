/* Golden data for src/render/raster from the real libwraster
 * (deps/wmaker-prefix, Window Maker 0.96.0).
 *
 *   golden mkdata DIR   writes the generated PNG and JPEG test files
 *   golden run DIR      prints golden.zig (needs DISPLAY: XPM and colour
 *                       parsing go through XParseColor)
 *
 * Every case here has a twin, in the same order and with the same name, in
 * src/render/raster/golden_test.zig. Images are recorded as size, format
 * and an FNV-1a hash of the pixel bytes. Cases where wrlib reads or writes
 * outside its buffers are left out.
 */
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <X11/Xlib.h>
#include <png.h>
#include <jpeglib.h>
#include <wraster.h>

static Display *dpy;
static RContext *ctx;

/* ---- output ---- */

static uint64_t fnv(uint64_t h, const unsigned char *p, size_t n)
{
	while (n--) {
		h ^= *p++;
		h *= 0x100000001b3ULL;
	}
	return h;
}
#define FNV0 0xcbf29ce484222325ULL

static void emit(const char *name, RImage *img)
{
	if (!img) {
		printf("    .{ .name = \"%s\", .w = 0, .h = 0, .alpha = false, .hash = 0 },\n", name);
		return;
	}
	size_t n = (size_t)img->width * img->height * (img->format == RRGBAFormat ? 4 : 3);
	printf("    .{ .name = \"%s\", .w = %d, .h = %d, .alpha = %s, .hash = 0x%016llx },\n", name, img->width,
	       img->height, img->format == RRGBAFormat ? "true" : "false",
	       (unsigned long long)fnv(FNV0, img->data, n));
}

static void emit_release(const char *name, RImage *img)
{
	emit(name, img);
	if (img)
		RReleaseImage(img);
}

static void emit_bytes(const char *name, const unsigned char *p, size_t n)
{
	printf("    .{ .name = \"%s\", .w = %zu, .h = 1, .alpha = false, .hash = 0x%016llx },\n", name, n,
	       (unsigned long long)fnv(FNV0, p, n));
}

/* ---- inputs ---- */

static uint32_t lcg;
static unsigned char rnd(void)
{
	lcg = lcg * 1103515245u + 12345u;
	return (lcg >> 16) & 0xff;
}

/* An image of pseudo-random bytes; golden_test.zig's mk() matches. */
static RImage *mk(int w, int h, int alpha, uint32_t seed)
{
	RImage *img = RCreateImage(w, h, alpha);
	size_t n = (size_t)w * h * (alpha ? 4 : 3);
	lcg = seed;
	for (size_t i = 0; i < n; i++)
		img->data[i] = rnd();
	return img;
}

static RColor C(int r, int g, int b, int a)
{
	RColor c = { r, g, b, a };
	return c;
}

static char name[256];
#define NAME(...) (snprintf(name, sizeof name, __VA_ARGS__), name)

/* ---- cases ---- */

static const int grad_sizes[][2] = { { 1, 1 }, { 1, 7 }, { 7, 1 }, { 2, 2 }, { 3, 5 }, { 17, 9 },
				     { 64, 20 }, { 300, 19 }, { 5, 300 }, { 2, 9 } };
#define NGS (int)(sizeof grad_sizes / sizeof grad_sizes[0])

static void gradients(void)
{
	RColor pairs[2][2] = { { { 0, 0, 0, 255 }, { 255, 255, 255, 255 } },
			       { { 200, 10, 90, 255 }, { 5, 250, 30, 255 } } };
	for (int s = 2; s <= 4; s++)
		for (int i = 0; i < NGS; i++)
			for (int p = 0; p < 2; p++)
				emit_release(NAME("grad s%d w%d h%d p%d", s, grad_sizes[i][0], grad_sizes[i][1], p),
					     RRenderGradient(grad_sizes[i][0], grad_sizes[i][1], &pairs[p][0],
							     &pairs[p][1], s));

	RColor l0[] = { { 10, 20, 30, 255 } };
	RColor l1[] = { { 255, 0, 0, 255 }, { 0, 0, 255, 255 } };
	RColor l2[] = { { 255, 0, 0, 255 }, { 0, 255, 0, 255 }, { 0, 0, 255, 255 } };
	RColor l3[] = { { 0, 0, 0, 255 }, { 255, 255, 255, 255 }, { 128, 64, 32, 255 }, { 1, 2, 3, 255 }, { 250, 128, 5, 255 } };
	RColor *lists[] = { l0, l1, l2, l3 };
	int counts[] = { 1, 2, 3, 5 };
	for (int s = 2; s <= 4; s++)
		for (int i = 0; i < NGS; i++)
			for (int l = 0; l < 4; l++) {
				RColor *ptrs[8];
				for (int k = 0; k < counts[l]; k++)
					ptrs[k] = &lists[l][k];
				ptrs[counts[l]] = NULL;
				emit_release(NAME("mgrad s%d w%d h%d l%d", s, grad_sizes[i][0], grad_sizes[i][1], l),
					     RRenderMultiGradient(grad_sizes[i][0], grad_sizes[i][1], ptrs, s));
			}

	static const int isz[][2] = { { 1, 1 }, { 5, 9 }, { 20, 33 }, { 64, 64 } };
	static const int th[][2] = { { 1, 1 }, { 2, 3 }, { 5, 1 }, { 3, 0 } };
	RColor c1[2] = { { 10, 200, 30, 255 }, { 240, 5, 100, 255 } };
	RColor c2[2] = { { 0, 0, 0, 255 }, { 255, 255, 255, 255 } };
	for (int i = 0; i < 4; i++)
		for (int t = 0; t < 4; t++)
			emit_release(NAME("igrad w%d h%d t%d", isz[i][0], isz[i][1], t),
				     RRenderInterwovenGradient(isz[i][0], isz[i][1], c1, th[t][0], c2, th[t][1]));
}

static void bevels(void)
{
	static const int sz[][2] = { { 2, 2 }, { 3, 3 }, { 4, 4 }, { 10, 7 }, { 30, 18 } };
	static const int types[] = { -1, 1, 2, 3 };
	RColor a = { 200, 10, 90, 255 }, b = { 5, 250, 30, 255 };
	for (int i = 0; i < 5; i++)
		for (int t = 0; t < 4; t++) {
			RImage *img = RRenderGradient(sz[i][0], sz[i][1], &a, &b, RHorizontalGradient);
			RBevelImage(img, types[t]);
			emit_release(NAME("bevel rgb w%d h%d t%d", sz[i][0], sz[i][1], types[t]), img);
			img = mk(sz[i][0], sz[i][1], 1, 11 + i);
			RBevelImage(img, types[t]);
			emit_release(NAME("bevel rgba w%d h%d t%d", sz[i][0], sz[i][1], types[t]), img);
		}
}

static const RSegment segs[] = {
	{ 0, 0, 22, 16 }, { 22, 0, 0, 16 }, { -5, 3, 30, 10 }, { 3, -4, 10, 40 }, { -10, -10, 5, 8 },
	{ 5, 5, 5, 5 }, { 11, 2, 11, 14 }, { 1, 8, 21, 8 }, { 30, 30, 40, 40 }, { -3, 16, 25, -2 },
	{ 22, 16, 0, 0 }, { 0, 16, 22, 0 },
};
#define NSEGS (int)(sizeof segs / sizeof segs[0])
static const RPoint pts[] = { { 0, 0 }, { 22, 16 }, { 5, 9 }, { -1, 3 }, { 23, 2 }, { 7, 17 }, { 12, 8 } };
static const RPoint inpts[] = { { 0, 0 }, { 22, 16 }, { 5, 9 }, { 12, 8 }, { 5, 9 }, { 22, 0 } };
static const RPoint relpts[] = { { 1, 1 }, { 3, 2 }, { 2, 3 }, { 4, 0 }, { 0, 4 }, { 1, 1 } };
static const RPoint poly[] = { { 2, 2 }, { 20, 3 }, { 15, 15 }, { 2, 2 } };
static const RPoint polyrel[] = { { 2, 2 }, { 5, 1 }, { 0, 6 }, { -4, 0 }, { 3, 3 } };
static const RPoint single[] = { { 4, 5 } };

static void drawing(void)
{
	static const int alphas[] = { 255, 128, 0 };
	for (int a = 0; a < 2; a++) {
		for (int op = 0; op < 5; op++)
			for (int al = 0; al < 3; al++) {
				RImage *img = mk(23, 17, a, 7 + a);
				RColor c = C(200, 100, 50, alphas[al]);
				for (int i = 0; i < NSEGS; i++)
					ROperateLine(img, op, segs[i].x1, segs[i].y1, segs[i].x2, segs[i].y2, &c);
				emit_release(NAME("line a%d op%d al%d", a, op, alphas[al]), img);
			}
		for (int al = 0; al < 2; al++) {
			RImage *img = mk(23, 17, a, 9 + a);
			RColor c = C(30, 60, 220, al ? 100 : 255);
			for (int i = 0; i < NSEGS; i++)
				RDrawLine(img, segs[i].x1, segs[i].y1, segs[i].x2, segs[i].y2, &c);
			emit_release(NAME("drawline a%d al%d", a, al), img);

			img = mk(23, 17, a, 13 + a);
			for (int i = 0; i < 7; i++)
				RPutPixel(img, pts[i].x, pts[i].y, &c);
			emit_release(NAME("putpixel a%d al%d", a, al), img);

			for (int mode = 0; mode < 2; mode++) {
				img = mk(23, 17, a, 15 + a);
				RPutPixels(img, mode ? relpts : pts, mode ? 6 : 7, mode, &c);
				emit_release(NAME("putpixels a%d m%d al%d", a, mode, al), img);
			}
		}
		for (int op = 0; op < 5; op++)
			for (int mode = 0; mode < 2; mode++) {
				RImage *img = mk(23, 17, a, 17 + a);
				RColor c = C(90, 180, 20, 77);
				ROperatePixels(img, op, mode ? relpts : inpts, 6, mode, &c);
				emit_release(NAME("operatepixels a%d op%d m%d", a, op, mode), img);
			}
		for (int mode = 0; mode < 2; mode++)
			for (int l = 0; l < 3; l++) {
				if (l == 2 && mode == 1)
					continue; /* C reads points[-1] */
				RImage *img = mk(23, 17, a, 19 + a);
				RColor c = C(250, 250, 0, 255);
				const RPoint *p = l == 0 ? poly : l == 1 ? polyrel : single;
				int n = l == 0 ? 4 : l == 1 ? 5 : 1;
				RDrawLines(img, p, n, mode, &c);
				emit_release(NAME("drawlines a%d m%d l%d", a, mode, l), img);
			}
		for (int op = 0; op < 5; op++)
			for (int mode = 0; mode < 2; mode++) {
				RImage *img = mk(23, 17, a, 21 + a);
				RColor c = C(40, 80, 160, 150);
				ROperateLines(img, op, mode ? polyrel : poly, mode ? 5 : 4, mode, &c);
				emit_release(NAME("operatelines a%d op%d m%d", a, op, mode), img);
			}
		for (int op = 0; op < 5; op++)
			for (int r = 0; r < 2; r++) {
				RImage *img = mk(23, 17, a, 23 + a);
				RColor c = C(40, 80, 160, 99);
				if (r == 0)
					ROperateRectangle(img, op, 2, 3, 15, 9, &c);
				else
					ROperateRectangle(img, op, -2, -2, 30, 4, &c);
				emit_release(NAME("rect a%d op%d r%d", a, op, r), img);
			}
		{
			RImage *img = mk(23, 17, a, 25 + a);
			RColor c = C(1, 2, 3, 200);
			RDrawSegments(img, segs, NSEGS, &c);
			emit_release(NAME("segs a%d", a), img);
		}
		for (int op = 0; op < 5; op++) {
			RImage *img = mk(23, 17, a, 27 + a);
			RColor c = C(100, 2, 255, 255);
			ROperateSegments(img, op, segs, NSEGS, &c);
			emit_release(NAME("osegs a%d op%d", a, op), img);
		}
		{
			RImage *img = mk(23, 17, a, 29 + a);
			RColor c;
			unsigned char buf[4 * 7 + 7];
			int k = 0;
			for (int i = 0; i < 7; i++) {
				buf[k++] = RGetPixel(img, pts[i].x, pts[i].y, &c);
				if (buf[k - 1]) {
					buf[k++] = c.red;
					buf[k++] = c.green;
					buf[k++] = c.blue;
					buf[k++] = c.alpha;
				}
			}
			emit_bytes(NAME("getpixel a%d", a), buf, k);
			RReleaseImage(img);
		}
	}
}

static const int areas[][6] = { { 0, 0, 13, 11, 0, 0 }, { 2, 3, 5, 4, 6, 5 }, { 0, 0, 13, 11, -3, -2 },
				{ 1, 1, 8, 8, 9, 7 }, { 4, 2, 6, 6, -2, 3 }, { 0, 0, 20, 20, 5, 5 },
				{ 3, 3, 4, 4, 20, 20 } };
#define NAREAS 7
/* RGBA onto RGB with RCopyArea advances an extra row per row. */
static const int copy_areas_rgba_rgb[][6] = { { 0, 0, 3, 1, 0, 0 }, { 2, 1, 4, 3, 1, 1 } };

static void combining(void)
{
	static const int ops[] = { 0, 77, 128, 255 };
	for (int da = 0; da < 2; da++)
		for (int sa = 0; sa < 2; sa++) {
			RImage *d = mk(13, 11, da, 1), *s = mk(13, 11, sa, 2);
			RCombineImages(d, s);
			emit_release(NAME("combine d%d s%d", da, sa), d);
			for (int o = 0; o < 4; o++) {
				d = mk(13, 11, da, 1);
				RCombineImagesWithOpaqueness(d, s, ops[o]);
				emit_release(NAME("combineop d%d s%d o%d", da, sa, ops[o]), d);
			}
			for (int i = 0; i < NAREAS; i++) {
				const int *a = areas[i];
				d = mk(13, 11, da, 1);
				RCombineArea(d, s, a[0], a[1], a[2], a[3], a[4], a[5]);
				emit_release(NAME("carea d%d s%d i%d", da, sa, i), d);
				for (int o = 0; o < 4; o++) {
					d = mk(13, 11, da, 1);
					RCombineAreaWithOpaqueness(d, s, a[0], a[1], a[2], a[3], a[4], a[5], ops[o]);
					emit_release(NAME("careaop d%d s%d i%d o%d", da, sa, i, ops[o]), d);
				}
			}
			int n = (sa && !da) ? 2 : NAREAS;
			for (int i = 0; i < n; i++) {
				const int *a = (sa && !da) ? copy_areas_rgba_rgb[i] : areas[i];
				d = mk(13, 11, da, 1);
				RCopyArea(d, s, a[0], a[1], a[2], a[3], a[4], a[5]);
				emit_release(NAME("copy d%d s%d i%d", da, sa, i), d);
			}
			RReleaseImage(s);
		}

	static const int tsz[][2] = { { 7, 5 }, { 3, 2 }, { 20, 13 }, { 7, 12 }, { 30, 4 } };
	static const int csz[][2] = { { 7, 5 }, { 3, 2 }, { 20, 13 }, { 4, 12 } };
	for (int a = 0; a < 2; a++) {
		RImage *img = mk(13, 11, a, 3);
		RColor c = C(9, 99, 199, 50);
		RCombineImageWithColor(img, &c);
		emit_release(NAME("withcolor a%d", a), img);

		RImage *tile = mk(7, 5, a, 3);
		for (int i = 0; i < 5; i++)
			emit_release(NAME("tiled a%d w%d h%d", a, tsz[i][0], tsz[i][1]),
				     RMakeTiledImage(tile, tsz[i][0], tsz[i][1]));
		c = C(10, 20, 30, 40);
		for (int i = 0; i < 4; i++)
			emit_release(NAME("centered a%d w%d h%d", a, csz[i][0], csz[i][1]),
				     RMakeCenteredImage(tile, csz[i][0], csz[i][1], &c));
		RReleaseImage(tile);

		img = mk(6, 4, a, 4);
		c = C(1, 2, 3, 4);
		RFillImage(img, &c);
		emit_release(NAME("fill a%d", a), img);
		for (int al = 0; al < 2; al++) {
			img = mk(6, 4, a, 5);
			c = C(250, 128, 3, al ? 100 : 255);
			RClearImage(img, &c);
			emit_release(NAME("clear a%d al%d", a, al), img);
		}
		RColor lights[] = { { 0, 0, 0, 200 }, { 0, 0, 0, 64 }, { 10, 20, 30, 150 } };
		for (int i = 0; i < 3; i++) {
			img = mk(6, 4, a, 6);
			RLightImage(img, &lights[i]);
			emit_release(NAME("light a%d i%d", a, i), img);
		}
		static const int sub[][4] = { { 0, 0, 13, 11 }, { 3, 2, 4, 5 }, { 10, 9, 20, 20 } };
		img = mk(13, 11, a, 7);
		for (int i = 0; i < 3; i++)
			emit_release(NAME("sub a%d i%d", a, i), RGetSubImage(img, sub[i][0], sub[i][1], sub[i][2], sub[i][3]));
		emit_release(NAME("clone a%d", a), RCloneImage(img));
		RReleaseImage(img);
	}
}

static void scaling(void)
{
	static const int ssz[][2] = { { 40, 30 }, { 13, 9 }, { 100, 77 }, { 1, 1 }, { 40, 7 }, { 3, 90 } };
	static const int big[][2] = { { 13, 9 }, { 100, 77 }, { 40, 7 }, { 20, 30 } };
	static const int small[][2] = { { 40, 30 }, { 26, 18 } };
	for (int a = 0; a < 2; a++) {
		RImage *src = mk(40, 30, a, 6);
		for (int i = 0; i < 6; i++)
			emit_release(NAME("scale a%d w%d h%d", a, ssz[i][0], ssz[i][1]), RScaleImage(src, ssz[i][0], ssz[i][1]));
		RReleaseImage(src);
	}
	for (int f = 0; f < 6; f++) {
		RContextAttributes attr = { 0 };
		attr.flags = RC_ScalingFilter;
		attr.scaling_filter = f;
		if (!RCreateContext(dpy, DefaultScreen(dpy), &attr)) /* selects the filter */
			exit(1);
		for (int a = 0; a < 2; a++) {
			RImage *src = mk(40, 30, a, 6);
			for (int i = 0; i < 4; i++)
				emit_release(NAME("smooth f%d a%d src0 w%d h%d", f, a, big[i][0], big[i][1]),
					     RSmoothScaleImage(src, big[i][0], big[i][1]));
			RReleaseImage(src);
			src = mk(13, 9, a, 8);
			for (int i = 0; i < 2; i++)
				emit_release(NAME("smooth f%d a%d src1 w%d h%d", f, a, small[i][0], small[i][1]),
					     RSmoothScaleImage(src, small[i][0], small[i][1]));
			RReleaseImage(src);
		}
	}
}

static void hsv(void)
{
	unsigned char *buf = malloc(16 * 16 * 16 * 7);
	size_t k = 0;
	for (int r = 0; r < 256; r += 17)
		for (int g = 0; g < 256; g += 17)
			for (int b = 0; b < 256; b += 17) {
				RColor c = C(r, g, b, 255), back;
				RHSVColor h;
				RRGBtoHSV(&c, &h);
				back.alpha = 9;
				RHSVtoRGB(&h, &back);
				buf[k++] = h.hue & 0xff;
				buf[k++] = h.hue >> 8;
				buf[k++] = h.saturation;
				buf[k++] = h.value;
				buf[k++] = back.red;
				buf[k++] = back.green;
				buf[k++] = back.blue;
			}
	emit_bytes("rgb to hsv", buf, k);
	free(buf);

	static const int sat[] = { 0, 1, 100, 255 }, val[] = { 0, 77, 255 };
	buf = malloc(720 * 4 * 3 * 3);
	k = 0;
	for (int hue = 0; hue < 720; hue++)
		for (int s = 0; s < 4; s++)
			for (int v = 0; v < 3; v++) {
				RHSVColor h = { hue, sat[s], val[v] };
				RColor c;
				RHSVtoRGB(&h, &c);
				buf[k++] = c.red;
				buf[k++] = c.green;
				buf[k++] = c.blue;
			}
	emit_bytes("hsv to rgb", buf, k);
	free(buf);
}

static const char *specs[] = {
	"#abc", "#AbCdEf", "#1234", "#123456789", "#123456789abc", "#", "#ggg", "#12", "#fff", "#FFFFFF",
	"#00000000000g", "rgb:a/bc/def", "RGB:ff/00/80", "Rgb:ff/00/80", "rgb:12345/0/0", "rgb:/0/0",
	"rgb:1/2/3/", "rgb:1/2/3/junk", "rgb:1/2/3 ", "rgb:ff/ff/ff", "rgb:aa/aa/aa", "rgb:80/80/80", "rgb:a/a/a",
	"rgb:aaa/aaa/aaa", "rgb:7/7/7", "rgb:50/50/75", "rgb:a6/a6/b6", "rgb:51/55/61", "rgb:61/61/61",
	"rgb:AB/cd/EF", "rgb:g/0/0", "rgb:1234/5678/9abc", "gray", "Gray", "GRAY", "grey", "gray50", "gray100",
	"grey0", "gray40", "gray90", "gray101", "ghost white", "GhostWhite", "ghostwhite", "ghost  white",
	" white", "white ", "none", "None", "", "light goldenrod", "LightGoldenrod", "x", "DarkSlateGray",
	"dark slate gray", "DARK SLATE GREY", "black", "white", "red", "snow", "yellow green", "navy blue",
	"rebecca purple", "WebGray", "web gray", "x11 gray", "crimson", "DebianRed", "foo:1/2/3",
};
#define NSPECS (int)(sizeof specs / sizeof specs[0])

static int cmpstr(const void *a, const void *b)
{
	return strcmp(*(char *const *)a, *(char *const *)b);
}

static void colors(const char *rgbtxt)
{
	Colormap cmap = DefaultColormap(dpy, DefaultScreen(dpy));
	printf("};\n\npub const Spec = struct { spec: []const u8, rgb: ?[3]u16 };\n");
	printf("pub const specs = [_]Spec{\n");
	for (int i = 0; i < NSPECS; i++) {
		XColor c;
		if (XParseColor(dpy, cmap, specs[i], &c))
			printf("    .{ .spec = \"%s\", .rgb = .{ 0x%04x, 0x%04x, 0x%04x } },\n", specs[i], c.red, c.green, c.blue);
		else
			printf("    .{ .spec = \"%s\", .rgb = null },\n", specs[i]);
	}
	printf("};\n\n");

	/* Every rgb.txt name, lowercased, sorted bytewise and de-duplicated,
	 * parsed as is and in upper case. */
	FILE *f = fopen(rgbtxt, "r");
	if (!f) {
		perror(rgbtxt);
		exit(1);
	}
	char line[256];
	char *names[1024];
	int n = 0;
	while (fgets(line, sizeof line, f)) {
		int r, g, b, off;
		if (line[0] == '!' || sscanf(line, "%d %d %d %n", &r, &g, &b, &off) != 3)
			continue;
		char *s = line + off;
		s[strcspn(s, "\n")] = 0;
		for (char *p = s; *p; p++)
			*p = tolower((unsigned char)*p);
		int dup = 0;
		for (int i = 0; i < n; i++)
			dup |= !strcmp(names[i], s);
		if (!dup)
			names[n++] = strdup(s);
	}
	fclose(f);
	qsort(names, n, sizeof names[0], cmpstr);
	uint64_t h = FNV0;
	for (int i = 0; i < n; i++)
		for (int upper = 0; upper < 2; upper++) {
			char s[256];
			XColor c;
			unsigned char rec[7] = { 0 };
			strcpy(s, names[i]);
			if (upper)
				for (char *p = s; *p; p++)
					*p = toupper((unsigned char)*p);
			if (XParseColor(dpy, cmap, s, &c)) {
				rec[0] = 1;
				rec[1] = c.red >> 8; rec[2] = c.red;
				rec[3] = c.green >> 8; rec[4] = c.green;
				rec[5] = c.blue >> 8; rec[6] = c.blue;
			}
			h = fnv(h, rec, 7);
		}
	printf("pub const name_count = %d;\npub const names_hash = 0x%016llx;\n", n, (unsigned long long)h);
}

/* ---- files ---- */

static const char *files[] = {
	"p_g1.png", "p_g2.png", "p_g4.png", "p_g8.png", "p_g16.png", "p_ga8.png", "p_ga16.png", "p_rgb8.png",
	"p_rgb16.png", "p_rgba8.png", "p_rgba16.png", "p_pal1.png", "p_pal4.png", "p_pal8.png",
	"p_pal8_trns.png", "p_g8_trns.png", "p_rgb8_trns.png", "p_rgb8_gama.png", "p_rgba8_interlaced.png",
	"p_rgb8_bkgd.png", "p_trunc.png", "j_rgb.jpg", "j_gray.jpg", "j_prog.jpg", "j_444.jpg", "j_trunc.jpg",
	"j_bad.jpg", "n_p1.pbm", "n_p1_bad.pbm", "n_p2.pgm", "n_p3.ppm", "n_p4.pbm", "n_p5.pgm", "n_p6.ppm",
	"n_p6_hex.ppm", "n_p6_short.ppm", "n_p3_comment.ppm", "n_p7.ppm", "n_short.ppm", "x_cpp1.xpm",
	"x_cpp2.xpm", "x_cpp3.xpm", "x_words.xpm", "x_none.xpm", "x_keys.xpm", "x_comments.xpm",
	"x_badpixel.xpm", "x_dup.xpm", "x_dup3.xpm", "x_rgb.xpm", "x_empty.xpm", "x_hotspot.xpm",
	"GNUstepGlow.xpm", "tile.xpm", "swtile.png", "Shell.png", "unknown.bin",
};
#define NFILES (int)(sizeof files / sizeof files[0])

static void loaders(const char *dir)
{
	for (int g = 0; g < 2; g++) {
		if (g)
			setenv("DISPLAY_GAMMA", "1.0", 1);
		for (int i = 0; i < NFILES; i++) {
			if (g && strncmp(files[i], "p_", 2))
				continue;
			char path[1024];
			snprintf(path, sizeof path, "%s/%s", dir, files[i]);
			RErrorCode = 0;
			RImage *img = RLoadImage(ctx, path, 0);
			emit(NAME("load g%d %s", g, files[i]), img);
			if (img) {
				printf("    .{ .name = \"bg g%d %s\", .w = %d, .h = %d, .alpha = false, .hash = 0 },\n", g,
				       files[i], img->background.red, img->background.green * 256 + img->background.blue);
				RReleaseImage(img);
			}
		}
	}
	unsetenv("DISPLAY_GAMMA");
}

/* ---- textures: wmaker's wTextureRenderImage on libwraster ---- */

/* texture.c's static bevelImage(image, WREL_MENUENTRY) */
static void menu_entry_bevel(RImage *image)
{
	int width = image->width, height = image->height;
	RColor color = { 80, 80, 80, 0 };
	ROperateLine(image, RAddOperation, 1, 0, width - 2, 0, &color);
	ROperateLine(image, RAddOperation, 0, 0, 0, height - 1, &color);
	color.red = color.green = color.blue = 40;
	ROperateLine(image, RSubtractOperation, width - 1, 0, width - 1, height - 1, &color);
	ROperateLine(image, RSubtractOperation, 1, height - 2, width - 2, height - 2, &color);
	color.red = color.green = color.blue = 0;
	color.alpha = 255;
	RDrawLine(image, 0, height - 1, width - 1, height - 1, &color);
}

/* relief: 0 raised, 1 sunken, 2 flat, 4 icon, 6 menu entry (WREL_*) */
static RImage *relief(RImage *image, int r)
{
	if (r == 4)
		RBevelImage(image, RBEV_RAISED3);
	else if (r == 0)
		RBevelImage(image, RBEV_RAISED2);
	else if (r == 6)
		menu_entry_bevel(image);
	/* WREL_SUNKEN maps to RBEV_SUNKEN, which reaches bevelImage(1): nothing */
	return image;
}

static RImage *solid_image(int w, int h, int r, int g, int b)
{
	RImage *img = RCreateImage(w, h, False);
	RColor c = { r, g, b, 255 };
	RClearImage(img, &c);
	return img;
}

static RImage *load(const char *dir, const char *file)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/%s", dir, file);
	return RLoadImage(ctx, path, 0);
}

static void textures(const char *dir)
{
	static const int reliefs[] = { 0, 1, 2, 4, 6 };
	RColor a6 = { 0xa6, 0xa6, 0xb6, 255 }, c51 = { 0x51, 0x55, 0x61, 255 };
	RColor m0 = { 1, 2, 3, 0 }, m1 = { 200, 30, 30, 0 }, m2 = { 30, 200, 30, 0 }, m3 = { 30, 30, 200, 0 };
	RColor *mcolors[] = { &m0, &m1, &m2, &m3, NULL };
	RColor i1[2] = { { 10, 20, 30, 255 }, { 200, 100, 0, 255 } }, i2[2] = { { 255, 255, 255, 255 }, { 0, 0, 0, 255 } };
	RImage *tile = load(dir, "tile.xpm");
	for (int r = 0; r < 5; r++) {
		int rel = reliefs[r];
		emit_release(NAME("tex solid black r%d", rel), relief(solid_image(300, 22, 0, 0, 0), rel));
		emit_release(NAME("tex solid aa r%d", rel), relief(solid_image(37, 6, 0xaa, 0xaa, 0xaa), rel));
		emit_release(NAME("tex dgradient r%d", rel), relief(RRenderGradient(64, 64, &a6, &c51, RDiagonalGradient), rel));
		emit_release(NAME("tex mvgradient r%d", rel), relief(RRenderMultiGradient(40, 30, &mcolors[1], RVerticalGradient), rel));
		emit_release(NAME("tex mhgradient2 r%d", rel), relief(RRenderMultiGradient(40, 30, &mcolors[2], RHorizontalGradient), rel));
		emit_release(NAME("tex igradient r%d", rel), relief(RRenderInterwovenGradient(30, 20, i1, 2, i2, 3), rel));
		RImage *img = RMakeTiledImage(tile, 150, 70), *grad = RRenderGradient(150, 70, &a6, &c51, RVerticalGradient);
		RCombineImagesWithOpaqueness(img, grad, 100);
		RReleaseImage(grad);
		emit_release(NAME("tex tvgradient r%d", rel), relief(img, rel));
		emit_release(NAME("tex tpixmap r%d", rel), relief(RMakeTiledImage(tile, 100, 30), rel));
		RColor bg = { 0x12, 0x34, 0x56, 255 };
		emit_release(NAME("tex cpixmap r%d", rel), relief(RMakeCenteredImage(tile, 100, 30, &bg), rel));
		emit_release(NAME("tex spixmap r%d", rel), relief(RScaleImage(tile, 20, 10), rel));
	}
	RReleaseImage(tile);

	/* The Dock's tile: IconBack as icon_tile, GNUstepGlow combined into a
	 * copy (icon.c icon_update_pixmap). */
	RImage *dock = relief(RRenderGradient(64, 64, &a6, &c51, RDiagonalGradient), 4);
	RImage *glow = load(dir, "GNUstepGlow.xpm");
	RCombineArea(dock, glow, 0, 0, 64, 64, 0, 0);
	RReleaseImage(glow);
	emit_release("dock tile", dock);
}

/* ---- mkdata ---- */

static void write_png(const char *dir, const char *file, int ctype, int depth, int interlace, int trns,
		      int gama, int bkgd, int truncate)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/%s", dir, file);
	FILE *f = fopen(path, "wb");
	png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
	png_infop info = png_create_info_struct(png);
	png_init_io(png, f);
	int w = 13, h = 7;
	png_set_IHDR(png, info, w, h, depth, ctype, interlace ? PNG_INTERLACE_ADAM7 : PNG_INTERLACE_NONE,
		     PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
	if (ctype == PNG_COLOR_TYPE_PALETTE) {
		png_color pal[256];
		lcg = 99;
		for (int i = 0; i < 256; i++) {
			pal[i].red = rnd();
			pal[i].green = rnd();
			pal[i].blue = rnd();
		}
		png_set_PLTE(png, info, pal, 1 << depth);
		if (trns) {
			png_byte t[4] = { 0, 128, 255, 7 };
			png_set_tRNS(png, info, t, 4, NULL);
		}
	} else if (trns) {
		png_color_16 t = { 0, 37, 37, 37, 37 };
		png_set_tRNS(png, info, NULL, 0, &t);
	}
	if (gama)
		png_set_gAMA(png, info, 1.0 / 1.8);
	if (bkgd) {
		png_color_16 b = { 0, 0x12, 0x56, 0x9a, 0 };
		png_set_bKGD(png, info, &b);
	}
	png_write_info(png, info);
	if (depth == 16)
		png_set_swap(png); /* data below is host order */
	int ch = ctype == PNG_COLOR_TYPE_RGB_ALPHA ? 4 : ctype == PNG_COLOR_TYPE_RGB ? 3 : ctype == PNG_COLOR_TYPE_GRAY_ALPHA ? 2 : 1;
	size_t rowbytes = ((size_t)w * ch * depth + 7) / 8;
	png_bytep rows[7];
	lcg = 1234 + ctype * 31 + depth;
	for (int y = 0; y < h; y++) {
		rows[y] = malloc(rowbytes);
		for (size_t x = 0; x < rowbytes; x++)
			rows[y][x] = rnd();
		if (trns && ctype != PNG_COLOR_TYPE_PALETTE && depth == 8)
			for (size_t x = 0; x < rowbytes; x += 3 * ch)
				rows[y][x] = 37, rows[y][x + (ch > 1)] = 37, rows[y][x + (ch > 2 ? 2 : 0)] = 37;
	}
	png_write_image(png, rows);
	png_write_end(png, info);
	png_destroy_write_struct(&png, &info);
	fclose(f);
	for (int y = 0; y < h; y++)
		free(rows[y]);
	if (truncate) {
		f = fopen(path, "rb");
		unsigned char buf[4096];
		size_t n = fread(buf, 1, sizeof buf, f);
		fclose(f);
		f = fopen(path, "wb");
		fwrite(buf, 1, n * 2 / 3, f);
		fclose(f);
	}
}

static void write_jpeg(const char *dir, const char *file, int gray, int progressive, int h444, int truncate)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/%s", dir, file);
	FILE *f = fopen(path, "wb");
	struct jpeg_compress_struct cinfo;
	struct jpeg_error_mgr jerr;
	cinfo.err = jpeg_std_error(&jerr);
	jpeg_create_compress(&cinfo);
	jpeg_stdio_dest(&cinfo, f);
	cinfo.image_width = 21;
	cinfo.image_height = 13;
	cinfo.input_components = gray ? 1 : 3;
	cinfo.in_color_space = gray ? JCS_GRAYSCALE : JCS_RGB;
	jpeg_set_defaults(&cinfo);
	jpeg_set_quality(&cinfo, 80, TRUE);
	if (progressive)
		jpeg_simple_progression(&cinfo);
	if (h444 && !gray) {
		cinfo.comp_info[0].h_samp_factor = 1;
		cinfo.comp_info[0].v_samp_factor = 1;
	}
	jpeg_start_compress(&cinfo, TRUE);
	unsigned char row[21 * 3];
	for (int y = 0; y < 13; y++) {
		for (int x = 0; x < 21 * cinfo.input_components; x++)
			row[x] = (x * 11 + y * 19 + (x * y) % 7 * 23) & 0xff;
		JSAMPROW r = row;
		jpeg_write_scanlines(&cinfo, &r, 1);
	}
	jpeg_finish_compress(&cinfo);
	jpeg_destroy_compress(&cinfo);
	fclose(f);
	if (truncate) {
		f = fopen(path, "rb");
		unsigned char buf[8192];
		size_t n = fread(buf, 1, sizeof buf, f);
		fclose(f);
		f = fopen(path, "wb");
		if (truncate == 1) {
			fwrite(buf, 1, n / 2, f);
		} else {
			/* a bad marker right after SOI */
			buf[2] = 0xff;
			buf[3] = 0x01;
			fwrite(buf, 1, n, f);
		}
		fclose(f);
	}
}

static void mkdata(const char *dir)
{
	write_png(dir, "p_g1.png", PNG_COLOR_TYPE_GRAY, 1, 0, 0, 0, 0, 0);
	write_png(dir, "p_g2.png", PNG_COLOR_TYPE_GRAY, 2, 0, 0, 0, 0, 0);
	write_png(dir, "p_g4.png", PNG_COLOR_TYPE_GRAY, 4, 0, 0, 0, 0, 0);
	write_png(dir, "p_g8.png", PNG_COLOR_TYPE_GRAY, 8, 0, 0, 0, 0, 0);
	write_png(dir, "p_g16.png", PNG_COLOR_TYPE_GRAY, 16, 0, 0, 0, 0, 0);
	write_png(dir, "p_ga8.png", PNG_COLOR_TYPE_GRAY_ALPHA, 8, 0, 0, 0, 0, 0);
	write_png(dir, "p_ga16.png", PNG_COLOR_TYPE_GRAY_ALPHA, 16, 0, 0, 0, 0, 0);
	write_png(dir, "p_rgb8.png", PNG_COLOR_TYPE_RGB, 8, 0, 0, 0, 0, 0);
	write_png(dir, "p_rgb16.png", PNG_COLOR_TYPE_RGB, 16, 0, 0, 0, 0, 0);
	write_png(dir, "p_rgba8.png", PNG_COLOR_TYPE_RGB_ALPHA, 8, 0, 0, 0, 0, 0);
	write_png(dir, "p_rgba16.png", PNG_COLOR_TYPE_RGB_ALPHA, 16, 0, 0, 0, 0, 0);
	write_png(dir, "p_pal1.png", PNG_COLOR_TYPE_PALETTE, 1, 0, 0, 0, 0, 0);
	write_png(dir, "p_pal4.png", PNG_COLOR_TYPE_PALETTE, 4, 0, 0, 0, 0, 0);
	write_png(dir, "p_pal8.png", PNG_COLOR_TYPE_PALETTE, 8, 0, 0, 0, 0, 0);
	write_png(dir, "p_pal8_trns.png", PNG_COLOR_TYPE_PALETTE, 8, 0, 1, 0, 0, 0);
	write_png(dir, "p_g8_trns.png", PNG_COLOR_TYPE_GRAY, 8, 0, 1, 0, 0, 0);
	write_png(dir, "p_rgb8_trns.png", PNG_COLOR_TYPE_RGB, 8, 0, 1, 0, 0, 0);
	write_png(dir, "p_rgb8_gama.png", PNG_COLOR_TYPE_RGB, 8, 0, 0, 1, 0, 0);
	write_png(dir, "p_rgba8_interlaced.png", PNG_COLOR_TYPE_RGB_ALPHA, 8, 1, 0, 0, 0, 0);
	write_png(dir, "p_rgb8_bkgd.png", PNG_COLOR_TYPE_RGB, 8, 0, 0, 0, 1, 0);
	write_png(dir, "p_trunc.png", PNG_COLOR_TYPE_RGB, 8, 0, 0, 0, 0, 1);
	write_jpeg(dir, "j_rgb.jpg", 0, 0, 0, 0);
	write_jpeg(dir, "j_gray.jpg", 1, 0, 0, 0);
	write_jpeg(dir, "j_prog.jpg", 0, 1, 0, 0);
	write_jpeg(dir, "j_444.jpg", 0, 0, 1, 0);
	write_jpeg(dir, "j_trunc.jpg", 0, 0, 0, 1);
	write_jpeg(dir, "j_bad.jpg", 0, 0, 0, 2);
}

int main(int argc, char **argv)
{
	if (argc == 3 && !strcmp(argv[1], "mkdata")) {
		mkdata(argv[2]);
		return 0;
	}
	if (argc != 4 || strcmp(argv[1], "run")) {
		fprintf(stderr, "usage: %s mkdata DIR | run DIR RGB_TXT\n", argv[0]);
		return 2;
	}
	/* No image cache: the second PNG pass changes DISPLAY_GAMMA. */
	setenv("RIMAGE_CACHE", "0", 1);
	dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "cannot open display\n");
		return 1;
	}
	RContextAttributes attr = { 0 };
	ctx = RCreateContext(dpy, DefaultScreen(dpy), &attr);

	printf("//! Generated by tools/raster-golden from libwraster (Window Maker 0.96.0,\n");
	printf("//! deps/wmaker-prefix) on rootful Xwayland. Do not edit.\n\n");
	printf("pub const Case = struct { name: []const u8, w: u32, h: u32, alpha: bool, hash: u64 };\n");
	printf("pub const cases = [_]Case{\n");
	gradients();
	bevels();
	drawing();
	combining();
	scaling();
	hsv();
	loaders(argv[2]);
	textures(argv[2]);
	colors(argv[3]);
	return 0;
}
