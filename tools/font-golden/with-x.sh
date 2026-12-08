#!/bin/sh
# Runs a command against a private rootful Xwayland (on a pixman weston),
# the same server setup scripts/ref-capture.sh uses, with a fresh HOME.
# Usage: with-x.sh <cmd> [args...]
set -eu
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR must be set}"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/fontx.XXXXXX")
WESTON_PID=
XW_PID=
cleanup() {
	for pid in $XW_PID $WESTON_PID; do
		kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
	done
	sleep 0.3
	for pid in $XW_PID $WESTON_PID; do
		kill -KILL -- "-$pid" 2>/dev/null || true
	done
	rm -rf "${TMP:?}"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

SOCK=waystep-font-$$
env -u DISPLAY -u WAYLAND_DISPLAY setsid weston --backend=pipewire --renderer=pixman \
	--socket="$SOCK" --width=1024 --height=768 --no-config >"$TMP/weston.log" 2>&1 &
WESTON_PID=$!
i=0
until [ -S "$XDG_RUNTIME_DIR/$SOCK" ]; do
	i=$((i + 1)); [ $i -lt 100 ] || { cat "$TMP/weston.log" >&2; exit 1; }; sleep 0.1
done
env -u DISPLAY WAYLAND_DISPLAY="$SOCK" setsid Xwayland -geometry 1024x768 -dpi 96 -nolisten tcp -noreset \
	-displayfd 3 3>"$TMP/displayfd" >"$TMP/xwayland.log" 2>&1 &
XW_PID=$!
i=0
until [ -s "$TMP/displayfd" ]; do
	i=$((i + 1)); [ $i -lt 100 ] || { cat "$TMP/xwayland.log" >&2; exit 1; }; sleep 0.1
done
DPY=:$(head -n1 "$TMP/displayfd")
mkdir "$TMP/home"
status=0
env -i HOME="$TMP/home" DISPLAY="$DPY" PATH=/usr/bin:/bin LANG=C "$@" || status=$?
grep -i glamor "$TMP/xwayland.log" >&2 || true
exit $status
