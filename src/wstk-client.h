/* wstk.h and the Wayland client headers the toolkit's windows
 * (client.zig) use: xdg-shell, xdg-decoration, viewporter,
 * fractional-scale, cursor-shape, xdg-activation and
 * keyboard-shortcuts-inhibit. wstk generates these protocols' headers
 * and links their glue code; it also generates linux-dmabuf-v1,
 * ext-session-lock-v1, xdg-output-unstable-v1 and alpha-modifier-v1,
 * which a program includes
 * when it uses them (wstk-lock.h includes the last three), and the
 * protocols in protocol/: waystep-dock-v1,
 * wlr-foreign-toplevel-management-unstable-v1,
 * wlr-layer-shell-unstable-v1 and wlr-output-management-unstable-v1.
 * With linux-dmabuf-v1's header, client.zig also shows buffers the GPU
 * made, with xdg-foreign-unstable-v2's it names a window to other
 * programs, and with wlr-layer-shell-unstable-v1's it opens overlays. */
#ifndef WSTK_CLIENT_H
#define WSTK_CLIENT_H

/* For memfd_create and pipe2. Include this before any other header. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "wstk.h"
#include <wayland-client.h>
#include <xkbcommon/xkbcommon-compose.h>
#include "xdg-shell-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"
#include "cursor-shape-v1-client-protocol.h"
#include "xdg-activation-v1-client-protocol.h"
#include "keyboard-shortcuts-inhibit-unstable-v1-client-protocol.h"

#endif
