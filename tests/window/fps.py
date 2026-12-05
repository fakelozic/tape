"""Frames per second of `tape window`, inside scripts/window-sandbox.sh (TAPE_GPU=1, TAPE_MEDIA: a
folder holding "... [VIDEO_ID].mkv", at least a minute long; for 60 fps, a 60 fps one).
Usage: fps.py VIDEO_ID [N_VIDEOS]

Every frame tape draws rewrites $TAPE_HITS (tests only), so an inotify watch on its folder sees
each one, timed to the microsecond. Measured: idle, smooth scrolling, hovering, and playing the
video (VIDEO_ID, under /media) in a window and fullscreen, with N_VIDEOS in the list behind.
"""
import ctypes
import json
import os
import pathlib
import random
import select
import struct
import subprocess
import sys
import threading
import time

sys.path.insert(0, "/tape/tests/window")
import desk  # noqa: E402
import world  # noqa: E402

VID = sys.argv[1]
N = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
HITS = world.ROOT / "hits.jsonl"
W, H = 860, 660
OX, OY = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
R = {}


def say(*a):
    print(*a, flush=True)


# ---- every frame, by inotify ----------------------------------------------------------------------
libc = ctypes.CDLL("libc.so.6", use_errno=True)
IN_MOVED_TO, IN_CLOSE_WRITE = 0x80, 0x8
stamps = []
lock = threading.Lock()


def watch():
    world.ROOT.mkdir(parents=True, exist_ok=True)
    fd = libc.inotify_init1(0)
    libc.inotify_add_watch(fd, str(world.ROOT).encode(), IN_MOVED_TO | IN_CLOSE_WRITE)
    while True:
        select.select([fd], [], [])
        t = time.perf_counter()
        buf = os.read(fd, 65536)
        at = 0
        while at < len(buf):
            _wd, mask, _cookie, n = struct.unpack_from("iIII", buf, at)
            name = buf[at + 16:at + 16 + n].rstrip(b"\0")
            at += 16 + n
            if name == b"hits.jsonl" and mask & IN_MOVED_TO:
                with lock:
                    stamps.append(t)


threading.Thread(target=watch, daemon=True).start()


def cpu(pid):
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")


def threads(pid):
    out = {}
    for t in os.listdir(f"/proc/{pid}/task"):
        try:
            raw = open(f"/proc/{pid}/task/{t}/stat").read()
            name = raw[raw.index("(") + 1:raw.rindex(")")]
            f = raw.rsplit(")", 1)[1].split()
            out[f"{name}/{t}"] = (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")
        except (OSError, ValueError):
            pass
    return out


def measure(name, seconds, doing=None):
    """Frames drawn during `seconds`, while `doing(t)` is called every 4 ms or so (t from 0)."""
    with lock:
        stamps.clear()
    th0 = threads(p.pid)
    c0 = cpu(p.pid)
    t0 = time.perf_counter()
    calls = 0
    while (t := time.perf_counter() - t0) < seconds:
        if doing:
            doing(t)
            calls += 1
        time.sleep(0.004)
    with lock:
        s = [x for x in stamps if t0 <= x <= t0 + seconds]
    gaps = sorted((b - a) * 1000 for a, b in zip(s, s[1:]))
    out = {"fps": round(len(s) / seconds, 1), "cpu_pct": round((cpu(p.pid) - c0) / seconds * 100, 1)}
    if doing:
        out["test_steps_per_s"] = round(calls / seconds)
    if gaps:
        out.update(gap_ms_median=round(gaps[len(gaps) // 2], 1), gap_ms_p95=round(gaps[int(len(gaps) * 0.95)], 1),
                   gap_ms_max=round(gaps[-1], 1), over_25ms=sum(1 for g in gaps if g > 25))
    R[name] = out
    say(f"{name:38s} {out}")
    if out["cpu_pct"] > 8:
        th1 = threads(p.pid)
        busy = sorted(((round((v - th0.get(k, 0)) / seconds * 100, 1), k) for k, v in th1.items()), reverse=True)[:4]
        say("   busiest threads:", busy)
    return out


def hits():
    out = []
    try:
        for line in HITS.read_text().splitlines():
            try:
                out.append(json.loads(line))
            except ValueError:
                pass
    except OSError:
        pass
    return out


def find(action, vid=None):
    return next((h for h in hits() if h["action"] == action and (vid is None or h["id"] == vid)), None)


def vid_id(n):
    r = random.Random(f"s{n}")
    return "".join(r.choice(ALPHA) for _ in range(11))


# ---- the world: N videos, already with details, and the video to play ------------------------------
path = next(str(f) for f in sorted(pathlib.Path("/media").rglob(f"*[[]{VID}].mkv")))
info = json.loads(subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                  "stream=r_frame_rate,width,height:format=duration", "-of", "json", path],
                                 capture_output=True, text=True, check=True).stdout)
length = float(info["format"]["duration"])
num, den = info["streams"][0]["r_frame_rate"].split("/")
R["video"] = {"fps": round(int(num) / int(den), 2), "size": f'{info["streams"][0]["width"]}x{info["streams"][0]["height"]}'}
ids = [vid_id(i) for i in range(N - 1)]
wld = {i: {"title": f"Video {n} with a title long enough to need most of the row", "channel": f"Channel {n % 37}",
           "duration": 60 + n * 7 % 4000, "size": 1_000_000 + n} for n, i in enumerate(ids)}
wld[VID] = {"title": "The video to play", "channel": "Test", "duration": int(length), "size": os.path.getsize(path)}
world.setup(ids=[VID] + ids, world=wld)
code, _, err = world.tape("fetch", timeout=600)
st = world.state()
for v in st["videos"]:
    if v["id"] == VID:
        v.update(file=path, downloaded=int(time.time()), size=os.path.getsize(path), duration=int(length), position=1)
world.STATE.write_text(json.dumps(st))
say(f"world: {N} videos, fetch exit {code}; the video is {R['video']}")

d = desk.Desk()
env = world.env()
env["TAPE_HITS"] = str(HITS)
warm = subprocess.Popen([world.TAPE, "window"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(3)
warm.terminate()
warm.wait(10)
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open("/out/window.out", "wb"), stderr=subprocess.STDOUT)
t0 = time.time()
while not find("paste") and time.time() - t0 < 20:
    time.sleep(0.05)
d.move(OX + 430, OY + 330)
time.sleep(1)

# ---- the list ---------------------------------------------------------------------------------------
say("== the list")
curl = world.ROOT / "curl.log"
fetched = lambda: len(curl.read_text().splitlines()) if curl.exists() else 0  # noqa: E731
n0 = fetched()
measure("list, idle, thumbnails coming in", 3)
say(f"   ({fetched() - n0} thumbnails came in meanwhile)")
t0 = time.time()
while fetched() < N - 1 and time.time() - t0 < 300:
    time.sleep(0.5)
time.sleep(2)
say(f"   all {fetched()} thumbnails in")
measure("list, idle", 2)
def wheel_every(ms, direction=1):
    state = {"next": 0.0}

    def f(t):
        if t >= state["next"]:
            d.wheel(direction)
            state["next"] = t + ms / 1000
    return f


measure("list, wheel a step every 50 ms", 3, wheel_every(50))
measure("list, wheel a step every 150 ms", 3, wheel_every(150, -1))


def keys_every(code, ms):
    state = {"next": 0.0}

    def f(t):
        if t >= state["next"]:
            d.key(code, True)
            d.key(code, False)
            state["next"] = t + ms / 1000
    return f


measure("list, Page Down every 400 ms", 3, keys_every(109, 400))
measure("list, End then Home (long glides)", 3, lambda t: (d.key(107) if 0.0 <= t < 0.02 else d.key(102) if 1.5 <= t < 1.52 else None))


def sweep(t):
    y = OY + 120 + (t * 400) % 480
    d.move(OX + 300 + 100 * ((t * 2) % 1), y)


measure("list, pointer sweeping over rows", 3, sweep)
time.sleep(1.5)  # hover and scroll bar fades end
measure("list, idle again", 2)

# ---- the player -----------------------------------------------------------------------------------
say("== the player")
d.key(102)
time.sleep(1)
h = None
for _ in range(3):
    h = find("play", VID)
    if h:
        break
    d.key(107)
    time.sleep(0.8)
    h = find("play", VID)
    if h:
        break
    d.key(102)
    time.sleep(0.8)
if not h:
    say("PROBLEM: no Play button")
    p.terminate()
    sys.exit(1)
d.click(OX + h["x"] + h["w"] / 2, OY + h["y"] + h["h"] / 2)
time.sleep(1.5)
measure("player, controls showing", 2)
d.move(OX + 5, OY + 5)
time.sleep(4)  # the controls fade out
measure("player, playing, nothing else", 5)


def wiggle(t):
    d.move(OX + 400 + 30 * ((t * 7) % 1), OY + 300)


measure("player, pointer moving (controls up)", 3, wiggle)
time.sleep(3)
measure("player, wheel a step every 50 ms", 3, wheel_every(50))
time.sleep(3)
measure("player, playing again", 3)
time.sleep(4)
d.key(33)  # f: fullscreen
time.sleep(2)
d.move(5, 5)
time.sleep(4)
measure("player, fullscreen, playing", 5)
measure("player, fullscreen, pointer moving", 3, lambda t: d.move(800 + 30 * ((t * 7) % 1), 500))
d.key(1)  # leave fullscreen
time.sleep(1.5)
d.key(57)  # pause
time.sleep(4)
measure("player, paused", 3)
d.key(57)
time.sleep(1)
st_ = find("player_state")
R["player_state"] = st_
d.key(1)
time.sleep(0.5)
measure("list after the player, a toast up", 2.5)
time.sleep(5)
measure("list after the player, idle", 2)
d.key(29, True)
d.key(16)
d.key(29, False)
R["exit_code"] = p.wait(15)
mpv = [e["detail"] for e in world.log_events() if e["event"] in ("player.mpv", "player.hwdec", "egl.config")]
R["mpv_said"] = mpv[-8:]
say("exit", R["exit_code"])
print(json.dumps(R))
