"""Measures `tape window`'s memory and CPU: with the list showing, then playing a video.
Inside scripts/window-sandbox.sh, with TAPE_MEDIA a folder holding the video (read-only), and
TAPE_GPU=1 to measure on the GPU. Usage: measure.py VIDEO_ID [SECONDS]

The video is the downloaded one ("... [VIDEO_ID].mkv") found under /media; it plays from SECONDS
(default 600) and each part is measured for 20 s (the list for 10 s).

Prints one JSON line of results, and saves a picture of the player to /out.
"""
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402
import world  # noqa: E402

VID = sys.argv[1]
START = float(sys.argv[2]) if len(sys.argv) > 2 else 600.0
TICK = os.sysconf("SC_CLK_TCK")
HITS = world.ROOT / "hits.jsonl"


def sample(pid, seconds):
    """Average CPU (% of one core) and the largest and last resident memory over `seconds`."""
    def cpu():
        f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
        return (int(f[11]) + int(f[12])) / TICK

    def rss():
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) // 1024
        return 0

    def kinds():
        out = {}
        for line in open(f"/proc/{pid}/status"):
            if line.startswith(("RssAnon:", "RssFile:", "RssShmem:")):
                out[line.split(":")[0][3:].lower()] = int(line.split()[1]) // 1024
        return out

    c0, t0 = cpu(), time.time()
    peak = 0
    while time.time() - t0 < seconds:
        peak = max(peak, rss())
        time.sleep(0.5)
    # SMAPS=1: where the memory is, mapping by mapping, for each part.
    if os.environ.get("SMAPS") == "1":
        sample.n = getattr(sample, "n", 0) + 1
        with open(f"/out/smaps-{sample.n}.txt", "w") as f:
            f.write(open(f"/proc/{pid}/smaps").read())
    return {"cpu_percent": round((cpu() - c0) / (time.time() - t0) * 100, 1), "rss_mb_peak": peak, "rss_mb": rss(), **kinds()}


def find(action):
    for line in HITS.read_text().splitlines():
        h = json.loads(line)
        if h["action"] == action:
            return h
    return None


path = next(str(f) for f in sorted(__import__("pathlib").Path("/media").rglob(f"*[[]{VID}].mkv")))
length = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path],
                              capture_output=True, text=True, check=True).stdout)
world.setup(ids=(VID,), world={VID: {"title": "A video to measure", "channel": "Test", "duration": int(length),
                                     "size": os.path.getsize(path)}})
world.tape("list")
st = world.state()
for v in st["videos"]:
    if v["id"] == VID:
        v.update(file=path, downloaded=int(time.time()), size=os.path.getsize(path), duration=int(length),
                 position=START)
world.STATE.write_text(json.dumps(st))
d = desk.Desk()
env = world.env()
env["TAPE_HITS"] = str(HITS)
# Once first, as every start after the first one: the drawing program is kept compiled then.
warm = subprocess.Popen([world.TAPE, "window"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(4)
warm.terminate()
warm.wait(10)
HITS.unlink(missing_ok=True)
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open("/out/measure.out", "wb"), stderr=subprocess.STDOUT)
time.sleep(4)
secs = 20.0
result = {"gpu": os.environ.get("TAPE_GPU") == "1", "list": sample(p.pid, secs / 2)}
h = find("play")
ox, oy = (desk.SCREEN_W - 860) // 2, (desk.SCREEN_H - 660) // 2
d.click(ox + h["x"] + h["w"] / 2, oy + h["y"] + h["h"] / 2)
time.sleep(4)
result["playing"] = sample(p.pid, secs)
state = find("player_state")
result["player"] = state
desk.save_png(d.shot(), "/out/measure-player.png")
d.key(1)  # back to the list
time.sleep(3)
result["after"] = sample(p.pid, secs / 2)
p.terminate()
p.wait(10)
hw = [e["detail"] for e in world.log_events() if e["event"] == "player.mpv"]
result["mpv_said"] = hw[-6:]
result["egl"] = [e["detail"] for e in world.log_events() if e["event"] == "egl.config"][-1:]
print(json.dumps(result))
