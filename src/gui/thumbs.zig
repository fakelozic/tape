//! Thumbnails: YouTube's 320×180 picture of each video, fetched once with curl into
//! `~/.cache/tape/thumbs/<id>.webp`, decoded with libwebp and made small enough for the list.
//! Runs on a worker thread; the window gets the pixels and makes the texture.

const std = @import("std");
const sys = @import("../sys.zig");
const why = @import("../why.zig");
const log = @import("../log.zig");
const spawn = @import("../spawn.zig");
const youtube = @import("../youtube.zig");
const private_file = @import("../private_file.zig");
const load = @import("load.zig");
const linux = std.os.linux;

const WebpApi = struct {
    WebPDecodeRGBA: *const fn (data: [*]const u8, size: usize, w: *c_int, h: *c_int) callconv(.c) ?[*]u8,
    WebPFree: *const fn (ptr: ?*anyopaque) callconv(.c) void,
};

const Webp = load.Library(WebpApi, "libwebp.so.7");

/// A thumbnail, decoded: straight RGBA, `w`×`h`, owned by the allocator given to `get`.
pub const Picture = struct { w: u32, h: u32, pixels: []u8 };

/// How wide a thumbnail is drawn, in logical pixels (ui.zig's rows).
pub const shown_width = 120;
/// The widest one is kept: 120 logical pixels at up to 2× scale.
pub const most_width = 240;

/// The width to keep thumbnails at for a window at `scale`: as drawn, so drawing doesn't
/// resample (and blur) them.
pub fn widthFor(scale: f32) u32 {
    if (!(scale > 0)) return shown_width;
    return std.math.clamp(@as(u32, @intFromFloat(@round(shown_width * @min(scale, 4)))), 60, most_width);
}

/// Where thumbnails are kept: `$XDG_CACHE_HOME/tape/thumbs`, else `~/.cache/tape/thumbs`.
pub fn folder(home: []const u8) !sys.Path {
    return cached(home, "thumbs");
}

/// `name` in tape's cache folder: `$XDG_CACHE_HOME/tape`, else `~/.cache/tape`.
pub fn cached(home: []const u8, name: []const u8) !sys.Path {
    if (sys.getenv("XDG_CACHE_HOME")) |c| if (c.len > 0 and c[0] == '/') return sys.Path.join(&.{ c, "tape", name });
    return sys.Path.join(&.{ home, ".cache", "tape", name });
}

/// The thumbnail of `id`: from the cache, else fetched first. Null if it can't be had (offline,
/// no such picture, curl missing); `failed_for_good` says whether trying again is pointless.
pub fn get(gpa: std.mem.Allocator, home: []const u8, id: youtube.Id, width: u32, stop_fd: sys.fd_t, failed_for_good: *bool) ?Picture {
    failed_for_good.* = false;
    const dir = folder(home) catch return null;
    var name: [16]u8 = undefined;
    const leaf = std.fmt.bufPrint(&name, "{s}.webp", .{&id}) catch return null;
    const path = sys.Path.join(&.{ dir.slice(), leaf }) catch return null;
    if (decodeFile(gpa, path, width)) |pic| return pic;
    sys.makePath(dir.slice(), 0o700) catch return null;
    if (!fetch(id, path, stop_fd)) return null;
    if (decodeFile(gpa, path, width)) |pic| return pic;
    // Fetched but not a picture: YouTube has none in this form. Don't keep asking.
    sys.unlink(path.z()) catch {};
    failed_for_good.* = true;
    return null;
}

fn decodeFile(gpa: std.mem.Allocator, path: sys.Path, width: u32) ?Picture {
    var buf: [512 * 1024]u8 = undefined;
    const bytes = private_file.read(path.z(), &buf) catch return null;
    return decode(gpa, bytes, width);
}

/// WebP bytes to a picture `width` wide (at most).
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, width: u32) ?Picture {
    const api = Webp.get() catch return null;
    var w: c_int = 0;
    var h: c_int = 0;
    const px = api.WebPDecodeRGBA(bytes.ptr, bytes.len, &w, &h) orelse return null;
    defer api.WebPFree(px);
    if (w <= 0 or h <= 0) return null;
    const sw: u32 = @intCast(w);
    const sh: u32 = @intCast(h);
    const full = px[0 .. sw * sh * 4];
    return shrink(gpa, full, sw, sh, width) catch null;
}

/// `src` (straight RGBA, `w`×`h`) made `max_w` wide (or kept, if narrower), its shape kept, alpha
/// premultiplied. Each new pixel is the average of the old ones it covers, parts of pixels
/// counted in part: drawn at exactly this size, it is as sharp as the picture allows.
pub fn shrink(gpa: std.mem.Allocator, src: []const u8, w: u32, h: u32, max_w: u32) !Picture {
    const ow = @max(1, @min(w, max_w));
    const oh: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * @as(f64, @floatFromInt(ow)) / @as(f64, @floatFromInt(w))))));
    // Across first (premultiplying), into w-wide rows of floats; then down.
    const across = try gpa.alloc(f32, @as(usize, ow) * h * 4);
    defer gpa.free(across);
    const kx = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(ow));
    for (0..h) |y| for (0..ow) |ox| {
        var sum: [4]f64 = .{ 0, 0, 0, 0 };
        spans(ox, kx, w, struct {
            fn add(acc: *[4]f64, row: []const u8, x: usize, part: f64) void {
                const a = @as(f64, @floatFromInt(row[x * 4 + 3])) / 255;
                for (0..3) |c| acc[c] += @as(f64, @floatFromInt(row[x * 4 + c])) * a * part;
                acc[3] += @as(f64, @floatFromInt(row[x * 4 + 3])) * part;
            }
        }.add, &sum, src[y * w * 4 ..][0 .. w * 4]);
        for (0..4) |c| across[(y * ow + ox) * 4 + c] = @floatCast(sum[c] / kx);
    };
    const out = try gpa.alloc(u8, @as(usize, ow) * oh * 4);
    const ky = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(oh));
    for (0..oh) |oy| for (0..ow) |ox| {
        var sum: [4]f64 = .{ 0, 0, 0, 0 };
        var y0 = @as(f64, @floatFromInt(oy)) * ky;
        const y1 = y0 + ky;
        while (y0 < y1 - 1e-9) {
            const row = @min(@as(usize, @intFromFloat(@floor(y0))), h - 1);
            const next = @min(@floor(y0) + 1, y1);
            const part = next - y0;
            for (0..4) |c| sum[c] += across[(row * ow + ox) * 4 + c] * part;
            y0 = next;
        }
        for (0..4) |c| out[(oy * ow + ox) * 4 + c] = @intFromFloat(@round(std.math.clamp(sum[c] / ky, 0, 255)));
    };
    return .{ .w = ow, .h = oh, .pixels = out };
}

/// Calls `add` for each source pixel under new pixel `ox` (each `k` wide), with the share of it
/// covered.
fn spans(ox: usize, k: f64, w: u32, comptime add: anytype, acc: *[4]f64, row: []const u8) void {
    var x0 = @as(f64, @floatFromInt(ox)) * k;
    const x1 = x0 + k;
    while (x0 < x1 - 1e-9) {
        const x = @min(@as(usize, @intFromFloat(@floor(x0))), w - 1);
        const next = @min(@floor(x0) + 1, x1);
        add(acc, row, x, next - x0);
        x0 = next;
    }
}

/// curl, or `$TAPE_CURL` (for tests).
fn curlPath() ?sys.Path {
    if (sys.getenv("TAPE_CURL")) |given| return sys.Path.from(given) catch null;
    return spawn.onPath("curl");
}

/// Fetches the picture into `path` (through a temporary name, so a half file never counts).
fn fetch(id: youtube.Id, path: sys.Path, stop_fd: sys.fd_t) bool {
    const curl = curlPath() orelse {
        log.warn("thumbs.no_curl", "curl isn't installed; no thumbnails");
        return false;
    };
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrintSentinel(&url_buf, "https://i.ytimg.com/vi_webp/{s}/mqdefault.webp", .{&id}, 0) catch return false;
    var tmp_buf: [4200]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.part", .{path.slice()}, 0) catch return false;
    const argv = [_][*:0]const u8{ curl.z(), "--silent", "--fail", "--location", "--max-time", "25", "--max-filesize", "500000", "--output", tmp.ptr, "--", url.ptr };
    const pid = spawn.spawn(curl.z(), &argv, .{ .own_group = true }) catch return false;
    const exit = waitOrStop(pid, stop_fd);
    if (exit == null or !exit.?.success()) {
        sys.unlink(tmp.ptr) catch {};
        return false;
    }
    sys.rename(tmp.ptr, path.z()) catch return false;
    return true;
}

/// Waits for `pid`, or stops it when `stop_fd` becomes readable. Null if stopped.
fn waitOrStop(pid: spawn.pid_t, stop_fd: sys.fd_t) ?spawn.Exit {
    while (true) {
        if (spawn.tryWait(pid) catch null) |exit| return exit;
        var fds = [_]linux.pollfd{.{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 }};
        sys.poll(&fds, 50 * std.time.ns_per_ms) catch {};
        if (fds[0].revents != 0) {
            spawn.signalGroup(pid, .TERM);
            _ = spawn.wait(pid) catch {};
            return null;
        }
    }
}

test "shrinking keeps the shape and averages" {
    const gpa = std.testing.allocator;
    var src: [8 * 4 * 4]u8 = undefined;
    for (0..32) |i| {
        src[i * 4] = if (i % 2 == 0) 200 else 100;
        src[i * 4 + 1] = 50;
        src[i * 4 + 2] = 0;
        src[i * 4 + 3] = 255;
    }
    const pic = try shrink(gpa, &src, 8, 4, 4);
    defer gpa.free(pic.pixels);
    try std.testing.expectEqual(@as(u32, 4), pic.w);
    try std.testing.expectEqual(@as(u32, 2), pic.h);
    try std.testing.expectEqual(@as(u8, 150), pic.pixels[0]);
    try std.testing.expectEqual(@as(u8, 255), pic.pixels[3]);
}

test "shrinking by a part of a pixel counts parts of pixels" {
    const gpa = std.testing.allocator;
    // 3 pixels across, 0 / 90 / 180, made 2 wide: each new one is 1.5 old ones.
    const src = [_]u8{ 0, 0, 0, 255, 90, 0, 0, 255, 180, 0, 0, 255 };
    const pic = try shrink(gpa, &src, 3, 1, 2);
    defer gpa.free(pic.pixels);
    try std.testing.expectEqual(@as(u32, 2), pic.w);
    try std.testing.expectEqual(@as(u32, 1), pic.h);
    try std.testing.expectEqual(@as(u8, 30), pic.pixels[0]); // (0 + 90 / 2) / 1.5
    try std.testing.expectEqual(@as(u8, 150), pic.pixels[4]); // (90 / 2 + 180) / 1.5
    // Never wider than the picture; the shape kept (YouTube's 320x180 at 120 wide).
    var big: [320 * 180 * 4]u8 = @splat(255);
    const kept = try shrink(gpa, &big, 320, 180, 400);
    defer gpa.free(kept.pixels);
    try std.testing.expectEqual(@as(u32, 320), kept.w);
    const small = try shrink(gpa, &big, 320, 180, 120);
    defer gpa.free(small.pixels);
    try std.testing.expectEqual(@as(u32, 68), small.h);
    try std.testing.expectEqual(@as(u8, 255), small.pixels[0]);
}
