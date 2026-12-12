"""A private tape world inside the window sandbox: HOME, links, a fake yt-dlp and curl, thumbnails."""
import json
import os
import pathlib
import subprocess

from PIL import Image

# TAPE_BIN: another build, to compare with.
TAPE = os.environ.get("TAPE_BIN", "/tape/zig-out/bin/tape")
HOME = pathlib.Path("/sandbox/home")
ROOT = pathlib.Path("/sandbox/world")
LINKS = HOME / ".config/tape/links.jsonc"
STATE = HOME / ".local/state/tape/state.json"
LOGS = HOME / ".local/state/tape/logs"
VIDEOS = HOME / "Videos/tape"
THUMBS = ROOT / "thumbs"

SONG, FILM, TALK, GONE, NET, SLOW, HINDI = ("aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc", "ddddddddddd",
                                             "eeeeeeeeeee", "fffffffffff", "ggggggggggg")
WORLD = {
    SONG: {"title": "Paper Boats – Live Session | Mira Lane", "channel": "Harbour Records", "duration": 209, "size": 2_000_000},
    FILM: {"title": "Big Buck Bunny 60fps – Official Blender Foundation Short Film", "channel": "Blender", "duration": 635, "size": 3_000_000},
    TALK: {"title": "How an SSD actually stores your data", "channel": "Branch Education", "duration": 1263, "size": 1_000_000},
    NET: {"title": "Offline Today", "channel": "Net", "duration": 60, "size": 1_000_000, "network": True},
    SLOW: {"title": "Writing a tiny Wayland client from scratch", "channel": "Low Level Notes", "duration": 2710, "size": 8_000_000, "speed": 400_000},
    HINDI: {"title": "दिल से रे — ए. आर. रहमान | 千与千寻 主题曲 🎵", "channel": "Harbour Records", "duration": 312, "size": 1_500_000},
}


def setup(ids=(SONG, FILM, TALK, GONE, NET, SLOW, HINDI), world=None):
    ROOT.mkdir(parents=True, exist_ok=True)
    THUMBS.mkdir(exist_ok=True)
    LINKS.parent.mkdir(parents=True, exist_ok=True)
    (ROOT / "world.json").write_text(json.dumps(world or WORLD))
    lines = ["// To watch", "["] + [f'  "https://youtu.be/{i}",' for i in ids] + ["]"]
    LINKS.write_text("\n".join(lines) + "\n")
    colours = [(75, 107, 63), (224, 168, 90), (60, 95, 125), (122, 90, 140), (138, 143, 74), (90, 125, 120), (154, 92, 72)]
    for n, i in enumerate(ids):
        if i == GONE:
            continue
        Image.new("RGB", (320, 180), colours[n % len(colours)]).save(THUMBS / f"{i}.webp", "WEBP")


def env():
    return {
        "HOME": str(HOME),
        "PATH": "/usr/bin",
        "LANG": "C.UTF-8",
        "XDG_RUNTIME_DIR": os.environ["XDG_RUNTIME_DIR"],
        "WAYLAND_DISPLAY": os.environ["WAYLAND_DISPLAY"],
        "DBUS_SESSION_BUS_ADDRESS": os.environ.get("DBUS_SESSION_BUS_ADDRESS", ""),
        "TAPE_YTDLP": "/tape/tests/fake_ytdlp.py",
        "TAPE_NODE": "/usr/bin/true",
        "TAPE_CURL": "/tape/tests/window/fake_curl.py",
        "TAPE_BUSCTL": "/tape/tests/window/fake_busctl.py",
        "FAKE_BUSCTL_LOG": str(ROOT / "busctl.log"),
        "FAKE_WORLD": str(ROOT / "world.json"),
        "FAKE_LOG": str(ROOT / "fake.log"),
        "FAKE_PIDS": str(ROOT / "fake.pids"),
        "FAKE_THUMBS": str(THUMBS),
        "FAKE_CURL_LOG": str(ROOT / "curl.log"),
        **({"LD_LIBRARY_PATH": os.environ["TAPE_LIB_PATH"]} if os.environ.get("TAPE_LIB_PATH") else {}),
    }


def start(*args):
    out = open(ROOT / "window.out", "wb")
    return subprocess.Popen([TAPE, "window", *args], env=env(), stdout=out, stderr=subprocess.STDOUT)


def tape(*args, timeout=60):
    p = subprocess.run([TAPE, *args], env=env(), capture_output=True, timeout=timeout)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


def log_events():
    events = []
    for f in sorted(LOGS.glob("*.log")) if LOGS.exists() else []:
        for line in f.read_text(errors="replace").splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                pass
    return events


def state():
    return json.loads(STATE.read_text())
