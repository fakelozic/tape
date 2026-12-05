"""Plays a real video with each of mpv's hardware decoders and checks the picture against
ffmpeg's own decoding of the same moment, to find decoders that damage the picture on this GPU.
Inside scripts/window-sandbox.sh with TAPE_GPU=1 and TAPE_MEDIA a folder holding the video
(read-only). Usage: decoders.py VIDEO_ID SECONDS [HWDEC...]

For each decoder it saves /out/dec-<hwdec>.png (the player) and /out/ref-<hwdec>.png (ffmpeg),
and prints the mean difference of the picture (0-255; a clean decode is a few units, damage is
tens) and which decoder mpv says it used.
"""
import json
import os
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402
import world  # noqa: E402

HITS = world.ROOT / "hits.jsonl"
W, H = 860, 660
vid, at = sys.argv[1], float(sys.argv[2])
decoders = sys.argv[3:] or ["auto-safe", "nvdec", "nvdec-copy", "vaapi", "vaapi-copy", "no"]
path = next(str(f) for f in sorted(pathlib.Path("/media").rglob(f"*[[]{vid}].mkv")))


def find(action):
    try:
        for line in HITS.read_text().splitlines():
            h = json.loads(line)
            if h["action"] == action:
                return h
    except (OSError, ValueError):
        pass
    return None


def wait_for(test, timeout=10.0):
    end = time.time() + timeout
    while time.time() < end:
        v = test()
        if v:
            return v
        time.sleep(0.1)
    return None


length = int(float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path],
                                  capture_output=True, text=True, check=True).stdout))
world.setup(ids=(vid,), world={vid: {"title": "test video", "channel": "Test", "duration": length, "size": os.path.getsize(path)}})
world.tape("list")
d = desk.Desk()
ox, oy = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
from PIL import Image  # noqa: E402
import numpy as np  # noqa: E402

for hw in decoders:
    st = world.state()
    for v in st["videos"]:
        if v["id"] == vid:
            v.update(file=path, downloaded=int(time.time()), size=os.path.getsize(path), duration=length, position=at, watched=None)
    world.STATE.write_text(json.dumps(st))
    HITS.unlink(missing_ok=True)
    env = world.env()
    env["TAPE_HITS"] = str(HITS)
    env["TAPE_HWDEC"] = hw
    if os.environ.get("TAPE_MPV_OPTS"):
        env["TAPE_MPV_OPTS"] = os.environ["TAPE_MPV_OPTS"]
    if os.environ.get("TAPE_MPV_LOG"):
        env["TAPE_MPV_LOG"] = os.environ["TAPE_MPV_LOG"]
    p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open(f"/out/dec-{hw}.out", "wb"), stderr=subprocess.STDOUT)
    h = wait_for(lambda: find("play"))
    time.sleep(1)
    d.click(ox + h["x"] + h["w"] / 2, oy + h["y"] + h["h"] / 2)
    wait_for(lambda: (find("player_state") or {}).get("loaded"))
    full = os.environ.get("FULLSCREEN") == "1"
    if full:
        d.key(33)  # f
    time.sleep(3)
    d.key(57)  # Space: pause, so the reference is the same frame
    wait_for(lambda: (find("player_state") or {}).get("paused"))
    time.sleep(3.5)  # the controls fade
    t = find("player_state")["time"]
    shot = d.shot()
    desk.save_png(shot, f"/out/dec-{hw}.png")
    # The picture: 16:9 across the window's width, in the middle.
    if full:
        cw = desk.SCREEN_W
        vh = round(cw * 9 / 16)
        top, left = (desk.SCREEN_H - vh) // 2, 0
    else:
        cw = W
        vh = round(W * 9 / 16)
        top, left = oy + (H - vh) // 2, ox
    got = np.asarray(Image.fromarray(shot[top:top + vh, left:left + cw, :3]).convert("RGB"), dtype=np.int16)
    ref_png = f"/out/ref-{hw}.png"
    subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{t:.3f}", "-i", path, "-frames:v", "1",
                    "-vf", f"scale={cw}:{vh}", "-y", ref_png], check=True)
    ref = np.asarray(Image.open(ref_png).convert("RGB"), dtype=np.int16)
    diff = float(np.abs(got - ref).mean())
    # Damage shows as rows unlike their neighbours: the share of rows far from both.
    rows = np.abs(got[1:-1] - (got[:-2] + got[2:]) / 2).mean(axis=(1, 2))
    streaky = float((rows > 12).mean())
    # Again after mpv redraws the same paused frame (subtitles on and off), to tell damage made
    # while drawing one frame from damage left over between frames.
    d.key(46)
    time.sleep(0.7)
    d.key(46)
    time.sleep(3.5)
    shot2 = d.shot()
    desk.save_png(shot2, f"/out/dec-{hw}-redrawn.png")
    got2 = shot2[top:top + vh, left:left + cw, :3].astype(np.int16)
    rows2 = np.abs(got2[1:-1] - (got2[:-2] + got2[2:]) / 2).mean(axis=(1, 2))
    redrawn = float((rows2 > 12).mean())
    d.key(29, True)
    d.key(16)
    d.key(29, False)
    p.wait(10)
    said = [e["detail"] for e in world.log_events() if e["event"] == "player.decoder"]
    with open(f"/out/dec-{hw}.mpv.log", "w") as f:
        for e in world.log_events():
            if e["event"].startswith("player."):
                f.write(f'{e["event"]} {e["detail"]}\n')
    print(json.dumps({"hwdec": hw, "used": said[-1] if said else "?", "time": round(t, 2),
                      "mean_diff": round(diff, 1), "streaky_rows": round(streaky, 3),
                      "redrawn_streaky_rows": round(redrawn, 3)}), flush=True)
