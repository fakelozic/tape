//! Thumbnails: YouTube's 320×180 picture of each video, fetched once with curl into
//! `~/.cache/tape/thumbs/<id>.webp`, decoded with libwebp and made small enough for the list.
//! Runs on a worker thread; the window gets the pixels and makes the texture.

const std = @import("std");
const env = @import("../env.zig");
const sys = @import("zui").os.sys;
const why = @import("../why.zig");
const log = @import("zui").os.log;
const spawn = @import("zui").os.spawn;
const youtube = @import("../youtube.zig");
const private_file = @import("zui").os.private_file;
const load = @import("load.zig");
const linux = std.os.linux;

const WebpApi = struct {
    WebPDecodeRGBA: *const fn (data: [*]const u8, size: usize, w: *c_int, h: *c_int) callconv(.c) ?[*]u8,
    WebPFree: *const fn (ptr: ?*anyopaque) callconv(.c) void,
};

const Webp = load.Library(WebpApi, "libwebp.so.7");

/// A thumbnail, decoded: straight RGBA, `w`×`h`, owned by the allocator given to `get`.
pub const Picture = struct { w: u32, h: u32, pixels: []u8 };

/// How wide a picture is in a row, in logical pixels (`ui.row_picture`).
pub const shown_width = 112;
/// The widest one kept for a row: at up to 2× scale.
pub const most_width = 224;
/// For a card: all there is of it, 320 by 180.
pub const card_width = 320;
/// So many that large are kept (230 KB each); what was drawn longest ago goes back to the size of a row.
pub const most_large = 64;

/// The width to keep a row's pictures at for a window at `scale`: as drawn, so drawing doesn't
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
    if (env.environ.folder("XDG_CACHE_HOME")) |c| return sys.Path.join(&.{ c, "tape", name });
    return sys.Path.join(&.{ home, ".cache", "tape", name });
}

/// The thumbnail of `id`: from the cache, else fetched first. Null if it can't be had (offline,
/// no such picture, curl missing); `failed_for_good` says whether trying again is pointless.
pub fn get(gpa: std.mem.Allocator, home: []const u8, id: youtube.Id, width: u32, stop_fd: sys.fd_t, failed_for_good: *bool) ?Picture {
    failed_for_good.* = false;
    // Without libwebp nothing can be shown: don't fetch, and don't call a picture bad.
    _ = Webp.get() catch return null;
    const dir = folder(home) catch return null;
    var name: [16]u8 = undefined;
    const leaf = std.fmt.bufPrint(&name, "{s}.webp", .{&id}) catch return null;
    const path = sys.Path.join(&.{ dir.slice(), leaf }) catch return null;
    if (decodeFile(gpa, path, width)) |pic| return pic else |err| switch (err) {
        // Not there yet (or a bad copy): fetched below.
        error.Unreadable, error.NotAPicture => {},
        error.NoLibrary, error.OutOfMemory => return null,
    }
    sys.makePath(dir.slice(), 0o700) catch return null;
    if (!fetch(id, path, stop_fd)) return null;
    if (decodeFile(gpa, path, width)) |pic| return pic else |err| switch (err) {
        // Fetched but not a picture: YouTube has none in this form. Don't keep asking.
        error.NotAPicture => {
            sys.unlink(path.z()) catch {};
            failed_for_good.* = true;
        },
        // Short of memory now, or the file went: another time may work.
        error.Unreadable, error.NoLibrary, error.OutOfMemory => {},
    }
    return null;
}

pub const DecodeError = error{ NoLibrary, NotAPicture, OutOfMemory };

/// The largest thumbnail file read: more than curl may fetch (500000 bytes).
const most_file = 512 * 1024;

fn decodeFile(gpa: std.mem.Allocator, path: sys.Path, width: u32) (DecodeError || error{Unreadable})!Picture {
    // On the heap, sized by the file (~20 KB), not a 512 KB array on the thread's stack: the
    // thumbnail thread lives as long as the window, and a stack page once touched stays.
    const bytes = private_file.readAlloc(gpa, path.z(), most_file, null) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
    defer gpa.free(bytes);
    return decode(gpa, bytes, width);
}

/// WebP bytes to a picture `width` wide (at most). `NotAPicture` only when libwebp says so.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, width: u32) DecodeError!Picture {
    const api = Webp.get() catch return error.NoLibrary;
    var w: c_int = 0;
    var h: c_int = 0;
    // libwebp gives no reason; it checks the header first, so a picture it can read the size
    // of but not decode is out of memory (or truly broken, rare enough to ask again later).
    const px = api.WebPDecodeRGBA(bytes.ptr, bytes.len, &w, &h) orelse {
        return if (w > 0 and h > 0) error.OutOfMemory else error.NotAPicture;
    };
    defer api.WebPFree(px);
    if (w <= 0 or h <= 0) return error.NotAPicture;
    const sw: u32 = @intCast(w);
    const sh: u32 = @intCast(h);
    const full = px[0 .. @as(usize, sw) * sh * 4];
    return shrink(gpa, full, sw, sh, width);
}

const V = @Vector(4, f32);

/// One old pixel's share of a new one, already divided by how many old pixels a new one covers.
const Tap = struct { at: u32, part: f32 };

/// For each of `n_out` new pixels along an axis of `n_src`: its taps are
/// `list[first[i]..first[i + 1]]`.
const Taps = struct {
    list: []Tap,
    first: []u32,

    fn make(gpa: std.mem.Allocator, n_src: u32, n_out: u32) !Taps {
        const k = @as(f64, @floatFromInt(n_src)) / @as(f64, @floatFromInt(n_out));
        // At most ceil(k) + 1 old pixels under a new one.
        const most = @as(usize, n_out) * (@as(usize, @intFromFloat(@ceil(k))) + 1);
        const list = try gpa.alloc(Tap, most);
        errdefer gpa.free(list);
        const first = try gpa.alloc(u32, n_out + 1);
        var n: u32 = 0;
        for (0..n_out) |i| {
            first[i] = n;
            var x0 = @as(f64, @floatFromInt(i)) * k;
            const x1 = x0 + k;
            while (x0 < x1 - 1e-9) {
                const x = @min(@as(u32, @intFromFloat(@floor(x0))), n_src - 1);
                const next = @min(@floor(x0) + 1, x1);
                list[n] = .{ .at = x, .part = @floatCast((next - x0) / k) };
                n += 1;
                x0 = next;
            }
        }
        first[n_out] = n;
        return .{ .list = list, .first = first };
    }

    fn free(self: Taps, gpa: std.mem.Allocator) void {
        gpa.free(self.list);
        gpa.free(self.first);
    }

    fn of(self: Taps, i: usize) []const Tap {
        return self.list[self.first[i]..self.first[i + 1]];
    }
};

/// `src` (straight RGBA, `w`×`h`) made `max_w` wide (or kept, if narrower), its shape kept, alpha
/// premultiplied. Each new pixel is the average of the old ones it covers, parts of pixels
/// counted in part: drawn at exactly this size, it is as sharp as the picture allows.
/// A pixel is one @Vector(4, f32), and each new pixel's share of the old ones is worked out once
/// per column and row: 5.5 times as fast as pixel by pixel in f64 (0.11 ms for a 320×180
/// thumbnail at 120 wide), the same picture to within 1 in 255.
pub fn shrink(gpa: std.mem.Allocator, src: []const u8, w: u32, h: u32, max_w: u32) !Picture {
    const ow = @max(1, @min(w, max_w));
    const oh: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * @as(f64, @floatFromInt(ow)) / @as(f64, @floatFromInt(w))))));
    const tx = try Taps.make(gpa, w, ow);
    defer tx.free(gpa);
    const ty = try Taps.make(gpa, h, oh);
    defer ty.free(gpa);
    // Across, premultiplying: h rows of ow pixels.
    const across = try gpa.alloc(V, @as(usize, ow) * h);
    defer gpa.free(across);
    const inv255: f32 = 1.0 / 255.0;
    for (0..h) |y| {
        const row = src[y * w * 4 ..][0 .. w * 4];
        const out_row = across[y * ow ..][0..ow];
        for (out_row, 0..) |*o, ox| {
            var acc: V = @splat(0);
            for (tx.of(ox)) |t| {
                const p: @Vector(4, u8) = row[t.at * 4 ..][0..4].*;
                const f: V = @floatFromInt(p);
                const a = f[3] * inv255;
                acc += f * V{ a, a, a, 1 } * @as(V, @splat(t.part));
            }
            o.* = acc;
        }
    }
    // Down: each new row is a weighted sum of whole rows, so it runs along the row.
    const out = try gpa.alloc(u8, @as(usize, ow) * oh * 4);
    errdefer gpa.free(out);
    const sum = try gpa.alloc(V, ow);
    defer gpa.free(sum);
    const lo: V = @splat(0);
    const hi: V = @splat(255);
    for (0..oh) |oy| {
        @memset(sum, @splat(0));
        for (ty.of(oy)) |t| {
            const part: V = @splat(t.part);
            for (sum, across[t.at * ow ..][0..ow]) |*s, a| s.* += a * part;
        }
        for (sum, 0..) |s, ox| {
            const v: @Vector(4, u8) = @intFromFloat(@round(@min(@max(s, lo), hi)));
            out[(oy * ow + ox) * 4 ..][0..4].* = v;
        }
    }
    return .{ .w = ow, .h = oh, .pixels = out };
}

/// curl, or `$TAPE_CURL` (for tests).
fn curlPath() ?sys.Path {
    if (env.get("TAPE_CURL")) |given| return sys.Path.from(given) catch null;
    return spawn.onPath(env.environ, "curl");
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
    const pid = spawn.spawn(curl.z(), &argv, .{ .environ = env.environ, .own_group = true }) catch return false;
    const exit = waitOrStop(pid, stop_fd);
    if (exit == null or !exit.?.success()) {
        sys.unlink(tmp.ptr) catch {};
        return false;
    }
    sys.rename(tmp.ptr, path.z()) catch {
        sys.unlink(tmp.ptr) catch {};
        return false;
    };
    return true;
}

/// Waits for `pid`, or stops it when `stop_fd` becomes readable. Null if stopped.
fn waitOrStop(pid: spawn.pid_t, stop_fd: sys.fd_t) ?spawn.Exit {
    // A pidfd turns readable when the child ends, so its end wakes this at once. Without one
    // (an old kernel, a sandbox that refuses it), a look every 50 ms.
    const opened = linux.pidfd_open(pid, 0);
    const pidfd: sys.fd_t = if (linux.errno(opened) == .SUCCESS) @intCast(opened) else -1;
    defer if (pidfd >= 0) sys.close(pidfd);
    const pause: u64 = if (pidfd >= 0) std.math.maxInt(u64) else 50 * std.time.ns_per_ms;
    while (true) {
        const done = spawn.tryWait(pid) catch |err| switch (err) {
            error.Interrupted => null,
            // Not ours to wait for (already collected): nothing more to wait on.
            else => return null,
        };
        if (done) |exit| return exit;
        // A negative fd is left out by poll.
        var fds = [_]linux.pollfd{
            .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
        };
        sys.poll(&fds, pause) catch {};
        if (fds[0].revents != 0) {
            stopGroup(pid);
            return null;
        }
    }
}

/// Asks `pid`'s group to stop; after a second, makes it. Then collects `pid`.
fn stopGroup(pid: spawn.pid_t) void {
    spawn.signalGroup(pid, .TERM);
    const give_up = sys.monoNs() + std.time.ns_per_s;
    while (sys.monoNs() < give_up) {
        if (spawn.tryWait(pid) catch |err| switch (err) {
            error.Interrupted => null,
            else => return,
        }) |_| return;
        var none = [_]linux.pollfd{};
        sys.poll(&none, 20 * std.time.ns_per_ms) catch {};
    }
    spawn.signalGroup(pid, .KILL);
    _ = spawn.wait(pid) catch {};
}

test "a stopped fetch ends even if the program ignores TERM" {
    const pid = try spawn.spawn("/bin/sh", &.{ "sh", "-c", "trap '' TERM; while :; do sleep 0.05; done" }, .{ .environ = env.environ, .own_group = true });
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    // Give sh time to set the trap.
    var none = [_]linux.pollfd{};
    sys.poll(&none, 150 * std.time.ns_per_ms) catch {};
    _ = try sys.write(fds[1], "x");
    const start = sys.monoNs();
    try std.testing.expectEqual(@as(?spawn.Exit, null), waitOrStop(pid, fds[0]));
    try std.testing.expect(sys.monoNs() - start < 3 * std.time.ns_per_s);
    // Collected: it's gone.
    try std.testing.expectError(error.Failed, spawn.tryWait(pid));
}

test "a fetch that ends is seen at once, not at the next look" {
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    const pid = try spawn.spawn("/bin/sh", &.{ "sh", "-c", "exit 3" }, .{ .environ = env.environ, .own_group = true });
    const exit = waitOrStop(pid, fds[0]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 3), exit.code);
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
