//! A download's progress as people want it: one bar for the whole video (yt-dlp fetches the
//! picture and the sound as separate parts), a steady speed, and the time left. Pure.

const std = @import("std");

/// The parts of one download: usually a video stream and an audio stream.
pub const Parts = struct {
    const most = 4;
    /// Format ids: "399" usually, but some are long ("hls-1080p-5036", "dash-video=1234567").
    const id_most = 32;
    ids: [most][id_most]u8 = undefined,
    id_lens: [most]u8 = @splat(0),
    totals: [most]u64 = @splat(0),
    done: [most]u64 = @splat(0),
    count: u8 = 0,

    fn index(self: *Parts, id: []const u8) ?usize {
        for (0..self.count) |i| if (std.mem.eql(u8, self.ids[i][0..self.id_lens[i]], id)) return i;
        if (self.count == most or id.len > id_most) return null;
        const i = self.count;
        @memcpy(self.ids[i][0..id.len], id);
        self.id_lens[i] = @intCast(id.len);
        self.count += 1;
        return i;
    }

    /// The sizes yt-dlp announces before downloading (exact or estimated).
    pub fn announce(self: *Parts, id: []const u8, bytes: u64) void {
        const i = self.index(id) orelse return;
        if (bytes > 0) self.totals[i] = bytes;
    }

    /// A progress report for one part. A total it reports replaces the announced estimate.
    pub fn report(self: *Parts, id: []const u8, done: u64, of: ?u64) void {
        const i = self.index(id) orelse return;
        if (of) |t| if (t > 0) {
            self.totals[i] = t;
        };
        // Never backwards: a restarted fragment shouldn't make the bar jump back.
        self.done[i] = @max(self.done[i], done);
        if (self.totals[i] > 0) self.done[i] = @min(self.done[i], self.totals[i]);
    }

    pub fn finished(self: *Parts, id: []const u8) void {
        const i = self.index(id) orelse return;
        if (self.totals[i] > 0) self.done[i] = self.totals[i];
    }

    pub fn totalBytes(self: *const Parts) u64 {
        var sum: u64 = 0;
        for (self.totals[0..self.count]) |t| sum += t;
        return sum;
    }

    pub fn doneBytes(self: *const Parts) u64 {
        var sum: u64 = 0;
        for (self.done[0..self.count]) |d| sum += d;
        return sum;
    }

    /// 0 to 1, or null while nothing is known.
    pub fn fraction(self: *const Parts) ?f64 {
        const t = self.totalBytes();
        if (t == 0) return null;
        return @min(1.0, @as(f64, @floatFromInt(self.doneBytes())) / @as(f64, @floatFromInt(t)));
    }
};

/// Speed over the last few seconds, so it neither jumps around nor lags for long.
pub const Speed = struct {
    const window_ns = 6 * std.time.ns_per_s;
    const slots = 32;
    times: [slots]u64 = undefined,
    bytes: [slots]u64 = undefined,
    len: usize = 0,
    head: usize = 0,

    pub fn add(self: *Speed, now_ns: u64, done: u64) void {
        // A new slot at most every 200 ms (yt-dlp reports far more often); in between, the newest
        // slot moves along with the reports, time and bytes together.
        if (self.len >= 2) {
            const newest = (self.head + slots - 1) % slots;
            const before = (self.head + slots - 2) % slots;
            if (now_ns - self.times[before] < 200 * std.time.ns_per_ms) {
                self.times[newest] = now_ns;
                self.bytes[newest] = done;
                return;
            }
        }
        self.times[self.head] = now_ns;
        self.bytes[self.head] = done;
        self.head = (self.head + 1) % slots;
        self.len = @min(self.len + 1, slots);
    }

    /// Bytes per second, or null until there are two samples a second apart.
    pub fn perSecond(self: *const Speed, now_ns: u64) ?f64 {
        if (self.len < 2) return null;
        const newest = (self.head + slots - 1) % slots;
        // The oldest sample still inside the window.
        var oldest = (self.head + slots - self.len) % slots;
        var left = self.len;
        while (left > 2 and now_ns - self.times[oldest] > window_ns) : (left -= 1) oldest = (oldest + 1) % slots;
        const dt = self.times[newest] - self.times[oldest];
        if (dt < std.time.ns_per_s) return null;
        const db = self.bytes[newest] -| self.bytes[oldest];
        return @as(f64, @floatFromInt(db)) * std.time.ns_per_s / @as(f64, @floatFromInt(dt));
    }
};

/// Seconds left at `speed`, or null if it can't be said (no speed yet, or stalled).
pub fn secondsLeft(remaining: u64, speed: ?f64) ?u64 {
    const s = speed orelse return null;
    if (s < 1) return null;
    const left = @as(f64, @floatFromInt(remaining)) / s;
    if (left > 359_999) return null;
    return @intFromFloat(@ceil(left));
}

/// `0:27`, `12:05`, `1:02:09`.
pub fn clock(buf: []u8, seconds: u64) []const u8 {
    const h = seconds / 3600;
    const m = seconds / 60 % 60;
    const s = seconds % 60;
    return if (h > 0)
        std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ h, m, s }) catch buf[0..0]
    else
        std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ m, s }) catch buf[0..0];
}

/// `512 KB`, `46 MB`, `1.4 GB`, in powers of 1000 like the file manager.
pub fn size(buf: []u8, bytes: u64) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1000) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch buf[0..0];
    // What rounds up to a thousand is one of the next.
    if (bytes < 999_500) return std.fmt.bufPrint(buf, "{d:.0} KB", .{b / 1e3}) catch buf[0..0];
    if (bytes < 9_950_000) return std.fmt.bufPrint(buf, "{d:.1} MB", .{b / 1e6}) catch buf[0..0];
    if (bytes < 999_500_000) return std.fmt.bufPrint(buf, "{d:.0} MB", .{b / 1e6}) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{d:.1} GB", .{b / 1e9}) catch buf[0..0];
}

const testing = std.testing;

test "long format ids count too" {
    var parts: Parts = .{};
    parts.announce("hls-1080p-5036", 1000);
    parts.announce("251", 100);
    parts.report("hls-1080p-5036", 500, null);
    try std.testing.expectEqual(@as(u64, 1100), parts.totalBytes());
    try std.testing.expectEqual(@as(u64, 500), parts.doneBytes());
    // Longer than any real one: ignored, never cut to match another.
    parts.announce("x" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "01", 7);
    try std.testing.expectEqual(@as(u64, 1100), parts.totalBytes());
}

test "one bar for picture and sound together" {
    var parts: Parts = .{};
    try testing.expectEqual(@as(?f64, null), parts.fraction());
    parts.announce("399", 44_288_733);
    parts.announce("251", 3_784_034);
    parts.report("399", 22_144_366, 44_288_733);
    try testing.expectApproxEqAbs(@as(f64, 0.4606), parts.fraction().?, 0.001);
    parts.finished("399");
    parts.report("251", 1_000_000, null);
    try testing.expectEqual(@as(u64, 45_288_733), parts.doneBytes());
    // A report that goes backwards (a retried fragment) is ignored.
    parts.report("251", 10, null);
    try testing.expectEqual(@as(u64, 45_288_733), parts.doneBytes());
    parts.finished("251");
    try testing.expectEqual(@as(f64, 1.0), parts.fraction().?);
    // Too many parts or long ids are ignored, not a crash.
    for ([_][]const u8{ "a", "b", "c", "toolongforaslot" }) |id| parts.report(id, 5, 10);
}

test "speed is averaged over seconds, and time left follows it" {
    var speed: Speed = .{};
    const ms = std.time.ns_per_ms;
    try testing.expectEqual(@as(?f64, null), speed.perSecond(0));
    // 6.25 MB/s, reported every 100 ms for 10 s.
    var t: u64 = 0;
    while (t <= 10_000 * ms) : (t += 100 * ms) speed.add(t, t / ms * 6250);
    try testing.expectApproxEqRel(@as(f64, 6_250_000), speed.perSecond(t).?, 0.01);
    // A burst that stops: the speed comes down within the window.
    const stuck = t / ms * 6250;
    while (t <= 30_000 * ms) : (t += 100 * ms) speed.add(t, stuck);
    try testing.expect(speed.perSecond(t).? < 1);
    try testing.expectEqual(@as(?u64, null), secondsLeft(1000, speed.perSecond(t)));
    try testing.expectEqual(@as(?u64, 8), secondsLeft(50_000_000, 6_250_000));
    try testing.expectEqual(@as(?u64, 9), secondsLeft(50_000_001, 6_250_000));
}

test "clock and size read naturally" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0:27", clock(&buf, 27));
    try testing.expectEqualStrings("3:29", clock(&buf, 209));
    try testing.expectEqualStrings("1:02:09", clock(&buf, 3729));
    try testing.expectEqualStrings("999 B", size(&buf, 999));
    try testing.expectEqualStrings("512 KB", size(&buf, 512_000));
    try testing.expectEqualStrings("3.8 MB", size(&buf, 3_784_034));
    try testing.expectEqualStrings("48 MB", size(&buf, 48_072_767));
    try testing.expectEqualStrings("1.4 GB", size(&buf, 1_400_000_000));
    // Never "1000 KB", "10.0 MB" or "1000 MB".
    try testing.expectEqualStrings("999 KB", size(&buf, 999_499));
    try testing.expectEqualStrings("1.0 MB", size(&buf, 999_600));
    try testing.expectEqualStrings("9.9 MB", size(&buf, 9_949_999));
    try testing.expectEqualStrings("10 MB", size(&buf, 9_960_000));
    try testing.expectEqualStrings("999 MB", size(&buf, 999_499_999));
    try testing.expectEqualStrings("1.0 GB", size(&buf, 999_600_000));
}
