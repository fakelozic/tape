"""The window on a Russian keyboard layout, the only one: shortcuts go by the key's Latin letter,
typing gives Russian letters. Inside scripts/window-sandbox.sh with TAPE_LAYOUT=ru."""
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402
import world  # noqa: E402
from world import FILM, SONG  # noqa: E402

if os.environ.get("TAPE_LAYOUT") != "ru":
    sys.exit("run this with TAPE_LAYOUT=ru")
HITS = world.ROOT / "hits.jsonl"
KEY_ESC, KEY_BACKSPACE, KEY_Q, KEY_W, KEY_CTRL, KEY_S, KEY_F, KEY_X = 1, 14, 16, 17, 29, 31, 33, 45
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
    if not ok:
        desk.save_png(d.shot(), f"/out/layout-fail-{len(results)}.png")


def wait_for(test, timeout=6.0):
    end = time.time() + timeout
    while time.time() < end:
        try:
            value = test()
        except (OSError, ValueError, KeyError):
            value = None
        if value:
            return value
        time.sleep(0.05)
    return None


def hits():
    return [json.loads(line) for line in HITS.read_text().splitlines()]


def find(action):
    return next((h for h in hits() if h["action"] == action), None)


def shown():
    return {h["id"] for h in hits() if len(h["id"]) == 11}


def searching():
    """The search is open: its button is the × in the field then."""
    h = find("toggle_search")
    return h and h["w"] == 24


def ctrl(code):
    d.key(KEY_CTRL, True)
    time.sleep(0.03)
    d.key(code)
    d.key(KEY_CTRL, False)
    time.sleep(0.1)


def start():
    HITS.unlink(missing_ok=True)
    p = subprocess.Popen([world.TAPE, "window"], env={**world.env(), "TAPE_HITS": str(HITS)},
                         stdout=open("/out/layout-window.out", "ab"), stderr=subprocess.STDOUT)
    wait_for(lambda: find("paste"), 10)
    time.sleep(1)
    return p


def closes(p):
    try:
        return p.wait(6) == 0
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
        return False


world.setup()
d = desk.Desk()
p = start()
check("the list is up", wait_for(lambda: {SONG, FILM} <= shown()), shown())
ctrl(KEY_F)
# ы matches no title here; a Latin s would leave some rows.
d.key(KEY_S)
check("Ctrl+F opens the search, and typing is Russian", wait_for(lambda: searching() and not shown()), shown())
desk.save_png(d.shot(), "/out/layout-search.png")
for _ in range(5):
    d.key(KEY_S)
# Six letters: one press takes one off, only a key that repeats takes them all.
d.key(KEY_BACKSPACE)
time.sleep(0.3)
one_press = not shown()
d.key(KEY_BACKSPACE, True)
emptied = wait_for(lambda: {SONG, FILM} <= shown(), 3)
d.key(KEY_BACKSPACE, False)
check("a held Backspace repeats until the search is empty", one_press and emptied and {SONG, FILM} <= shown(), shown())
ctrl(KEY_X)
time.sleep(0.3)
# The search is open and empty: a letter typed into it would hide every row.
check("Ctrl with a key that is no shortcut types nothing", searching() and {SONG, FILM} <= shown(), shown())
d.key(KEY_S)
check("…while the same box takes a plain key", wait_for(lambda: searching() and not shown()), shown())
d.key(KEY_ESC)
check("Escape gives the list back", wait_for(lambda: {SONG, FILM} <= shown()), shown())
ctrl(KEY_W)
check("Ctrl+W closes the window", closes(p))
p = start()
ctrl(KEY_Q)
check("Ctrl+Q closes the window", closes(p))

print(f"layout: {sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
