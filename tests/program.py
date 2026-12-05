#!/usr/bin/python3 -I
"""Runs the tape binary as a person would, against a fake yt-dlp (tests/fake_ytdlp.py), each test
in its own private HOME under ~/.cache/tape-tests (not /tmp, which is RAM here).

    python3 -I tests/program.py [path/to/tape] [-k name-part] [--slow]

--slow adds the tests that take minutes (a stalled download is stopped after 3 minutes).

Nothing real is touched: no network, no real yt-dlp, no ~/Videos, no ~/.config.
"""

import json
import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import time
import traceback
import fcntl
import struct
import termios
import unicodedata

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAKE = os.path.join(ROOT, "tests", "fake_ytdlp.py")
BIN = os.path.join(ROOT, "zig-out", "bin", "tape")
WORK = os.path.join(os.path.expanduser("~"), ".cache", "tape-tests")
DAY = 86400

# Valid video ids (11 characters of [A-Za-z0-9_-]).
SONG, FILM, TALK, GONE, LIVE, HUGE, NET, SLOW, EVIL = (
    "song0000001", "film0000002", "talk0000003", "gone0000004", "live0000005",
    "huge0000006", "net00000007", "slow0000008", "evil0000009")


def watch(vid):
    return "https://www.youtube.com/watch?v=" + vid


class Failed(Exception):
    pass


def check(condition, message, *context):
    if not condition:
        raise Failed(message + "".join("\n--- " + str(c)[-3000:] for c in context))


class Home:
    """A private HOME with a fake yt-dlp and a world of videos."""

    def __init__(self, name):
        self.root = os.path.join(WORK, "%s-%d" % (name, os.getpid()))
        shutil.rmtree(self.root, ignore_errors=True)
        self.home = os.path.join(self.root, "home")
        os.makedirs(self.home)
        self.world_file = os.path.join(self.root, "world.json")
        self.log_file = os.path.join(self.root, "fake.log")
        self.pids_file = os.path.join(self.root, "fake.pids")
        self.world = {
            SONG: {"title": "A Song", "channel": "Music Label", "duration": 209, "size": 2_000_000},
            FILM: {"title": "A Short Film", "channel": "Studio", "duration": 635, "size": 3_000_000},
            TALK: {"title": "A Talk", "channel": "Talks", "duration": 1263, "size": 1_000_000},
            LIVE: {"title": "Live Now", "channel": "Live Channel", "duration": None, "size": None, "live": True},
            HUGE: {"title": "Enormous", "channel": "Big", "duration": 99999, "size": 10 ** 14},
            NET: {"title": "Offline Today", "channel": "Net", "duration": 60, "size": 1_000_000, "network": True},
            SLOW: {"title": "Slow One", "channel": "Slow", "duration": 600, "size": 4_000_000, "speed": 400_000},
            EVIL: {"title": "evil\x1b]0;owned\x07\x1b[2J\r\ntitle‮txt", "channel": "\x1b[31mred",
                   "duration": 10, "size": 1_000_000},
        }
        self.save_world()
        self.env = {
            "HOME": self.home,
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "TAPE_YTDLP": FAKE,
            "TAPE_NODE": "/usr/bin/true",
            "FAKE_WORLD": self.world_file,
            "FAKE_LOG": self.log_file,
            "FAKE_PIDS": self.pids_file,
        }

    def save_world(self):
        with open(self.world_file, "w") as f:
            json.dump(self.world, f)

    @property
    def links(self):
        return os.path.join(self.home, ".config", "tape", "links.jsonc")

    @property
    def state(self):
        return os.path.join(self.home, ".local", "state", "tape", "state.json")

    @property
    def videos(self):
        return os.path.join(self.home, "Videos", "tape")

    def run(self, *args, timeout=60, env=None):
        e = dict(self.env)
        e.update(env or {})
        p = subprocess.run([BIN, *args], env=e, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")

    def ok(self, *args, **kw):
        code, out, err = self.run(*args, **kw)
        check(code == 0, "tape %s exited %d" % (" ".join(args), code), out, err)
        return out, err

    def start(self, *args):
        """Starts tape in its own session, like a terminal's foreground job; output goes to files."""
        out = open(os.path.join(self.root, "bg.out"), "wb")
        err = open(os.path.join(self.root, "bg.err"), "wb")
        p = subprocess.Popen([BIN, *args], env=self.env, stdout=out, stderr=err, start_new_session=True)
        p.out_path, p.err_path = out.name, err.name
        out.close()
        err.close()
        return p

    def calls(self):
        if not os.path.exists(self.log_file):
            return []
        with open(self.log_file) as f:
            return [json.loads(line) for line in f]

    def downloads(self):
        return [c for c in self.calls() if "--skip-download" not in c["argv"]]

    def read_state(self):
        with open(self.state) as f:
            return json.load(f)

    def write_state(self, data):
        with open(self.state, "w") as f:
            json.dump(data, f)

    def record(self, vid):
        for v in self.read_state()["videos"]:
            if v["id"] == vid:
                return v
        return None

    def files(self):
        found = []
        for d, _, names in os.walk(self.videos):
            found += [os.path.join(d, n) for n in names]
        return sorted(found)

    def write_links(self, text):
        os.makedirs(os.path.dirname(self.links), exist_ok=True)
        with open(self.links, "w") as f:
            f.write(text)

    def read_links(self):
        with open(self.links) as f:
            return f.read()


def read(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", "replace")


def wait_for(condition, timeout=20, what="condition"):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return
        time.sleep(0.05)
    raise Failed("timed out waiting for " + what)


def ctrl_c(p):
    os.killpg(p.pid, signal.SIGINT)
    return p.wait(timeout=15)


def alive(pid):
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().split(")")[-1].split()[0] != "Z"
    except FileNotFoundError:
        return False


# ------------------------------------------------------------------------------------------------
# Tests. Each takes a fresh Home.

def test_help_version_and_usage_errors(h):
    out, _ = h.ok("--help")
    check("tape download N" in out and "links.jsonc" in out, "help text", out)
    out, _ = h.ok("--version")
    check(re.fullmatch(r"tape \d+\.\d+\.\d+\n", out) is not None, "version line", out)
    for args, words in [(["3"], "Unknown command"), (["download"], "Say which video"),
                        (["add"], "Give a link"), (["speed", "fast"], "tape speed full"),
                        (["download", "1", "2"], "one video at a time"), (["list", "x"], "--no-fetch")]:
        code, out, err = h.run(*args)
        check(code == 2, "usage error exits 2: %s" % args, code, err)
        check(err.startswith("tape: ") and words in err, "usage message for %s" % args, err)
        check(out == "", "nothing on stdout for a usage error", out)
    check(not os.path.exists(h.home + "/.config"), "usage errors touch nothing")


def test_first_run_creates_links_file(h):
    out, err = h.ok()
    check("No videos yet" in out, "empty list text", out)
    text = h.read_links()
    check(text.lstrip().startswith("//") and "[" in text and "]" in text, "template links file", text)
    check(h.calls() == [], "no yt-dlp call for an empty list")
    # It is private to the person, like their other config.
    check(os.stat(os.path.dirname(h.links)).st_mode & 0o022 == 0, "config folder not writable by others")


def test_add_links_of_every_form(h):
    out, err = h.ok("add", "https://youtu.be/%s?si=xyz" % SONG, "https://m.youtube.com/watch?v=%s&pp=abc" % FILM,
                    "https://www.youtube.com/shorts/%s" % TALK)
    # Added together: the same time, so the later link is newer and comes first.
    check("Added 3: A Song (3:29)" in out and "Added 2: A Short Film (10:35)" in out and "Added 1: A Talk" in out,
          "added lines with titles and lengths, numbered newest first", out, err)
    text = h.read_links()
    for vid in (SONG, FILM, TALK):
        check('"%s",' % watch(vid) in text, "canonical link written with a comma: " + vid, text)
    # Details were asked for once each, with tape's own options only.
    details = [c for c in h.calls() if "--skip-download" in c["argv"]]
    check(len(details) == 3, "three details calls", details)
    for c in details:
        a = c["argv"]
        check("--ignore-config" in a and "--no-playlist" in a, "user config ignored", a)
        check(a[a.index("--js-runtimes") + 1] == "node:/usr/bin/true", "node passed", a)
        check(a[-2] == "--", "URL after --", a)


def test_add_duplicate_and_refused(h):
    h.ok("add", watch(SONG))
    code, out, err = h.run("add", "https://youtu.be/" + SONG, "https://vimeo.com/123",
                           "https://www.youtube.com/playlist?list=PL123", "https://www.youtube.com/@channel")
    check(code == 1, "a refused link exits 1", code, out, err)
    check("Already in the list (line" in out, "duplicate noticed", out)
    check("vimeo.com/123 is not a YouTube link" in out or "Not added: https://vimeo.com/123" in out, "vimeo refused", out)
    check(out.count("Not added:") == 3, "three refused", out)
    check(h.read_links().count("youtube.com/watch") == 1, "nothing extra written", h.read_links())


def test_add_keeps_comments_and_layout(h):
    original = ('// my list\n[\n  /* weekend */\n  { "url": "https://youtu.be/%s", "note": "for the weekend" },\n'
                '  "https://youtu.be/%s"  // the film\n]\n' % (SONG, FILM))
    h.write_links(original)
    h.ok("add", watch(TALK))
    text = h.read_links()
    check("// my list" in text and "/* weekend */" in text and "// the film" in text, "comments kept", text)
    check(watch(TALK) in text, "new link there", text)
    out, _ = h.ok("list")
    check("for the weekend" in out, "note shown under its video", out)
    check(out.index("A Talk") < out.index("A Short Film") < out.index("A Song"), "newest first (later lines first on a tie)", out)


def test_list_columns_problems_and_live(h):
    h.write_links('[\n "%s",\n "%s",\n "%s",\n "not a link",\n "%s",\n "https://youtu.be/%s",\n]\n'
                  % (watch(SONG), watch(GONE), watch(LIVE), watch(EVIL), SONG))
    code, out, err = h.run("list")
    check(code == 0, "list works with problems in the file", code, out, err)
    check(re.search(r" \d  A Song .* 3:29 +~2\.0 MB", out) is not None, "song row with length and ~size", out)
    check("This video is unavailable" in out, "YouTube's words for a gone video", out)
    check("live: wait till it ends" in out, "live video marked", out)
    check(re.search(r"line 5: .*not a YouTube link", out) or "line 5:" in out, "bad entry reported by line", out)
    check("line 7: the same video as line 2" in out, "duplicate reported by line", out)
    # Details are asked once; the next list doesn't ask again (not transient).
    n = len(h.calls())
    h.ok("list")
    check(len(h.calls()) == n, "no second ask for known details or permanent problems", h.calls()[n:])


def test_hostile_title_cannot_drive_the_terminal(h):
    h.ok("add", watch(EVIL))
    out, err = h.ok("list")
    for bad in ("\x1b", "\x07", "\r", "‮"):
        check(bad not in out and bad not in err, "no %r reaches the terminal" % bad, repr(out))
    check("owned" in out, "the harmless text is still shown", out)


def test_broken_links_file_is_reported_and_left_alone(h):
    broken = '[\n  "%s"\n  "%s",\n]\n' % (watch(SONG), watch(FILM))
    h.write_links(broken)
    code, out, err = h.run("list")
    check(code == 1, "broken file exits 1", code, out, err)
    check("Can't read the links file: line 3" in err and "missing comma" in err, "says where", err)
    code, out, err = h.run("add", watch(TALK))
    check(code == 1 and "Can't read the links file" in err, "add refuses too", code, err)
    check(h.read_links() == broken, "file untouched")
    h.write_links("[ /* never closed ]\n")
    code, _, err = h.run("list")
    check(code == 1 and "comment is never closed" in err, "unclosed comment", err)


def test_download_records_file_and_prints_progress(h):
    h.ok("add", watch(SONG))
    out, err = h.ok("download", "1")
    check("A Song" in out.splitlines()[0], "title first", out)
    tenths = [l for l in out.splitlines() if re.match(r" +\d+%", l)]
    check(len(tenths) >= 5, "a progress line per tenth when not a terminal", out)
    check("\x1b" not in out and "\r" not in out, "no terminal codes in a pipe", repr(out))
    check(any("finishing (joining picture and sound)" in l for l in tenths), "finishing stage shown", out)
    check(re.search(r"Downloaded 2\.0 MB in \d+:\d\d\. Play it with: mpv \"\$\(tape path 1\)\"", out), "done line", out)
    files = h.files()
    check(len(files) == 1 and files[0].endswith("Music Label/A Song [%s].mkv" % SONG), "the file, named by channel", files)
    v = h.record(SONG)
    check(v["file"] == files[0] and v["size"] == 2_000_000 and v["downloaded"], "recorded", v)
    a = h.downloads()[-1]["argv"]
    check("--limit-rate" not in a, "full speed: no limit", a)
    for flag in ("--ignore-config", "--continue", "--no-playlist", "--embed-chapters", "--newline"):
        check(flag in a, "download uses " + flag, a)
    check(a[a.index("--sponsorblock-mark") + 1] == "all" and "--sponsorblock-remove" not in a, "sponsors marked, not cut", a)
    check(a[a.index("-f") + 1].count("1080") >= 1, "1080p at most", a)
    check(a[a.index("-S") + 1] == "res:1080,vcodec:av01,proto", "AV1 first, plain HTTPS over HLS", a)
    out, _ = h.ok("path", "1")
    check(out == files[0] + "\n", "path prints the file", out)
    out, _ = h.ok("list")
    check("downloaded" in out and "~2.0 MB" not in out, "list shows downloaded, exact size", out)
    out, _ = h.ok("download", watch(SONG))
    check(out.startswith("Already downloaded: "), "second download is a no-op", out)
    check(oct(os.stat(h.state).st_mode & 0o777) == "0o600", "records are private", oct(os.stat(h.state).st_mode))


def test_download_in_a_terminal_draws_a_bar(h):
    h.world[FILM].update(speed=1_000_000, size=6_000_000)  # 6 s: the time left shows after 3 s
    h.save_world()
    h.ok("add", watch(FILM))
    master, slave = pty.openpty()
    p = subprocess.Popen([BIN, "download", "1"], env=dict(h.env, TERM="xterm-256color"), stdin=slave,
                         stdout=slave, stderr=slave, start_new_session=True)
    os.close(slave)
    data = b""
    while True:
        r, _, _ = select.select([master], [], [], 20)
        if not r:
            break
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
    p.wait(timeout=20)
    text = data.decode("utf-8", "replace")
    check(p.returncode == 0, "terminal download works", p.returncode, text)
    check("\r\x1b[K" in text, "the bar redraws in place", repr(text[:400]))
    check("\x1b[38;2;143;178;106m" in text, "the bar is in the accent green", repr(text[:400]))
    check(re.search(r"\d+(\.\d)? [kKMG]B/s", text) and " left" in text, "speed and time left", repr(text[-800:]))
    check("█" in text, "bar cells", repr(text[:400]))
    # The fake reports subtitle progress before the video's: it must not show or count.
    check("so far" not in text and "of 0 B" not in text and "of 6.0 MB" in text, "only the video counts", repr(text[:600]))
    frames = re.split(r"\r\x1b\[K", re.sub(r"\x1b\[[0-9;]*m", "", text))
    early = [f for f in frames if " left" in f]
    check(early and int(re.search(r"(\d+)%", early[0]).group(1)) >= 30, "no time left from the first seconds", early[:2])


def test_ctrl_c_stops_and_next_run_carries_on(h):
    h.ok("add", watch(SLOW))
    p = h.start("download", "1")
    wait_for(lambda: re.search(r"[2-9]\d%", read(p.out_path)) is not None, what="20% downloaded")
    started = time.monotonic()
    code = ctrl_c(p)
    took = time.monotonic() - started
    out = read(p.out_path)
    check(code == 130, "Ctrl-C exits 130", code, out, read(p.err_path))
    check(took < 3, "stops quickly (%.2fs)" % took)
    check(re.search(r"Stopped at \d+%\. Run tape download 1 again to carry on from there\.", out), "says where", out)
    parts = [f for f in h.files() if f.endswith(".part")]
    check(parts, "the .part file is kept", h.files())
    check(0 < h.record(SLOW)["partial"] < 1, "partial recorded", h.record(SLOW))
    first = h.downloads()[-1]["pid"]
    check(not alive(first), "yt-dlp is gone after Ctrl-C")
    out, _ = h.ok("list")
    check(re.search(r"stopped at \d+%", out), "list says how far", out)
    # Carry on, faster.
    h.world[SLOW]["speed"] = 8_000_000
    h.save_world()
    out, err = h.ok("download", "1")
    resumed = h.downloads()[-1]["resumed_from"]
    check(sum(resumed.values()) > 0, "the second run starts from the .part", resumed)
    check("Downloaded 4.0 MB" in out, "finished", out, err)
    check(not [f for f in h.files() if f.endswith(".part")], "no pieces left", h.files())
    check(h.record(SLOW).get("partial") is None, "partial cleared", h.record(SLOW))


def test_ctrl_c_before_any_progress(h):
    h.world[SLOW]["speed"] = 1  # never gets far
    h.save_world()
    h.ok("add", watch(SLOW))
    p = h.start("download", "1")
    wait_for(lambda: len(h.downloads()) == 1, what="yt-dlp started")
    time.sleep(0.3)
    code = ctrl_c(p)
    out = read(p.out_path)
    check(code == 130 and ("Stopped before the download began" in out or "Stopped just after it began" in out), "wording", code, out)
    check("Stopped at 0%" not in out, "never '0%'", out)
    out, _ = h.ok("list", "--no-fetch")
    check("stopped at 0%" not in out, "list never says 0% either", out)


def test_ctrl_c_while_getting_details_leaves_nothing_running(h):
    h.world[TALK]["details_delay"] = 5
    h.save_world()
    p = h.start("add", watch(TALK))
    wait_for(lambda: os.path.exists(h.pids_file) and len(read(h.pids_file).split()) == 2, what="details started")
    code = ctrl_c(p)
    check(code == 130, "interrupted add exits 130", code, read(p.out_path), read(p.err_path))
    check(watch(TALK) in h.read_links(), "the link was added before the details", h.read_links())
    time.sleep(0.2)
    for pid in map(int, read(h.pids_file).split()):
        check(not alive(pid), "process %d (yt-dlp or its child) is gone" % pid)
    # The details come with the next list.
    h.world[TALK].pop("details_delay")
    h.save_world()
    out, _ = h.ok("list")
    check("A Talk" in out, "details filled in later", out)


def test_one_download_at_a_time(h):
    h.ok("add", watch(SLOW), watch(SONG))
    p = h.start("download", watch(SLOW))
    wait_for(lambda: re.search(r"\d+%", read(p.out_path)) is not None, what="download running")
    code, out, err = h.run("download", watch(SONG))
    check(code == 1 and "Another download is running (%s)" % SLOW in err, "second download refused", code, err)
    code, out, err = h.run("download", watch(SLOW))
    check(code == 1 and "That video is downloading already." in err, "same video refused", code, err)
    out, _ = h.ok("list", "--no-fetch")
    check("downloading…" in out, "list shows the running download", out)
    out, _ = h.ok("watched", watch(SONG))
    check("Moved to Watched" in out, "other commands still work during a download", out)
    ctrl_c(p)
    out, _ = h.ok("list", "--no-fetch")
    check("downloading…" not in out, "lock released", out)


def test_unavailable_live_and_no_space_are_refused(h):
    h.ok("add", watch(TALK))
    h.write_links('["%s", "%s", "%s", "%s"]' % (watch(TALK), watch(GONE), watch(LIVE), watch(HUGE)))
    h.ok("list")
    n = len(h.downloads())
    # By link, not number: TALK is a second older than the rest when the clock ticks between
    # `add` and `list`, which moves the numbers (newest first).
    code, _, err = h.run("download", watch(GONE))
    check(code == 1 and "Can't download it: YouTube says: This video is unavailable" in err, "unavailable refused", code, err)
    code, _, err = h.run("download", watch(LIVE))
    check(code == 1 and "Can't download it: it is live" in err, "live refused", code, err)
    code, _, err = h.run("download", watch(HUGE))
    check(code == 1 and "Can't download it: not enough space" in err, "no space refused", code, err)
    check(len(h.downloads()) == n, "yt-dlp never started for refused downloads", h.downloads()[n:])
    code, _, err = h.run("download", "9")
    check(code == 2 and "There is no video 9; tape list shows 1 to 4." in err, "bad number", err)
    code, _, err = h.run("download", watch(SONG))
    check(code == 2 and "isn't in the list" in err, "link not in list", err)


def test_download_failure_is_reported(h):
    h.world[FILM]["fail_at"] = 0.4
    h.save_world()
    h.ok("add", watch(FILM))
    code, out, err = h.run("download", "1")
    check(code == 1 and "The download didn't finish: unable to download video data: HTTP Error 403: Forbidden" in err,
          "yt-dlp's error, without its prefixes", code, out, err)
    check(h.record(FILM).get("file") is None, "nothing recorded as downloaded", h.record(FILM))


def test_no_ytdlp(h):
    h.write_links('["%s"]' % watch(SONG))
    env = {"TAPE_YTDLP": os.path.join(h.root, "missing")}
    code, out, err = h.run("list", env=env)
    check(code == 0 and "isn't installed" in err and "uv tool install" in err, "list still works, says why", code, out, err)
    check("youtu.be/" + SONG in out, "the short link is shown while the title is unknown", out)
    code, out, err = h.run("download", "1", env=env)
    check(code == 1 and "isn't installed" in err, "download says yt-dlp is missing", code, err)


def test_network_problem_is_retried(h):
    h.ok("add", watch(NET))
    v = h.record(NET)
    check(v["problem"].startswith("Can't reach YouTube") and v["transient"], "offline worded plainly", v)
    asks = lambda: len([c for c in h.calls() if c["argv"][-1] == watch(NET)])
    before = asks()
    h.world[NET].pop("network")
    h.save_world()
    out, _ = h.ok("list")
    check(asks() == before + 1 and "Offline Today" in out, "asked again at the next list", out)


def test_watched_then_file_deleted_after_14_days(h):
    h.ok("add", watch(SONG), watch(FILM))
    h.ok("download", watch(SONG))
    out, _ = h.ok("watched", watch(SONG))
    check("Moved to Watched: A Song" in out and "kept 14 days" in out, "watched message", out)
    out, _ = h.ok("list")
    check(out.index("To watch") < out.index("A Short Film") < out.index("Watched") < out.index("A Song"), "sections", out)
    check("file goes in 14 days" in out, "countdown", out)
    out, _ = h.ok("clean")
    check("Nothing is due" in out and "the next file goes in 14 days" in out, "clean says what's next", out)
    # 15 days later.
    s = h.read_state()
    for v in s["videos"]:
        if v["id"] == SONG:
            v["watched"] -= 15 * DAY
            v["downloaded"] -= 15 * DAY
    h.write_state(s)
    out, _ = h.ok("list")
    check("Deleted the files of 1 video watched 14 days ago." in out, "said what it deleted", out)
    check(h.files() == [], "the file is gone", h.files())
    check("file deleted" in out and "A Song" in out, "the entry stays", out)
    out, _ = h.ok("unwatched", watch(SONG))
    check("Back in To watch: A Song" in out and "download it again with: tape download" in out, "unwatched", out)


def test_downloading_a_deleted_watched_video_again_keeps_it(h):
    # Watched, deleted by the 14-day rule, then downloaded again: the new file must stay (it
    # was deleted at the next list, the old watched date still counting).
    h.ok("add", watch(SONG))
    h.ok("download", watch(SONG))
    h.ok("watched", watch(SONG))
    s = h.read_state()
    for v in s["videos"]:
        if v["id"] == SONG:
            v["watched"] -= 15 * DAY
            v["downloaded"] -= 16 * DAY
    h.write_state(s)
    h.ok("list")
    check(h.files() == [], "deleted after 14 days", h.files())
    h.ok("download", watch(SONG))
    check(len(h.files()) == 1, "downloaded again", h.files())
    out, _ = h.ok("list")
    check(len(h.files()) == 1 and "Deleted" not in out, "the new file stays", (h.files(), out))
    check(not h.record(SONG).get("watched"), "it is back in To watch", h.record(SONG))


def test_removed_link_is_forgotten_after_14_days(h):
    h.ok("add", watch(SONG), watch(FILM))
    h.ok("download", watch(SONG))
    h.write_links('["%s"]\n' % watch(FILM))
    out, _ = h.ok("list")
    check("A Song" not in out, "removed link disappears at once", out)
    check(len(h.files()) == 1, "but its file waits 14 days", h.files())
    s = h.read_state()
    rec = [v for v in s["videos"] if v["id"] == SONG][0]
    check(rec.get("missing"), "marked missing", rec)
    rec["missing"] -= 15 * DAY
    h.write_state(s)
    out, _ = h.ok("clean")
    check("removed from the list 14 days ago" in out, "said so", out)
    check(h.files() == [] and h.record(SONG) is None, "file deleted and record forgotten", h.files())


def test_link_put_back_within_14_days_keeps_its_file(h):
    h.ok("add", watch(SONG))
    h.ok("download", "1")
    h.write_links("[]\n")
    h.ok("list")
    h.write_links('["%s"]\n' % watch(SONG))
    out, _ = h.ok("list")
    check("downloaded" in out and h.record(SONG).get("missing") is None, "back, with its file", out)


def test_only_tapes_own_files_are_deleted(h):
    h.ok("add", watch(SONG))
    h.ok("download", "1")
    mine = os.path.join(h.videos, "Music Label", "my own notes.txt")
    other = os.path.join(h.videos, "Music Label", "Another [film0000002].mkv")
    outside = os.path.join(h.home, "Videos", "A Song [%s].mkv" % SONG)
    # Another video whose title quotes this one's id.
    quoting = os.path.join(h.videos, "Music Label", "Reply to [%s]. Part 2 [film0000002].mkv" % SONG)
    for path in (mine, other, outside, quoting):
        with open(path, "w") as f:
            f.write("keep")
    s = h.read_state()
    s["videos"][0]["watched"] = int(time.time()) - 15 * DAY
    s["videos"][0]["downloaded"] = int(time.time()) - 16 * DAY
    h.write_state(s)
    h.ok("clean")
    for path in (mine, other, outside, quoting):
        check(os.path.exists(path), "kept: " + path)
    check(not any(f.endswith("[%s].mkv" % SONG) for f in h.files()), "only the watched video's file went", h.files())


def test_file_deleted_by_hand(h):
    h.ok("add", watch(SONG))
    h.ok("download", "1")
    os.remove(h.files()[0])
    out, _ = h.ok("list")
    check("downloaded" not in out, "noticed", out)
    code, _, err = h.run("path", "1")
    check(code == 2 and "isn't downloaded" in err, "path says so", err)


def test_damaged_records_are_moved_aside(h):
    h.ok("add", watch(SONG))
    with open(h.state, "w") as f:
        f.write('{"tape": 1, "videos": [ {"id": ')
    code, out, err = h.run("list")
    check(code == 0 and "records were damaged" in err, "warned and carried on", code, out, err)
    check(os.path.exists(h.state + ".damaged"), "kept for a look", os.listdir(os.path.dirname(h.state)))
    check("A Song" in out, "details fetched again", out)
    with open(h.state, "w") as f:
        f.write('{"tape": 99, "videos": []}')
    code, _, err = h.run("list")
    check(code == 1 and "newer tape" in err, "a newer version's file is not overwritten", err)


def test_speed_toggle(h):
    out, _ = h.ok("speed")
    check(out == "Downloads go at full speed.\n", "full by default", out)
    out, _ = h.ok("speed", "half")
    check("up to 3.0 MB/s until tape has measured" in out, "half before measuring", out)
    h.world[TALK]["speed"] = 10_000_000
    h.save_world()
    h.ok("add", watch(TALK), watch(SONG), watch(FILM))
    out, _ = h.ok("download", watch(TALK))
    check("half speed: up to 3.0 MB/s" in out, "download says it's at half", out)
    a = h.downloads()[-1]["argv"]
    check(a[a.index("--limit-rate") + 1] == "3000000", "half = 3 MB/s guess", a)
    # A full-speed download long enough to measure: 3 MB at 0.75 MB/s = 4 s.
    h.world[FILM]["speed"] = 750_000
    h.save_world()
    h.ok("download", "--full", watch(FILM))
    check("--limit-rate" not in h.downloads()[-1]["argv"], "--full for one download", h.downloads()[-1]["argv"])
    line = h.read_state().get("line_speed")
    check(line and 600_000 < line < 900_000, "measured the connection", h.read_state())
    out, _ = h.ok("speed")
    check("half of the" in out, "half now from the measurement", out)
    h.ok("download", watch(SONG))
    limit = int(h.downloads()[-1]["argv"][h.downloads()[-1]["argv"].index("--limit-rate") + 1])
    check(abs(limit - line / 2) < 2, "half = measured / 2", limit, line)
    h.ok("speed", "full")
    check(h.read_state()["speed"] == "full", "saved", h.read_state())


def test_two_adds_at_once_lose_nothing(h):
    ids = ["race%07d" % i for i in range(8)]
    for vid in ids:
        h.world[vid] = {"title": "Race " + vid, "channel": "R", "duration": 1, "size": 1000}
    h.save_world()
    procs = [subprocess.Popen([BIN, "add", watch(vid)], env=h.env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
             for vid in ids]
    for p in procs:
        p.wait(timeout=60)
        check(p.returncode == 0, "each add works", p.stderr.read())
    text = h.read_links()
    for vid in ids:
        check(watch(vid) in text, "kept " + vid, text)


def test_logs_are_written_and_private(h):
    h.ok("add", watch(SONG))
    h.ok("download", "1")
    logs = os.path.join(h.home, ".local", "state", "tape", "logs")
    names = os.listdir(logs)
    check(len(names) == 1 and re.fullmatch(r"tape-\d{4}-\d\d-\d\d\.log", names[0]), "one log a day", names)
    text = read(os.path.join(logs, names[0]))
    for event in ("app.start", "download.start", "download.stage", "download.exit"):
        check(event in text, "logged " + event, text[-2000:])
    check(os.stat(os.path.join(logs, names[0])).st_mode & 0o077 == 0, "log is private")


def test_real_size_is_checked_when_the_estimate_is_missing(h):
    h.world[HUGE]["hide_size"] = True
    h.save_world()
    h.ok("add", watch(HUGE))
    check(h.record(HUGE).get("size") is None, "no estimate", h.record(HUGE))
    code, out, err = h.run("download", "1", timeout=30)
    check(code == 1 and "Can't download it: not enough space" in err, "refused once the real size is known", code, out, err)
    check(not alive(h.downloads()[-1]["pid"]), "yt-dlp stopped")
    check(h.record(HUGE).get("file") is None, "nothing recorded", h.record(HUGE))


def test_disk_full_is_not_called_a_network_problem(h):
    h.world[FILM]["disk_full_at"] = 0.5
    h.save_world()
    h.ok("add", watch(FILM))
    code, out, err = h.run("download", "1")
    check(code == 1 and "The disk is full. Free some space, then run it again to carry on." in err, "disk full", code, err)
    check("Can't reach YouTube" not in err, "not the network", err)


def columns_of(line):
    width = 0
    for ch in line:
        if unicodedata.category(ch) in ("Mn", "Me", "Cf"):
            continue
        width += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return width


class dict_env:
    """A Home with extra environment, for run_in_terminal."""

    def __init__(self, h, **extra):
        self.env = dict(h.env, **extra)


def run_in_terminal(h, args, cols):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, cols, 0, 0))
    p = subprocess.Popen([BIN, *args], env=dict(h.env, TERM="xterm-256color"), stdin=slave, stdout=slave,
                         stderr=slave, start_new_session=True)
    os.close(slave)
    data = b""
    while True:
        r, _, _ = select.select([master], [], [], 20)
        if not r:
            break
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
    os.close(master)
    p.wait(timeout=20)
    return p.returncode, data.decode("utf-8", "replace")


def test_list_fits_the_terminal_in_any_script(h):
    titles = {
        "hindi000001": "गहरा हुआ – अरिजीत सिंह | Official Video | नई फ़िल्म का गाना बहुत लंबा शीर्षक",
        "cjk00000002": "日本語のタイトルがとても長い動画です 東京の夜 夜景 散歩 4K",
        "emoji000003": "🎵 Lo-fi beats to relax 🎧 and study to, three hours 📚",
        "plain000004": "A plain English title that is long enough to need cutting somewhere",
    }
    for vid, title in titles.items():
        h.world[vid] = {"title": title, "channel": "频道 Channel Name Long", "duration": 3725, "size": 123_456_789}
    h.save_world()
    h.ok("add", *map(watch, titles))
    h.ok("download", "1")
    h.ok("watched", "1")
    for cols in (60, 80, 100, 140):
        code, text = run_in_terminal(h, ["list"], cols)
        check(code == 0, "list in a %d-column terminal" % cols, text)
        plain = re.sub(r"\x1b\[[0-9;]*m", "", text)
        check("\x1b" not in plain, "only colour codes", repr(plain))
        lines = [l for l in plain.split("\r\n") if l]
        check(len(lines) >= 6, "all rows there", plain)
        for line in lines:
            check(columns_of(line) <= cols, "line fits %d columns (%d): %r" % (cols, columns_of(line), line), plain)
        check("…" in plain, "long titles cut with …", plain)
        check("1:02:05" in plain, "lengths over an hour", plain)
        check(re.search(r"[^ ]1:02:05", plain) is None, "a gap before an hour-long length", plain)
        check("…" not in plain.split("Watched")[1].split("\n")[1][-16:], "the watched countdown isn't cut", plain)
    h.ok("unwatched", "4")
    code, text = run_in_terminal(h, ["list"], 100)
    check("\x1b[38;2;143;178;106mdownloaded" in text and "\x1b[1mTo watch" in text, "colours in a terminal", repr(text[:300]))
    code, text = run_in_terminal(h, ["list"], 100, )
    _, out, _ = h.run("list")
    check("\x1b" not in out, "no colour when piped", repr(out[:200]))
    code, text = run_in_terminal(dict_env(h, NO_COLOR="1"), ["list"], 100)
    check("\x1b[" not in text, "NO_COLOR is respected in a terminal", repr(text[:200]))


def set_times(h, **times):
    """Sets records' added (or watched, with a "w_" prefix) times, in days ago."""
    s = h.read_state()
    now = int(time.time())
    for v in s["videos"]:
        for key, days in times.items():
            field, vid = ("watched", key[2:]) if key.startswith("w_") else ("added", key)
            if v["id"] == vid:
                if days is None:
                    v.pop(field, None)
                else:
                    v[field] = now - int(days * DAY)
    h.write_state(s)


def rows(out):
    """(number, title) of each row, in order; headings as (None, words)."""
    found = []
    for line in out.splitlines():
        m = re.match(r" +(\d+)  (.+?)  ", line)
        if m:
            found.append((int(m.group(1)), m.group(2).strip()))
        elif re.match(r"  \S", line) and not line.startswith("  line ") and not line.startswith("  ("):
            found.append((None, line.strip()))
    return found


def test_newest_first_and_numbers_follow_it(h):
    h.ok("add", watch(SONG))
    h.ok("add", watch(FILM))
    h.ok("add", watch(TALK))
    set_times(h, **{SONG: 40, FILM: 3, TALK: 0})
    out, _ = h.ok("list")
    check([t for _, t in rows(out)] == ["A Talk", "A Short Film", "A Song"], "newest at the top", out)
    check([n for n, _ in rows(out)] == [1, 2, 3], "numbered in the order shown", out)
    out, _ = h.ok("watched", "3")
    check("Moved to Watched: A Song" in out, "a number means the row shown with it", out)
    out, _ = h.ok("list")
    check("file deleted" not in out and "file goes" not in out, "never downloaded: no file words", out)
    # Watched: most recently watched first.
    h.ok("watched", watch(TALK))
    set_times(h, **{"w_" + SONG: 0.1, "w_" + TALK: 2})
    out, _ = h.ok("list")
    watched = out.split("Watched")[1]
    check(watched.index("A Song") < watched.index("A Talk"), "the last watched on top", out)
    # A record from before times were kept counts as older than every known one.
    set_times(h, **{FILM: None})
    h.ok("unwatched", watch(TALK))
    out, _ = h.ok("list")
    check(out.index("A Talk") < out.index("A Short Film"), "no time = older", out)


def test_group_by_date_and_channel(h):
    h.world[FILM]["channel"] = "Music Label"
    h.save_world()
    h.ok("add", watch(SONG), watch(FILM), watch(TALK), watch(EVIL))
    set_times(h, **{SONG: 40, FILM: 3, TALK: 0, EVIL: 1})
    out, _ = h.ok("group")
    check("isn't grouped" in out, "not grouped at first", out)
    out, _ = h.ok("group", "date")
    check("grouped by the day each video was added" in out, "date message", out)
    out, _ = h.ok("list")
    shown = rows(out)
    expect = [(None, "Today"), (1, "A Talk"), (None, "Yesterday"), (2, None), (None, "This week"), (3, "A Short Film"),
              (None, "Earlier"), (4, "A Song")]
    check(len(shown) == len(expect) and all(a[0] == b[0] and (b[1] is None or a[1] == b[1]) for a, b in zip(shown, expect)),
          "date headings, newest first", out)
    out, _ = h.ok("group", "channel")
    out, _ = h.ok("list")
    titles = [t for _, t in rows(out)]
    check(titles[0] == "Talks" and titles[1] == "A Talk", "the newest video's channel first", out)
    mi = titles.index("Music Label")
    check(titles[mi + 1:mi + 3] == ["A Short Film", "A Song"], "a channel's videos together, newest first", out)
    check([n for n, _ in rows(out) if n] == [1, 2, 3, 4], "numbers still run top to bottom", out)
    code, _, err = h.run("group", "title")
    check(code == 2 and "tape group none" in err, "bad word", err)
    check(h.read_state()["group"] == "channel", "saved", h.read_state())
    h.ok("group", "none")
    out, _ = h.ok("list")
    check(not any(n is None for n, _ in rows(out)), "no headings when not grouped", out)


SLOW_TESTS = set()


def slow(test):
    SLOW_TESTS.add(test.__name__[5:])
    return test


@slow
def test_a_stalled_download_is_stopped_after_3_minutes(h):
    h.world[FILM]["silent_after"] = 0.3
    h.save_world()
    h.ok("add", watch(FILM))
    started = time.monotonic()
    code, out, err = h.run("download", "1", timeout=260)
    took = time.monotonic() - started
    check(code == 1 and "It stalled: nothing came for 3 minutes. Run it again to carry on." in err, "stall", code, out, err)
    check(180 <= took < 200, "after 3 minutes (%.0fs)" % took)
    check(not alive(h.downloads()[-1]["pid"]), "yt-dlp stopped")
    check([f for f in h.files() if f.endswith(".part")], ".part kept for carrying on", h.files())


TESTS = [(n[5:], f) for n, f in list(globals().items()) if n.startswith("test_")]


def main():
    global BIN
    args = sys.argv[1:]
    only = None
    with_slow = "--slow" in args
    if with_slow:
        args.remove("--slow")
    if "-k" in args:
        i = args.index("-k")
        only = args[i + 1]
        del args[i:i + 2]
    if args:
        BIN = os.path.abspath(args[0])
    if not os.access(BIN, os.X_OK):
        sys.exit("no tape binary at %s; run zig build first" % BIN)
    os.makedirs(WORK, exist_ok=True)
    failed = []
    ran = 0
    for name, test in TESTS:
        if only and only not in name:
            continue
        if name in SLOW_TESTS and not with_slow:
            print("skip  %-55s (slow: --slow runs it)" % name)
            continue
        ran += 1
        h = Home(name)
        started = time.monotonic()
        try:
            test(h)
            print("ok    %-55s %5.1fs" % (name, time.monotonic() - started), flush=True)
            shutil.rmtree(h.root, ignore_errors=True)
        except Exception as e:
            failed.append(name)
            print("FAIL  %s  (files kept in %s)" % (name, h.root), flush=True)
            if isinstance(e, Failed):
                print("      " + str(e).replace("\n", "\n      "))
            else:
                traceback.print_exc()
    print("\n%d of %d passed" % (ran - len(failed), ran))
    try:
        os.rmdir(WORK)
    except OSError:
        pass
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
