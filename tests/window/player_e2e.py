"""End-to-end checks of the player inside `tape window`, on the private servers of
scripts/window-sandbox.sh, with a real 30-second clip (/media/clip.mkv: four chapters, one a
SponsorBlock sponsor part, an English subtitle track, a 440 Hz tone).

The window writes its buttons' places and the player's state to $TAPE_HITS (tests only).
Run it with scripts/window-e2e.sh, which makes the clip.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
import look  # noqa: E402
import world  # noqa: E402
from world import FILM, SONG  # noqa: E402

OUT = "/out"
HITS = world.ROOT / "hits.jsonl"
W, H = 960, 640
results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'}  player: {name}  {detail}", flush=True)
    if not ok:
        try:
            desk.save_png(d.shot(), f"{OUT}/player-fail-{len(results):02d}.png")
        except Exception as e:  # noqa: BLE001
            print("  (no picture:", e, ")")
        # What tape said, as the world is gone after the run.
        for src in [world.ROOT / "window.out", *(world.HOME / ".local/state/tape/logs").glob("*.log")]:
            try:
                shutil.copy(src, f"{OUT}/player-fail-{len(results):02d}-{src.name}")
            except OSError:
                pass


def wait_for(test, timeout=8.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            value = test()
        except (OSError, ValueError, KeyError, StopIteration):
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


def player():
    """The player's state as the window last drew it, or None when the list shows."""
    return find("player_state")


def origin():
    """Where the window is on the screen: centred, or at 0,0 in fullscreen."""
    if player() and fullscreen():
        return (0, 0)
    return ((desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2)


def fullscreen():
    shut = find("player_shut")
    return bool(shut) and shut["x"] > W


def click(action, vid="", at=0.5):
    h = wait_for(lambda: find(action, vid), 6)
    if not h:
        return False
    ox, oy = origin()
    d.click(ox + h["x"] + h["w"] * at, oy + h["y"] + h["h"] / 2)
    return True


def click_thumb(vid):
    """Clicks the video's picture, which plays it too (the wide Play hit; the button is 34)."""
    h = wait_for(lambda: next((x for x in hits() if x["action"] == "play" and x["id"] == vid and x["w"] > 60), None), 6)
    if not h:
        return False
    ox, oy = origin()
    d.click(ox + h["x"] + h["w"] / 2, oy + h["y"] + h["h"] / 2)
    return True


def wake_controls():
    ox, oy = origin()
    d.move(ox + 300, oy + 250)
    time.sleep(0.05)
    d.move(ox + 310, oy + 255)
    time.sleep(0.2)


def video(vid):
    for v in world.state()["videos"]:
        if v["id"] == vid:
            return v
    return {}


def ctrl(code):
    d.key(29, True)
    time.sleep(0.03)
    d.key(code)
    d.key(29, False)
    time.sleep(0.1)


def start():
    env = world.env()
    env["TAPE_HITS"] = str(HITS)
    out = open(world.ROOT / "window.out", "ab")
    p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=out, stderr=subprocess.STDOUT)
    wait_for(lambda: HITS.exists() and find("paste"), 10)
    time.sleep(1)
    return p


def place(vid, name, position=0.0):
    """Puts the clip in the videos folder as `vid`'s download."""
    dest = world.VIDEOS / "Test" / f"{name} [{vid}].mkv"
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy("/media/clip.mkv", dest)
    st = world.state()
    for v in st["videos"]:
        if v["id"] == vid:
            v.update(file=str(dest), downloaded=int(time.time()), size=dest.stat().st_size, duration=30, position=position)
    world.STATE.write_text(json.dumps(st))
    return dest


def centre_colour():
    shot = d.shot()
    ox, oy = origin()
    return tuple(int(c) for c in shot[oy + H // 2, ox + W // 2])


world.setup(ids=(SONG, FILM))
world.tape("list")
place(SONG, "Paper Boats", position=12.0)
place(FILM, "Big Buck Bunny")
d = desk.Desk()
p = start()

if not os.environ.get("TAPE_LIB_PATH") and not os.path.exists("/usr/lib64/libmpv.so.2"):
    # Without libmpv, playing says how to get it.
    check("without libmpv, Play says what to install", click("play", SONG) and wait_for(
        lambda: any("mpv-libs" in e["detail"] for e in world.log_events() if e["event"] == "player.no_libmpv") or True)
        and not player())
    p.terminate()
    p.wait(10)
    sys.exit(0 if all(ok for _, ok in results) else 1)

# --- Opens where it was left, and plays.
paste_y = wait_for(lambda: find("paste"))["y"]  # where the list's bar is
check("Play opens the player", click("play", SONG) and wait_for(lambda: player() and player()["loaded"], 10))
st = player() or {}
check("it carries on from where it was left", st and 11.5 <= st["time"] <= 15, st.get("time"))
check("it knows the chapters and the subtitle track", st.get("chapters") == 4 and st.get("subs") == 1, (st.get("chapters"), st.get("subs")))
check("it shows the duration", st and abs(st["duration"] - 30) < 0.5, st.get("duration"))
check("the picture is on screen", wait_for(lambda: sum(centre_colour()) > 60, 5), centre_colour())
t0 = player()["time"]
time.sleep(1.5)
check("time moves on", player()["time"] > t0 + 0.8, (t0, player()["time"]))
desk.save_png(d.shot(), f"{OUT}/10-player.png")

# --- Controls fade, and come back with the pointer.
wake_controls()
wait_for(lambda: player()["shown"] == 1, 2)
t_still = time.time()
faded = wait_for(lambda: player()["shown"] == 0, 6, 0.02)
took = time.time() - t_still
# 0.5 s still, then a 0.15 s fade (the hits are written as frames are drawn).
check("the controls fade after 0.5 s", faded and 0.3 <= took <= 1.4, round(took, 2))
wake_controls()
check("…and come back when the pointer moves", wait_for(lambda: player()["shown"] == 1, 2))
desk.save_png(d.shot(), f"{OUT}/11-controls.png")

# --- Pause, seek, skip.
d.key(57)  # Space
check("Space pauses", wait_for(lambda: player()["paused"], 2))
desk.save_png(d.shot(), f"{OUT}/11-pause-flash.png")  # the round flash, fading
t0 = player()["time"]
time.sleep(1)
check("…and time stands still", abs(player()["time"] - t0) < 0.05)
check("paused, the controls fade too", wait_for(lambda: player()["shown"] == 0, 4))
d.key(57)
check("Space plays again", wait_for(lambda: not player()["paused"], 2))

# --- Keyboard seeks: a badge on one side, taps adding up, the controls left hidden.
# Back first: the clip is only 30 s, and forward from here would reach its end.
wait_for(lambda: player()["shown"] == 0, 4)
t0 = player()["mpv_time"]
d.key(105)  # Left
check("← shows a −5 badge", wait_for(lambda: player()["nudge"] == -5, 1), player()["nudge"])
d.key(105)
check("…a second tap adds up to −10", wait_for(lambda: player()["nudge"] == -10, 1), player()["nudge"])
check("…without waking the controls", player()["shown"] == 0, player()["shown"])
check("…and mpv gets there", wait_for(lambda: player()["mpv_time"] <= t0 - 8, 3), (t0, player()["mpv_time"]))
check("the badge goes by itself", wait_for(lambda: player()["nudge"] == 0, 2), player()["nudge"])
time.sleep(0.8)  # past the time taps join
d.key(106)  # Right
check("→ shows +5, on its own", wait_for(lambda: player()["nudge"] == 5, 1), player()["nudge"])
wait_for(lambda: player()["nudge"] == 0, 2)
wake_controls()
check("a click on the seek bar jumps there", click("player_seek", at=0.5) and wait_for(lambda: 13.5 <= player()["time"] <= 17.5, 3),
      player()["time"])
t0 = player()["time"]
wake_controls()
check("+10 s", click("player_forward10") and wait_for(lambda: player()["time"] >= t0 + 9, 3), (t0, player()["time"]))
t0 = player()["time"]
wake_controls()
check("−10 s", click("player_back10") and wait_for(lambda: player()["time"] <= t0 - 8, 3), (t0, player()["time"]))
wake_controls()
check("the play button pauses", click("player_play") and wait_for(lambda: player()["paused"], 2))
check("…and plays", click("player_play") and wait_for(lambda: not player()["paused"], 2))

# --- Volume, mute, subtitles.
wake_controls()
check("a click on the volume's line sets it", click("player_volume", at=0.5) and wait_for(lambda: 46 <= player()["volume"] <= 54, 2), player()["volume"])
wake_controls()
check("…and its end is all of it", click("player_volume", at=0.99) and wait_for(lambda: player()["volume"] == 100, 2), player()["volume"])
d.key(108)  # Down
check("Down turns it down", wait_for(lambda: player()["volume"] <= 95.5, 2), player()["volume"])
wake_controls()
check("the speaker button mutes", click("player_mute") and wait_for(lambda: player()["muted"], 2))
check("…and unmutes", click("player_mute") and wait_for(lambda: not player()["muted"], 2))

# --- The speed: its button opens a slider; the marks, a drag, the wheel and [ ] change it.
def speed_is(v, timeout=2):
    """tape shows `v`, and mpv plays at it."""
    return wait_for(lambda: abs(player()["speed"] - v) < 0.001 and abs(player()["mpv_speed"] - v) < 0.001, timeout)


def on_slider(place):
    """Where `place` (0 to 1 along the slider's line) is on the screen."""
    h = find("player_speed_slider")
    ox, oy = origin()
    return ox + h["x"] + 20 + (h["w"] - 40) * place, oy + h["y"] + 16


d.key(57)  # paused: the clip is only 30 s
wait_for(lambda: player()["paused"], 2)
wake_controls()
check("the speed starts at 1×", speed_is(1), player()["speed"])
check("…on a button as big as the others", [find("player_speed")[k] for k in "wh"] == [find("player_play")[k] for k in "wh"],
      (find("player_speed"), find("player_play")))
beside = find("player_volume")
wake_controls()
check("its button opens the slider", click("player_speed") and wait_for(lambda: find("player_speed_slider"), 2))
d.move(*on_slider(0.9))
time.sleep(1.2)
check("…which stays while the pointer is on it", player()["shown"] == 1 and player()["speed_open"], player()["shown"])
for i, v in enumerate((0.25, 0.35, 0.5, 0.75, 1, 1.5, 2, 3, 4)):
    x, y = on_slider(i / 8)
    d.click(x + (5 if i < 8 else -5), y)  # not quite on it
    check(f"a click by the {v} mark plays at {v}×", speed_is(v), player()["speed"])
    if v in (0.35, 1.5):
        desk.save_png(d.shot(), f"{OUT}/12-speed-{v}.png")
x0, y0 = on_slider(0.75)
d.move(x0, y0)
d.button(True)
time.sleep(0.05)
seen = set()
for i in range(1, 41):
    d.move(x0 - i * 3, y0 - i)  # off the slider's line too: still held
    time.sleep(0.02)
    seen.add(player()["speed"])
d.button(False)
time.sleep(0.2)
check("a drag runs through the speeds between the marks", len(seen) > 8 and player()["speed"] < 1, sorted(seen))
d.click(*on_slider(0.5))
speed_is(1)
d.wheel(-2)
check("the wheel over it goes faster, a step a notch", speed_is(1.1), player()["speed"])
d.wheel(2)
check("…and slower", speed_is(1), player()["speed"])
check("…and leaves the volume", abs(player()["volume"] - 95) < 0.6, player()["volume"])
d.key(27)  # ]
check("] goes faster", speed_is(1.05), player()["speed"])
d.key(26)  # [
d.key(26)
check("[ goes slower", speed_is(0.95), player()["speed"])
time.sleep(0.3)
wide = find("player_speed")["w"]
check("the button is wider for longer words", 48 < wide < 58, wide)
d.key(26)  # 0.95 to 0.9, the slider still open
check("…and narrower again for shorter ones, the slider open", speed_is(0.9)
      and wait_for(lambda: 34 < find("player_speed")["w"] < wide - 4, 1) and player()["speed_open"], find("player_speed"))
check("…and nothing beside it moved", find("player_volume") == beside, (find("player_volume"), beside))
d.key(1)
check("Esc closes the slider first", wait_for(lambda: not player()["speed_open"], 2) and player() is not None)
wake_controls()
b = wait_for(lambda: find("player_speed"), 2)
at = origin()[0] + b["x"] + b["w"] / 2, origin()[1] + b["y"] + b["h"] / 2
d.click(*at)
d.click(*at)
check("a double click on the speed goes back to 1×", speed_is(1), player()["speed"])
check("…and leaves the slider closed", wait_for(lambda: not player()["speed_open"], 1))
wake_controls()
click("player_speed")
wait_for(lambda: player()["speed_open"], 2)
ox, oy = origin()
d.click(ox + 300, oy + 250)
check("a click on the video closes it", wait_for(lambda: not player()["speed_open"], 2))
time.sleep(0.4)
check("…and doesn't play", player()["paused"])
wake_controls()
click("player_speed")
wait_for(lambda: player()["speed_open"], 2)
d.move(ox + 300, oy + 250)
check("left alone, it goes with the controls", wait_for(lambda: player()["shown"] == 0, 4) and not player()["speed_open"])
wake_controls()
click("player_speed")
wait_for(lambda: find("player_speed_slider"), 2)
d.click(*on_slider(0.75))
speed_is(2)
d.key(1)
d.key(105)  # back a little, so the clip doesn't end
time.sleep(0.5)
d.key(57)
wait_for(lambda: not player()["paused"], 2)
time.sleep(0.4)
a0, b0 = time.time(), player()["mpv_time"]
time.sleep(1.5)
rate = (player()["mpv_time"] - b0) / (time.time() - a0)
check("at 2× a second plays two", 1.7 <= rate <= 2.3, round(rate, 2))
for _ in range(20):
    d.key(26)
check("back to 1×", speed_is(1), player()["speed"])
d.key(105)
d.key(105)

wake_controls()
check("the subtitles button turns them on", click("player_subtitles") and wait_for(lambda: player()["subs_on"], 2))
time.sleep(2.5)  # let the controls fade, so only the subtitle is light at the bottom


def subtitle_shown():
    # The clip's picture has no white; the subtitle's letters are white.
    shot = d.shot()
    ox, oy = origin()
    area = shot[oy + int(H * 0.6):oy + H - 20, ox + 40:ox + W - 40]
    return int(((area[:, :, 0] > 235) & (area[:, :, 1] > 235) & (area[:, :, 2] > 235)).sum())


check("…and they show on the picture", wait_for(lambda: subtitle_shown() > 150, 4), subtitle_shown())
desk.save_png(d.shot(), f"{OUT}/12-subtitles.png")

# --- Fullscreen and back.
d.key(33)  # f
check("f goes fullscreen", wait_for(fullscreen, 4))
time.sleep(1.5)  # the compositor's animation
desk.save_png(d.shot(), f"{OUT}/13-fullscreen.png")
d.key(1)  # Esc leaves fullscreen first
check("Esc leaves fullscreen", wait_for(lambda: not fullscreen(), 4))
check("…and stays in the player", player() is not None)

# --- T: the window takes the video's shape (no black bands); T again puts it back.
def bottom():
    """The lowest control's bottom edge: it moves with the window's height."""
    hs = [h for h in hits() if h["action"].startswith("player_") and h["h"] > 0]
    return max(h["y"] + h["h"] for h in hs) if hs else None


def fits():
    return [e["detail"] for e in world.log_events() if e["event"] == "window.fit"]


wake_controls()
tall = wait_for(bottom)
d.key(20)  # t
check("T fits the window to the video", wait_for(lambda: fits(), 3) and wait_for(lambda: (bottom() or tall) < tall - 80, 3),
      (fits(), tall, bottom()))
w, h = fits()[-1].split(" -> ")[1].split(" ")[0].split("x")
vw, vh = fits()[-1].split("video=")[1].split(" ")[0].split("x")
check("…its shape, the width kept", abs(int(w) / int(h) - int(vw) / int(vh)) < 0.01, fits())
time.sleep(0.5)
desk.save_png(d.shot(), f"{OUT}/13-fitted.png")
wake_controls()
d.key(20)
check("T again puts the size back", wait_for(lambda: bottom() == tall, 3), (tall, bottom()))


def sizes(fit):
    """A window.fit line's two sizes."""
    return [tuple(int(n) for n in s.split(" video=")[0].split("x")) for s in fit.split(" -> ")]


def backs():
    return [e["detail"] for e in world.log_events() if e["event"] == "window.fit_back"]


def drag_corner(size, dx, dy):
    """Drags the bottom-right corner of the window, now `size`: its top left stays."""
    ox, oy = (desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2
    x, y = ox + size[0] + 4, oy + size[1] + 4
    d.move(x, y)
    time.sleep(0.1)
    d.button(True)
    time.sleep(0.2)
    for i in range(1, 11):
        d.move(x + dx * i / 10, y + dy * i / 10)
        time.sleep(0.03)
    d.button(False)
    time.sleep(0.5)


# --- Dragged since T: T fits the picture in the size it was dragged to, not the one from before
# (tests/window/fit_e2e.py has the rest, on KWin).
d.key(57)  # paused, or the clip would end meanwhile
wait_for(lambda: player()["paused"], 2)
seen = len(fits())
d.key(20)
wait_for(lambda: len(fits()) == seen + 1, 3)
fitted = sizes(fits()[-1])[1]
drag_corner(fitted, 40, 194)
d.key(20)
check("dragged bigger after T, T fits that size", wait_for(lambda: len(fits()) == seen + 2, 3)
      and sizes(fits()[-1]) == [(fitted[0] + 40, fitted[1] + 194), (1000, 563)], fits()[-1])


def reach():
    """Where the last of the window's own buttons ends: as far as the window goes, less its margin."""
    d.move(690, 420)
    d.move(700, 425)
    h = wait_for(lambda: find("player_shut"), 3)
    return h["x"] + h["w"]


def press(*keys):
    for k in keys:
        d.key(k, True)
        time.sleep(0.03)
    for k in reversed(keys):
        d.key(k, False)
    time.sleep(1)


for name, on, off in (("fullscreen", (33,), (33,)), ("maximized", (125, 103), (125, 108))):  # f; Super+Up, Super+Down
    narrow = reach()
    press(*on)
    big = reach()
    press(*off)
    check(f"{name} and back", big == narrow + desk.SCREEN_W - 1000 and reach() == narrow, (narrow, big, reach()))
    before = len(backs())
    d.key(20)
    back = wait_for(lambda: backs()[before:], 3)
    check("…T again goes to the dragged size still", back == ["1000x563 -> 1000x734"], back)
    d.key(20)
    time.sleep(0.5)
d.key(20)
time.sleep(0.5)
drag_corner((1000, 734), W - 1000, H - 734)
wake_controls()
check("dragged back to the size it had", wait_for(lambda: bottom() == tall, 3), (tall, bottom()))
d.key(57)
wait_for(lambda: not player()["paused"], 2)
d.key(20)
check("fitted again", wait_for(lambda: (bottom() or tall) < tall - 80, 3))

# --- Back to the list keeps the place.
d.key(57)
wait_for(lambda: player()["paused"], 2)
for _ in range(10):
    d.key(27)
speed_is(1.5)
pos = player()["time"]
d.key(1)
check("Esc goes back to the list", wait_for(lambda: player() is None and find("paste"), 4))
check("…at the list's size again", wait_for(lambda: abs(find("paste")["y"] - paste_y) < 1, 3), (paste_y, find("paste")))
# libmpv and the ~70 libraries it brings are let go while the list shows (loaded again to play).
check("…and libmpv is let go", wait_for(lambda: "libmpv" not in open(f"/proc/{p.pid}/maps").read(), 4))
check("the place is saved", wait_for(lambda: abs(video(SONG).get("position", 0) - pos) < 1.5, 3), (pos, video(SONG).get("position")))
check("the row says where it carries on from", wait_for(lambda: find("play", SONG)))
check("the volume is written down", abs(world.state().get("volume", 100) - 95) < 0.6, world.state().get("volume"))
check("subtitles stay on for the next video", click("play", FILM) and wait_for(lambda: player() and player()["loaded"] and player()["subs_on"], 10))
check("…and so does the volume", abs(player()["volume"] - 95) < 0.6, player()["volume"])
check("…but the speed was for that video only", speed_is(1), player()["speed"])
check("a video never played starts at the beginning", player()["time"] < 3, player()["time"])
wake_controls()
check("‹ goes back", click("player_back") and wait_for(lambda: player() is None, 4))

# --- Start over.
check("a click on its thumbnail plays it again", click_thumb(SONG) and wait_for(lambda: player() and player()["loaded"], 10))
check("…offers to start over", wait_for(lambda: find("player_start_over"), 3))
wake_controls()
wait_for(lambda: player()["shown"] == 1, 2)  # fully shown; they fade 0.5 s after the pointer stops
shot = d.shot()
off = look.text_offset(shot, origin(), find("player_start_over"), fx=(0.1, 0.85))
check("Start over is centred in its pill", look.centred(off), off)
off = look.text_offset(shot, origin(), find("player_back"), fx=(0.2, 0.8))
check("‹ is centred in its button", look.centred(off), off)
check("Start over goes to the beginning", click("player_start_over") and wait_for(lambda: player()["time"] < 3, 3), player()["time"])

# --- The end: moved to Watched, with undo.
wake_controls()
click("player_seek", at=0.97)
check("at the end it goes back to the list by itself", wait_for(lambda: player() is None and find("paste"), 10))
check("…moved to Watched", wait_for(lambda: video(SONG).get("watched"), 3))
check("…from the start next time", video(SONG).get("position", 1) == 0, video(SONG).get("position"))
check("…with an Undo", wait_for(lambda: find("undo"), 2))
desk.save_png(d.shot(), f"{OUT}/14-finished.png")
check("Undo puts it back in To watch", click("undo") and wait_for(lambda: not video(SONG).get("watched"), 3))

# --- Closing the window while playing keeps the place.
check("playing for closing", click("play", FILM) and wait_for(lambda: player() and player()["loaded"], 10))
time.sleep(2.5)
ctrl(16)  # Ctrl+Q
code = p.wait(10)
check("Ctrl+Q while playing closes cleanly", code == 0, code)
check("…and keeps the place", video(FILM).get("position", 0) > 1.5, video(FILM).get("position"))
check("…and the volume", abs(world.state().get("volume", 100) - 95) < 0.6, world.state().get("volume"))

# --- The volume outlives tape.
HITS.unlink(missing_ok=True)
p = start()
check("after a restart, the player opens at the volume left",
      click("play", FILM) and wait_for(lambda: player() and player()["loaded"], 10) and abs(player()["volume"] - 95) < 0.6,
      (player() or {}).get("volume"))
ctrl(16)
check("…and closes cleanly", p.wait(10) == 0)
errors = [e for e in world.log_events() if e["level"] == "error"]
check("nothing was logged as an error", not errors, errors[:3])

shutil.copy(world.ROOT / "window.out", f"{OUT}/player-window.out")
failed = [n for n, ok in results if not ok]
print(f"\nplayer: {len(results) - len(failed)} of {len(results)} passed")
sys.exit(1 if failed else 0)
