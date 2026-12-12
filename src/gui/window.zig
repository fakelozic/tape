//! The window: a Wayland toplevel drawn with EGL, with no title bar (tape draws everything),
//! frosted by the compositor (ext-background-effect), with its own soft shadow and squircle
//! corners while it floats. It turns the seat's pointer, keyboard and clipboard into `Input`s.
//!
//! Sizes here are logical pixels unless they say otherwise. The surface is the window plus a
//! margin for the shadow on every side; the margin is input only near the window's edge, where it
//! resizes.

const std = @import("std");
const zui = @import("zui");
const wl = @import("wl.zig");
const egl = @import("egl.zig");
const load = @import("load.zig");
const why = @import("../why.zig");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const squircle_exponent = @import("gfx.zig").squircle_exponent;
const linux = std.os.linux;
const p = wl.p;
const Proxy = wl.Proxy;

/// Room around the window for its shadow, while it floats.
pub const margin: i32 = 36;
/// How far outside the window's edge a press resizes it.
const grip: i32 = 10;
pub const min_width: i32 = 360;
pub const min_height: i32 = 320;

pub const Input = union(enum) {
    motion: struct { x: f32, y: f32 },
    leave,
    button: struct { x: f32, y: f32, button: u32, pressed: bool, serial: u32 },
    /// Logical pixels; positive is down / right. `wheel` for a mouse wheel's clicks.
    scroll: struct { dx: f32, dy: f32, wheel: bool },
    key: Key,
    focus: bool,
    /// The size or scale changed.
    resized,
    /// Text that was on the clipboard when `paste()` asked for it (or dropped on the window).
    /// Owned by the window until the next `next()`.
    text: struct { bytes: []const u8, dropped: bool },
    close,
};

pub const Key = struct {
    sym: u32,
    pressed: bool,
    repeat: bool = false,
    ctrl: bool,
    shift: bool,
    alt: bool,
    /// What a shortcut knows the key by: its Latin letter, in lower case, in this layout or
    /// another of the person's (with Russian and US layouts, the key that types "а" is `'f'`,
    /// see `zui.input.xkb.Xkb.label`); with no Latin layout at all, the letter at its position on
    /// a US keyboard; `sym` for any other key.
    shortcut: u32,
    text_buf: [zui.input.xkb.max_text]u8 = undefined,
    text_len: u8 = 0,

    /// Evdev key `code` as `x`'s keymap and state have it now.
    fn of(x: *const zui.input.xkb.Xkb, mods: zui.input.keys.Mods, code: u32, pressed: bool) Key {
        const sym = x.sym(code);
        const label = x.label(code, sym);
        var key: Key = .{
            .sym = sym,
            .shortcut = if (label != 0) label else zui.input.keys.Key.from(code).letter() orelse sym,
            .pressed = pressed,
            .ctrl = mods.ctrl,
            .shift = mods.shift,
            .alt = mods.alt,
        };
        if (pressed) key.text_len = @intCast(x.text(code, &key.text_buf).len);
        return key;
    }

    /// What it types (UTF-8, nothing for a key that types nothing), for typing into a field.
    /// Check `ctrl` first: with Ctrl held, xkbcommon still gives a Russian letter.
    pub fn text(k: *const Key) []const u8 {
        return k.text_buf[0..k.text_len];
    }
};

pub const button_left: u32 = 0x110;
pub const button_right: u32 = 0x111;
pub const button_middle: u32 = 0x112;
pub const button_back: u32 = 0x116;

pub const Cursor = enum(u32) {
    default = 1,
    pointer = 4,
    move = 13,
    grabbing = 17,
    e_resize = 18,
    n_resize = 19,
    ne_resize = 20,
    nw_resize = 21,
    s_resize = 22,
    se_resize = 23,
    sw_resize = 24,
    w_resize = 25,
    hidden = 0,
};

// ---------------------------------------------------------------------------------------------

const Offer = struct {
    proxy: *Proxy,
    /// The best text type it offers, if any.
    mime: ?[:0]const u8 = null,
};

const text_mimes = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "text/uri-list", "STRING", "TEXT" };

pub const Window = struct {
    gpa: std.mem.Allocator,
    c: wl.Client,
    display: *Proxy,
    registry: *Proxy,
    compositor: ?*Proxy = null,
    wm_base: ?*Proxy = null,
    seat: ?*Proxy = null,
    pointer: ?*Proxy = null,
    keyboard: ?*Proxy = null,
    data_manager: ?*Proxy = null,
    data_device: ?*Proxy = null,
    cursor_manager: ?*Proxy = null,
    cursor_device: ?*Proxy = null,
    fractional_manager: ?*Proxy = null,
    viewporter: ?*Proxy = null,
    decoration_manager: ?*Proxy = null,
    effect_manager: ?*Proxy = null,

    surface: *Proxy = undefined,
    xdg_surface: *Proxy = undefined,
    toplevel: *Proxy = undefined,
    viewport: ?*Proxy = null,
    fractional: ?*Proxy = null,
    effect: ?*Proxy = null,
    decoration: ?*Proxy = null,

    gpu: egl.Gpu = undefined,
    egl_window: ?*anyopaque = null,
    egl_surface: egl.Surface = null,
    wl_egl: *const egl.WlEglApi = undefined,

    /// The window's size (without the shadow margin).
    width: i32 = 860,
    height: i32 = 660,
    /// From the last toplevel configure, applied on the xdg_surface configure after it.
    pending_width: i32 = 0,
    pending_height: i32 = 0,
    pending_states: States = .{},
    states: States = .{},
    configured: bool = false,
    /// Physical pixels per logical one.
    scale: f32 = 1,
    /// For compositors without fractional scaling: wl_surface's integer scale.
    int_scale: i32 = 1,
    buffer_w: i32 = 0,
    buffer_h: i32 = 0,
    /// The blur, opaque and input regions need sending again.
    regions_stale: bool = true,
    blur_available: bool = false,
    /// Every pixel of the window is drawn opaque (the player): no blur behind it, and the
    /// compositor is told so it can skip what is under the window.
    opaque_now: bool = false,
    /// The compositor is KWin (it offers its own globals): see sendRegions.
    kwin: bool = false,

    frame_pending: bool = false,
    /// The frame callback asked for with the last frame, until it is done.
    frame_cb: ?*Proxy = null,
    /// `prepare` claimed the display's fd for reading: `dispatch` reads or cancels.
    read_prepared: bool = false,
    /// What we wrote didn't all go (the socket was full): poll for writing too.
    want_write: bool = false,
    closed: bool = false,
    /// The compositor went away or a protocol error happened.
    broken: bool = false,

    events: std.ArrayList(Input) = .empty,
    /// Text handed out with the last `.text` event.
    text_buf: std.ArrayList(u8) = .empty,

    // Pointer.
    pointer_x: f32 = -1,
    pointer_y: f32 = -1,
    pointer_inside: bool = false,
    enter_serial: u32 = 0,
    cursor: Cursor = .default,
    /// The cursor the app wants where the pointer is; the window overrides it in the grip.
    app_cursor: Cursor = .default,
    /// The serial of the last button press, for moving and resizing.
    press_serial: u32 = 0,
    scroll_dx: f32 = 0,
    scroll_dy: f32 = 0,
    scroll_wheel: bool = false,
    wheel120_x: i32 = 0,
    wheel120_y: i32 = 0,
    /// A press in the margin that resizes, so its release isn't passed on.
    resizing_press: bool = false,

    // Keyboard.
    /// Null without libxkbcommon: no keys then.
    xkb: ?zui.input.xkb.Xkb = null,
    mods: zui.input.keys.Mods = .{},
    focused: bool = false,
    repeat: zui.input.repeat.Repeat = .{ .delay_ms = 400 },

    // Clipboard.
    offers: std.ArrayList(*Offer) = .empty,
    selection: ?*Offer = null,
    drag: ?*Offer = null,
    drag_serial: u32 = 0,
    /// The read end of a clipboard transfer in progress. A drop keeps its offer until the
    /// text is all in: then it is finished (as the protocol asks) and forgotten.
    reading: ?struct { fd: sys.fd_t, dropped: bool, offer: ?*Offer = null } = null,
    incoming: std.ArrayList(u8) = .empty,

    pub const States = struct {
        maximized: bool = false,
        fullscreen: bool = false,
        activated: bool = false,
        tiled: bool = false,
    };

    /// Connects and opens the window. `title` and `app_id` name it for the task bar.
    pub fn open(gpa: std.mem.Allocator, title: [:0]const u8, app_id: [:0]const u8) why.Error!*Window {
        const c = try wl.Client.get();
        const display = c.api.wl_display_connect(null) orelse
            return why.fail(.library, "can't reach the Wayland compositor (is WAYLAND_DISPLAY set?)", .{});
        // On failure, everything below goes in reverse; the connection last, so nothing more
        // is dispatched to the `self` that is freed.
        errdefer c.api.wl_display_disconnect(display);
        const self = gpa.create(Window) catch return why.fail(.library, "out of memory", .{});
        self.* = .{ .gpa = gpa, .c = c, .display = display, .registry = undefined };
        errdefer gpa.destroy(self);
        self.registry = p.wl_display.get_registry(c, display) catch return why.fail(.library, "out of memory", .{});
        c.listen(self.registry, p.wl_registry, self, onRegistry);
        if (c.api.wl_display_roundtrip(display) < 0) return why.fail(.library, "the compositor hung up", .{});
        const compositor = self.compositor orelse return why.fail(.library, "the compositor has no wl_compositor", .{});
        const wm_base = self.wm_base orelse return why.fail(.library, "the compositor has no xdg_wm_base (not a desktop?)", .{});
        self.wl_egl = try egl.WlEgl.get();
        var no_keys: [256]u8 = undefined;
        if (zui.input.xkb.load(&no_keys)) |api| {
            self.xkb = .{ .api = api };
        } else log.warn("keyboard.none", std.mem.sliceTo(&no_keys, 0));

        self.surface = p.wl_compositor.create_surface(c, compositor) catch return why.fail(.library, "out of memory", .{});
        errdefer p.wl_surface.destroy(c, self.surface);
        c.listen(self.surface, p.wl_surface, self, onSurface);
        self.xdg_surface = p.xdg_wm_base.get_xdg_surface(c, wm_base, self.surface) catch return why.fail(.library, "out of memory", .{});
        errdefer p.xdg_surface.destroy(c, self.xdg_surface);
        c.listen(self.xdg_surface, p.xdg_surface, self, onXdgSurface);
        self.toplevel = p.xdg_surface.get_toplevel(c, self.xdg_surface) catch return why.fail(.library, "out of memory", .{});
        errdefer p.xdg_toplevel.destroy(c, self.toplevel);
        c.listen(self.toplevel, p.xdg_toplevel, self, onToplevel);
        p.xdg_toplevel.set_title(c, self.toplevel, title);
        p.xdg_toplevel.set_app_id(c, self.toplevel, app_id);
        p.xdg_toplevel.set_min_size(c, self.toplevel, min_width, min_height);
        if (self.decoration_manager) |dm| {
            self.decoration = p.zxdg_decoration_manager_v1.get_toplevel_decoration(c, dm, self.toplevel) catch null;
            if (self.decoration) |d| p.zxdg_toplevel_decoration_v1.set_mode(c, d, p.zxdg_toplevel_decoration_v1.Mode.client_side);
        }
        if (self.fractional_manager) |fm| if (self.viewporter) |vp| {
            self.fractional = p.wp_fractional_scale_manager_v1.get_fractional_scale(c, fm, self.surface) catch null;
            if (self.fractional) |f| c.listen(f, p.wp_fractional_scale_v1, self, onFractional);
            self.viewport = p.wp_viewporter.get_viewport(c, vp, self.surface) catch null;
        };
        if (self.effect_manager) |em| {
            self.effect = p.ext_background_effect_manager_v1.get_background_effect(c, em, self.surface) catch null;
        }
        errdefer self.destroyExtras();
        // The first commit has no buffer: the compositor answers with the first configure.
        p.wl_surface.commit(c, self.surface);
        while (!self.configured and !self.broken) {
            if (c.api.wl_display_dispatch_pending(display) < 0) {
                self.broken = true;
                break;
            }
            if (self.configured) break;
            if (c.api.wl_display_roundtrip(display) < 0) {
                self.broken = true;
                break;
            }
        }
        if (self.broken) return why.fail(.library, "the compositor hung up before showing the window", .{});

        self.gpu = try egl.Gpu.init(egl.platform_wayland, display);
        errdefer self.gpu.deinit();
        self.resizeBuffer();
        self.egl_window = self.wl_egl.wl_egl_window_create(self.surface, self.buffer_w, self.buffer_h) orelse
            return why.fail(.library, "can't make an EGL window", .{});
        errdefer {
            self.wl_egl.wl_egl_window_destroy(self.egl_window.?);
            self.egl_window = null;
        }
        self.egl_surface = try self.gpu.windowSurface(self.egl_window.?);
        return self;
    }

    /// The surface's add-ons (blur, scaling, decoration), made in `open` after the toplevel.
    fn destroyExtras(self: *Window) void {
        const c = self.c;
        if (self.effect) |e| p.ext_background_effect_surface_v1.destroy(c, e);
        if (self.viewport) |v| p.wp_viewport.destroy(c, v);
        if (self.fractional) |f| p.wp_fractional_scale_v1.destroy(c, f);
        if (self.decoration) |d| p.zxdg_toplevel_decoration_v1.destroy(c, d);
        self.effect = null;
        self.viewport = null;
        self.fractional = null;
        self.decoration = null;
    }

    pub fn close(self: *Window) void {
        const c = self.c;
        if (self.read_prepared) c.api.wl_display_cancel_read(self.display);
        self.read_prepared = false;
        if (self.reading) |r| {
            sys.close(r.fd);
            self.reading = null;
        }
        _ = self.gpu.egl.eglMakeCurrent(self.gpu.display, null, null, null);
        if (self.egl_surface) |s| _ = self.gpu.egl.eglDestroySurface(self.gpu.display, s);
        if (self.egl_window) |w| self.wl_egl.wl_egl_window_destroy(w);
        self.gpu.deinit();
        self.destroyExtras();
        p.xdg_toplevel.destroy(c, self.toplevel);
        p.xdg_surface.destroy(c, self.xdg_surface);
        p.wl_surface.destroy(c, self.surface);
        _ = c.api.wl_display_flush(self.display);
        c.api.wl_display_disconnect(self.display);
        for (self.offers.items) |o| self.gpa.destroy(o);
        self.offers.deinit(self.gpa);
        self.events.deinit(self.gpa);
        self.text_buf.deinit(self.gpa);
        self.incoming.deinit(self.gpa);
        if (self.xkb) |*x| x.deinit();
        self.gpa.destroy(self);
    }

    pub fn fd(self: *const Window) sys.fd_t {
        return self.c.api.wl_display_get_fd(self.display);
    }

    /// Whether the window floats (and so has its shadow and rounded corners).
    pub fn floating(self: *const Window) bool {
        return !(self.states.maximized or self.states.fullscreen or self.states.tiled);
    }

    pub fn marginNow(self: *const Window) i32 {
        return if (self.floating()) margin else 0;
    }

    /// The whole surface, logical pixels.
    pub fn surfaceWidth(self: *const Window) i32 {
        return self.width + 2 * self.marginNow();
    }

    pub fn surfaceHeight(self: *const Window) i32 {
        return self.height + 2 * self.marginNow();
    }

    fn resizeBuffer(self: *Window) void {
        const sw = self.surfaceWidth();
        const sh = self.surfaceHeight();
        if (self.viewport != null) {
            self.buffer_w = @intFromFloat(@round(@as(f32, @floatFromInt(sw)) * self.scale));
            self.buffer_h = @intFromFloat(@round(@as(f32, @floatFromInt(sh)) * self.scale));
        } else {
            self.buffer_w = sw * self.int_scale;
            self.buffer_h = sh * self.int_scale;
            self.scale = @floatFromInt(self.int_scale);
        }
        if (self.egl_window) |w| self.wl_egl.wl_egl_window_resize(w, self.buffer_w, self.buffer_h, 0, 0);
    }

    // -----------------------------------------------------------------------------------------
    // The loop's side.

    /// Before polling (libwayland's way): handles what is already queued (EGL may have read
    /// our events while swapping, so the fd says nothing of them), claims the fd for reading,
    /// and sends what we wrote. Then poll `fd()` for `pollEvents()`, then `dispatch`. Nothing
    /// else may read the display in between. Input may have arrived: look at `next` before
    /// sleeping.
    pub fn prepare(self: *Window) void {
        if (self.broken or self.read_prepared) return;
        const api = self.c.api;
        while (api.wl_display_prepare_read(self.display) != 0) {
            if (api.wl_display_dispatch_pending(self.display) < 0) {
                self.broken = true;
                return;
            }
        }
        self.read_prepared = true;
        self.want_write = false;
        if (api.wl_display_flush(self.display) < 0) {
            // EAGAIN: the socket is full; the rest goes when poll says it can.
            if (std.c._errno().* == @backingInt(linux.E.AGAIN)) {
                self.want_write = true;
            } else {
                self.broken = true;
                api.wl_display_cancel_read(self.display);
                self.read_prepared = false;
            }
        }
    }

    /// What to poll `fd()` for after `prepare`.
    pub fn pollEvents(self: *const Window) i16 {
        return linux.POLL.IN | (if (self.want_write) @as(i16, linux.POLL.OUT) else 0);
    }

    /// After polling: reads what came (or gives the fd back) and handles it. `revents` is what
    /// poll said of `fd()`.
    pub fn dispatch(self: *Window, revents: i16) void {
        const api = self.c.api;
        if (self.read_prepared) {
            self.read_prepared = false;
            if (revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
                if (api.wl_display_read_events(self.display) < 0) self.broken = true;
            } else api.wl_display_cancel_read(self.display);
        }
        if (self.broken) return;
        if (revents & linux.POLL.OUT != 0) {
            if (api.wl_display_flush(self.display) < 0 and std.c._errno().* != @backingInt(linux.E.AGAIN)) self.broken = true;
        }
        if (api.wl_display_dispatch_pending(self.display) < 0) self.broken = true;
        if (api.wl_display_get_error(self.display) != 0) self.broken = true;
    }

    /// Whether input is waiting in `next`: then the loop mustn't sleep.
    pub fn hasInput(self: *const Window) bool {
        return self.events.items.len > 0;
    }

    /// The next input, if any. A `.text`'s bytes stay good until the next call.
    pub fn next(self: *Window) ?Input {
        if (self.events.items.len == 0) return null;
        return self.events.orderedRemove(0);
    }

    fn push(self: *Window, e: Input) void {
        self.events.append(self.gpa, e) catch {};
    }

    /// Whether a frame can be drawn now (the compositor is ready for one).
    pub fn canDraw(self: *const Window) bool {
        return self.configured and !self.frame_pending and !self.closed;
    }

    /// Makes the context current and says the buffer's size. Then draw, then `present`.
    pub fn begin(self: *Window) struct { w: u32, h: u32, scale: f32 } {
        _ = self.gpu.egl.eglMakeCurrent(self.gpu.display, self.egl_surface, self.egl_surface, self.gpu.context);
        return .{ .w = @intCast(self.buffer_w), .h = @intCast(self.buffer_h), .scale = self.scale };
    }

    /// Shows the frame: asks to hear when the next can be drawn, then swaps (which commits).
    pub fn present(self: *Window, squircle_radius: f32) void {
        const c = self.c;
        const cb = p.wl_surface.frame(c, self.surface) catch null;
        if (cb) |cbp| {
            c.listen(cbp, p.wl_callback, self, onFrame);
            self.frame_pending = true;
            self.frame_cb = cbp;
        }
        if (self.viewport) |v| {
            p.wp_viewport.set_destination(c, v, self.surfaceWidth(), self.surfaceHeight());
        } else {
            p.wl_surface.set_buffer_scale(c, self.surface, self.int_scale);
        }
        const m = self.marginNow();
        p.xdg_surface.set_window_geometry(c, self.xdg_surface, m, m, self.width, self.height);
        if (self.regions_stale) {
            self.regions_stale = false;
            self.sendRegions(squircle_radius);
        }
        if (!self.gpu.swap(self.egl_surface)) {
            log.warnf("window.swap_failed", "0x{x}", .{self.gpu.egl.eglGetError()});
            // Nothing was committed, so that callback never comes: without this, no frame
            // would ever be drawn again.
            if (self.frame_cb) |f| c.destroy(f);
            self.frame_cb = null;
            self.frame_pending = false;
        }
    }

    /// The player shows (or no longer does): see `opaque_now`.
    pub fn setOpaque(self: *Window, on: bool) void {
        if (on == self.opaque_now) return;
        self.opaque_now = on;
        self.regions_stale = true;
    }

    fn sendRegions(self: *Window, radius: f32) void {
        const c = self.c;
        const compositor = self.compositor orelse return;
        const m = self.marginNow();
        // Input: the window and a grip around it, so the shadow doesn't catch clicks.
        if (p.wl_compositor.create_region(c, compositor)) |input| {
            const g: i32 = if (self.floating()) grip else 0;
            p.wl_region.add(c, input, m - g, m - g, self.width + 2 * g, self.height + 2 * g);
            p.wl_surface.set_input_region(c, self.surface, input);
            p.wl_region.destroy(c, input);
        } else |_| {}
        const r: i32 = if (self.floating()) @intFromFloat(@ceil(radius)) else 0;
        // Opaque: the window's shape in surface coordinates (past the shadow margin; only the blur
        // has KWin's quirk below). None when the list shows: its glass lets the desktop through.
        if (!self.opaque_now) {
            p.wl_surface.set_opaque_region(c, self.surface, null);
        } else if (p.wl_compositor.create_region(c, compositor)) |solid| {
            addShape(c, solid, m, m, self.width, self.height, r, true);
            p.wl_surface.set_opaque_region(c, self.surface, solid);
            p.wl_region.destroy(c, solid);
        } else |_| {}
        // Blur: the window's shape, a strip per row where the corners curve. KWin (6.8) reads this
        // region from the window's own top-left (its window geometry), not the surface's as the
        // protocol says, and cuts it to the window: given with the shadow margin, the blur moved
        // down and right by the margin, leaving sharp strips at the top and left and a square
        // bottom-right corner. tests/window/kwin_blur.py checks it on a real KWin. Elsewhere, as
        // the protocol says: from the surface's corner, so past the margin.
        const effect = self.effect orelse return;
        // Behind the opaque video it would be blurred for nothing, every frame: none.
        if (self.opaque_now) return p.ext_background_effect_surface_v1.set_blur_region(c, effect, null);
        const o: i32 = if (self.kwin) 0 else m;
        const region = p.wl_compositor.create_region(c, compositor) catch return;
        defer p.wl_region.destroy(c, region);
        addShape(c, region, o, o, self.width, self.height, r, false);
        p.ext_background_effect_surface_v1.set_blur_region(c, effect, region);
    }

    /// Adds the window's squircle (`w`×`h` at `x`, `y`, corners of radius `r`) to `region`, a
    /// strip per row where the corners curve. `solid`: only what is certainly opaque, so a pixel
    /// in from a rounded window's edge (anti-aliased, at any scale) and each corner row as narrow
    /// as its top edge (the curve's widest point in it); otherwise the row's middle.
    fn addShape(c: wl.Client, region: *Proxy, x: i32, y: i32, w: i32, h: i32, r: i32, solid: bool) void {
        const e: i32 = if (solid and r > 0) 1 else 0;
        if (w - 2 * e <= 0 or h - 2 * r <= 0) return;
        if (r == 0) return p.wl_region.add(c, region, x, y, w, h);
        p.wl_region.add(c, region, x + e, y + r, w - 2 * e, h - 2 * r);
        var row: i32 = e;
        while (row < r) : (row += 1) {
            const at: f32 = @as(f32, @floatFromInt(row)) + (if (solid) @as(f32, 0) else 0.5);
            const inset = cornerInset(@floatFromInt(r), at) + e;
            if (w - 2 * inset <= 0) continue;
            p.wl_region.add(c, region, x + inset, y + row, w - 2 * inset, 1);
            p.wl_region.add(c, region, x + inset, y + h - 1 - row, w - 2 * inset, 1);
        }
    }

    /// Asks the compositor to move the window with the pointer (after a press on empty space).
    pub fn startMove(self: *Window) void {
        if (self.seat) |s| p.xdg_toplevel.move(self.c, self.toplevel, s, self.press_serial);
    }

    /// Makes a floating window `w`×`h` (logical, without the shadow), at least the smallest
    /// size. False when the desktop decides the size (maximized, fullscreen, snapped).
    pub fn setSize(self: *Window, w: i32, h: i32) bool {
        if (!self.floating()) return false;
        self.width = @max(min_width, w);
        self.height = @max(min_height, h);
        self.regions_stale = true;
        self.resizeBuffer();
        self.push(.resized);
        return true;
    }

    pub fn toggleMaximized(self: *Window) void {
        if (self.states.maximized) p.xdg_toplevel.unset_maximized(self.c, self.toplevel) else p.xdg_toplevel.set_maximized(self.c, self.toplevel);
    }

    pub fn setFullscreen(self: *Window, on: bool) void {
        if (on) p.xdg_toplevel.set_fullscreen(self.c, self.toplevel, null) else p.xdg_toplevel.unset_fullscreen(self.c, self.toplevel);
    }

    pub fn minimize(self: *Window) void {
        p.xdg_toplevel.set_minimized(self.c, self.toplevel);
    }

    pub fn setCursor(self: *Window, cursor: Cursor) void {
        if (cursor == self.cursor) return;
        self.cursor = cursor;
        self.applyCursor();
    }

    fn applyCursor(self: *Window) void {
        if (!self.pointer_inside) return;
        if (self.cursor == .hidden) {
            if (self.pointer) |ptr| p.wl_pointer.set_cursor(self.c, ptr, self.enter_serial, null, 0, 0);
            return;
        }
        if (self.cursor_device) |d| p.wp_cursor_shape_device_v1.set_shape(self.c, d, self.enter_serial, @backingInt(self.cursor));
    }

    /// Asks for the clipboard's text; it arrives as an `Input.text` (or nothing, if none).
    /// False if the clipboard holds no text.
    pub fn paste(self: *Window) bool {
        const offer = self.selection orelse return false;
        const mime = offer.mime orelse return false;
        self.receive(offer, mime, false);
        return true;
    }

    fn receive(self: *Window, offer: *Offer, mime: [:0]const u8, dropped: bool) void {
        self.endTransfer();
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) {
            if (dropped) self.finishDrop(offer);
            return;
        }
        p.wl_data_offer.receive(self.c, offer.proxy, mime, fds[1]);
        _ = self.c.api.wl_display_flush(self.display);
        sys.close(fds[1]);
        self.reading = .{ .fd = fds[0], .dropped = dropped, .offer = if (dropped) offer else null };
        self.incoming.clearRetainingCapacity();
    }

    /// Ends the transfer under way, if any (a drop's offer is finished and forgotten).
    fn endTransfer(self: *Window) void {
        const r = self.reading orelse return;
        self.reading = null;
        sys.close(r.fd);
        if (r.offer) |o| self.finishDrop(o);
    }

    /// A drop's text is all in (or can't come): tell the source, and forget the offer.
    fn finishDrop(self: *Window, offer: *Offer) void {
        if (offer.mime != null and self.c.version(offer.proxy) >= 3) p.wl_data_offer.finish(self.c, offer.proxy);
        if (offer != self.selection and offer != self.drag) self.forget(offer);
    }

    fn readingOffer(self: *const Window) ?*Offer {
        return if (self.reading) |r| r.offer else null;
    }

    /// The clipboard transfer's descriptor, to poll, if one is under way.
    pub fn transferFd(self: *const Window) ?sys.fd_t {
        return if (self.reading) |r| r.fd else null;
    }

    /// Reads what the transfer has; at its end, queues the text.
    pub fn readTransfer(self: *Window) void {
        const r = self.reading orelse return;
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = sys.read(r.fd, &buf) catch |err| {
                if (err == error.WouldBlock) return;
                break;
            };
            if (n == 0) break;
            // Links are short; a huge clipboard is cut.
            if (self.incoming.items.len < 256 * 1024) self.incoming.appendSlice(self.gpa, buf[0..n]) catch break;
        }
        self.endTransfer();
        self.text_buf.clearRetainingCapacity();
        self.text_buf.appendSlice(self.gpa, self.incoming.items) catch return;
        self.push(.{ .text = .{ .bytes = self.text_buf.items, .dropped = r.dropped } });
    }

    /// When a held key next repeats, or null.
    pub fn repeatDeadline(self: *const Window) ?u64 {
        return self.repeat.deadline();
    }

    /// Repeats the held key if it is due at `now`, as the modifiers are now: a Shift pressed
    /// meanwhile turns "a" into "A".
    pub fn repeatNow(self: *Window, now: u64) void {
        const code = self.repeat.due(now) orelse return;
        const x = &(self.xkb orelse return);
        var e: Key = .of(x, self.mods, code, true);
        e.repeat = true;
        self.push(.{ .key = e });
    }

    // -----------------------------------------------------------------------------------------
    // Events.

    fn onRegistry(self: *Window, registry: *Proxy, event: p.wl_registry.Event) void {
        const c = self.c;
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                // Only KWin offers these: it reads the blur region differently (sendRegions).
                if (std.mem.eql(u8, name, "org_kde_kwin_blur_manager") or std.mem.eql(u8, name, "org_kde_plasma_shell")) self.kwin = true;
                const Want = struct { []const u8, *const wl.Interface, u32 };
                const wants = [_]Want{
                    .{ "wl_compositor", p.wl_compositor.interface, 6 },
                    .{ "xdg_wm_base", p.xdg_wm_base.interface, 6 },
                    .{ "wl_seat", p.wl_seat.interface, 9 },
                    .{ "wl_data_device_manager", p.wl_data_device_manager.interface, 3 },
                    .{ "wp_cursor_shape_manager_v1", p.wp_cursor_shape_manager_v1.interface, 1 },
                    .{ "wp_fractional_scale_manager_v1", p.wp_fractional_scale_manager_v1.interface, 1 },
                    .{ "wp_viewporter", p.wp_viewporter.interface, 1 },
                    .{ "zxdg_decoration_manager_v1", p.zxdg_decoration_manager_v1.interface, 1 },
                    .{ "ext_background_effect_manager_v1", p.ext_background_effect_manager_v1.interface, 1 },
                };
                for (wants, 0..) |want, i| {
                    if (!std.mem.eql(u8, name, want[0])) continue;
                    // One seat is enough; a second one bound would only leak.
                    if (i == 2 and self.seat != null) continue;
                    const version = @min(g.version, want[2]);
                    const proxy = p.wl_registry.bind(c, registry, g.name, want[1], version) catch return;
                    switch (i) {
                        0 => self.compositor = proxy,
                        1 => {
                            self.wm_base = proxy;
                            c.listen(proxy, p.xdg_wm_base, self, onWmBase);
                        },
                        2 => if (self.seat == null) {
                            self.seat = proxy;
                            c.listen(proxy, p.wl_seat, self, onSeat);
                        },
                        3 => self.data_manager = proxy,
                        4 => self.cursor_manager = proxy,
                        5 => self.fractional_manager = proxy,
                        6 => self.viewporter = proxy,
                        7 => self.decoration_manager = proxy,
                        8 => {
                            self.effect_manager = proxy;
                            c.listen(proxy, p.ext_background_effect_manager_v1, self, onEffectManager);
                        },
                        else => {},
                    }
                }
                self.setUpDataDevice();
            },
            .global_remove => {},
        }
    }

    fn setUpDataDevice(self: *Window) void {
        if (self.data_device != null) return;
        const dm = self.data_manager orelse return;
        const seat = self.seat orelse return;
        self.data_device = p.wl_data_device_manager.get_data_device(self.c, dm, seat) catch return;
        self.c.listen(self.data_device.?, p.wl_data_device, self, onDataDevice);
    }

    fn onEffectManager(self: *Window, _: *Proxy, event: p.ext_background_effect_manager_v1.Event) void {
        switch (event) {
            .capabilities => |e| {
                const blur = e.flags & p.ext_background_effect_manager_v1.Capability.blur != 0;
                if (blur != self.blur_available) self.regions_stale = true;
                self.blur_available = blur;
            },
        }
    }

    fn onWmBase(self: *Window, base: *Proxy, event: p.xdg_wm_base.Event) void {
        switch (event) {
            .ping => |e| p.xdg_wm_base.pong(self.c, base, e.serial),
        }
    }

    fn onSurface(self: *Window, _: *Proxy, event: p.wl_surface.Event) void {
        switch (event) {
            .preferred_buffer_scale => |e| if (self.viewport == null and e.factor != self.int_scale and e.factor > 0) {
                self.int_scale = e.factor;
                self.resizeBuffer();
                self.push(.resized);
            },
            else => {},
        }
    }

    fn onFractional(self: *Window, _: *Proxy, event: p.wp_fractional_scale_v1.Event) void {
        switch (event) {
            .preferred_scale => |e| {
                const s = @as(f32, @floatFromInt(e.scale)) / 120.0;
                if (s != self.scale) {
                    self.scale = s;
                    self.resizeBuffer();
                    self.push(.resized);
                }
            },
        }
    }

    fn onToplevel(self: *Window, _: *Proxy, event: p.xdg_toplevel.Event) void {
        switch (event) {
            .configure => |e| {
                self.pending_width = e.width;
                self.pending_height = e.height;
                var states: States = .{};
                const arr = e.states;
                if (arr.data) |data| {
                    const values: [*]const u32 = @ptrCast(@alignCast(data));
                    for (values[0 .. arr.size / 4]) |s| switch (s) {
                        p.xdg_toplevel.State.maximized => states.maximized = true,
                        p.xdg_toplevel.State.fullscreen => states.fullscreen = true,
                        p.xdg_toplevel.State.activated => states.activated = true,
                        p.xdg_toplevel.State.tiled_left, p.xdg_toplevel.State.tiled_right, p.xdg_toplevel.State.tiled_top, p.xdg_toplevel.State.tiled_bottom => states.tiled = true,
                        else => {},
                    };
                }
                self.pending_states = states;
            },
            .close => self.push(.close),
            else => {},
        }
    }

    fn onXdgSurface(self: *Window, surface: *Proxy, event: p.xdg_surface.Event) void {
        switch (event) {
            .configure => |e| {
                p.xdg_surface.ack_configure(self.c, surface, e.serial);
                const was_floating = self.floating();
                self.states = self.pending_states;
                if (self.pending_width > 0) self.width = @max(min_width, self.pending_width);
                if (self.pending_height > 0) self.height = @max(min_height, self.pending_height);
                if (was_floating != self.floating()) self.regions_stale = true;
                self.regions_stale = true;
                self.configured = true;
                self.resizeBuffer();
                self.push(.resized);
            },
        }
    }

    fn onFrame(self: *Window, cb: *Proxy, event: p.wl_callback.Event) void {
        switch (event) {
            .done => {
                self.frame_pending = false;
                if (self.frame_cb == cb) self.frame_cb = null;
                self.c.destroy(cb);
            },
        }
    }

    fn onSeat(self: *Window, seat: *Proxy, event: p.wl_seat.Event) void {
        const c = self.c;
        switch (event) {
            .capabilities => |e| {
                const has_pointer = e.capabilities & p.wl_seat.Capability.pointer != 0;
                const has_keyboard = e.capabilities & p.wl_seat.Capability.keyboard != 0;
                // A mouse or keyboard unplugged: let go of it, so plugging one in again binds
                // afresh.
                if (!has_pointer) if (self.pointer) |ptr| {
                    if (self.cursor_device) |d| p.wp_cursor_shape_device_v1.destroy(c, d);
                    self.cursor_device = null;
                    if (c.version(ptr) >= 3) p.wl_pointer.release(c, ptr) else c.destroy(ptr);
                    self.pointer = null;
                    if (self.pointer_inside) self.push(.leave);
                    self.pointer_inside = false;
                };
                if (!has_keyboard) if (self.keyboard) |kb| {
                    if (c.version(kb) >= 3) p.wl_keyboard.release(c, kb) else c.destroy(kb);
                    self.keyboard = null;
                    self.repeat.stop();
                    if (self.focused) self.push(.{ .focus = false });
                    self.focused = false;
                };
                if (has_pointer and self.pointer == null) {
                    self.pointer = p.wl_seat.get_pointer(c, seat) catch null;
                    if (self.pointer) |ptr| {
                        c.listen(ptr, p.wl_pointer, self, onPointer);
                        if (self.cursor_manager) |cm| self.cursor_device = p.wp_cursor_shape_manager_v1.get_pointer(c, cm, ptr) catch null;
                    }
                }
                if (has_keyboard and self.keyboard == null) {
                    self.keyboard = p.wl_seat.get_keyboard(c, seat) catch null;
                    if (self.keyboard) |kb| c.listen(kb, p.wl_keyboard, self, onKeyboard);
                }
                self.setUpDataDevice();
            },
            .name => {},
        }
    }

    /// Surface coordinates to window coordinates.
    fn local(self: *const Window, x: f64, y: f64) [2]f32 {
        const m: f32 = @floatFromInt(self.marginNow());
        return .{ @as(f32, @floatCast(x)) - m, @as(f32, @floatCast(y)) - m };
    }

    /// Which edge a point outside the window (in the grip) resizes, as xdg's edge value.
    fn edgeAt(self: *const Window, x: f32, y: f32) u32 {
        if (!self.floating()) return 0;
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        // Corners reach a little further in, where the curve is.
        const corner: f32 = 18;
        const left = x < 0 or (x < corner and (y < 0 or y >= h));
        const right = x >= w or (x >= w - corner and (y < 0 or y >= h));
        const top = y < 0 or (y < corner and (x < 0 or x >= w));
        const bottom = y >= h or (y >= h - corner and (x < 0 or x >= w));
        const E = p.xdg_toplevel.ResizeEdge;
        if (top and left) return E.top_left;
        if (top and right) return E.top_right;
        if (bottom and left) return E.bottom_left;
        if (bottom and right) return E.bottom_right;
        if (top) return E.top;
        if (bottom) return E.bottom;
        if (left) return E.left;
        if (right) return E.right;
        return 0;
    }

    fn edgeCursor(edge: u32) Cursor {
        const E = p.xdg_toplevel.ResizeEdge;
        return switch (edge) {
            E.top => .n_resize,
            E.bottom => .s_resize,
            E.left => .w_resize,
            E.right => .e_resize,
            E.top_left => .nw_resize,
            E.top_right => .ne_resize,
            E.bottom_left => .sw_resize,
            E.bottom_right => .se_resize,
            else => .default,
        };
    }

    pub fn setAppCursor(self: *Window, cursor: Cursor) void {
        self.app_cursor = cursor;
        const edge = self.edgeAt(self.pointer_x, self.pointer_y);
        self.setCursor(if (edge != 0) edgeCursor(edge) else cursor);
    }

    fn onPointer(self: *Window, _: *Proxy, event: p.wl_pointer.Event) void {
        switch (event) {
            .enter => |e| {
                self.enter_serial = e.serial;
                self.pointer_inside = true;
                self.resizing_press = false;
                const xy = self.local(e.surface_x, e.surface_y);
                self.pointer_x = xy[0];
                self.pointer_y = xy[1];
                self.cursor = .hidden; // so the next set always sends
                self.setAppCursor(self.app_cursor);
                self.push(.{ .motion = .{ .x = xy[0], .y = xy[1] } });
            },
            .leave => {
                self.pointer_inside = false;
                self.pointer_x = -1e4;
                self.pointer_y = -1e4;
                self.push(.leave);
            },
            .motion => |e| {
                const xy = self.local(e.surface_x, e.surface_y);
                self.pointer_x = xy[0];
                self.pointer_y = xy[1];
                const edge = self.edgeAt(xy[0], xy[1]);
                if (edge != 0) self.setCursor(edgeCursor(edge)) else self.setCursor(self.app_cursor);
                self.push(.{ .motion = .{ .x = xy[0], .y = xy[1] } });
            },
            .button => |e| {
                const pressed = e.state == p.wl_pointer.ButtonState.pressed;
                if (pressed) {
                    self.press_serial = e.serial;
                    // The compositor keeps the release of a resize's press to itself, so a new
                    // press means that resize is over: this press's release is the app's.
                    self.resizing_press = false;
                }
                const edge = self.edgeAt(self.pointer_x, self.pointer_y);
                if (pressed and edge != 0 and e.button == button_left) {
                    if (self.seat) |s| p.xdg_toplevel.resize(self.c, self.toplevel, s, e.serial, edge);
                    self.resizing_press = true;
                    return;
                }
                if (!pressed and self.resizing_press) {
                    self.resizing_press = false;
                    return;
                }
                self.push(.{ .button = .{ .x = self.pointer_x, .y = self.pointer_y, .button = e.button, .pressed = pressed, .serial = e.serial } });
            },
            .axis => |e| {
                const v: f32 = @floatCast(e.value);
                if (e.axis == p.wl_pointer.Axis.vertical_scroll) self.scroll_dy += v else self.scroll_dx += v;
            },
            .axis_source => |e| self.scroll_wheel = e.axis_source == p.wl_pointer.AxisSource.wheel,
            .axis_value120 => |e| {
                if (e.axis == p.wl_pointer.Axis.vertical_scroll) self.wheel120_y += e.value120 else self.wheel120_x += e.value120;
                self.scroll_wheel = true;
            },
            .frame => {
                // Some compositors send only the wheel's clicks: 15 units each, like the rest.
                if (self.scroll_dy == 0 and self.wheel120_y != 0) self.scroll_dy = @as(f32, @floatFromInt(self.wheel120_y)) * 15 / 120;
                if (self.scroll_dx == 0 and self.wheel120_x != 0) self.scroll_dx = @as(f32, @floatFromInt(self.wheel120_x)) * 15 / 120;
                if (self.scroll_dx != 0 or self.scroll_dy != 0) {
                    self.push(.{ .scroll = .{ .dx = self.scroll_dx, .dy = self.scroll_dy, .wheel = self.scroll_wheel } });
                }
                self.scroll_dx = 0;
                self.scroll_dy = 0;
                self.wheel120_x = 0;
                self.wheel120_y = 0;
                self.scroll_wheel = false;
            },
            else => {},
        }
    }

    fn onKeyboard(self: *Window, _: *Proxy, event: p.wl_keyboard.Event) void {
        switch (event) {
            .keymap => |e| {
                defer sys.close(e.fd);
                // A held key's code may mean another key in the new map.
                self.repeat.stop();
                const x = &(self.xkb orelse return);
                var mapped = zui.input.keymap.Mapped.map(e.format, e.fd, e.size) catch |err|
                    return log.warn("keyboard.keymap", zui.input.keymap.describe(err));
                defer mapped.unmap();
                x.setKeymap(mapped.text) catch |err| return log.warn("keyboard.keymap", @errorName(err));
                // The new map's state holds no modifiers until the compositor sends them.
                self.mods = .{};
            },
            .enter => {
                self.focused = true;
                self.push(.{ .focus = true });
            },
            .leave => {
                self.focused = false;
                self.repeat.stop();
                self.push(.{ .focus = false });
            },
            .modifiers => |e| if (self.xkb) |*x| {
                x.updateMask(e.mods_depressed, e.mods_latched, e.mods_locked, e.group);
                self.mods = x.mods(e.mods_depressed, e.mods_latched, e.mods_locked, e.group);
            },
            .key => |e| self.onKey(e.key, e.state == p.wl_keyboard.KeyState.pressed),
            // Rate 0: keys don't repeat.
            .repeat_info => |e| self.repeat.setInfo(e.rate, e.delay),
        }
    }

    fn onKey(self: *Window, code: u32, pressed: bool) void {
        const x = &(self.xkb orelse return);
        if (!x.ready()) return;
        const key: Key = .of(x, self.mods, code, pressed);
        if (!pressed) {
            self.repeat.released(code);
        } else if (x.repeats(code)) {
            self.repeat.start(code, 0, sys.monoNs());
        }
        self.push(.{ .key = key });
    }

    fn onDataDevice(self: *Window, _: *Proxy, event: p.wl_data_device.Event) void {
        const c = self.c;
        switch (event) {
            .data_offer => |e| {
                const offer = self.gpa.create(Offer) catch {
                    p.wl_data_offer.destroy(c, e.id);
                    return;
                };
                offer.* = .{ .proxy = e.id };
                self.offers.append(self.gpa, offer) catch {
                    self.gpa.destroy(offer);
                    p.wl_data_offer.destroy(c, e.id);
                    return;
                };
                c.listen(e.id, p.wl_data_offer, offer, onOffer);
            },
            .selection => |e| {
                const old = self.selection;
                self.selection = if (e.id) |id| self.offerOf(id) else null;
                if (old) |o| if (o != self.selection and o != self.drag and o != self.readingOffer()) self.forget(o);
            },
            .enter => |e| {
                self.drag_serial = e.serial;
                const old = self.drag;
                self.drag = if (e.id) |id| self.offerOf(id) else null;
                // An enter without a leave before it: the old offer is done with.
                if (old) |o| if (o != self.drag and o != self.selection and o != self.readingOffer()) self.forget(o);
                if (self.drag) |d| {
                    p.wl_data_offer.accept(c, d.proxy, e.serial, if (d.mime) |m| m.ptr else null);
                    if (self.c.version(d.proxy) >= 3) {
                        const A = p.wl_data_device_manager.DndAction;
                        p.wl_data_offer.set_actions(c, d.proxy, A.copy, A.copy);
                    }
                }
            },
            .motion => {},
            .leave => if (self.drag) |d| {
                self.drag = null;
                if (d != self.selection and d != self.readingOffer()) self.forget(d);
            },
            .drop => if (self.drag) |d| {
                self.drag = null;
                // Finished (and forgotten) once its text is all read: see `endTransfer`.
                if (d.mime) |m| {
                    self.receive(d, m, true);
                } else if (d != self.selection) self.forget(d);
            },
        }
    }

    fn offerOf(self: *Window, proxy: *Proxy) ?*Offer {
        for (self.offers.items) |o| if (o.proxy == proxy) return o;
        return null;
    }

    fn forget(self: *Window, offer: *Offer) void {
        for (self.offers.items, 0..) |o, i| if (o == offer) {
            _ = self.offers.swapRemove(i);
            break;
        };
        p.wl_data_offer.destroy(self.c, offer.proxy);
        self.gpa.destroy(offer);
    }

    fn onOffer(offer: *Offer, _: *Proxy, event: p.wl_data_offer.Event) void {
        switch (event) {
            .offer => |e| {
                const mime = std.mem.span(e.mime_type);
                for (text_mimes, 0..) |want, rank| if (std.mem.eql(u8, mime, want)) {
                    const current = if (offer.mime) |m| for (text_mimes, 0..) |t, i| {
                        if (t.ptr == m.ptr) break i;
                    } else text_mimes.len else text_mimes.len;
                    if (rank < current) offer.mime = want;
                };
            },
            else => {},
        }
    }
};

/// How far in from the side the window's squircle edge is, on row `y` (from the top) of a
/// corner of radius `r`.
pub fn cornerInset(r: f32, y: f32) i32 {
    // The superellipse |x|^n + |y|^n = r^n, from the corner's centre: the same as the shader's.
    const n = squircle_exponent;
    const dy = @max(0, r - y);
    const dx = std.math.pow(f32, @max(0, std.math.pow(f32, r, n) - std.math.pow(f32, dy, n)), 1 / n);
    // A hair under: pow's rounding (25.999998 for 26) would otherwise give a 1 px step.
    return @intFromFloat(@max(0, @ceil(r - dx - 1e-3)));
}

test "the blur's steps follow the squircle" {
    // Far down the corner, no inset; at the very top, most of the radius.
    try std.testing.expectEqual(@as(i32, 0), cornerInset(26, 26));
    // Top row: 26 - (26^5 - 25.5^5)^(1/5) = 9.84, so 10 px in (a circle's arc would be 21).
    try std.testing.expectEqual(@as(i32, 10), cornerInset(26, 0.5));
    var last: i32 = 100;
    var y: f32 = 0.5;
    while (y < 26) : (y += 1) {
        const i = cornerInset(26, y);
        try std.testing.expect(i <= last);
        last = i;
    }
}

test "shortcuts know a key by its Latin letter, whatever Caps Lock or the layout makes of it" {
    const gpa = std.testing.allocator;
    const xkb = zui.input.xkb;
    // Positions on a US keyboard: F is the key that types "а" in Russian.
    const f: u32 = 33;
    const escape: u32 = 1;
    const slash: u32 = 53;
    const cases = [_]struct { layout: [:0]const u8, group: u32, locked: u32, types: []const u8 }{
        .{ .layout = "us", .group = 0, .locked = 0, .types = "f" },
        .{ .layout = "us", .group = 0, .locked = zui.input.keys.mask.lock, .types = "F" },
        .{ .layout = "us,ru", .group = 1, .locked = 0, .types = "а" },
        .{ .layout = "ru", .group = 0, .locked = 0, .types = "а" },
        .{ .layout = "us,gr", .group = 1, .locked = 0, .types = "φ" },
        .{ .layout = "il", .group = 0, .locked = 0, .types = "כ" },
    };
    for (cases) |c| {
        const keymap = try zui.input.testing.keymapNamesOrSkip(gpa, .{ .layout = c.layout });
        defer gpa.free(keymap);
        var why_not: [128]u8 = undefined;
        var x: xkb.Xkb = .{ .api = xkb.load(&why_not) orelse return error.SkipZigTest };
        defer x.deinit();
        try x.setKeymap(keymap);
        x.updateMask(0, 0, c.locked, c.group);
        const key: Key = .of(&x, x.mods(0, 0, c.locked, c.group), f, true);
        try std.testing.expectEqual(@as(u32, 'f'), key.shortcut);
        try std.testing.expectEqualStrings(c.types, key.text());
        // Keys without a letter stay themselves, and a release types nothing.
        try std.testing.expectEqual(@as(u32, 0xff1b), Key.of(&x, .{}, escape, true).shortcut);
        try std.testing.expectEqualStrings("", Key.of(&x, .{}, escape, true).text());
        try std.testing.expectEqualStrings("", Key.of(&x, .{}, f, false).text());
        if (c.group == 0 and c.layout.len == 2 and c.layout[0] == 'u')
            try std.testing.expectEqual(@as(u32, '/'), Key.of(&x, .{}, slash, true).shortcut);
        // Where Greek and Hebrew have punctuation on the Q key, it is still Q.
        try std.testing.expectEqual(@as(u32, 'q'), Key.of(&x, .{}, 16, true).shortcut);
        // Ctrl down: the same shortcut. `text` may still have a letter, so callers check `ctrl`.
        x.updateMask(zui.input.keys.mask.control, 0, c.locked, c.group);
        const held: Key = .of(&x, x.mods(zui.input.keys.mask.control, 0, c.locked, c.group), f, true);
        try std.testing.expect(held.ctrl);
        try std.testing.expectEqual(@as(u32, 'f'), held.shortcut);
    }
}
