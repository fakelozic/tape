#!/usr/bin/python3 -I
"""A stand-in for uv: `uv tool upgrade yt-dlp` makes the fake yt-dlp a newer version.

Calls are logged to $FAKE_LOG like the fake yt-dlp's, with "uv" first in argv. A file
"update-fails" beside $FAKE_WORLD makes the upgrade fail as if offline."""

import json
import os
import sys

argv = sys.argv[1:]
here = os.path.dirname(os.environ["FAKE_WORLD"])
with open(os.environ["FAKE_LOG"], "a") as f:
    f.write(json.dumps({"argv": ["uv", *argv], "pid": os.getpid()}) + "\n")
if argv != ["tool", "upgrade", "yt-dlp"]:
    print(f"error: unexpected arguments: {argv}", file=sys.stderr)
    sys.exit(2)
if os.path.exists(os.path.join(here, "update-fails")):
    print("error: Failed to fetch: `https://pypi.org/simple/yt-dlp/`", file=sys.stderr)
    print("  Caused by: dns error: failed to lookup address information", file=sys.stderr)
    sys.exit(2)
version_file = os.path.join(here, "ytdlp-version")
try:
    old = open(version_file).read().strip()
except OSError:
    old = "2026.01.01"
if old == "2026.12.01":
    print("Nothing to upgrade", file=sys.stderr)
    sys.exit(0)
with open(version_file, "w") as f:
    f.write("2026.12.01\n")
print(f"Updated yt-dlp v{old} -> v2026.12.01", file=sys.stderr)
