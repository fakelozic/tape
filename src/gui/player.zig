//! The player, inside the window: libmpv decodes and draws each frame into a texture of ours
//! (its render API, on the window's OpenGL context), and the controls are glass that floats over
//! it: at the top left the way back to the list and the title, at the top right the window's own
//! buttons, and low in the middle the panel: volume, ten seconds back, play, ten seconds on, the
//! speed, subtitles and full screen, and under them the time, the seek bar (chapters marked,
//! sponsor parts in orange) and what is left. The speed's button opens a slider above the panel
//! (speed.zig). The controls fade after 0.5 s without the pointer moving, playing or paused (not
//! while the pointer rests on them). How the buttons behave and fade is zui's (controls.zig).
//!
//! libmpv is loaded when the first video plays, so the list works without it.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("../why.zig");
const log = @import("zui").os.log;
const progress = @import("../progress.zig");
const load = @import("load.zig");
const gl = @import("gl.zig");
const egl = @import("egl.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const ui_mod = @import("ui.zig");
const icons = @import("icons.zig");
const window_mod = @import("window.zig");
const film = @import("palette.zig").film;
const controls_mod = @import("controls.zig");
const speed_mod = @import("speed.zig");
const Picture = @import("fit.zig").Picture;
const text_mod = @import("../text.zig");

const Rect = gfx.Rect;
const Color = gfx.Color;
const Style = fonts_mod.Style;
const Window = window_mod.Window;

// ---------------------------------------------------------------------------------------------
// libmpv (client.h, render.h, render_gl.h of mpv 0.41).

const Handle = opaque {};
const RenderContext = opaque {};
const Param = extern struct { kind: c_int, data: ?*const anyopaque };
const GlInit = extern struct {
    get_proc_address: *const fn (?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque,
    ctx: ?*anyopaque,
};
const GlFbo = extern struct { fbo: c_int, w: c_int, h: c_int, internal_format: c_int };
const Event = extern struct { event_id: c_int, err: c_int, reply_userdata: u64, data: ?*anyopaque };
const EventProperty = extern struct { name: [*:0]const u8, format: c_int, data: ?*anyopaque };
const EventEndFile = extern struct { reason: c_int, err: c_int };
const LogMessage = extern struct { prefix: [*:0]const u8, level: [*:0]const u8, text: [*:0]const u8, log_level: c_int };

const param_api_type = 1;
const param_opengl_init = 2;
const param_opengl_fbo = 3;
const param_flip_y = 4;
/// MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME: 0 so a render never waits for the frame's display
/// time (the UI thread draws the controls too); paired with `video-timing-offset=0`.
const param_block_for_target_time = 12;

const format_none = 0;
const format_string = 1;
const format_flag = 3;
const format_int64 = 4;
const format_double = 5;

const event_none = 0;
const event_shutdown = 1;
const event_log = 2;
const event_end_file = 7;
const event_file_loaded = 8;
const event_playback_restart = 21;
const event_property = 22;

const end_error = 4;
const pixel_unpack_buffer: gl.Enum = 0x88EC;
const unpack_row_length: gl.Enum = 0x0CF2;
const update_frame: u64 = 1;

const Api = struct {
    mpv_create: *const fn () callconv(.c) ?*Handle,
    mpv_initialize: *const fn (h: *Handle) callconv(.c) c_int,
    mpv_terminate_destroy: *const fn (h: *Handle) callconv(.c) void,
    mpv_set_option_string: *const fn (h: *Handle, name: [*:0]const u8, value: [*:0]const u8) callconv(.c) c_int,
    mpv_set_property: *const fn (h: *Handle, name: [*:0]const u8, format: c_int, data: *const anyopaque) callconv(.c) c_int,
    mpv_get_property: *const fn (h: *Handle, name: [*:0]const u8, format: c_int, data: *anyopaque) callconv(.c) c_int,
    mpv_get_property_string: *const fn (h: *Handle, name: [*:0]const u8) callconv(.c) ?[*:0]u8,
    mpv_observe_property: *const fn (h: *Handle, id: u64, name: [*:0]const u8, format: c_int) callconv(.c) c_int,
    mpv_command: *const fn (h: *Handle, args: [*]const ?[*:0]const u8) callconv(.c) c_int,
    mpv_wait_event: *const fn (h: *Handle, timeout: f64) callconv(.c) *Event,
    mpv_set_wakeup_callback: *const fn (h: *Handle, cb: ?*const fn (?*anyopaque) callconv(.c) void, ctx: ?*anyopaque) callconv(.c) void,
    mpv_request_log_messages: *const fn (h: *Handle, level: [*:0]const u8) callconv(.c) c_int,
    mpv_free: *const fn (data: ?*anyopaque) callconv(.c) void,
    mpv_error_string: *const fn (err: c_int) callconv(.c) [*:0]const u8,
    mpv_render_context_create: *const fn (out: *?*RenderContext, h: *Handle, params: [*]const Param) callconv(.c) c_int,
    mpv_render_context_set_update_callback: *const fn (ctx: *RenderContext, cb: ?*const fn (?*anyopaque) callconv(.c) void, data: ?*anyopaque) callconv(.c) void,
    mpv_render_context_update: *const fn (ctx: *RenderContext) callconv(.c) u64,
    mpv_render_context_render: *const fn (ctx: *RenderContext, params: [*]const Param) callconv(.c) c_int,
    mpv_render_context_report_swap: *const fn (ctx: *RenderContext) callconv(.c) void,
    mpv_render_context_free: *const fn (ctx: *RenderContext) callconv(.c) void,
};

const Mpv = load.Library(Api, "libmpv.so.2");

// Property ids for `mpv_observe_property`.
const Watch = enum(u64) { time = 1, duration, pause, eof, volume, mute, chapter, sid, chapters, tracks };

// ---------------------------------------------------------------------------------------------
// The look.

/// How far the glass stays from the window's edges, and how high the two pieces at the top are.
const edge: f32 = 10;
const top_h: f32 = 36;
const top_pad: f32 = 3;
const glass_radius: f32 = 11;
/// The panel: never wider than this, and this far from the bottom where it floats. Its seek bar is on top, its buttons under it.
const panel_w: f32 = 520;
const panel_h: f32 = 80;
const panel_up: f32 = 14;
const panel_radius: f32 = 16;
/// How far its seek bar stays from its sides, and its buttons.
const panel_pad: f32 = 16;
const buttons_pad: f32 = 10;
const button: f32 = 34;
const button_radius: f32 = 9;
const button_gap: f32 = 6;
const volume_w: f32 = 70;
/// The button at the top, in its glass.
const top_button: f32 = 30;
const top_radius: f32 = 5;
const top_text: f32 = 14;
/// Below this width the panel goes from side to side, without the volume's line and the ten
/// seconds (the keys still do both).
const roomy_from: f32 = 520;
const fade_after_ns: u64 = 500 * std.time.ns_per_ms;
const fade_ns: f32 = 150 * std.time.ns_per_ms;
/// Two clicks this close together are a double click.
const double_click_ns: u64 = 350 * std.time.ns_per_ms;
const flash_ns: u64 = 350 * std.time.ns_per_ms;
const resume_ns: u64 = 4 * std.time.ns_per_s;
/// A seek mpv hasn't finished: another goes after this long anyway, so dragging stays live.
const seek_retry_ns: u64 = 250 * std.time.ns_per_ms;
/// A seek that never reports back (it failed quietly): the knob goes back to mpv's time.
const seek_lost_ns: u64 = 3 * std.time.ns_per_s;
/// The ±5 s / ±10 s badge: taps this close together add up; it holds, then fades.
const nudge_join_ns: u64 = 750 * std.time.ns_per_ms;
const nudge_hold_ns: u64 = 400 * std.time.ns_per_ms;
const nudge_fade_ns: u64 = 250 * std.time.ns_per_ms;
const nudge_h: f32 = 72;
/// Round the speed's words in its button: as much as round the other buttons' icons.
const speed_words_pad: f32 = 7;
/// How fast that button grows and shrinks with its words, in logical pixels a second.
const speed_grow: f32 = 120;
/// The slider over the panel, and how far in from its sides the line starts.
const speed_w: f32 = 308;
const speed_h: f32 = 44;
const speed_radius: f32 = 12;
const speed_pad: f32 = 20;
const speed_gap: f32 = 6;
const speed_fade_ns: f32 = 140 * std.time.ns_per_ms;
const white = Color.hex(0xffffff);

const title_style: Style = .{ .size = 14, .weight = .semibold };
const text_style: Style = .{ .size = 14 };
const time_style: Style = .{ .size = 14, .tabular = true };
const speed_style: Style = .{ .size = 13.5, .weight = .semibold, .tabular = true };
const mark_style: Style = .{ .size = 11, .weight = .medium, .tabular = true };
const tip_style: Style = .{ .size = 12, .tabular = true };
const message_style: Style = .{ .size = 14 };
const nudge_style: Style = .{ .size = 15, .weight = .semibold, .tabular = true };

fn baseline(top: f32, size: f32) f32 {
    return top + size * 0.97;
}

/// Words centred in a box: see fonts.centredBaseline.
const centred = fonts_mod.centredBaseline;

pub const Reply = enum { none, redraw, close, fullscreen, move, fit, minimize, maximize, shut };

/// The keys that jump back to 00:00: Home, and 0 on the number row or the keypad (YouTube's 0).
pub fn startsOver(sym: u32) bool {
    const ks = @import("app.zig").keysyms;
    return sym == ks.Home or sym == '0' or sym == ks.KP_0;
}

test "0, keypad 0 and Home start the video over" {
    const ks = @import("app.zig").keysyms;
    try std.testing.expect(startsOver('0'));
    try std.testing.expect(startsOver(ks.KP_0));
    try std.testing.expect(startsOver(ks.Home));
    try std.testing.expect(!startsOver('1'));
    try std.testing.expect(!startsOver(ks.End));
}

pub const What = enum { back, start_over, seek, play, back10, forward10, mute, volume, speed, speed_slider, subtitles, fullscreen, panel, top, minimize, maximize, shut };

pub const Hit = struct { rect: Rect, what: What };

const Chapter = struct { time: f64, name: []const u8, sponsor: bool };

pub const Player = struct {
    gpa: std.mem.Allocator,
    api: *const Api,
    mpv: *Handle,
    render_ctx: ?*RenderContext = null,
    window: *Window,
    renderer: *gfx.Renderer,
    fonts: *fonts_mod.Fonts,
    /// Readable when libmpv has news (events, a new frame).
    wake_fd: sys.fd_t,
    frame_ready: std.atomic.Value(bool) = .init(false),
    must_render: bool = true,
    /// Whether the decoder in use has been logged (once, after the first frames).
    decoder_logged: bool = false,

    // The video's texture (with mipmaps, for the frosted glass), and its framebuffer.
    texture: gl.Uint = 0,
    fbo: gl.Uint = 0,
    tex_w: u32 = 0,
    tex_h: u32 = 0,
    /// The frame drawn shows frosted glass (the controls, a badge, the flash): only then are
    /// the mipmaps it samples needed.
    glass_used: bool = false,
    /// mpv drew a frame since the mipmaps were last made.
    mips_stale: bool = false,

    // What mpv says.
    title: []const u8,
    time: f64 = 0,
    duration: f64 = 0,
    paused: bool = false,
    eof: bool = false,
    volume: f64 = 100,
    /// mpv has reported the time at least once.
    time_known: bool = false,
    muted: bool = false,
    /// How fast it plays (tape's own: nothing else changes it). For this video only: the next
    /// one starts at 1×. Voices keep their pitch at any speed (mpv's default).
    speed: f64 = 1,
    chapter: i64 = -1,
    chapters: std.ArrayList(Chapter) = .empty,
    sub_tracks: usize = 0,
    /// The track the subtitles button shows.
    sub_track: ?i64 = null,
    /// A subtitle track shows now.
    subs_on: bool = false,
    /// The person wants subtitles: kept through a video that has none, for the next one.
    subs_wanted: bool = false,
    loaded: bool = false,
    /// Why it can't play, if it can't.
    failed: ?[]const u8 = null,
    /// The end was reached: the app closes the player and moves the video to Watched.
    ended: bool = false,
    /// Where it started (seconds), for "Continuing from".
    started_at: f64,

    // The controls.
    /// The app's colour, for what has played (the app sets it from the desktop's look).
    accent: Color = .hex(0x7db3e0),
    w: f32 = 0,
    h: f32 = 0,
    hits: std.ArrayList(Hit) = .empty,
    /// The buttons' hover and press, between frames.
    controls: controls_mod.Controls,
    /// What the pointer is on, from the frame on screen: this one's hits are still being made.
    hot: ?What = null,
    pointer: ?[2]f32 = null,
    last_motion: u64,
    shown: f32 = 1,
    last_frame: u64 = 0,
    drag: enum { none, seek, volume, speed, video } = .none,
    /// The speed's slider is open, how far it has faded in, whether a drag on it has moved yet,
    /// and the wheel's turn that hasn't made a whole step.
    speed_open: bool = false,
    speed_shown: f32 = 0,
    /// How wide the speed's button is now (0: not drawn yet).
    speed_button: f32 = 0,
    speed_dragged: bool = false,
    speed_wheel: f32 = 0,
    pressed: ?What = null,
    press_at: [2]f32 = .{ 0, 0 },
    last_click: u64 = 0,
    last_speed_click: u64 = 0,
    flash_since: u64 = 0,
    flash_icon: icons.Icon = .play,
    resume_until: u64 = 0,
    animating: bool = false,
    wants_frame: bool = false,
    cursor_hidden: bool = false,
    /// The `sub-margin-y` last sent (0: none yet).
    last_sub_margin: u32 = 0,

    // Seeking. The knob shows `scrub` (where the person asked for) until mpv has got there, so it
    // never jumps back to a keyframe while dragging. At most one seek is with mpv at a time;
    // what is asked meanwhile waits in `seek_want` (only the latest counts).
    scrub: ?f64 = null,
    seek_want: ?SeekWant = null,
    /// When the seek with mpv now was sent (0: none).
    seek_busy_since: u64 = 0,
    /// The ±5 s / ±10 s badge, after a key seek.
    nudge: ?Nudge = null,

    const SeekWant = struct { t: f64, exact: bool };
    const Nudge = struct { forward: bool, seconds: f64, at: u64 };

    // -----------------------------------------------------------------------------------------

    /// Starts playing `file` from `start` seconds. The window's GL context must be current
    /// (it is, between `begin` and `present`, and the app calls this from input handling after
    /// a `begin` below).
    pub fn open(gpa: std.mem.Allocator, renderer: *gfx.Renderer, window: *Window, fonts: *fonts_mod.Fonts, file: []const u8, start: f64, title: []const u8, subs_on: bool, volume: f64) why.Error!*Player {
        const api = Mpv.get() catch {
            log.warnf("player.no_libmpv", "{f}", .{&why.Why.last});
            return why.fail(.library, "libmpv isn't installed, so videos can't play here. Install it with: sudo dnf install mpv-libs", .{});
        };
        // Checked before anything is made: nothing below needs undoing by hand.
        var path_buf: [4200]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{file}, 0) catch
            return why.fail(.state, "the file's name is too long", .{});
        const mpv = api.mpv_create() orelse return why.fail(.library, "libmpv couldn't start", .{});
        errdefer api.mpv_terminate_destroy(mpv);
        const wake_fd = sys.eventFd() catch return why.fail(.library, "no eventfd for the player", .{});
        errdefer sys.close(wake_fd);

        var start_buf: [32]u8 = undefined;
        const start_z = std.fmt.bufPrintSentinel(&start_buf, "{d:.3}", .{@max(start, 0)}, 0) catch unreachable;
        const level = if (std.math.isNan(volume)) 100 else std.math.clamp(volume, 0, 100);
        var volume_buf: [32]u8 = undefined;
        const volume_z = std.fmt.bufPrintSentinel(&volume_buf, "{d:.1}", .{level}, 0) catch unreachable;
        const options = [_][2][*:0]const u8{
            .{ "vo", "libmpv" },
            // Not the person's mpv.conf or scripts: they would draw their own controls.
            .{ "config", "no" },
            .{ "load-scripts", "no" },
            .{ "ytdl", "no" },
            .{ "terminal", "no" },
            .{ "input-default-bindings", "no" },
            .{ "input-vo-keyboard", "no" },
            .{ "osc", "no" },
            .{ "osd-level", "0" },
            .{ "hwdec", "auto-safe" },
            // mpv's own choice for its in-between pictures, half floats (rgba16f), comes out with
            // rows of other parts of the picture mixed in when drawn in tape's GLES context on
            // NVIDIA (tested with 620.73: every NV12 video, hardware or software decoded, windowed
            // or fullscreen). 16-bit integers keep the same precision and draw correctly
            // (tests/window/decoders.py checks it against ffmpeg's own picture).
            .{ "fbo-format", "rgba16" },
            // Shrinking a video to the window: mpv's defaults (hermite, in linear light) turn thin
            // dark text on light backgrounds pale grey and soft. In gamma light with catmull_rom
            // it is as dark and sharp as ffmpeg's or VLC's bicubic (measured on a 2x shrink:
            // darkest 5 % of text 189 -> 145, edge strength 22 -> 38; bicubic 152 and 41).
            .{ "linear-downscaling", "no" },
            .{ "dscale", "catmull_rom" },
            .{ "keep-open", "yes" },
            // Rendering doesn't wait for a frame's display time (see `render`): mpv's render.h
            // pairs that with no timing offset.
            .{ "video-timing-offset", "0" },
            .{ "audio-client-name", "tape" },
            .{ "start", start_z.ptr },
            // As the person left it last time.
            .{ "volume", volume_z.ptr },
            .{ "sid", "no" },
            .{ "sub-font", "Inter" },
            .{ "sub-font-size", "40" },
            .{ "sub-border-size", "2.5" },
            .{ "sub-shadow-offset", "1" },
            .{ "sub-shadow-color", "0.0/0.0/0.0/0.5" },
            // A local file needs little read-ahead; keep the memory small.
            .{ "demuxer-max-bytes", "48MiB" },
            .{ "demuxer-max-back-bytes", "16MiB" },
        };
        for (options) |o| {
            const rc = api.mpv_set_option_string(mpv, o[0], o[1]);
            if (rc < 0) log.warnf("player.option", "{s}={s}: {s}", .{ o[0], o[1], api.mpv_error_string(rc) });
        }
        // For diagnosing the person's GPU: TAPE_HWDEC picks the decoder (as mpv's --hwdec).
        if (std.c.getenv("TAPE_HWDEC")) |v| _ = api.mpv_set_option_string(mpv, "hwdec", v);
        // TAPE_MPV_OPTS: more mpv options, "name=value" separated by spaces, for diagnosis.
        if (std.c.getenv("TAPE_MPV_OPTS")) |all| {
            var it = std.mem.tokenizeScalar(u8, std.mem.span(all), ' ');
            while (it.next()) |pair| {
                const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
                var nb: [64]u8 = undefined;
                var vb: [128]u8 = undefined;
                const name = std.fmt.bufPrintSentinel(&nb, "{s}", .{pair[0..eq]}, 0) catch continue;
                const value = std.fmt.bufPrintSentinel(&vb, "{s}", .{pair[eq + 1 ..]}, 0) catch continue;
                const rc = api.mpv_set_option_string(mpv, name.ptr, value.ptr);
                log.notef("player.option", "{s}={s}: {s}", .{ name, value, api.mpv_error_string(rc) });
            }
        }
        // TAPE_MPV_LOG raises what mpv says in tape's log (as mpv's --msg-level, e.g. v), for diagnosis.
        _ = api.mpv_request_log_messages(mpv, std.c.getenv("TAPE_MPV_LOG") orelse "warn");
        if (api.mpv_initialize(mpv) < 0) return why.fail(.library, "libmpv couldn't start", .{});

        const self = gpa.create(Player) catch return why.fail(.state, "out of memory", .{});
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .api = api,
            .mpv = mpv,
            .window = window,
            .renderer = renderer,
            .fonts = fonts,
            .controls = .{ .gpa = gpa },
            .wake_fd = wake_fd,
            .title = gpa.dupe(u8, title) catch "",
            .started_at = start,
            .subs_wanted = subs_on,
            .volume = level,
            .last_motion = sys.monoNs(),
        };
        if (start > 5) self.resume_until = sys.monoNs() + resume_ns;

        _ = window.begin();
        const init_params: GlInit = .{ .get_proc_address = procAddress, .ctx = @ptrCast(&window.gpu) };
        const params = [_]Param{
            .{ .kind = param_api_type, .data = "opengl" },
            .{ .kind = param_opengl_init, .data = &init_params },
            .{ .kind = 0, .data = null },
        };
        var ctx: ?*RenderContext = null;
        const rc = api.mpv_render_context_create(&ctx, mpv, &params);
        if (rc < 0 or ctx == null) {
            gpa.free(self.title);
            return why.fail(.library, "libmpv can't draw here: {s}", .{api.mpv_error_string(rc)});
        }
        self.render_ctx = ctx;
        api.mpv_render_context_set_update_callback(ctx.?, onUpdate, self);
        api.mpv_set_wakeup_callback(mpv, onWakeup, self);

        const watched = [_]struct { Watch, [*:0]const u8, c_int }{
            .{ .time, "time-pos", format_double },
            .{ .duration, "duration", format_double },
            .{ .pause, "pause", format_flag },
            .{ .eof, "eof-reached", format_flag },
            .{ .volume, "volume", format_double },
            .{ .mute, "mute", format_flag },
            .{ .chapter, "chapter", format_int64 },
            .{ .sid, "sid", format_string },
            .{ .chapters, "chapter-list/count", format_int64 },
            .{ .tracks, "track-list/count", format_int64 },
        };
        for (watched) |wch| _ = api.mpv_observe_property(mpv, @backingInt(wch[0]), wch[1], wch[2]);

        self.command(&.{ "loadfile", path_z.ptr });
        log.eventf("player.open", "start={d:.1}", .{start});
        return self;
    }

    fn procAddress(ctx: ?*anyopaque, name: [*:0]const u8) callconv(.c) ?*anyopaque {
        const gpu: *const egl.Gpu = @ptrCast(@alignCast(ctx.?));
        return gpu.procAddress(name);
    }

    /// From libmpv's threads: there are events to read.
    fn onWakeup(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Player = @ptrCast(@alignCast(ctx.?));
        sys.wake(self.wake_fd);
    }

    /// From libmpv's threads: a new frame may be ready.
    fn onUpdate(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Player = @ptrCast(@alignCast(ctx.?));
        self.frame_ready.store(true, .release);
        sys.wake(self.wake_fd);
    }

    pub fn close(self: *Player) void {
        const api = self.api;
        _ = self.window.begin();
        if (self.render_ctx) |ctx| {
            api.mpv_render_context_set_update_callback(ctx, null, null);
            api.mpv_render_context_free(ctx);
        }
        api.mpv_set_wakeup_callback(self.mpv, null, null);
        api.mpv_terminate_destroy(self.mpv);
        const g = self.renderer.api;
        if (self.fbo != 0) g.glDeleteFramebuffers(1, @ptrCast(&self.fbo));
        if (self.texture != 0) self.renderer.deleteTexture(self.texture);
        if (self.cursor_hidden) self.window.setAppCursor(.default);
        for (self.chapters.items) |c| self.gpa.free(c.name);
        self.chapters.deinit(self.gpa);
        self.hits.deinit(self.gpa);
        self.controls.deinit();
        if (self.failed) |f| self.gpa.free(f);
        self.gpa.free(self.title);
        sys.close(self.wake_fd);
        log.event("player.closed", "");
        self.gpa.destroy(self);
        // libmpv brings ~70 libraries (ffmpeg, its codecs, CUDA's helpers): ~60 MB kept for
        // nothing while the list shows. Loaded again for the next video.
        Mpv.unload();
    }

    /// Where it is, to carry on from next time, in seconds: where a seek was asked for, even if
    /// mpv isn't there yet. Until mpv has said (closed while loading, or a file it couldn't
    /// open), still where it started: never 0 by mistake.
    pub fn position(self: *const Player) f64 {
        return self.scrub orelse (if (self.time_known) self.time else self.started_at);
    }

    /// The time the seek bar and the clock show.
    pub fn shownTime(self: *const Player) f64 {
        return self.scrub orelse self.time;
    }

    /// Watched to the end (or to within the last 3 seconds). mpv's own time,
    /// not a seek it hasn't made: dragging near the end and going back isn't watching it.
    pub fn finished(self: *const Player) bool {
        if (self.eof) return true;
        return self.loaded and self.duration > 0 and self.time >= self.duration - 3;
    }

    /// Whether the person wants subtitles (for the next video), whether or not this one has any.
    pub fn subtitlesOn(self: *const Player) bool {
        return self.subs_wanted;
    }

    // -----------------------------------------------------------------------------------------
    // Talking to mpv.

    fn command(self: *Player, args: []const [*:0]const u8) void {
        _ = self.commandOk(args);
    }

    fn commandOk(self: *Player, args: []const [*:0]const u8) bool {
        var list: [8]?[*:0]const u8 = @splat(null);
        for (args, 0..) |a, i| list[i] = a;
        const rc = self.api.mpv_command(self.mpv, &list);
        if (rc < 0) log.warnf("player.command", "{s}: {s}", .{ args[0], self.api.mpv_error_string(rc) });
        return rc >= 0;
    }

    fn setFlag(self: *Player, name: [*:0]const u8, on: bool) void {
        var v: c_int = @intFromBool(on);
        _ = self.api.mpv_set_property(self.mpv, name, format_flag, &v);
    }

    fn setDouble(self: *Player, name: [*:0]const u8, v: f64) void {
        var x = v;
        _ = self.api.mpv_set_property(self.mpv, name, format_double, &x);
    }

    /// Seeks to `seconds`: the knob shows it at once, mpv gets there when it can. `exact` for
    /// the place a drag ends (or a jump), keyframes while dragging (fast).
    fn seekTo(self: *Player, seconds: f64, exact: bool) void {
        const t = clampSeek(seconds, self.duration);
        self.scrub = t;
        self.seek_want = .{ .t = t, .exact = exact };
        self.pumpSeek(sys.monoNs());
    }

    /// Sends the seek that waits, if mpv is free (or has taken long, or it is the exact one).
    fn pumpSeek(self: *Player, now: u64) void {
        const want = self.seek_want orelse return;
        if (!seekMayGo(self.seek_busy_since, now, want.exact)) return;
        self.seek_want = null;
        var buf: [32]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{d:.3}", .{want.t}, 0) catch return;
        if (self.commandOk(&.{ "seek", z.ptr, if (want.exact) "absolute+exact" else "absolute+keyframes" })) {
            self.seek_busy_since = @max(now, 1);
        } else {
            // Nothing to wait for (no file yet, say): show mpv's time again.
            self.seek_busy_since = 0;
            if (self.drag != .seek) self.scrub = null;
        }
    }

    /// The seek mpv was doing has ended (or the file did): send what waits, and once nothing
    /// is left to do, the knob follows mpv again.
    fn seekDone(self: *Player) void {
        // A newer seek (e.g. the exact one on release) may already be running when an earlier
        // keyframe seek's restart event arrives: wait for the newer one instead of clearing scrub.
        if (self.getFlag("seeking")) return;
        self.seek_busy_since = 0;
        if (self.getDouble("time-pos")) |t| {
            self.time = t;
            self.time_known = true;
        }
        self.pumpSeek(sys.monoNs());
        if (self.drag != .seek and self.seek_want == null and self.seek_busy_since == 0) self.scrub = null;
    }

    fn forgetSeeks(self: *Player) void {
        self.scrub = null;
        self.seek_want = null;
        self.seek_busy_since = 0;
    }

    fn seekBy(self: *Player, seconds: f64) void {
        // A relative seek starts from mpv's own time: a drag's place no longer counts.
        self.scrub = null;
        self.seek_want = null;
        var buf: [32]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{d}", .{seconds}, 0) catch return;
        self.command(&.{ "seek", z.ptr, "relative+exact" });
    }

    /// A seek from the keyboard: shows the ±seconds badge on its side.
    fn nudgeBy(self: *Player, seconds: f64) void {
        self.seekBy(seconds);
        self.nudge = nextNudge(self.nudge, seconds, sys.monoNs());
    }

    fn togglePause(self: *Player) void {
        if (self.eof and self.paused) {
            // At the end: play again from the start.
            self.seekTo(0, true);
            self.eof = false;
        }
        self.paused = !self.paused;
        self.setFlag("pause", self.paused);
        self.flash_icon = if (self.paused) .pause else .play;
        self.flash_since = sys.monoNs();
    }

    fn setVolume(self: *Player, v: f64) void {
        self.volume = std.math.clamp(v, 0, 100);
        self.setDouble("volume", self.volume);
        if (self.muted and self.volume > 0) {
            self.muted = false;
            self.setFlag("mute", false);
        }
    }

    fn setSpeed(self: *Player, v: f64) void {
        const pace = speed_mod.tidy(v);
        if (pace == self.speed) return;
        self.speed = pace;
        self.setDouble("speed", pace);
    }

    /// The speed mpv itself plays at, for the window tests.
    pub fn mpvSpeed(self: *Player) f64 {
        return self.getDouble("speed") orelse 0;
    }

    /// The wheel over the speed's button or slider, turned `turn` notches down: a step for each.
    fn wheelSpeed(self: *Player, turn: f32) void {
        // Turned the other way: what was left of the first way doesn't count.
        if (self.speed_wheel * turn < 0) self.speed_wheel = 0;
        self.speed_wheel += turn;
        while (@abs(self.speed_wheel) >= 1) {
            const down = self.speed_wheel > 0;
            self.setSpeed(speed_mod.step(self.speed, !down));
            self.speed_wheel -= if (down) 1 else -1;
        }
    }

    fn toggleSubtitles(self: *Player) void {
        if (self.sub_tracks == 0) return;
        self.subs_wanted = !self.subs_on;
        self.showSubtitles(self.subs_wanted);
    }

    /// Shows the best subtitle track (English, then Hindi, then the first), or none.
    fn showSubtitles(self: *Player, on: bool) void {
        self.subs_on = on and self.sub_track != null;
        if (!self.subs_on) {
            self.command(&.{ "set", "sid", "no" });
            return;
        }
        var buf: [24]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{d}", .{self.sub_track.?}, 0) catch return;
        self.command(&.{ "set", "sid", z.ptr });
    }

    /// Reads what libmpv sent. True if the picture or the controls changed.
    pub fn wake(self: *Player) bool {
        sys.drain(self.wake_fd);
        var changed = false;
        while (true) {
            const ev = self.api.mpv_wait_event(self.mpv, 0);
            switch (ev.event_id) {
                event_none => break,
                event_property => {
                    const prop: *const EventProperty = @ptrCast(@alignCast(ev.data.?));
                    const which: Watch = @fromBackingInt(@intCast(ev.reply_userdata));
                    self.property(which, prop);
                    if (showsChange(which, self.shown)) changed = true;
                },
                event_file_loaded => {
                    self.loaded = true;
                    self.loadChapters();
                    self.countTracks();
                    // Subtitles were on for the last video: on for this one too, if it has any
                    // (one without keeps the wish for the next).
                    if (self.subs_wanted) self.showSubtitles(true);
                    log.eventf("player.loaded", "duration={d:.1} chapters={d} subs={d}", .{ self.duration, self.chapters.items.len, self.sub_tracks });
                    changed = true;
                },
                event_playback_restart => {
                    self.seekDone();
                    changed = true;
                },
                event_end_file => {
                    const end: *const EventEndFile = @ptrCast(@alignCast(ev.data.?));
                    self.forgetSeeks();
                    if (end.reason == end_error) {
                        // Nothing to continue from.
                        self.resume_until = 0;
                        const words = std.fmt.allocPrint(self.gpa, "This video can't be played: {s}.", .{self.api.mpv_error_string(end.err)}) catch null;
                        if (self.failed) |f| self.gpa.free(f);
                        self.failed = words;
                        log.warnf("player.failed", "{s}", .{self.api.mpv_error_string(end.err)});
                        changed = true;
                    }
                },
                event_log => {
                    const m: *const LogMessage = @ptrCast(@alignCast(ev.data.?));
                    const text = std.mem.trimEnd(u8, std.mem.span(m.text), "\n");
                    log.notef("player.mpv", "{s}: {s}", .{ std.mem.span(m.prefix), text });
                },
                event_shutdown => break,
                else => {},
            }
        }
        if (self.frame_ready.swap(false, .acquire)) {
            if (self.render_ctx) |ctx| {
                if (self.api.mpv_render_context_update(ctx) & update_frame != 0) {
                    self.must_render = true;
                    changed = true;
                }
            }
        }
        if (changed) self.wants_frame = true;
        return changed;
    }

    /// Whether news of `which` changes what is drawn. The time and the chapter show only on
    /// the controls: with them gone (`shown` 0), mpv's several reports a second draw nothing new
    /// (a playing video's own frames draw it anyway).
    fn showsChange(which: Watch, shown: f32) bool {
        return switch (which) {
            .time, .chapter => shown > 0,
            else => true,
        };
    }

    fn property(self: *Player, which: Watch, prop: *const EventProperty) void {
        const data = prop.data orelse {
            // Unavailable (no file yet, or none): back to defaults.
            switch (which) {
                .time => {},
                .chapter => self.chapter = -1,
                else => {},
            }
            return;
        };
        switch (which) {
            .time => {
                self.time = @as(*const f64, @ptrCast(@alignCast(data))).*;
                self.time_known = true;
            },
            .duration => self.duration = @as(*const f64, @ptrCast(@alignCast(data))).*,
            // While the person drags it, their place counts (mpv's answers lag behind).
            .volume => if (self.drag != .volume) {
                self.volume = @as(*const f64, @ptrCast(@alignCast(data))).*;
            },
            .pause => self.paused = @as(*const c_int, @ptrCast(@alignCast(data))).* != 0,
            .mute => self.muted = @as(*const c_int, @ptrCast(@alignCast(data))).* != 0,
            .eof => {
                const at_end = @as(*const c_int, @ptrCast(@alignCast(data))).* != 0;
                if (at_end and !self.eof and self.loaded) {
                    self.eof = true;
                    self.ended = true;
                    log.event("player.end", "");
                }
                if (!at_end) self.eof = false;
            },
            .chapter => self.chapter = @as(*const i64, @ptrCast(@alignCast(data))).*,
            // Before the file is in, "no" is only the starting value, not a choice.
            .sid => if (self.loaded) {
                const s: *const [*:0]const u8 = @ptrCast(@alignCast(data));
                self.subs_on = !std.mem.eql(u8, std.mem.span(s.*), "no");
            },
            .chapters => if (self.loaded) self.loadChapters(),
            .tracks => if (self.loaded) self.countTracks(),
        }
    }

    fn getDouble(self: *Player, name: [*:0]const u8) ?f64 {
        var v: f64 = 0;
        if (self.api.mpv_get_property(self.mpv, name, format_double, &v) < 0) return null;
        return v;
    }

    /// The picture's shape as shown (its display aspect applied, and turned if it was filmed
    /// sideways) and the video's own rows (turned too), once the video is loaded.
    pub fn videoSize(self: *Player) ?Picture {
        const w = self.getInt("video-out-params/dw") orelse return null;
        const h = self.getInt("video-out-params/dh") orelse return null;
        const columns = self.getInt("video-out-params/w") orelse return null;
        const rows = self.getInt("video-out-params/h") orelse return null;
        if (w <= 0 or h <= 0 or columns <= 0 or rows <= 0) return null;
        // mpv gives the sizes from before it turns the picture.
        const turned = @mod(self.getInt("video-out-params/rotate") orelse 0, 180) == 90;
        return if (turned) .{ .w = h, .h = w, .rows = columns } else .{ .w = w, .h = h, .rows = rows };
    }

    fn getInt(self: *Player, name: [*:0]const u8) ?i64 {
        var v: i64 = 0;
        if (self.api.mpv_get_property(self.mpv, name, format_int64, &v) < 0) return null;
        return v;
    }

    fn getFlag(self: *Player, name: [*:0]const u8) bool {
        var v: c_int = 0;
        if (self.api.mpv_get_property(self.mpv, name, format_flag, &v) < 0) return false;
        return v != 0;
    }

    fn loadChapters(self: *Player) void {
        for (self.chapters.items) |c| self.gpa.free(c.name);
        self.chapters.clearRetainingCapacity();
        const count: usize = @intCast(@max(0, @min(self.getInt("chapter-list/count") orelse 0, 500)));
        for (0..count) |i| {
            var nb: [64]u8 = undefined;
            const tn = std.fmt.bufPrintSentinel(&nb, "chapter-list/{d}/time", .{i}, 0) catch continue;
            const t = self.getDouble(tn.ptr) orelse continue;
            var tb: [64]u8 = undefined;
            const title_name = std.fmt.bufPrintSentinel(&tb, "chapter-list/{d}/title", .{i}, 0) catch continue;
            var name: []const u8 = "";
            var is_sponsor = false;
            if (self.api.mpv_get_property_string(self.mpv, title_name.ptr)) |s| {
                defer self.api.mpv_free(s);
                const parsed = chapterName(std.mem.span(s));
                name = self.gpa.dupe(u8, parsed.name) catch "";
                is_sponsor = parsed.sponsor;
            }
            self.chapters.append(self.gpa, .{ .time = t, .name = name, .sponsor = is_sponsor }) catch {};
        }
    }

    fn countTracks(self: *Player) void {
        const count: usize = @intCast(@max(0, @min(self.getInt("track-list/count") orelse 0, 200)));
        var subs: usize = 0;
        var best: ?i64 = null;
        var best_rank: u8 = 0;
        for (0..count) |i| {
            var nb: [64]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&nb, "track-list/{d}/type", .{i}, 0) catch continue;
            const s = self.api.mpv_get_property_string(self.mpv, name.ptr) orelse continue;
            defer self.api.mpv_free(s);
            if (!std.mem.eql(u8, std.mem.span(s), "sub")) continue;
            subs += 1;
            var ib: [64]u8 = undefined;
            const id_name = std.fmt.bufPrintSentinel(&ib, "track-list/{d}/id", .{i}, 0) catch continue;
            const id = self.getInt(id_name.ptr) orelse continue;
            var lb: [64]u8 = undefined;
            const lang_name = std.fmt.bufPrintSentinel(&lb, "track-list/{d}/lang", .{i}, 0) catch continue;
            var rank: u8 = 1;
            if (self.api.mpv_get_property_string(self.mpv, lang_name.ptr)) |l| {
                defer self.api.mpv_free(l);
                const lang = std.mem.span(l);
                if (std.mem.startsWith(u8, lang, "en")) rank = 3 else if (std.mem.startsWith(u8, lang, "hi")) rank = 2;
            }
            if (rank > best_rank) {
                best_rank = rank;
                best = id;
            }
        }
        self.sub_tracks = subs;
        self.sub_track = best;
    }

    // -----------------------------------------------------------------------------------------
    // Drawing.

    /// When the app should wake to draw again with nothing else happening: the soonest of the
    /// controls fading, "Continuing from" going, a seek to send again, the badge fading.
    pub fn deadline(self: *const Player) ?u64 {
        var at: ?u64 = null;
        if (self.shown > 0 and self.canHide()) at = sooner(at, self.last_motion + fade_after_ns);
        if (self.resume_until != 0) at = sooner(at, self.resume_until);
        if (self.seek_busy_since != 0) {
            if (self.seek_want != null) at = sooner(at, self.seek_busy_since + seek_retry_ns);
            at = sooner(at, self.seek_busy_since + seek_lost_ns);
        }
        if (self.nudge) |n| at = sooner(at, n.at + nudge_hold_ns);
        return at;
    }

    fn sooner(a: ?u64, b: u64) u64 {
        return if (a) |x| @min(x, b) else b;
    }

    /// Whether the controls may fade: playing or paused, but not while the pointer rests on
    /// them, something is dragged, or there is nothing to watch yet.
    fn canHide(self: *const Player) bool {
        if (!self.loaded or self.failed != null or self.drag != .none) return false;
        if (self.pointer) |pt| for (self.hits.items) |h| {
            switch (h.what) {
                .panel, .top, .speed_slider => if (h.rect.contains(pt[0], pt[1])) return false,
                else => {},
            }
        };
        return true;
    }

    /// Draws into the video texture: call after `draw` (which sizes it, and says whether glass
    /// shows), before the renderer draws the frame.
    pub fn render(self: *Player, fw: u32, fh: u32) void {
        _ = fw;
        _ = fh;
        if (self.texture == 0) return;
        if (self.must_render) self.renderFrame();
        // The glass samples the mipmaps: made again only when it shows over a new frame. Here,
        // not with the frame: paused with the controls gone, the next frame drawn (the pointer
        // moved, a key) shows glass over a picture whose mipmaps were never made.
        if (mipsNeeded(self.mips_stale, self.glass_used)) {
            const g = self.renderer.api;
            g.glActiveTexture(gl.TEXTURE0);
            g.glBindTexture(gl.TEXTURE_2D, self.texture);
            g.glGenerateMipmap(gl.TEXTURE_2D);
            self.mips_stale = false;
        }
    }

    fn renderFrame(self: *Player) void {
        const ctx = self.render_ctx orelse return;
        self.must_render = false;
        const g = self.renderer.api;
        const fbo: GlFbo = .{ .fbo = @intCast(self.fbo), .w = @intCast(self.tex_w), .h = @intCast(self.tex_h), .internal_format = 0 };
        var flip: c_int = 0;
        // Never wait here for the frame's time: input and the controls would stall with it.
        var block: c_int = 0;
        const params = [_]Param{
            .{ .kind = param_opengl_fbo, .data = &fbo },
            .{ .kind = param_flip_y, .data = &flip },
            .{ .kind = param_block_for_target_time, .data = &block },
            .{ .kind = 0, .data = null },
        };
        _ = self.api.mpv_render_context_render(ctx, &params);
        if (!self.decoder_logged and self.loaded and self.time > 0) {
            self.decoder_logged = true;
            const hw = self.api.mpv_get_property_string(self.mpv, "hwdec-current");
            defer if (hw) |s| self.api.mpv_free(s);
            const codec = self.api.mpv_get_property_string(self.mpv, "video-codec");
            defer if (codec) |s| self.api.mpv_free(s);
            log.eventf("player.decoder", "hwdec={s} codec={s}", .{ if (hw) |s| std.mem.span(s) else "no", if (codec) |s| std.mem.span(s) else "?" });
        }
        // mpv leaves its own state behind: put back what the renderer counts on.
        g.glBindFramebuffer(gl.FRAMEBUFFER, 0);
        g.glDisable(gl.SCISSOR_TEST);
        // Software decoding uploads through pixel buffers: unbind, so glyph uploads read memory.
        g.glBindBuffer(pixel_unpack_buffer, 0);
        g.glPixelStorei(unpack_row_length, 0);
        self.mips_stale = true;
    }

    /// After the frame is on screen: lets mpv time the next one.
    pub fn presented(self: *Player) void {
        if (self.render_ctx) |ctx| self.api.mpv_render_context_report_swap(ctx);
    }

    fn ensureTexture(self: *Player, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        if (self.texture != 0 and w == self.tex_w and h == self.tex_h) return;
        const g = self.renderer.api;
        if (self.texture != 0) self.renderer.deleteTexture(self.texture);
        if (self.fbo == 0) g.glGenFramebuffers(1, @ptrCast(&self.fbo));
        self.texture = self.renderer.texture(w, h, .rgba, null);
        g.glBindTexture(gl.TEXTURE_2D, self.texture);
        g.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
        // Complete from the start (every level), whether or not glass ever asks for them again.
        g.glGenerateMipmap(gl.TEXTURE_2D);
        g.glBindFramebuffer(gl.FRAMEBUFFER, self.fbo);
        g.glFramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.texture, 0);
        g.glClearColor(0, 0, 0, 1);
        g.glClear(gl.COLOR_BUFFER_BIT);
        g.glBindFramebuffer(gl.FRAMEBUFFER, 0);
        self.tex_w = w;
        self.tex_h = h;
        self.must_render = true;
    }

    fn hit(self: *Player, r: Rect, what: What) void {
        self.hits.append(self.gpa, .{ .rect = r, .what = what }) catch {};
    }

    fn hitAt(self: *const Player, x: f32, y: f32) ?What {
        var i = self.hits.items.len;
        while (i > 0) {
            i -= 1;
            if (self.hits.items[i].rect.contains(x, y)) return self.hits.items[i].what;
        }
        return null;
    }

    fn under(self: *const Player) ?What {
        const pt = self.pointer orelse return null;
        return self.hitAt(pt[0], pt[1]);
    }

    /// What the pointer is doing to `what`: while one thing is held, nothing else lights up.
    fn reaction(self: *const Player, what: What) controls_mod.Reaction {
        const holds: controls_mod.Holds = .{
            .hot = if (self.hot) |h| whatId(h) else null,
            .active = if (self.pressed) |h| whatId(h) else null,
        };
        return holds.on(whatId(what), true);
    }

    /// How far `what` shows its hover and press in this frame.
    fn react(self: *Player, what: What) controls_mod.Shown {
        return self.controls.react(whatId(what), self.reaction(what));
    }

    fn whatId(what: What) u64 {
        return @as(u64, @backingInt(what)) + 1;
    }

    /// Frosted glass over the video in `r`.
    fn glass(self: *Player, p: *gfx.Painter, r: Rect, radius: f32, corner: gfx.Corner) void {
        self.tintedGlass(p, r, radius, corner, film.glass);
    }

    fn tintedGlass(self: *Player, p: *gfx.Painter, r: Rect, radius: f32, corner: gfx.Corner, shade: Color) void {
        if (self.texture != 0 and self.w > 0 and self.h > 0) {
            self.glass_used = true;
            const uv = [4]f32{ r.x / self.w, r.y / self.h, (r.x + r.w) / self.w, (r.y + r.h) / self.h };
            p.blur(self.texture, r, radius, corner, uv, 4 + std.math.log2(@max(p.scale, 1)));
        }
        p.boxBorder(r, radius, corner, if (self.texture != 0) shade else film.glass_solid, film.edge, 1);
    }

    pub fn draw(self: *Player, p: *gfx.Painter, ic: *icons.Cache, w: f32, h: f32, now: u64, floating: bool) void {
        const dt: f32 = @floatFromInt(@min(now -| self.last_frame, 100 * std.time.ns_per_ms));
        self.last_frame = now;
        self.w = w;
        self.h = h;
        self.hot = self.under();
        self.hits.clearRetainingCapacity();
        self.controls.begin(now);
        self.animating = false;
        defer {
            self.controls.end();
            // Still fading, or what came under a still pointer isn't what it was on (the pill
            // went, the controls came back): one more frame.
            if (self.controls.moving or self.hot != self.under()) self.animating = true;
        }
        self.wants_frame = false;
        self.glass_used = false;
        const full: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
        const radius: f32 = if (floating) gfx.window_radius else 0;
        self.ensureTexture(@intFromFloat(@round(w * p.scale)), @intFromFloat(@round(h * p.scale)));

        // The video fills the window, opaque (black where mpv leaves bands, whatever alpha it
        // writes there): the window tells the compositor so, and nothing need go under it.
        if (self.texture != 0) p.opaqueImage(self.texture, full, radius, .square) else p.box(full, radius, .square, Color.hex(0x000000));
        if (self.failed) |words| {
            const tw = @min(self.fonts.width(words, message_style, p.scale), w - 48);
            _ = self.fonts.drawText(p, words, message_style, (w - tw) / 2, baseline(h * 0.42, message_style.size), film.text, w - 48);
        } else if (!self.loaded) {
            const words = "Opening…";
            const tw = self.fonts.width(words, message_style, p.scale);
            _ = self.fonts.drawText(p, words, message_style, (w - tw) / 2, baseline(h * 0.42, message_style.size), film.dim, null);
        }

        // A seek mpv took too long over (or never answered): send the next anyway.
        if (self.seek_busy_since != 0 and now -| self.seek_busy_since >= seek_lost_ns) {
            self.seek_busy_since = 0;
            if (self.drag != .seek and self.seek_want == null) self.scrub = null;
        }
        self.pumpSeek(now);
        const shown_time = self.shownTime();

        // Show or fade the controls.
        const want: f32 = if (!self.canHide() or now -| self.last_motion < fade_after_ns) 1 else 0;
        if (self.shown != want) {
            const step = dt / fade_ns;
            self.shown = if (want > self.shown) @min(want, self.shown + step) else @max(want, self.shown - step);
            if (self.shown != want) self.animating = true;
        }
        // Subtitles move up above the panel while it shows (mpv counts in 720ths of the height,
        // so the margin changes with the window's height too: fullscreen, T, a resize).
        if (self.loaded and h > 0) {
            const margin = subMargin(if (want == 1 and self.subs_on) h - panelRect(w, h).y else null, h);
            if (margin != self.last_sub_margin) {
                self.last_sub_margin = margin;
                var mb: [16]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&mb, "{d}", .{margin}, 0) catch "34";
                self.command(&.{ "set", "sub-margin-y", z.ptr });
            }
        }
        const hide_cursor = self.shown == 0 and self.pointer != null;
        if (hide_cursor != self.cursor_hidden) {
            self.cursor_hidden = hide_cursor;
            self.window.setAppCursor(if (hide_cursor) .hidden else .default);
        }

        // The play/pause flash in the middle.
        if (self.flash_since != 0 and now -| self.flash_since < flash_ns) {
            const k = 1 - @as(f32, @floatFromInt(now - self.flash_since)) / @as(f32, @floatFromInt(flash_ns));
            p.opacity = k;
            const cx = w / 2;
            const cy = h * 0.45;
            const r: Rect = .{ .x = cx - 37, .y = cy - 37, .w = 74, .h = 74 };
            self.glass(p, r, 37, .round);
            ic.draw(&self.fonts.alpha, p, self.flash_icon, cx, cy, 30, film.text);
            p.opacity = 1;
            self.animating = true;
        }

        // The ±seconds badge of a key seek, on its side.
        if (self.nudge) |n| {
            const age = now -| n.at;
            if (nudgeAlpha(age)) |k| {
                p.opacity = k;
                self.drawNudge(p, ic, n, w, h);
                p.opacity = 1;
                if (age >= nudge_hold_ns) self.animating = true;
            } else self.nudge = null;
        }

        // "Continuing from 4:12   Start over", for 4 s after opening.
        if (self.resume_until != 0) {
            if (now >= self.resume_until) {
                self.resume_until = 0;
            } else {
                var buf: [64]u8 = undefined;
                var cb: [16]u8 = undefined;
                const words = std.fmt.bufPrint(&buf, "Continuing from {s}", .{progress.clock(&cb, @intFromFloat(self.started_at))}) catch "";
                const a = self.fonts.width(words, text_style, p.scale);
                const b = self.fonts.width("Start over", title_style, p.scale);
                const pw = top_text + a + 8 + b + 20 + top_pad;
                const r: Rect = .{ .x = @round((w - pw) / 2), .y = edge + top_h + 8, .w = pw, .h = top_h };
                self.glass(p, r, glass_radius, .square);
                const cy = r.y + r.h / 2;
                _ = self.fonts.drawText(p, words, text_style, r.x + top_text, centred(cy, text_style.size), film.text, null);
                const over: Rect = .{ .x = r.right() - top_pad - b - 20, .y = cy - top_button / 2, .w = b + 20, .h = top_button };
                const look = self.plate(p, over, top_radius, controls_mod.player, .start_over);
                _ = self.fonts.drawText(p, "Start over", title_style, over.x + 10, centred(cy, title_style.size), look.text, null);
                self.hit(over, .start_over);
            }
        }

        // The speed's slider goes when the controls do.
        if (self.shown <= 0) {
            self.speed_open = false;
            self.speed_shown = 0;
            self.speed_button = 0;
            return;
        }
        const speed_want: f32 = if (self.speed_open) 1 else 0;
        if (self.speed_shown != speed_want) {
            const step = dt / speed_fade_ns;
            self.speed_shown = if (self.speed_open) @min(1, self.speed_shown + step) else @max(0, self.speed_shown - step);
            if (self.speed_shown != speed_want) self.animating = true;
        }
        p.opacity = self.shown;
        defer p.opacity = 1;

        self.drawTop(p, ic, w);

        const panel = panelRect(w, h);
        self.tintedGlass(p, panel, panel_radius, .square, film.panel);
        self.hit(panel, .panel);

        // The seek bar, in chapters.
        const line = seekLine(panel);
        const seek_y = line.y + line.h / 2;
        self.hit(.{ .x = line.x - 6, .y = seek_y - 12, .w = line.w + 12, .h = 24 }, .seek);
        const hot_seek = self.reaction(.seek).hovered or self.drag == .seek;
        const th: f32 = if (hot_seek) 7 else line.h;
        const track: Rect = .{ .x = line.x, .y = seek_y - th / 2, .w = line.w, .h = th };
        const total = if (self.duration > 0) self.duration else 1;
        const xOf = struct {
            fn f(t: Rect, d: f64, s: f64) f32 {
                return t.x + @as(f32, @floatCast(std.math.clamp(s / d, 0, 1))) * t.w;
            }
        }.f;
        const now_x = xOf(track, total, shown_time);
        const gap: f32 = 3;
        if (self.chapters.items.len > 1) {
            for (self.chapters.items, 0..) |c, i| {
                const end = if (i + 1 < self.chapters.items.len) self.chapters.items[i + 1].time else total;
                var x0 = xOf(track, total, c.time);
                var x1 = xOf(track, total, end);
                if (i > 0) x0 += gap / 2;
                if (i + 1 < self.chapters.items.len) x1 -= gap / 2;
                if (x1 - x0 < 1) continue;
                const seg: Rect = .{ .x = x0, .y = track.y, .w = x1 - x0, .h = th };
                p.box(seg, th / 2, .round, if (c.sponsor) film.sponsor else film.track);
                if (now_x > x0) {
                    p.pushClip(.{ .x = x0, .y = track.y - 1, .w = @min(now_x, x1) - x0, .h = th + 2 });
                    p.box(seg, th / 2, .round, self.accent);
                    p.popClip();
                }
            }
        } else {
            p.box(track, th / 2, .round, film.track);
            if (now_x > track.x) {
                p.pushClip(.{ .x = track.x, .y = track.y - 1, .w = now_x - track.x, .h = th + 2 });
                p.box(track, th / 2, .round, self.accent);
                p.popClip();
            }
        }
        knob(p, now_x, seek_y);

        self.drawButtons(p, ic, panel, w >= roomy_from, shown_time, dt);

        if (self.speed_shown > 0) {
            p.opacity = self.shown * self.speed_shown;
            self.drawSpeedSlider(p, speedRect(panel));
            p.opacity = self.shown;
        }

        // What the pointer is over on the seek bar: the time and chapter there.
        if (hot_seek) if (self.pointer) |pt| {
            const f = std.math.clamp((pt[0] - track.x) / track.w, 0, 1);
            const at = f * @as(f32, @floatCast(total));
            var tbuf: [16]u8 = undefined;
            var lbuf: [120]u8 = undefined;
            const name = self.chapterAt(at);
            const words = if (name.len > 0)
                std.fmt.bufPrint(&lbuf, "{s} · {s}", .{ progress.clock(&tbuf, @intFromFloat(at)), text_mod.utf8Prefix(name, 90) }) catch ""
            else
                progress.clock(&tbuf, @intFromFloat(at));
            // Never wider than the window (a long chapter name in a narrow one): cut with "…".
            const tw = @min(self.fonts.width(words, tip_style, p.scale), @max(20, w - 32));
            const ww = tw + 20;
            const bx = std.math.clamp(pt[0] - ww / 2, edge, @max(edge, w - ww - edge));
            // Above the speed's slider, where that is in the way.
            const slider = speedRect(panel);
            const over = self.speed_open and bx < slider.right() and bx + ww > slider.x;
            const box: Rect = .{ .x = bx, .y = (if (over) slider.y else panel.y) - 8 - 26, .w = ww, .h = 26 };
            self.glass(p, box, 7, .square);
            _ = self.fonts.drawText(p, words, tip_style, box.x + 10, centred(box.y + box.h / 2, tip_style.size), film.text, tw);
        };
    }

    /// The glass at the top: at the left the way back and the title, with the chapter's name where there is room for
    /// it, and at the right the window's own buttons.
    fn drawTop(self: *Player, p: *gfx.Painter, ic: *icons.Cache, w: f32) void {
        const cy = edge + top_h / 2;
        // Where every app has them, moved in onto the glass.
        const own = ui_mod.windowButtons(w);
        var right = w - edge;
        if (own.at(.close)) |last| {
            const dx = w - edge - top_pad - (last.x + last.w);
            const dy = cy - (last.y + last.h / 2);
            const first = own.at(.minimize) orelse last;
            right = first.x + dx - top_pad;
            const r: Rect = .{ .x = right, .y = edge, .w = w - edge - right, .h = top_h };
            self.glass(p, r, glass_radius, .square);
            self.hit(r, .top);
            right -= 8;
            for ([_]ui_mod.WindowButton{ .minimize, .maximize, .close }, [_]What{ .minimize, .maximize, .shut }) |which, what| {
                const b = own.at(which) orelse continue;
                const at: Rect = .{ .x = b.x + dx, .y = b.y + dy, .w = b.w, .h = b.h };
                ui_mod.drawWindowButton(p, ic, self.fonts, which, at, self.react(what).hover, .{ .rest = film.text, .lit = white, .plate = Color.white(0.10) }, true, self.window.states.maximized);
                self.hit(at, what);
            }
        }

        const title = self.title;
        const gap: f32 = 6;
        const text_x = edge + top_pad + top_button + gap;
        const room = right - top_text - text_x;
        const tw = if (title.len == 0 or room < 40) 0 else @min(self.fonts.width(title, title_style, p.scale), room);
        // The chapter only beside the whole title, and only if enough of its name can be read.
        var chapter: []const u8 = "";
        if (self.chapter >= 0 and self.chapter < self.chapters.items.len) chapter = self.chapters.items[@intCast(self.chapter)].name;
        const chapter_room = room - tw - 12;
        if (tw == 0 or chapter_room < 60) chapter = "";
        const cw = if (chapter.len == 0) 0 else @min(self.fonts.width(chapter, text_style, p.scale), chapter_room);

        const r: Rect = .{ .x = edge, .y = edge, .w = if (tw == 0) top_button + 2 * top_pad else text_x - edge + tw + (if (cw > 0) 12 + cw else 0) + top_text, .h = top_h };
        self.glass(p, r, glass_radius, .square);
        self.hit(r, .top);
        const back: Rect = .{ .x = edge + top_pad, .y = cy - top_button / 2, .w = top_button, .h = top_button };
        const look = self.plate(p, back, top_radius, controls_mod.player, .back);
        ic.draw(&self.fonts.alpha, p, .back, back.x + back.w / 2, back.y + back.h / 2, 18, look.text);
        self.hit(back, .back);
        if (tw > 0) _ = self.fonts.drawText(p, title, title_style, text_x, centred(cy, title_style.size), film.text, tw);
        if (cw > 0) _ = self.fonts.drawText(p, chapter, text_style, text_x + tw + 12, centred(cy, text_style.size), film.dim, cw);
    }

    /// Under the seek bar: at the left play, ten seconds either way, the sound and the time; at the right the speed, the
    /// subtitles and fullscreen.
    fn drawButtons(self: *Player, p: *gfx.Painter, ic: *icons.Cache, panel: Rect, roomy: bool, shown_time: f64, dt: f32) void {
        const cy = panel.y + 36 + button / 2;
        var x = panel.x + buttons_pad;
        x = self.fromLeft(p, ic, x, cy, if (self.paused) .play else .pause, .play);
        if (roomy) {
            x = self.fromLeft(p, ic, x, cy, .back10, .back10);
            x = self.fromLeft(p, ic, x, cy, .forward10, .forward10);
        }
        x = self.fromLeft(p, ic, x, cy, if (self.muted or self.volume == 0) .muted else .volume, .mute);
        if (roomy) {
            const line: Rect = .{ .x = x + 6, .y = cy - 2, .w = volume_w, .h = 4 };
            // As much more than the line at either end as `volumeAt` takes off again.
            self.hit(.{ .x = line.x - volume_more, .y = cy - 12, .w = line.w + 2 * volume_more, .h = 24 }, .volume);
            const level: f32 = if (self.muted) 0 else @floatCast(self.volume / 100);
            p.box(line, 2, .round, film.track);
            if (level > 0) p.box(.{ .x = line.x, .y = line.y, .w = line.w * level, .h = line.h }, 2, .round, film.text);
            if (self.reaction(.volume).hovered or self.drag == .volume) p.circle(line.x + line.w * level, cy, 5.5, film.text);
            x = line.right() + 6;
        }

        var right = panel.right() - buttons_pad;
        right = self.fromRight(p, ic, right, cy, if (self.window.states.fullscreen) .unfullscreen else .fullscreen, .fullscreen, false);
        if (self.sub_tracks > 0) right = self.fromRight(p, ic, right, cy, .subtitles, .subtitles, self.subs_on);
        right = self.drawSpeedButton(p, right, cy, dt);

        var now_buf: [16]u8 = undefined;
        var all_buf: [16]u8 = undefined;
        var buf: [24]u8 = undefined;
        const at = progress.clock(&now_buf, @intFromFloat(@max(shown_time, 0)));
        const whole = std.fmt.bufPrint(&buf, " / {s}", .{progress.clock(&all_buf, @intFromFloat(@max(self.duration, 0)))}) catch "";
        const text_x = x + 6;
        const aw = self.fonts.drawText(p, at, time_style, text_x, centred(cy, time_style.size), film.text, null);
        // A small window has no room for how long it is. Measured with the time at its widest (as wide as the end's),
        // so it doesn't come and go as the video plays.
        const ww = self.fonts.width(whole, time_style, p.scale);
        if (text_x + 2 * ww - self.fonts.width(" / ", time_style, p.scale) <= right)
            _ = self.fonts.drawText(p, whole, time_style, text_x + aw, centred(cy, time_style.size), film.dim, null);
    }

    /// The controls' panel, low in the middle of a `w`×`h` window; in a narrow one from side to side.
    fn panelRect(w: f32, h: f32) Rect {
        const wide = @min(panel_w, w - 2 * edge);
        return .{ .x = @round((w - wide) / 2), .y = h - (if (w >= roomy_from) panel_up else edge) - panel_h, .w = wide, .h = panel_h };
    }

    fn seekLine(panel: Rect) Rect {
        return .{ .x = panel.x + panel_pad, .y = panel.y + 20 - 2.5, .w = panel.w - 2 * panel_pad, .h = 5 };
    }

    /// The speed's slider, over the panel's right end.
    fn speedRect(panel: Rect) Rect {
        const w = @min(speed_w, panel.w);
        return .{ .x = panel.right() - w, .y = panel.y - speed_gap - speed_h, .w = w, .h = speed_h };
    }

    /// The speed's button: the speed itself, in the app's colour when it isn't 1×, lit while its slider is open. A square
    /// like the others for "1×", wider for longer words. Returns the next right edge, which leaves room for the longest:
    /// nothing beside it moves.
    fn drawSpeedButton(self: *Player, p: *gfx.Painter, right: f32, cy: f32, dt: f32) f32 {
        var buf: [16]u8 = undefined;
        const words = speed_mod.words(&buf, self.speed);
        const tw = self.fonts.width(words, speed_style, p.scale);
        const longest = self.fonts.width("0.25×", speed_style, p.scale);
        const want = speedButtonWidth(tw);
        if (self.speed_button == 0) self.speed_button = want;
        if (self.speed_button != want) {
            const step = speed_grow * dt / std.time.ns_per_s;
            self.speed_button = if (want > self.speed_button) @min(want, self.speed_button + step) else @max(want, self.speed_button - step);
            if (self.speed_button != want) self.animating = true;
        }
        const r: Rect = .{ .x = right - self.speed_button, .y = cy - button / 2, .w = self.speed_button, .h = button };
        const look = self.plate(p, r, button_radius, if (self.speed_open) controls_mod.player_open else controls_mod.player, .speed);
        _ = self.fonts.drawText(p, words, speed_style, r.x + (r.w - tw) / 2, centred(cy, speed_style.size), if (self.speed != 1) self.accent else look.text, null);
        self.hit(r, .speed);
        return right - speedButtonWidth(longest) - button_gap;
    }

    fn drawSpeedSlider(self: *Player, p: *gfx.Painter, r: Rect) void {
        self.tintedGlass(p, r, speed_radius, .square, film.slider);
        // Fading out it is gone already: a click there is the video's.
        if (self.speed_open) self.hit(r, .speed_slider);
        const left = r.x + speed_pad;
        const width = r.w - 2 * speed_pad;
        const line_y = r.y + 16;
        const knob_x = left + speed_mod.place(self.speed) * width;
        const one = left + speed_mod.place(1) * width;
        p.box(.{ .x = left, .y = line_y - 2, .w = width, .h = 4 }, 2, .round, film.track);
        // Filled from 1×: how much slower or faster than that.
        if (self.speed != 1) p.box(.{ .x = @min(one, knob_x), .y = line_y - 2, .w = @abs(knob_x - one), .h = 4 }, 2, .round, self.accent);
        for (speed_mod.marks) |m| {
            const mx = left + speed_mod.place(m.speed) * width;
            const h: f32 = if (m.words != null) 8 else 4;
            p.box(.{ .x = mx - 1, .y = line_y - h / 2, .w = 2, .h = h }, 1, .round, film.dim.alpha(if (m.words != null) 1 else 0.69));
            const words = m.words orelse continue;
            const tw = self.fonts.width(words, mark_style, p.scale);
            _ = self.fonts.drawText(p, words, mark_style, mx - tw / 2, centred(r.y + 31, mark_style.size), if (self.speed == m.speed) white else film.dim, null);
        }
        const near = self.react(.speed_slider);
        const ring = @max(near.hover, near.press);
        if (ring > 0) p.circle(knob_x, line_y, knob_r + 4 * ring, Color.white(0.14 * ring));
        knob(p, knob_x, line_y);
    }

    /// The badge: a frosted circle (a capsule when the words need more room) on the left for a
    /// seek back, on the right for one ahead, the chevrons above the seconds, the two together
    /// centred in it.
    fn drawNudge(self: *Player, p: *gfx.Painter, ic: *icons.Cache, n: Nudge, w: f32, h: f32) void {
        var buf: [32]u8 = undefined;
        const secs: u32 = @intFromFloat(@min(@round(n.seconds), 99999));
        const words = std.fmt.bufPrint(&buf, "{s}{d}s", .{ if (n.forward) "+" else "\u{2212}", secs }) catch return;
        const tw = self.fonts.width(words, nudge_style, p.scale);
        const bw = @max(nudge_h, tw + 36);
        const cx = if (n.forward) w * 0.78 else w * 0.22;
        const cy = h * 0.5;
        const r: Rect = .{ .x = @round(cx - bw / 2), .y = @round(cy - nudge_h / 2), .w = bw, .h = nudge_h };
        self.glass(p, r, nudge_h / 2, .round);
        // The block: the chevrons' ink (half the icon's box: their paths span y 6..18 of 24),
        // a gap, then the digits' capital height; centred as one.
        const icon_size: f32 = 26;
        const ink = icon_size / 2;
        const gap: f32 = 6;
        const cap = fonts_mod.cap_height * nudge_style.size;
        const top = cy - (ink + gap + cap) / 2;
        const mid = r.x + r.w / 2;
        ic.draw(&self.fonts.alpha, p, if (n.forward) .fast_forward else .rewind, mid, top + ink / 2, icon_size, film.text);
        _ = self.fonts.drawText(p, words, nudge_style, mid - tw / 2, top + ink + gap + cap, film.text, null);
    }

    fn chapterAt(self: *const Player, at: f32) []const u8 {
        var name: []const u8 = "";
        for (self.chapters.items) |c| {
            if (c.time <= at + 0.01) name = c.name else break;
        }
        return name;
    }

    /// A button's fill, as the pointer leaves it; what it is drawn with comes back.
    fn plate(self: *Player, p: *gfx.Painter, r: Rect, radius: f32, colors: controls_mod.Colors, what: What) controls_mod.Look {
        const look = controls_mod.look(colors, self.react(what));
        if (look.fill.a > 0) p.box(r, radius, .square, look.fill);
        return look;
    }

    /// One of the panel's buttons with its left edge at `x`; returns where the next one starts.
    fn fromLeft(self: *Player, p: *gfx.Painter, ic: *icons.Cache, x: f32, cy: f32, icon: icons.Icon, what: What) f32 {
        self.drawButton(p, ic, .{ .x = x, .y = cy - button / 2, .w = button, .h = button }, icon, what, false);
        return x + button + button_gap;
    }

    /// The same, with its right edge at `right`; returns the next right edge.
    fn fromRight(self: *Player, p: *gfx.Painter, ic: *icons.Cache, right: f32, cy: f32, icon: icons.Icon, what: What, on: bool) f32 {
        self.drawButton(p, ic, .{ .x = right - button, .y = cy - button / 2, .w = button, .h = button }, icon, what, on);
        return right - button - button_gap;
    }

    fn drawButton(self: *Player, p: *gfx.Painter, ic: *icons.Cache, r: Rect, icon: icons.Icon, what: What, on: bool) void {
        const look = self.plate(p, r, button_radius, controls_mod.player, what);
        ic.draw(&self.fonts.alpha, p, icon, r.x + r.w / 2, r.y + r.h / 2, 20, if (on) self.accent else look.text);
        self.hit(r, what);
    }

    // -----------------------------------------------------------------------------------------
    // Input.

    fn seekFraction(self: *const Player, x: f32) f64 {
        const line = seekLine(panelRect(self.w, self.h));
        return std.math.clamp((x - line.x) / @max(line.w, 1), 0, 1);
    }

    fn volumeAt(self: *const Player, x: f32) f64 {
        for (self.hits.items) |h| if (h.what == .volume) {
            return std.math.clamp((x - (h.rect.x + volume_more)) / (h.rect.w - 2 * volume_more), 0, 1) * 100;
        };
        return self.volume;
    }

    fn speedAt(self: *const Player, x: f32) f64 {
        const r = speedRect(panelRect(self.w, self.h));
        return speed_mod.at(x - r.x - speed_pad, r.w - 2 * speed_pad, if (self.speed_dragged) .drag else .press);
    }

    fn woke(self: *Player) void {
        self.last_motion = sys.monoNs();
        if (self.cursor_hidden) {
            self.cursor_hidden = false;
            self.window.setAppCursor(.default);
        }
    }

    pub fn handle(self: *Player, input: window_mod.Input, window: *Window) Reply {
        switch (input) {
            .motion => |m| {
                const was_on = if (self.pointer) |pt| self.hitAt(pt[0], pt[1]) else null;
                const was_hidden = self.cursor_hidden;
                self.pointer = .{ m.x, m.y };
                // Always: the controls' fade waits for the pointer to rest (`deadline`).
                self.woke();
                const dragging = self.drag != .none;
                switch (self.drag) {
                    .seek => self.seekTo(self.seekFraction(m.x) * self.duration, false),
                    .volume => self.setVolume(self.volumeAt(m.x)),
                    .speed => {
                        // A click that trembles stays on the mark it chose.
                        if (@abs(m.x - self.press_at[0]) > 3) self.speed_dragged = true;
                        if (self.speed_dragged) self.setSpeed(self.speedAt(m.x));
                    },
                    .video => if (@abs(m.x - self.press_at[0]) + @abs(m.y - self.press_at[1]) > 5) {
                        self.drag = .none;
                        return .move;
                    },
                    .none => {},
                }
                return if (motionShows(.{
                    .shown = self.shown,
                    .dragging = dragging,
                    .was_on = was_on,
                    .now_on = self.hitAt(m.x, m.y),
                    .cursor_back = was_hidden,
                })) .redraw else .none;
            },
            .leave => {
                self.pointer = null;
                // While a button is held the pointer doesn't leave, unless the compositor took
                // the press: its release never comes. A seek ends where it got to.
                if (self.drag == .seek) if (self.scrub) |at| self.seekTo(at, true);
                self.pressed = null;
                self.drag = .none;
                return .redraw;
            },
            .button => |b| {
                self.pointer = .{ b.x, b.y };
                self.woke();
                if (b.button == window_mod.button_back and b.pressed) return .close;
                if (b.button != window_mod.button_left) return .redraw;
                if (b.pressed) {
                    const what = self.hitAt(b.x, b.y);
                    self.pressed = what;
                    self.press_at = .{ b.x, b.y };
                    if (what) |wh| switch (wh) {
                        .seek => {
                            self.drag = .seek;
                            self.seekTo(self.seekFraction(b.x) * self.duration, false);
                        },
                        .volume => {
                            self.drag = .volume;
                            self.setVolume(self.volumeAt(b.x));
                        },
                        .speed_slider => {
                            self.drag = .speed;
                            self.speed_dragged = false;
                            self.setSpeed(self.speedAt(b.x));
                        },
                        else => {},
                    } else if (self.speed_open) {
                        // A click beside the open slider only closes it.
                        self.speed_open = false;
                    } else self.drag = .video;
                    return .redraw;
                }
                // Release.
                const was = self.pressed;
                const drag = self.drag;
                self.pressed = null;
                self.drag = .none;
                if (drag == .seek) {
                    self.seekTo(self.seekFraction(b.x) * self.duration, true);
                    return .redraw;
                }
                if (drag == .volume or drag == .speed) return .redraw;
                if (drag == .video) {
                    const now = sys.monoNs();
                    const double = now - self.last_click < double_click_ns;
                    self.last_click = if (double) 0 else now;
                    // A click pauses or plays; a double click goes fullscreen (and undoes the
                    // first click's pause).
                    self.togglePause();
                    if (double) {
                        self.flash_since = 0;
                        return .fullscreen;
                    }
                    return .redraw;
                }
                const now_on = self.hitAt(b.x, b.y);
                if (was == null or now_on != was) return .redraw;
                switch (was.?) {
                    .back => return .close,
                    .start_over => {
                        self.seekTo(0, true);
                        self.resume_until = 0;
                    },
                    .play => self.togglePause(),
                    .back10 => self.seekBy(-10),
                    .forward10 => self.seekBy(10),
                    .mute => {
                        self.muted = !self.muted;
                        self.setFlag("mute", self.muted);
                    },
                    .speed => {
                        self.speed_open = !self.speed_open;
                        // A double click: back to 1×, the slider open or closed as it was.
                        const now = sys.monoNs();
                        const double = now - self.last_speed_click < double_click_ns;
                        self.last_speed_click = if (double) 0 else now;
                        if (double) self.setSpeed(1);
                    },
                    .subtitles => self.toggleSubtitles(),
                    .fullscreen => return .fullscreen,
                    .minimize => return .minimize,
                    .maximize => return if (window.states.fullscreen) .fullscreen else .maximize,
                    .shut => return .shut,
                    else => {},
                }
                return .redraw;
            },
            .scroll => |s| {
                self.woke();
                if (self.under()) |on| if (on == .speed or on == .speed_slider) {
                    self.wheelSpeed(if (s.notches != 0) s.notches else s.dy / 15);
                    return .redraw;
                };
                const step: f64 = if (s.wheel) -s.dy / 15 * 5 else -s.dy / 3;
                self.setVolume(self.volume + step);
                return .redraw;
            },
            .key => |k| {
                if (!k.pressed) return .none;
                const ks = @import("app.zig").keysyms;
                // The key's own letter, whatever Caps Lock, Shift or the layout makes of it.
                const sym = k.shortcut;
                // Single keys only: Ctrl and Alt combinations belong to the desktop.
                if ((k.ctrl or k.alt) and sym != ks.Escape) return .none;
                // Seeks show their badge, not the controls: hidden, they stay hidden (the badge
                // says enough); showing, they stay a while longer.
                const step: ?f64 = switch (sym) {
                    ks.Left => -5,
                    ks.Right => 5,
                    'j' => -10,
                    'l' => 10,
                    else => null,
                };
                if (step) |by| {
                    if (self.shown > 0) self.last_motion = sys.monoNs();
                    self.nudgeBy(by);
                    return .redraw;
                }
                const reply: Reply = switch (sym) {
                    ' ', 'k' => blk: {
                        if (!k.repeat) self.togglePause();
                        break :blk .redraw;
                    },
                    '[', ']' => blk: {
                        self.setSpeed(speed_mod.step(self.speed, sym == ']'));
                        break :blk .redraw;
                    },
                    ks.Escape => if (self.speed_open) blk: {
                        self.speed_open = false;
                        break :blk .redraw;
                    } else if (window.states.fullscreen) .fullscreen else .close,
                    ks.Up => blk: {
                        self.setVolume(self.volume + 5);
                        break :blk .redraw;
                    },
                    ks.Down => blk: {
                        self.setVolume(self.volume - 5);
                        break :blk .redraw;
                    },
                    'f', ks.F11 => if (k.repeat) .none else .fullscreen,
                    't' => if (k.repeat) .none else .fit,
                    'm' => blk: {
                        if (!k.repeat) {
                            self.muted = !self.muted;
                            self.setFlag("mute", self.muted);
                        }
                        break :blk .redraw;
                    },
                    'c' => blk: {
                        if (!k.repeat) self.toggleSubtitles();
                        break :blk .redraw;
                    },
                    else => blk: {
                        if (!startsOver(sym)) return .none;
                        // Like YouTube's 0: back to 00:00, playing or paused as it was.
                        self.seekTo(0, true);
                        break :blk .redraw;
                    },
                };
                // Only a key that did something shows the controls.
                self.woke();
                return reply;
            },
            .focus, .resized => return .redraw,
            .text, .close => return .none,
        }
    }
};

/// What a pointer move changed, for `motionShows`.
const Motion = struct {
    /// The controls' opacity before it.
    shown: f32,
    dragging: bool,
    /// What it was over before, and is now.
    was_on: ?What,
    now_on: ?What,
    /// The cursor was hidden (it shows again).
    cursor_back: bool,
};

/// Whether a pointer move needs a frame: the controls come back (or fade still), something is
/// dragged, the pointer goes onto or off a control (its hover), or moves along the seek bar (the
/// time under it). Elsewhere, over the video or the panel, it changes nothing drawn.
fn motionShows(m: Motion) bool {
    if (m.shown < 1 or m.dragging or m.cursor_back) return true;
    if (m.was_on != m.now_on) return true;
    return m.now_on == .seek;
}

/// Whether the mipmaps must be made now: mpv drew a frame they don't have yet, and the frame
/// about to be drawn shows glass, which blurs from them.
fn mipsNeeded(stale: bool, glass_used: bool) bool {
    return stale and glass_used;
}

/// Where a seek may go: not past half a second before the end (mpv would end the file).
fn clampSeek(seconds: f64, duration: f64) f64 {
    if (std.math.isNan(seconds)) return 0;
    const last = if (std.math.isNan(duration)) 0 else @max(duration - 0.5, 0);
    return std.math.clamp(seconds, 0, last);
}

/// Whether a seek can be sent now: mpv is free, it is the exact one that ends a drag, or the
/// one before has taken long enough.
fn seekMayGo(busy_since: u64, now: u64, exact: bool) bool {
    return busy_since == 0 or exact or now -| busy_since >= seek_retry_ns;
}

/// The badge after a key seek of `seconds` at `now`: taps the same way soon after each other
/// add up; the other way starts again.
fn nextNudge(prev: ?Player.Nudge, seconds: f64, now: u64) Player.Nudge {
    const forward = seconds > 0;
    if (prev) |n| if (n.forward == forward and now -| n.at < nudge_join_ns) {
        return .{ .forward = forward, .seconds = n.seconds + @abs(seconds), .at = now };
    };
    return .{ .forward = forward, .seconds = @abs(seconds), .at = now };
}

/// How opaque the badge is `age` ns after its last tap; null once it is gone.
fn nudgeAlpha(age: u64) ?f32 {
    if (age >= nudge_hold_ns + nudge_fade_ns) return null;
    if (age < nudge_hold_ns) return 1;
    return 1 - @as(f32, @floatFromInt(age - nudge_hold_ns)) / @as(f32, @floatFromInt(nudge_fade_ns));
}

/// mpv's `sub-margin-y` (720ths of the height): above the panel while it shows (`covered`: how much it takes from the
/// bottom), else low.
fn subMargin(covered: ?f32, h: f32) u32 {
    const margin: f32 = if (covered) |c| (c + 10) / h * 720 else 34;
    return @intFromFloat(std.math.clamp(@round(margin), 1, 720));
}

/// How wide the speed's button should be, for words `words` wide: never narrower than the other buttons.
fn speedButtonWidth(words: f32) f32 {
    return @max(button, words + 2 * speed_words_pad);
}

/// How far past its line a press on the volume counts.
const volume_more: f32 = 4;
const knob_r: f32 = 6.5;

/// The round handle on a line: where the time or the speed is.
fn knob(p: *gfx.Painter, x: f32, y: f32) void {
    p.shadow(.{ .x = x - knob_r, .y = y - knob_r, .w = 2 * knob_r, .h = 2 * knob_r }, knob_r, .round, 2, 1, Color.rgba(0x000000, 0.4));
    p.circle(x, y, knob_r, white);
}

const Named = struct { name: []const u8, sponsor: bool };

/// A chapter's title as yt-dlp's SponsorBlock marks write it, made short; sponsor-like parts
/// (paid sponsor, self-promotion, "subscribe" reminders) are shown in orange.
fn chapterName(title: []const u8) Named {
    const prefix = "[SponsorBlock]: ";
    if (std.mem.startsWith(u8, title, "<Untitled Chapter")) return .{ .name = "", .sponsor = false };
    if (std.mem.startsWith(u8, title, prefix)) {
        const rest = title[prefix.len..];
        const paid = std.mem.find(u8, rest, "Sponsor") != null or std.mem.find(u8, rest, "Promotion") != null or
            std.mem.find(u8, rest, "Interaction") != null;
        return .{ .name = rest, .sponsor = paid };
    }
    return .{ .name = title, .sponsor = false };
}

test "a pointer move draws only when something it is over changes" {
    const t = std.testing;
    const still: Motion = .{ .shown = 1, .dragging = false, .was_on = .panel, .now_on = .panel, .cursor_back = false };
    try t.expect(!motionShows(still));
    var m = still;
    m.was_on = null;
    m.now_on = null;
    try t.expect(!motionShows(m));
    m = still;
    m.now_on = .play;
    try t.expect(motionShows(m));
    m = still;
    m.was_on = .seek;
    m.now_on = .seek;
    try t.expect(motionShows(m));
    m = still;
    m.shown = 0;
    try t.expect(motionShows(m));
    m = still;
    m.shown = 0.5;
    try t.expect(motionShows(m));
    m = still;
    m.dragging = true;
    try t.expect(motionShows(m));
    m = still;
    m.cursor_back = true;
    try t.expect(motionShows(m));
}

test "mipmaps are made only for glass over a new frame" {
    const t = std.testing;
    try t.expect(mipsNeeded(true, true));
    try t.expect(!mipsNeeded(true, false));
    try t.expect(!mipsNeeded(false, true));
}

test "with the controls gone, time and chapter news draws nothing" {
    const t = std.testing;
    try t.expect(!Player.showsChange(.time, 0));
    try t.expect(!Player.showsChange(.chapter, 0));
    try t.expect(Player.showsChange(.time, 0.3));
    try t.expect(Player.showsChange(.time, 1));
    try t.expect(Player.showsChange(.eof, 0));
    try t.expect(Player.showsChange(.pause, 0));
}

test "a seek stays inside the video" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 0), clampSeek(-3, 100));
    try t.expectEqual(@as(f64, 99.5), clampSeek(500, 100));
    try t.expectEqual(@as(f64, 42), clampSeek(42, 100));
    // Not known yet: only the start.
    try t.expectEqual(@as(f64, 0), clampSeek(42, 0));
    try t.expectEqual(@as(f64, 0), clampSeek(std.math.nan(f64), 100));
}

test "one seek at a time, unless it is the exact one or the last took long" {
    const ms = std.time.ns_per_ms;
    try std.testing.expect(seekMayGo(0, 1000 * ms, false));
    try std.testing.expect(!seekMayGo(1000 * ms, 1100 * ms, false));
    try std.testing.expect(seekMayGo(1000 * ms, 1100 * ms, true));
    try std.testing.expect(seekMayGo(1000 * ms, 1250 * ms, false));
}

test "key seeks add up the same way, start again the other way" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    var n = nextNudge(null, 5, 1000 * ms);
    try t.expect(n.forward);
    try t.expectEqual(@as(f64, 5), n.seconds);
    n = nextNudge(n, 5, 1300 * ms);
    try t.expectEqual(@as(f64, 10), n.seconds);
    n = nextNudge(n, 10, 1900 * ms);
    try t.expectEqual(@as(f64, 20), n.seconds);
    // Too late: a new one.
    n = nextNudge(n, 5, 3000 * ms);
    try t.expectEqual(@as(f64, 5), n.seconds);
    // The other way: switches side, fresh.
    n = nextNudge(n, -10, 3100 * ms);
    try t.expect(!n.forward);
    try t.expectEqual(@as(f64, 10), n.seconds);
}

test "the badge holds, fades, then is gone" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    try t.expectEqual(@as(?f32, 1), nudgeAlpha(0));
    try t.expectEqual(@as(?f32, 1), nudgeAlpha(399 * ms));
    try t.expectApproxEqAbs(@as(f32, 0.5), nudgeAlpha(525 * ms).?, 0.001);
    try t.expectEqual(@as(?f32, null), nudgeAlpha(650 * ms));
}

test "subtitles rise above the panel at any height" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 34), subMargin(null, 600));
    // Taller window: a smaller share of it.
    try t.expect(subMargin(102, 1080) < subMargin(102, 600));
    try t.expect(subMargin(102, 600) > 34);
    try t.expect(subMargin(102, 1) <= 720);
}

test "the panel is in the middle, whole, and holds its buttons beside each other at every size" {
    const t = std.testing;
    var w: f32 = window_mod.min_width;
    while (w < 2000) : (w += 7) {
        const r = Player.panelRect(w, 320);
        try t.expect(r.x >= edge and r.right() <= w - edge and r.y > edge + top_h);
        try t.expectApproxEqAbs(w / 2, r.x + r.w / 2, 0.5);
        // Play, the sound, room for a time like 1:02:34, and on the other side the longest speed, subtitles and fullscreen.
        const each = button + button_gap;
        const left = buttons_pad + if (w >= roomy_from) 4 * each + 6 + volume_w + 6 else 2 * each;
        const right = buttons_pad + 2 * each + speedButtonWidth(38);
        try t.expect(left + 6 + 56 + button_gap + right <= r.w);
        try t.expect(Player.speedRect(r).x >= r.x);
    }
}

test "the speed's button is a square like the others, wider only for longer words" {
    const t = std.testing;
    try t.expectEqual(button, speedButtonWidth(18));
    try t.expectEqual(@as(f32, 52), speedButtonWidth(38));
}

test "SponsorBlock chapter titles" {
    const t = std.testing;
    try t.expectEqualStrings("Sponsor", chapterName("[SponsorBlock]: Sponsor").name);
    try t.expect(chapterName("[SponsorBlock]: Sponsor").sponsor);
    try t.expect(chapterName("[SponsorBlock]: Unpaid/Self Promotion").sponsor);
    try t.expect(!chapterName("[SponsorBlock]: Intermission/Intro Animation").sponsor);
    try t.expectEqualStrings("", chapterName("<Untitled Chapter 2>").name);
    try t.expectEqualStrings("Main part", chapterName("Main part").name);
}
