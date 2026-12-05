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

/// The widest a thumbnail is kept: 120 logical pixels at up to 2× scale.
pub const most_width = 240;

/// Where thumbnails are kept: `$XDG_CACHE_HOME/tape/thumbs`, else `~/.cache/tape/thumbs`.
pub fn folder(home: []const u8) !sys.Path {
    if (sys.getenv("XDG_CACHE_HOME")) |c| if (c.len > 0 and c[0] == '/') return sys.Path.join(&.{ c, "tape", "thumbs" });
    return sys.Path.join(&.{ home, ".cache", "tape", "thumbs" });
}

/// The thumbnail of `id`: from the cache, else fetched first. Null if it can't be had (offline,
/// no such picture, curl missing); `failed_for_good` says whether trying again is pointless.
pub fn get(gpa: std.mem.Allocator, home: []const u8, id: youtube.Id, stop_fd: sys.fd_t, failed_for_good: *bool) ?Picture {
    failed_for_good.* = false;
    const dir = folder(home) catch return null;
    var name: [16]u8 = undefined;
    const leaf = std.fmt.bufPrint(&name, "{s}.webp", .{&id}) catch return null;
    const path = sys.Path.join(&.{ dir.slice(), leaf }) catch return null;
    if (decodeFile(gpa, path)) |pic| return pic;
    sys.makePath(dir.slice(), 0o700) catch return null;
    if (!fetch(id, path, stop_fd)) return null;
    if (decodeFile(gpa, path)) |pic| return pic;
    // Fetched but not a picture: YouTube has none in this form. Don't keep asking.
    sys.unlink(path.z()) catch {};
    failed_for_good.* = true;
    return null;
}

fn decodeFile(gpa: std.mem.Allocator, path: sys.Path) ?Picture {
    var buf: [512 * 1024]u8 = undefined;
    const bytes = private_file.read(path.z(), &buf) catch return null;
    return decode(gpa, bytes);
}

/// WebP bytes to a picture at most `most_width` wide.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) ?Picture {
    const api = Webp.get() catch return null;
    var w: c_int = 0;
    var h: c_int = 0;
    const px = api.WebPDecodeRGBA(bytes.ptr, bytes.len, &w, &h) orelse return null;
    defer api.WebPFree(px);
    if (w <= 0 or h <= 0) return null;
    const sw: u32 = @intCast(w);
    const sh: u32 = @intCast(h);
    const full = px[0 .. sw * sh * 4];
    return shrink(gpa, full, sw, sh, most_width) catch null;
}

/// Box-filters `src` down to at most `max_w` wide (keeping its shape), premultiplying alpha.
pub fn shrink(gpa: std.mem.Allocator, src: []const u8, w: u32, h: u32, max_w: u32) !Picture {
    const k = @max(1, (w + max_w - 1) / max_w);
    const ow = w / k;
    const oh = h / k;
    const out = try gpa.alloc(u8, ow * oh * 4);
    for (0..oh) |oy| for (0..ow) |ox| {
        var sum: [4]u32 = .{ 0, 0, 0, 0 };
        for (0..k) |dy| for (0..k) |dx| {
            const i = ((oy * k + dy) * w + ox * k + dx) * 4;
            const a: u32 = src[i + 3];
            sum[0] += src[i] * a / 255;
            sum[1] += src[i + 1] * a / 255;
            sum[2] += src[i + 2] * a / 255;
            sum[3] += a;
        };
        const n = k * k;
        const o = (oy * ow + ox) * 4;
        for (0..4) |c| out[o + c] = @intCast(sum[c] / n);
    };
    return .{ .w = ow, .h = oh, .pixels = out };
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
