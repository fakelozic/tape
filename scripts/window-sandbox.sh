#!/bin/sh
# Runs a command on private, invisible servers for window tests: a session bus, a PipeWire with a
# silent sink, and a headless Mutter (1600x1000, or TAPE_SCREEN) that really draws.
# Usage: [TAPE_SCREEN=WxH] [TAPE_COMPOSITOR=kwin] scripts/window-sandbox.sh OUT_DIR COMMAND [ARGS...]
# TAPE_COMPOSITOR=kwin: a headless KWin instead (it blurs behind windows; needs TAPE_GPU=1).
# Inside: no GPU, no sound devices, no real runtime folder, no real session bus, no network, and a
# HOME of its own, so the person's list and videos can't be touched.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=$(realpath "$1"); shift
# Optional, for the player tests: a folder holding libmpv.so.2 when it isn't installed
# (TAPE_LIBMPV_DIR), and a folder of test videos (TAPE_MEDIA), both read-only.
extra=""
[ -n "${TAPE_LIBMPV_DIR:-}" ] && extra="$extra --ro-bind $(realpath "$TAPE_LIBMPV_DIR") /extra/lib --setenv TAPE_LIB_PATH /extra/lib"
[ -n "${TAPE_MEDIA:-}" ] && extra="$extra --ro-bind $(realpath "$TAPE_MEDIA") /media"
# TAPE_GPU=1 (for measuring only): the GPU's devices, for decoding and drawing on it. Still
# headless: nothing shows on the real screen.
if [ "${TAPE_GPU:-}" = 1 ]; then
  extra="$extra --dev-bind /dev/dri /dev/dri --setenv TAPE_GPU 1"
  for n in /dev/nvidia*; do [ -e "$n" ] && extra="$extra --dev-bind $n $n"; done
  [ -d /sys/dev/char ] && extra="$extra --ro-bind /sys /sys"
fi
# A core limit of exactly 1 keeps crashes in here from reaching the desktop's crash reporter, and
# KDE_DEBUG switches KCrash off.
exec prlimit --core=1:1 -- bwrap --die-with-parent --unshare-all --new-session \
  --ro-bind /usr /usr --ro-bind /etc /etc \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var \
  --dir /sandbox --perms 0700 --dir /sandbox/run --dir /sandbox/home \
  --ro-bind "$root" /tape --bind "$out" /out \
  --clearenv --setenv KDE_DEBUG 1 --setenv PATH /usr/bin --setenv LANG C.UTF-8 --setenv HOME /sandbox/home \
  --setenv TAPE_SCREEN "${TAPE_SCREEN:-1600x1000}" --setenv TAPE_COMPOSITOR "${TAPE_COMPOSITOR:-mutter}" \
  --setenv XDG_RUNTIME_DIR /sandbox/run --chdir /sandbox $extra \
  /bin/sh /tape/scripts/window-sandbox-init.sh "$@"
