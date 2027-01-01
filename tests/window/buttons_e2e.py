"""End-to-end checks of how tape's buttons behave (zui's: src/gui/controls.zig), in the list and
over a video, on the private servers of scripts/window-sandbox.sh: a headless Mutter, or KWin with
TAPE_COMPOSITOR=kwin TAPE_GPU=1. What a button shows is read off the screen; what it does, from the
files tape keeps. TAPE_MEDIA: scripts/make-test-clip.sh's clip, for the player's part.

Run it with scripts/window-e2e.sh.
"""
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
import world  # noqa: E402

OUT = "/out"
HITS = world.ROOT / "hits.jsonl"
W, H = 960, 640
OX, OY = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
KEY_ESC, KEY_TAB, KEY_SHIFT, KEY_SPACE, KEY_HOME, KEY_END = 1, 15, 42, 57, 102, 107
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'}  buttons: {name}  {detail}", flush=True)
    if not ok:
        desk.save_png(d.shot(), f"{OUT}/buttons-fail-{len(results):02d}.png")


def wait_for(test, timeout=5.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            value = test()
        except (OSError, ValueError, KeyError, TypeError):
            value = None
        if value:
            return value
        time.sleep(step)
    return None


def hits():
    out = []
    for line in HITS.read_text().splitlines():
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


def find(action, vid=""):
    return next((h for h in hits() if h["action"] == action and h["id"] == vid), None)


def middle(h):
    return OX + h["x"] + h["w"] / 2, OY + h["y"] + h["h"] / 2


def light(h, shot=None):
    """How bright the button is just inside its left edge, clear of its icon (0 to 255)."""
    shot = d.shot() if shot is None else shot
    x, y = round(OX + h["x"]) + 4, round(OY + h["y"] + h["h"] / 2)
    return round(float(shot[y - 1:y + 2, x:x + 2].mean()), 1)


def on(h, settle=0.35):
    d.move(*middle(h))
    time.sleep(settle)


def rest(settle=0.35):
    d.move(OX + 430, OY - 40)  # over the window: off it
    time.sleep(settle)


ids = [f"{n:011d}" for n in range(20)]
CLIP = ids[-1]
world.setup(ids=ids, world={i: {"title": f"Video {n}", "channel": "Test", "duration": 60 + n, "size": 1_000_000} for n, i in enumerate(ids)})
world.tape("fetch")
if os.path.exists("/media/clip.mkv"):
    st = world.state()
    for v in st["videos"]:
        if v["id"] == CLIP:
            v.update(file="/media/clip.mkv", downloaded=int(time.time()), size=os.path.getsize("/media/clip.mkv"), duration=30, position=0)
    world.STATE.write_text(json.dumps(st))

d = desk.Desk()
env = world.env()
env["TAPE_HITS"] = str(HITS)
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open(f"{OUT}/window.out", "wb"), stderr=subprocess.STDOUT)
wait_for(lambda: HITS.exists() and find("paste"), 15)
time.sleep(2)

# --- Hover and press show, and go.
rest()
gear, eye, get = find("toggle_settings"), find("go_watched"), next(h for h in hits() if h["action"] == "download" and h["y"] > 200)
shot = d.shot()
gear0, eye0, get0 = light(gear, shot), light(eye, shot), light(get, shot)
on(gear)
hovered = light(gear)
check("a button lights up under the pointer", hovered > gear0 + 5, (gear0, hovered))
d.button(True)
time.sleep(0.2)
pressed = light(gear)
check("…and more while held", pressed > hovered + 5, (hovered, pressed))
desk.save_png(d.shot(), f"{OUT}/20-held.png")
on(eye)
shot = d.shot()
check("dragged off, it is at rest again", abs(light(gear, shot) - gear0) < 3, (gear0, light(gear, shot)))
check("…and the one it is dragged over doesn't light up", abs(light(eye, shot) - eye0) < 3, (eye0, light(eye, shot)))
d.button(False)
time.sleep(0.35)
check("…letting go there does nothing", not find("group_none") and find("go_watched"))
check("…and then that one lights up", light(eye) > eye0 + 5, (eye0, light(eye)))
on(gear)
d.button(True)
time.sleep(0.05)
on(eye, 0.1)
on(gear, 0.1)
d.button(False)
check("dragged off and back on, it counts", wait_for(lambda: find("group_none")))
d.key(KEY_ESC)
check("Escape closes the options", wait_for(lambda: not find("group_none")))
rest()
shot = d.shot()
check("away from it, all is at rest", abs(light(gear, shot) - gear0) < 2 and abs(light(eye, shot) - eye0) < 2)

# --- A round one: lit, then darker while held, and a click counts once.
on(get)
lit = light(get)
check("a round button lights up too", lit > get0 + 5, (get0, lit))
d.button(True)
time.sleep(0.2)
check("…and is darker while held", light(get) < lit - 5, (lit, light(get)))
rest(0.1)
d.button(False)
d.click(*middle(find("view_grid")))
check("one click, one switch", wait_for(lambda: world.state().get("view") == "grid") and (time.sleep(0.4) or True)
      and world.state().get("view") == "grid")
d.click(*middle(find("view_list")))
check("…and back", wait_for(lambda: world.state().get("view") == "list"))

# --- The list moves under a still pointer: what comes under it lights up.
d.key(KEY_END)
time.sleep(1)
under = next(h for h in hits() if h["action"] == "download" and 60 < h["y"] < H - 160)
d.key(KEY_HOME)
time.sleep(1)
on(under)
d.key(KEY_END)
time.sleep(1.2)
other = next(h for h in hits() if h["action"] == "download" and 60 < h["y"] < H - 160 and h["id"] != under["id"])
shot = d.shot()
check("a button that comes under a still pointer lights up", light(under, shot) > light(other, shot) + 5, (light(other, shot), light(under, shot)))

# --- Tape's own keys: Tab goes through the places, Space a page down; no button takes them.
d.key(KEY_HOME)
time.sleep(0.8)
d.key(KEY_SPACE)
time.sleep(1)
first = {h["id"] for h in hits() if h["action"] == "download"}
check("Space goes a page down", ids[0] not in first and CLIP not in first, sorted(first)[:3])
d.key(KEY_HOME)


def names():
    return {h["id"] for h in hits() if h["id"]}


d.key(KEY_TAB)
check("Tab shows what is downloaded", wait_for(lambda: names() == {CLIP}), names())
d.key(KEY_TAB)
check("…then what was watched", wait_for(lambda: not names()), names())
d.key(KEY_SHIFT, True)
d.key(KEY_TAB)
d.key(KEY_TAB)
d.key(KEY_SHIFT, False)
check("…and Shift+Tab goes back", wait_for(lambda: len(names()) > 3), names())

# --- Nothing moves, nothing is drawn.
on(gear, 2)
drawn = HITS.stat().st_mtime_ns
time.sleep(2)
check("resting on a button draws nothing", HITS.stat().st_mtime_ns == drawn)

# --- The player's buttons, over a paused picture.
if world.STATE.exists() and "/media/clip.mkv" in world.STATE.read_text():
    d.key(KEY_HOME)
    time.sleep(0.8)
    d.click(*middle(wait_for(lambda: find("play", CLIP))))
    state = lambda: find("player_state")  # noqa: E731
    wait_for(lambda: state() and state()["loaded"], 10)
    time.sleep(1)
    d.key(KEY_SPACE)
    wait_for(lambda: state()["paused"])
    # Resting on the panel keeps the controls up.
    panel = find("player_panel")
    d.move(OX + panel["x"] + panel["w"] * 0.6, OY + panel["y"] + panel["h"] - 8)
    time.sleep(1)
    play, ahead, back = find("player_play"), find("player_forward10"), find("player_back")
    shot = d.shot()
    play0, back0 = light(play, shot), light(back, shot)
    on(play)
    hovered = light(play)
    check("a player button lights up under the pointer", hovered > play0 + 5, (play0, hovered))
    d.button(True)
    time.sleep(0.2)
    check("…and more while held", light(play) > hovered + 4, (hovered, light(play)))
    desk.save_png(d.shot(), f"{OUT}/21-player-held.png")
    on(ahead)
    d.button(False)
    time.sleep(0.4)
    check("dragged off it, letting go does nothing", state()["paused"])
    check("…and it is at rest again", abs(light(play) - play0) < 3, (play0, light(play)))
    on(back)
    check("‹ lights up", light(back) > back0 + 4, (back0, light(back)))
    d.click(*middle(play))
    check("a click on play plays", wait_for(lambda: not state()["paused"]))
    d.click(*middle(play))
    check("…and pauses", wait_for(lambda: state()["paused"]))
    time.sleep(2.5)
    drawn = HITS.stat().st_mtime_ns
    time.sleep(2)
    check("paused, resting on a button draws nothing", HITS.stat().st_mtime_ns == drawn)
    d.click(*middle(back))
    check("‹ goes back", wait_for(lambda: find("paste")))

p.terminate()
check("it closes cleanly", p.wait(10) == 0)
errors = [e for e in world.log_events() if e["level"] == "error"]
check("nothing was logged as an error", not errors, errors[:3])
print(f"\nbuttons: {sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
