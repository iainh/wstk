/* PNG and JPEG decoding, ported from wrlib's load_png.c and load_jpeg.c
 * (Window Maker 0.96.0, Copyright (c) 1997-2003 Alfredo K. Kojima).
 * SPDX-License-Identifier: GPL-2.0-or-later */
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <png.h>
#include <jpeglib.h>

#include "codec.h"

int ws_raster_load_png(const char *path, double sgamma, struct ws_raster_decoded *out)
{
	FILE *f;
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
	f = fopen(path, "rb");
	if (!f)
		return WS_RASTER_OPEN;
	png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
	if (!png) {
		fclose(f);
		return WS_RASTER_NOMEMORY;
	}
	pinfo = png_create_info_struct(png);
	einfo = pinfo ? png_create_info_struct(png) : NULL;
	if (!einfo) {
		png_destroy_read_struct(&png, pinfo ? &pinfo : NULL, NULL);
		fclose(f);
		return WS_RASTER_NOMEMORY;
	}
	if (setjmp(png_jmpbuf(png))) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		fclose(f);
		if (rows) {
			for (y = 0; y < height; y++)
				free(rows[y]);
			free(rows);
		}
		free(data);
		return WS_RASTER_INTERNAL;
	}
	png_init_io(png, f);
	png_read_info(png, pinfo);
	png_get_IHDR(png, pinfo, &width, &height, &depth, &color_type, &junk, &junk, &junk);
	if (width < 1 || height < 1) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		fclose(f);
		return WS_RASTER_BADIMAGEFILE;
	}
	if (png_get_valid(png, pinfo, PNG_INFO_tRNS))
		alpha = 1;
	else
		alpha = (color_type & PNG_COLOR_MASK_ALPHA) != 0;
	/* RCreateImage's limit */
	if (width > 20000 || height > 20000) {
		png_destroy_read_struct(&png, &pinfo, &einfo);
		fclose(f);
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
	fclose(f);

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

int ws_raster_save_png(const char *path, uint32_t width, uint32_t height, int alpha, const uint8_t *data)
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

int ws_raster_load_jpeg(const char *path, struct ws_raster_decoded *out)
{
	struct jpeg_decompress_struct cinfo;
	struct jpeg_err jerr;
	FILE *volatile file;
	uint8_t *volatile data = NULL;
	JSAMPROW volatile row = NULL;
	JSAMPROW buffer[1];
	uint8_t *ptr;
	JDIMENSION i;
	int rc = WS_RASTER_OK;

	memset(out, 0, sizeof(*out));
	file = fopen(path, "rb");
	if (!file)
		return WS_RASTER_OPEN;
	cinfo.err = jpeg_std_error(&jerr.pub);
	jerr.pub.error_exit = jpeg_exit;
	if (setjmp(jerr.jmp)) {
		jpeg_destroy_decompress(&cinfo);
		fclose(file);
		free(row);
		free(data);
		return WS_RASTER_INTERNAL;
	}
	jpeg_create_decompress(&cinfo);
	jpeg_stdio_src(&cinfo, file);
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
	fclose(file);
	free(row);
	free(data);
	return rc;
}
