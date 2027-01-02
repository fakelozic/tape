//! Draws the list screen without a window (Mesa's surfaceless EGL) into a PNG, with made-up videos:
//! for looking at the design, and for tests that check it draws.
//!
//!     tape preview OUT.png [WIDTHxHEIGHT] [SCALE] [SCENE] [light]

const std = @import("std");
const egl = @import("egl.zig");
const gl = @import("gl.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const ui_mod = @import("ui.zig");
const zui = @import("zui");
const png = zui.draw.png;
const why = @import("../why.zig");
const sys = @import("zui").os.sys;
const private_file = @import("zui").os.private_file;

pub const Scene = enum { list, here, grid, grouped, watched, trash, search, settings, menu, asking, empty };

fn id(s: *const [11]u8) [11]u8 {
    return s.*;
}

pub fn run(gpa: std.mem.Allocator, out: []const u8, w: u32, h: u32, scale: f32, scene: Scene, dark: bool) why.Error!void {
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
    ui.setLook(zui.dbus.look.sample(dark));
    var painter: gfx.Painter = .{ .gpa = gpa };
    defer painter.deinit();

    const api = renderer.api;
    // Thumbnails: gradients of their own.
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

    const menu_items = [_]ui_mod.MenuItem{
        .{ .icon = .play, .words = "Play", .action = .{ .play = id("aaaaaaaaaaa") } },
        .{ .icon = .eye, .words = "Mark as watched", .action = .{ .mark_watched = id("aaaaaaaaaaa") } },
        .{ .icon = .outside, .words = "Open the YouTube page", .action = .{ .open_page = id("aaaaaaaaaaa") } },
        .{ .icon = .trash, .words = "Move to the trash", .action = .{ .remove = id("aaaaaaaaaaa") }, .separator_before = true },
    };
    const begun = [_]ui_mod.Row{
        .{ .id = id("bbbbbbbbbbb"), .title = "Big Buck Bunny – the whole short film", .about = "Blender", .thumb = thumbs[0], .length = "6:23 left", .seen = 0.4, .button = .{ .main = true, .tip = "Continue", .action = .{ .play = id("bbbbbbbbbbb") } } },
        .{ .id = id("lllllllllll"), .title = "Ten minutes of rain on a tin roof", .about = "Quiet Hours", .thumb = thumbs[3], .length = "2:10 left", .seen = 0.78, .button = .{ .main = true, .tip = "Continue", .action = .{ .play = id("lllllllllll") } } },
    };
    const grouped = scene == .grouped;
    const later = [_]ui_mod.Row{
        .{ .id = id("aaaaaaaaaaa"), .title = "Paper Boats – Live Session", .about = "Harbour Records · 3:29 · 48 MB", .thumb = thumbs[1], .length = "3:29", .heading = if (grouped) "Today" else null, .button = .{ .main = true, .tip = "Play", .action = .{ .play = id("aaaaaaaaaaa") } }, .menu = &menu_items },
        .{ .id = id("ccccccccccc"), .title = "How an SSD actually stores your data", .about = "Branch Education · 21:03", .note = "for the weekend", .thumb = thumbs[2], .length = "21:03", .heading = if (grouped) "This week" else null, .button = .{ .icon = .arrow, .tip = "Download", .action = .{ .download = id("ccccccccccc") } } },
        .{ .id = id("ddddddddddd"), .title = "Writing a tiny Wayland client from scratch", .about = "37 % of 420 MB · 4 min left", .thumb = thumbs[4], .length = "45:10", .button = .{ .icon = .stop, .ring = .{ .part = 0.37, .moving = true }, .tip = "Stop", .action = .{ .stop = id("ddddddddddd") } } },
        .{ .id = id("eeeeeeeeeee"), .title = "दिल से रे — ए. आर. रहमान | 千与千寻 主题曲 🎵", .about = "Stopped at 62 %", .thumb = thumbs[5], .length = "5:12", .button = .{ .icon = .arrow, .ring = .{ .part = 0.62, .moving = false }, .tip = "Go on downloading", .action = .{ .download = id("eeeeeeeeeee") } } },
        .{ .id = id("fffffffffff"), .title = "youtu.be/fffffffffff", .untitled = true, .about = "Looking it up…", .fetching = true },
        .{ .id = id("ggggggggggg"), .title = "Video not available", .about = "YouTube says: this video is private", .warn = true, .heading = if (grouped) "Earlier" else null, .button = .{ .icon = .again, .tip = "Ask YouTube again", .action = .{ .retry = id("ggggggggggg") } } },
    };
    const watched = [_]ui_mod.Row{
        .{ .id = id("hhhhhhhhhhh"), .title = "Kerala backwaters by houseboat", .about = "Slow Travel · 24:50", .thumb = thumbs[5], .length = "24:50", .button = .{ .main = true, .tip = "Play", .action = .{ .play = id("hhhhhhhhhhh") } } },
        .{ .id = id("iiiiiiiiiii"), .title = "Mechanical keyboards: what the switches do", .about = "Hardware Plain · 14:05", .thumb = thumbs[6], .length = "14:05", .button = .{ .icon = .arrow, .tip = "Download", .action = .{ .download = id("iiiiiiiiiii") } } },
    };
    const trash = [_]ui_mod.Row{
        .{ .id = id("jjjjjjjjjjj"), .title = "Ten minutes of rain on a tin roof", .about = "Quiet Hours · gone in 14 days", .thumb = thumbs[3], .length = "10:00", .button = .{ .words = "Put back", .action = .{ .put_back = id("jjjjjjjjjjj") } } },
        .{ .id = id("kkkkkkkkkkk"), .title = "Kerala backwaters by houseboat", .about = "Slow Travel · gone in 9 days", .thumb = thumbs[5], .length = "24:50", .button = .{ .words = "Put back", .action = .{ .put_back = id("kkkkkkkkkkk") } } },
    };
    const tab: ui_mod.Tab = switch (scene) {
        .watched => .watched,
        .trash, .asking => .trash,
        else => .later,
    };
    const screen: ui_mod.Screen = .{
        .shelf = if (tab == .later and scene != .search and scene != .empty) &begun else &.{},
        .rows = switch (scene) {
            .watched => &watched,
            .trash, .asking => &trash,
            .search => later[1..2],
            .empty => &.{},
            .here => later[0..1],
            else => &later,
        },
        .words = if (scene == .search) "1 found" else "",
        .tab = tab,
        .here = scene == .here,
        .name = if (scene == .search) "Search" else tab.name(),
        .counts = .{ 8, 3, 2, 2 },
        .search = if (scene == .search) .{ .text = "ssd", .caret = 3, .picked = .{ 3, 3 } } else null,
        .empty = .{ .title = "Nothing to watch yet", .words = "Copy a YouTube link, then click the paste icon or press Ctrl+V." },
        .view = if (scene == .grid) .grid else .list,
        .now = .{ .heading = "Downloading", .title = "Writing a tiny Wayland client from scratch", .part = 0.37, .left = "4 min left" },
        .foot = if (scene == .here) "3 videos · 1.3 GB on this PC" else "8 videos · 1.3 GB on this PC",
        .group = if (grouped) .date else .none,
        .ytdlp_words = "Version 2026.11.23",
        .toast = if (scene == .grouped) .{ .words = "Marked as watched.", .undo = true, .since = 1 } else null,
    };
    ui.settings_open = scene == .settings;
    ui.asking = scene == .asking;
    if (scene == .menu) {
        ui.menu_for = id("aaaaaaaaaaa");
        ui.menu_at = .{ .x = @as(f32, @floatFromInt(w)) * 0.55, .y = 300 };
    }

    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    // A desktop behind, so the window's edge and shadow are seen.
    const margin: f32 = 36;
    // Twice: the first frame lays out (so the menu knows its row), the second draws settled.
    for (0..2) |_| {
        painter.reset(scale);
        backdrop(&painter, fw + 2 * margin, fh + 2 * margin, dark);
        painter.dx = margin;
        painter.dy = margin;
        ui_mod.Ui.drawWindow(&painter, fw, fh, true, ui.pal.bg);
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

fn backdrop(p: *gfx.Painter, w: f32, h: f32, dark: bool) void {
    p.box(.{ .x = 0, .y = 0, .w = w, .h = h }, 0, .square, .hex(if (dark) 0x2b3640 else 0xb9cfe0));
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
