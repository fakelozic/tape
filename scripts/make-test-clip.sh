#!/bin/sh
# Makes the player tests' clips. clip.mkv: 30 s of a test picture with a 440 Hz tone, four chapters
# (one a SponsorBlock sponsor part, titled the way yt-dlp writes them) and an English subtitle
# track. tall.mkv: a portrait one (9:16). turned.mp4: the same shape, filmed sideways: a wide
# picture marked to be shown turned by 90°, as phones write it.
# Usage: scripts/make-test-clip.sh FOLDER   (writes each clip there once)
set -eu
dir=$1
mkdir -p "$dir"
if [ ! -f "$dir/clip.mkv" ]; then
  cat > "$dir/chapters.txt" <<'META'
;FFMETADATA1
title=Test Clip
[CHAPTER]
TIMEBASE=1/1000
START=0
END=5000
title=Intro
[CHAPTER]
TIMEBASE=1/1000
START=5000
END=9000
title=[SponsorBlock]: Sponsor
[CHAPTER]
TIMEBASE=1/1000
START=9000
END=25000
title=Main part
[CHAPTER]
TIMEBASE=1/1000
START=25000
END=30000
title=Ending
META
  printf '1\n00:00:00,500 --> 00:00:29,000\nHello from the subtitles\n' > "$dir/subs.srt"
  ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=1280x720:rate=30:duration=30 -f lavfi -i sine=frequency=440:duration=30 \
    -i "$dir/chapters.txt" -i "$dir/subs.srt" -map 0:v -map 1:a -map 3:s -map_metadata 2 -map_chapters 2 \
    -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p -c:a libopus -b:a 48k -c:s srt -metadata:s:s:0 language=eng \
    "$dir/clip.part.mkv"
  mv "$dir/clip.part.mkv" "$dir/clip.mkv"
fi
if [ ! -f "$dir/tall.mkv" ]; then
  ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=360x640:rate=30:duration=30 \
    -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p "$dir/tall.part.mkv"
  mv "$dir/tall.part.mkv" "$dir/tall.mkv"
fi
if [ ! -f "$dir/turned.mp4" ]; then
  ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=640x360:rate=30:duration=30 \
    -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p "$dir/flat.part.mp4"
  ffmpeg -loglevel error -y -display_rotation 90 -i "$dir/flat.part.mp4" -c copy "$dir/turned.part.mp4"
  rm "$dir/flat.part.mp4"
  mv "$dir/turned.part.mp4" "$dir/turned.mp4"
fi
