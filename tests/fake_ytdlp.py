#!/usr/bin/python3 -I
"""A stand-in for yt-dlp, for tests/program.py.

It answers the kinds of calls tape makes (details, download, --version and -U), printing the same
`[tape-…]` lines yt-dlp prints for tape's templates. What each video is like comes from the JSON
file in $FAKE_WORLD, keyed by video id:

    {"title": "…", "channel": "…", "duration": 209, "size": 2000000, "live": false,
     "error": "This video is unavailable",   # details and downloads fail with this
     "network": true,                         # details fail as if offline
     "details_delay": 5,                      # seconds before answering details
     "speed": 4000000,                        # download bytes per second (before --limit-rate)
     "fail_at": 0.5,                          # the download fails at this fraction
     "disk_full_at": 0.5,                     # … with the disk-full error
     "hide_size": true,                       # details give no size estimate
     "silent_after": 0.3}                     # prints nothing more from here (a stall)

An id not in the world is "unavailable". Every call is appended to $FAKE_LOG as one JSON line:
{"argv": [...], "pid": N, "resumed_from": {format: bytes}} so tests can check what tape asked for.
"""

import json
import os
import re
import signal
import subprocess
import sys
import time

VIDEO, AUDIO = "399", "251"


def log(entry):
    path = os.environ.get("FAKE_LOG")
    if path:
        with open(path, "a") as f:
            f.write(json.dumps(entry) + "\n")


def out(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def fail(message, code=1):
    sys.stderr.write("WARNING: [youtube] a warning tape should ignore\n")
    sys.stderr.write("ERROR: " + message + "\n")
    sys.stderr.flush()
    sys.exit(code)


def value_after(argv, flag):
    for i, a in enumerate(argv[:-1]):
        if a == flag:
            return argv[i + 1]
    return None


def version_file():
    """The version it says it is, kept beside the world so an update can change it."""
    return os.path.join(os.path.dirname(os.environ.get("FAKE_WORLD", "/nonexistent/x")), "ytdlp-version")


def version():
    try:
        with open(version_file()) as f:
            return f.read().strip()
    except OSError:
        return "2026.01.01"


def main():
    argv = sys.argv[1:]
    entry = {"argv": argv, "pid": os.getpid()}
    if argv == ["--version"]:
        log(entry)
        print(version())
        return
    if argv == ["-U"]:
        # yt-dlp's own updater. A file "update-fails" beside the world makes it fail.
        log(entry)
        if os.path.exists(os.path.join(os.path.dirname(version_file()), "update-fails")):
            print("ERROR: Unable to check for updates: network is unreachable", file=sys.stderr)
            sys.exit(1)
        if version() == "2026.12.01":
            print("yt-dlp is up to date (stable@2026.12.01)")
            return
        with open(version_file(), "w") as f:
            f.write("2026.12.01\n")
        print("Updated yt-dlp to stable@2026.12.01")
        return
    if "--" not in argv or argv.index("--") != len(argv) - 2:
        log(entry)
        fail("tape must end the arguments with -- and one URL", 2)
    url = argv[-1]
    m = re.fullmatch(r"https://www\.youtube\.com/watch\?v=([A-Za-z0-9_-]{11})", url)
    if not m:
        log(entry)
        fail("[generic] '%s' is not the canonical watch URL tape should send" % url)
    vid = m.group(1)
    with open(os.environ["FAKE_WORLD"]) as f:
        world = json.load(f)
    video = world.get(vid)

    if "--skip-download" in argv:
        log(entry)
        details(vid, video)
    else:
        download(vid, video, argv, entry)


def details(vid, video):
    if video is None:
        fail("[youtube] %s: This video is unavailable" % vid)
    delay = video.get("details_delay", 0)
    if delay:
        # A grandchild, like ffmpeg or Node would be: tape must stop it too.
        child = subprocess.Popen(["sleep", str(delay + 30)])
        pids = os.environ.get("FAKE_PIDS")
        if pids:
            with open(pids, "a") as f:
                f.write("%d\n%d\n" % (os.getpid(), child.pid))
        time.sleep(delay)
    if video.get("network"):
        fail("[youtube] %s: Unable to download API page: HTTPSConnection(host='www.youtube.com', port=443): "
             "Failed to establish a new connection: [Errno 101] Network is unreachable (caused by TransportError)" % vid)
    if video.get("error"):
        fail("[youtube] %s: %s" % (vid, video["error"]))
    out(json.dumps({
        "id": vid,
        "title": video.get("title", "Video " + vid),
        "channel": video.get("channel"),
        "uploader": video.get("uploader", "Uploader"),
        "duration": video.get("duration"),
        "filesize_approx": None if video.get("hide_size") else video.get("size"),
        "live_status": "is_live" if video.get("live") else "not_live",
        "availability": "public",
    }))
    # The second -O line: each chosen format's size (NA when yt-dlp has no list, as for one file).
    size = None if video.get("hide_size") else video.get("size")
    out(json.dumps([{"filesize": size * 9 // 10, "filesize_approx": None, "tbr": 1000.0},
                    {"filesize": size - size * 9 // 10, "filesize_approx": None, "tbr": 128.0}]) if size else "NA")


def fill(template, video, vid, ext):
    name = template
    name = name.replace("%(channel,uploader|Unknown)s", video.get("channel") or "Unknown")
    name = name.replace("%(title).150B", video.get("title", "Video " + vid).replace("/", "⧸")[:150])
    name = name.replace("%(id)s", vid)
    name = name.replace("%(ext)s", ext)
    return name


def download(vid, video, argv, entry):
    if video is None:
        log(entry)
        fail("[youtube] %s: This video is unavailable" % vid)
    if video.get("error"):
        log(entry)
        fail("[youtube] %s: %s" % (vid, video["error"]))
    template = value_after(argv, "-o")
    # Like yt-dlp: a relative template is filled in inside -P's folder, which is never a
    # template itself.
    folder = value_after(argv, "-P") or ""
    final = os.path.join(folder, fill(template, video, vid, "mkv"))
    os.makedirs(os.path.dirname(final), exist_ok=True)
    total = int(video.get("size", 2_000_000))
    sizes = {VIDEO: total * 9 // 10, AUDIO: total - total * 9 // 10}
    speed = float(video.get("speed", 4_000_000))
    limit = value_after(argv, "--limit-rate")
    if limit:
        speed = min(speed, float(limit))
    parts = {f: os.path.join(folder, fill(template, video, vid, "f%s.webm" % f)) + ".part" for f in sizes}
    entry["resumed_from"] = {f: os.path.getsize(p) if os.path.exists(p) else 0 for f, p in parts.items()}
    entry["speed"] = speed
    log(entry)

    stopped = []
    signal.signal(signal.SIGINT, lambda *_: stopped.append(True))
    # Like yt-dlp: subtitles are fetched first, and report progress of their own (under the
    # video's format id), before the before_dl print. tape must not count them.
    out("[tape-progress] %s+%s downloading 1024 NA NA" % (VIDEO, AUDIO))
    out("[tape-progress] %s+%s finished 2048 2048 NA" % (VIDEO, AUDIO))
    out('[tape-formats] {"duration": %s, "formats": [{"format_id": "%s", "filesize": %d, "filesize_approx": null, "tbr": 1000.0},'
        ' {"format_id": "%s", "filesize": null, "filesize_approx": %d, "tbr": 128.0}]}'
        % (json.dumps(video.get("duration")), VIDEO, sizes[VIDEO], AUDIO, sizes[AUDIO]))
    fail_at = video.get("fail_at")
    disk_full_at = video.get("disk_full_at")
    silent_after = video.get("silent_after")
    done_before = 0
    for f in (VIDEO, AUDIO):
        size = sizes[f]
        have = entry["resumed_from"][f]
        chunk = max(1, int(speed / 20))
        with open(parts[f], "ab") as part:
            while have < size:
                if stopped:
                    # What yt-dlp does on Ctrl-C: keep the .part, say so, exit 1.
                    fail("Interrupted by user")
                if fail_at is not None and (done_before + have) >= fail_at * total:
                    fail("unable to download video data: HTTP Error 403: Forbidden")
                if disk_full_at is not None and (done_before + have) >= disk_full_at * total:
                    fail("unable to write data: [Errno 28] No space left on device")
                if silent_after is not None and (done_before + have) >= silent_after * total:
                    while not stopped:
                        time.sleep(0.1)
                    continue
                n = min(chunk, size - have)
                part.write(b"\0" * n)
                part.flush()
                have += n
                out("[tape-progress] %s downloading %d %d NA" % (f, have, size))
                time.sleep(n / speed)
        out("[tape-progress] %s finished %d %d NA" % (f, size, size))
        done_before += size
    for stage in ("Merger", "Metadata", "EmbedThumbnail", "MoveFiles"):
        out("[tape-post] %s started" % stage)
        time.sleep(0.05)
        out("[tape-post] %s finished" % stage)
    with open(final, "wb") as f:
        f.write(b"\0" * total)
    for p in parts.values():
        os.remove(p)
    out("[tape-file] " + json.dumps(final))


if __name__ == "__main__":
    main()
