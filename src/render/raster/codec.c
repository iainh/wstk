/* Image decoding: PNG and JPEG ported from wrlib's load_png.c and
 * load_jpeg.c (Window Maker 0.96.0, Copyright (c) 1997-2003 Alfredo K.
 * Kojima); TIFF, WebP and SVG through libtiff, libwebp and librsvg.
 * SPDX-License-Identifier: GPL-2.0-or-later */
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "codec.h"

/* Each format's decoder is compiled in unless WS_RASTER_NO_<FORMAT> is
 * defined; then it is a stub that returns WS_RASTER_UNSUPPORTED, and a
 * program need not link its library. build.zig defines them for the
 * formats a program did not ask for. */
#ifndef WS_RASTER_NO_PNG
#include <png.h>
#endif
#ifndef WS_RASTER_NO_JPEG
#include <jpeglib.h>
#endif
#ifndef WS_RASTER_NO_TIFF
#include <tiffio.h>
#endif
#ifndef WS_RASTER_NO_WEBP
#include <webp/decode.h>
#endif
#ifndef WS_RASTER_NO_SVG
#include <librsvg/rsvg.h>
#endif

#ifndef WS_RASTER_NO_PNG

/* libpng reads the file from memory through this. */
struct png_source {
	const uint8_t *data;
	size_t len, pos;
};

static void png_read_source(png_structp png, png_bytep buf, size_t n)
{
	struct png_source *src = png_get_io_ptr(png);

	if (n > src->len - src->pos)
		png_error(png, "unexpected end of file");
	memcpy(buf, src->data + src->pos, n);
	src->pos += n;
}

int ws_raster_decode_png(const uint8_t *data_in, size_t len, double sgamma, struct ws_raster_decoded *out)
{
	struct png_source src = { data_in, len, 0 };
	png_structp png;
	png_infop pinfo, einfo;
	png_color_16p bkcolor;
	double gamma;
	png_uint_32 width, height, y;
	int depth, junk, color_type;
	png_bytep *volatile rows = NULL;
	volatile int alpha;
	uint8_t *volatile data = NULL;
	size_t rowbytes;

	memset(out, 0, sizeof(*out));
	png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
	if (!png)
		return WS_RASTER_NOMEMORY;
	pinfo = png_create_info_struct(png);
	einfo = pinfo ? png_create_info_struct(png) : NULL;
	if (!einfo) {
		png_destroy_read_struct(&png, pinfo ? &pinfo : NULL, NULL);
		return WS_RASTER_NOMEMORY;
	}
	if (setjmp(png_jmpbuf(png))) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		if (rows) {
			for (y = 0; y < height; y++)
				free(rows[y]);
			free(rows);
		}
		free(data);
		return WS_RASTER_INTERNAL;
	}
	png_set_read_fn(png, &src, png_read_source);
	png_read_info(png, pinfo);
	png_get_IHDR(png, pinfo, &width, &height, &depth, &color_type, &junk, &junk, &junk);
	if (width < 1 || height < 1) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		return WS_RASTER_BADIMAGEFILE;
	}
	if (png_get_valid(png, pinfo, PNG_INFO_tRNS))
		alpha = 1;
	else
		alpha = (color_type & PNG_COLOR_MASK_ALPHA) != 0;
	/* RCreateImage's limit */
	if (width > 20000 || height > 20000) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		return WS_RASTER_NOMEMORY;
	}

	if (color_type == PNG_COLOR_TYPE_PALETTE && depth <= 8)
		png_set_expand(png);
	if (color_type == PNG_COLOR_TYPE_GRAY && depth <= 8)
		png_set_expand(png);
	if (png_get_valid(png, pinfo, PNG_INFO_tRNS))
		png_set_expand(png);
	if (depth == 16)
		png_set_strip_16(png);
	if (color_type == PNG_COLOR_TYPE_GRAY || color_type == PNG_COLOR_TYPE_GRAY_ALPHA)
		png_set_gray_to_rgb(png);
	if (png_get_gAMA(png, pinfo, &gamma))
		png_set_gamma(png, sgamma, gamma);
	else
		png_set_gamma(png, sgamma, 0.45);
	png_set_interlace_handling(png);
	png_read_update_info(png, pinfo);

	if (png_get_bKGD(png, pinfo, &bkcolor)) {
		out->has_background = 1;
		out->bg_red = bkcolor->red >> 8;
		out->bg_green = bkcolor->green >> 8;
		out->bg_blue = bkcolor->blue >> 8;
	}

	rowbytes = png_get_rowbytes(png, pinfo);
	rows = calloc(height, sizeof(png_bytep));
	data = malloc((size_t)width * height * (alpha ? 4 : 3) + 4);
	if (!rows || !data)
		png_error(png, "out of memory");
	for (y = 0; y < height; y++) {
		rows[y] = malloc(rowbytes);
		if (!rows[y])
			png_error(png, "out of memory");
	}
	png_read_image(png, rows);
	png_read_end(png, einfo);
	png_destroy_read_struct(&png, &pinfo, &einfo);

	/* wrlib copies width*channels bytes of each row whatever libpng
	 * produced; the transforms above always give 8-bit RGB(A) here. */
	for (y = 0; y < height; y++) {
		size_t line = (size_t)width * (alpha ? 4 : 3);
		memcpy(data + y * line, rows[y], line < rowbytes ? line : rowbytes);
		free(rows[y]);
	}
	free(rows);
	out->width = width;
	out->height = height;
	out->alpha = alpha;
	out->data = data;
	return WS_RASTER_OK;
}

int ws_raster_save_png(const char *path, uint32_t width, uint32_t height, int alpha, const uint8_t *data,
	const char *const *text, int ntext)
{
	FILE *volatile f;
	png_structp png;
	png_infop info;
	size_t line = (size_t)width * (alpha ? 4 : 3);
	uint32_t y;

	f = fopen(path, "wb");
	if (!f)
		return WS_RASTER_OPEN;
	png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
	info = png ? png_create_info_struct(png) : NULL;
	if (!info) {
		png_destroy_write_struct(&png, NULL);
		fclose(f);
		remove(path);
		return WS_RASTER_NOMEMORY;
	}
	if (setjmp(png_jmpbuf(png))) {
		png_destroy_write_struct(&png, &info);
		fclose(f);
		remove(path);
		return WS_RASTER_INTERNAL;
	}
	png_init_io(png, f);
	png_set_IHDR(png, info, width, height, 8, alpha ? PNG_COLOR_TYPE_RGB_ALPHA : PNG_COLOR_TYPE_RGB,
		PNG_INTERLACE_NONE, PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
	for (int i = 0; i < ntext; i++) {
		png_text t;
		memset(&t, 0, sizeof t);
		t.compression = PNG_TEXT_COMPRESSION_NONE;
		t.key = (png_charp)text[2 * i];
		t.text = (png_charp)text[2 * i + 1];
		png_set_text(png, info, &t, 1);
	}
	png_write_info(png, info);
	for (y = 0; y < height; y++)
		png_write_row(png, (png_const_bytep)(data + y * line));
	png_write_end(png, info);
	png_destroy_write_struct(&png, &info);
	if (fclose(f) != 0) {
		remove(path);
		return WS_RASTER_INTERNAL;
	}
	return WS_RASTER_OK;
}

#else
int ws_raster_decode_png(const uint8_t *data, size_t len, double sgamma, struct ws_raster_decoded *out)
{
	(void)data;
	(void)len;
	(void)sgamma;
	(void)out;
	return WS_RASTER_UNSUPPORTED;
}

int ws_raster_save_png(const char *path, uint32_t width, uint32_t height, int alpha, const uint8_t *data,
	const char *const *text, int ntext)
{
	(void)path;
	(void)width;
	(void)height;
	(void)alpha;
	(void)data;
	(void)text;
	(void)ntext;
	return WS_RASTER_UNSUPPORTED;
}
#endif /* WS_RASTER_NO_PNG */

#ifndef WS_RASTER_NO_JPEG
struct jpeg_err {
	struct jpeg_error_mgr pub;
	jmp_buf jmp;
};

static void jpeg_exit(j_common_ptr cinfo)
{
	struct jpeg_err *err = (struct jpeg_err *)cinfo->err;
	(*cinfo->err->output_message)(cinfo);
	longjmp(err->jmp, 1);
}

int ws_raster_decode_jpeg(const uint8_t *src, size_t len, struct ws_raster_decoded *out)
{
	struct jpeg_decompress_struct cinfo;
	struct jpeg_err jerr;
	uint8_t *volatile data = NULL;
	JSAMPROW volatile row = NULL;
	JSAMPROW buffer[1];
	uint8_t *ptr;
	JDIMENSION i;
	int rc = WS_RASTER_OK;

	memset(out, 0, sizeof(*out));
	cinfo.err = jpeg_std_error(&jerr.pub);
	jerr.pub.error_exit = jpeg_exit;
	if (setjmp(jerr.jmp)) {
		jpeg_destroy_decompress(&cinfo);
		free(row);
		free(data);
		return WS_RASTER_INTERNAL;
	}
	jpeg_create_decompress(&cinfo);
	jpeg_mem_src(&cinfo, (unsigned char *)src, len);
	jpeg_read_header(&cinfo, TRUE);
	if (cinfo.image_width < 1 || cinfo.image_height < 1) {
		rc = WS_RASTER_BADIMAGEFILE;
		goto done;
	}
	if (cinfo.image_width > 20000 || cinfo.image_height > 20000) {
		rc = WS_RASTER_NOMEMORY;
		goto done;
	}
	row = malloc((size_t)cinfo.image_width * cinfo.num_components);
	data = malloc((size_t)cinfo.image_width * cinfo.image_height * 3 + 4);
	if (!row || !data) {
		rc = WS_RASTER_NOMEMORY;
		goto done;
	}
	buffer[0] = row;
	cinfo.out_color_space = cinfo.jpeg_color_space == JCS_GRAYSCALE ? JCS_GRAYSCALE : JCS_RGB;
	cinfo.quantize_colors = FALSE;
	cinfo.do_fancy_upsampling = FALSE;
	cinfo.do_block_smoothing = FALSE;
	jpeg_calc_output_dimensions(&cinfo);
	jpeg_start_decompress(&cinfo);
	ptr = data;
	while (cinfo.output_scanline < cinfo.output_height) {
		jpeg_read_scanlines(&cinfo, buffer, 1);
		if (cinfo.out_color_space == JCS_RGB) {
			memcpy(ptr, row, (size_t)cinfo.image_width * 3);
			ptr += (size_t)cinfo.image_width * 3;
		} else {
			for (i = 0; i < cinfo.image_width; i++) {
				*ptr++ = row[i];
				*ptr++ = row[i];
				*ptr++ = row[i];
			}
		}
	}
	jpeg_finish_decompress(&cinfo);
	out->width = cinfo.image_width;
	out->height = cinfo.image_height;
	out->data = data;
	data = NULL;
done:
	jpeg_destroy_decompress(&cinfo);
	free(row);
	free(data);
	return rc;
}

#else
int ws_raster_decode_jpeg(const uint8_t *data, size_t len, struct ws_raster_decoded *out)
{
	(void)data;
	(void)len;
	(void)out;
	return WS_RASTER_UNSUPPORTED;
}
#endif /* WS_RASTER_NO_JPEG */

#if !defined(WS_RASTER_NO_TIFF) || !defined(WS_RASTER_NO_SVG)
/* Turns premultiplied RGBA into straight RGBA in place. */
static void unpremultiply(uint8_t *p, size_t n)
{
	size_t i;

	for (i = 0; i < n; i++, p += 4) {
		unsigned a = p[3];
		if (a == 0 || a == 255)
			continue;
		p[0] = p[0] * 255 / a > 255 ? 255 : p[0] * 255 / a;
		p[1] = p[1] * 255 / a > 255 ? 255 : p[1] * 255 / a;
		p[2] = p[2] * 255 / a > 255 ? 255 : p[2] * 255 / a;
	}
}

#endif

#ifndef WS_RASTER_NO_TIFF
/* libtiff reads the file from memory through these. */
struct tiff_source {
	const uint8_t *data;
	toff_t len, pos;
};

static tmsize_t tiff_read(thandle_t h, void *buf, tmsize_t n)
{
	struct tiff_source *src = h;

	if (n < 0)
		return -1;
	if ((toff_t)n > src->len - src->pos)
		n = (tmsize_t)(src->len - src->pos);
	memcpy(buf, src->data + src->pos, (size_t)n);
	src->pos += (toff_t)n;
	return n;
}

static tmsize_t tiff_write(thandle_t h, void *buf, tmsize_t n)
{
	(void)h;
	(void)buf;
	(void)n;
	return -1;
}

static toff_t tiff_seek(thandle_t h, toff_t off, int whence)
{
	struct tiff_source *src = h;
	toff_t base = whence == SEEK_CUR ? src->pos : whence == SEEK_END ? src->len : 0;

	if (off > (toff_t)-1 - base)
		return (toff_t)-1;
	src->pos = base + off > src->len ? src->len : base + off;
	return src->pos;
}

static int tiff_close(thandle_t h)
{
	(void)h;
	return 0;
}

static toff_t tiff_size(thandle_t h)
{
	return ((struct tiff_source *)h)->len;
}

static int tiff_map(thandle_t h, void **base, toff_t *size)
{
	struct tiff_source *src = h;

	*base = (void *)src->data;
	*size = src->len;
	return 1;
}

static void tiff_unmap(thandle_t h, void *base, toff_t size)
{
	(void)h;
	(void)base;
	(void)size;
}

int ws_raster_decode_tiff(const uint8_t *src_data, size_t len, struct ws_raster_decoded *out)
{
	struct tiff_source src = { src_data, len, 0 };
	TIFF *tif;
	uint32_t width = 0, height = 0, *raster, i;
	uint16_t extra = 0, *info = NULL;
	uint8_t *data;
	int alpha;
	size_t n;

	memset(out, 0, sizeof(*out));
	TIFFSetWarningHandler(NULL);
	TIFFSetErrorHandler(NULL);
	tif = TIFFClientOpen("image", "r", &src, tiff_read, tiff_write, tiff_seek, tiff_close, tiff_size, tiff_map, tiff_unmap);
	if (!tif)
		return WS_RASTER_BADIMAGEFILE;
	TIFFGetField(tif, TIFFTAG_IMAGEWIDTH, &width);
	TIFFGetField(tif, TIFFTAG_IMAGELENGTH, &height);
	TIFFGetFieldDefaulted(tif, TIFFTAG_EXTRASAMPLES, &extra, &info);
	alpha = extra == 1 && (info[0] == EXTRASAMPLE_ASSOCALPHA || info[0] == EXTRASAMPLE_UNASSALPHA);
	if (width < 1 || height < 1) {
		TIFFClose(tif);
		return WS_RASTER_BADIMAGEFILE;
	}
	if (width > 20000 || height > 20000) {
		TIFFClose(tif);
		return WS_RASTER_NOMEMORY;
	}
	n = (size_t)width * height;
	raster = _TIFFmalloc(n * sizeof(uint32_t));
	data = malloc(n * (alpha ? 4 : 3) + 4);
	if (!raster || !data) {
		_TIFFfree(raster);
		free(data);
		TIFFClose(tif);
		return WS_RASTER_NOMEMORY;
	}
	if (!TIFFReadRGBAImageOriented(tif, width, height, raster, ORIENTATION_TOPLEFT, 0)) {
		_TIFFfree(raster);
		free(data);
		TIFFClose(tif);
		return WS_RASTER_BADIMAGEFILE;
	}
	TIFFClose(tif);
	for (i = 0; i < n; i++) {
		uint8_t *p = data + (size_t)i * (alpha ? 4 : 3);
		p[0] = TIFFGetR(raster[i]);
		p[1] = TIFFGetG(raster[i]);
		p[2] = TIFFGetB(raster[i]);
		if (alpha)
			p[3] = TIFFGetA(raster[i]);
	}
	_TIFFfree(raster);
	/* The RGBA interface gives associated (premultiplied) alpha. */
	if (alpha)
		unpremultiply(data, n);
	out->width = width;
	out->height = height;
	out->alpha = alpha;
	out->data = data;
	return WS_RASTER_OK;
}

#else
int ws_raster_decode_tiff(const uint8_t *data, size_t len, struct ws_raster_decoded *out)
{
	(void)data;
	(void)len;
	(void)out;
	return WS_RASTER_UNSUPPORTED;
}
#endif /* WS_RASTER_NO_TIFF */

#ifndef WS_RASTER_NO_WEBP
int ws_raster_decode_webp(const uint8_t *buf, size_t len, struct ws_raster_decoded *out)
{
	uint8_t *data;
	WebPBitstreamFeatures feat;
	size_t stride, size;
	int ok;

	memset(out, 0, sizeof(*out));
	if (WebPGetFeatures(buf, len, &feat) != VP8_STATUS_OK || feat.has_animation || feat.width < 1 ||
		feat.height < 1)
		return WS_RASTER_BADIMAGEFILE;
	if (feat.width > 20000 || feat.height > 20000)
		return WS_RASTER_NOMEMORY;
	stride = (size_t)feat.width * (feat.has_alpha ? 4 : 3);
	size = stride * feat.height;
	data = malloc(size + 4);
	if (!data)
		return WS_RASTER_NOMEMORY;
	ok = (feat.has_alpha ? WebPDecodeRGBAInto(buf, len, data, size, stride)
			     : WebPDecodeRGBInto(buf, len, data, size, stride)) != NULL;
	if (!ok) {
		free(data);
		return WS_RASTER_BADIMAGEFILE;
	}
	out->width = feat.width;
	out->height = feat.height;
	out->alpha = feat.has_alpha != 0;
	out->data = data;
	return WS_RASTER_OK;
}

#else
int ws_raster_decode_webp(const uint8_t *data, size_t len, struct ws_raster_decoded *out)
{
	(void)data;
	(void)len;
	(void)out;
	return WS_RASTER_UNSUPPORTED;
}
#endif /* WS_RASTER_NO_WEBP */

#ifndef WS_RASTER_NO_SVG
int ws_raster_decode_svg(const uint8_t *src, size_t len, const char *base, uint32_t size, struct ws_raster_decoded *out)
{
	GInputStream *stream;
	GFile *base_file;
	RsvgHandle *h;
	GError *err = NULL;
	gboolean has_w, has_h, has_vb;
	RsvgLength lw, lh;
	RsvgRectangle vb, viewport;
	double w, hgt, s;
	uint32_t width, height, x, y;
	cairo_surface_t *surface;
	cairo_t *cr;
	uint8_t *data, *row;
	int stride, ok;

	memset(out, 0, sizeof(*out));
	/* librsvg reads gzipped (SVGZ) files too. */
	stream = g_memory_input_stream_new_from_data(src, (gssize)len, NULL);
	base_file = base ? g_file_new_for_path(base) : NULL;
	h = rsvg_handle_new_from_stream_sync(stream, base_file, RSVG_HANDLE_FLAGS_NONE, NULL, &err);
	if (base_file)
		g_object_unref(base_file);
	g_object_unref(stream);
	if (!h) {
		g_clear_error(&err);
		return WS_RASTER_BADIMAGEFILE;
	}
	if (!rsvg_handle_get_intrinsic_size_in_pixels(h, &w, &hgt)) {
		rsvg_handle_get_intrinsic_dimensions(h, &has_w, &lw, &has_h, &lh, &has_vb, &vb);
		w = has_vb ? vb.width : 0;
		hgt = has_vb ? vb.height : 0;
	}
	if (!(w > 0 && hgt > 0))
		w = hgt = 1;
	/* The longer side at the size asked for, else at least 128 pixels. */
	s = 1;
	if (size)
		s = size / (w > hgt ? w : hgt);
	else if ((w > hgt ? w : hgt) < 128)
		s = 128 / (w > hgt ? w : hgt);
	width = (uint32_t)(w * s + 0.5);
	height = (uint32_t)(hgt * s + 0.5);
	if (width < 1)
		width = 1;
	if (height < 1)
		height = 1;
	if (width > 20000 || height > 20000) {
		g_object_unref(h);
		return WS_RASTER_NOMEMORY;
	}
	surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
	data = malloc((size_t)width * height * 4 + 4);
	if (cairo_surface_status(surface) != CAIRO_STATUS_SUCCESS || !data) {
		cairo_surface_destroy(surface);
		free(data);
		g_object_unref(h);
		return WS_RASTER_NOMEMORY;
	}
	cr = cairo_create(surface);
	viewport.x = viewport.y = 0;
	viewport.width = width;
	viewport.height = height;
	ok = rsvg_handle_render_document(h, cr, &viewport, &err);
	g_clear_error(&err);
	cairo_destroy(cr);
	g_object_unref(h);
	if (!ok) {
		cairo_surface_destroy(surface);
		free(data);
		return WS_RASTER_BADIMAGEFILE;
	}
	cairo_surface_flush(surface);
	row = cairo_image_surface_get_data(surface);
	stride = cairo_image_surface_get_stride(surface);
	for (y = 0; y < height; y++, row += stride) {
		const uint32_t *px = (const uint32_t *)row;
		uint8_t *p = data + (size_t)y * width * 4;
		for (x = 0; x < width; x++, p += 4) {
			p[0] = px[x] >> 16;
			p[1] = px[x] >> 8;
			p[2] = px[x];
			p[3] = px[x] >> 24;
		}
	}
	cairo_surface_destroy(surface);
	unpremultiply(data, (size_t)width * height);
	out->width = width;
	out->height = height;
	out->alpha = 1;
	out->data = data;
	return WS_RASTER_OK;
}
#else
int ws_raster_decode_svg(const uint8_t *data, size_t len, const char *base, uint32_t size, struct ws_raster_decoded *out)
{
	(void)data;
	(void)len;
	(void)base;
	(void)size;
	(void)out;
	return WS_RASTER_UNSUPPORTED;
}
#endif /* WS_RASTER_NO_SVG */
