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
const theme = @import("ui.zig").theme;

const feel = zui.ui.feel;
const button = zui.ui.button;

pub const Holds = feel.Holds;
pub const Reaction = feel.Reaction;
pub const Shown = feel.Shown;
/// A button's fill at rest, hovered and held, its words or icon, and its edge.
pub const Colors = zui.ui.theme.ButtonColors;

/// zui's own times: hover in 90 ms and out 160 ms, release 140 ms.
pub const timing: feel.Timing = .of(&zui.ui.Theme.dark, true);

/// How much smaller a held round button is.
const sink: f32 = 0.06;

// ---------------------------------------------------------------------------------------------
// Colours.

const text = toZui(theme.text);
const dim = toZui(theme.dim);
const accent = toZui(theme.accent);
const ink = toZui(theme.ink);
const line = toZui(theme.line);
const accent_hot = toZui(theme.accent_hot);
const accent_held = accent.mix(ink, 0.14);
const none: zui.draw.Color = .transparent;

pub const colors = struct {
    /// The round buttons of the rows and the dock.
    pub const normal: Colors = .{ .fill = white(0.06), .hover = white(0.12), .pressed = white(0.18), .text = text, .border = line };
    /// The one to press: Play, the tab that shows, full speed.
    pub const primary: Colors = .{ .fill = accent, .hover = accent_hot, .pressed = accent_held, .text = ink };
    /// ⋯: its circle only on hover.
    pub const plain: Colors = .{ .fill = none, .hover = white(0.08), .pressed = white(0.14), .text = text };
    /// Half speed: the accent, outlined.
    pub const half: Colors = .{ .fill = tint(0.16), .hover = tint(0.22), .pressed = tint(0.30), .text = accent, .border = tint(0.45) };
    /// The gear while its options are open.
    pub const open: Colors = .{ .fill = white(0.12), .hover = white(0.16), .pressed = white(0.22), .text = text };
    /// × in the search box.
    pub const clear: Colors = .{ .fill = white(0.05), .hover = white(0.13), .pressed = white(0.19), .text = dim };
    /// A line of the row menu.
    pub const menu: Colors = .{ .fill = none, .hover = accent, .pressed = accent_held, .text = text };
    /// A line of the options that does something.
    pub const setting: Colors = .{ .fill = none, .hover = white(0.05), .pressed = white(0.09), .text = text };
    /// One that only shows something.
    pub const still: Colors = .{ .fill = none, .hover = white(0.05), .pressed = white(0.05), .text = text };
    /// None · Channel · Date: the ones not chosen.
    pub const segment: Colors = .{ .fill = none, .hover = white(0.06), .pressed = white(0.12), .text = dim };
    /// A row of the list: lit under the pointer, not a button.
    pub const row: Colors = .{ .fill = none, .hover = white(0.045), .pressed = white(0.045), .text = text };
    /// The player's buttons, on glass over the video.
    pub const player: Colors = .{ .fill = none, .hover = white(0.10), .pressed = white(0.16), .text = text };
    /// The player's speed while its slider is open.
    pub const player_open: Colors = .{ .fill = white(0.10), .hover = white(0.14), .pressed = white(0.20), .text = text };
};

fn white(a: f32) zui.draw.Color {
    return .{ .r = 1, .g = 1, .b = 1, .a = a };
}

fn tint(a: f32) zui.draw.Color {
    return accent.withAlpha(a);
}

fn toZui(c: gfx.Color) zui.draw.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

/// What to draw: zui's `Look` in the painter's colours.
pub const Look = struct {
    fill: gfx.Color,
    text: gfx.Color,
    border: gfx.Color,
    /// Its size: 1, and a little less while held.
    scale: f32,

    pub fn bordered(l: Look) bool {
        return l.border.a > 0;
    }
};

/// How a button of these colours looks, as far hovered and pressed as `shown` says.
pub fn look(c: Colors, shown: Shown) Look {
    const l = button.shade(c, shown);
    return .{ .fill = fromZui(l.fill), .text = fromZui(l.text), .border = fromZui(l.border), .scale = 1 - sink * shown.press };
}

fn fromZui(c: zui.draw.Color) gfx.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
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
    try t.expectApproxEqAbs(@as(f32, 0.94), look(colors.normal, down).scale, 0.0001);
    _ = step(&c, .{ .hot = 1 }, 1100 * ms);
    const going = look(colors.normal, step(&c, .{ .hot = 1 }, 1100 * ms + timing.release / 2)[0]).scale;
    try t.expect(going > 0.94 and going < 1);
    const up = step(&c, .{ .hot = 1 }, 1100 * ms + timing.release)[0];
    try t.expectEqual(@as(f32, 1), look(colors.normal, up).scale);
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

test "every button's words and icon stay legible in each state (3:1, WCAG 1.4.11)" {
    // Over the window's glass and the dock, as solid as without blur.
    const over = zui.ui.theme.over;
    const grounds = [_]zui.draw.Color{ .hex(0x17191a), .hex(0x202223), .hex(0x1e2021) };
    for ([_]Colors{ colors.normal, colors.primary, colors.plain, colors.half, colors.open, colors.clear, colors.setting, colors.segment, colors.player }) |c| {
        for (grounds) |ground| for ([_]zui.draw.Color{ c.fill, c.hover, c.pressed }) |fill| {
            try std.testing.expect(zui.ui.theme.contrast(c.text, over(fill, ground)) >= 3);
        };
    }
    // The menu's words turn to ink as the accent comes in.
    for ([_]zui.draw.Color{ colors.menu.hover, colors.menu.pressed }) |fill| {
        try std.testing.expect(zui.ui.theme.contrast(ink, fill) >= 4.5);
    }
}
