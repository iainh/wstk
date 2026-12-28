/* The C headers wstk's code uses. A program's own c.h includes this, so
 * that the program and the toolkit share one "c" module; add
 * "wstk-client.h" for the toolkit's Wayland windows (client.zig) and
 * <pulse/pulseaudio.h> for its sounds (sound.zig). build.zig's
 * addIncludes puts these on the include path. */
#ifndef WSTK_H
#define WSTK_H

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
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/timerfd.h>
#include <linux/input-event-codes.h>
#include <xkbcommon/xkbcommon.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_LCD_FILTER_H
#include FT_OUTLINE_H
#include FT_SYNTHESIS_H
#include FT_GLYPH_H
#include <fontconfig/fontconfig.h>
#include <fontconfig/fcfreetype.h>
#include <hb.h>
#include <hb-ft.h>
#include <fribidi.h>
#include "render/raster/codec.h"

#endif
