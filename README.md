# <img src="packaging/tape.svg" width="64" height="64" align="middle" alt=""> Watch Later

Save YouTube links, download videos and watch them offline. Watch Later, whose program is called `tape`, keeps your queue
in one editable file and remembers where you stopped watching.

## First download

After [building and installing tape](#build-and-test), run `tape add LINK` with a
YouTube URL. Run `tape list` to find the video's number, then `tape download N`
with that number. If you interrupt the download with Ctrl+C, repeat the command
to resume it.

Run `tape window` for the thumbnail list and built-in player. Running `tape` alone
prints the list in the terminal. See the [command reference](#use).

## What it does

- Reads your links from `~/.config/tape/links.jsonc`: a list, comments and notes allowed.
  `tape add LINK` appends to it and keeps your comments and layout.
- Asks YouTube (through [yt-dlp](https://github.com/yt-dlp/yt-dlp)) for each video's title,
  channel, length and size.
- Downloads at most 1080p, preferring AV1, then VP9, then H.264 (the smallest file at that size),
  into `~/Videos/tape/<channel>/<title> [<id>].mkv`. Sponsor segments are marked as chapters
  (SponsorBlock); nothing is cut.
- Ctrl-C stops a download at once and keeps what is there; running it again carries on.
- Full speed, or half (half the speed tape measured on a full-speed download), so a download can
  run without taking the whole connection.
- Newest first, optionally grouped by channel or by the day you added each video.
- Watched videos move to **Watched**. Their files are deleted 14 days later; the entry stays. A
  link removed from the file leaves the list at once and waits in the window's Trash for 14 days
  (its download too), then is deleted.
- tape only ever deletes files in its own folder whose names carry that video's id.

## The window

`tape window` (or Watch Later in the app menu) opens the list:

- On the left: **Watch later**, **Downloaded** (or Ctrl+D), **Watched** and **Trash**, with how many there are. A button
  in the title bar hides that list, and a narrow window leaves it out by itself.
- What you began stands on top, under **Continue watching**, with how much is left. Below it are the others, as a list or as
  pictures (the two buttons at the bottom right). **Downloaded** in the title bar leaves only those that are on this PC.
- Each video has its picture, title, channel and size, and one round button: download, stop (with how far it is and
  the time left), or play. A right click, or `···`, has the rest.
- The clipboard in the title bar adds the link you copied, with one click. So does Ctrl+V anywhere.
- The magnifier (or Ctrl+F, or `/`) searches: type, and the list narrows to the videos whose title, channel or note
  matches, best first. Words come in any order, accents don't count, and first letters do: "bbb" finds Big Buck
  Bunny. When nothing fits, small typing mistakes are forgiven. Escape closes it.
- The options (`···` in the title bar): full or half download speed, grouping by day or channel, the videos in the file manager, the
  file with the links, and an update of yt-dlp. That updates it the way it was installed: `uv tool upgrade yt-dlp` for uv,
  `pipx upgrade` for pipx, `yt-dlp -U` for its own build. A copy from the system's packages is left to the system's updater, and
  so are ffmpeg and libmpv.
- Removing a video or marking it watched shows an Undo for a few seconds. Trash keeps what was removed for 14 days,
  also lines deleted from `links.jsonc` by hand. Put back, a video returns where it was, with its file and details.
- It is light or dark with your desktop, and on RyOS it has the desktop's colours.
- Editing `links.jsonc` in another program updates the window at once.

Play opens the player in the same window. Back and the title are at the top left, the window's buttons at the top right, and one
panel near the bottom has the rest: the line to seek on (chapters marked, sponsor parts in orange), and under it play, 10 s back and
ahead, volume, the time and the whole length, speed, subtitles and full screen. All of it fades after 0.5 s without the pointer moving.

| Key | What it does |
|---|---|
| Space, k | play or pause |
| ← →, j l | 5 s, or 10 s, back and ahead |
| ↑ ↓, m | louder, quieter, mute |
| [ ] | slower, faster |
| c | subtitles |
| f | full screen |
| t | the window takes the video's shape, without black bands; again, or going back, gives the old size |
| 0, Home | from the start |
| Esc | back to the list |

It carries on where you stopped, and offers to start over. At the end the video moves to Watched (with Undo)
and the list comes back. The volume is remembered from one video, and one day, to the next.

The speed (`1×`) opens a slider from 0.25× to 4×. Click a mark, drag for anything between
(steps of 0.05), or turn the wheel over it. A double click on the button goes back to 1×. Voices keep
their pitch. The speed is for that video only: every video starts at 1×.

Everything tape starts (yt-dlp, and the ffmpeg and node it runs; curl for thumbnails) belongs
to tape's own systemd unit, so a system monitor shows one application with one memory total.
Started from the app menu, the desktop gives tape that unit; started from a terminal, tape asks
systemd for one (`app-tape-PID.scope`) before starting anything.

What it costs, measured with a 1080p AV1 video (decoded by an RTX 3060, the window 960 × 640, lower is better):

| | Processor | Memory (RSS) |
|---|---|---|
| The list | 0 % | 98 MB, most of it the GPU driver |
| Playing | 9 % of one core | about 436 MB, including the decoder and the picture buffers |
| Back at the list | 0.1 % | 195 to 203 MB (what CUDA and the driver keep after decoding) |

Three things keep the list small. With NVIDIA's driver running, `tape window` asks glvnd for
NVIDIA's EGL alone, so Mesa's (which loads LLVM, ~30 MB) never comes in; if that can't make the
window (a laptop's desktop on its other GPU) tape starts again with every vendor. The drawing
program is kept compiled in `~/.cache/tape/gl-program.bin`, so from the second start on the
driver's shader compiler (~33 MB) never wakes. And libmpv, with the ~70 libraries it brings, is
let go when the player closes, and loaded again for the next video.

## Use

```
tape                  the list (same as tape list)
tape window           the list in a window, with the player
tape add LINK...      add YouTube links
tape download N       download video N; Ctrl-C stops it, running it again carries on
                      (--half or --full for this download only)
tape speed [full|half]
tape group [none|channel|date]
tape watched N        move N to Watched; its file is deleted 14 days later
tape unwatched N      move N back to To watch
tape path N           where N's file is: mpv "$(tape path N)"
tape fetch            ask YouTube again for details that are missing
tape clean            delete what the 14-day rule says is due
```

N is the number `tape list` shows, or a link, or a video id.

## Needs

- Linux.
- [Zig](https://ziglang.org) 0.17.1 to build.
- Zig fetches the pinned version of [zui](https://github.com/fakelozic/zui) on the first build.
  Tape shares this UI toolkit with lull.
- yt-dlp, recent (YouTube changes often): `uv tool install 'yt-dlp[default]'`. tape looks for it
  in `$TAPE_YTDLP`, then `~/.local/bin/yt-dlp`, then `PATH`.
- Node.js, which yt-dlp uses for YouTube's JavaScript check: `$TAPE_NODE`, `PATH`, or mise's
  `node/latest`.
- ffmpeg, which yt-dlp uses to join picture and sound.
- For the window: Wayland, and a GPU with EGL and GLES 3. To play videos in it, libmpv:
  `sudo dnf install mpv-libs` (Fedora). Without it the window still works and says what to
  install when you press Play. Everything graphical is loaded when the window opens, so the
  commands need none of it.

## Build and test

```
zig build -Doptimize=ReleaseSafe     # zig-out/bin/tape
scripts/check.sh                     # formatting, unit tests, release build, program tests
scripts/check.sh --slow              # also the 3-minute stalled-download test
scripts/real.sh                      # one real download from YouTube (network, under 1 MB)
scripts/window-e2e.sh                # the window and the player, on invisible private servers
scripts/install.sh                   # build, then install for this user (--uninstall removes)
```

`scripts/install.sh` puts the program in `~/.local/bin/tape`, the app-menu entry in
`~/.local/share/applications/tape.desktop` and the icon in `~/.local/share/icons`. No sudo.

The window tests (`tests/window/`) run `tape window` in a sandbox (bubblewrap) with its own
headless Mutter, D-Bus and PipeWire, so nothing shows on your screen and nothing reaches your
files. They click and type through Mutter's remote-desktop interface and check what is drawn:
the list (135 checks: downloading, stopping, changing the speed mid-download, paste, undo, menus,
grouping, scrolling, a links file edited outside, asking systemd for a unit, words centred in their
buttons), the keyboard on a Russian layout (8 checks: shortcuts by the key's Latin letter, typing,
key repeat) and the player (101 checks, on a generated 30-second clip with chapters, a sponsor part
and subtitles: resume, seek, pause, speed, volume kept across videos and restarts, subtitles, fullscreen,
t after a drag, the end moving it to Watched, closing while playing). Then the
buttons of both (30 checks, run on KWin too when it and a GPU are there): the light fading in and
out, a held button showing it is held, dragging off one and back on, letting go somewhere else, Tab
and Escape, and no frames drawn once nothing moves. tape paints its buttons itself, but how they
react, their shades and their timing are zui's (`src/gui/controls.zig`). Last, on KWin only, t (84
checks): real drags of the window's edges after it, wide, portrait and sideways-filmed videos, the
smallest window, fullscreen, maximized, snapped, other scales, and the size the list gets back.

Some checks need the GPU, so they are run by hand
(`TAPE_GPU=1 TAPE_MEDIA=~/Videos/tape scripts/window-sandbox.sh OUT /usr/bin/python3 ...`):
`tests/window/buttons_pace.py` counts the frames and CPU a button's fade costs (`TAPE_HZ=144`: the
private Mutter's refresh rate; a headless KWin is always 60 Hz),
`tests/window/measure.py VIDEO_ID` measures CPU and memory (`SMAPS=1`: where, mapping by
mapping), `tests/window/stress.py VIDEO_ID` puts 2000 videos in the list, plays the video 30 times,
hammers the player's keys and edits the list from outside meanwhile (about 15 minutes),
`tests/window/fps.py VIDEO_ID` counts the frames drawn while idle, scrolling and playing, and
`tests/window/decoders.py VIDEO_ID SECONDS` plays the video with each of mpv's decoders and
compares the picture with ffmpeg's own (it found the damaged picture fixed by `fbo-format`).
For looking into playback problems, `tape window` also reads `TAPE_HWDEC` (mpv's `--hwdec`),
`TAPE_MPV_OPTS` (more mpv options, `name=value` separated by spaces) and `TAPE_MPV_LOG` (how
much of mpv's own messages go into tape's log, e.g. `v`).

The program tests (`tests/program.py`) run the binary against a fake yt-dlp
(`tests/fake_ytdlp.py`) in private home folders: adding links in every form, a broken links
file, progress in a terminal and in a pipe, Ctrl-C and carrying on, one download at a time,
refusals (unavailable, live, no space), a full disk, yt-dlp missing, the network down, the
14-day rules, damaged records, titles that try to drive the terminal, Hindi and Chinese titles
at different terminal widths, ordering and grouping, and more.

## Files

| What | Where |
|---|---|
| Your links | `~/.config/tape/links.jsonc` |
| What tape knows about each video | `~/.local/state/tape/state.json` |
| Logs (7 days) | `~/.local/state/tape/logs/` |
| Downloads | `~/Videos/tape/` (or your Videos folder from `user-dirs.dirs`) |
