/* Image decoding for src/render/raster, in C because libpng and libjpeg
 * report errors with longjmp, which Zig cannot catch, and librsvg needs
 * GLib and cairo. PNG and JPEG are ported from wrlib's load_png.c and
 * load_jpeg.c (Window Maker 0.96.0). */
#ifndef WAYSTEP_RASTER_CODEC_H
#define WAYSTEP_RASTER_CODEC_H

#include <stddef.h>
#include <stdint.h>

/* Error codes; match the Zig LoadError mapping in load.zig. */
#define WS_RASTER_OK 0
#define WS_RASTER_OPEN 1
#define WS_RASTER_BADIMAGEFILE 2
#define WS_RASTER_NOMEMORY 3
#define WS_RASTER_INTERNAL 4
/* The program was built without this format's decoder (see codec.c). */
#define WS_RASTER_UNSUPPORTED 5

struct ws_raster_decoded {
	uint32_t width, height;
	int alpha;          /* 1: data is RGBA, 0: RGB */
	int has_background; /* PNG bKGD chunk present */
	uint8_t bg_red, bg_green, bg_blue;
	uint8_t *data;      /* malloc'd width*height*(alpha?4:3); free with free() */
};

/* The decoders read an image file's len bytes at data, which they do not
 * keep. */

/* RLoadPNG with screen gamma sgamma (wrlib: DISPLAY_GAMMA or 2.2). */
int ws_raster_decode_png(const uint8_t *data, size_t len, double sgamma, struct ws_raster_decoded *out);
/* Writes 8-bit RGB or RGBA rows (width*(alpha?4:3) bytes each) as a PNG
 * file, with ntext tEXt chunks given as key, text, key, text...; removes a
 * partly written file on failure. */
int ws_raster_save_png(const char *path, uint32_t width, uint32_t height, int alpha, const uint8_t *data,
	const char *const *text, int ntext);
/* RLoadJPEG. Always RGB. */
int ws_raster_decode_jpeg(const uint8_t *data, size_t len, struct ws_raster_decoded *out);
/* The first page of a TIFF file, through libtiff's RGBA interface. RGBA
 * when it has an alpha channel. */
int ws_raster_decode_tiff(const uint8_t *data, size_t len, struct ws_raster_decoded *out);
/* A still WebP image; RGBA when it has alpha. */
int ws_raster_decode_webp(const uint8_t *data, size_t len, struct ws_raster_decoded *out);
/* An SVG (or gzipped SVGZ) file drawn with its longer side size pixels
 * long, or, when size is 0, at its own size but at least 128 pixels;
 * base, when not NULL, is the file's path, against which it names other
 * files. Always RGBA. */
int ws_raster_decode_svg(const uint8_t *data, size_t len, const char *base, uint32_t size, struct ws_raster_decoded *out);

#endif
