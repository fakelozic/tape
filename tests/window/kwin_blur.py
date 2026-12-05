"""Checks the frosted glass on a real KWin: the window's background must be blurred right up to its
edges, and nothing outside its rounded corners. Inside scripts/window-sandbox.sh with
TAPE_COMPOSITOR=kwin TAPE_GPU=1.

A sharp pattern (fine random noise, shown by mpv) fills the screen; the screen is captured through
KWin's ScreenShot2 service before and after tape opens. Blur shows as the pattern's fine detail
(edge strength) dropping. Prints PASS/FAIL lines; exit status 1 if any fail.
"""
import json
import os
import subprocess
import sys
import time

import numpy as np
from gi.repository import Gio, GLib

sys.path.insert(0, os.path.dirname(__file__))
import world  # noqa: E402

OUT = "/out"
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'}  blur: {name}  {detail}", flush=True)


def capture():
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
    a = np.frombuffer(data[:stride * height], dtype=np.uint8).reshape(height, stride)[:, :width * 4].reshape(height, width, 4)
    # QImage ARGB32 in memory is B, G, R, A.
    return a[:, :, [2, 1, 0]].astype(np.float32)


def detail(img):
    """Edge strength per pixel (Laplacian of the grey picture)."""
    g = img.mean(axis=2)
    lap = np.zeros_like(g)
    lap[1:-1, 1:-1] = np.abs(4 * g[1:-1, 1:-1] - g[:-2, 1:-1] - g[2:, 1:-1] - g[1:-1, :-2] - g[1:-1, 2:])
    return lap


def save(img, name):
    from PIL import Image
    Image.fromarray(img.clip(0, 255).astype(np.uint8)).save(f"{OUT}/{name}")


world.setup(ids=(world.SONG, world.FILM))
world.tape("list")
from PIL import Image  # noqa: E402
w, h = (int(v) for v in os.environ["TAPE_SCREEN"].split("x"))
noise = np.random.default_rng(7).integers(40, 255, (h // 2, w // 2, 3), dtype=np.uint8)
Image.fromarray(noise).resize((w, h), Image.NEAREST).save("/tmp/noise.png")
bg = subprocess.Popen(["mpv", "--no-config", "--really-quiet", "--fs", "--vo=gpu", "--image-display-duration=inf",
                       "--no-audio", "--no-osc", "--osd-level=0", "--scale=nearest", "/tmp/noise.png"],
                      stdout=open(f"{OUT}/mpv.out", "wb"), stderr=subprocess.STDOUT)
time.sleep(5)
before = capture()
save(before, "blur-before.png")
env = world.env()
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open(f"{OUT}/tape.out", "wb"), stderr=subprocess.STDOUT)
time.sleep(5)
after = capture()
save(after, "blur-after.png")

# The window: where tape darkened the picture strongly (its tinted glass, ~100 levels), not just
# its shadow (50 at most).
dark = (before.mean(axis=2) - after.mean(axis=2)) > 75
ys, xs = np.where(dark)
if len(xs) == 0:
    check("tape's window shows", False)
    sys.exit(1)
# The window is the biggest dark block; take the rows and columns that are mostly dark.
cols = np.where(dark.mean(axis=0) > 0.3)[0]
rows = np.where(dark.mean(axis=1) > 0.3)[0]
left, right, top, bottom = cols.min(), cols.max(), rows.min(), rows.max()
print(json.dumps({"window": [int(left), int(top), int(right - left + 1), int(bottom - top + 1)]}))
d_before, d_after = detail(before), detail(after)


def band(x0, y0, x1, y1):
    """Edge strength after, as a share of before, in a box, each against its own brightness so a
    shadow (darker, not blurred) keeps ~1 and blur drops toward 0."""
    b = d_before[y0:y1, x0:x1].mean() / max(before[y0:y1, x0:x1].mean(), 1)
    a = d_after[y0:y1, x0:x1].mean() / max(after[y0:y1, x0:x1].mean(), 1)
    return float(a / max(b, 1e-6))


mid_y = (top + bottom) // 2
mid_x = (left + right) // 2
# Strips just inside each edge, away from the corners and from tape's own drawing (rows, dock).
strips = {
    "left edge": band(left + 3, mid_y - 60, left + 30, mid_y + 60),
    "top edge": band(mid_x - 60, top + 3, mid_x + 60, top + 8),
    "right edge": band(right - 30, mid_y - 60, right - 3, mid_y + 60),
    "bottom edge": band(mid_x - 60, bottom - 8, mid_x + 60, bottom - 3),
    "middle": band(mid_x - 60, mid_y - 60, mid_x + 60, mid_y + 60),
}
for name, share in strips.items():
    check(f"blurred at the {name}", share < 0.25, f"detail kept: {share:.2f}")
# Just outside each rounded corner (inside the bounding box): the pattern untouched.
corner = {
    "top left": band(left, top, left + 4, top + 4),
    "top right": band(right - 3, top, right + 1, top + 4),
    "bottom left": band(left, bottom - 3, left + 4, bottom + 1),
    "bottom right": band(right - 3, bottom - 3, right + 1, bottom + 1),
}
for name, share in corner.items():
    check(f"not blurred outside the {name} corner", share > 0.6, f"detail kept: {share:.2f}")
p.terminate()
p.wait(10)
bg.terminate()
print(f"\nblur: {sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
