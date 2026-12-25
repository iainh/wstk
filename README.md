# wstk

wstk, the WayStep Toolkit, is the library that
[WayStep](https://github.com/iainh/waystep) and its programs draw and
configure themselves with: the control centre, file manager, activity
monitor, browser, display manager, screen locker and Zigonaut's WayStep
frontend. It has:

- `ui`: the immediate-mode widgets, their look and the text field's
  editing model, and `client`, Wayland windows for programs
- `font` and `raster`: Xft-compatible text and Window Maker's wrlib
  images (PNG, JPEG, TIFF, WebP, SVG, XPM and PNM)
- `proplist`, `defaults` and the XDG and GNUstep paths: property lists
  and the defaults domains, and `store`, which finds, reads and writes
  them as WayStep does
- `texture`, `theme` and `wsback`: Window Maker's textures, themes and
  workspace backgrounds
- `tools`: the code of the configuration tools (`waystep-setstyle` and
  the rest)
- `wings`, `widgets` and `pixmaps`: the retained widgets and built-in
  pixmaps WayStep's own panels use

It is written in Zig and does not link wlroots. It derives from Window
Maker 0.96.0's WINGs and wrlib and is free software under the GNU General
Public License, version 2 or later. See `COPYING` and `LICENSING.md`.

## Using it

wstk is a Zig module built from source. A program pins a release of it
in `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/iainh/wstk#v0.10.0
```

In `build.zig` it takes the `wstk` module and gives it a `c` module of its
own, so the program and the toolkit see the same C types:

```zig
const wstk_build = @import("wstk");
const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize });
// c.h includes "wstk-client.h" first (or "wstk.h", for a program without
// the toolkit's windows, or "wstk-lock.h", for a lock screen's
// lock.display), then its own headers.
wstk_build.addIncludes(wstk, tc);
const toolkit = wstk.module("wstk");
toolkit.addImport("c", c_mod);
```

`wstk-client.h` has the headers of the libraries wstk uses and of the
Wayland client protocols `client` needs. wstk generates those protocols'
headers and glue code, and also linux-dmabuf-v1, ext-session-lock-v1,
xdg-output-unstable-v1 and alpha-modifier-v1, which a program includes
when it uses them; `wstk-lock.h` includes the three `lock.display` uses.

`protocol/` holds the protocols WayStep's programs use that
wayland-protocols does not: WayStep's own `waystep-dock-v1`, which puts
a Wayland program on tiles in the Dock, and wlroots'
`wlr-foreign-toplevel-management-unstable-v1`,
`wlr-layer-shell-unstable-v1`, whose header gives a program
`client.Display.overlay`, and `wlr-output-management-unstable-v1`. wstk
generates their client headers and glue code too, so a program includes
the header and needs nothing else. The compositor builds the Dock
protocol's server side from the same file,
`wstk.path("protocol/waystep-dock-v1.xml")`, so a change to the protocol
belongs here. For other protocols, `wstk_build.clientProtocols` generates
the same.

The module links the libraries `build.zig` lists, the protocols' glue
code and the image decoders (`src/render/raster/codec.c`). The glue code
and the decoders are static libraries, so a program links only the parts
it uses.

Of the image decoders, only PNG's is built by default. A program that
loads JPEG, TIFF, WebP or SVG images turns those formats on when it adds
the dependency:

```zig
const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .jpeg = true, .svg = true });
```

`raster.loadImage`, and `raster.decodeImage` for a file already in
memory, fail with `error.BadFormat` on a format that is off,
and the program links neither its decoder nor its library. That matters
most for SVG: librsvg brings in some 30 shared libraries, which slow
every start of the program. XPM and PNM are decoded in Zig and always
load. `zig build -Dsvg=true` and the rest do the same for a build of wstk
itself.

To build a program against a checkout of wstk instead of its release,
such as one with changes it needs before they are released, run
`zig build --fork=../wstk`.

## Testing

You need Zig 0.17.1, `wayland-scanner` and, found with pkg-config,
wayland-client, wayland-protocols, xkbcommon, FreeType, fontconfig,
HarfBuzz, fribidi, libpng, libjpeg (or libjpeg-turbo), libtiff, libwebp,
librsvg and libpulse's headers.

```sh
zig build test
```

The font and raster tests compare against golden data that
`tools/font-golden/gen.sh` and `tools/raster-golden/gen.sh` make from real
Xft and Window Maker's libwraster.
