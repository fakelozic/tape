# tape, for AI helpers and new people

**This repo is one app:** a video player. It uses [zui](https://github.com/fakelozic/zui) and runs on any Linux desktop with Wayland. It isn't
a part of RyOS, on purpose.

## How everything hangs together

Each layer stands on the ones above it in this table, and knows nothing of those below.

| Layer | Where | What it is | What never goes in |
|---|---|---|---|
| **Building blocks** | [zui](https://github.com/fakelozic/zui) | A UI library in Zig for any app on any Linux desktop: windows, drawing, letters, input, motion, buttons and lists. Like Lego: small, tested, and nothing in it says what you have to build | A desktop, a window program, a shell, a style, anything that knows RyOS by name |
| **Window program** (compositor) | [ryokenstein](https://github.com/fakelozic/ryokenstein), folder `ryo-cage` | Puts windows on the screen, and hears mouse and keys. Beside it in `ryo-cage/parts` small programs with one job each, such as sound | How things look |
| **Shell and style** | [ryokenstein](https://github.com/fakelozic/ryokenstein), folder `ryo-style` | What a person sees of the desktop: panel, dock, launcher, messages, Settings, lock screen. **Glow** is the first style; others can take its place later. The colours our apps share are in `ryo-style/look` | Machinery: that is ryo-cage's |
| **Apps** | [ryos](https://github.com/fakelozic/ryos), folder `apps`; [tape](https://github.com/fakelozic/tape) | Files, text editor, terminal, clock and others, each built with zui. They run on other desktops too | Parts that other apps need as well: those belong in zui |
| **The OS** | [ryos](https://github.com/fakelozic/ryos) | RyOS: Linux underneath, the window program, the shell, the apps, icons and sounds, and how all of it is installed and updated | Code that belongs to one layer above |

Beside them: [protoclay](https://github.com/fakelozic/protoclay) is for building prototypes on zui, [zui-roid](https://github.com/fakelozic/zui-roid) shows zui on Android, and
[zroid-tools](https://github.com/fakelozic/zroid-tools) has the Android apps.

### Where does a wish go?

| It is about | It goes to |
|---|---|
| something any app on any Linux could use | zui |
| windows, workspaces, screens, keys of the desktop | ryokenstein, `ryo-cage` |
| panel, dock, Settings, lock screen, colours, how the desktop looks | ryokenstein, `ryo-style` |
| one app | that app |
| installing, updating, rolling back, which packages come with it | ryos, `os` |

What is still wished for RyOS, its desktop and its apps is in [LIST.md](https://github.com/fakelozic/ryokenstein/blob/main/LIST.md). If a wish needs two layers,
split it: zui gets the block, the desktop or the app the rest. Example: pasting with the middle mouse button is in zui, and
the switch to turn it off is in Settings.

This map is the same in every one of these repos. Change it in all of them.
