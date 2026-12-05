"""Plays a real video in the mpv program itself (not tape) on the sandbox's headless screen, with
the renderer and decoder given, pauses, and scores the picture for damaged rows. To tell tape's
bugs from mpv's or the driver's. Inside scripts/window-sandbox.sh with TAPE_GPU=1 and TAPE_MEDIA.
Usage: mpv_alone.py VIDEO_ID SECONDS VO HWDEC...
"""
import json
import os
import pathlib
import socket
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402
import numpy as np  # noqa: E402

vid, at, vo = sys.argv[1], float(sys.argv[2]), sys.argv[3]
path = next(str(f) for f in sorted(pathlib.Path("/media").rglob(f"*[[]{vid}].mkv")))
d = desk.Desk()
for hw in sys.argv[4:]:
    sock = f"/tmp/mpv-{hw}.sock"
    p = subprocess.Popen(["mpv", "--no-config", "--really-quiet", "--fs", f"--vo={vo}", "--gpu-api=opengl", *os.environ.get("MPV_EXTRA", "").split(),
                          f"--hwdec={hw}", f"--start={at}", f"--input-ipc-server={sock}", path],
                         stdout=open(f"/out/mpv-{vo}-{hw}.out", "wb"), stderr=subprocess.STDOUT)
    time.sleep(5)
    used = "?"
    try:
        s = socket.socket(socket.AF_UNIX)
        s.connect(sock)
        s.sendall(b'{"command":["set_property","pause",true]}\n{"command":["get_property","hwdec-current"],"request_id":7}\n')
        time.sleep(0.5)
        for line in s.recv(65536).decode().splitlines():
            m = json.loads(line)
            if m.get("request_id") == 7:
                used = m.get("data")
    except OSError as e:
        used = f"ipc failed: {e}"
    time.sleep(1)
    shot = d.shot()
    desk.save_png(shot, f"/out/mpv-{vo}-{hw}.png")
    g = shot[:, :, :3].astype(np.int16)
    rows = np.abs(g[1:-1] - (g[:-2] + g[2:]) / 2).mean(axis=(1, 2))
    print(json.dumps({"vo": vo, "hwdec": hw, "used": used, "streaky_rows": round(float((rows > 12).mean()), 3)}), flush=True)
    p.terminate()
    p.wait(10)
