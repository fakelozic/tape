#!/usr/bin/env bash
# Everything to run before a commit: formatting, unit tests, a release build, and the program
# tests against that build (a fake yt-dlp, private HOMEs; no network). Extra arguments go to
# tests/program.py, e.g. --slow for the 3-minute stall test, or -k NAME.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== zig fmt"
zig fmt --check src build.zig

echo "== unit tests"
zig build test

echo "== release build"
out="${XDG_CACHE_HOME:-$HOME/.cache}/tape-check"
zig build -Doptimize=ReleaseSafe -p "$out"

echo "== program tests"
python3 -I tests/program.py "$out/bin/tape" "$@"
