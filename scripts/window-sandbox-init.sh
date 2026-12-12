#!/bin/sh
# Runs inside window-sandbox.sh only: starts the private bus, sound server and compositor, then
# the command.
set -eu
grep -q "^Max core file size *1 *1 " /proc/self/limits || { echo "refusing: crash dumps would reach the desktop" >&2; exit 1; }
[ ! -e /dev/snd ] || { echo "refusing: sound devices are visible" >&2; exit 1; }
[ ! -e /dev/dri ] || [ "${TAPE_GPU:-}" = 1 ] || { echo "refusing: the GPU is visible" >&2; exit 1; }
[ "${XDG_RUNTIME_DIR:-}" = /sandbox/run ] && [ "${HOME:-}" = /sandbox/home ] || { echo "refusing: not in the sandbox" >&2; exit 1; }
[ $# -ge 1 ] || { echo "nothing to run" >&2; exit 2; }
# Set by window-sandbox.sh; the same defaults if this runs some other way.
TAPE_SCREEN=${TAPE_SCREEN:-1600x1000}
TAPE_COMPOSITOR=${TAPE_COMPOSITOR:-mutter}
case $TAPE_SCREEN in
  [0-9]*x[0-9]*) ;;
  *) echo "TAPE_SCREEN must be WIDTHxHEIGHT, not $TAPE_SCREEN" >&2; exit 2 ;;
esac
case ${TAPE_HZ:-60} in
  *[!0-9]*) echo "TAPE_HZ must be a number, not $TAPE_HZ" >&2; exit 2 ;;
esac
# No service folders, so this bus can't start portals or anything else.
cat > /tmp/bus.conf <<'CONF'
<busconfig>
  <type>session</type>
  <listen>unix:path=/sandbox/run/bus</listen>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/><allow user="*"/></policy>
</busconfig>
CONF
dbus-daemon --config-file=/tmp/bus.conf --fork > /out/dbus.log 2>&1
export DBUS_SESSION_BUS_ADDRESS=unix:path=/sandbox/run/bus
conf=$HOME/.config/pipewire/pipewire.conf.d
mkdir -p "$conf"
cat > "$conf/sinks.conf" <<'CONF'
context.objects = [
  { factory = adapter args = { factory.name = support.null-audio-sink node.name = test_a media.class = Audio/Sink audio.position = [ FL FR ] priority.session = 2000 object.linger = true monitor.channel-volumes = false } }
]
CONF
pipewire > /out/pipewire.log 2>&1 &
sleep 1
wireplumber -p policy > /out/wireplumber.log 2>&1 &
sleep 1
pipewire-pulse > /out/pipewire-pulse.log 2>&1 &
if [ -n "${TAPE_LAYOUT:-}" ]; then
  # Mutter asks the locale service on the system bus, so the private bus plays that part too.
  export DBUS_SYSTEM_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS
  /usr/bin/python3 /tape/tests/window/fake_locale1.py > /out/locale1.log 2>&1 &
  sleep 1
fi
if [ "$TAPE_COMPOSITOR" = kwin ]; then
  # KWin's blur, for checking the frosted glass. Its screenshot service answers anyone here, and
  # anyone may be its mouse and keyboard (tests/window/kwin_desk.py): this KWin is nobody's desktop.
  export KWIN_SCREENSHOT_NO_PERMISSION_CHECKS=1 KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
  kwin_wayland --virtual --socket tape-mutter --width "${TAPE_SCREEN%x*}" --height "${TAPE_SCREEN#*x}" \
    --no-lockscreen --no-global-shortcuts --no-kactivities > /out/kwin.log 2>&1 &
else
  mutter --headless --wayland --no-x11 --wayland-display tape-mutter --virtual-monitor "$TAPE_SCREEN${TAPE_HZ:+@$TAPE_HZ}" > /out/mutter.log 2>&1 &
fi
tries=0
until [ -S "$XDG_RUNTIME_DIR/tape-mutter" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || { echo "the private compositor did not start" >&2; cat /out/mutter.log /out/kwin.log >&2 2>/dev/null; exit 1; }
  sleep 0.2
done
sleep 1
export WAYLAND_DISPLAY=tape-mutter
exec "$@"
