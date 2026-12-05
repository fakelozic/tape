#!/usr/bin/python3 -I
"""A stand-in for curl, for the window tests: `--output FILE ... URL` copies
$FAKE_THUMBS/<id>.webp to FILE, or fails like curl --fail does (exit 22) when there is none."""
import os
import re
import shutil
import sys

argv = sys.argv[1:]
out = argv[argv.index("--output") + 1]
url = argv[-1]
m = re.search(r"/vi_webp/([A-Za-z0-9_-]{11})/", url)
src = os.path.join(os.environ.get("FAKE_THUMBS", "/nonexistent"), (m[1] if m else "x") + ".webp")
with open(os.environ.get("FAKE_CURL_LOG", "/dev/null"), "a") as log:
    log.write(url + "\n")
if not os.path.exists(src):
    sys.exit(22)
shutil.copyfile(src, out)
