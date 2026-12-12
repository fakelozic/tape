"""Stands in for systemd's locale service, so the private Mutter starts with the keyboard layout in
TAPE_LAYOUT ("ru"). Started by window-sandbox-init.sh, on the private bus only."""
import os
import sys

if not os.path.isdir("/sandbox/run"):
    sys.exit("refusing to run outside the sandbox")

sys.path.insert(0, "/usr/lib64/python3/site-packages")
from gi.repository import Gio, GLib  # noqa: E402

NAMES = ("X11Layout", "X11Model", "X11Variant", "X11Options")
XML = "<node><interface name='org.freedesktop.locale1'>%s</interface></node>" % "".join(
    f"<property name='{n}' type='s' access='read'/>" for n in NAMES)
VALUES = {"X11Layout": os.environ["TAPE_LAYOUT"]}


def on_bus(bus, _name):
    bus.register_object("/org/freedesktop/locale1", Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], None,
                        lambda _c, _s, _p, _i, name: GLib.Variant("s", VALUES.get(name, "")), None)


Gio.bus_own_name(Gio.BusType.SESSION, "org.freedesktop.locale1", Gio.BusNameOwnerFlags.NONE, on_bus, None, None)
GLib.MainLoop().run()
