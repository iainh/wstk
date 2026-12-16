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
  and the defaults domains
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
zig fetch --save git+https://github.com/iainh/wstk#v0.1.0
```

To build against a checkout of wstk instead, such as one with changes
the program needs before they are released, run
`zig build --fork=../wstk`.

and, in `build.zig`, takes the `wstk` module and gives it a `c` module of
its own, so the program and the toolkit see the same C types:

```zig
const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize });
// c.h includes "render/raster/codec.h", fontconfig, FreeType,
// xkbcommon, libpng, libjpeg and, for `client`, the Wayland client
// protocol headers client.zig lists.
tc.addIncludePath(wstk.path("src"));
const toolkit = wstk.module("wstk");
toolkit.addImport("c", c_mod);
```

The module links the libraries `build.zig` lists and the image decoders
(`src/render/raster/codec.c`), which a program links only when it loads
images.

## Testing

You need Zig 0.17.1 and, found with pkg-config, xkbcommon, FreeType,
fontconfig, libpng, libjpeg (or libjpeg-turbo), libtiff, libwebp, librsvg
and libpulse's headers.

```sh
zig build test
```

The font and raster tests compare against golden data that
`tools/font-golden/gen.sh` and `tools/raster-golden/gen.sh` make from real
Xft and Window Maker's libwraster.
