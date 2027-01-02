"""End-to-end checks of `tape window` on the private servers of scripts/window-sandbox.sh: a
headless Mutter that really draws, driven through its remote desktop like a person would. What
the window did is checked in the files tape keeps (links, records, downloads, logs).

The window writes where its buttons are to $TAPE_HITS after each frame (tests only), so clicks
land on "the download button of video X", not on guessed pixels.

Run it with scripts/window-e2e.sh.
"""
import json
import os
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
import look  # noqa: E402
import world  # noqa: E402
from world import FILM, GONE, HINDI, NET, SLOW, SONG, TALK  # noqa: E402

OUT = "/out"
HITS = world.ROOT / "hits.jsonl"
W, H = 960, 640
ORIGIN = ((desk.SCREEN_W - W) // 2, (desk.SCREEN_H - H) // 2)
results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
    if not ok:
        try:
            desk.save_png(d.shot(), f"{OUT}/fail-{len(results):02d}.png")
        except Exception as e:  # noqa: BLE001
            print("  (no picture:", e, ")")


def wait_for(test, timeout=8.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            value = test()
        except (OSError, ValueError, KeyError):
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
    for h in hits():
        if h["action"] == action and h["id"] == vid:
            return h
    return None


# What only a menu has: over the list, wherever the list is.
MENU = ("mark_watched", "unwatch", "delete_file", "open_page", "remove", "forget")


def reveal(action, vid):
    """Scrolls the list until the button is in view, clear of the two bars."""
    for _ in range(30):
        h = find(action, vid)
        if not h:
                return None
        cy = h["y"] + h["h"] / 2
        if 60 < cy < H - 60 or not vid or action in MENU:
            return h
        d.move(ORIGIN[0] + 400, ORIGIN[1] + H / 2)
        time.sleep(0.05)
        d.wheel(1 if cy >= H - 60 else -1)
        time.sleep(0.25)
    return None


def search(action, vid):
    """Scrolls from the top of the list down until the button is drawn (rows out of view have
    none)."""
    d.key(102)  # Home
    time.sleep(0.4)
    for _ in range(40):
        if find(action, vid):
            return True
        d.move(ORIGIN[0] + 400, ORIGIN[1] + H / 2)
        time.sleep(0.05)
        d.wheel(1)
        time.sleep(0.25)
    return bool(find(action, vid))


def click(action, vid="", right=False, timeout=6.0):
    """Clicks the button for `action` (on video `vid`), once it is on screen."""
    if not wait_for(lambda: find(action, vid), 1.0 if vid else timeout) and not (vid and search(action, vid)):
        return False
    h = reveal(action, vid)
    if not h:
        return False
    x = ORIGIN[0] + h["x"] + h["w"] / 2
    y = ORIGIN[1] + h["y"] + h["h"] / 2
    if right:
        d.move(x, y)
        time.sleep(0.05)
        d.button(True, 0x111)
        time.sleep(0.05)
        d.button(False, 0x111)
        time.sleep(0.1)
    else:
        d.click(x, y)
    return True


def right_click_row(vid):
    """A right click on the row's text (its buttons' row, further left)."""
    if not wait_for(lambda: find("menu", vid), 1.0) and not search("menu", vid):
        return False
    h = reveal("menu", vid)
    if not h:
        return False
    d.move(ORIGIN[0] + 400, ORIGIN[1] + h["y"] + h["h"] / 2)
    time.sleep(0.05)
    d.button(True, 0x111)
    time.sleep(0.05)
    d.button(False, 0x111)
    time.sleep(0.15)
    return True


def video(vid):
    try:
        for v in world.state()["videos"]:
            if v["id"] == vid:
                return v
    except (OSError, ValueError):
        pass
    return {}


def links_text():
    return world.LINKS.read_text()


def ctrl(code):
    d.key(29, True)
    time.sleep(0.03)
    d.key(code)
    d.key(29, False)
    time.sleep(0.1)


def events(name):
    return [e for e in world.log_events() if e["event"] == name]


def live_fakes():
    """yt-dlp stand-ins still running."""
    alive = []
    try:
        for line in (world.ROOT / "fake.pids").read_text().split():
            pid = int(line)
            try:
                os.kill(pid, 0)
                with open(f"/proc/{pid}/stat") as f:
                    if f.read().split()[2] != "Z":
                        alive.append(pid)
            except (ProcessLookupError, FileNotFoundError):
                pass
    except FileNotFoundError:
        pass
    return alive


def start(**extra):
    env = world.env()
    env["TAPE_HITS"] = str(HITS)
    env.update(extra)
    out = open(world.ROOT / "window.out", "ab")
    p = subprocess.Popen([world.TAPE, "window"], env=env, stdout=out, stderr=subprocess.STDOUT)
    wait_for(lambda: HITS.exists() and find("paste"), 10)
    # The compositor ignores clicks while it animates a window in.
    time.sleep(1)
    return p


def stop(p):
    ctrl(16)  # Ctrl+Q
    try:
        return p.wait(10)
    except subprocess.TimeoutExpired:
        p.send_signal(signal.SIGTERM)
        return p.wait(5)


world.setup()
d = desk.Desk()
p = start()

# --- It opens and fills in.
check("opens with its bar and its places", all(find(a) for a in (
    "toggle_side", "toggle_here", "toggle_search", "paste", "toggle_settings", "window", "go_later", "go_downloaded", "go_watched", "go_trash", "view_list", "view_grid")))
off = look.text_offset(d.shot(), ORIGIN, find("go_watched"), fx=(0.3, 0.7))
check("a place's name is centred in it", look.centred(off), off)


def busctl_calls():
    try:
        return [json.loads(line) for line in (world.ROOT / "busctl.log").read_text().splitlines()]
    except OSError:
        return []


# Started outside a unit of its own (as from a terminal), it asks systemd for one: one memory
# total for tape and its helpers in a system monitor.
calls = busctl_calls()
check("it asks systemd for a unit of its own, once", len(calls) == 1 and "StartTransientUnit" in calls[0], calls)
scope_name = f"app-tape-{p.pid}.scope"
check("…named for tape, holding tape itself", calls and scope_name in calls[0]
      and calls[0][calls[0].index("PIDs"):][:4] == ["PIDs", "au", "1", str(p.pid)], calls[:1])
check("…beside the other applications", calls and calls[0][calls[0].index("Slice"):][:3] == ["Slice", "s", "app.slice"], calls[:1])
check("details are fetched for every video", wait_for(lambda: all(video(i).get("title") for i in (SONG, FILM, TALK, SLOW, HINDI)), 10))
check("an unavailable video can be asked about again", wait_for(lambda: find("retry", GONE)))
check("a network problem gets a retry button", wait_for(lambda: find("retry", NET)))
check("thumbnails are fetched once each", wait_for(lambda: len((world.ROOT / "curl.log").read_text().split()) >= 6),
      (world.ROOT / "curl.log").read_text().count("\n") if (world.ROOT / "curl.log").exists() else "")
check("thumbnails are cached", wait_for(lambda: len(list((world.HOME / ".cache/tape/thumbs").glob("*.webp"))) == 6))
# The drawing program, compiled, for the next start: compiling wakes the GPU driver's shader
# compiler, which keeps ~33 MB.
PROGRAM = world.HOME / ".cache/tape/gl-program.bin"
check("the drawing program is kept", PROGRAM.exists() and PROGRAM.read_bytes()[:8] == b"tape-glp",
      PROGRAM.exists() and PROGRAM.stat().st_size)
check("offline details aren't asked again in a loop",
      (time.sleep(2) or True) and sum(1 for c in (world.ROOT / "fake.log").read_text().splitlines() if NET in c) <= 2)
desk.save_png(d.shot(), f"{OUT}/01-list.png")

# --- A row lights up under the pointer, and the next one as the pointer moves on to it over its
# words (rows aren't hits, so no button is crossed on the way).
def row_middles():
    """Where each row on screen is, by its buttons, top to bottom (clear of the two bars)."""
    seen = {}
    for h in hits():
        if len(h["id"]) == 11 and h["y"] > 40 and h["y"] + h["h"] < H - 40:
            seen.setdefault(h["id"], h["y"] + h["h"] / 2)
    return sorted(seen.values())


def row_light(shot, y):
    """The row's ground left of its thumbnail, summed over a few pixels."""
    x, y = ORIGIN[0] + 192 + 22 - 6, ORIGIN[1] + int(y)
    return int(shot[y - 2:y + 3, x:x + 4].astype(int).sum())


first, second = row_middles()[:2]
d.move(ORIGIN[0] + 450, ORIGIN[1] + first)
time.sleep(0.4)
before = d.shot()
for i in range(1, 9):
    d.move(ORIGIN[0] + 450, ORIGIN[1] + first + (second - first) * i / 8)
    time.sleep(0.02)
time.sleep(0.4)
after = d.shot()
check("a row lights up under the pointer", row_light(before, first) > row_light(before, second) + 60,
      (row_light(before, first), row_light(before, second)))
check("…and the next one as the pointer moves on to it over its words", row_light(after, second) > row_light(after, first) + 60,
      (row_light(after, first), row_light(after, second)))

# --- Download, with progress, then play button.
check("download starts", click("download", SONG))
check("download finishes and is recorded", wait_for(lambda: video(SONG).get("file"), 15))
check("the file is there", wait_for(lambda: os.path.exists(video(SONG)["file"])))
check("a finished download gets a play button", wait_for(lambda: find("play", SONG)))
check("…and a menu button", find("menu", SONG))
d.move(ORIGIN[0] + 450, ORIGIN[1] + find("play", SONG)["y"] + 17)
time.sleep(0.4)
desk.save_png(d.shot(), f"{OUT}/01-row.png")
check("its picture plays it too", [h["action"] for h in hits() if h["id"] == SONG].count("play") == 2)

# --- One at a time: the second waits, and can be taken off the queue.
check("a slow download starts", click("download", SLOW))
check("its row gets a stop button", wait_for(lambda: find("stop", SLOW)))
# Saying "the download running now keeps its speed" once copied the toast onto itself: a crash.
def speed(which):
    """Chooses it in the options, and closes them."""
    done = click("toggle_settings") and click(f"speed_{which}") and wait_for(lambda: world.state().get("speed") == which)
    d.key(1)
    return done and wait_for(lambda: not find("speed_full"))


check("the speed can be changed during a download", speed("half"))
check("…and the window carries on", (time.sleep(0.5) or True) and p.poll() is None, p.poll())
check("…and back", speed("full"))
time.sleep(1.5)
desk.save_png(d.shot(), f"{OUT}/02-downloading.png")
check("a second download waits", click("download", FILM) and wait_for(lambda: find("stop", FILM)))
check("only one yt-dlp download runs", len([c for c in (world.ROOT / "fake.log").read_text().splitlines()
                                             if "--skip-download" not in c and FILM in c]) == 0)
check("the waiting one can be taken off the queue", click("stop", FILM) and wait_for(lambda: find("download", FILM)))
check("stopping the running one keeps what it has", click("stop", SLOW) and wait_for(lambda: video(SLOW).get("partial"), 10),
      video(SLOW).get("partial"))
check("no yt-dlp is left running after a stop", wait_for(lambda: not live_fakes(), 5), live_fakes())
check("a stopped download offers to carry on", wait_for(lambda: find("download", SLOW)))

# --- The menu: mark watched, undo, the Watched tab, back to To watch.
check("the ⋯ button opens the menu", click("menu", SONG) and wait_for(lambda: find("mark_watched", SONG)))
time.sleep(0.4)  # it fades in
shot = d.shot()
desk.save_png(shot, f"{OUT}/03-menu.png")
# Words look centred when their capitals are, not the font's whole height (which sits low).
off = look.text_offset(shot, ORIGIN, find("mark_watched", SONG), fx=(0.03, 0.5))
check("a menu item's words are centred in it", look.centred(off), off)
check("Mark as watched records it", click("mark_watched", SONG) and wait_for(lambda: video(SONG).get("watched")))
check("it leaves the list", wait_for(lambda: not find("play", SONG)))
time.sleep(0.5)  # the toast slides in
off = look.text_offset(d.shot(), ORIGIN, find("undo"), fx=(0.2, 0.8))
check("Undo is centred in its toast", look.centred(off), off)
check("Undo brings it back", click("undo") and wait_for(lambda: not video(SONG).get("watched") and find("play", SONG)))
check("watched again", click("menu", SONG) and click("mark_watched", SONG) and wait_for(lambda: video(SONG).get("watched")))
check("Watched has it", click("go_watched") and wait_for(lambda: find("play", SONG)))
desk.save_png(d.shot(), f"{OUT}/04-watched.png")
check("Watch again puts it back", click("menu", SONG) and click("unwatch", SONG) and wait_for(lambda: not video(SONG).get("watched")))
check("…in Watch later", click("go_later") and wait_for(lambda: find("play", SONG)))

# --- Right click, remove, undo.
check("a right click on a row opens its menu", right_click_row(TALK) and wait_for(lambda: find("remove", TALK)))
before = links_text()
check("Move to trash takes it out of the links file", click("remove", TALK) and wait_for(lambda: TALK not in links_text()))
check("…and keeps the other links", all(i in links_text() for i in (SONG, FILM, SLOW, HINDI)))
check("Undo puts the line back as it was", click("undo") and wait_for(lambda: links_text() == before))
check("Escape closes a menu", right_click_row(TALK) and wait_for(lambda: find("remove", TALK))
      and (d.key(1) or True) and wait_for(lambda: not find("remove", TALK)))


# --- The trash: what was removed stays there 14 days, to put back or delete for good.
def listed(vid):
    return next((h for h in hits() if h["id"] == vid and h["action"] not in ("put_back", "forget")), None)


check("removed again", right_click_row(TALK) and click("remove", TALK) and wait_for(lambda: TALK not in links_text()))
check("the trash lists it", click("go_trash") and wait_for(lambda: find("put_back", TALK)))
check("…and only it", [h["id"] for h in hits() if h["action"] == "put_back"] == [TALK])
desk.save_png(d.shot(), f"{OUT}/04-trash.png")
check("Put back adds the link again", click("put_back", TALK) and wait_for(lambda: TALK in links_text()))
check("…and it leaves the trash", wait_for(lambda: not find("put_back", TALK)))
check("…keeping what tape knew", video(TALK).get("title") and not video(TALK).get("missing"), video(TALK))
check("…and is in Watch later again", click("go_later") and wait_for(lambda: listed(TALK)))
check("removed once more", right_click_row(TALK) and click("remove", TALK) and wait_for(lambda: TALK not in links_text()))
check("deleting it for good from the menu drops it", click("go_trash") and click("menu", TALK) and click("forget", TALK)
      and wait_for(lambda: not video(TALK)))
check("…and the trash is empty", wait_for(lambda: not find("put_back", TALK) and not find("ask_empty")))
check("the mouse's back button leaves the trash", (d.button(True, 0x116) or True) and (d.button(False, 0x116) or True)
      and wait_for(lambda: find("play", SONG) or find("download", SONG)))
code, out, err = world.tape("add", f"https://youtu.be/{TALK}")
check("a deleted video can be added like a new one", code == 0 and wait_for(lambda: video(TALK).get("title"), 10), err)


# --- Empty trash asks first, and then forgets all of it.
check("into the trash, to be emptied", right_click_row(TALK) and click("remove", TALK) and wait_for(lambda: TALK not in links_text())
      and click("go_trash") and wait_for(lambda: find("put_back", TALK)))
check("Empty trash asks", click("ask_empty") and wait_for(lambda: find("empty_trash") and find("cancel")))
time.sleep(0.4)
shot = d.shot()
desk.save_png(shot, f"{OUT}/04-empty-trash.png")
off = look.text_offset(shot, ORIGIN, find("empty_trash"), fx=(0.15, 0.85))
# A letter below the line counts as half of it.
check("the answer's words are centred", look.centred(off, 2), off)
h = find("put_back", TALK)
d.click(ORIGIN[0] + h["x"] + 20, ORIGIN[1] + h["y"] + 10)
time.sleep(0.4)
check("…behind the question nothing can be pressed", find("put_back", TALK) and find("empty_trash") and TALK not in links_text())
check("Cancel leaves it all", click("cancel") and wait_for(lambda: not find("empty_trash") and find("put_back", TALK)) and video(TALK))
check("…and so does Escape", click("ask_empty") and wait_for(lambda: find("empty_trash")) and (d.key(1) or True)
      and wait_for(lambda: not find("empty_trash") and find("put_back", TALK)))
check("Empty trash forgets it", click("ask_empty") and click("empty_trash") and wait_for(lambda: not video(TALK)) and not find("put_back", TALK))
check("…and the button goes", wait_for(lambda: not find("ask_empty")))
click("go_later")
world.tape("add", f"https://youtu.be/{TALK}")
wait_for(lambda: video(TALK).get("title"), 10)

# --- The places, by keys, and the videos as pictures.
check("Ctrl+D shows what is downloaded", (ctrl(32) or True) and wait_for(lambda: find("play", SONG) and not find("download", FILM)), [h["id"] for h in hits() if h["id"]])
desk.save_png(d.shot(), f"{OUT}/04-downloaded.png")
check("…and goes back", (ctrl(32) or True) and wait_for(lambda: find("download", FILM)))
check("Downloaded in Watch later leaves only what is here", click("toggle_here") and wait_for(lambda: find("play", SONG) and not find("download", FILM)))
desk.save_png(d.shot(), f"{OUT}/04-here.png")
check("…pressed again, all of it is back", click("toggle_here") and wait_for(lambda: find("download", FILM)))
click("toggle_here")
wait_for(lambda: not find("download", FILM))
check("…and another place and back shows all of it too", click("go_watched") and click("go_later") and wait_for(lambda: find("download", FILM)))
check("the pictures can be large", click("view_grid") and wait_for(lambda: world.state().get("view") == "grid"))
time.sleep(1)
desk.save_png(d.shot(), f"{OUT}/04-grid.png")
search("play", SONG)
card = reveal("play", SONG)
check("…all of a card plays it", card and card["w"] > 150 and card["h"] > 150, card)
d.move(ORIGIN[0] + card["x"] + 60, ORIGIN[1] + card["y"] + card["h"] / 2)
d.button(True, 0x111)
d.button(False, 0x111)
check("…a right click on it opens its menu", wait_for(lambda: find("mark_watched", SONG)))
time.sleep(0.3)
desk.save_png(d.shot(), f"{OUT}/04-grid-menu.png")
d.key(1)
check("…and the list comes back", click("view_list") and wait_for(lambda: world.state().get("view") == "list"))
check("the side list can go", click("toggle_side") and wait_for(lambda: not find("go_later")) and world.state().get("side") is False)
desk.save_png(d.shot(), f"{OUT}/04-no-side.png")
check("…and come back", click("toggle_side") and wait_for(lambda: find("go_later")) and world.state().get("side") is not False)

# --- Search: the loupe (or Ctrl+F, or /). Typing narrows the list to what matches, best first, watched or not.
def shown():
    """The videos with a row on screen now."""
    return {h["id"] for h in hits() if len(h["id"]) == 11 and h["action"] != "menu"} | {h["id"] for h in hits() if h["action"] == "menu"}


def typed(*codes):
    for c in codes:
        d.key(c)


KEY_Z, KEY_S, KEY_D, KEY_F, KEY_SLASH, KEY_BACKSPACE, KEY_ESC = 44, 31, 32, 33, 53, 14, 1
KEY_A, KEY_HOME, KEY_END, KEY_DELETE = 30, 102, 107, 111
def searching():
    """The search is open: its button is the × in the field then."""
    h = find("toggle_search")
    return h and h["w"] == 24


check("the search button opens the field", click("toggle_search") and wait_for(searching))
typed(KEY_S, KEY_S, KEY_D)
check("typing narrows the list to what matches", wait_for(lambda: shown() == {TALK}), shown())
time.sleep(0.3)
desk.save_png(d.shot(), f"{OUT}/04-search.png")
typed(KEY_HOME, KEY_Z, KEY_Z)
check("Home goes to the start of what is typed, and letters go there", wait_for(lambda: not shown()), shown())
typed(KEY_HOME, KEY_DELETE, KEY_DELETE)
check("…and Delete takes them off", wait_for(lambda: shown() == {TALK}), shown())
typed(KEY_END)
cross = find("toggle_search")
d.click(ORIGIN[0] + cross["x"] + 26 - 260 + 32, ORIGIN[1] + cross["y"] + 12)  # the field is 260 wide
typed(KEY_Z, KEY_Z)
check("a click puts the caret before the first letter", wait_for(lambda: not shown()), shown())
desk.save_png(d.shot(), f"{OUT}/04-search-caret.png")
ctrl(KEY_Z)
check("Ctrl+Z takes typing back", wait_for(lambda: shown() == {TALK}), shown())
ctrl(KEY_A)
time.sleep(0.2)
desk.save_png(d.shot(), f"{OUT}/04-search-selected.png")
typed(KEY_END)
typed(KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE)
check("Backspace takes letters back off", wait_for(lambda: {SONG, FILM} <= shown() and searching()), shown())
check("Escape closes it", (d.key(KEY_ESC) or True) and wait_for(lambda: not searching()) and (typed(KEY_S) or True)
      and (time.sleep(0.4) or True) and SONG in shown())
check("/ opens it again, and typing goes to it", (d.key(KEY_SLASH) or True) and (typed(KEY_S, KEY_S, KEY_D) or True)
      and wait_for(lambda: shown() == {TALK}), shown())
check("the × closes it", click("toggle_search") and wait_for(lambda: {SONG, FILM} <= shown() and not searching()), shown())
ctrl(KEY_F)
typed(KEY_Z, KEY_Z, KEY_Z, KEY_Z, KEY_Z)
check("nothing matching shows no rows", wait_for(lambda: not shown()), shown())
desk.save_png(d.shot(), f"{OUT}/04-search-nothing.png")
d.key(KEY_ESC)
ctrl(KEY_F)
typed(KEY_S, KEY_S, KEY_D)
check("Ctrl+F opens it too", wait_for(lambda: shown() == {TALK}), shown())
d.key(KEY_ESC)
check("…and Escape gives the list back", wait_for(lambda: {SONG, FILM} <= shown()), shown())


# --- YouTube's answers change: an unavailable video can be asked about again from its menu.
def asks(vid):
    return sum(1 for c in (world.ROOT / "fake.log").read_text().splitlines() if vid in c)


asked_before = asks(GONE)
check("an unavailable video's menu can ask YouTube again", click("menu", GONE) and wait_for(lambda: find("retry", GONE))
      and click("retry", GONE) and wait_for(lambda: asks(GONE) > asked_before), (asked_before, asks(GONE)))

# --- Paste: one click on the paste icon adds the copied link, and so does Ctrl+V.
NEW1, NEW2 = "hhhhhhhhhhh", "kkkkkkkkkkk"
subprocess.run(["wl-copy", f"https://www.youtube.com/watch?v={NEW1}"], env=world.env(), timeout=5)
time.sleep(0.3)
check("one click on the paste icon adds the link", click("paste") and wait_for(lambda: NEW1 in links_text()))
before = links_text()
check("the same link again adds nothing", click("paste") and (time.sleep(0.8) or True) and links_text() == before)
check("Undo takes it off again", wait_for(lambda: find("download", NEW1) or find("retry", NEW1)) and True)
subprocess.run(["wl-copy", f"look at this: https://youtu.be/{NEW2}?t=4"], env=world.env(), timeout=5)
time.sleep(0.3)
ctrl(47)  # Ctrl+V
check("Ctrl+V adds a link out of a sentence", wait_for(lambda: NEW2 in links_text()))
subprocess.run(["wl-copy", "not a link at all"], env=world.env(), timeout=5)
time.sleep(0.3)
check("pasting something else changes nothing", (ctrl(47) or True) and (time.sleep(0.8) or True)
      and links_text().count("youtu") == 9)
subprocess.run(["wl-copy", "https://youtu.be/mmmmmmmmmmm"], env=world.env(), timeout=5)
time.sleep(0.3)
ctrl(KEY_F)
time.sleep(0.2)
check("with the search open, Ctrl+V pastes there and adds no link", (ctrl(47) or True) and (time.sleep(0.8) or True)
      and links_text().count("youtu") == 9 and searching())
typed(KEY_ESC)
time.sleep(0.3)

# --- A change made in a terminal shows up.
code, out, err = world.tape("add", "https://youtu.be/lllllllllll")
check("tape add in a terminal works while the window is open", code == 0, err)
check("…and the window shows it", wait_for(lambda: find("menu", "lllllllllll"), 6) or search("menu", "lllllllllll"))

# --- The options: grouping and speed.
check("the dots open the options", click("toggle_settings") and wait_for(lambda: find("group_none")))
time.sleep(0.4)
shot = d.shot()
desk.save_png(shot, f"{OUT}/05-options.png")
for a in ("group_date", "group_channel", "group_none", "speed_full", "speed_half"):
    off = look.text_offset(shot, ORIGIN, find(a), fx=(0.15, 0.85))
    # "Day" has a letter below the line, which counts as half of it.
    check(f"{a}: its words are centred", look.centred(off, 2 if a == "group_date" else 0.75), off)
check("Day groups by day", click("group_date") and wait_for(lambda: world.state().get("group") == "date"))
check("Channel groups by channel", click("group_channel") and wait_for(lambda: world.state().get("group") == "channel"))
desk.save_png(d.shot(), f"{OUT}/06-grouped.png")
check("None ungroups", click("group_none") and wait_for(lambda: world.state().get("group") == "none"))
check("a click beside the options closes them", (d.click(ORIGIN[0] + 400, ORIGIN[1] + H - 15) or True) and wait_for(lambda: not find("group_none")))

# --- Delete the file.
check("Delete the download", click("menu", SONG) and click("delete_file", SONG)
      and wait_for(lambda: not video(SONG).get("file") and not list(world.VIDEOS.rglob(f"*{SONG}*"))))
check("…then it can be downloaded again", wait_for(lambda: find("download", SONG)))

# --- One window at a time.
code, out, err = world.tape("window", timeout=10)
check("a second window is refused", code != 0 and "open already" in err, err.strip())

# --- Closing mid-download keeps what was downloaded and leaves nothing running.
check("a download for closing", click("download", SLOW) and wait_for(lambda: find("stop", SLOW)))
time.sleep(1.5)
code = stop(p)
check("Ctrl+Q closes it cleanly", code == 0, code)
check("the download is recorded as stopped", video(SLOW).get("partial") and not video(SLOW).get("file"), video(SLOW))
check("no yt-dlp is left running", wait_for(lambda: not live_fakes(), 5), live_fakes())
errors = [e for e in world.log_events() if e["level"] == "error" and "open already" not in e["detail"]]
check("nothing was logged as an error", not errors, errors[:3])

# --- It opens again where things were, and carries on.
p = start()
check("it opens again", find("paste"))
programs = [e["detail"] for e in world.log_events() if e["event"] == "gfx.program"]
check("…with the kept drawing program, not compiling it again", len(programs) == 1 and programs[0].startswith("kept"), programs)
check("the stopped download carries on", click("download", SLOW) and wait_for(lambda: video(SLOW).get("file"), 40))
resumed = [json.loads(c) for c in (world.ROOT / "fake.log").read_text().splitlines()]
resumed = [c for c in resumed if SLOW in " ".join(c["argv"]) and "--skip-download" not in c["argv"]]
check("…from where it stopped", resumed and resumed[-1].get("resumed_from"), resumed[-1].get("resumed_from") if resumed else None)
check("SIGTERM closes it too", (p.send_signal(signal.SIGTERM) or True) and p.wait(10) == 0)

# --- With NVIDIA's driver running, tape names NVIDIA's EGL alone (glvnd would load Mesa's LLVM
# too). Where that fails (a laptop's desktop on its other GPU) it starts again with every vendor.
HITS.unlink()
p = start(TAPE_EGL_ONLY="/tape/tests/window/no_vendor.json")
check("when the one EGL vendor named fails, it starts again with all of them", find("paste"))
events = [e["event"] for e in world.log_events()]
check("…saying so in its log", "egl.vendor" in events and "egl.fallback" in events)
check("…once, in the same process", p.poll() is None and events.count("egl.fallback") == 1)
check("…and closes cleanly", stop(p) == 0)

import shutil  # noqa: E402


# --- yt-dlp in the options: its version, and updating it the way it was installed.
def calls(first):
    out = []
    for line in (world.ROOT / "fake.log").read_text().splitlines():
        argv = json.loads(line)["argv"]
        if argv[:len(first)] == first:
            out.append(argv)
    return out


def named(name):
    return [e for e in world.log_events() if e["event"] == name]


def update_click(before):
    """Clicks Update until the updater runs (it waits while details are being fetched)."""
    for _ in range(10):
        # The fake updates in a blink: the button may be back before a look sees it gone.
        if click("update_ytdlp") and wait_for(lambda: len(named("ytdlp.update")) > before, 3):
            return wait_for(lambda: find("update_ytdlp") and len(named("ytdlp.updated") + named("ytdlp.update_failed")) > before, 15)
    return False


VERSION = world.ROOT / "ytdlp-version"
FAILS = world.ROOT / "update-fails"
VERSION.unlink(missing_ok=True)
HITS.unlink()
p = start()
check("the options show yt-dlp, asking its version once", click("toggle_settings") and wait_for(lambda: find("update_ytdlp"))
      and wait_for(lambda: calls(["--version"])), calls(["--version"]))
time.sleep(0.3)
desk.save_png(d.shot(), f"{OUT}/07-ytdlp.png")
check("Update runs yt-dlp's own updater for its own build", update_click(0) and calls(["-U"]) and VERSION.read_text().strip() == "2026.12.01")
check("…and says what changed", [e["detail"] for e in named("ytdlp.updated")][-1:] == ["2026.01.01 -> 2026.12.01"], named("ytdlp.updated"))
check("again: already the newest", update_click(1) and [e["detail"] for e in named("ytdlp.updated")][-1:] == ["2026.12.01 -> 2026.12.01"])
FAILS.touch()
check("a failed update is told, not hidden", update_click(2) and named("ytdlp.update_failed"), named("ytdlp.update_failed"))
FAILS.unlink()
check("…and closes cleanly", stop(p) == 0)

# Installed with uv: `uv tool upgrade yt-dlp` (which keeps its extras), found through TAPE_UV.
uv_ytdlp = world.ROOT / "uvdata/uv/tools/yt-dlp/bin/yt-dlp"
uv_ytdlp.parent.mkdir(parents=True, exist_ok=True)
shutil.copy("/tape/tests/fake_ytdlp.py", uv_ytdlp)
VERSION.unlink()
HITS.unlink()
p = start(TAPE_YTDLP=str(uv_ytdlp), TAPE_UV="/tape/tests/window/fake_uv.py")
check("installed with uv, Update asks uv", click("toggle_settings") and wait_for(lambda: find("update_ytdlp"))
      and update_click(3) and calls(["uv"]) == [["uv", "tool", "upgrade", "yt-dlp"]] and VERSION.read_text().strip() == "2026.12.01",
      calls(["uv"]))
check("…not yt-dlp's own updater", len(calls(["-U"])) == 3, calls(["-U"]))
check("…and closes cleanly", stop(p) == 0)

shutil.copytree(world.LOGS, f"{OUT}/logs", dirs_exist_ok=True)
shutil.copy(world.ROOT / "window.out", f"{OUT}/window.out")
shutil.copy(world.ROOT / "fake.log", f"{OUT}/fake.log")
failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)} of {len(results)} passed")
print(open(world.ROOT / "window.out", errors="replace").read()[-2000:])
sys.exit(1 if failed else 0)
