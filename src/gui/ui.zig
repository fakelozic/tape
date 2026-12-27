//! The list screen, as approved in design/prototype.html: rows with thumbnails and round
//! buttons, group headings, the dock (paste, To watch/Watched/Removed, F/H speed, settings), the settings
//! panel, the row menu, toasts and tooltips.
//!
//! Immediate mode: every frame the app hands over what to show (`Screen`), this draws it and
//! notes where each button is; input then finds the button under the pointer and returns its
//! `Action`. Hover, press, scroll and fades are the only state kept here. How a button behaves
//! and fades is zui's (controls.zig).

const std = @import("std");
const zui = @import("zui");
const Anim = zui.ui.anim.Anim;
const controls_mod = @import("controls.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const icons = @import("icons.zig");
const order = @import("../order.zig");
const youtube = @import("../youtube.zig");

const Rect = gfx.Rect;
const Color = gfx.Color;
const Icon = icons.Icon;
const Style = fonts_mod.Style;
const colors = controls_mod.colors;

// ---------------------------------------------------------------------------------------------
// The look.

pub const theme = struct {
    pub const text = Color.hex(0xf2f5ee);
    pub const dim = Color.hex(0xb4bdad);
    pub const faint = Color.hex(0x7d857a);
    pub const accent = Color.hex(0x8fb26a);
    /// The accent under the pointer.
    pub const accent_hot = accent.mix(Color.hex(0xa3c47f), 0.5);
    pub const warn = Color.hex(0xd68c6e);
    pub const ink = Color.hex(0x111213);
    pub const line = Color.white(0.08);
    /// The window's glass over the compositor's blur; nearly solid when there is no blur.
    pub const glass = Color.rgba(0x17191a, 0.74);
    pub const glass_solid = Color.rgba(0x17191a, 0.97);
    /// The window's corner while it floats (its curve: `gfx.window_exponent`).
    pub const window_radius: f32 = gfx.window_radius;
};

const title_style: Style = .{ .size = 13.5, .weight = .semibold };
const meta_style: Style = .{ .size = 12 };
const note_style: Style = .{ .size = 11.5, .italic = true };
const small_style: Style = .{ .size = 11.5, .tabular = true };
const heading_style: Style = .{ .size = 12, .weight = .semibold };
const filter_style: Style = .{ .size = 12, .weight = .semibold };
const body_style: Style = .{ .size = 13 };
const bold_body: Style = .{ .size = 13, .weight = .semibold };
const badge_style: Style = .{ .size = 10.5, .weight = .semibold, .tabular = true };
const sub_style: Style = .{ .size = 11 };

fn lineHeight(size: f32) f32 {
    return @round(size * 1.21);
}

fn baseline(top: f32, size: f32) f32 {
    return top + size * 0.97;
}

/// Words centred in a box: see fonts.centredBaseline.
const centred = fonts_mod.centredBaseline;

// ---------------------------------------------------------------------------------------------
// What the app shows.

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
    toggle_tab,
    toggle_removed,
    toggle_downloaded,
    toggle_search,
    clear_search,
    /// A press on the words of the search: where, from the left of the window.
    point_search: f32,
    update_ytdlp,
    toggle_speed,
    toggle_settings,
    group: order.Group,
    open_videos,
    open_links,
    undo,
    window: WindowButton,
};

pub const WindowButton = zui.ui.window_buttons.Button;

/// Where minimize, maximize and close are, as in every app, and the bar they are in.
pub fn windowButtons(w: f32) zui.ui.WindowButtons {
    return .{ .width = w };
}
pub const bar_h: f32 = zui.ui.WindowButtons.bar;

/// Draws one of them, `hover` of the way lit.
pub fn drawWindowButton(p: *gfx.Painter, ic: *icons.Cache, fonts: *fonts_mod.Fonts, which: WindowButton, w: f32, hover: f32, active: bool, maximized: bool) void {
    const r = windowButtons(w).at(which) orelse return;
    if (hover > 0) p.box(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, 5, .squircle, Color.white(0.12 * hover));
    const icon: Icon = switch (which) {
        .minimize => .minimize,
        .maximize => if (maximized) .restore else .maximize,
        .close => .shut,
    };
    const ink = if (active) theme.dim else theme.dim.alpha(zui.ui.window_buttons.quiet);
    ic.draw(&fonts.alpha, p, icon, r.x + r.w / 2, r.y + r.h / 2, 16, ink.mix(theme.text, hover));
}

/// Where a click means it.
pub fn windowReach(which: WindowButton, w: f32) Rect {
    const r = windowButtons(w).reach(which).?;
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

pub const ButtonKind = enum { normal, primary, plain };

pub const Button = struct {
    icon: Icon,
    kind: ButtonKind = .normal,
    tip: []const u8,
    action: Action,
};

pub const Body = union(enum) {
    none,
    /// A bar (0..1), faint when stopped, and words under it.
    progress: struct { fraction: f32, words: []const u8, stopped: bool = false },
    /// Words under the meta line.
    words: []const u8,
    warn: []const u8,
    /// Details not in yet: shimmering placeholders.
    fetching,
};

pub const Row = struct {
    id: youtube.Id,
    title: []const u8,
    /// The title isn't known yet: `title` is a short link, drawn faint.
    untitled: bool = false,
    meta: []const u8,
    note: []const u8 = "",
    body: Body = .none,
    /// The thumbnail's texture, once it is in.
    thumb: u32 = 0,
    /// "3:29" on the thumbnail.
    length: []const u8 = "",
    /// Where watching stopped, 0..1, shown as a line under the thumbnail.
    resume_at: ?f32 = null,
    watched: bool = false,
    dim: bool = false,
    buttons: []const Button = &.{},
    /// A group heading goes above this row.
    heading: ?[]const u8 = null,
    menu: []const MenuItem = &.{},
};

pub const MenuItem = struct { words: []const u8, action: Action, separator_before: bool = false };

pub const Toast = struct {
    words: []const u8,
    undo: bool = false,
    /// Monotonic ns when it went up.
    since: u64,
};

/// Which list shows.
pub const Tab = enum { to_watch, watched, removed };

pub const Screen = struct {
    rows: []const Row,
    tab: Tab,
    watched_count: usize,
    removed_count: usize,
    /// The search box: null when closed, else what is typed, where the caret is and what is selected.
    search: ?struct { text: []const u8, caret: usize, picked: [2]usize } = null,
    /// "Search all videos" or "Search the bin".
    search_hint: []const u8 = "Search",
    /// How many rows match what is typed.
    found: usize = 0,
    /// yt-dlp's line in the options: its version, or what is happening to it.
    ytdlp_words: []const u8 = "",
    /// Checking or updating: no Update button meanwhile.
    ytdlp_busy: bool = false,
    empty_words: []const u8,
    /// Only videos whose file is here are in `rows`.
    downloaded: bool = false,
    speed_half: bool,
    /// "Full · 11.2 MB/s" and "H = half, 5.6 MB/s".
    speed_words: []const u8,
    half_words: []const u8,
    disk_words: []const u8,
    links_path: []const u8,
    group: order.Group,
    toast: ?Toast = null,
    /// The compositor blurs behind the window.
    frosted: bool = true,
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
    hits: std.ArrayList(Hit) = .empty,
    /// Hover and press by id (a hash of what the thing is).
    hot: u64 = 0,
    pressed: u64 = 0,
    pointer: [2]f32 = .{ -1e4, -1e4 },
    /// Logical size of the window.
    w: f32 = 0,
    h: f32 = 0,
    scroll: f32 = 0,
    scroll_target: f32 = 0,
    content_h: f32 = 0,
    list_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The search box's words, as the last frame drew them: from where on the screen, and from which byte.
    search_x: f32 = 0,
    search_from: usize = 0,
    search_scale: f32 = 1,
    /// Dragging the scroll bar: where the drag started.
    dragging_bar: ?struct { pointer_y: f32, scroll: f32 } = null,
    menu_for: ?youtube.Id = null,
    settings_open: bool = false,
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
    /// Words of the frame, freed each frame.
    frame_arena: std.heap.ArenaAllocator,
    press_at: ?[2]f32 = null,
    press_on_nothing: bool = false,
    last_click: u64 = 0,
    last_click_at: [2]f32 = .{ 0, 0 },
    row_rects: std.ArrayList(struct { rect: Rect, id: youtube.Id }) = .empty,
    /// The row under the pointer, as the last frame drew the rows. A row lights up under the
    /// pointer but isn't a hit (a press on it moves the window), so a move from one row to the
    /// next over its words changes no `hot`: this is what asks for that frame.
    hot_row: ?youtube.Id = null,

    pub fn init(gpa: std.mem.Allocator, fonts: *fonts_mod.Fonts) Ui {
        return .{ .gpa = gpa, .fonts = fonts, .icons = .{ .gpa = gpa }, .controls = .{ .gpa = gpa }, .frame_arena = .init(gpa) };
    }

    pub fn deinit(self: *Ui) void {
        self.hits.deinit(self.gpa);
        self.row_rects.deinit(self.gpa);
        self.controls.deinit();
        self.fades.deinit(self.gpa);
        self.icons.entries.deinit(self.gpa);
        self.frame_arena.deinit();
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
            self.scroll_target = self.clampScroll(d.scroll + (y - d.pointer_y) * per_px);
            self.scroll = self.scroll_target;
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
            // Right click on a row (anywhere on it, its buttons too): its menu. Not through
            // what lies over the rows (the dock, the search, the options, a menu, a toast).
            const over_row = h == null or h.?.in_row;
            if (right and over_row) if (self.rowAt(x, y)) |id| {
                self.menu_for = id;
                self.settings_open = false;
                self.pressed = 0;
                return r;
            };
            if (h) |hh| {
                self.pressed = if (right) 0 else hh.id;
                self.press_on_nothing = false;
                if (hh.id == search_id and !right) r.action = .{ .point_search = x };
                if (hh.id == bar_id and !right) self.dragging_bar = .{ .pointer_y = y, .scroll = self.scroll };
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
                self.press_on_nothing = true;
                const double = self.now -| self.last_click < 400 * std.time.ns_per_ms and
                    @abs(x - self.last_click_at[0]) + @abs(y - self.last_click_at[1]) < 6;
                if (double) {
                    r.maximize = true;
                    self.press_on_nothing = false;
                    // A third click starts a new pair.
                    self.last_click = 0;
                } else {
                    self.last_click = self.now;
                    self.last_click_at = .{ x, y };
                }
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
            // Choosing in a menu closes it; the menu and settings buttons toggle themselves.
            switch (a) {
                .menu => |id| {
                    self.menu_for = if (self.menu_for != null and std.mem.eql(u8, &self.menu_for.?, &id)) null else id;
                    self.settings_open = false;
                    r.action = null;
                },
                .toggle_settings => {
                    self.settings_open = !self.settings_open;
                    self.menu_for = null;
                    r.action = null;
                },
                .group => {},
                else => self.menu_for = null,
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

    pub fn wheel(self: *Ui, dy: f32, discrete: bool) Response {
        if (self.menu_for != null) self.menu_for = null;
        // A wheel click is 15 in Wayland's units; make it about two-thirds of a row.
        const step = if (discrete) dy * 4.4 else dy;
        self.scroll_target = self.clampScroll(self.scroll_target + step);
        if (!discrete) self.scroll = self.scroll_target;
        return .{ .redraw = true };
    }

    pub fn scrollBy(self: *Ui, dy: f32) void {
        self.scroll_target = self.clampScroll(self.scroll_target + dy);
    }

    pub fn scrollTo(self: *Ui, y: f32) void {
        self.scroll_target = self.clampScroll(y);
    }

    pub fn pageHeight(self: *const Ui) f32 {
        return @max(40, self.list_rect.h - 60);
    }

    fn clampScroll(self: *const Ui, v: f32) f32 {
        return std.math.clamp(v, 0, @max(0, self.content_h - self.list_rect.h));
    }

    /// Escape: closes the menu or the settings. True if something closed.
    pub fn escape(self: *Ui) bool {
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
    const bar_rest: f32 = 0.55;
    const bar_in_ns: u64 = 90 * std.time.ns_per_ms;
    const bar_out_ns: u64 = 400 * std.time.ns_per_ms;
    const shimmer_frame_ns: u64 = 33 * std.time.ns_per_ms;

    pub fn draw(self: *Ui, p: *gfx.Painter, screen: *const Screen, w: f32, h: f32, now: u64) void {
        _ = self.frame_arena.reset(.retain_capacity);
        self.now = now;
        if (self.last_frame == 0) self.last_frame = now;
        self.animating = false;
        self.controls.begin(now);
        self.wake_at = null;
        self.hits.clearRetainingCapacity();
        self.row_rects.clearRetainingCapacity();
        self.w = w;
        self.h = h;

        // Forgotten now and then: keys of rows long gone would pile up over a long session
        // (a fade starts again from its target, which only skips one ease).
        if (self.fades.count() > 4096) self.fades.clearRetainingCapacity();

        self.drawList(p, screen);
        for (std.enums.values(WindowButton)) |which| {
            const id = idOf("window", @tagName(which));
            drawWindowButton(p, &self.icons, self.fonts, which, w, self.react(id).hover, screen.active, screen.maximized);
            self.hit(.{ .rect = windowReach(which, w), .id = id, .action = .{ .window = which } });
        }
        if (screen.tab != .removed) self.drawFilter(p, screen.downloaded);
        self.drawDock(p, screen);
        // The open menu goes over everything, the dock too (its hits come last, so first).
        if (self.menu_for) |id| {
            for (self.row_rects.items) |rr| if (std.mem.eql(u8, &rr.id, &id)) {
                for (screen.rows) |*row| if (std.mem.eql(u8, &row.id, &id)) self.drawMenu(p, row, rr.rect);
                break;
            };
        }

        if (screen.toast) |t| self.drawToast(p, t);
        self.drawTip(p);
        self.controls.end();
        if (self.controls.moving) self.animating = true;
        // The list scrolled, or changed, under a pointer that stayed still: one more frame shows
        // what it is on now.
        if (self.dragging_bar == null and self.rehover(false)) self.animating = true;
        self.last_frame = now;
    }

    /// The window's own background: shadow, glass, a faint edge. Drawn by the app before `draw`
    /// (it knows the margin).
    pub fn drawWindow(p: *gfx.Painter, w: f32, h: f32, floating: bool, frosted: bool) void {
        const win: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
        const radius: f32 = if (floating) theme.window_radius else 0;
        if (floating) {
            p.shadow(win, radius, .window, 22, 12, Color.rgba(0x000000, 0.42));
            p.shadow(win, radius, .window, 2, 0, Color.rgba(0x000000, 0.25));
        }
        const glass = if (frosted) theme.glass else theme.glass_solid;
        // The edge takes the place of the glass in its pixel, so it is the glass with the white
        // over it: white alone there let a bright desktop show through as a line round the window.
        p.boxBorder(win, radius, .window, glass, if (floating) edge.over(glass) else gfx.clear, if (floating) 1 else 0);
    }

    /// The faint highlight round the floating window, over its glass.
    const edge = Color.white(0.09);

    fn narrow(self: *const Ui) bool {
        return self.w < 520;
    }

    fn rowHeight(self: *const Ui, row: *const Row) f32 {
        const thumb_h: f32 = if (self.narrow()) 54 else 68;
        return @max(thumb_h, textHeight(row)) + 16;
    }

    fn textHeight(row: *const Row) f32 {
        var t: f32 = lineHeight(title_style.size) + 3 + lineHeight(meta_style.size);
        if (row.note.len > 0) t += 3 + lineHeight(note_style.size);
        switch (row.body) {
            .none => {},
            .progress => t += 3 + 8 + 3 + lineHeight(small_style.size),
            .words, .warn => t += 3 + lineHeight(small_style.size),
            .fetching => t += 3 + lineHeight(small_style.size),
        }
        return t;
    }

    fn headingHeight(first: bool) f32 {
        return (if (first) @as(f32, 4) else 14) + lineHeight(heading_style.size) + 4;
    }

    fn drawList(self: *Ui, p: *gfx.Painter, screen: *const Screen) void {
        const list: Rect = .{ .x = 0, .y = bar_h, .w = self.w, .h = @max(0, self.h - bar_h) };
        self.list_rect = list;
        const pad_x: f32 = 8;
        const top: f32 = 2;
        const bottom: f32 = 84;

        // Content height first, for scrolling.
        var total: f32 = top + bottom;
        for (screen.rows, 0..) |*row, i| {
            if (row.heading != null) total += headingHeight(i == 0);
            total += self.rowHeight(row);
        }
        self.content_h = total;
        self.scroll_target = self.clampScroll(self.scroll_target);
        // Ease toward the target (wheel clicks glide; touchpads set it directly). The time since
        // the last frame is capped: after a pause it is no measure of a frame, and the first
        // step would jump all the way.
        const dt_ms = @min(@as(f32, @floatFromInt(self.now -| self.last_frame)) / std.time.ns_per_ms, 34);
        self.scroll += (self.scroll_target - self.scroll) * @min(1, 1 - @exp(-dt_ms / 55));
        if (@abs(self.scroll - self.scroll_target) < 0.3) self.scroll = self.scroll_target else self.animating = true;

        p.pushClip(list);
        defer p.popClip();
        if (screen.rows.len == 0) {
            const words = screen.empty_words;
            const tw = self.fonts.width(words, body_style, p.scale);
            const max = self.w - 48;
            const x = (self.w - @min(tw, max)) / 2;
            _ = self.fonts.drawText(p, words, body_style, x, baseline(self.h * 0.42, 13), theme.faint, max);
            return;
        }
        var y: f32 = list.y + top - self.scroll;
        for (screen.rows, 0..) |*row, i| {
            if (row.heading) |words| {
                const hh = headingHeight(i == 0);
                if (y + hh > list.y and y < self.h) {
                    const ty = y + (if (i == 0) @as(f32, 4) else 14);
                    _ = self.fonts.drawText(p, words, heading_style, pad_x + 10, baseline(ty, heading_style.size), theme.faint, self.w - 40);
                }
                y += hh;
            }
            const rh = self.rowHeight(row);
            const rect: Rect = .{ .x = pad_x, .y = y, .w = self.w - 2 * pad_x, .h = rh };
            if (y + rh > list.y and y < self.h) self.drawRow(p, row, rect);
            y += rh;
        }
        // The scroll bar, when there is more than fits.
        if (self.content_h > list.h + 1) {
            const track = list.h - 16;
            const thumb = @max(36, track * list.h / self.content_h);
            const room = track - thumb;
            const at = list.y + 8 + room * (self.scroll / @max(1, self.content_h - list.h));
            const bar: Rect = .{ .x = self.w - 9, .y = at, .w = 6, .h = thumb };
            const bar_on = self.react(bar_id);
            // Only for scrolling: a button's fade elsewhere doesn't light it.
            const busy = self.hot == bar_id or self.dragging_bar != null or self.scroll != self.scroll_target;
            self.bar.set(if (busy) 1 else bar_rest, self.now, if (busy) bar_in_ns else bar_out_ns);
            if (self.bar.moving(self.now)) self.animating = true;
            p.box(bar, 3, .round, Color.white(0.10 + 0.08 * bar_on.hover).alpha(self.bar.value(self.now)));
            self.hit(.{ .rect = .{ .x = bar.x - 4, .y = bar.y, .w = 14, .h = bar.h }, .id = bar_id, .action = null });
        }
    }

    fn drawRow(self: *Ui, p: *gfx.Painter, row: *const Row, rect: Rect) void {
        const id = idOf("row", &row.id);
        self.row_rects.append(self.gpa, .{ .rect = rect.intersect(self.list_rect), .id = row.id }) catch {};
        // The whole row is hoverable (for its background) but does nothing on click.
        const row_hot = rect.contains(self.pointer[0], self.pointer[1]) and self.list_rect.contains(self.pointer[0], self.pointer[1]);
        const row_on = self.controls.react(id, .{ .hovered = row_hot });
        if (row_on.hover > 0) p.box(rect, 20, .squircle, controls_mod.look(colors.row, row_on).fill);
        const saved = p.opacity;
        if (row.dim) p.opacity *= 0.62;
        defer p.opacity = saved;

        const tw: f32 = if (self.narrow()) 96 else 120;
        const th: f32 = if (self.narrow()) 54 else 68;
        const thumb: Rect = .{ .x = rect.x + 8, .y = rect.y + (rect.h - th) / 2, .w = tw, .h = th };
        self.drawThumb(p, row, thumb);

        // Buttons on the right.
        const n: f32 = @floatFromInt(row.buttons.len);
        const buttons_w = if (row.buttons.len > 0) n * 38 + (n - 1) * 8 else 0;
        var bx = rect.x + rect.w - 8 - buttons_w;
        const by = rect.y + rect.h / 2;
        for (row.buttons) |b| {
            self.roundButton(p, b, bx + 19, by, idOf("button", &row.id) ^ @backingInt(b.icon), row_on.hover);
            bx += 46;
        }
        // The thumbnail plays it too, when the row has a Play: the same action and tip. After the
        // buttons, so a search of the hits for Play finds the button first.
        for (row.buttons) |b| if (b.action == .play) {
            const shown = thumb.intersect(self.list_rect);
            if (shown.w > 0 and shown.h > 0) self.hit(.{ .rect = shown, .id = idOf("thumb-play", &row.id), .action = b.action, .tip = b.tip, .in_row = true });
            break;
        };

        // The words.
        const tx = thumb.x + tw + 12;
        const text_w = @max(20, rect.x + rect.w - 8 - buttons_w - 12 - tx);
        var ty = rect.y + (rect.h - textHeight(row)) / 2;
        if (row.body == .fetching) {
            p.box(.{ .x = tx, .y = ty + 3, .w = text_w * 0.7, .h = 12 }, 9, .squircle, self.shimmer());
            ty += lineHeight(title_style.size) + 3;
            p.box(.{ .x = tx, .y = ty + 2, .w = text_w * 0.4, .h = 10 }, 9, .squircle, self.shimmer());
            ty += lineHeight(meta_style.size) + 3;
            _ = self.fonts.drawText(p, row.title, small_style, tx, baseline(ty, small_style.size), theme.dim, text_w);
            return;
        }
        _ = self.fonts.drawText(p, row.title, title_style, tx, baseline(ty, title_style.size), if (row.untitled) theme.dim else theme.text, text_w);
        ty += lineHeight(title_style.size) + 3;
        _ = self.fonts.drawText(p, row.meta, meta_style, tx, baseline(ty, meta_style.size), theme.dim, text_w);
        ty += lineHeight(meta_style.size);
        if (row.note.len > 0) {
            ty += 3;
            _ = self.fonts.drawText(p, row.note, note_style, tx, baseline(ty, note_style.size), theme.faint, text_w);
            ty += lineHeight(note_style.size);
        }
        switch (row.body) {
            .none, .fetching => {},
            .progress => |pr| {
                ty += 3 + 4;
                const bar: Rect = .{ .x = tx, .y = ty, .w = text_w, .h = 4 };
                p.box(bar, 2, .round, Color.white(0.10));
                const shown = self.fade(idOf("progress", &row.id), std.math.clamp(pr.fraction, 0, 1), 90);
                if (shown > 0) p.box(.{ .x = tx, .y = ty, .w = @max(4, text_w * shown), .h = 4 }, 2, .round, theme.accent.alpha(if (pr.stopped) 0.45 else 1));
                ty += 4 + 3;
                _ = self.fonts.drawText(p, pr.words, small_style, tx, baseline(ty, small_style.size), theme.dim, text_w);
            },
            .words => |words| {
                ty += 3;
                _ = self.fonts.drawText(p, words, small_style, tx, baseline(ty, small_style.size), theme.dim, text_w);
            },
            .warn => |words| {
                ty += 3;
                _ = self.fonts.drawText(p, words, .{ .size = 12 }, tx, baseline(ty, 12), theme.warn, text_w);
            },
        }
    }

    fn shimmer(self: *Ui) Color {
        // A slow pulse: 30 frames a second are plenty (not the screen's 60-144, with the
        // desktop blurring behind the window each time). Anything else moving draws at full rate.
        self.wakeAt(self.now + shimmer_frame_ns);
        const t: f32 = @floatFromInt((self.now / std.time.ns_per_ms) % 1100);
        const k = 0.5 + 0.5 * @sin(t / 1100 * 2 * std.math.pi);
        return Color.white(0.06 + 0.07 * k);
    }

    fn drawThumb(self: *Ui, p: *gfx.Painter, row: *const Row, r: Rect) void {
        // One key per row whatever the texture: it fades from 0 (none yet) to 1 when it comes.
        if (row.thumb != 0) {
            const shown = self.fade(idOf("thumb", &row.id), 1, 120);
            p.box(r, 16, .squircle, Color.white(0.06 * (1 - shown)));
            p.image(row.thumb, r, 16, .{ 0, 0, 1, 1 }, shown);
        } else {
            _ = self.fade(idOf("thumb", &row.id), 0, 120);
            p.box(r, 16, .squircle, Color.white(0.06));
        }
        if (row.watched) {
            p.box(r, 16, .squircle, Color.rgba(0x111213, 0.55));
            self.icons.draw(&self.fonts.alpha, p, .check, r.x + r.w / 2, r.y + r.h / 2, 26, theme.accent);
        }
        if (row.length.len > 0) {
            const lw = self.fonts.width(row.length, badge_style, p.scale);
            const badge: Rect = .{ .x = r.x + r.w - 5 - lw - 10, .y = r.y + r.h - 5 - 16, .w = lw + 10, .h = 16 };
            p.box(badge, 7, .squircle, Color.rgba(0x000000, 0.72));
            _ = self.fonts.drawText(p, row.length, badge_style, badge.x + 5, centred(badge.y + badge.h / 2, badge_style.size), theme.text, null);
        }
        if (row.resume_at) |f| if (f > 0) {
            // The line follows the thumbnail's rounded bottom: the thumbnail's own shape, seen
            // through a clip the size of the line.
            p.pushClip(.{ .x = r.x, .y = r.y + r.h - 3, .w = r.w * @min(1, f), .h = 3 });
            defer p.popClip();
            p.box(r, 16, .squircle, theme.accent);
        };
    }

    /// `lit`: how far its row is lit, 0 to 1.
    fn roundButton(self: *Ui, p: *gfx.Painter, b: Button, cx: f32, cy: f32, id: u64, lit: f32) void {
        const r: f32 = 19;
        const rect: Rect = .{ .x = cx - r, .y = cy - r, .w = 2 * r, .h = 2 * r };
        if (!self.list_rect.contains(cx, cy) and !p.visible(rect)) return;
        const shown = self.react(id);
        const look = controls_mod.look(switch (b.kind) {
            .primary => colors.primary,
            .normal => colors.normal,
            .plain => colors.plain,
        }, shown);
        drawCircle(p, cx, cy, r, look);
        // Without a circle until the pointer is on it, its icon is quieter away from its row.
        const strength: f32 = if (b.kind == .plain) 0.7 + 0.3 * @max(lit, shown.hover) else 1;
        self.icons.draw(&self.fonts.alpha, p, b.icon, cx, cy, 18 * look.scale, look.text.alpha(strength));
        // Hit only where the list shows it.
        if (self.list_rect.contains(cx, cy)) self.hit(.{ .rect = rect, .id = id, .action = b.action, .tip = b.tip, .round = true, .in_row = true });
    }

    /// A round button's circle, as `look` has it (smaller while held).
    fn drawCircle(p: *gfx.Painter, cx: f32, cy: f32, r: f32, look: controls_mod.Look) void {
        if (look.bordered()) {
            p.circleBorder(cx, cy, r * look.scale, look.fill, look.border, 1);
        } else if (look.fill.a > 0) p.circle(cx, cy, r * look.scale, look.fill);
    }

    fn drawMenu(self: *Ui, p: *gfx.Painter, row: *const Row, row_rect: Rect) void {
        if (row.menu.len == 0) return;
        var widest: f32 = 0;
        for (row.menu) |item| widest = @max(widest, self.fonts.width(item.words, body_style, p.scale));
        const w = @max(190, widest + 20 + 12);
        var h: f32 = 12;
        for (row.menu) |item| h += 31 + (if (item.separator_before) @as(f32, 9) else 0);
        // Below the ⋯ button, or above it if that would reach the dock; always in the window.
        const limit = self.h - 76;
        var y = row_rect.y + 46;
        if (y + h > limit) y = @min(row_rect.y + row_rect.h - 46 - h, limit - h);
        y = std.math.clamp(y, 8, @max(8, self.h - 8 - h));
        const box: Rect = .{ .x = row_rect.x + row_rect.w - 8 - w, .y = y, .w = w, .h = h };
        p.shadow(box, 18, .squircle, 16, 10, Color.rgba(0x000000, 0.4));
        p.boxBorder(box, 18, .squircle, Color.rgba(0x1e2021, 0.97), theme.line, 1);
        self.hit(.{ .rect = box, .id = idOf("menu-box", &row.id), .action = null });
        var iy = box.y + 6;
        for (row.menu, 0..) |item, i| {
            if (item.separator_before) {
                p.box(.{ .x = box.x + 8, .y = iy + 4, .w = w - 16, .h = 1 }, 0, .squircle, theme.line);
                iy += 9;
            }
            const ir: Rect = .{ .x = box.x + 6, .y = iy, .w = w - 12, .h = 31 };
            const id = idOf("menu", &row.id) ^ (i + 1);
            const shown = self.react(id);
            const look = controls_mod.look(colors.menu, shown);
            if (look.fill.a > 0) p.box(ir, 12, .squircle, look.fill);
            // Ink on the accent, as far as the accent is in.
            const words = look.text.mix(theme.ink, @max(shown.hover, shown.press));
            _ = self.fonts.drawText(p, item.words, body_style, ir.x + 10, centred(ir.y + ir.h / 2, 13), words, ir.w - 20);
            self.hit(.{ .rect = ir, .id = id, .action = item.action });
            iy += 31;
        }
    }

    /// At the left of the title bar: shows only what is downloaded.
    fn drawFilter(self: *Ui, p: *gfx.Painter, on: bool) void {
        const words = "Downloaded";
        const id = idOf("downloaded", "");
        const over = self.react(id).hover;
        const h: f32 = 24;
        const w = 8 + 14 + 6 + @ceil(self.fonts.width(words, filter_style, p.scale)) + 10;
        const r: Rect = .{ .x = 10, .y = (bar_h - h) / 2, .w = w, .h = h };
        p.box(r, 5, .squircle, if (on) theme.accent.alpha(0.18 + 0.08 * over) else Color.white(0.06 + 0.06 * over));
        const ink = if (on) theme.text else theme.dim.mix(theme.text, over);
        self.icons.draw(&self.fonts.alpha, p, .down, r.x + 15, bar_h / 2, 14, if (on) theme.accent else ink);
        _ = self.fonts.drawText(p, words, filter_style, r.x + 28, centred(bar_h / 2, filter_style.size), ink, null);
        self.hit(.{ .rect = r, .id = id, .action = .toggle_downloaded, .tip = if (on) "Show all videos" else "Show only downloaded videos (Ctrl+D)" });
    }

    fn drawDock(self: *Ui, p: *gfx.Painter, screen: *const Screen) void {
        // paste · eye · bin | speed · gear: 36 px circles, 10 apart, a 1 px divider with `side`
        // on each side of it. Padding is pad_x at both ends, so the ends match.
        const pad_x: f32 = 10;
        const pad_y: f32 = 8;
        const d: f32 = 36;
        const gap: f32 = 10;
        const side: f32 = 8;
        const w = pad_x * 2 + 5 * d + 3 * gap + side * 2 + 1;
        const h = pad_y * 2 + d;
        // 16 in from the window's edges, with a shadow short enough to stay inside the window
        // (a longer one reached its bottom edge and showed as a dark lip under the dock).
        const inset: f32 = 16;
        const box: Rect = .{ .x = self.w - inset - w, .y = self.h - inset - h, .w = w, .h = h };
        p.shadow(box, h / 2, .round, 10, 4, Color.rgba(0x000000, 0.38));
        p.boxBorder(box, h / 2, .round, if (screen.frosted) Color.rgba(0x202223, 0.82) else Color.rgba(0x202223, 0.97), Color.white(0.10), 1);
        self.hit(.{ .rect = box, .id = idOf("dock", ""), .action = null });
        var x = box.x + pad_x + d / 2;
        const cy = box.y + h / 2;
        self.dockButton(p, x, cy, .{ .icon = .paste, .tip = "Add the link on the clipboard (Ctrl+V)", .action = .paste }, false, null);
        x += d + gap;
        const fa = self.frame_arena.allocator();
        const eye_tip = if (screen.tab == .watched) "Back to To watch" else std.fmt.allocPrint(fa, "Show watched ({d})", .{screen.watched_count}) catch "Show watched";
        self.dockButton(p, x, cy, .{ .icon = .eye, .tip = eye_tip, .action = .toggle_tab }, screen.tab == .watched, null);
        x += d + gap;
        const bin_tip = if (screen.tab == .removed) "Back to To watch" else std.fmt.allocPrint(fa, "Show removed ({d}), kept 14 days", .{screen.removed_count}) catch "Show removed";
        self.dockButton(p, x, cy, .{ .icon = .trash, .tip = bin_tip, .action = .toggle_removed }, screen.tab == .removed, null);
        x += d / 2 + side;
        p.box(.{ .x = x, .y = cy - 11, .w = 1, .h = 22 }, 0, .squircle, theme.line);
        x += 1 + side + d / 2;
        self.dockButton(p, x, cy, .{ .icon = .play, .tip = if (screen.speed_half) "Half speed (click for full)" else "Full speed (click for half)", .action = .toggle_speed }, false, if (screen.speed_half) "H" else "F");
        x += d + gap;
        self.drawSearch(p, screen, box);
        if (self.settings_open) self.drawSettings(p, screen, box);
        self.dockButton(p, x, cy, .{ .icon = .gear, .tip = "Options", .action = .toggle_settings }, self.settings_open, null);
    }

    /// The search box, bottom left: a round button that opens into a field as wide as the room
    /// left of the dock. Typing goes to it while it is open (the app sends the keys).
    fn drawSearch(self: *Ui, p: *gfx.Painter, screen: *const Screen, dock: Rect) void {
        const inset: f32 = 16;
        const h = dock.h;
        const d: f32 = 36;
        const pad = (h - d) / 2;
        const typed = screen.search;
        const room = dock.x - 12 - inset;
        const w: f32 = if (typed != null) @max(h, @min(420, room)) else h;
        const box: Rect = .{ .x = inset, .y = dock.y, .w = w, .h = h };
        p.shadow(box, h / 2, .round, 10, 4, Color.rgba(0x000000, 0.38));
        p.boxBorder(box, h / 2, .round, if (screen.frosted) Color.rgba(0x202223, 0.82) else Color.rgba(0x202223, 0.97), Color.white(0.10), 1);
        self.hit(.{ .rect = box, .id = search_id, .action = null });
        const cy = box.y + h / 2;
        const cx = box.x + pad + d / 2;
        self.dockButton(p, cx, cy, .{ .icon = .search, .tip = if (typed != null) "Close the search (Esc)" else "Search (Ctrl+F or /)", .action = .toggle_search }, typed != null, null);
        const q = (typed orelse return).text;
        var right = box.x + box.w - pad;
        if (q.len > 0) {
            // Clear: a small round × at the right end.
            const ccx = right - 14;
            const id = idOf("search-clear", "");
            const shown = self.react(id);
            const look = controls_mod.look(colors.clear, shown);
            drawCircle(p, ccx, cy, 12, look);
            self.icons.draw(&self.fonts.alpha, p, .close, ccx, cy, 14, look.text.mix(theme.text, shown.hover));
            self.hit(.{ .rect = .{ .x = ccx - 14, .y = cy - 14, .w = 28, .h = 28 }, .id = id, .action = .clear_search, .tip = "Clear (Ctrl+U)", .round = true });
            right = ccx - 14 - 8;
            // How many match, faint, left of it.
            const count = std.fmt.allocPrint(self.frame_arena.allocator(), "{d}", .{screen.found}) catch "";
            const cw = self.fonts.width(count, sub_style, p.scale);
            if (right - cw > cx + d) {
                _ = self.fonts.drawText(p, count, sub_style, right - cw, centred(cy, 11), theme.faint, null);
                right -= cw + 10;
            }
        }
        const left = cx + d / 2 + 10;
        const room_w = right - left;
        if (room_w < 20) return;
        self.search_x = left;
        self.search_from = 0;
        self.search_scale = p.scale;
        if (q.len == 0) {
            _ = self.fonts.drawText(p, screen.search_hint, body_style, left, centred(cy, 13), theme.faint, room_w);
            p.box(.{ .x = left, .y = cy - 8, .w = 1.5, .h = 16 }, 0, .squircle, theme.accent);
            return;
        }
        // Too long to fit: what is before the caret shows, and what still fits behind it.
        const caret = typed.?.caret;
        const from = caret - self.fitting(q[0..caret], room_w - 4, p.scale, .end).len;
        const shown = self.fitting(q[from..], room_w - 4, p.scale, .start);
        self.search_from = from;
        const picked = typed.?.picked;
        if (picked[0] != picked[1]) {
            const a = self.fonts.width(shown[0 .. std.math.clamp(picked[0], from, from + shown.len) - from], body_style, p.scale);
            const b = self.fonts.width(shown[0 .. std.math.clamp(picked[1], from, from + shown.len) - from], body_style, p.scale);
            p.box(.{ .x = left + a, .y = cy - 9, .w = b - a, .h = 18 }, 2, .round, theme.accent.alpha(0.35));
        }
        _ = self.fonts.drawText(p, shown, body_style, left, centred(cy, 13), theme.text, null);
        if (picked[0] != picked[1]) return;
        // After the last letter with a little air, else in the middle between two.
        const air: f32 = if (caret == q.len) 1 else -0.75;
        const caret_x = left + self.fonts.width(q[from..caret], body_style, p.scale) + air;
        p.box(.{ .x = caret_x, .y = cy - 8, .w = 1.5, .h = 16 }, 0, .squircle, theme.accent);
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

    fn dockButton(self: *Ui, p: *gfx.Painter, cx: f32, cy: f32, b: Button, on: bool, letter: ?[]const u8) void {
        const id = idOf("dock-button", @tagName(b.action));
        const rect: Rect = .{ .x = cx - 18, .y = cy - 18, .w = 36, .h = 36 };
        const half = if (letter) |l| l[0] == 'H' else false;
        // The speed is solid green F or an outlined H; the gear turns pale, not green, when open.
        const look = controls_mod.look(if (letter != null)
            (if (half) colors.half else colors.primary)
        else if (on)
            (if (b.action == .toggle_settings) colors.open else colors.primary)
        else
            colors.normal, self.react(id));
        drawCircle(p, cx, cy, 18, look);
        if (letter) |l| {
            const style: Style = .{ .size = 14, .weight = .bold };
            const lw = self.fonts.width(l, style, p.scale);
            _ = self.fonts.drawText(p, l, style, cx - lw / 2, centred(cy, style.size), look.text, null);
        } else self.icons.draw(&self.fonts.alpha, p, b.icon, cx, cy, 18, look.text);
        self.hit(.{ .rect = rect, .id = id, .action = b.action, .tip = b.tip, .round = true });
    }

    fn drawSettings(self: *Ui, p: *gfx.Painter, screen: *const Screen, dock: Rect) void {
        const w: f32 = @min(336, self.w - 24);
        const rows: f32 = 8;
        // In a short window the rows get smaller (one line each when tight), so every option
        // stays inside the window, above the dock.
        const room = dock.y - 8 - 8;
        const row_h = settingsRowHeight(room, rows);
        const compact = row_h < 40;
        const h: f32 = 12 + rows * row_h + 2 * 9;
        const box: Rect = .{ .x = dock.x + dock.w - w, .y = @max(8, dock.y - 8 - h), .w = w, .h = h };
        p.shadow(box, 24, .squircle, 18, 12, Color.rgba(0x000000, 0.5));
        p.boxBorder(box, 24, .squircle, Color.hex(0x1c1e1f), Color.white(0.10), 1);
        self.hit(.{ .rect = box, .id = idOf("settings-box", ""), .action = null });
        var y = box.y + 6;
        const x = box.x + 6;
        const iw = w - 12;
        const Value = union(enum) { plain: []const u8, link: Action, group };
        const Item = struct { label: []const u8, sub: []const u8, value: Value, words: []const u8 = "" };
        const items = [_]Item{
            .{ .label = "Speed", .sub = screen.half_words, .value = .{ .plain = screen.speed_words } },
            .{ .label = "Videos", .sub = screen.disk_words, .value = .{ .link = .open_videos }, .words = "Open" },
            .{ .label = "Group the list", .sub = "Newest first, always", .value = .group },
            .{ .label = "Quality", .sub = "Up to 1080p; smallest file at that size", .value = .{ .plain = "1080p" } },
            .{ .label = "Keep watched videos", .sub = "Then the file is deleted, the entry stays", .value = .{ .plain = "14 days" } },
            .{ .label = "Sponsor parts", .sub = "Marked as chapters, never cut", .value = .{ .plain = "Mark" } },
            .{ .label = "Links file", .sub = screen.links_path, .value = .{ .link = .open_links }, .words = "Open" },
            .{ .label = "yt-dlp", .sub = screen.ytdlp_words, .value = if (screen.ytdlp_busy) .{ .plain = "…" } else .{ .link = .update_ytdlp }, .words = "Update" },
        };
        for (items, 0..) |item, i| {
            if (i == 3 or i == 7) {
                p.box(.{ .x = box.x + 12, .y = y + 4, .w = w - 24, .h = 1 }, 0, .squircle, theme.line);
                y += 9;
            }
            const ir: Rect = .{ .x = x, .y = y, .w = iw, .h = row_h };
            const id = idOf("setting", item.label);
            const look = controls_mod.look(if (item.value == .link) colors.setting else colors.still, self.react(id));
            if (look.fill.a > 0) p.box(ir, 15, .squircle, look.fill);
            // Under the segments' hits, which are found first.
            if (item.value != .link) self.hit(.{ .rect = ir, .id = id, .action = null });
            // The value on the right, then the label in what is left.
            var value_w: f32 = 0;
            switch (item.value) {
                .plain => |words| {
                    value_w = self.fonts.width(words, bold_body, p.scale);
                    _ = self.fonts.drawText(p, words, bold_body, ir.x + ir.w - 10 - value_w, centred(ir.y + ir.h / 2, 13), theme.text, null);
                },
                .link => |a| {
                    value_w = self.fonts.width(item.words, bold_body, p.scale);
                    _ = self.fonts.drawText(p, item.words, bold_body, ir.x + ir.w - 10 - value_w, centred(ir.y + ir.h / 2, 13), theme.accent, null);
                    self.hit(.{ .rect = ir, .id = id, .action = a });
                },
                .group => value_w = self.drawSegments(p, screen.group, ir.x + ir.w - 10, ir.y + ir.h / 2, @min(28, row_h - 4)),
            }
            const lw = ir.w - 20 - value_w - 10;
            if (compact) {
                _ = self.fonts.drawText(p, item.label, body_style, ir.x + 10, centred(ir.y + ir.h / 2, 13), theme.text, lw);
            } else {
                // Label over its explanation, the pair centred on the row.
                const first = fonts_mod.centredBaselines(ir.y + ir.h / 2, 13, 16);
                _ = self.fonts.drawText(p, item.label, body_style, ir.x + 10, first, theme.text, lw);
                _ = self.fonts.drawText(p, item.sub, sub_style, ir.x + 10, first + 16, theme.faint, lw);
            }
            y += row_h;
        }
    }

    /// How tall each options row is with `room` (logical pixels) for `rows` of them: 50 when it
    /// fits, down to 26 (one line each) in the smallest window.
    fn settingsRowHeight(room: f32, rows: f32) f32 {
        return std.math.clamp(@floor((room - 12 - 2 * 9) / rows), 26, 50);
    }

    /// None · Channel · Date, right-aligned at `right`, `bh` tall. Returns its width.
    fn drawSegments(self: *Ui, p: *gfx.Painter, group: order.Group, right: f32, cy: f32, bh: f32) f32 {
        const style: Style = .{ .size = 12, .weight = .semibold };
        const words = [_][]const u8{ "None", "Channel", "Date" };
        const groups = [_]order.Group{ .none, .channel, .date };
        var widths: [3]f32 = undefined;
        var total: f32 = 4 + 2 * 2;
        for (words, 0..) |word, i| {
            widths[i] = self.fonts.width(word, style, p.scale) + 18;
            total += widths[i];
        }
        const box: Rect = .{ .x = right - total, .y = cy - bh / 2, .w = total, .h = bh };
        p.boxBorder(box, 12, .squircle, Color.white(0.06), theme.line, 1);
        var x = box.x + 3;
        for (words, groups, 0..) |word, g, i| {
            const r: Rect = .{ .x = x, .y = box.y + 3, .w = widths[i], .h = bh - 6 };
            const id = idOf("segment", word);
            const shown = self.react(id);
            // The chosen one has nothing more to do: it stays as it is.
            const look = controls_mod.look(if (g == group) colors.primary else colors.segment, if (g == group) .{} else shown);
            if (look.fill.a > 0) p.box(r, 9, .squircle, look.fill);
            _ = self.fonts.drawText(p, word, style, r.x + 9, centred(r.y + r.h / 2, 12), look.text, null);
            self.hit(.{ .rect = r, .id = id, .action = .{ .group = g } });
            x += widths[i] + 2;
        }
        return total;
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
        const a = @min(in, out);
        const words_w = self.fonts.width(t.words, body_style, p.scale);
        const undo_w: f32 = if (t.undo) self.fonts.width("Undo", bold_body, p.scale) + 14 else 0;
        const max_words = self.w - 48 - 28 - undo_w;
        // Too long for one line (a narrow window): break it at a space, onto two.
        var first: []const u8 = t.words;
        var second: []const u8 = "";
        if (words_w > max_words) {
            var i = t.words.len;
            while (std.mem.findScalarLast(u8, t.words[0..i], ' ')) |sp| : (i = sp) {
                if (self.fonts.width(t.words[0..sp], body_style, p.scale) <= max_words) {
                    first = t.words[0..sp];
                    second = t.words[sp + 1 ..];
                    break;
                }
            }
        }
        const line_w = if (second.len == 0) words_w else @max(
            self.fonts.width(first, body_style, p.scale),
            self.fonts.width(second, body_style, p.scale),
        );
        const w = @min(line_w, max_words) + 28 + undo_w;
        const h: f32 = if (second.len == 0) 36 else 56;
        const box: Rect = .{ .x = (self.w - w) / 2, .y = self.h - 84 - h + (1 - in) * 6, .w = w, .h = h };
        const saved = p.opacity;
        p.opacity *= a;
        defer p.opacity = saved;
        p.shadow(box, 18, .squircle, 16, 10, Color.rgba(0x000000, 0.4));
        p.boxBorder(box, 18, .squircle, Color.rgba(0x1e2021, 0.95), theme.line, 1);
        // It lies over the list: a click on it isn't a click on the row under it.
        self.hit(.{ .rect = box, .id = idOf("toast", ""), .action = null });
        const line1 = if (second.len == 0) centred(box.y + h / 2, 13) else fonts_mod.centredBaselines(box.y + h / 2, 13, 20);
        _ = self.fonts.drawText(p, first, body_style, box.x + 14, line1, theme.text, max_words);
        if (second.len > 0) _ = self.fonts.drawText(p, second, body_style, box.x + 14, line1 + 20, theme.text, max_words);
        if (t.undo) {
            const ux = box.x + box.w - 14 - (undo_w - 14);
            const id = idOf("undo", "");
            const shown = self.react(id);
            const words = theme.accent.mix(Color.hex(0xb5d88f), shown.hover).alpha(1 - 0.25 * shown.press);
            _ = self.fonts.drawText(p, "Undo", bold_body, ux, centred(box.y + h / 2, 13), words, null);
            self.hit(.{ .rect = .{ .x = ux - 8, .y = box.y, .w = undo_w + 2, .h = h }, .id = id, .action = .undo });
        }
    }

    fn drawTip(self: *Ui, p: *gfx.Painter) void {
        if (self.hot == 0 or self.pressed != 0) return;
        // The same one tipDeadline waits for: a place can be hit twice, once without words.
        const h = for (self.hits.items) |*hh| {
            if (hh.id == self.hot and hh.tip.len > 0) break hh;
        } else return;
        if (self.now < self.hot_since + 650 * std.time.ns_per_ms) return;
        const words = h.tip;
        const style: Style = .{ .size = 12 };
        const tw = @min(self.fonts.width(words, style, p.scale), self.w - 40);
        const bw = tw + 20;
        const bh: f32 = 26;
        var x = h.rect.x + h.rect.w / 2 - bw / 2;
        x = std.math.clamp(x, 8, self.w - 8 - bw);
        // Below the button, or above if that would leave the window.
        var y = h.rect.y + h.rect.h + 6;
        if (y + bh > self.h - 8) y = h.rect.y - 6 - bh;
        const box: Rect = .{ .x = x, .y = y, .w = bw, .h = bh };
        p.shadow(box, 12, .squircle, 10, 6, Color.rgba(0x000000, 0.35));
        p.boxBorder(box, 12, .squircle, Color.rgba(0x26292a, 0.97), Color.white(0.09), 1);
        _ = self.fonts.drawText(p, words, style, box.x + 10, centred(box.y + box.h / 2, 12), theme.text, tw);
        self.tip_shown = self.hot;
    }
};

test "the window's edge is its glass with the highlight over it, not see-through" {
    const t = std.testing;
    inline for (.{ theme.glass, theme.glass_solid }) |glass| {
        const e = Ui.edge.over(glass);
        // At least as solid as the glass: a bright desktop can't show through as a line.
        try t.expectApproxEqAbs(glass.a + Ui.edge.a * (1 - glass.a), e.a, 1e-6);
        try t.expect(e.a >= glass.a);
        // A little lighter than the glass, as it was meant to read.
        try t.expect(e.r > glass.r and e.g > glass.g and e.b > glass.b);
        try t.expect(e.r < glass.r + 0.12);
    }
    // Over nothing, the colour on top unchanged; nothing over nothing, clear.
    try t.expectEqual(Ui.edge, Ui.edge.over(gfx.clear));
    try t.expectEqual(gfx.clear, gfx.clear.over(gfx.clear));
}

test "the options fit between the top and the dock in the smallest window" {
    const window_h: f32 = 320; // window.min_height
    const dock_y = window_h - 16 - 52;
    const row_h = Ui.settingsRowHeight(dock_y - 16, 8);
    const h = 12 + 8 * row_h + 2 * 9;
    try std.testing.expect(dock_y - 8 - h >= 6);
    // A roomy window keeps the full two-line rows.
    try std.testing.expectEqual(@as(f32, 50), Ui.settingsRowHeight(660 - 16 - 52 - 16, 8));
}

/// A `Ui` with two round buttons and a box under them, as a drawn frame leaves it.
fn testUi(gpa: std.mem.Allocator) !Ui {
    var ui: Ui = .init(gpa, undefined);
    errdefer ui.deinit();
    ui.now = 10 * std.time.ns_per_s;
    ui.list_rect = .{ .x = 0, .y = 0, .w = 400, .h = 300 };
    try ui.hits.append(gpa, .{ .rect = .{ .x = 0, .y = 0, .w = 200, .h = 60 }, .id = 9, .action = null });
    try ui.hits.append(gpa, .{ .rect = .{ .x = 10, .y = 10, .w = 38, .h = 38 }, .id = 1, .action = .paste, .tip = "Paste", .round = true });
    try ui.hits.append(gpa, .{ .rect = .{ .x = 60, .y = 10, .w = 38, .h = 38 }, .id = 2, .action = .toggle_tab, .round = true });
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
    try t.expectEqual(Action.toggle_tab, ui.button(79, 29, false, false).action.?);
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
