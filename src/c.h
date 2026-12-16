/* C headers for the unit tests' @import("c"), translated by build.zig.
 * A program using wstk gives it a "c" module of its own, with these
 * headers and the Wayland client ones client.zig needs. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <dirent.h>
#include <poll.h>
#include <pwd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <linux/input-event-codes.h>
#include <xkbcommon/xkbcommon.h>
#include <pulse/pulseaudio.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_LCD_FILTER_H
#include FT_SYNTHESIS_H
#include FT_GLYPH_H
#include <fontconfig/fontconfig.h>
#include <fontconfig/fcfreetype.h>
#include <png.h>
#include <jpeglib.h>
#include "render/raster/codec.h"
