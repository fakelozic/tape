"""What tape's buttons cost: frames drawn and CPU for a hover, a press, and buttons kept moving, in
the list and over a paused video, and how evenly those frames come. Inside scripts/window-sandbox.sh
(TAPE_HZ=144 for a 144 Hz Mutter, TAPE_GPU=1 to draw on the GPU, TAPE_MEDIA with
scripts/make-test-clip.sh's clip for the player's part).

Every frame tape draws rewrites $TAPE_HITS (tests only), and an inotify watch on its folder times
each one. That is when tape draws, one frame callback each; it isn't when a screen would show it.
Prints one JSON line of results at the end.
"""
import ctypes
import json
import os
import select
import struct
import subprocess
import sys
import threading
import time

sys.path.insert(0, "/tape/tests/window")
import desk  # noqa: E402
import world  # noqa: E402

HZ = int(os.environ.get("TAPE_HZ") or 60)
HITS = world.ROOT / "hits.jsonl"
W, H = 860, 660
OX, OY = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
R = {"hz": HZ}
libc = ctypes.CDLL("libc.so.6", use_errno=True)
stamps = []


def watch():
    fd = libc.inotify_init1(0)
    libc.inotify_add_watch(fd, str(world.ROOT).encode(), 0x80)  # IN_MOVED_TO
    while True:
        select.select([fd], [], [])
        t = time.perf_counter()
        buf = os.read(fd, 65536)
        at = 0
        while at < len(buf):
            _wd, _mask, _cookie, n = struct.unpack_from("iIII", buf, at)
            if buf[at + 16:at + 16 + n].rstrip(b"\0") == b"hits.jsonl":
                stamps.append(t)
            at += 16 + n


def ticks():
    f = open(f"/proc/{p.pid}/stat").read().rsplit(")", 1)[1].split()
    return int(f[11]) + int(f[12])


def switches():
    """Times the window's own thread went to sleep and woke."""
    for line in open(f"/proc/{p.pid}/status"):
        if line.startswith("voluntary_ctxt_switches"):
            return int(line.split()[1])


def find(action, vid=""):
    for line in HITS.read_text().splitlines():
        try:
            h = json.loads(line)
        except ValueError:
            continue
        if h["action"] == action and h["id"] == vid:
            return (OX + h["x"] + h["w"] / 2, OY + h["y"] + h["h"] / 2)
    return None


def once(name, act, seconds=2.5, before=None, times=5):
    """Frames tape draws because of one `act`, until it is quiet again (the middle of `times`)."""
    counts, spans = [], []
    for _ in range(times):
        if before:
            before()
        time.sleep(2.2)
        stamps.clear()
        t0 = time.perf_counter()
        act()
        time.sleep(seconds)
        s = list(stamps)
        counts.append(len(s))
        spans.append((s[-1] - t0) * 1000 if s else 0)
    R[name] = {"frames": sorted(counts)[times // 2], "until_ms": round(sorted(spans)[times // 2]), "all": counts}
    print(f"{name:36s} {R[name]}", flush=True)


def kept(name, seconds, step, every):
    """How evenly frames come while `step(n)` runs every `every` seconds, and what they cost."""
    time.sleep(2.5)
    stamps.clear()
    c0, t0, n = ticks(), time.perf_counter(), 0
    while (t := time.perf_counter() - t0) < seconds:
        if t >= n * every:
            step(n)
            n += 1
        time.sleep(0.001)
    s = list(stamps)
    gaps = sorted((b - a) * 1000 for a, b in zip(s, s[1:]))
    cpu = (ticks() - c0) / os.sysconf("SC_CLK_TCK")
    # A gap where nothing moved isn't a late frame: only gaps up to 4 frames count as missed.
    frame = 1000 / HZ
    R[name] = {
        "frames": len(s), "fps_while_moving": round(1000 / gaps[len(gaps) // 2], 1) if gaps else 0,
        "median_ms": round(gaps[len(gaps) // 2], 2) if gaps else 0, "p95_ms": round(gaps[int(len(gaps) * .95)], 2) if gaps else 0,
        "late": sum(1 for g in gaps if 1.5 * frame < g < 4.5 * frame),
        "cpu_pct": round(cpu / seconds * 100, 1), "cpu_ms_per_frame": round(cpu * 1000 / max(len(s), 1), 2),
    }
    print(f"{name:36s} {R[name]}", flush=True)


def idle(name, seconds=8):
    time.sleep(3)
    stamps.clear()
    c0, w0 = ticks(), switches()
    time.sleep(seconds)
    R[name] = {"frames": len(stamps), "cpu_ticks": ticks() - c0, "wakes": switches() - w0, "seconds": seconds}
    print(f"{name:36s} {R[name]}", flush=True)


long_list = [f"{n:011d}" for n in range(20)]
facts = {i: {"title": f"Video {n}", "channel": "Test", "duration": 60 + n, "size": 1_000_000} for n, i in enumerate(long_list)}
world.setup(ids=long_list, world=facts)
world.tape("fetch")
clip = "/media/clip.mkv"
if os.path.exists(clip):
    st = world.state()
    for v in st["videos"]:
        if v["id"] == long_list[-1]:
            v.update(file=clip, downloaded=int(time.time()), size=os.path.getsize(clip), duration=30, position=0)
    world.STATE.write_text(json.dumps(st))

threading.Thread(target=watch, daemon=True).start()
d = desk.Desk()
env = world.env()
env["TAPE_HITS"] = str(HITS)
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open("/out/window.out", "wb"), stderr=subprocess.STDOUT)
t0 = time.time()
while not (HITS.exists() and find("paste")) and time.time() - t0 < 20:
    time.sleep(0.05)
time.sleep(4)

away = (OX + 430, OY - 60)  # off the window: nothing hovered
paste, eye = find("paste"), find("toggle_tab")
rest = lambda: d.move(*away)  # noqa: E731
rest()
idle("list: idle, pointer away")
once("list: one hover on", lambda: d.move(*paste), before=rest)


def onto_paste():
    d.move(*paste)


once("list: one hover off", rest, before=onto_paste)
gear = find("toggle_settings")


def press():
    d.button(True)
    time.sleep(0.05)
    d.move(*away)  # dragged off, so letting go does nothing
    time.sleep(0.05)
    d.button(False)


once("list: press, drag off, let go", press, before=lambda: d.move(*gear))
kept("list: hover between two buttons", 10, lambda n: d.move(*(paste if n % 2 else eye)), 0.1)
d.move(*paste)
idle("list: idle, pointer on a button")

if find("play", long_list[-1]):
    rest()
    d.click(*find("play", long_list[-1]))
    time.sleep(2)
    d.key(57)  # pause
    d.move(OX + 300, OY + 250)
    time.sleep(0.4)
    play, back = find("player_play"), find("player_back10")
    if play and back:
        kept("player, paused: between two buttons", 10, lambda n: d.move(*(play if n % 2 else back)), 0.1)
        d.move(*play)
        idle("player, paused: idle on a button")
    d.key(1)
    time.sleep(1)

status = open(f"/proc/{p.pid}/status").read()
R["rss_mb"] = round(int(status.split("VmRSS:")[1].split()[0]) / 1024, 1)
p.terminate()
R["exit"] = p.wait(10)
print(json.dumps(R))
