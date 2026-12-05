"""Stress test of `tape window`, inside scripts/window-sandbox.sh (TAPE_GPU=1, TAPE_MEDIA: a folder
holding a downloaded video, "... [VIDEO_ID].mkv"). Usage: stress.py VIDEO_ID [N_VIDEOS] [PLAYS]
Takes about 15 minutes with the defaults (2000 videos, 30 plays).

1. a list of N videos with no details yet: start, details for all N, input latency meanwhile
2. scrolling the whole list (every thumbnail), fast
3. other programs changing the list: concurrent `tape add`s, and rapid edits of links.jsonc
4. PLAYS plays of the real video, back to the list each time: memory, threads, files
5. one play hammered with keys: seeks, pause, volume, fullscreen
6. Ctrl+Q: exit code, time, nothing left running
Prints a line per finding, then one JSON line of everything.
"""
import json
import os
import pathlib
import random
import re
import subprocess
import sys
import time

sys.path.insert(0, "/tape/tests/window")
import desk  # noqa: E402
import world  # noqa: E402

VID = sys.argv[1]
N = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
PLAYS = int(sys.argv[3]) if len(sys.argv) > 3 else 30
HITS = world.ROOT / "hits.jsonl"
W, H = 860, 660
OX, OY = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
R = {"n": N, "plays": PLAYS}
problems = []
rng = random.Random(7)
ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def say(*a):
    print(*a, flush=True)


def bad(what):
    problems.append(what)
    say("PROBLEM:", what)


def vid_id(n, salt="s"):
    r = random.Random(f"{salt}{n}")
    return "".join(r.choice(ALPHA) for _ in range(11))


def status(pid):
    s = {}
    for line in open(f"/proc/{pid}/status"):
        k = line.split(":")[0]
        if k in ("VmRSS", "Threads", "RssAnon", "RssFile"):
            s[k] = int(line.split()[1])
    s["fds"] = len(os.listdir(f"/proc/{pid}/fd"))
    return {"rss": s["VmRSS"] // 1024, "anon": s["RssAnon"] // 1024, "threads": s["Threads"], "fds": s["fds"]}


def cpu(pid):
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")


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


def stamp():
    try:
        st = HITS.stat()
        return (st.st_ino, st.st_mtime_ns)
    except OSError:
        return None


def latency(code=108):
    """Presses a key (Down by default) and waits for the next frame: ms, or None if none came in 5 s."""
    before = stamp()
    t0 = time.perf_counter()
    d.key(code)
    while time.perf_counter() - t0 < 5:
        if stamp() != before:
            return round((time.perf_counter() - t0) * 1000 - 80, 1)  # less the key's own 80 ms of waits
        time.sleep(0.005)
    return None


def alive():
    return p.poll() is None


def titled():
    try:
        return sum(1 for v in world.state()["videos"] if v.get("title"))
    except (OSError, ValueError):
        return -1


def child_count():
    """tape's children right now (yt-dlp, curl and the like)."""
    n = 0
    for d_ in os.listdir("/proc"):
        if d_.isdigit():
            try:
                if open(f"/proc/{d_}/stat").read().rsplit(")", 1)[1].split()[1] == str(p.pid):
                    n += 1
            except OSError:
                pass
    return n


# ---- the world: N videos, the real one first, all with thumbnails --------------------------------
path = next(str(f) for f in sorted(pathlib.Path("/media").rglob(f"*[[]{VID}].mkv")))
length = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path],
                              capture_output=True, text=True, check=True).stdout)
ids = [vid_id(i) for i in range(N - 1)]
wld = {i: {"title": f"Stress video {n} — a long enough title to wrap onto a second line maybe",
           "channel": f"Channel {n % 37}", "duration": 60 + n * 7 % 4000, "size": 1_000_000 + n} for n, i in enumerate(ids)}
wld[VID] = {"title": "The real video", "channel": "Test", "duration": int(length), "size": os.path.getsize(path)}
# Some odd ones: unavailable, offline, slow.
for i in ids[10:20]:
    wld[i]["error"] = "This video is unavailable"
for i in ids[20:25]:
    wld[i]["network"] = True
world.setup(ids=[VID] + ids, world=wld)
# Details of the real video only, and its download, so it can be played; the rest have none yet.
world.setup(ids=[VID], world=wld)
world.tape("list")
st = world.state()
for v in st["videos"]:
    if v["id"] == VID:
        v.update(file=path, downloaded=int(time.time()), size=os.path.getsize(path), duration=int(length), position=600)
world.STATE.write_text(json.dumps(st))
lines = ["// To watch", "["] + [f'  "https://youtu.be/{i}",' for i in [VID] + ids] + ["]"]
world.LINKS.write_text("\n".join(lines) + "\n")
from PIL import Image  # noqa: E402
for n, i in enumerate(ids):
    if n % 50 != 3:  # a few without a thumbnail
        Image.new("RGB", (320, 180), ((n * 37) % 255, (n * 91) % 255, (n * 13) % 255)).save(world.THUMBS / f"{i}.webp", "WEBP")

d = desk.Desk()
env = world.env()
env["TAPE_HITS"] = str(HITS)
# Once first so the drawing program is kept, as on every start but the first.
warm = subprocess.Popen([world.TAPE, "window"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(3)
warm.terminate()
warm.wait(10)
# The warm-up may have fetched some details: forget them, so phase 1 starts from none.
st = world.state()
st["videos"] = [v for v in st["videos"] if v["id"] == VID]
world.STATE.write_text(json.dumps(st))
HITS.unlink(missing_ok=True)

# ---- 1. start with N videos, details for all of them ---------------------------------------------
say(f"== 1. {N} videos, no details yet")
t0 = time.time()
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open("/out/window.out", "wb"), stderr=subprocess.STDOUT)
while not find("paste") and time.time() - t0 < 30:
    time.sleep(0.01)
R["first_frame_s"] = round(time.time() - t0, 2)
say("first frame after", R["first_frame_s"], "s;", status(p.pid))
lat, rss, kids = [], [], []
c0 = cpu(p.pid)
t1 = time.time()
want = N - 15  # the unavailable and offline ones get no title
while time.time() - t1 < 600 and alive():
    got = titled()
    rss.append(status(p.pid)["rss"])
    kids.append(child_count())
    lat.append(latency(108 if len(lat) % 2 == 0 else 103))
    if got >= want:
        break
    time.sleep(1)
R["details_s"] = round(time.time() - t1, 1)
R["details_titled"] = titled()
R["details_cpu_pct"] = round((cpu(p.pid) - c0) / (time.time() - t1) * 100, 1)
R["details_latency_ms"] = {"median": sorted(x for x in lat if x is not None)[len(lat) // 2] if any(lat) else None,
                           "max": max((x for x in lat if x is not None), default=None),
                           "missed": sum(1 for x in lat if x is None)}
R["details_rss_peak"] = max(rss)
R["details_children_max"] = max(kids)
say("details:", R["details_titled"], "of", N, "in", R["details_s"], "s; tape cpu", R["details_cpu_pct"], "%; latency",
    R["details_latency_ms"], "; rss peak", R["details_rss_peak"], "MB; children at most", R["details_children_max"])
if R["details_titled"] < want:
    bad(f"only {R['details_titled']} of {want} got details")
if R["details_latency_ms"]["missed"]:
    bad(f"{R['details_latency_ms']['missed']} key presses drew nothing for 5 s during details")
time.sleep(3)
R["after_details"] = status(p.pid)
say("settled:", R["after_details"])

# ---- 2. scroll everything ------------------------------------------------------------------------
say("== 2. scrolling the whole list")
d.move(OX + 430, OY + 330)
c0, t1 = cpu(p.pid), time.time()
lat = []
for _ in range(3):
    for _ in range(N // 3):
        d.wheel(1)
        time.sleep(0.004)
    lat.append(latency(109))  # Page Down
    for _ in range(N // 3):
        d.wheel(-1)
        time.sleep(0.004)
    lat.append(latency(104))  # Page Up
for _ in range(N // 6):  # Page Down through it all, by keys
    d.key(109, True)
    d.key(109, False)
    time.sleep(0.01)
lat.append(latency(107))  # End
time.sleep(5)
R["scroll_s"] = round(time.time() - t1, 1)
R["scroll_cpu_pct"] = round((cpu(p.pid) - c0) / (time.time() - t1) * 100, 1)
R["scroll_latency_ms"] = lat
R["thumbs_fetched"] = len((world.ROOT / "curl.log").read_text().splitlines()) if (world.ROOT / "curl.log").exists() else 0
R["after_scroll"] = status(p.pid)
say("scrolled for", R["scroll_s"], "s; cpu", R["scroll_cpu_pct"], "%; latency", lat, "; thumbnails fetched",
    R["thumbs_fetched"], ";", R["after_scroll"])
if not alive():
    bad("tape died while scrolling")
if any(x is None for x in lat):
    bad("a key press drew nothing for 5 s while scrolling")

# ---- 3. other programs changing the list ---------------------------------------------------------
say("== 3. concurrent tape add, and rapid edits of links.jsonc")
d.key(102)  # Home
added = [[vid_id(k * 100 + j, "add") for j in range(10)] for k in range(20)]
for batch in added:
    for i in batch:
        wld[i] = {"title": "Added " + i, "channel": "Adders", "duration": 100, "size": 1_000_000}
(world.ROOT / "world.json").write_text(json.dumps(wld))
t1 = time.time()
procs = [subprocess.Popen([world.TAPE, "add", *[f"https://youtu.be/{i}" for i in batch]], env=world.env(),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) for batch in added]
codes = [(q.wait(120), q.stderr.read().decode(errors="replace")[-200:]) for q in procs]
R["adds_failed"] = [c for c in codes if c[0] != 0]
text = world.LINKS.read_text()
missing = [i for b in added for i in b if i not in text]
R["adds_missing"] = len(missing)
say(f"20 concurrent adds of 10 links: {len(R['adds_failed'])} failed, {len(missing)} links missing, "
    f"{round(time.time() - t1, 1)} s")
if R["adds_failed"]:
    bad(f"tape add failed: {R['adds_failed'][:3]}")
if missing:
    bad(f"{len(missing)} added links missing from links.jsonc")
# An editor saving the file over and over: in place, and by rename, with links coming and going.
base = world.LINKS.read_text()
extra = [vid_id(k, "edit") for k in range(100)]
lat = []
for k in range(60):
    keep = extra[: rng.randint(0, 100)]
    body = base.rstrip().rstrip("]") + "".join(f'  "https://youtu.be/{i}",\n' for i in keep) + "]\n"
    if k % 2:
        tmp = world.LINKS.with_suffix(".tmp")
        tmp.write_text(body)
        os.replace(tmp, world.LINKS)
    else:
        with open(world.LINKS, "r+") as f:
            f.truncate(0)
            f.write(body[: len(body) // 2])
            f.flush()
            time.sleep(0.002)  # half-written for a moment, like a slow editor
            f.write(body[len(body) // 2:])
    time.sleep(rng.choice([0.0, 0.01, 0.05, 0.2]))
    if k % 10 == 9:
        lat.append(latency())
world.LINKS.write_text(base)
time.sleep(4)
R["edits_latency_ms"] = lat
R["after_edits"] = status(p.pid)
code, listed, _ = world.tape("list")
say("60 edits; latency", lat, ";", R["after_edits"], "; tape list exit", code)
if not alive():
    bad("tape died while the list was edited")
if any(x is None for x in lat):
    bad("a key press drew nothing for 5 s while the list was edited")
warns = [e for e in world.log_events() if e.get("level") in ("warn", "error")]
R["log_warnings"] = {}
for e in warns:
    R["log_warnings"][e["event"]] = R["log_warnings"].get(e["event"], 0) + 1
say("log warnings so far:", R["log_warnings"])

# ---- 4. play and close, again and again ----------------------------------------------------------
say(f"== 4. {PLAYS} plays of the real video")
time.sleep(25)  # details of the added ones
d.key(102)  # Home: the real video is at the top or the bottom
time.sleep(0.5)


def play_hit():
    h = find("play", VID)
    if not h:
        d.key(107)  # End
        time.sleep(0.6)
        h = find("play", VID)
    if not h:
        d.key(102)
        time.sleep(0.6)
        h = find("play", VID)
    return h


cycles = []
for n in range(PLAYS):
    h = None
    for _ in range(3):
        h = play_hit()
        if h:
            break
    if not h:
        bad(f"play {n + 1}: no Play button for the real video")
        break
    d.click(OX + h["x"] + h["w"] / 2, OY + h["y"] + h["h"] / 2)
    t1 = time.time()
    st_ = None
    while time.time() - t1 < 10:
        st_ = find("player_state")
        if st_ and st_.get("loaded"):
            break
        time.sleep(0.05)
    opened = round(time.time() - t1, 2)
    if not (st_ and st_.get("loaded")):
        bad(f"play {n + 1}: the video didn't load in 10 s")
    time.sleep(rng.choice([0.3, 1.0, 2.5]))  # sometimes back almost at once
    playing = status(p.pid)
    d.key(1)  # Esc
    t1 = time.time()
    while time.time() - t1 < 5 and find("player_state"):
        time.sleep(0.05)
    time.sleep(2.5)
    after = status(p.pid)
    cycles.append({"open_s": opened, "playing": playing, "after": after})
    say(f"play {n + 1}: loaded in {opened} s; playing {playing['rss']} MB; back {after['rss']} MB, "
        f"{after['threads']} threads, {after['fds']} files")
    if not alive():
        bad(f"tape died on play {n + 1}")
        break
R["cycles"] = cycles
if len(cycles) >= 10:
    tail = [c["after"]["rss"] for c in cycles[5:]]
    xs = list(range(len(tail)))
    mx, my = sum(xs) / len(xs), sum(tail) / len(tail)
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, tail)) / sum((x - mx) ** 2 for x in xs)
    R["rss_mb_per_play"] = round(slope, 2)
    R["threads_grew"] = cycles[-1]["after"]["threads"] - cycles[4]["after"]["threads"]
    R["fds_grew"] = cycles[-1]["after"]["fds"] - cycles[4]["after"]["fds"]
    say("after play 5 on: memory", round(slope, 2), "MB per play; threads", R["threads_grew"], "; files", R["fds_grew"])
    if slope > 0.5:
        bad(f"memory grows {slope:.2f} MB per play")
    if R["threads_grew"] > 0 or R["fds_grew"] > 0:
        bad(f"threads +{R['threads_grew']}, files +{R['fds_grew']} over the plays")

# ---- 5. one play, hammered -----------------------------------------------------------------------
say("== 5. keys hammered in the player")
h = play_hit()
if h and alive():
    d.click(OX + h["x"] + h["w"] / 2, OY + h["y"] + h["h"] / 2)
    time.sleep(3)
    t1 = time.time()
    keys = [105, 106, 36, 38, 103, 108, 57, 50]  # Left Right j l Up Down Space m
    pressed = 0
    for k in range(400):
        d.key(rng.choice(keys), True)
        d.key(rng.choice(keys), False)
        pressed += 1
        if k % 50 == 49:
            d.key(33)  # f: fullscreen and back
            time.sleep(0.15)
            d.key(33)
            time.sleep(0.15)
    for code in (105, 106, 57, 50):
        d.key(code, False)
    time.sleep(2)
    st_ = find("player_state")
    R["hammer_s"] = round(time.time() - t1, 1)
    R["hammer_state"] = st_
    R["hammer"] = status(p.pid)
    say(f"{pressed} random keys + 16 fullscreen flips in {R['hammer_s']} s; player still there: {bool(st_)};",
        R["hammer"])
    if not alive():
        bad("tape died in the hammered player")
    elif not st_:
        bad("the player was gone after the hammering")
    lat = latency(106)
    say("then Right drew in", lat, "ms")
    if lat is None:
        bad("the player stopped drawing after the hammering")
    d.key(1)
    time.sleep(0.4)
    d.key(1)
    time.sleep(2)
else:
    bad("no Play button for the hammering")

# ---- 6. quit ---------------------------------------------------------------------------------------
say("== 6. Ctrl+Q")
R["before_quit"] = status(p.pid) if alive() else None
d.key(29, True)
d.key(16)
d.key(29, False)
t1 = time.time()
try:
    R["exit_code"] = p.wait(15)
except subprocess.TimeoutExpired:
    R["exit_code"] = None
    bad("tape didn't quit in 15 s")
    p.kill()
R["quit_s"] = round(time.time() - t1, 2)
time.sleep(0.5)
left = []
for d_ in os.listdir("/proc"):
    if d_.isdigit():
        try:
            cmd = open(f"/proc/{d_}/cmdline").read().replace("\0", " ")
        except OSError:
            continue
        if "fake_ytdlp" in cmd or "fake_curl" in cmd or "tape window" in cmd:
            left.append(cmd[:100])
R["left_running"] = left
say("exit", R["exit_code"], "in", R["quit_s"], "s; left running:", left or "nothing")
if R["exit_code"] != 0:
    bad(f"exit code {R['exit_code']}")
if left:
    bad(f"{len(left)} processes left running")
warns = [e for e in world.log_events() if e.get("level") in ("warn", "error")]
R["log_warnings"] = {}
for e in warns:
    R["log_warnings"][e["event"]] = R["log_warnings"].get(e["event"], 0) + 1
say("log warnings:", R["log_warnings"])
crash = [l for l in open("/out/window.out", errors="replace") if re.search(r"panic|Segmentation|abort|core dumped", l)]
if crash:
    bad("crash lines in tape's output: " + crash[0][:200])
R["problems"] = problems
for f in world.LOGS.glob("*.log"):
    (pathlib.Path("/out") / f.name).write_text(f.read_text(errors="replace"))
say("== problems:", len(problems))
for x in problems:
    say("  -", x)
print(json.dumps(R))
