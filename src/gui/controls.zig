//! Tape's buttons, on zui's: what hover, press and letting go do, and when, is zui's button
//! (`zui.ui.feel`), and so is how its colours mix (`zui.ui.button.shade`). The colours and the
//! shapes are tape's own, drawn by its OpenGL painter over the list or the video (ui.zig,
//! player.zig), which also find what the pointer is on.
//!
//! A press shows on the next frame and only its release fades; a hover fades both ways; while
//! one button is held no other lights up, and dragged off, the held one shows at rest.
//!
//! Not zui's here: keyboard focus. Tab, Space and the arrows are tape's shortcuts.

const std = @import("std");
const zui = @import("zui");
const gfx = @import("gfx.zig");
const palette = @import("palette.zig");
const Palette = palette.Palette;

const feel = zui.ui.feel;
const button = zui.ui.button;

pub const Holds = feel.Holds;
pub const Reaction = feel.Reaction;
pub const Shown = feel.Shown;
/// A button's fill at rest, hovered and held, and its words or icon.
pub const Colors = zui.ui.theme.ButtonColors;

/// zui's own times: hover in 90 ms and out 160 ms, release 140 ms.
pub const timing: feel.Timing = .of(&zui.ui.Theme.dark, true);

/// How much smaller a held round button is.
const sink: f32 = 0.06;

// ---------------------------------------------------------------------------------------------
// Colours.

const Color = gfx.Color;
const none: zui.draw.Color = .transparent;

/// The colours of every kind of button in the list, made from the palette.
pub const Sets = struct {
    /// A sign in a bar: nothing behind it until the pointer comes.
    plain: Colors,
    /// The same while what it opens is open, and the way of showing that is chosen.
    open: Colors,
    /// A button with words, or a round one.
    button: Colors,
    /// A button that stays on: one has to see from afar that it is.
    lit: Colors,
    /// Play: the one to press.
    play: Colors,
    /// A place in the list at the left, a line of a menu, a video's row.
    row: Colors,
    /// The place that shows.
    chosen: Colors,
    /// One of a few choices beside each other: the others, and the chosen one.
    segment: Colors,
    picked: Colors,
    /// Undo in a message.
    link: Colors,
    /// Deleting for good.
    danger: Colors,

    pub fn of(p: *const Palette) Sets {
        const fade = p.fade.toZui();
        const btn = p.btn.toZui();
        const on = p.on.toZui();
        const ink = p.ink.toZui();
        const hot = p.hot.toZui();
        const sel = p.sel.toZui();
        return .{
            .plain = .{ .fill = none, .hover = fade, .pressed = btn, .text = p.txt.toZui() },
            .open = .{ .fill = btn, .hover = btn, .pressed = on, .text = ink },
            .button = .{ .fill = btn, .hover = on, .pressed = btn, .text = ink },
            .lit = .{ .fill = hot, .hover = hot.mix(ink, 0.1), .pressed = hot.mix(ink, 0.18), .text = p.hot_ink.toZui() },
            .play = .{ .fill = sel, .hover = hot, .pressed = hot.mix(ink, 0.14), .text = hot },
            .row = .{ .fill = none, .hover = fade, .pressed = fade, .text = p.txt.toZui() },
            .chosen = .{ .fill = sel, .hover = sel, .pressed = sel, .text = ink },
            .segment = .{ .fill = none, .hover = fade, .pressed = btn, .text = p.sub.toZui() },
            .picked = .{ .fill = on, .hover = on, .pressed = on, .text = ink },
            .link = .{ .fill = none, .hover = fade, .pressed = btn, .text = hot },
            .danger = .{ .fill = palette.danger.toZui(), .hover = palette.danger.mix(.white(1), 0.12).toZui(), .pressed = palette.danger.mix(.hex(0), 0.12).toZui(), .text = palette.danger_ink.toZui() },
        };
    }
};

fn white(a: f32) zui.draw.Color {
    return Color.white(a).toZui();
}

/// The player's buttons, on glass over the film.
pub const player: Colors = .{ .fill = none, .hover = white(0.10), .pressed = white(0.16), .text = palette.film.text.toZui() };
/// One of them while what it opens is open.
pub const player_open: Colors = .{ .fill = white(0.15), .hover = white(0.18), .pressed = white(0.22), .text = palette.film.text.toZui() };

/// What to draw: zui's `Look` in the painter's colours.
pub const Look = struct {
    fill: gfx.Color,
    text: gfx.Color,
    /// Its size: 1, and a little less while held.
    scale: f32,
};

/// How a button of these colours looks, as far hovered and pressed as `shown` says.
pub fn look(c: Colors, shown: Shown) Look {
    const l = button.shade(c, shown);
    return .{ .fill = .from(l.fill), .text = .from(l.text), .scale = 1 - sink * shown.press };
}

// ---------------------------------------------------------------------------------------------
// State.

/// The controls of one screen that aren't at rest: a list of thousands keeps the two or three
/// being touched. An id never 0, as a hit's.
pub const Controls = struct {
    gpa: std.mem.Allocator,
    live: std.ArrayList(Live) = .empty,
    frame: u64 = 0,
    now: u64 = 0,
    /// One is still fading: draw again when the compositor is ready.
    moving: bool = false,

    const Live = struct { id: u64, seen: u64, feel: feel.Feel = .{} };

    pub fn deinit(self: *Controls) void {
        self.live.deinit(self.gpa);
    }

    /// Starts a frame at `now`, its one clock reading.
    pub fn begin(self: *Controls, now: u64) void {
        self.frame += 1;
        self.now = now;
        self.moving = false;
    }

    /// How the control `id` shows in this frame, given what is being done to it.
    pub fn react(self: *Controls, id: u64, r: Reaction) Shown {
        const it = for (self.live.items) |*l| {
            if (l.id == id) break l;
        } else blk: {
            if (!r.hovered and !r.held) return .{};
            // No memory for it: there at once instead of fading.
            self.live.append(self.gpa, .{ .id = id, .seen = self.frame }) catch
                return .{ .hover = if (r.hovered) 1 else 0, .press = if (r.held) 1 else 0 };
            break :blk &self.live.items[self.live.items.len - 1];
        };
        it.seen = self.frame;
        it.feel.update(r, timing, self.now);
        if (it.feel.moving(self.now)) self.moving = true;
        return it.feel.shown(self.now);
    }

    /// Ends the frame: forgets what is at rest again, and what wasn't drawn (it starts afresh).
    pub fn end(self: *Controls) void {
        var i: usize = 0;
        while (i < self.live.items.len) {
            const l = &self.live.items[i];
            if (l.seen != self.frame or l.feel.resting(self.now)) _ = self.live.swapRemove(i) else i += 1;
        }
    }

    /// Everything at rest from the next frame on: another screen took its place.
    pub fn reset(self: *Controls) void {
        self.live.clearRetainingCapacity();
    }
};

// ---------------------------------------------------------------------------------------------

const ms = std.time.ns_per_ms;

/// One frame of buttons 1 and 2, as a screen does it.
fn step(c: *Controls, holds: Holds, now: u64) [2]Shown {
    c.begin(now);
    defer c.end();
    return .{ c.react(1, holds.on(1, true)), c.react(2, holds.on(2, true)) };
}

test "only what is touched is kept, and frames stop once it has settled" {
    const t = std.testing;
    var c: Controls = .{ .gpa = t.allocator };
    defer c.deinit();
    _ = step(&c, .{}, 1000 * ms);
    try t.expectEqual(@as(usize, 0), c.live.items.len);
    try t.expect(!c.moving);

    _ = step(&c, .{ .hot = 1 }, 1010 * ms);
    try t.expect(c.moving);
    const there = step(&c, .{ .hot = 1 }, 1100 * ms);
    try t.expectEqual(Shown{ .hover = 1 }, there[0]);
    try t.expectEqual(Shown{}, there[1]);
    try t.expect(!c.moving); // hovered and still: asleep
    try t.expectEqual(@as(usize, 1), c.live.items.len);

    // On to the other: one goes as the other comes, then only the hovered one is kept.
    _ = step(&c, .{ .hot = 2 }, 1200 * ms);
    const between = step(&c, .{ .hot = 2 }, 1245 * ms);
    try t.expect(between[0].hover > 0 and between[0].hover < 1 and between[1].hover > 0 and between[1].hover < 1);
    _ = step(&c, .{ .hot = 2 }, 1360 * ms);
    try t.expect(!c.moving);
    try t.expectEqual(@as(usize, 1), c.live.items.len);
    try t.expectEqual(@as(u64, 2), c.live.items[0].id);
}

test "a held button sinks at once and comes back over zui's release" {
    const t = std.testing;
    var c: Controls = .{ .gpa = t.allocator };
    defer c.deinit();
    const down = step(&c, .{ .hot = 1, .active = 1 }, 1000 * ms)[0];
    try t.expectEqual(@as(f32, 1), down.press);
    try t.expectApproxEqAbs(@as(f32, 0.94), look(player, down).scale, 0.0001);
    _ = step(&c, .{ .hot = 1 }, 1100 * ms);
    const going = look(player, step(&c, .{ .hot = 1 }, 1100 * ms + timing.release / 2)[0]).scale;
    try t.expect(going > 0.94 and going < 1);
    const up = step(&c, .{ .hot = 1 }, 1100 * ms + timing.release)[0];
    try t.expectEqual(@as(f32, 1), look(player, up).scale);
    try t.expect(!c.moving);
}

test "a button that went away starts afresh when it is back" {
    const t = std.testing;
    var c: Controls = .{ .gpa = t.allocator };
    defer c.deinit();
    _ = step(&c, .{ .hot = 1 }, 1000 * ms);
    _ = step(&c, .{ .hot = 1 }, 2000 * ms);
    c.begin(2010 * ms); // a frame without it
    c.end();
    try t.expectEqual(@as(usize, 0), c.live.items.len);
    try t.expectEqual(@as(f32, 0), step(&c, .{ .hot = 1 }, 2020 * ms)[0].hover);
}

test "without memory a button still shows its state" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var c: Controls = .{ .gpa = failing.allocator() };
    defer c.deinit();
    c.begin(1);
    try t.expectEqual(Shown{ .hover = 1, .press = 1 }, c.react(1, .{ .hovered = true, .held = true }));
    try t.expect(!c.moving);
}

test "every button's words and sign stay legible in each state (3:1, WCAG 1.4.11)" {
    const over = zui.ui.theme.over;
    const contrast = zui.ui.theme.contrast;
    for ([_]bool{ true, false }) |dark| for ([_]zui.dbus.look.Look{ .{ .dark = dark }, zui.dbus.look.sample(dark) }) |desk| {
        const p: Palette = .of(desk);
        const sets: Sets = .of(&p);
        for ([_]Color{ p.bg, p.rail, p.pop }) |ground| inline for (@typeInfo(Sets).@"struct".field_names) |name| {
            const c: Colors = @field(sets, name);
            // Play turns over: what is on it takes the other colour as the fill comes in (`ui.zig`).
            const lit = if (comptime std.mem.eql(u8, name, "play")) p.hot_ink.toZui() else c.text;
            try std.testing.expect(contrast(c.text, over(c.fill, ground.toZui())) >= 3);
            for ([_]zui.draw.Color{ c.hover, c.pressed }) |fill| try std.testing.expect(contrast(lit, over(fill, ground.toZui())) >= 3);
        };
    };
    for ([_]Colors{ player, player_open }) |c| for ([_]zui.draw.Color{ c.fill, c.hover, c.pressed }) |fill| {
        try std.testing.expect(contrast(c.text, over(fill, .hex(0x15191b))) >= 4.5);
    };
}

test "a button that stays on is told from one that is off at a glance (3:1, WCAG 1.4.11)" {
    const over = zui.ui.theme.over;
    for ([_]bool{ true, false }) |dark| for ([_]zui.dbus.look.Look{ .{ .dark = dark }, zui.dbus.look.sample(dark) }) |desk| {
        const p: Palette = .of(desk);
        const sets: Sets = .of(&p);
        const ground = p.bg.toZui();
        try std.testing.expect(zui.ui.theme.contrast(over(sets.lit.fill, ground), over(sets.button.fill, ground)) >= 3);
    };
}
