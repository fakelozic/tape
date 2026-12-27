//! Draws the list screen without a window (Mesa's surfaceless EGL) into a PNG, with made-up rows
//! like the prototype's: for looking at the design, and for tests that check it draws.
//!
//!     tape preview OUT.png [WIDTHxHEIGHT] [SCALE] [list|watched|settings|menu|empty|downloaded]

const std = @import("std");
const egl = @import("egl.zig");
const gl = @import("gl.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const ui_mod = @import("ui.zig");
const png = @import("zui").draw.png;
const why = @import("../why.zig");
const sys = @import("zui").os.sys;
const private_file = @import("zui").os.private_file;

pub const Scene = enum { list, watched, removed, search, settings, menu, empty, downloaded };

fn id(s: *const [11]u8) [11]u8 {
    return s.*;
}

pub fn run(gpa: std.mem.Allocator, out: []const u8, w: u32, h: u32, scale: f32, scene: Scene) why.Error!void {
    // NaN, 0 or 1e9 would make no picture, or one too big for memory and for GL.
    if (!(scale >= 0.5 and scale <= 4)) return why.fail(.usage, "the scale must be between 0.5 and 4", .{});
    if (w < 200 or h < 150 or w > 8192 or h > 8192) return why.fail(.usage, "the size must be between 200x150 and 8192x8192", .{});
    var gpu = try egl.Gpu.init(egl.platform_surfaceless, null);
    defer gpu.deinit();
    var renderer = try gfx.Renderer.init(null);
    var fonts = try fonts_mod.Fonts.init(gpa);
    fonts.attach(&renderer);
    var ui = ui_mod.Ui.init(gpa, &fonts);
    defer ui.deinit();
    var painter: gfx.Painter = .{ .gpa = gpa };
    defer painter.deinit();

    const api = renderer.api;
    // Thumbnails: gradients like the prototype's.
    var thumbs: [7]u32 = undefined;
    const pairs = [_][2]u24{ .{ 0x4b6b3f, 0x1d2b1a }, .{ 0xe0a85a, 0x5a2e3c }, .{ 0x3c5f7d, 0x151f2b }, .{ 0x7a5a8c, 0x24182c }, .{ 0x8a8f4a, 0x2b2d16 }, .{ 0x5a7d78, 0x162523 }, .{ 0x9a5c48, 0x2c1912 } };
    for (&thumbs, pairs) |*t, pair| {
        var px: [64 * 36 * 4]u8 = undefined;
        const a = gfx.Color.hex(pair[0]);
        const b = gfx.Color.hex(pair[1]);
        for (0..36) |y| for (0..64) |x| {
            const k = (@as(f32, @floatFromInt(x)) / 64 + @as(f32, @floatFromInt(y)) / 36) / 2;
            const c = a.mix(b, k);
            const i = (y * 64 + x) * 4;
            px[i] = @intFromFloat(c.r * 255);
            px[i + 1] = @intFromFloat(c.g * 255);
            px[i + 2] = @intFromFloat(c.b * 255);
            px[i + 3] = 255;
        };
        t.* = renderer.texture(64, 36, .rgba, &px);
    }

    const B = ui_mod.Button;
    const more: B = .{ .icon = .dots, .kind = .plain, .tip = "More", .action = .{ .menu = id("aaaaaaaaaaa") } };
    const menu_items = [_]ui_mod.MenuItem{
        .{ .words = "Mark as watched", .action = .{ .mark_watched = id("aaaaaaaaaaa") } },
        .{ .words = "Delete the file now", .action = .{ .delete_file = id("aaaaaaaaaaa") } },
        .{ .words = "Open the YouTube page", .action = .{ .open_page = id("aaaaaaaaaaa") } },
        .{ .words = "Remove from the list", .action = .{ .remove = id("aaaaaaaaaaa") }, .separator_before = true },
    };
    const to_watch = [_]ui_mod.Row{
        .{ .id = id("aaaaaaaaaaa"), .title = "Paper Boats – Live Session | Harbour Sound | Mira Lane", .meta = "Harbour Records · 3:29 · 48 MB", .thumb = thumbs[1], .length = "3:29", .heading = if (scene == .list) "Today" else null, .buttons = &.{ .{ .icon = .play, .kind = .primary, .tip = "Play", .action = .{ .play = id("aaaaaaaaaaa") } }, more }, .menu = &menu_items },
        .{ .id = id("bbbbbbbbbbb"), .title = "Big Buck Bunny 60fps 4K – Official Blender Foundation Short Film", .meta = "Blender · 10:35 · 155 MB", .thumb = thumbs[0], .length = "10:35", .resume_at = 0.4, .body = .{ .words = "Continue from 4:12" }, .heading = if (scene == .list) "Yesterday" else null, .buttons = &.{ .{ .icon = .play, .kind = .primary, .tip = "Continue from 4:12", .action = .{ .play = id("bbbbbbbbbbb") } }, more } },
        .{ .id = id("ccccccccccc"), .title = "How an SSD actually stores your data", .meta = "Branch Education · 21:03 · ~210 MB", .note = "for the weekend", .thumb = thumbs[2], .length = "21:03", .heading = if (scene == .list) "This week" else null, .buttons = &.{.{ .icon = .down, .tip = "Download (~210 MB)", .action = .{ .download = id("ccccccccccc") } }} },
        .{ .id = id("ddddddddddd"), .title = "Writing a tiny Wayland client from scratch", .meta = "Low Level Notes · 45:10 · ~420 MB", .thumb = thumbs[3], .length = "45:10", .body = .{ .progress = .{ .fraction = 0.37, .words = "37% · 155 MB of 420 MB · 11.2 MB/s · 0:24 left" } }, .buttons = &.{.{ .icon = .stop, .tip = "Stop download", .action = .{ .stop = id("ddddddddddd") } }} },
        .{ .id = id("eeeeeeeeeee"), .title = "दिल से रे — ए. आर. रहमान | 千与千寻 主题曲 🎵", .meta = "Harbour Records · 5:12 · ~61 MB", .thumb = thumbs[4], .length = "5:12", .body = .{ .progress = .{ .fraction = 0.62, .words = "Stopped at 62% · carries on from there", .stopped = true } }, .buttons = &.{.{ .icon = .down, .tip = "Resume download", .action = .{ .download = id("eeeeeeeeeee") } }} },
        .{ .id = id("fffffffffff"), .title = "youtu.be/fffffffffff", .untitled = true, .meta = "", .body = .fetching },
        .{ .id = id("ggggggggggg"), .title = "Unavailable video", .meta = "youtube.com/watch?v=ggggggggggg", .dim = true, .body = .{ .warn = "YouTube says: this video is unavailable (private or removed)" }, .heading = if (scene == .list) "Earlier" else null, .buttons = &.{.{ .icon = .trash, .tip = "Remove from the list", .action = .{ .remove = id("ggggggggggg") } }} },
    };
    const watched = [_]ui_mod.Row{
        .{ .id = id("hhhhhhhhhhh"), .title = "Kerala backwaters by houseboat", .meta = "Slow Travel · watched 2 days ago · file goes in 12 days", .thumb = thumbs[5], .length = "24:50", .watched = true, .dim = true, .buttons = &.{ .{ .icon = .play, .tip = "Play again", .action = .{ .play = id("hhhhhhhhhhh") } }, more } },
        .{ .id = id("iiiiiiiiiii"), .title = "Mechanical keyboards: what the switches do", .meta = "Hardware Plain · watched 16 days ago · file deleted", .thumb = thumbs[6], .length = "14:05", .watched = true, .dim = true, .buttons = &.{ .{ .icon = .down, .tip = "Download again", .action = .{ .download = id("iiiiiiiiiii") } }, more } },
    };
    const removed = [_]ui_mod.Row{
        .{ .id = id("jjjjjjjjjjj"), .title = "Ten minutes of rain on a tin roof", .heading = "Removed in the last 14 days", .meta = "Quiet Hours · removed today · file goes in 14 days", .thumb = thumbs[3], .length = "10:00", .dim = true, .buttons = &.{ .{ .icon = .undo, .kind = .primary, .tip = "Put back in To watch", .action = .{ .put_back = id("jjjjjjjjjjj") } }, more } },
        .{ .id = id("kkkkkkkkkkk"), .title = "Kerala backwaters by houseboat", .meta = "Slow Travel · removed 5 days ago · leaves the bin in 9 days", .thumb = thumbs[5], .length = "24:50", .watched = true, .dim = true, .buttons = &.{ .{ .icon = .undo, .kind = .primary, .tip = "Put back in Watched", .action = .{ .put_back = id("kkkkkkkkkkk") } }, more } },
    };
    const screen: ui_mod.Screen = .{
        .downloaded = scene == .downloaded,
        .rows = switch (scene) {
            .watched => &watched,
            .removed => &removed,
            .search => to_watch[2..3],
            .empty => &.{},
            else => &to_watch,
        },
        .tab = switch (scene) {
            .watched => .watched,
            .removed => .removed,
            else => .to_watch,
        },
        .watched_count = 2,
        .removed_count = 2,
        .search = if (scene == .search) .{ .text = "ssd", .caret = 3, .picked = .{ 3, 3 } } else null,
        .search_hint = "Search all videos",
        .found = 1,
        .ytdlp_words = "Version 2026.11.23 · installed with uv",
        .empty_words = "Nothing left to watch. Copy a link and press the clipboard button.",
        .speed_half = false,
        .speed_words = "Full · 11.2 MB/s",
        .half_words = "H = half, 5.6 MB/s",
        .disk_words = "1.3 GB in ~/Videos/tape",
        .links_path = "~/.config/tape/links.jsonc",
        .group = if (scene == .list) .date else .none,
        .toast = if (scene == .list) .{ .words = "Moved to Watched. The file is kept 14 days.", .undo = true, .since = 1 } else null,
    };
    if (scene == .settings) ui.settings_open = true;
    if (scene == .menu) ui.menu_for = id("aaaaaaaaaaa");

    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    // A fake desktop behind, standing in for the blur, so the glass reads as it will.
    const margin: f32 = 36;
    // Twice: the first frame lays out (so the menu knows its row), the second draws settled.
    for (0..2) |_| {
        painter.reset(scale);
        backdrop(&painter, fw + 2 * margin, fh + 2 * margin);
        painter.dx = margin;
        painter.dy = margin;
        ui_mod.Ui.drawWindow(&painter, fw - 0, fh - 0, true, true);
        ui.draw(&painter, &screen, fw, fh, 2 * std.time.ns_per_s);
    }
    fonts.settle(&painter, &ui.icons);
    fonts.upload(&renderer);
    // The surface includes the margin.
    const sw: u32 = @intFromFloat(@round((fw + 2 * margin) * scale));
    const sh: u32 = @intFromFloat(@round((fh + 2 * margin) * scale));
    const target = renderer.texture(sw, sh, .rgba, null);
    defer renderer.deleteTexture(target);
    var fbo: gl.Uint = 0;
    api.glGenFramebuffers(1, @ptrCast(&fbo));
    defer api.glDeleteFramebuffers(1, @ptrCast(&fbo));
    api.glBindFramebuffer(gl.FRAMEBUFFER, fbo);
    api.glFramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, target, 0);
    if (api.glCheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE) return why.fail(.library, "can't draw off screen", .{});
    renderer.draw(&painter, sw, sh, gfx.clear);
    const pixels = gpa.alloc(u8, @as(usize, sw) * sh * 4) catch return why.fail(.state, "out of memory", .{});
    defer gpa.free(pixels);
    api.glPixelStorei(gl.PACK_ALIGNMENT, 1);
    api.glReadPixels(0, 0, @intCast(sw), @intCast(sh), gl.RGBA, gl.UNSIGNED_BYTE, pixels.ptr);
    fromGl(pixels, sw, sh);
    const bytes = png.encode(gpa, sw, sh, pixels) catch return why.fail(.state, "out of memory", .{});
    defer gpa.free(bytes);
    private_file.replace(out, bytes) catch |err| return why.fail(.state, "{s}: {s}", .{ out, sys.describe(err) });
}

fn backdrop(p: *gfx.Painter, w: f32, h: f32) void {
    const C = gfx.Color;
    p.box(.{ .x = 0, .y = 0, .w = w, .h = h }, 0, .squircle, C.hex(0x0d0e0f));
    p.shadow(.{ .x = w * 0.05, .y = h * 0.05, .w = w * 0.25, .h = h * 0.3 }, 200, .round, 160, 0, C.hex(0x3d5a3a));
    p.shadow(.{ .x = w * 0.7, .y = h * 0.65, .w = w * 0.25, .h = h * 0.3 }, 200, .round, 150, 0, C.hex(0x5a3a4a));
    p.shadow(.{ .x = w * 0.6, .y = 0, .w = w * 0.2, .h = h * 0.2 }, 200, .round, 120, 0, C.hex(0x2f4a5f));
}

/// Premultiplied, bottom row first (as OpenGL reads) to straight, top row first.
fn fromGl(pixels: []u8, w: u32, h: u32) void {
    const row = w * 4;
    var tmp: [16384]u8 = undefined;
    for (0..h / 2) |y| {
        const a = pixels[y * row ..][0..row];
        const b = pixels[(h - 1 - y) * row ..][0..row];
        var done: usize = 0;
        while (done < row) {
            const n = @min(tmp.len, row - done);
            @memcpy(tmp[0..n], a[done..][0..n]);
            @memcpy(a[done..][0..n], b[done..][0..n]);
            @memcpy(b[done..][0..n], tmp[0..n]);
            done += n;
        }
    }
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const al = pixels[i + 3];
        if (al == 0 or al == 255) continue;
        for (0..3) |c| pixels[i + c] = @intCast(@min(255, (@as(u32, pixels[i + c]) * 255 + al / 2) / al));
    }
}
