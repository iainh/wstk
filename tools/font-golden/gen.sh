#!/bin/sh
# Regenerates src/render/font/golden.zig from real Xft on a software X
# server with only the system fontconfig. The goldens depend on the fonts,
# FreeType and fontconfig installed on this machine.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/fontgen.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
cc -O1 -Wall -o "$TMP/golden" "$HERE/golden.c" $(pkg-config --cflags --libs xft fontconfig x11)
"$HERE/with-x.sh" "$TMP/golden" >"$TMP/golden.zig" 2>"$TMP/golden.log" || { cat "$TMP/golden.log" >&2; exit 1; }
mv "$TMP/golden.zig" "$ROOT/src/render/font/golden.zig"
