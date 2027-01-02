//! The colours of the list, for a dark desktop or a light one. Greys and the one colour that marks what is chosen are
//! what all our apps share (`zui.draw.glow`): on RyOS its own, chosen in Settings, and a soft blue on any other desktop.
//! What the list has beyond them is made here. The player lies over the film and keeps one set for both (`film`).

const std = @import("std");
const zui = @import("zui");
const Color = @import("gfx.zig").Color;
const glow = zui.draw.glow;
const Look = zui.dbus.look.Look;

pub const Palette = struct {
    dark: bool,
    /// The window, and the list of places at its left.
    bg: Color,
    rail: Color,
    /// Titles and names, text, what explains, and the quietest that is still read.
    ink: Color,
    txt: Color,
    sub: Color,
    dim: Color,
    line: Color,
    /// A picture that isn't there yet; menus and questions.
    flat: Color,
    pop: Color,
    /// Under the pointer, and a button: at rest and under the pointer.
    fade: Color,
    btn: Color,
    on: Color,
    /// The rest of a bar.
    track: Color,
    /// Round the window and round a menu.
    edge: Color,
    /// What is chosen, the letters on it, and what lies behind it.
    hot: Color,
    hot_ink: Color,
    sel: Color,
    /// What is chosen, over a film: bright, as it is always dark there.
    film_hot: Color,
    /// Words about something that went wrong.
    warn: Color,

    pub fn of(look: Look) Palette {
        const dark = look.dark;
        const own = if (look.colors) |o| glow.Accent.from(o) else glow.softBlue(dark);
        const c = glow.with(dark, own);
        const over: u24 = if (dark) 0xffffff else 0x14181a;
        return .{
            .dark = dark,
            .bg = .from(c.bg),
            .rail = .hex(if (dark) 0x1d2123 else 0xe9eced),
            .ink = .from(c.ink),
            .txt = .from(c.txt),
            .sub = .from(c.sub),
            .dim = .from(c.dim),
            .line = .from(c.hair),
            .flat = .from(c.flat),
            .pop = .from(c.pop),
            .fade = .from(c.fade),
            .btn = .rgba(over, if (dark) 0.094 else 0.086),
            .on = .rgba(over, if (dark) 0.15 else 0.14),
            .track = .from(c.track),
            .edge = .rgba(over, if (dark) 0.13 else 0.15),
            .hot = .from(c.hot),
            .hot_ink = .from(c.hot_ink),
            .sel = Color.from(c.hot).alpha(0.11),
            .film_hot = .hex(if (dark) own.hot else own.blue),
            .warn = .hex(if (dark) 0xeba673 else 0x8f4410),
        };
    }
};

/// Deleting for good: one orange, dark or light, and the letters on it.
pub const danger: Color = .hex(0xff9f43);
pub const danger_ink: Color = .hex(0x2b1700);

/// Over the film, whatever the desktop looks like: there it is always dark.
pub const film = struct {
    pub const text: Color = .hex(0xf3f5f6);
    pub const dim: Color = .hex(0xd3d8db);
    pub const glass: Color = .rgba(0x15191b, 0.77);
    /// The panel at the bottom lets more of the film through; the speed's slider less than that, as its numbers are small.
    pub const panel: Color = .rgba(0x17191a, 0.5);
    pub const slider: Color = .rgba(0x17191a, 0.62);
    /// Where nothing is blurred behind it.
    pub const glass_solid: Color = .rgba(0x15191b, 0.97);
    pub const edge: Color = .white(0.11);
    pub const track: Color = .white(0.22);
    pub const sponsor: Color = .rgba(0xd68c6e, 0.45);
    pub const warn: Color = .hex(0xeba673);
};

test "every word can be read on what it lies on, dark and light, on RyOS and elsewhere" {
    const contrast = zui.ui.theme.contrast;
    const over = zui.ui.theme.over;
    for ([_]bool{ true, false }) |dark| for ([_]Look{ .{ .dark = dark }, zui.dbus.look.sample(dark) }) |look| {
        const p: Palette = .of(look);
        for ([_]Color{ p.bg, p.rail, p.pop }) |ground| {
            const g = ground.toZui();
            // WCAG: 4.5 to 1 for text, and behind it may lie the light of the pointer or of what is chosen.
            for ([_]Color{ p.ink, p.txt, p.sub, p.warn }) |words| {
                try std.testing.expect(contrast(words.toZui(), over(p.fade.toZui(), g)) >= 4.5);
            }
            try std.testing.expect(contrast(p.ink.toZui(), over(p.sel.toZui(), g)) >= 4.5);
            try std.testing.expect(contrast(p.ink.toZui(), over(p.on.toZui(), g)) >= 4.5);
            // Symbols and the quietest words: 3 to 1 and a little more.
            try std.testing.expect(contrast(p.dim.toZui(), g) >= 4);
            try std.testing.expect(contrast(p.hot.toZui(), over(p.sel.toZui(), g)) >= 4);
        }
        try std.testing.expect(contrast(p.hot_ink.toZui(), p.hot.toZui()) >= 4.5);
        try std.testing.expect(contrast(p.film_hot.toZui(), film.glass_solid.toZui()) >= 4.5);
    };
    try std.testing.expect(contrast(danger_ink.toZui(), danger.toZui()) >= 4.5);
}
