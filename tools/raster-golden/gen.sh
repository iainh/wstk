#!/bin/sh
# Regenerates src/render/raster/golden.zig and the generated PNG and JPEG
# files in src/render/raster/testdata from the real libwraster in
# $WMAKER_PREFIX (default: ../waystep/deps/wmaker-prefix, which WayStep's
# scripts/build-ref-wmaker.sh builds), on a private Xwayland with a fresh
# HOME.
#
# Usage: tools/raster-golden/gen.sh <rgb.txt>
# rgb.txt is xorg's (https://gitlab.freedesktop.org/xorg/app/rgb), the
# table the X server looks colour names up in.
set -eu
[ $# -eq 1 ] || { echo "usage: $0 <rgb.txt>" >&2; exit 2; }
RGB=$(realpath "$1")
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PREFIX=${WMAKER_PREFIX:-$ROOT/../waystep/deps/wmaker-prefix}
DATA=$ROOT/src/render/raster/testdata
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/rastergen.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
cc -O1 -Wall -o "$TMP/golden" "$HERE/golden.c" -I"$PREFIX/include" -L"$PREFIX/lib" \
	-Wl,-rpath,"$PREFIX/lib" -lwraster $(pkg-config --cflags --libs x11 libpng libjpeg)
"$TMP/golden" mkdata "$DATA"
"$ROOT/tools/font-golden/with-x.sh" "$TMP/golden" run "$DATA" "$RGB" >"$TMP/golden.zig" 2>"$TMP/golden.log" \
	|| { cat "$TMP/golden.log" >&2; exit 1; }
mv "$TMP/golden.zig" "$ROOT/src/render/raster/golden.zig"
