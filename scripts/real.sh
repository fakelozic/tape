#!/usr/bin/env bash
# One real run against YouTube, opt-in (needs the network; downloads well under 1 MB):
# add, list, download at half speed, path. In a private HOME, removed afterwards.
# Uses the real yt-dlp and Node, found the way tape finds them for you.
set -euo pipefail
cd "$(dirname "$0")/.."

real_home="$HOME"
# Where uv puts it, else wherever PATH has it.
ytdlp="${TAPE_YTDLP:-$real_home/.local/bin/yt-dlp}"
if [[ -z "${TAPE_YTDLP:-}" && ! -x "$ytdlp" ]]; then ytdlp="$(command -v yt-dlp || echo "$ytdlp")"; fi
node="${TAPE_NODE:-$(command -v node || echo "$real_home/.local/share/mise/installs/node/latest/bin/node")}"
[[ -x "$ytdlp" ]] || { echo "no yt-dlp at $ytdlp (set TAPE_YTDLP)"; exit 1; }

zig build
tape="$PWD/zig-out/bin/tape"
cache="${XDG_CACHE_HOME:-$real_home/.cache}"
mkdir -p "$cache"
home="$(mktemp -d "$cache/tape-real.XXXXXX")"
trap 'rm -rf -- "$home"' EXIT
run() { env -i HOME="$home" PATH=/usr/bin:/bin LANG=C.UTF-8 TAPE_YTDLP="$ytdlp" TAPE_NODE="$node" "$tape" "$@"; }

# "Me at the zoo": the first YouTube video, 19 seconds, public, small.
link="https://youtu.be/jNQXAC9IVRw"
run add "$link"
run list
run speed half
run download 1
file="$(run path 1)"
[[ -s "$file" ]] || { echo "FAIL: no file at $file"; exit 1; }
case "$file" in *"[jNQXAC9IVRw].mkv") ;; *) echo "FAIL: unexpected name $file"; exit 1 ;; esac
echo "ok: $(stat -c %s "$file") bytes in $file"
