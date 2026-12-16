"""End-to-end checks of T (the window takes the video's shape) around everything else that changes
a window's size: real drags of its edges, fullscreen, maximizing, snapping, another scale, going
back to the list. Sizes are what KWin says of the window, not what tape says.

On the private KWin of scripts/window-sandbox.sh (TAPE_COMPOSITOR=kwin TAPE_GPU=1), with
scripts/make-test-clip.sh's clips in TAPE_MEDIA. Run it with scripts/window-e2e.sh. Another build,
to compare with: `... env TAPE_BIN=/tape/PATH /usr/bin/python3 /tape/tests/window/fit_e2e.py`.
"""
import json
import math
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
import kwin_desk  # noqa: E402
import world  # noqa: E402

OUT = "/out"
HITS = world.ROOT / "hits.jsonl"
WIDE, TALL, TURNED = world.SONG, world.FILM, world.TALK
CLIPS = {WIDE: ("/media/clip.mkv", 16, 9), TALL: ("/media/tall.mkv", 9, 16), TURNED: ("/media/turned.mp4", 9, 16)}
KEY_ESC, KEY_T, KEY_F, KEY_SPACE = 1, 20, 33, 57
MIN_W, MIN_H = 360, 320
results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'}  fit: {name}  {detail}", flush=True)


def wait_for(test, timeout=6.0, step=0.05):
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


def find(action, vid=""):
    for line in HITS.read_text().splitlines():
        h = json.loads(line)
        if h["action"] == action and h["id"] == vid:
            return h
    return None


def size():
    """The window's size once it stays the same for a moment."""
    last, since = None, time.time()
    deadline = time.time() + 6
    while time.time() < deadline:
        g = kwin.window()
        now = (g["w"], g["h"])
        if now != last:
            last, since = now, time.time()
        elif time.time() - since > 0.35:
            break
        time.sleep(0.05)
    return last


def drag(dx, dy, edge="corner", settle=True):
    """Drags the window's bottom-right corner (or its right or bottom edge), as a person does."""
    g = kwin.window()
    x = g["x"] + (g["w"] + 4 if edge != "bottom" else g["w"] / 2)
    y = g["y"] + (g["h"] + 4 if edge != "right" else g["h"] / 2)
    d.move(x, y)
    time.sleep(0.1)
    d.button(True)
    time.sleep(0.2)  # tape asks KWin for the resize, which starts where the pointer is by then
    for i in range(1, 11):
        d.move(x + dx * i / 10, y + dy * i / 10)
        time.sleep(0.03)
    d.button(False)
    return size() if settle else None


def drag_to(w, h):
    """Drags the corner until the window is `w`×`h`."""
    g = kwin.window()
    return drag(w - g["w"], h - g["h"])


def t():
    d.key(KEY_T)
    return size()


def picture(vid, window):
    """The picture's size in a window of size `window`."""
    _, vw, vh = CLIPS[vid]
    s = min(window[0] / vw, window[1] / vh)
    return vw * s, vh * s


def same(one, other):
    """The same size in whole logical pixels: at a fractional scale KWin rounds to the screen's."""
    return [round(v) for v in one] == [round(v) for v in other]


# How far T's size may be from the picture's shape: mpv draws the picture in whole pixels, rounded
# down, and T takes the size nearest it that mpv fills with no band (fit.zig), a pixel or two off.
NEAR = 2.5


def trimmed(vid, before, after):
    """The window went from `before` to the picture it showed: only the bands are gone."""
    pw, ph = picture(vid, before)
    return abs(after[0] - max(pw, MIN_W)) <= NEAR and abs(after[1] - max(ph, MIN_H)) <= NEAR


def kept(one, other):
    """The same, to the pixel or two T may take off the side the picture reaches across."""
    return 0 <= one - other <= 2


def play(vid):
    g = kwin.window()
    h = wait_for(lambda: find("play", vid))
    d.click(g["x"] + h["x"] + h["w"] / 2, g["y"] + h["y"] + h["h"] / 2)
    ok = wait_for(lambda: find("player_state")["loaded"], 10)
    time.sleep(0.3)
    d.key(KEY_SPACE)  # the clips are short: they mustn't end
    return ok and wait_for(lambda: find("player_state")["paused"])


def to_list():
    d.key(KEY_ESC)
    wait_for(lambda: find("paste"))
    return size()


def begin(w=860, h=660):
    """In the list, at this size."""
    if not find("paste"):
        d.key(KEY_ESC)
        wait_for(lambda: find("paste"))
        size()
    if kwin.window()["fullScreen"]:
        raise RuntimeError("still fullscreen")
    kwin.run(f"w.setMaximize(false, false); w.frameGeometry = {{x: 60, y: 60, width: {w}, height: {h}}};")
    return size()


world.setup(ids=(WIDE, TALL, TURNED))
world.tape("fetch")
st = world.state()
for v in st["videos"]:
    file = CLIPS[v["id"]][0]
    v.update(file=file, downloaded=int(time.time()), size=os.path.getsize(file), duration=30, position=0)
world.STATE.write_text(json.dumps(st))
d = desk.Desk()
kwin = kwin_desk.Kwin("tape")
env = world.env()
env["TAPE_HITS"] = str(HITS)
p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=open(f"{OUT}/window.out", "wb"), stderr=subprocess.STDOUT)
wait_for(lambda: HITS.exists() and find("paste"), 15)
time.sleep(1.5)

# --- T, and T again.
a = begin()
play(WIDE)
b = t()
check("T trims the bands", trimmed(WIDE, a, b), (a, b))
check("T again puts the size back", (c := t()) == a, c)
check("…and T fits again", (c := t()) == b, c)

# --- Drags after T: the new size counts, not the one from before.
for name, w, h in (("bigger", 1100, 800), ("smaller", 640, 500), ("wide and flat", 1200, 420), ("narrow and tall", 420, 800)):
    a = drag_to(w, h)
    b = t()
    check(f"dragged {name}, T trims what shows now", trimmed(WIDE, a, b), (a, b))
    check("…and T again goes back to the dragged size", (c := t()) == a, c)
    b = t()
a = drag(0, 150, "bottom")
b = t()
check("the bottom edge dragged down: T takes it back", trimmed(WIDE, a, b) and kept(a[0], b[0]), (a, b))
a = drag(170, 0, "right")
b = t()
check("the right edge dragged out: T takes it back", trimmed(WIDE, a, b) and kept(a[1], b[1]), (a, b))
a = drag(90, 160)
a2 = drag(-30, 40)
b = t()
check("two drags, then T: the last size counts", trimmed(WIDE, a2, b), (a, a2, b))
check("…and T again goes to it", (c := t()) == a2, c)

# --- In a hurry: T the moment the edge is let go, T over and over, a drag right after T.
begin()
play(WIDE)
t()
drag(1100 - 860, 800 - 484, settle=False)
b = t()
check("T right as a drag ends trims that drag's size", trimmed(WIDE, (1100, 800), b), b)
for _ in range(6):
    d.key(KEY_T)
check("T six times more: the same", (c := size()) == b, c)
check("…and once more goes back to the dragged size", (c := t()) == (1100, 800), c)
d.key(KEY_T)
g = kwin.window()
time.sleep(0.1)
a = drag_to(900, 760)
b = t()
check("a drag right after T, then T", trimmed(WIDE, a, b), (a, b))


# --- What is on the screen: the same picture, without the bands.
def bands():
    """The black rows and columns around the middle of the window: left, top, right, bottom."""
    g = kwin.window()
    # T shrinks the window about its middle, so it can sit at half a pixel (286.5): KWin draws it
    # from the next one, a half rounded up. round() takes 286.5 to 286, a black column that isn't
    # the window's.
    global place
    place = (g["x"], g["y"])
    x, y, w, h = (math.floor(g[k] + 0.5) for k in "xywh")
    shot = d.shot()[y:y + h, x:x + w].max(axis=2)
    row, column = shot[h // 2 - 20:h // 2 + 20].mean(axis=0) > 25, shot[:, w // 2 - 20:w // 2 + 20].mean(axis=1) > 25
    return int(row.argmax()), int(column.argmax()), int(row[::-1].argmax()), int(column[::-1].argmax())


# Not even one black row or column: mpv rounds the picture down, and a window rounded to its shape
# showed a black line down its right edge (1200×420: 747 wide for 746.67), or along its bottom
# (the small portrait clip 790 high: 444 wide for 444.4, and mpv draws it 789 high).
for vid, name, w, h in ((WIDE, "wide", 1000, 760), (TALL, "portrait", 900, 780),
                        (WIDE, "wide, bands at the sides", 1200, 420), (TALL, "portrait, 790 high", 900, 790)):
    begin()
    play(vid)
    t()
    a = drag_to(w, h)
    d.move(5, 5)
    time.sleep(3)  # the controls fade
    before = bands()
    desk.save_png(d.shot(), f"{OUT}/40-{name.replace(' ', '-')}-dragged.png")
    b = t()
    d.move(6, 6)
    time.sleep(3)
    after = bands()
    desk.save_png(d.shot(), f"{OUT}/41-{name.replace(' ', '-')}-fitted.png")
    shown = (a[0] - before[0] - before[2], a[1] - before[1] - before[3])
    check(f"{name}: bands before T, none after", max(before) > 50 and max(after) == 0, (before, after, place))
    check("…and the picture is as big as it was", abs(shown[0] - b[0]) <= 2 and abs(shown[1] - b[1]) <= 2, (shown, b))

# --- Back to the list.
a = begin()
play(WIDE)
b = t()
check("leaving the video undoes T", (c := to_list()) == a, (a, b, c))
play(WIDE)
t()
a = drag_to(1000, 720)
check("a size dragged after T stays in the list", (c := to_list()) == a, (a, c))
play(WIDE)
t()
drag_to(1120, 760)
a = size()
b = t()
check("dragged, then T: the list gets the dragged size", (c := to_list()) == a, (a, b, c))
play(WIDE)
t()
t()
check("T twice, then the list: as it was", (c := to_list()) == a, (a, c))

# --- Already the video's shape: nothing to do, nothing to go back to.
a = begin(960, 540)
play(WIDE)
check("no bands: T does nothing", (b := t()) == a, (a, b))
a = drag_to(1000, 760)
b = t()
check("…and a drag and T after it are right", trimmed(WIDE, a, b), (a, b))
check("…the list too", (c := to_list()) == a, c)

# --- The smallest window.
begin(MIN_W, MIN_H)
play(WIDE)
check("in the smallest window T does nothing", (b := t()) == (MIN_W, MIN_H), b)  # once: a second would undo it
a = drag_to(700, 620)
b = t()
check("…and a drag and T after it are right", trimmed(WIDE, a, b), (a, b))
check("…the list too", (c := to_list()) == a, c)
a = begin(500, 600)
play(WIDE)
b = t()
check("T stops at the smallest height", b == (500, MIN_H), (a, b))
check("…T again still goes back", (c := t()) == a, c)
to_list()

# --- Portrait, and filmed sideways (wide frames shown turned).
for vid, name in ((TALL, "a portrait video"), (TURNED, "one filmed sideways")):
    a = begin()
    play(vid)
    b = t()
    check(f"{name}: T trims the sides", trimmed(vid, a, b) and kept(a[1], b[1]), (a, b))
    check("…T again goes back", (c := t()) == a, c)
    t()
    a = drag_to(1000, 860)
    b = t()
    check("…dragged bigger, T trims what shows now", trimmed(vid, a, b) and kept(a[1], b[1]), (a, b))
    a = drag_to(380, 820)
    b = t()
    check("…dragged narrow, T trims the top and bottom", trimmed(vid, a, b) and kept(a[0], b[0]), (a, b))
    check("…and the list gets the dragged size", (c := to_list()) == a, c)
a = begin(MIN_W, 500)
play(TALL)
check("portrait at the smallest width: T does nothing", (b := t()) == a, (a, b))
a = drag_to(800, 700)
b = t()
check("…and a drag and T after it are right", trimmed(TALL, a, b), (a, b))
to_list()

# --- What isn't a drag leaves T's way back alone.
a = begin()
play(WIDE)
b = t()
kwin.run("workspace.activeWindow = null;")
time.sleep(0.4)
kwin.run("workspace.activeWindow = w;")
time.sleep(0.4)
kwin.run("w.minimized = true;")
time.sleep(0.4)
kwin.run("w.minimized = false; workspace.activeWindow = w;")
time.sleep(0.4)
g = kwin.window()
d.drag(g["x"] + g["w"] / 2, g["y"] + g["h"] * 0.4, g["x"] + g["w"] / 2 + 80, g["y"] + g["h"] * 0.4 + 50)
moved = kwin.window()
check("focus, minimizing and moving keep the fitted size", size() == b and (moved["x"], moved["y"]) != (g["x"], g["y"]), size())
check("…and T again goes back", (c := t()) == a, c)

# --- Fullscreen, maximized, snapped: the desktop's sizes, not the person's.
b = t()
for name, on, off in (
    ("fullscreen", lambda: d.key(KEY_F), lambda: d.key(KEY_F)),
    ("maximized", lambda: kwin.run("w.setMaximize(true, true);"), lambda: kwin.run("w.setMaximize(false, false);")),
    ("snapped", lambda: kwin.run("workspace.activeWindow = w; workspace.slotWindowQuickTileLeft();"),
     lambda: kwin.run("w.tile = null;")),
):
    on()
    time.sleep(0.6)
    big = size()
    check(f"{name}: T leaves the size alone", big != b and t() == big, big)
    off()
    time.sleep(0.6)
    check("…floating again it is fitted still", (c := size()) == b, c)
    check("…and T again goes back", (c := t()) == a, c)
    check("…and fits", (c := t()) == b, c)
d.key(KEY_F)
wait_for(lambda: kwin.window()["fullScreen"])
time.sleep(0.6)
g = kwin.window()
d.move(300, 300)
d.move(320, 320)
h = wait_for(lambda: find("player_back"))
d.click(h["x"] + h["w"] / 2, h["y"] + h["h"] / 2)
wait_for(lambda: find("paste"))
time.sleep(0.6)
check("closed in fullscreen, the list gets its size back", (c := size()) == a, (a, b, c))
for name, on, off in (
    ("maximized", "w.setMaximize(true, true);", "w.setMaximize(false, false);"),
    ("snapped", "workspace.activeWindow = w; workspace.slotWindowQuickTileLeft();", "w.tile = null;"),
):
    play(WIDE)
    b = t()
    kwin.run(on)
    time.sleep(0.6)
    big = to_list()
    kwin.run(off)
    time.sleep(0.6)
    check(f"closed while {name}, the list gets its size back once it floats", (c := size()) == a, (a, b, big, c))
    begin()
play(WIDE)
t()
a = drag_to(1040, 780)
d.key(KEY_F)
wait_for(lambda: kwin.window()["fullScreen"])
time.sleep(0.6)
d.key(KEY_F)
time.sleep(0.6)
b = t()
check("dragged, fullscreen and back: T trims the dragged size", trimmed(WIDE, a, b), (a, b))
check("…and the list gets it", (c := to_list()) == a, c)

# --- Other scales: a configure that says only that, and sizes that fall between pixels.
for scale in ("1.25", "1.5", "1"):
    a = begin(861, 661)
    play(WIDE)
    b = t()
    done = subprocess.run(["kscreen-doctor", f"output.1.scale.{scale}"], capture_output=True, timeout=20, env={**os.environ, "QT_QPA_PLATFORM": "wayland"})
    time.sleep(1.2)
    now = kwin.scale()
    if now != float(scale):
        print(f"SKIP  fit: scale {scale}: KWin is at {now}", done.stderr.decode(errors="replace")[-200:], flush=True)
        to_list()
        continue
    check(f"scale {scale} keeps the fitted size", same(c := size(), b), (b, c))
    kwin.run("workspace.activeWindow = null;")
    time.sleep(0.3)
    kwin.run("workspace.activeWindow = w;")
    time.sleep(0.3)
    check("…and T again goes back", same(c := t(), a), (a, c))
    g = kwin.window()
    a = drag_to(901, 701)
    b = t()
    kwin.run("workspace.activeWindow = null;")
    time.sleep(0.3)
    kwin.run("workspace.activeWindow = w;")
    time.sleep(0.3)
    pw, ph = picture(WIDE, a)
    check("…a drag and T are right", abs(b[0] - pw) <= NEAR and abs(b[1] - ph) <= NEAR, (a, b))
    check("…T again goes back to it, after a focus change", same(c := t(), a), (a, c))
    to_list()

d.key(29, True)
d.key(16)  # Ctrl+Q
d.key(29, False)
check("it closes cleanly", p.wait(10) == 0)
errors = [e for e in world.log_events() if e["level"] == "error"]
check("nothing was logged as an error", not errors, errors[:3])
failed = [n for n, ok in results if not ok]
print(f"\nfit: {len(results) - len(failed)} of {len(results)} passed")
sys.exit(1 if failed else 0)
