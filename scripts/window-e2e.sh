#!/bin/sh
# Builds tape and runs the window's end-to-end checks (the list, the keyboard on a Russian
# layout, the player, then how the buttons behave; on KWin, when it and a GPU are there, the
# buttons again and T after real resizes) on private, invisible servers.
# Usage: scripts/window-e2e.sh [OUT_DIR]
# (pictures and logs land there; default ~/.cache/tape-tests/window)
# TAPE_LIBMPV_DIR: a folder with libmpv.so.2, when the mpv-libs package isn't installed.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$HOME/.cache/tape-tests/window}
rm -rf "$out"; mkdir -p "$out/list" "$out/layout" "$out/player" "$out/buttons" "$out/buttons-kwin" "$out/fit"
(cd "$root" && zig build -Doptimize=ReleaseSafe ${TAPE_ZIG_CACHE:+--cache-dir "$TAPE_ZIG_CACHE"})
media=$HOME/.cache/tape-tests/media
"$root/scripts/make-test-clip.sh" "$media"
status=0
"$root/scripts/window-sandbox.sh" "$out/list" /usr/bin/python3 /tape/tests/window/window_e2e.py || status=1
TAPE_LAYOUT=ru "$root/scripts/window-sandbox.sh" "$out/layout" /usr/bin/python3 /tape/tests/window/layout_e2e.py || status=1
TAPE_MEDIA=$media "$root/scripts/window-sandbox.sh" "$out/player" /usr/bin/python3 /tape/tests/window/player_e2e.py || status=1
TAPE_MEDIA=$media "$root/scripts/window-sandbox.sh" "$out/buttons" /usr/bin/python3 /tape/tests/window/buttons_e2e.py || status=1
if command -v kwin_wayland > /dev/null && [ -e /dev/dri ]; then
  TAPE_GPU=1 TAPE_COMPOSITOR=kwin TAPE_MEDIA=$media "$root/scripts/window-sandbox.sh" "$out/buttons-kwin" /usr/bin/python3 /tape/tests/window/buttons_e2e.py || status=1
  TAPE_GPU=1 TAPE_COMPOSITOR=kwin TAPE_MEDIA=$media "$root/scripts/window-sandbox.sh" "$out/fit" /usr/bin/python3 /tape/tests/window/fit_e2e.py || status=1
else
  echo "SKIP  buttons and T on KWin: no kwin_wayland, or no GPU"
fi
exit $status
