#!/bin/sh
# Builds tape and runs the window's end-to-end checks (the list, then the player) on private,
# invisible servers. Usage: scripts/window-e2e.sh [OUT_DIR]
# (pictures and logs land there; default ~/.cache/tape-tests/window)
# TAPE_LIBMPV_DIR: a folder with libmpv.so.2, when the mpv-libs package isn't installed.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$HOME/.cache/tape-tests/window}
rm -rf "$out"; mkdir -p "$out/list" "$out/player"
(cd "$root" && zig build -Doptimize=ReleaseSafe ${TAPE_ZIG_CACHE:+--cache-dir "$TAPE_ZIG_CACHE"})
media=$HOME/.cache/tape-tests/media
"$root/scripts/make-test-clip.sh" "$media"
status=0
"$root/scripts/window-sandbox.sh" "$out/list" /usr/bin/python3 /tape/tests/window/window_e2e.py || status=1
TAPE_MEDIA=$media "$root/scripts/window-sandbox.sh" "$out/player" /usr/bin/python3 /tape/tests/window/player_e2e.py || status=1
exit $status
