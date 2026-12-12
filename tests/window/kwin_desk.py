"""The same desk as desk.py's, on a private headless KWin: its pointer and keyboard through
org_kde_kwin_fake_input (a tiny Wayland client of our own, so nothing needs installing), and
pictures through its ScreenShot2 service. Only for use inside scripts/window-sandbox.sh with
TAPE_COMPOSITOR=kwin, where that KWin lets anyone do both."""
import json
import os
import socket
import struct
import sys
import time

if not os.path.isdir("/sandbox/run") or os.path.exists("/dev/snd"):
    sys.exit("refusing to run outside the sandbox")

import numpy as np  # noqa: E402
from gi.repository import Gio, GLib  # noqa: E402

DISPLAY, REGISTRY, SYNC, FAKE = 1, 2, 3, 4
# org_kde_kwin_fake_input's requests.
AUTHENTICATE, BUTTON, AXIS, MOVE_TO, KEY = 0, 2, 3, 9, 10


def string(s):
    b = s.encode() + b"\0"
    return struct.pack("<I", len(b)) + b + b"\0" * (-len(b) % 4)


def fixed(v):
    return struct.pack("<i", round(v * 256))


def uint(*v):
    return struct.pack(f"<{len(v)}I", *v)


class Wire:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ["WAYLAND_DISPLAY"]))
        self.s.settimeout(5)
        self.buf = b""

    def send(self, obj, opcode, body=b""):
        self.s.sendall(struct.pack("<II", obj, (8 + len(body)) << 16 | opcode) + body)

    def event(self):
        while len(self.buf) < 8 or len(self.buf) < struct.unpack_from("<I", self.buf, 4)[0] >> 16:
            got = self.s.recv(65536)
            if not got:
                raise RuntimeError("KWin closed the connection")
            self.buf += got
        obj, word = struct.unpack_from("<II", self.buf)
        size = word >> 16
        body, self.buf = self.buf[8:size], self.buf[size:]
        if obj == DISPLAY and word & 0xffff == 0:
            raise RuntimeError(f"KWin: protocol error {body!r}")
        return obj, word & 0xffff, body


class Desk:
    """KWin's fake mouse and keyboard, and its screenshots."""

    def __init__(self):
        w = self.w = Wire()
        w.send(DISPLAY, 1, uint(REGISTRY))
        w.send(DISPLAY, 0, uint(SYNC))
        bound = False
        while True:
            obj, op, body = w.event()
            if obj == SYNC:
                break
            if obj == REGISTRY and op == 0:
                name, n = struct.unpack_from("<II", body)
                iface = body[8:8 + n - 1].decode()
                version = struct.unpack_from("<I", body, 8 + (n + 3) // 4 * 4)[0]
                if iface == "org_kde_kwin_fake_input":
                    if version < 4:
                        raise RuntimeError(f"fake_input v{version}: no keys")
                    w.send(REGISTRY, 0, uint(name) + string(iface) + uint(4, FAKE))
                    bound = True
        if not bound:
            raise RuntimeError("this KWin offers no fake input")
        w.send(FAKE, AUTHENTICATE, string("tape tests") + string("driving a private KWin"))
        self.move(0, 0)
        self.key(42)
        time.sleep(0.1)

    def move(self, x, y):
        self.w.send(FAKE, MOVE_TO, fixed(x) + fixed(y))

    def button(self, pressed, button=0x110):
        self.w.send(FAKE, BUTTON, uint(button, int(pressed)))

    def click(self, x, y):
        self.move(x, y)
        time.sleep(0.05)
        self.button(True)
        time.sleep(0.05)
        self.button(False)
        time.sleep(0.1)

    def drag(self, x0, y0, x1, y1, steps=8):
        self.move(x0, y0)
        time.sleep(0.05)
        self.button(True)
        for i in range(1, steps + 1):
            self.move(x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps)
            time.sleep(0.03)
        self.button(False)
        time.sleep(0.1)

    def key(self, code, pressed=None):
        """A Linux key code. Pressed and released unless `pressed` says which."""
        if pressed is None:
            self.key(code, True)
            time.sleep(0.03)
            self.key(code, False)
            time.sleep(0.05)
            return
        self.w.send(FAKE, KEY, uint(code, int(pressed)))

    def wheel(self, steps):
        """KWin passes a fake axis on as a touchpad's (no clicks): as far as tape's wheel goes."""
        self.w.send(FAKE, AXIS, uint(0) + fixed(66 * steps))

    def shot(self):
        """The whole screen as an RGB array, through KWin's ScreenShot2."""
        bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        r, w = os.pipe()
        fds = Gio.UnixFDList.new()
        fds.append(w)
        os.close(w)
        reply, _ = bus.call_with_unix_fd_list_sync(
            "org.kde.KWin", "/org/kde/KWin/ScreenShot2", "org.kde.KWin.ScreenShot2", "CaptureWorkspace",
            GLib.Variant("(a{sv}h)", ({"native-resolution": GLib.Variant("b", True)}, 0)),
            GLib.VariantType("(a{sv})"), Gio.DBusCallFlags.NONE, 10000, fds, None)
        info = reply.unpack()[0]
        fds = None
        data = b""
        while chunk := os.read(r, 1 << 20):
            data += chunk
        os.close(r)
        width, height, stride = info["width"], info["height"], info["stride"]
        a = np.frombuffer(data[:stride * height], dtype=np.uint8).reshape(height, stride)[:, :width * 4]
        a = a.reshape(height, width, 4)
        # QImage's 8-bit RGBA formats (16 to 18) are in that order in memory; (A)RGB32 is B, G, R.
        return (a[:, :, :3] if info["format"] in (16, 17, 18) else a[:, :, 2::-1]).copy()

    def frames(self, count=1):
        return [self.shot() for _ in range(count)]


class Kwin:
    """One app's window as KWin has it, through a KWin script per question: its size and place, and
    what only the desktop can do to it (maximize, snap, minimize, take the focus away)."""

    def __init__(self, app):
        self.app = app
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self.answer = None
        self.count = 0
        node = Gio.DBusNodeInfo.new_for_xml(
            '<node><interface name="tape.Test"><method name="Say"><arg type="s" direction="in"/></method></interface></node>')
        self.bus.register_object("/tape", node.interfaces[0], self._said, None, None)

    def _said(self, _bus, _from, _path, _iface, _method, args, call):
        self.answer = args.unpack()[0]
        call.return_value(None)

    def _call(self, path, iface, method, args=None):
        return self.bus.call_sync("org.kde.KWin", path, iface, method, args, None, Gio.DBusCallFlags.NONE, 5000, None).unpack()

    def ask(self, js):
        """Runs `js` (the window is `w`) and gives back what it leaves in `out`."""
        self.count += 1
        name = f"tape-test-{self.count}"
        path = f"/tmp/{name}.js"
        with open(path, "w") as f:
            f.write(f'const w = workspace.windowList().find(x => x.resourceClass == "{self.app}");\nlet out = null;\n{js}\n'
                    f'callDBus("{self.bus.get_unique_name()}", "/tape", "tape.Test", "Say", JSON.stringify(out));\n')
        self.answer = None
        script = self._call("/Scripting", "org.kde.kwin.Scripting", "loadScript", GLib.Variant("(ss)", (path, name)))[0]
        self._call(f"/Scripting/Script{script}", "org.kde.kwin.Script", "run")
        deadline = time.time() + 5
        while self.answer is None and time.time() < deadline:
            GLib.MainContext.default().iteration(False)
            time.sleep(0.002)
        self._call("/Scripting", "org.kde.kwin.Scripting", "unloadScript", GLib.Variant("(s)", (name,)))
        os.unlink(path)
        if self.answer is None:
            raise RuntimeError("KWin's script said nothing: " + js)
        return json.loads(self.answer)

    def run(self, js):
        self.ask(js)

    def window(self):
        return self.ask("const g = w.frameGeometry; out = {x: g.x, y: g.y, w: g.width, h: g.height, fullScreen: w.fullScreen};")

    def scale(self):
        return self.ask("out = w.output.devicePixelRatio;")
