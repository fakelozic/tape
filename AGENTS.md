# tape, for AI helpers and new people

**This repo is one app:** a video player. It uses [zui](https://github.com/fakelozic/zui) and runs on any Linux desktop with Wayland. It isn't
a part of RyOS, on purpose.

## How we work

These hold for every change in zui, ryokenstein, ryos and tape, without anyone having to say them again. Who can't keep one
says so, and why. They are the same in these four: change them in all.

**Think like a scientist and build like an engineer.** A scientist says what they expect, tries to prove it wrong, and believes the result. An engineer knows
what a part must carry, what it costs, and how it breaks, before building on it. Be thorough: read the whole of what you change and who uses it, and
think it through to the end before the first line.

1. **Find the cause.** With a fault, or something slow: write down the way it goes, step by step, measure each step, and find the one that
   differs from when it goes well. Say the cause in one sentence that explains everything seen. Only then change something. What only hides a fault
   doesn't mend it. Mend it in the layer where it starts, so everything above gets it too.
2. **Think from the ground up.** Begin with what has to happen and what today's computers can do. "It is usually done so", "GTK does it" and
   what an AI remembers are no reasons. Read today's documentation, then try it. Today's computer has many cores, a screen with 120 pictures a second
   or more, and memory that is slow beside its processor.
   The language is no given either. We write Zig, and C, Rust or a new one is fine where it does a job better. Measure it against the Zig
   we have, count what it adds to building and keeping it up, and ask whoever decides before it goes in.
3. **Carry nothing old.** The oldest Linux is 7.0. Computers are x86-64, and Intel and AMD count the same, processors and graphics cards alike, and NVIDIA's cards
   with them. We build for 2020 and newer (Intel's 10th generation); the oldest that has to work is from 2017 (Intel's 8th, and AMD's of that age).
   ARM computers come later, perhaps RISC-V too: no work for them yet. Nothing is written, kept or made slower for what is older. When a decision changes,
   what was there because of the old one goes too, the way rule 4 says. Nothing in the code is sacred: rewriting and deleting are allowed. Only a
   person's own files and settings are never lost.
4. **Take away before you add, and never silently.** Ask first what can go. One way to do a thing, one place where it is decided, one check where
   something comes in. Each part has one job, and is connected where it should be and nowhere else. Words too: before one text goes into several files or
   repos, ask for each of them whether it belongs there. **No number is written in passing:** a size, a place, a colour or a time
   comes from the layout, the theme or the font, or is an option with a default. One that has to be fixed gets a name, and its reason beside it. What goes needs a reason and proof: who used it,
   what is better without it in numbers (speed, memory, size, lines), and the tests that show nothing else was lost. **Something a person can
   notice, or that was agreed on, goes only after whoever decides was told: what goes, why, and what takes its place.** Without an answer it stays.
   Every removal is named in the message of its commit, and in the changelog where there is one.
5. **Test it before you say it works.** A test for a fault fails without the change. Test the parts joined together, in a real window in the sandbox, and not
   only that a function given x returns y. Test the bad cases too: too much, too little, broken, slow, gone in the middle.
6. **Numbers decide, not opinions.** Write down what has to get better, and what must not get worse, before you measure. Before and after take turns in
   the same run, on a computer in use. Look at speed, memory and processor time: faster but heavier isn't finished. Tell the usual value, the one that
   95 of 100 stay under, and the worst, with the unit and whether lower or higher is better. What didn't get better comes out again.
7. **Say what is true, and so that it is understood.** What was measured, what was only read, and what was not checked; "tested on Intel and NVIDIA only" is such a
   sentence. Check the work of a helper or another AI like your own. Write for somebody who is clever and doesn't know this yet: the important thing first, usual
   words, one example or picture, and a new word explained where it first comes.

Done means: the cause is known, it is tested joined together, the numbers are there, what became useless is gone and was named, and the notes say what is true now.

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
