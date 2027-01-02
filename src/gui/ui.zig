//! The list screen, as approved in the drawing of 2026-12-27: a title bar with the app's own buttons, a list of
//! places at the left (Watch later, Downloaded, Watched, Trash), the videos as rows or as cards, and a footer.
//!
//! Immediate mode: every frame the app hands over what to show (`Screen`), this draws it and
//! notes where each button is; input then finds the button under the pointer and returns its
//! `Action`. Hover, press, scroll and fades are the only state kept here. How a button behaves
//! and fades is zui's (controls.zig); the colours are made from the desktop's look (palette.zig).

const std = @import("std");
const zui = @import("zui");
const Anim = zui.ui.anim.Anim;
const controls_mod = @import("controls.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const icons = @import("icons.zig");
const palette = @import("palette.zig");
const order = @import("../order.zig");
const library = @import("../library.zig");
const youtube = @import("../youtube.zig");

const Rect = gfx.Rect;
const Color = gfx.Color;
const Icon = icons.Icon;
const Style = fonts_mod.Style;
const Palette = palette.Palette;
const View = library.View;

// ---------------------------------------------------------------------------------------------
// Sizes.

const name_style: Style = .{ .size = 14, .weight = .semibold };
const title_style: Style = .{ .size = 14, .weight = .semibold };
const about_style: Style = .{ .size = 13 };
const note_style: Style = .{ .size = 13, .italic = true };
const heading_style: Style = .{ .size = 13, .weight = .semibold };
const body_style: Style = .{ .size = 14 };
const button_style: Style = .{ .size = 13, .weight = .semibold };
const small_style: Style = .{ .size = 12, .tabular = true };
const big_style: Style = .{ .size = 18, .weight = .semibold };

/// Buttons, menu lines and whatever else is lit; pictures; cards; menus (`gfx.exponent` is how they curve).
const r_button: f32 = 5;
const r_picture: f32 = 7;
const r_card: f32 = 9;
const r_menu: f32 = 11;

const foot_h: f32 = 42;
/// The list of places: with names, and only its signs in a narrow window.
const side_w: f32 = 192;
const signs_w: f32 = 48;
const wide_enough: f32 = 600;
/// A picture in a row, 16 to 9.
pub const row_picture = [2]f32{ 112, 63 };
const row_h: f32 = row_picture[1] + 16;
/// Two lines under a card's picture.
const card_words: f32 = 46;

/// Words centred in a box: see fonts.centredBaseline.
const centred = fonts_mod.centredBaseline;

// ---------------------------------------------------------------------------------------------
// What the app shows.

/// The places a video can be in.
pub const Tab = enum {
    later,
    downloaded,
    watched,
    trash,

    pub fn name(t: Tab) []const u8 {
        return switch (t) {
            .later => "Watch later",
            .downloaded => "Downloaded",
            .watched => "Watched",
            .trash => "Trash",
        };
    }

    fn icon(t: Tab) Icon {
        return switch (t) {
            .later => .later,
            .downloaded => .down,
            .watched => .eye,
            .trash => .trash,
        };
    }
};

pub const Action = union(enum) {
    download: youtube.Id,
    stop: youtube.Id,
    play: youtube.Id,
    remove: youtube.Id,
    menu: youtube.Id,
    mark_watched: youtube.Id,
    unwatch: youtube.Id,
    delete_file: youtube.Id,
    open_page: youtube.Id,
    retry: youtube.Id,
    put_back: youtube.Id,
    forget: youtube.Id,
    paste,
    go: Tab,
    view: View,
    toggle_side,
    toggle_search,
    /// Watch later: only what is downloaded, or all of it.
    toggle_here,
    /// A press on the words of the search: where, from the left of the window.
    point_search: f32,
    update_ytdlp,
    speed: library.Speed,
    toggle_settings,
    group: order.Group,
    open_videos,
    open_links,
    /// The question before the trash is emptied, and its two answers.
    ask_empty,
    empty_trash,
    cancel,
    undo,
    window: WindowButton,
};

pub const WindowButton = zui.ui.window_buttons.Button;

/// Where minimize, maximize and close are, as in every app, and the bar they are in.
pub fn windowButtons(w: f32) zui.ui.WindowButtons {
    return .{ .width = w };
}
pub const bar_h: f32 = zui.ui.WindowButtons.bar;

pub const ButtonInk = struct { rest: Color, lit: Color, plate: Color };

/// Draws one of them, `hover` of the way lit.
pub fn drawWindowButton(p: *gfx.Painter, ic: *icons.Cache, fonts: *fonts_mod.Fonts, which: WindowButton, r: Rect, hover: f32, ink: ButtonInk, active: bool, maximized: bool) void {
    if (hover > 0) p.box(r, r_button, .square, ink.plate.alpha(hover));
    const icon: Icon = switch (which) {
        .minimize => .minimize,
        .maximize => if (maximized) .restore else .maximize,
        .close => .shut,
    };
    const rest = if (active) ink.rest else ink.rest.alpha(zui.ui.window_buttons.quiet);
    ic.draw(&fonts.alpha, p, icon, r.x + r.w / 2, r.y + r.h / 2, 16, rest.mix(ink.lit, hover));
}

/// What a video's one button does: a round one with a sign, or one with words.
pub const Button = struct {
    icon: Icon = .play,
    /// Play: in the colour of what is chosen.
    main: bool = false,
    words: []const u8 = "",
    /// A ring round it: how much is here already, and whether more is coming.
    ring: ?struct { part: f32, moving: bool } = null,
    tip: []const u8 = "",
    action: Action,
};

pub const Row = struct {
    id: youtube.Id,
    title: []const u8,
    /// The title isn't known yet: what is in `title` is drawn quieter.
    untitled: bool = false,
    /// The line under the title; in `warn` something is wrong.
    about: []const u8,
    warn: bool = false,
    note: []const u8 = "",
    /// Its details are on the way: the picture's place pulses.
    fetching: bool = false,
    /// The picture's texture, once it is in.
    thumb: u32 = 0,
    /// "3:29", or "2:10 left", on the picture.
    length: []const u8 = "",
    /// Where watching stopped, 0..1: a line in the picture.
    seen: ?f32 = null,
    button: ?Button = null,
    /// A group heading goes above this one.
    heading: ?[]const u8 = null,
    menu: []const MenuItem = &.{},

    fn plays(r: *const Row) bool {
        return if (r.button) |b| b.action == .play else false;
    }
};

pub const MenuItem = struct { icon: Icon, words: []const u8, action: Action, separator_before: bool = false };

pub const Toast = struct {
    words: []const u8,
    undo: bool = false,
    /// Monotonic ns when it went up.
    since: u64,
};

pub const Screen = struct {
    /// What was begun, as cards above all others.
    shelf: []const Row = &.{},
    rows: []const Row,
    /// Above all of it: "3 found".
    words: []const u8 = "",
    tab: Tab,
    /// Watch later shows only what is downloaded.
    here: bool = false,
    /// The title bar's words.
    name: []const u8,
    /// How many there are in each place.
    counts: [std.enums.values(Tab).len]usize = @splat(0),
    /// The search field: null when closed, else what is typed, where the caret is and what is selected.
    search: ?struct { text: []const u8, caret: usize, picked: [2]usize } = null,
    /// When there is nothing to show.
    empty: struct { title: []const u8 = "", words: []const u8 = "" } = .{},
    side: bool = true,
    view: View = .list,
    /// The download that is running: its name, how far, and "4 min left".
    now: ?struct { heading: []const u8, title: []const u8, part: f32, left: []const u8 } = null,
    foot: []const u8 = "",
    speed: library.Speed = .full,
    group: order.Group = .none,
    /// yt-dlp's version, or what is happening to it.
    ytdlp_words: []const u8 = "",
    /// Checking or updating: not pressed again meanwhile.
    ytdlp_busy: bool = false,
    toast: ?Toast = null,
    /// tape draws its frame: round corners, an edge and a shadow (`Window.framed`).
    floating: bool = true,
    /// It is the one in use, and as big as the screen.
    active: bool = true,
    maximized: bool = false,
};

// ---------------------------------------------------------------------------------------------
// State.

const Hit = struct {
    rect: Rect,
    id: u64,
    action: ?Action,
    tip: []const u8 = "",
    /// Round buttons are hit as circles.
    round: bool = false,
    /// Part of a row (its buttons): a right click there is the row's.
    in_row: bool = false,
};

pub const Ui = struct {
    gpa: std.mem.Allocator,
    fonts: *fonts_mod.Fonts,
    icons: icons.Cache,
    pal: Palette,
    sets: controls_mod.Sets,
    /// The app's own sign, for the title bar: a texture.
    sign: u32 = 0,
    hits: std.ArrayList(Hit) = .empty,
    /// Hover and press by id (a hash of what the thing is).
    hot: u64 = 0,
    pressed: u64 = 0,
    pointer: [2]f32 = .{ -1e4, -1e4 },
    /// Logical size of the window.
    w: f32 = 0,
    h: f32 = 0,
    /// How far the list is scrolled: zui's, so it glides as in our other apps, and always by whole pixels of the screen.
    /// All of the list moves by the same then: a line of text never hops a moment after the picture beside it.
    scroll: zui.ui.Scroll = .{ .notch = 66 },
    content_h: f32 = 0,
    list_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The search box's words, as the last frame drew them: from where on the screen, and from which byte.
    search_x: f32 = 0,
    search_from: usize = 0,
    search_scale: f32 = 1,
    /// Dragging the scroll bar: where the drag started.
    dragging_bar: ?struct { pointer_y: f32, scroll: f32 } = null,
    menu_for: ?youtube.Id = null,
    /// Its corner: at the pointer, or under the button, then its right end.
    menu_at: struct { x: f32 = 0, y: f32 = 0, under: bool = false } = .{},
    settings_open: bool = false,
    /// The options' button, for what hangs from it.
    dots: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The question before the trash is emptied shows.
    asking: bool = false,
    /// The buttons' hover and press, between frames.
    controls: controls_mod.Controls,
    /// The scroll bar: brighter while the list scrolls.
    bar: Anim = .at(bar_rest),
    /// Whether the cursor is the hand (over something to press).
    hand: bool = false,
    /// Other fades, by key: current values.
    fades: std.AutoHashMapUnmanaged(u64, f32) = .empty,
    /// Something is still moving: draw again soon.
    animating: bool = false,
    now: u64 = 0,
    last_frame: u64 = 0,
    /// When the pointer came to rest on `hot`, for tooltips.
    hot_since: u64 = 0,
    /// The button whose tooltip is up (so its time isn't waited for again).
    tip_shown: ?u64 = null,
    /// When the last frame asked to be drawn again, without animating till then.
    wake_at: ?u64 = null,
    press_at: ?[2]f32 = null,
    press_on_nothing: bool = false,
    last_click: u64 = 0,
    last_click_at: [2]f32 = .{ 0, 0 },
    row_rects: std.ArrayList(struct { rect: Rect, id: youtube.Id, plays: bool = false }) = .empty,
    /// The videos the last frame drew as cards: those want a bigger picture.
    cards: std.ArrayList(youtube.Id) = .empty,
    /// The row under the pointer, as the last frame drew the rows. A row lights up under the
    /// pointer but isn't a hit, so a move from one row to the next over its words changes no
    /// `hot`: this is what asks for that frame.
    hot_row: ?youtube.Id = null,

    pub fn init(gpa: std.mem.Allocator, fonts: *fonts_mod.Fonts) Ui {
        const pal: Palette = .of(.{});
        return .{ .gpa = gpa, .fonts = fonts, .icons = .{ .gpa = gpa }, .pal = pal, .sets = .of(&pal), .controls = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Ui) void {
        self.hits.deinit(self.gpa);
        self.row_rects.deinit(self.gpa);
        self.cards.deinit(self.gpa);
        self.controls.deinit();
        self.fades.deinit(self.gpa);
        self.icons.entries.deinit(self.gpa);
    }

    /// The desktop looks different now.
    pub fn setLook(self: *Ui, look: zui.dbus.look.Look) void {
        self.pal = .of(look);
        self.sets = .of(&self.pal);
    }

    fn fade(self: *Ui, key: u64, target: f32, ms: f32) f32 {
        const got = self.fades.getOrPut(self.gpa, key) catch return target;
        if (!got.found_existing) {
            got.value_ptr.* = target;
            return target;
        }
        const dt: f32 = @as(f32, @floatFromInt(self.now -| self.last_frame)) / std.time.ns_per_ms;
        const k = 1 - @exp(-@min(dt, 100) / ms);
        var v = got.value_ptr.*;
        v += (target - v) * k;
        if (@abs(target - v) < 0.002) v = target else self.animating = true;
        got.value_ptr.* = v;
        return v;
    }

    /// What the pointer holds now: which hit it is on, and which one it pressed.
    fn holds(self: *const Ui) controls_mod.Holds {
        return .{ .hot = if (self.hot != 0) self.hot else null, .active = if (self.pressed != 0) self.pressed else null };
    }

    /// How far the control `id` shows its hover and press in this frame.
    fn react(self: *Ui, id: u64) controls_mod.Shown {
        return self.controls.react(id, self.holds().on(id, true));
    }

    /// Asks for a frame at `t` (monotonic ns): something changes then without moving before.
    fn wakeAt(self: *Ui, t: u64) void {
        self.wake_at = if (self.wake_at) |w| @min(w, t) else t;
    }

    /// Whether the last frame drew `id`'s row (even in part).
    pub fn shows(self: *const Ui, id: youtube.Id) bool {
        for (self.row_rects.items) |rr| if (std.mem.eql(u8, &rr.id, &id)) return true;
        return false;
    }

    fn hit(self: *Ui, h: Hit) void {
        self.hits.append(self.gpa, h) catch {};
    }

    fn idOf(comptime what: []const u8, extra: []const u8) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, what), extra);
    }

    // -----------------------------------------------------------------------------------------
    // Input.

    pub const Response = struct {
        action: ?Action = null,
        /// A press on nothing that then moved: move the window.
        move_window: bool = false,
        /// A double click on nothing: maximize or restore.
        maximize: bool = false,
        /// The hand over something to press, the arrow elsewhere; null leaves it as it is (a
        /// wheel click or a press doesn't change what is under the pointer, and changing the
        /// cursor for nothing can cost the compositor a frame).
        cursor_pointer: ?bool = null,
        redraw: bool = false,
    };

    fn hitAt(self: *const Ui, x: f32, y: f32) ?*const Hit {
        var i = self.hits.items.len;
        while (i > 0) {
            i -= 1;
            const h = &self.hits.items[i];
            if (!h.rect.contains(x, y)) continue;
            // What scrolled under the title bar can't be pressed there.
            if (h.in_row and !self.list_rect.contains(x, y)) continue;
            if (h.round) {
                const cx = h.rect.x + h.rect.w / 2;
                const cy = h.rect.y + h.rect.h / 2;
                const r = h.rect.w / 2;
                if ((x - cx) * (x - cx) + (y - cy) * (y - cy) > r * r) continue;
            }
            return h;
        }
        return null;
    }

    pub fn motion(self: *Ui, x: f32, y: f32) Response {
        self.pointer = .{ x, y };
        var r: Response = .{};
        if (self.dragging_bar) |d| {
            const view = self.list_rect.h;
            const track = view - 16;
            const thumb = @max(36, track * view / @max(self.content_h, 1));
            const per_px = (self.content_h - view) / @max(1, track - thumb);
            self.scroll.jump(d.scroll + (y - d.pointer_y) * per_px);
            r.redraw = true;
            return r;
        }
        r.redraw = self.rehover(true);
        r.cursor_pointer = self.hand;
        if (self.press_on_nothing) if (self.press_at) |p| {
            if (@abs(x - p[0]) + @abs(y - p[1]) > 4) {
                self.press_on_nothing = false;
                self.press_at = null;
                r.move_window = true;
            }
        };
        return r;
    }

    /// Finds what is under the pointer now: it `moved`, or what was drawn did. True when that is
    /// something else than before.
    fn rehover(self: *Ui, moved: bool) bool {
        // A frame just drawn lit the row under the pointer already: only a move needs another.
        const row = self.rowAt(self.pointer[0], self.pointer[1]);
        const row_moved = moved and !sameRow(row, self.hot_row);
        self.hot_row = row;
        const h = self.hitAt(self.pointer[0], self.pointer[1]);
        self.hand = h != null and h.?.action != null;
        const id = if (h) |hh| hh.id else 0;
        if (id == self.hot) return row_moved;
        self.hot = id;
        // A press put tooltips off until the pointer moves on: what it changed under a still
        // pointer (Download became Stop) doesn't bring one up.
        if (moved or self.hot_since <= self.now) self.hot_since = self.now;
        self.tip_shown = null;
        return true;
    }

    /// The pointer left the window. While a button is held it doesn't (the press keeps it), so
    /// then the compositor took the press (for a drag, say) or the mouse went: its release never
    /// comes, and nothing may stay held.
    pub fn leave(self: *Ui) Response {
        self.pointer = .{ -1e4, -1e4 };
        self.hot = 0;
        self.hot_row = null;
        self.hand = false;
        self.tip_shown = null;
        self.pressed = 0;
        self.dragging_bar = null;
        self.press_at = null;
        self.press_on_nothing = false;
        return .{ .redraw = true };
    }

    pub fn button(self: *Ui, x: f32, y: f32, pressed: bool, right: bool) Response {
        var r: Response = .{ .redraw = true };
        self.pointer = .{ x, y };
        const h = self.hitAt(x, y);
        if (pressed) {
            self.tip_shown = null;
            self.hot_since = self.now +| std.time.ns_per_s * 1000;
            self.press_at = .{ x, y };
            // Right click on a video (anywhere on it, its buttons too): its menu. Not through
            // what lies over them (the options, a menu, a message).
            const over_row = h == null or h.?.in_row;
            if (right and over_row) if (self.rowAt(x, y)) |id| {
                self.menu_for = id;
                self.menu_at = .{ .x = x, .y = y };
                self.settings_open = false;
                self.pressed = 0;
                return r;
            };
            if (h) |hh| {
                self.pressed = if (right) 0 else hh.id;
                self.press_on_nothing = false;
                if (hh.id == search_id and !right) r.action = .{ .point_search = x };
                if (hh.id == bar_id and !right) self.dragging_bar = .{ .pointer_y = y, .scroll = self.scroll.offset };
            } else {
                self.pressed = 0;
                // A click outside closes what is open, and does nothing else.
                if (self.menu_for != null or self.settings_open) {
                    self.menu_for = null;
                    self.settings_open = false;
                    self.press_on_nothing = false;
                    return r;
                }
                if (right) return r;
                const twice = self.now -| self.last_click < 400 * std.time.ns_per_ms and
                    @abs(x - self.last_click_at[0]) + @abs(y - self.last_click_at[1]) < 6;
                // A third click starts a new pair.
                self.last_click = if (twice) 0 else self.now;
                self.last_click_at = .{ x, y };
                if (self.list_rect.contains(x, y)) {
                    // Among the videos two clicks play, and nothing moves the window.
                    if (twice) for (self.row_rects.items) |rr| if (rr.plays and rr.rect.contains(x, y)) {
                        r.action = .{ .play = rr.id };
                    };
                    return r;
                }
                self.press_on_nothing = !twice;
                r.maximize = twice;
            }
            return r;
        }
        // Release.
        self.dragging_bar = null;
        self.press_at = null;
        self.press_on_nothing = false;
        const was = self.pressed;
        self.pressed = 0;
        if (h) |hh| if (hh.id == was and was != 0) if (hh.action) |a| {
            r.action = a;
            // Choosing in a menu closes it; what opens something does it here.
            const was_menu = self.menu_for;
            self.menu_for = null;
            switch (a) {
                .menu => |id| {
                    const same = was_menu != null and std.mem.eql(u8, &was_menu.?, &id);
                    self.menu_for = if (same) null else id;
                    self.menu_at = .{ .x = hh.rect.right(), .y = hh.rect.bottom() + 4, .under = true };
                    self.settings_open = false;
                    r.action = null;
                },
                .toggle_settings => {
                    self.settings_open = !self.settings_open;
                    r.action = null;
                },
                .ask_empty => {
                    self.asking = true;
                    self.settings_open = false;
                    r.action = null;
                },
                .cancel => {
                    self.asking = false;
                    r.action = null;
                },
                // The options stay open: one sees what was chosen, and may choose again.
                .group, .speed, .update_ytdlp => {},
                else => {
                    self.settings_open = false;
                    self.asking = false;
                },
            }
        };
        return r;
    }

    /// Which row is under a point (for right clicks).
    fn rowAt(self: *const Ui, x: f32, y: f32) ?youtube.Id {
        for (self.row_rects.items) |rr| if (rr.rect.contains(x, y)) return rr.id;
        return null;
    }

    fn sameRow(a: ?youtube.Id, b: ?youtube.Id) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, &a.?, &b.?);
    }

    /// At `at` (monotonic ns) the wheel turned, or fingers moved on the touchpad: those the list follows at once.
    pub fn wheel(self: *Ui, dy: f32, discrete: bool, at: u64) Response {
        if (self.menu_for != null) self.menu_for = null;
        // A wheel click is 15 in Wayland's units.
        if (discrete) self.scroll.by(dy / 15 * self.scroll.notch, at) else self.scroll.jump(self.scroll.heading() + dy);
        return .{ .redraw = true };
    }

    pub fn pageHeight(self: *const Ui) f32 {
        return @max(40, self.list_rect.h - 60);
    }

    /// Escape: closes the question, the menu or the options. True if something closed.
    pub fn escape(self: *Ui) bool {
        if (self.asking) {
            self.asking = false;
            return true;
        }
        if (self.menu_for != null or self.settings_open) {
            self.menu_for = null;
            self.settings_open = false;
            return true;
        }
        return false;
    }

    /// When a tooltip should show (monotonic ns), if one is waiting.
    pub fn tipDeadline(self: *const Ui) ?u64 {
        if (self.hot == 0 or self.tip_shown != null or self.pressed != 0) return null;
        for (self.hits.items) |h| if (h.id == self.hot and h.tip.len > 0) return self.hot_since + 650 * std.time.ns_per_ms;
        return null;
    }

    // -----------------------------------------------------------------------------------------
    // Drawing.

    const bar_id: u64 = 0x5c7011ba7;
    const search_id: u64 = 0x5ea4c4b0c;
    /// How much of the scroll bar shows when the list is still.
    const bar_rest: f32 = 0.6;
    const bar_in_ns: u64 = 90 * std.time.ns_per_ms;
    const bar_out_ns: u64 = 400 * std.time.ns_per_ms;
    const pulse_frame_ns: u64 = 33 * std.time.ns_per_ms;

    pub fn draw(self: *Ui, p: *gfx.Painter, screen: *const Screen, w: f32, h: f32, now: u64) void {
        self.now = now;
        if (self.last_frame == 0) self.last_frame = now;
        self.animating = false;
        self.controls.begin(now);
        self.wake_at = null;
        // What lies over the videos (a menu, a message) keeps the pointer from them.
        const at = self.hitAt(self.pointer[0], self.pointer[1]);
        const on_list = self.list_rect.contains(self.pointer[0], self.pointer[1]) and (at == null or at.?.in_row);
        self.hits.clearRetainingCapacity();
        self.row_rects.clearRetainingCapacity();
        self.cards.clearRetainingCapacity();
        self.w = w;
        self.h = h;

        // Forgotten now and then: keys of rows long gone would pile up over a long session
        // (a fade starts again from its target, which only skips one ease).
        if (self.fades.count() > 4096) self.fades.clearRetainingCapacity();

        const left = self.sideWidth(screen.side);
        self.list_rect = .{ .x = left, .y = bar_h, .w = w - left, .h = @max(0, h - bar_h - foot_h) };
        if (left > 0) self.drawSide(p, screen, left);
        self.drawList(p, screen, on_list);
        self.drawFoot(p, screen, left);
        if (screen.tab == .trash and screen.rows.len > 0 and screen.search == null) self.drawEmptyButton(p);
        self.drawBar(p, screen);
        if (self.settings_open) self.drawOptions(p, screen);
        if (self.menu_for) |id| for ([_][]const Row{ screen.shelf, screen.rows }) |list| for (list) |*row| {
            if (std.mem.eql(u8, &row.id, &id)) self.drawMenu(p, row);
        };
        if (self.asking) self.drawQuestion(p, screen.counts[@backingInt(Tab.trash)], screen.floating);
        if (screen.toast) |t| self.drawToast(p, t);
        self.drawTip(p);
        if (screen.floating) p.boxBorder(.{ .x = 0, .y = 0, .w = w, .h = h }, gfx.window_radius, .square, gfx.clear, self.pal.edge, 1);

        self.controls.end();
        if (self.controls.moving) self.animating = true;
        // The list scrolled, or changed, under a pointer that stayed still: one more frame shows
        // what it is on now.
        if (self.dragging_bar == null and self.rehover(false)) self.animating = true;
        self.last_frame = now;
    }

    /// The window's own background and shadow. Drawn by the app before `draw` (it knows the margin); the faint edge comes
    /// last, over all of it.
    pub fn drawWindow(p: *gfx.Painter, w: f32, h: f32, floating: bool, bg: Color) void {
        const win: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
        if (!floating) return p.box(win, 0, .square, bg);
        p.shadow(win, gfx.window_radius, .square, 22, 12, .rgba(0, 0.42));
        p.shadow(win, gfx.window_radius, .square, 2, 0, .rgba(0, 0.25));
        p.box(win, gfx.window_radius, .square, bg);
    }

    /// How much of the window is narrow enough for the signs alone, or takes the names as well.
    fn sideWidth(self: *const Ui, shown: bool) f32 {
        if (!shown) return 0;
        return if (self.w < wide_enough) signs_w else side_w;
    }

    /// Left and right of the videos.
    fn pad(self: *const Ui) f32 {
        return if (self.list_rect.w < 480) 14 else 22;
    }

    /// How many cards lie beside each other in `w`: about 230 wide, and two in a narrow window too.
    fn columnsIn(w: f32) usize {
        const least: f32 = if (w >= 300) 2 else 1;
        return @intFromFloat(@max(least, @floor((w + card_gap) / (220 + card_gap))));
    }
    const card_gap: f32 = 16;

    /// How many cards a line has in a window `w` wide: so many fit on the shelf.
    pub fn columns(self: *Ui, w: f32, side: bool) usize {
        self.w = w;
        self.list_rect.w = w - self.sideWidth(side);
        return columnsIn(self.list_rect.w - 2 * self.pad());
    }

    fn mark(self: *Ui, p: *gfx.Painter, icon: Icon, cx: f32, cy: f32, size: f32, color: Color) void {
        self.icons.draw(&self.fonts.alpha, p, icon, cx, cy, size, color);
    }

    fn write(self: *Ui, p: *gfx.Painter, words: []const u8, style: Style, x: f32, cy: f32, color: Color, max: ?f32) f32 {
        return self.fonts.drawText(p, words, style, x, centred(cy, style.size), color, max);
    }

    /// A sign in a bar, 30 by 30. `open`: what it opens is open, or it is the chosen one.
    fn barButton(self: *Ui, p: *gfx.Painter, x: f32, cy: f32, icon: Icon, size: f32, open: bool, action: Action, tip: []const u8) void {
        const r: Rect = .{ .x = x, .y = cy - 15, .w = 30, .h = 30 };
        const id = idOf("bar", @tagName(icon));
        const look = controls_mod.look(if (open) self.sets.open else self.sets.plain, self.react(id));
        if (look.fill.a > 0) p.box(r, r_button, .square, look.fill);
        self.mark(p, icon, r.x + 15, cy, size, look.text);
        self.hit(.{ .rect = r, .id = id, .action = action, .tip = tip });
    }

    fn rule(self: *Ui, p: *gfx.Painter, x: f32) void {
        p.box(.{ .x = x, .y = bar_h / 2 - 7, .w = 1, .h = 14 }, 0, .square, self.pal.line);
    }

    /// The title bar: the app's sign, the button of the list of places and where one is; at the right the search, the
    /// paste button, the options and the window's own three.
    fn drawBar(self: *Ui, p: *gfx.Painter, screen: *const Screen) void {
        const pal = &self.pal;
        const cy: f32 = (bar_h - 1) / 2;
        p.box(.{ .x = 0, .y = bar_h - 1, .w = self.w, .h = 1 }, 0, .square, pal.line);
        if (self.sign != 0) p.image(self.sign, .{ .x = 12, .y = cy - 10, .w = 20, .h = 20 }, 0, .{ 0, 0, 1, 1 }, 1);
        self.barButton(p, 40, cy, .side, 18, false, .toggle_side, if (screen.side) "Hide the side list" else "Show the side list");

        const own = windowButtons(self.w);
        for (std.enums.values(WindowButton)) |which| {
            const id = idOf("window", @tagName(which));
            const r = own.at(which) orelse continue;
            const reach = own.reach(which).?;
            drawWindowButton(p, &self.icons, self.fonts, which, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, self.react(id).hover, .{ .rest = pal.txt, .lit = pal.ink, .plate = pal.fade }, screen.active, screen.maximized);
            self.hit(.{ .rect = .{ .x = reach.x, .y = reach.y, .w = reach.w, .h = reach.h }, .id = id, .action = .{ .window = which } });
        }
        var x = self.w - own.room() - 8;
        self.rule(p, x);
        x -= 7 + 30;
        self.dots = .{ .x = x, .y = cy - 15, .w = 30, .h = 30 };
        self.barButton(p, x, cy, .dots, 18, self.settings_open, .toggle_settings, "Options");
        x -= 32;
        self.barButton(p, x, cy, .paste, 18, false, .paste, "Add the copied link (Ctrl+V)");
        x -= 2;
        var from: f32 = 78;
        if (screen.search == null) {
            x -= 30;
            self.barButton(p, x, cy, .search, 18, false, .toggle_search, "Search (Ctrl+F or /)");
            if (screen.tab == .later) x = self.drawHere(p, screen.here, x, cy, from + 14 + self.fonts.width(screen.name, name_style, p.scale) + 20);
        } else {
            x -= 4;
            const w = @min(260, x - from);
            x -= w;
            self.drawSearch(p, screen, .{ .x = x, .y = cy - 14, .w = w, .h = 28 });
        }
        // Where one is, if there is room to say it.
        if (x - from < 70) return;
        self.rule(p, from);
        from += 14;
        _ = self.write(p, screen.name, name_style, from, cy, pal.ink, x - 10 - from);
    }

    /// "Downloaded" in Watch later, its right end at `right`: pressed, only what is downloaded shows, and it
    /// is filled with the one colour, so that on and off can't be mistaken. Only the sign where its
    /// words would come nearer than `from`. Returns where it begins.
    fn drawHere(self: *Ui, p: *gfx.Painter, on: bool, right: f32, cy: f32, from: f32) f32 {
        const words = "Downloaded";
        const tip = if (on) "Show all of them" else "Show only what is downloaded";
        const w = 32 + @ceil(self.fonts.width(words, body_style, p.scale)) + 11;
        const wide = right - 6 - w >= from;
        const r: Rect = if (wide) .{ .x = right - 6 - w, .y = cy - 14, .w = w, .h = 28 } else .{ .x = right - 32, .y = cy - 15, .w = 30, .h = 30 };
        const id = idOf("here", "");
        const look = controls_mod.look(if (on) self.sets.lit else if (wide) self.sets.button else self.sets.plain, self.react(id));
        if (look.fill.a > 0) p.box(r, r_button, .square, look.fill);
        self.mark(p, .down, r.x + if (wide) @as(f32, 18) else 15, cy, if (wide) 16 else 18, look.text);
        if (wide) _ = self.write(p, words, body_style, r.x + 32, cy, look.text, null);
        self.hit(.{ .rect = r, .id = id, .action = .toggle_here, .tip = tip });
        return r.x;
    }

    /// The search field. Typing goes to it while it is open (the app sends the keys).
    fn drawSearch(self: *Ui, p: *gfx.Painter, screen: *const Screen, r: Rect) void {
        const pal = &self.pal;
        const typed = screen.search.?;
        const q = typed.text;
        const cy = r.y + r.h / 2;
        p.boxBorder(r, r_button, .square, pal.flat, pal.hot, 1);
        self.hit(.{ .rect = r, .id = search_id, .action = null });
        self.mark(p, .search, r.x + 17, cy, 16, pal.sub);
        const id = idOf("search-close", "");
        const close: Rect = .{ .x = r.right() - 26, .y = r.y + 2, .w = 24, .h = 24 };
        const shown = self.react(id);
        self.mark(p, .close, close.x + 12, cy, 14, pal.dim.mix(pal.ink, @max(shown.hover, shown.press)));
        self.hit(.{ .rect = close, .id = id, .action = .toggle_search, .tip = "Close the search (Esc)" });
        const left = r.x + 33;
        const room = close.x - 4 - left;
        if (room < 20) return;
        self.search_x = left;
        self.search_from = 0;
        self.search_scale = p.scale;
        if (q.len == 0) {
            _ = self.write(p, "Title, channel or note", body_style, left, cy, pal.dim, room);
            p.box(.{ .x = left, .y = cy - 8, .w = 1.5, .h = 16 }, 0, .square, pal.hot);
            return;
        }
        // Too long to fit: what is before the caret shows, and what still fits behind it.
        const caret = typed.caret;
        const from = caret - self.fitting(q[0..caret], room - 4, p.scale, .end).len;
        const part = self.fitting(q[from..], room - 4, p.scale, .start);
        self.search_from = from;
        const picked = typed.picked;
        if (picked[0] != picked[1]) {
            const a = self.fonts.width(part[0 .. std.math.clamp(picked[0], from, from + part.len) - from], body_style, p.scale);
            const b = self.fonts.width(part[0 .. std.math.clamp(picked[1], from, from + part.len) - from], body_style, p.scale);
            p.box(.{ .x = left + a, .y = cy - 9, .w = b - a, .h = 18 }, 2, .round, pal.hot.alpha(0.3));
        }
        _ = self.write(p, part, body_style, left, cy, pal.ink, null);
        if (picked[0] != picked[1]) return;
        // After the last letter with a little air, else in the middle between two.
        const air: f32 = if (caret == q.len) 1 else -0.75;
        const caret_x = left + self.fonts.width(q[from..caret], body_style, p.scale) + air;
        p.box(.{ .x = caret_x, .y = cy - 8, .w = 1.5, .h = 16 }, 0, .square, pal.hot);
    }

    /// The longest start or end of `text` that is at most `room` wide, cut between code points.
    fn fitting(self: *Ui, text: []const u8, room: f32, scale: f32, side: enum { start, end }) []const u8 {
        // `fits` bytes do, `over` bytes don't.
        var fits: usize = 0;
        var over: usize = text.len + 1;
        var best: []const u8 = "";
        while (over - fits > 1) {
            // All of it first: nearly always it fits.
            const n = if (over > text.len) text.len else fits + (over - fits) / 2;
            var cut = if (side == .start) n else text.len - n;
            while (cut > 0 and cut < text.len and (text[cut] & 0xc0) == 0x80) if (side == .start) {
                cut -= 1;
            } else {
                cut += 1;
            };
            const piece = if (side == .start) text[0..cut] else text[cut..];
            if (self.fonts.width(piece, body_style, scale) <= room) {
                fits = n;
                best = piece;
            } else over = n;
        }
        return best;
    }

    /// The byte of the search's words nearest to `x`.
    pub fn searchByte(self: *Ui, text: []const u8, x: f32) usize {
        var best = @min(self.search_from, text.len);
        var near = std.math.inf(f32);
        var i = best;
        while (true) {
            const d = @abs(self.search_x + self.fonts.width(text[@min(self.search_from, text.len)..i], body_style, self.search_scale) - x);
            if (d >= near) return best; // further away again
            near = d;
            best = i;
            if (i == text.len) return best;
            i += 1;
            while (i < text.len and (text[i] & 0xc0) == 0x80) i += 1;
        }
    }

    /// The places, and at the bottom the download that is running.
    fn drawSide(self: *Ui, p: *gfx.Painter, screen: *const Screen, w: f32) void {
        const pal = &self.pal;
        const rail: Rect = .{ .x = 0, .y = bar_h, .w = w, .h = @max(0, self.h - bar_h) };
        {
            // The window's own shape, seen through a hole as big as the rail: its corner is the window's.
            p.pushClip(rail);
            defer p.popClip();
            p.box(.{ .x = 0, .y = 0, .w = self.w, .h = self.h }, if (screen.floating) gfx.window_radius else 0, .square, pal.rail);
            p.box(.{ .x = w - 1, .y = bar_h, .w = 1, .h = rail.h }, 0, .square, pal.line);
        }
        const names = w > signs_w;
        var y = bar_h + 12;
        for (std.enums.values(Tab)) |tab| {
            if (tab == .trash) {
                p.box(.{ .x = 18, .y = y + 7, .w = w - 36, .h = 1 }, 0, .square, pal.line);
                y += 15;
            }
            const r: Rect = .{ .x = 8, .y = y, .w = w - 16, .h = 32 };
            y += 36;
            if (r.bottom() > self.h) return;
            const chosen = tab == screen.tab and screen.search == null;
            const id = idOf("place", @tagName(tab));
            const look = controls_mod.look(if (chosen) self.sets.chosen else self.sets.row, self.react(id));
            if (look.fill.a > 0) p.box(r, r_button, .square, look.fill);
            if (chosen) p.box(.{ .x = r.x, .y = r.y + 7, .w = 2, .h = 18 }, 1, .round, pal.hot);
            const cy = r.y + r.h / 2;
            self.mark(p, tab.icon(), if (names) r.x + 21 else r.x + r.w / 2, cy, 18, if (chosen) pal.hot else pal.sub);
            const n = screen.counts[@backingInt(tab)];
            // Without its name beside it, the sign says it when the pointer rests there.
            self.hit(.{ .rect = r, .id = id, .action = .{ .go = tab }, .tip = if (names) "" else tab.name() });
            if (!names) continue;
            var right = r.right() - 12;
            if (n > 0) {
                var buf: [20]u8 = undefined;
                const words = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
                right -= self.fonts.width(words, small_style, p.scale);
                _ = self.write(p, words, small_style, right, cy, pal.dim, null);
                right -= 8;
            }
            _ = self.write(p, tab.name(), .{ .size = 14, .weight = if (chosen) .semibold else .regular }, r.x + 42, cy, look.text, right - r.x - 42);
        }
        const now = screen.now orelse return;
        const card: Rect = .{ .x = 8, .y = self.h - 10 - 94, .w = w - 16, .h = 94 };
        if (!names or card.y < y + 12) return;
        const id = idOf("now", "");
        p.box(card, r_card, .square, pal.fade);
        const on = self.react(id).hover;
        if (on > 0) p.box(card, r_card, .square, pal.fade.alpha(on));
        const x = card.x + 12;
        const room = card.w - 24;
        _ = self.write(p, now.heading, button_style, x, card.y + 19, pal.ink, room);
        _ = self.write(p, now.title, small_style, x, card.y + 38, pal.sub, room);
        self.progressLine(p, .{ .x = x, .y = card.y + 55, .w = room, .h = 3 }, self.fade(id, std.math.clamp(now.part, 0, 1), 90));
        _ = self.write(p, now.left, small_style, x, card.y + 74, pal.sub, room);
        self.hit(.{ .rect = card, .id = id, .action = .{ .go = .later } });
    }

    fn progressLine(self: *Ui, p: *gfx.Painter, r: Rect, part: f32) void {
        p.box(r, r.h / 2, .round, self.pal.track);
        if (part > 0) p.box(.{ .x = r.x, .y = r.y, .w = @max(r.h, r.w * part), .h = r.h }, r.h / 2, .round, self.pal.hot);
    }

    /// How many there are and how big they are, and whether they show as rows or as cards.
    fn drawFoot(self: *Ui, p: *gfx.Painter, screen: *const Screen, left: f32) void {
        const top = self.h - foot_h;
        const cy = top + 1 + (foot_h - 1) / 2;
        p.box(.{ .x = left, .y = top, .w = self.w - left, .h = 1 }, 0, .square, self.pal.line);
        self.barButton(p, self.w - 46, cy, .grid, 17, screen.view == .grid, .{ .view = .grid }, "Show them as pictures");
        self.barButton(p, self.w - 80, cy, .list, 17, screen.view == .list, .{ .view = .list }, "Show them as a list");
        const x = left + self.pad();
        _ = self.write(p, screen.foot, small_style, x, cy, self.pal.dim, self.w - 92 - x);
    }

    // -----------------------------------------------------------------------------------------
    // The videos.

    /// Where the next thing goes, from the top of the list. The room below one thing and above the next isn't added up: the
    /// larger of the two counts.
    const Flow = struct {
        y: f32,
        owed: f32 = 0,

        fn start(f: *Flow, above: f32) f32 {
            f.y += @max(f.owed, above);
            f.owed = 0;
            return f.y;
        }
        fn end(f: *Flow, high: f32, below: f32) void {
            f.y += high;
            f.owed = below;
        }
    };

    fn drawList(self: *Ui, p: *gfx.Painter, screen: *const Screen, lit: bool) void {
        const list = self.list_rect;
        if (screen.rows.len == 0 and screen.shelf.len == 0) {
            self.content_h = 0;
            self.scroll.limit(0);
            self.scroll.jump(0);
            return self.drawNothing(p, screen);
        }
        // How long it is first, for scrolling.
        self.content_h = self.flow(null, screen, false) + 24 + (if (screen.tab == .trash) @as(f32, 44) else 0);
        self.scroll.limit(self.content_h - list.h);
        const gliding = self.scroll.frame(self.now, .{ .per120 = @intFromFloat(@round(p.scale * 120)) }) != .rest;
        if (gliding) self.animating = true;

        p.pushClip(list);
        defer p.popClip();
        _ = self.flow(p, screen, lit);
        // The scroll bar, when there is more than fits.
        if (self.content_h > list.h + 1) {
            const track = list.h - 16;
            const thumb = @max(36, track * list.h / self.content_h);
            const room = track - thumb;
            const at = list.y + 8 + room * (self.scroll.offset / @max(1, self.scroll.most));
            const bar: Rect = .{ .x = self.w - 9, .y = at, .w = 6, .h = thumb };
            const bar_on = self.react(bar_id);
            // Only for scrolling: a button's fade elsewhere doesn't light it.
            const busy = self.hot == bar_id or self.dragging_bar != null or gliding;
            self.bar.set(if (busy) 1 else bar_rest, self.now, if (busy) bar_in_ns else bar_out_ns);
            if (self.bar.moving(self.now)) self.animating = true;
            p.box(bar, 3, .round, self.pal.track.mix(self.pal.dim, 0.4 * bar_on.hover).alpha(self.bar.value(self.now)));
            self.hit(.{ .rect = .{ .x = bar.x - 4, .y = bar.y, .w = 13, .h = bar.h }, .id = bar_id, .action = null });
        }
    }

    /// Goes through all there is to show and returns how high it is; with a painter it draws what can be seen. One way
    /// through for both, so they can't disagree.
    fn flow(self: *Ui, painter: ?*gfx.Painter, screen: *const Screen, lit: bool) f32 {
        const list = self.list_rect;
        const side = self.pad();
        const x = list.x + side;
        const w = list.w - 2 * side;
        const n = columnsIn(w);
        const nf: f32 = @floatFromInt(n);
        const card_w = (w - card_gap * (nf - 1)) / nf;
        const card_h = @round(card_w * 9 / 16) + card_words;
        const up = list.y - self.scroll.offset;
        var f: Flow = .{ .y = 14 };
        var first = true;
        if (screen.words.len > 0) self.heading(painter, &f, screen.words, x, w, up, &first);
        if (screen.shelf.len > 0) {
            self.heading(painter, &f, "Continue watching", x, w, up, &first);
            const top = f.start(8);
            if (painter) |p| for (screen.shelf, 0..) |*row, i| {
                self.drawCard(p, row, .{ .x = x + (card_w + card_gap) * @as(f32, @floatFromInt(i)), .y = up + top, .w = card_w, .h = card_h }, lit);
            };
            f.end(card_h, 22);
        }
        var column: usize = 0;
        for (screen.rows) |*row| {
            if (row.heading) |words| {
                if (column > 0) f.end(card_h, 18);
                column = 0;
                self.heading(painter, &f, words, x, w, up, &first);
            }
            first = false;
            if (screen.view == .list) {
                const top = f.start(2);
                if (painter) |p| self.drawRow(p, row, .{ .x = x - 10, .y = up + top, .w = w + 20, .h = row_h }, lit);
                f.end(row_h, 2);
                continue;
            }
            if (column == n) {
                f.end(card_h, 20);
                column = 0;
            }
            if (column == 0) _ = f.start(8);
            if (painter) |p| self.drawCard(p, row, .{ .x = x + (card_w + card_gap) * @as(f32, @floatFromInt(column)), .y = up + f.y, .w = card_w, .h = card_h }, lit);
            column += 1;
        }
        if (column > 0) f.end(card_h, 0);
        return f.y;
    }

    fn heading(self: *Ui, painter: ?*gfx.Painter, f: *Flow, words: []const u8, x: f32, w: f32, up: f32, first: *bool) void {
        const top = f.start(if (first.*) 2 else 16);
        first.* = false;
        if (painter) |p| if (self.inView(up + top, 18)) {
            _ = self.write(p, words, heading_style, x, up + top + 9, self.pal.sub, w);
        };
        f.end(18, 6);
    }

    /// Whether any of what is `h` high at `y` shows in the list.
    fn inView(self: *const Ui, y: f32, h: f32) bool {
        return y + h > self.list_rect.y and y < self.list_rect.bottom();
    }

    fn isOn(self: *const Ui, r: Rect, lit: bool) bool {
        return lit and r.contains(self.pointer[0], self.pointer[1]);
    }

    fn drawRow(self: *Ui, p: *gfx.Painter, row: *const Row, r: Rect, lit: bool) void {
        if (!self.inView(r.y, r.h)) return;
        self.row_rects.append(self.gpa, .{ .rect = r.intersect(self.list_rect), .id = row.id, .plays = row.plays() }) catch {};
        const has_menu = self.menu_for != null and std.mem.eql(u8, &self.menu_for.?, &row.id);
        const on = self.controls.react(idOf("row", &row.id), .{ .hovered = self.isOn(r, lit) or has_menu });
        if (on.hover > 0) p.box(r, r_card, .square, controls_mod.look(self.sets.row, on).fill);
        const picture: Rect = .{ .x = r.x + 10, .y = r.y + 8, .w = row_picture[0], .h = row_picture[1] };
        self.drawPicture(p, row, picture);
        const cy = r.y + r.h / 2;
        var right = r.right() - 10;
        if (row.button) |*b| {
            right -= self.drawButton(p, b, &row.id, right, cy);
            // The picture plays it too: the same action and tip, and found after the button.
            if (b.action == .play) self.hit(.{ .rect = picture, .id = idOf("picture", &row.id), .action = b.action, .tip = b.tip, .in_row = true });
            right -= 10;
        }
        // A narrow list has no room to keep for it: there only the right click opens the menu.
        if (self.list_rect.w >= 420) {
            // ⋯ only while the pointer is on the row: a right click opens the same.
            const id = idOf("more", &row.id);
            const shown = self.react(id);
            const d: Rect = .{ .x = right - 30, .y = cy - 15, .w = 30, .h = 30 };
            const look = controls_mod.look(if (has_menu) self.sets.open else self.sets.plain, shown);
            if (on.hover > 0 or shown.hover > 0) {
                const was = p.opacity;
                p.opacity *= @max(on.hover, shown.hover);
                if (look.fill.a > 0) p.box(d, r_button, .square, look.fill);
                self.mark(p, .dots, d.x + 15, cy, 18, look.text);
                p.opacity = was;
            }
            self.hit(.{ .rect = d, .id = id, .action = .{ .menu = row.id }, .tip = "More", .in_row = true });
            right = d.x - 10;
        }
        const x = picture.right() + 14;
        self.twoLines(p, row, x, cy - 10, right - x);
    }

    /// The title and what there is to know, the middle of the first at `cy`.
    fn twoLines(self: *Ui, p: *gfx.Painter, row: *const Row, x: f32, cy: f32, room: f32) void {
        if (room < 20) return;
        const pal = &self.pal;
        _ = self.write(p, row.title, title_style, x, cy, if (row.untitled) pal.sub else pal.ink, room);
        const color = if (row.warn) pal.warn else pal.sub;
        const w = self.write(p, row.about, about_style, x, cy + 20, color, room);
        if (row.note.len == 0) return;
        const dot = if (row.about.len > 0) " · " else "";
        const dot_w = self.fonts.width(dot, about_style, p.scale);
        if (w + dot_w + 30 > room) return;
        _ = self.write(p, dot, about_style, x + w, cy + 20, color, null);
        _ = self.write(p, row.note, note_style, x + w + dot_w, cy + 20, color, room - w - dot_w);
    }

    /// A video as a card: its picture, and the same two lines under it. All of it plays, if it can.
    fn drawCard(self: *Ui, p: *gfx.Painter, row: *const Row, r: Rect, lit: bool) void {
        if (!self.inView(r.y, r.h)) return;
        self.row_rects.append(self.gpa, .{ .rect = r.intersect(self.list_rect), .id = row.id, .plays = row.plays() }) catch {};
        self.cards.append(self.gpa, row.id) catch {};
        const on = self.controls.react(idOf("row", &row.id), .{ .hovered = self.isOn(r, lit) });
        const picture: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h - card_words };
        self.drawPicture(p, row, picture);
        var right = r.right();
        if (row.button) |*b| if (row.plays()) {
            self.hit(.{ .rect = r, .id = idOf("picture", &row.id), .action = b.action, .tip = b.tip, .in_row = true });
            if (on.hover > 0) {
                p.box(picture, r_picture, .square, .rgba(0, 0.24 * on.hover));
                const cx = picture.x + picture.w / 2;
                const cy = picture.y + picture.h / 2;
                p.circle(cx, cy, 22, .rgba(0, 0.63 * on.hover));
                self.mark(p, .play, cx, cy, 20, .white(on.hover));
            }
        } else {
            right -= self.drawButton(p, b, &row.id, right, picture.bottom() + 27) + 10;
        };
        self.twoLines(p, row, r.x, picture.bottom() + 17, right - r.x);
    }

    /// The video's one button, its right end at `right`. Returns how wide it is.
    fn drawButton(self: *Ui, p: *gfx.Painter, b: *const Button, row: *const youtube.Id, right: f32, cy: f32) f32 {
        const id = idOf("button", row) ^ @backingInt(std.meta.activeTag(b.action));
        const shown = self.react(id);
        if (b.words.len > 0) {
            const w = @ceil(self.fonts.width(b.words, button_style, p.scale)) + 28;
            const r: Rect = .{ .x = right - w, .y = cy - 14, .w = w, .h = 28 };
            const look = controls_mod.look(self.sets.button, shown);
            p.box(r, r_button, .square, look.fill);
            _ = self.write(p, b.words, button_style, r.x + 14, cy, look.text, null);
            self.hit(.{ .rect = r, .id = id, .action = b.action, .tip = b.tip, .in_row = true });
            return w;
        }
        const cx = right - 17;
        const look = controls_mod.look(if (b.main) self.sets.play else self.sets.button, shown);
        p.circle(cx, cy, 17 * look.scale, look.fill);
        if (b.ring) |ring| {
            p.ring(cx, cy, 16.75, 2.5, 1, self.pal.track);
            const part = self.fade(idOf("ring", row), std.math.clamp(ring.part, 0, 1), 90);
            p.ring(cx, cy, 16.75, 2.5, part, if (ring.moving) self.pal.hot else self.pal.dim);
        }
        const ink = if (b.main) look.text.mix(self.pal.hot_ink, @max(shown.hover, shown.press)) else look.text;
        const size: f32 = switch (b.icon) {
            .play => 15,
            .stop => 13,
            else => 17,
        };
        self.mark(p, b.icon, cx, cy, size * look.scale, ink);
        self.hit(.{ .rect = .{ .x = cx - 17, .y = cy - 17, .w = 34, .h = 34 }, .id = id, .action = b.action, .tip = b.tip, .round = true, .in_row = true });
        return 34;
    }

    fn drawPicture(self: *Ui, p: *gfx.Painter, row: *const Row, r: Rect) void {
        // One key per video whatever the texture: it fades from 0 (none yet) to 1 when it comes.
        const there = self.fade(idOf("thumb", &row.id), if (row.thumb != 0) 1 else 0, 120);
        if (there < 1) p.box(r, r_picture, .square, if (row.fetching) self.pulse() else self.pal.btn);
        if (row.thumb != 0) p.image(row.thumb, r, r_picture, .{ 0, 0, 1, 1 }, there);
        if (row.seen) |part| if (part > 0) {
            // The line follows the picture's rounded bottom: the picture's own shape, seen
            // through a clip the size of the line.
            const line: Rect = .{ .x = r.x, .y = r.bottom() - 3, .w = r.w, .h = 3 };
            p.pushClip(line);
            p.box(r, r_picture, .square, .white(0.3));
            p.popClip();
            p.pushClip(.{ .x = r.x, .y = line.y, .w = r.w * @min(1, part), .h = 3 });
            p.box(r, r_picture, .square, self.pal.hot);
            p.popClip();
        };
        if (row.length.len > 0) {
            const w = @ceil(self.fonts.width(row.length, small_style, p.scale)) + 12;
            const badge: Rect = .{ .x = r.right() - 5 - w, .y = r.bottom() - 6 - 18, .w = w, .h = 18 };
            p.box(badge, 4, .square, .rgba(0, 0.66));
            _ = self.write(p, row.length, small_style, badge.x + 6, badge.y + 9, .white(1), null);
        }
    }

    /// A slow pulse: 30 pictures a second are plenty for it. Anything else that moves draws at full rate.
    fn pulse(self: *Ui) Color {
        self.wakeAt(self.now + pulse_frame_ns);
        const t: f32 = @floatFromInt((self.now / std.time.ns_per_ms) % 1400);
        return self.pal.btn.alpha(0.75 + 0.45 * @sin(t / 1400 * 2 * std.math.pi));
    }

    fn drawNothing(self: *Ui, p: *gfx.Painter, screen: *const Screen) void {
        const list = self.list_rect;
        const room = @max(40, list.w - 2 * self.pad());
        var lines: [6][]const u8 = undefined;
        const n = self.wrap(screen.empty.words, body_style, p.scale, @min(room, 460), &lines);
        const high = 24 + 20 * @as(f32, @floatFromInt(n));
        var cy = list.y + (list.h - high) / 2 + 12;
        p.pushClip(list);
        defer p.popClip();
        self.middle(p, screen.empty.title, big_style, cy, self.pal.ink, room);
        cy += 26;
        for (lines[0..n]) |l| {
            self.middle(p, l, body_style, cy, self.pal.sub, room);
            cy += 20;
        }
    }

    fn middle(self: *Ui, p: *gfx.Painter, words: []const u8, style: Style, cy: f32, color: Color, room: f32) void {
        const w = @min(room, self.fonts.width(words, style, p.scale));
        _ = self.write(p, words, style, @round(self.list_rect.x + (self.list_rect.w - w) / 2), cy, color, room);
    }

    /// Breaks `words` at spaces into lines at most `room` wide, as many as `out` holds: the last one takes the rest.
    fn wrap(self: *Ui, words: []const u8, style: Style, scale: f32, room: f32, out: [][]const u8) usize {
        var rest = std.mem.trim(u8, words, " ");
        var n: usize = 0;
        while (rest.len > 0 and n < out.len) : (n += 1) {
            var end = rest.len;
            if (n + 1 < out.len) while (self.fonts.width(rest[0..end], style, scale) > room) {
                end = std.mem.findScalarLast(u8, rest[0..end], ' ') orelse break;
            };
            // One word that is too long alone: `drawText` cuts it.
            if (end == 0) end = rest.len;
            out[n] = rest[0..end];
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
        return n;
    }

    // -----------------------------------------------------------------------------------------
    // What lies over them.

    /// A menu's or a question's own ground.
    fn panel(self: *Ui, p: *gfx.Painter, r: Rect, radius: f32) void {
        p.shadow(r, radius, .square, 18, 9, .rgba(0, 0.32));
        p.boxBorder(r, radius, .square, self.pal.edge.over(self.pal.pop), self.pal.edge.over(self.pal.pop), 0);
        p.box(r.inset(1), radius - 1, .square, self.pal.pop);
    }

    /// One line of a menu. `right`: quiet words at its end.
    fn menuLine(self: *Ui, p: *gfx.Painter, r: Rect, id: u64, icon: Icon, words: []const u8, right: []const u8, action: ?Action) void {
        const look = controls_mod.look(self.sets.row, if (action == null) .{} else self.react(id));
        if (look.fill.a > 0) p.box(r, r_button, .square, look.fill);
        const cy = r.y + r.h / 2;
        self.mark(p, icon, r.x + 12 + 8.5, cy, 17, self.pal.sub);
        var end = r.right() - 12;
        if (right.len > 0) {
            end -= self.fonts.width(right, small_style, p.scale);
            _ = self.write(p, right, small_style, end, cy, self.pal.dim, null);
            end -= 8;
        }
        _ = self.write(p, words, body_style, r.x + 40, cy, look.text, end - r.x - 40);
        self.hit(.{ .rect = r, .id = id, .action = action });
    }

    fn ruleAcross(self: *Ui, p: *gfx.Painter, r: Rect, y: f32) void {
        p.box(.{ .x = r.x + 16, .y = y + 9, .w = r.w - 32, .h = 1 }, 0, .square, self.pal.line);
    }

    fn drawMenu(self: *Ui, p: *gfx.Painter, row: *const Row) void {
        if (row.menu.len == 0) return;
        var w: f32 = 214;
        var h: f32 = 12;
        for (row.menu) |item| {
            w = @max(w, @ceil(self.fonts.width(item.words, body_style, p.scale)) + 12 + 52);
            h += if (item.separator_before) 28 + 19 else 28;
        }
        const at = self.menu_at;
        const r: Rect = .{
            .x = std.math.clamp(if (at.under) at.x - w else at.x, 8, @max(8, self.w - 8 - w)),
            .y = std.math.clamp(at.y, bar_h + 4, @max(bar_h + 4, self.h - 8 - h)),
            .w = w,
            .h = h,
        };
        self.panel(p, r, r_menu);
        self.hit(.{ .rect = r, .id = idOf("menu-box", &row.id), .action = null });
        var y = r.y + 6;
        for (row.menu, 0..) |item, i| {
            if (item.separator_before) {
                self.ruleAcross(p, r, y);
                y += 19;
            }
            self.menuLine(p, .{ .x = r.x + 6, .y = y, .w = w - 12, .h = 28 }, idOf("menu", &row.id) ^ (i + 1), item.icon, item.words, "", item.action);
            y += 28;
        }
    }

    fn drawOptions(self: *Ui, p: *gfx.Painter, screen: *const Screen) void {
        const w: f32 = @min(290, self.w - 16);
        const h: f32 = 12 + 2 * 40 + 19 + 2 * 28 + 19 + 28;
        const r: Rect = .{ .x = @max(8, @min(self.dots.right(), self.w - 8) - w), .y = bar_h + 4, .w = w, .h = h };
        self.panel(p, r, r_menu);
        self.hit(.{ .rect = r, .id = idOf("options", ""), .action = null });
        var y = r.y + 6;
        const x = r.x + 18;
        const right = r.right() - 18;
        for ([_]enum { speed, group }{ .speed, .group }) |what| {
            const cy = y + 20;
            const taken = switch (what) {
                .speed => self.choices(p, right, cy, &.{ "Full", "Half" }, @backingInt(screen.speed), &.{ .{ .speed = .full }, .{ .speed = .half } }),
                .group => self.choices(p, right, cy, &.{ "Day", "Channel", "None" }, switch (screen.group) {
                    .date => 0,
                    .channel => 1,
                    .none => 2,
                }, &.{ .{ .group = .date }, .{ .group = .channel }, .{ .group = .none } }),
            };
            _ = self.write(p, if (what == .speed) "Download speed" else "Group by", body_style, x, cy, self.pal.txt, right - taken - 8 - x);
            y += 40;
        }
        const line = struct {
            fn at(o: Rect, top: f32) Rect {
                return .{ .x = o.x + 6, .y = top, .w = o.w - 12, .h = 28 };
            }
        }.at;
        self.ruleAcross(p, r, y);
        y += 19;
        self.menuLine(p, line(r, y), idOf("option", "videos"), .folder, "Show the videos in Files", "", .open_videos);
        y += 28;
        self.menuLine(p, line(r, y), idOf("option", "links"), .doc, "Open the list of links", "", .open_links);
        y += 28;
        self.ruleAcross(p, r, y);
        y += 19;
        self.menuLine(p, line(r, y), idOf("option", "ytdlp"), .again, "Update yt-dlp", screen.ytdlp_words, if (screen.ytdlp_busy) null else .update_ytdlp);
    }

    /// A few choices beside each other, the last one ending at `right`. Returns how wide they are.
    fn choices(self: *Ui, p: *gfx.Painter, right: f32, cy: f32, comptime words: []const []const u8, chosen: usize, actions: []const Action) f32 {
        var widths: [words.len]f32 = undefined;
        var total: f32 = 4;
        for (words, &widths, 0..) |word, *w, i| {
            // As wide as it is when chosen: nothing moves on a click.
            w.* = @ceil(self.fonts.width(word, button_style, p.scale)) + 22;
            total += w.*;
            _ = i;
        }
        p.box(.{ .x = right - total, .y = cy - 14, .w = total, .h = 28 }, r_button, .square, self.pal.fade);
        var x = right - total + 2;
        for (words, widths, actions, 0..) |word, w, action, i| {
            const r: Rect = .{ .x = x, .y = cy - 12, .w = w, .h = 24 };
            const id = idOf("choice", word);
            const on = i == chosen;
            const look = controls_mod.look(if (on) self.sets.picked else self.sets.segment, self.react(id));
            if (look.fill.a > 0) p.box(r, 4, .square, look.fill);
            const style: Style = .{ .size = 13, .weight = if (on) .semibold else .regular };
            _ = self.write(p, word, style, x + (w - self.fonts.width(word, style, p.scale)) / 2, cy, look.text, null);
            self.hit(.{ .rect = r, .id = id, .action = action });
            x += w;
        }
        return total;
    }

    fn drawEmptyButton(self: *Ui, p: *gfx.Painter) void {
        const words = "Empty trash";
        const id = idOf("empty", "");
        const w = 16 + 17 + 7 + @ceil(self.fonts.width(words, button_style, p.scale)) + 16;
        const r: Rect = .{ .x = self.w - self.pad() - w, .y = self.h - foot_h - 20 - 36, .w = w, .h = 36 };
        const look = controls_mod.look(self.sets.danger, self.react(id));
        p.shadow(r, r_picture, .square, 9, 4, .rgba(0, 0.3));
        p.box(r, r_picture, .square, look.fill);
        self.mark(p, .trash, r.x + 16 + 8.5, r.y + 18, 17, look.text);
        _ = self.write(p, words, button_style, r.x + 40, r.y + 18, look.text, null);
        self.hit(.{ .rect = r, .id = id, .action = .ask_empty });
    }

    /// Asks before the trash is emptied.
    fn drawQuestion(self: *Ui, p: *gfx.Painter, n: usize, floating: bool) void {
        const pal = &self.pal;
        const veil: Rect = .{ .x = 0, .y = 0, .w = self.w, .h = self.h };
        p.box(veil, if (floating) gfx.window_radius else 0, .square, .rgba(0, 0.35));
        self.hit(.{ .rect = veil, .id = idOf("veil", ""), .action = null });
        var buf: [96]u8 = undefined;
        const words = if (n == 1) "1 video and its file are deleted for good. This can't be undone." else std.fmt.bufPrint(&buf, "{d} videos and their files are deleted for good. This can't be undone.", .{n}) catch "";
        const w = @min(360, self.w - 32);
        var lines: [5][]const u8 = undefined;
        const count = self.wrap(words, body_style, p.scale, w - 44, &lines);
        const h = 22 + 24 + 6 + 20 * @as(f32, @floatFromInt(count)) + 20 + 28 + 18;
        const r: Rect = .{ .x = @round((self.w - w) / 2), .y = @round((self.h - h) / 2), .w = w, .h = h };
        self.panel(p, r, r_menu);
        self.hit(.{ .rect = r, .id = idOf("question", ""), .action = null });
        _ = self.write(p, "Empty the trash?", big_style, r.x + 22, r.y + 22 + 12, pal.ink, w - 44);
        for (lines[0..count], 0..) |l, i| _ = self.write(p, l, body_style, r.x + 22, r.y + 62 + 20 * @as(f32, @floatFromInt(i)), pal.sub, w - 44);
        var right = r.right() - 22;
        const cy = r.bottom() - 18 - 14;
        for ([_]struct { []const u8, Action }{ .{ "Empty trash", .empty_trash }, .{ "Cancel", .cancel } }) |b| {
            const bw = @ceil(self.fonts.width(b[0], button_style, p.scale)) + 28;
            const br: Rect = .{ .x = right - bw, .y = cy - 14, .w = bw, .h = 28 };
            const id = idOf("answer", b[0]);
            const look = controls_mod.look(if (b[1] == .cancel) self.sets.button else self.sets.danger, self.react(id));
            p.box(br, r_button, .square, look.fill);
            _ = self.write(p, b[0], button_style, br.x + 14, cy, look.text, null);
            self.hit(.{ .rect = br, .id = id, .action = b[1] });
            right = br.x - 8;
        }
    }

    fn drawToast(self: *Ui, p: *gfx.Painter, t: Toast) void {
        const age = self.now -| t.since;
        const life: u64 = (if (t.undo) @as(u64, 6000) else 3500) * std.time.ns_per_ms;
        if (age > life) return;
        // In over 150 ms, out over the last 300; still between, so drawn again only when the
        // fading out starts.
        const out_at = life - 300 * std.time.ns_per_ms;
        if (age < 150 * std.time.ns_per_ms or age >= out_at) self.animating = true else self.wakeAt(t.since + out_at);
        const in = @min(1, @as(f32, @floatFromInt(age)) / (150 * std.time.ns_per_ms));
        const out = @min(1, @as(f32, @floatFromInt(life - age)) / (300 * std.time.ns_per_ms));
        const undo_w: f32 = if (t.undo) @ceil(self.fonts.width("Undo", button_style, p.scale)) + 20 else 0;
        const ends: f32 = if (t.undo) 16 + 12 + undo_w + 6 else 32;
        // Too long for one line (a narrow window): it goes onto more.
        var lines: [3][]const u8 = undefined;
        const room = self.w - 32 - ends;
        const n = self.wrap(t.words, body_style, p.scale, room, &lines);
        var widest: f32 = 0;
        for (lines[0..n]) |l| widest = @max(widest, @min(room, self.fonts.width(l, body_style, p.scale)));
        const w = @ceil(widest) + ends;
        const h: f32 = 38 + 20 * @as(f32, @floatFromInt(@max(n, 1) - 1));
        const r: Rect = .{ .x = @round((self.w - w) / 2), .y = self.h - 50 - h + (1 - in) * 6, .w = w, .h = h };
        const saved = p.opacity;
        p.opacity *= @min(in, out);
        defer p.opacity = saved;
        self.panel(p, r, r_card);
        // It lies over the list: a click on it isn't a click on the row under it.
        self.hit(.{ .rect = r, .id = idOf("toast", ""), .action = null });
        for (lines[0..n], 0..) |l, i| _ = self.write(p, l, body_style, r.x + 16, r.y + 19 + 20 * @as(f32, @floatFromInt(i)), self.pal.ink, room);
        if (!t.undo) return;
        const id = idOf("undo", "");
        const look = controls_mod.look(self.sets.link, self.react(id));
        const u: Rect = .{ .x = r.right() - 6 - undo_w, .y = r.y + h / 2 - 14, .w = undo_w, .h = 28 };
        if (look.fill.a > 0) p.box(u, r_button, .square, look.fill);
        _ = self.write(p, "Undo", button_style, u.x + 10, u.y + 14, look.text, null);
        self.hit(.{ .rect = u, .id = id, .action = .undo });
    }

    fn drawTip(self: *Ui, p: *gfx.Painter) void {
        if (self.hot == 0 or self.pressed != 0) return;
        // The same one tipDeadline waits for: a place can be hit twice, once without words.
        const h = for (self.hits.items) |*hh| {
            if (hh.id == self.hot and hh.tip.len > 0) break hh;
        } else return;
        if (self.now < self.hot_since + 650 * std.time.ns_per_ms) return;
        const words = h.tip;
        const w = @min(@ceil(self.fonts.width(words, small_style, p.scale)), self.w - 40) + 20;
        const x = std.math.clamp(h.rect.x + h.rect.w / 2 - w / 2, 8, @max(8, self.w - 8 - w));
        // Below the button, or above if that would leave the window.
        const y = if (h.rect.bottom() + 6 + 26 > self.h - 8) h.rect.y - 6 - 26 else h.rect.bottom() + 6;
        const r: Rect = .{ .x = x, .y = y, .w = w, .h = 26 };
        self.panel(p, r, r_button + 1);
        _ = self.write(p, words, small_style, r.x + 10, r.y + 13, self.pal.ink, w - 20);
        self.tip_shown = self.hot;
    }
};

test "what is asked before the trash is emptied covers all else, and every way out of it leaves the trash" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    try ui.hits.append(t.allocator, .{ .rect = .{ .x = 200, .y = 200, .w = 90, .h = 36 }, .id = 3, .action = .ask_empty });
    _ = ui.button(210, 210, true, false);
    try t.expectEqual(@as(?Action, null), ui.button(210, 210, false, false).action);
    try t.expect(ui.asking);
    try t.expect(ui.escape() and !ui.asking);
    ui.asking = true;
    // As the next frame leaves it: the veil over everything, and the answers on it.
    try ui.hits.append(t.allocator, .{ .rect = .{ .x = 0, .y = 0, .w = 400, .h = 300 }, .id = 4, .action = null });
    try ui.hits.append(t.allocator, .{ .rect = .{ .x = 100, .y = 100, .w = 60, .h = 28 }, .id = 5, .action = .cancel });
    try ui.hits.append(t.allocator, .{ .rect = .{ .x = 170, .y = 100, .w = 90, .h = 28 }, .id = 6, .action = .empty_trash });
    _ = ui.button(29, 29, true, false);
    try t.expectEqual(@as(?Action, null), ui.button(29, 29, false, false).action);
    try t.expect(ui.asking);
    _ = ui.button(110, 110, true, false);
    try t.expectEqual(@as(?Action, null), ui.button(110, 110, false, false).action);
    try t.expect(!ui.asking);
    ui.asking = true;
    _ = ui.button(180, 110, true, false);
    try t.expectEqual(Action.empty_trash, ui.button(180, 110, false, false).action.?);
    try t.expect(!ui.asking);
}

test "two clicks on a video play it, and nothing among the videos moves the window" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    ui.hits.clearRetainingCapacity();
    ui.list_rect = .{ .x = 100, .y = 36, .w = 300, .h = 200 };
    try ui.row_rects.append(t.allocator, .{ .rect = .{ .x = 100, .y = 40, .w = 300, .h = 79 }, .id = "aaaaaaaaaaa".*, .plays = true });
    try ui.row_rects.append(t.allocator, .{ .rect = .{ .x = 100, .y = 121, .w = 300, .h = 79 }, .id = "bbbbbbbbbbb".* });
    const click = struct {
        fn it(u: *Ui, x: f32, y: f32) Ui.Response {
            const r = u.button(x, y, true, false);
            const moved = u.motion(x + 9, y);
            _ = u.button(x + 9, y, false, false);
            u.now += 100 * std.time.ns_per_ms;
            return .{ .action = r.action, .maximize = r.maximize, .move_window = moved.move_window };
        }
    }.it;
    try t.expectEqual(null, click(&ui, 200, 80).action);
    const second = click(&ui, 200, 80);
    try t.expectEqualStrings("aaaaaaaaaaa", &second.action.?.play);
    try t.expect(!second.move_window and !second.maximize);
    // One that isn't here doesn't play, and the third click of three is a first one.
    _ = click(&ui, 200, 160);
    try t.expectEqual(null, click(&ui, 200, 160).action);
    // Beside them it is the window's.
    try t.expect(click(&ui, 20, 20).move_window);
    try t.expect(click(&ui, 20, 20).maximize);
}

test "the room between two things is the larger of what they ask for" {
    var f: Ui.Flow = .{ .y = 14 };
    try std.testing.expectEqual(16, f.start(2));
    f.end(18, 6);
    try std.testing.expectEqual(42, f.start(8));
    f.end(100, 22);
    try std.testing.expectEqual(164, f.start(16));
}

test "as many cards beside each other as fit, and two in a narrow window" {
    for ([_][2]f32{ .{ 722, 3 }, .{ 690, 2 }, .{ 300, 2 }, .{ 299, 1 }, .{ 1700, 7 } }) |c| {
        try std.testing.expectEqual(@as(usize, @intFromFloat(c[1])), Ui.columnsIn(c[0]));
    }
}

/// A `Ui` with two round buttons and a box under them, as a drawn frame leaves it.
fn testUi(gpa: std.mem.Allocator) !Ui {
    var ui: Ui = .init(gpa, undefined);
    errdefer ui.deinit();
    ui.now = 10 * std.time.ns_per_s;
    ui.list_rect = .{ .x = 0, .y = 0, .w = 400, .h = 300 };
    try ui.hits.append(gpa, .{ .rect = .{ .x = 0, .y = 0, .w = 200, .h = 60 }, .id = 9, .action = null });
    try ui.hits.append(gpa, .{ .rect = .{ .x = 10, .y = 10, .w = 38, .h = 38 }, .id = 1, .action = .paste, .tip = "Paste", .round = true });
    try ui.hits.append(gpa, .{ .rect = .{ .x = 60, .y = 10, .w = 38, .h = 38 }, .id = 2, .action = .toggle_side, .round = true });
    return ui;
}

test "a press acts on release over the same button, and lights no other meanwhile" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    try t.expect(ui.motion(29, 29).cursor_pointer.?);
    try t.expectEqual(controls_mod.Reaction{ .hovered = true }, ui.holds().on(1, true));
    _ = ui.button(29, 29, true, false);
    try t.expectEqual(controls_mod.Reaction{ .hovered = true, .held = true }, ui.holds().on(1, true));
    // Dragged onto the other: the first at rest, the second not lit, and letting go does nothing.
    _ = ui.motion(79, 29);
    try t.expectEqual(controls_mod.Reaction{}, ui.holds().on(1, true));
    try t.expectEqual(controls_mod.Reaction{}, ui.holds().on(2, true));
    try t.expectEqual(@as(?Action, null), ui.button(79, 29, false, false).action);
    // Let go, the one under the pointer lights up.
    try t.expectEqual(controls_mod.Reaction{ .hovered = true }, ui.holds().on(2, true));
    // Dragged off and back on, it counts.
    _ = ui.button(79, 29, true, false);
    _ = ui.motion(29, 29);
    _ = ui.motion(79, 29);
    try t.expectEqual(Action.toggle_side, ui.button(79, 29, false, false).action.?);
    // The corner of a round button's box isn't the button.
    try t.expect(!ui.motion(11, 11).cursor_pointer.?);
}

test "a move from one row to the next over its words asks for a frame" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    // Two rows under the buttons' box, as a drawn frame leaves them: no hits of their own.
    try ui.row_rects.append(t.allocator, .{ .rect = .{ .x = 0, .y = 100, .w = 400, .h = 80 }, .id = "aaaaaaaaaaa".* });
    try ui.row_rects.append(t.allocator, .{ .rect = .{ .x = 0, .y = 180, .w = 400, .h = 80 }, .id = "bbbbbbbbbbb".* });
    try t.expect(ui.motion(300, 140).redraw); // onto the first row
    try t.expect(!ui.motion(310, 150).redraw); // along it: nothing changes
    try t.expect(ui.motion(310, 200).redraw); // onto the next
    try t.expect(ui.motion(310, 280).redraw); // off the rows
    try t.expect(!ui.motion(320, 290).redraw);
    // A frame drawn with the pointer on a row lit it already: no frame more for that.
    ui.pointer = .{ 300, 120 };
    try t.expect(!ui.rehover(false));
    try t.expect(!ui.motion(301, 121).redraw);
    // Leaving the window forgets the row.
    _ = ui.leave();
    try t.expect(ui.motion(300, 120).redraw);
}

test "the pointer taken away mid-press leaves nothing held" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    _ = ui.motion(29, 29);
    _ = ui.button(29, 29, true, false);
    _ = ui.leave();
    try t.expectEqual(@as(u64, 0), ui.pressed);
    // Back on a button, with no press of its own: it lights up, and a stray release does nothing.
    _ = ui.motion(79, 29);
    try t.expectEqual(controls_mod.Reaction{ .hovered = true }, ui.holds().on(2, true));
    try t.expectEqual(@as(?Action, null), ui.button(79, 29, false, false).action);
}

test "what comes under a still pointer is hovered, without a tooltip after a press" {
    const t = std.testing;
    var ui = try testUi(t.allocator);
    defer ui.deinit();
    _ = ui.motion(29, 29);
    try t.expect(!ui.rehover(false));
    try t.expect(ui.tipDeadline() != null);
    // The press turned it into another button (Download became Stop).
    _ = ui.button(29, 29, true, false);
    _ = ui.button(29, 29, false, false);
    ui.hits.items[1].id = 5;
    try t.expect(ui.rehover(false));
    try t.expectEqual(controls_mod.Reaction{ .hovered = true }, ui.holds().on(5, true));
    try t.expect(ui.tipDeadline().? > ui.now + 60 * std.time.ns_per_s);
    // The list scrolled it away: nothing is under the pointer, and the cursor is the arrow.
    ui.hits.clearRetainingCapacity();
    try t.expect(ui.rehover(false));
    try t.expect(ui.hot == 0 and !ui.hand);
}
