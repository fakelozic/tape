//! Running yt-dlp: asking for a video's details, and downloading it with progress.
//!
//! yt-dlp always runs with `--ignore-config` and every option spelled out, so the person's own
//! yt-dlp settings can't change what tape reads back. Its output is read through marked lines
//! (`[tape-…]`) that tape asks for with `--print` and `--progress-template`.
//! Each run gets its own process group: Ctrl-C reaches tape only, and tape stops yt-dlp and the
//! ffmpeg it may have started, together.

const std = @import("std");
const env = @import("env.zig");
const sys = @import("zui").os.sys;
const spawn = @import("zui").os.spawn;
const signals = @import("zui").os.signals;
const config = @import("config.zig");
const youtube = @import("youtube.zig");
const progress = @import("progress.zig");
const log = @import("zui").os.log;
const text_mod = @import("text.zig");
const linux = std.os.linux;

/// At most 1080p (the screen's size; 1440p looked the same to the person).
pub const format = "bv*[height<=1080]+ba/b[height<=1080]";
/// Within that: the highest resolution up to 1080p, then AV1, then VP9, then H.264 (the smallest
/// file at that size), then plain HTTPS over HLS fragments. Said outright because yt-dlp's own
/// order ranks YouTube's "1080p Premium" HLS stream (VP9, ~5 Mbps, size unknown) above AV1:
/// measured 2026-12-05 on a 35-minute video, about 1.3 GB against AV1's 380 MB.
pub const sort = "res:1080,vcodec:av01,proto";

const details_template = "%(.{id,title,channel,uploader,duration,filesize_approx,live_status,availability,upload_date})j";
/// A second line: each chosen format's size, or its bitrate when YouTube doesn't say the size.
const details_formats_template = "%(requested_formats.:.{filesize,filesize_approx,tbr})j";
const progress_template = "download:[tape-progress] %(info.format_id)s %(progress.status)s %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s";
const post_template = "postprocess:[tape-post] %(progress.postprocessor)s %(progress.status)s";
// One record per format: yt-dlp leaves unknown values out of a plain list (`[33220819]` for two
// formats), which would pair sizes with the wrong formats. It comes after the subtitles and the
// thumbnail are fetched, which report progress too: progress before it is not the video's.
const formats_print = "before_dl:[tape-formats] {\"duration\": %(duration)j, \"formats\": %(requested_formats.:.{format_id,filesize,filesize_approx,tbr})j}";
const file_print = "after_move:[tape-file] %(filepath)j";

/// Python writes to a pipe in large blocks unless told not to, which would hold progress back.
const child_env = [_]spawn.Var{
    .{ .name = "PYTHONUNBUFFERED", .value = "1" },
    .{ .name = "PYTHONIOENCODING", .value = "utf-8" },
};

const Args = struct {
    list: [64][*:0]const u8 = undefined,
    len: usize = 0,
    arena: std.mem.Allocator,

    fn add(self: *Args, text: []const u8) !void {
        if (self.len == self.list.len) return error.TooBig;
        self.list[self.len] = try self.arena.dupeSentinel(u8, text, 0);
        self.len += 1;
    }

    fn slice(self: *const Args) []const [*:0]const u8 {
        return self.list[0..self.len];
    }
};

fn common(args: *Args, tools: *const config.Tools) !void {
    try args.add(tools.ytdlp.slice());
    try args.add("--ignore-config");
    try args.add("--no-playlist");
    try args.add("--color");
    try args.add("never");
    if (tools.node) |node| {
        try args.add("--js-runtimes");
        try args.add(try std.fmt.allocPrint(args.arena, "node:{s}", .{node.slice()}));
    }
}

/// The arguments that print one video's details as one JSON line, downloading nothing.
pub fn detailsArgs(arena: std.mem.Allocator, tools: *const config.Tools, id: youtube.Id) !Args {
    var args: Args = .{ .arena = arena };
    try common(&args, tools);
    for ([_][]const u8{ "--skip-download", "--no-progress", "-f", format, "-S", sort, "-O", details_template, "-O", details_formats_template, "--" }) |a| try args.add(a);
    var url: [43]u8 = undefined;
    try args.add(youtube.watchUrl(id, &url));
    return args;
}

/// The arguments that download one video into `videos`/<channel>/<title> [<id>].mkv,
/// at most `limit` bytes per second (null: as fast as the connection goes).
pub fn downloadArgs(arena: std.mem.Allocator, tools: *const config.Tools, id: youtube.Id, videos: []const u8, limit: ?u64) !Args {
    var args: Args = .{ .arena = arena };
    try common(&args, tools);
    if (limit) |bytes| {
        try args.add("--limit-rate");
        try args.add(try std.fmt.allocPrint(arena, "{d}", .{@max(bytes, 100_000)}));
    }
    // The folder goes in -P, not in the template: a `%` in its name would be read as a field.
    const output = "%(channel,uploader|Unknown)s/%(title).150B [%(id)s].%(ext)s";
    for ([_][]const u8{
        "-P",                    videos,
        "-f",                    format,
        "-S",                    sort,
        "--merge-output-format", "mkv",
        // SponsorBlock marks sponsors, intros and the like as chapters. Nothing is cut.
        "--sponsorblock-mark",   "all",
        "--embed-chapters",      "--embed-metadata",
        "--embed-thumbnail",     "--embed-subs",
        "--sub-langs",           "en.*,hi.*",
        // File dates are download dates, and a stopped download carries on from its .part.
        "--no-mtime",            "--continue",
        "--no-simulate",         "--newline",
        "--quiet",               "--progress",
        "--progress-template",   progress_template,
        "--progress-template",   post_template,
        "--print",               formats_print,
        "--print",               file_print,
        "-o",                    output,
        "--",
    }) |a| try args.add(a);
    var url: [43]u8 = undefined;
    try args.add(youtube.watchUrl(id, &url));
    return args;
}

/// A video's details, as yt-dlp prints them.
pub const Details = struct {
    id: []const u8,
    title: []const u8,
    channel: []const u8,
    duration: ?u32,
    size: ?u64,
    live: bool,
    /// "YYYYMMDD", if YouTube said.
    uploaded: ?[]const u8 = null,
};

const RawDetails = struct {
    id: ?[]const u8 = null,
    title: ?[]const u8 = null,
    channel: ?[]const u8 = null,
    uploader: ?[]const u8 = null,
    duration: ?f64 = null,
    filesize_approx: ?f64 = null,
    live_status: ?[]const u8 = null,
    availability: ?[]const u8 = null,
    upload_date: ?[]const u8 = null,
};

const RawFormatSize = struct {
    filesize: ?f64 = null,
    filesize_approx: ?f64 = null,
    /// Kilobits per second.
    tbr: ?f64 = null,
};

/// The size of the chosen formats together: each one's size, else its bitrate times the length.
/// Null if any of them can't be told (then yt-dlp's own estimate is used).
fn formatsSize(arena: std.mem.Allocator, line: []const u8, duration: ?f64) ?f64 {
    const formats = std.json.parseFromSliceLeaky([]const RawFormatSize, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    if (formats.len == 0) return null;
    var total: f64 = 0;
    for (formats) |f| {
        if (f.filesize orelse f.filesize_approx) |s| {
            total += s;
        } else if (f.tbr != null and duration != null) {
            total += f.tbr.? * 125 * duration.?;
        } else return null;
    }
    return total;
}

/// Reads the output of a details run: the details line, then the formats line. Null if the
/// first isn't the details.
pub fn parseDetails(arena: std.mem.Allocator, output: []const u8) ?Details {
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    const first = lines.next() orelse return null;
    const raw = std.json.parseFromSliceLeaky(RawDetails, arena, std.mem.trim(u8, first, " "), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    // yt-dlp's own estimate counts only what has a size: for an HLS video stream that is the
    // audio alone (33 MB said for a 1.3 GB download).
    const size = if (lines.next()) |second| formatsSize(arena, std.mem.trim(u8, second, " "), raw.duration) orelse raw.filesize_approx else raw.filesize_approx;
    const id = raw.id orelse return null;
    const title = raw.title orelse return null;
    const live = if (raw.live_status) |s| std.mem.eql(u8, s, "is_live") or std.mem.eql(u8, s, "is_upcoming") else false;
    return .{
        .id = id,
        .title = title,
        .channel = raw.channel orelse raw.uploader orelse "",
        .duration = if (raw.duration) |d| if (d >= 0 and d < 1e9) @as(u32, @intFromFloat(@round(d))) else null else null,
        .size = if (size) |s| if (s > 0 and s < 1e15) @as(u64, @intFromFloat(s)) else null else null,
        .live = live,
        .uploaded = if (raw.upload_date) |d| if (d.len == 8 and allDigits(d)) d else null else null,
    };
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// What went wrong, from yt-dlp's stderr.
pub const Problem = struct {
    /// For people: yt-dlp's own words, without its prefixes, or plainer ones for the network.
    text: []const u8,
    /// The network or YouTube's side: worth trying again soon.
    transient: bool,
};

// Not "Errno": the disk's errors carry one too ("[Errno 28] No space left on device").
// Matched ignoring case ("Connection reset", "connection refused").
const network_signs = [_][]const u8{
    "Unable to download",        "timed out",         "Temporary failure", "Network is unreachable",
    "Network is down",           "No route to host",  "Connection",        "HTTP Error 5",
    "Name or service not known", "Remote end closed", "IncompleteRead",
};

/// YouTube refusing for now (too many requests, a bot check, a 403 on a stream's address):
/// its own words are kept, and it is asked again later.
const refused_for_now_signs = [_][]const u8{ "HTTP Error 429", "HTTP Error 403", "try again later", "not a bot", "rate-limited", "rate limited" };

/// This computer's side, checked before the network: these are not "can't reach YouTube".
const disk_full_signs = [_][]const u8{ "No space left on device", "Errno 28]", "Disk quota exceeded" };
const disk_signs = [_][]const u8{ "Permission denied", "Read-only file system", "Errno 13]", "Errno 30]" };

/// The last `ERROR:` line of `stderr`, made readable. Null when there is none.
pub fn problemFrom(stderr: []const u8) ?Problem {
    var last: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (std.mem.startsWith(u8, line, "ERROR: ")) last = line["ERROR: ".len..];
    }
    var text = last orelse return null;
    // "[youtube] Mq7_Tz2-Lw4: This video is unavailable" -> "This video is unavailable"
    if (std.mem.startsWith(u8, text, "[")) {
        if (std.mem.find(u8, text, "] ")) |close| {
            text = text[close + 2 ..];
            if (text.len > 13 and text[11] == ':' and text[12] == ' ' and youtube.parseId(text[0..11]) != null) text = text[13..];
        }
    }
    for (disk_full_signs) |sign| if (std.mem.find(u8, text, sign) != null) {
        return .{ .text = "The disk is full. Free some space, then run it again to carry on.", .transient = false };
    };
    for (disk_signs) |sign| if (std.mem.find(u8, text, sign) != null) {
        return .{ .text = text, .transient = false };
    };
    for (refused_for_now_signs) |sign| if (std.ascii.findIgnoreCase(text, sign) != null) {
        return .{ .text = text, .transient = true };
    };
    for (network_signs) |sign| if (std.ascii.findIgnoreCase(text, sign) != null) {
        return .{ .text = "Can't reach YouTube. Check the connection and try again.", .transient = true };
    };
    return .{ .text = text, .transient = false };
}

/// One line of a download run, read.
pub const Line = union(enum) {
    formats: struct { ids: []const []const u8, sizes: []const ?u64 },
    /// The video's own download begins, its formats not known (one combined format).
    begun,
    progress: struct { format: []const u8, finished: bool, done: u64, total: ?u64 },
    post: []const u8,
    file: []const u8,
    other,
};

const RawFormats = struct {
    duration: ?f64 = null,
    formats: []const struct {
        format_id: []const u8,
        filesize: ?f64 = null,
        filesize_approx: ?f64 = null,
        tbr: ?f64 = null,
    },
};

fn number(text: []const u8) ?u64 {
    if (std.mem.eql(u8, text, "NA") or std.mem.eql(u8, text, "None")) return null;
    // yt-dlp prints whole numbers, but an estimate can be a float.
    if (std.fmt.parseInt(u64, text, 10)) |n| return n else |_| {}
    const f = std.fmt.parseFloat(f64, text) catch return null;
    if (!(f >= 0 and f < 1e15)) return null;
    return @intFromFloat(f);
}

pub fn parseLine(arena: std.mem.Allocator, raw: []const u8) Line {
    const line = std.mem.trimEnd(u8, raw, "\r");
    if (std.mem.startsWith(u8, line, "[tape-progress] ")) {
        var fields = std.mem.tokenizeScalar(u8, line["[tape-progress] ".len..], ' ');
        const fmt = fields.next() orelse return .other;
        const status = fields.next() orelse return .other;
        const done = number(fields.next() orelse return .other) orelse 0;
        const total = number(fields.next() orelse "NA");
        const estimate = number(fields.next() orelse "NA");
        return .{ .progress = .{
            .format = fmt,
            .finished = std.mem.eql(u8, status, "finished"),
            .done = done,
            .total = total orelse estimate,
        } };
    }
    if (std.mem.startsWith(u8, line, "[tape-post] ")) {
        var fields = std.mem.tokenizeScalar(u8, line["[tape-post] ".len..], ' ');
        return .{ .post = fields.next() orelse return .other };
    }
    if (std.mem.startsWith(u8, line, "[tape-file] ")) {
        const path = std.json.parseFromSliceLeaky([]const u8, arena, line["[tape-file] ".len..], .{ .allocate = .alloc_always }) catch return .other;
        return .{ .file = path };
    }
    if (std.mem.startsWith(u8, line, "[tape-formats] ")) {
        const f = std.json.parseFromSliceLeaky(RawFormats, arena, line["[tape-formats] ".len..], .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch return .begun;
        if (f.formats.len == 0) return .begun;
        const ids = arena.alloc([]const u8, f.formats.len) catch return .begun;
        const sizes = arena.alloc(?u64, f.formats.len) catch return .begun;
        for (f.formats, ids, sizes) |fmt, *id, *s| {
            id.* = fmt.format_id;
            // Exact, else yt-dlp's estimate, else bitrate (kbit/s) times length.
            const v = fmt.filesize orelse fmt.filesize_approx orelse if (fmt.tbr != null and f.duration != null) fmt.tbr.? * 125 * f.duration.? else null;
            s.* = if (v) |x| if (x > 0 and x < 1e15) @as(u64, @intFromFloat(x)) else null else null;
        }
        return .{ .formats = .{ .ids = ids, .sizes = sizes } };
    }
    return .other;
}

/// A running yt-dlp, with its stdout and stderr coming through pipes.
const Child = struct {
    pid: spawn.pid_t,
    out: sys.fd_t,
    err: sys.fd_t,
    out_open: bool = true,
    err_open: bool = true,
    started: u64,
    /// Last time it printed anything.
    heard: u64,
    /// How it ended, once reaped: stopping it again does nothing.
    ended: ?spawn.Exit = null,

    fn start(args: []const [*:0]const u8) spawn.Error!Child {
        var out: [2]sys.fd_t = undefined;
        var err: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&out, .{ .CLOEXEC = true }));
        errdefer for (out) |fd| sys.close(fd);
        _ = try sys.check(linux.pipe2(&err, .{ .CLOEXEC = true }));
        errdefer for (err) |fd| sys.close(fd);
        // Everything that can fail comes before the child starts: after it, nothing may.
        try sys.setNonblocking(out[0], true);
        try sys.setNonblocking(err[0], true);
        const pid = try spawn.spawn(args[0], args, .{ .environ = env.environ, .stdout = out[1], .stderr = err[1], .own_group = true, .set = &child_env });
        sys.close(out[1]);
        sys.close(err[1]);
        const now = sys.monoNs();
        return .{ .pid = pid, .out = out[0], .err = err[0], .started = now, .heard = now };
    }

    fn open(self: *const Child) bool {
        return self.out_open or self.err_open;
    }

    /// Reads what is there into `into`, keeping its last `cap` bytes (the end is where a
    /// failure says why). Adds the bytes read to `got`. False at the end.
    fn drain(fd: sys.fd_t, into: *std.ArrayList(u8), arena: std.mem.Allocator, cap: usize, got: *usize) bool {
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = sys.read(fd, &buf) catch |e| switch (e) {
                error.WouldBlock => return true,
                error.Interrupted => continue,
                else => return false,
            };
            if (n == 0) return false;
            got.* += n;
            keepTail(into, arena, buf[0..n], cap) catch return true;
        }
    }

    fn closeOut(self: *Child) void {
        if (self.out_open) sys.close(self.out);
        self.out_open = false;
    }

    fn closeErr(self: *Child) void {
        if (self.err_open) sys.close(self.err);
        self.err_open = false;
    }

    /// Stops it and everything it started: SIGINT first (yt-dlp then keeps its .part file),
    /// SIGKILL if it hasn't gone after `grace_ns`. Always reaps it.
    fn stop(self: *Child, grace_ns: u64) spawn.Exit {
        if (self.ended) |exit| return exit;
        spawn.signalGroup(self.pid, .INT);
        const deadline = sys.monoNs() + grace_ns;
        while (sys.monoNs() < deadline) {
            if (spawn.tryWait(self.pid) catch null) |exit| return self.finish(exit);
            sys.sleepNs(10 * std.time.ns_per_ms);
        }
        spawn.signalGroup(self.pid, .KILL);
        const exit = spawn.wait(self.pid) catch spawn.Exit{ .signal = 9 };
        return self.finish(exit);
    }

    fn finish(self: *Child, exit: spawn.Exit) spawn.Exit {
        // A grandchild (ffmpeg) may still hold the pipes; it is in the same group, so it goes too.
        spawn.signalGroup(self.pid, .KILL);
        self.closeOut();
        self.closeErr();
        self.ended = exit;
        return exit;
    }
};

/// Appends `bytes` to `into`, then keeps only its last `cap` bytes.
fn keepTail(into: *std.ArrayList(u8), arena: std.mem.Allocator, bytes: []const u8, cap: usize) !void {
    if (bytes.len >= cap) {
        into.clearRetainingCapacity();
        try into.appendSlice(arena, bytes[bytes.len - cap ..]);
        return;
    }
    const over = (into.items.len + bytes.len) -| cap;
    if (over > 0) {
        std.mem.copyForwards(u8, into.items[0 .. into.items.len - over], into.items[over..]);
        into.shrinkRetainingCapacity(into.items.len - over);
    }
    try into.appendSlice(arena, bytes);
}

/// What a program printed (the last 16 KB of each) and how it ended.
pub const Ran = struct {
    stdout: []const u8,
    stderr: []const u8,
    exit: spawn.Exit,
    timed_out: bool = false,
};

/// Runs `args` to its end, or stops it after `timeout_ns` or when `stop_fd` is signalled
/// (error.Interrupted then). Always reaps it.
pub fn run(arena: std.mem.Allocator, args: []const [*:0]const u8, timeout_ns: u64, stop_fd: sys.fd_t) !Ran {
    var child = try Child.start(args);
    errdefer _ = child.stop(2 * std.time.ns_per_s);
    var out: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    const cap = 16 * 1024;
    const deadline = child.started + timeout_ns;
    while (child.open()) {
        const now = sys.monoNs();
        if (now >= deadline) return .{ .stdout = out.items, .stderr = err.items, .exit = child.stop(2 * std.time.ns_per_s), .timed_out = true };
        var fds = [_]linux.pollfd{
            .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (child.out_open) child.out else -1, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (child.err_open) child.err else -1, .events = linux.POLL.IN, .revents = 0 },
        };
        try sys.poll(&fds, @min(deadline - now, 500 * std.time.ns_per_ms));
        if (fds[0].revents != 0) return error.Interrupted;
        var got: usize = 0;
        if (child.out_open and fds[1].revents != 0 and !Child.drain(child.out, &out, arena, cap, &got)) child.closeOut();
        if (child.err_open and fds[2].revents != 0 and !Child.drain(child.err, &err, arena, cap, &got)) child.closeErr();
        if (got > 0) child.heard = now;
    }
    const exit = spawn.wait(child.pid) catch spawn.Exit{ .signal = 9 };
    return .{ .stdout = out.items, .stderr = err.items, .exit = child.finish(exit) };
}

/// yt-dlp's version ("2026.11.23") from what it prints on stdout, or null if it doesn't
/// answer. error.Interrupted if `stop_fd` was signalled.
pub fn version(arena: std.mem.Allocator, tools: *const config.Tools, stop_fd: sys.fd_t) error{Interrupted}!?[]const u8 {
    const args = [_][*:0]const u8{ tools.ytdlp.z(), "--version" };
    const ran = run(arena, &args, 30 * std.time.ns_per_s, stop_fd) catch |err| switch (err) {
        error.Interrupted => return error.Interrupted,
        else => return null,
    };
    if (!ran.exit.success()) return null;
    const line = std.mem.trim(u8, ran.stdout, " \t\r\n");
    if (line.len == 0 or line.len > 40 or std.mem.findScalar(u8, line, '\n') != null) return null;
    return line;
}

/// How yt-dlp was installed, which says how to update it.
pub const Installed = enum {
    /// `uv tool install`: `uv tool upgrade yt-dlp` (keeps its extras, like yt-dlp-ejs).
    uv,
    /// `pipx install`: `pipx upgrade yt-dlp`.
    pipx,
    /// With the system's packages: only the system's updater may change it.
    system,
    /// yt-dlp's own build: `yt-dlp -U` replaces it.
    own,
};

/// Where the program really is (links followed) tells how it was installed.
pub fn installedBy(real: []const u8) Installed {
    if (std.mem.find(u8, real, "/uv/tools/") != null) return .uv;
    if (std.mem.find(u8, real, "/pipx/venvs/") != null) return .pipx;
    if (std.mem.startsWith(u8, real, "/usr/")) return .system;
    return .own;
}

pub const Update = union(enum) {
    updated: struct { from: []const u8, to: []const u8 },
    /// Nothing newer: this version.
    newest: []const u8,
    /// Why not, in words.
    failed: []const u8,
};

/// Brings yt-dlp up to date the way it was installed. Takes a while (it downloads).
pub fn update(arena: std.mem.Allocator, tools: *const config.Tools, home: []const u8, stop_fd: sys.fd_t) !Update {
    const before = try version(arena, tools, stop_fd) orelse "";
    var real_buf: [4096]u8 = undefined;
    const real = realPath(tools.ytdlp.slice(), &real_buf) orelse tools.ytdlp.slice();
    const how = installedBy(real);
    var args: [4][*:0]const u8 = undefined;
    var n: usize = 0;
    var uv_path: sys.Path = undefined;
    switch (how) {
        .uv => {
            uv_path = config.findUv(home) orelse return .{ .failed = "it was installed with uv, but uv wasn't found" };
            args[0..4].* = .{ uv_path.z(), "tool", "upgrade", "yt-dlp" };
            n = 4;
        },
        .pipx => {
            uv_path = spawn.onPath(env.environ, "pipx") orelse (sys.Path.join(&.{ home, ".local/bin/pipx" }) catch return .{ .failed = "pipx wasn't found" });
            if (!spawn.runnable(uv_path.z())) return .{ .failed = "it was installed with pipx, but pipx wasn't found" };
            args[0..3].* = .{ uv_path.z(), "upgrade", "yt-dlp" };
            n = 3;
        },
        .system => return .{ .failed = try std.fmt.allocPrint(arena, "it came with the system ({s}); update it with the system's updater", .{real}) },
        .own => {
            args[0..2].* = .{ tools.ytdlp.z(), "-U" };
            n = 2;
        },
    }
    log.eventf("ytdlp.update", "{s} via={s} from={s}", .{ real, @tagName(how), before });
    const ran = try run(arena, args[0..n], 5 * 60 * std.time.ns_per_s, stop_fd);
    if (ran.timed_out) return .{ .failed = "it took over 5 minutes, so it was stopped" };
    if (!ran.exit.success()) {
        log.errf("ytdlp.update_failed", "{f} {s} {s}", .{ ran.exit, ran.stdout, ran.stderr });
        return .{ .failed = lastLine(ran.stderr) orelse lastLine(ran.stdout) orelse "the updater failed without saying why" };
    }
    const after = try version(arena, tools, stop_fd) orelse return .{ .failed = "yt-dlp doesn't start after the update" };
    log.eventf("ytdlp.updated", "{s} -> {s}", .{ before, after });
    if (std.mem.eql(u8, before, after)) return .{ .newest = after };
    return .{ .updated = .{ .from = before, .to = after } };
}

/// The last line that says something, without "ERROR: " and the like.
fn lastLine(text: []const u8) ?[]const u8 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        for ([_][]const u8{ "ERROR: ", "error: ", "Error: " }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) line = line[prefix.len..];
        }
        if (line.len > 0) return text_mod.utf8Prefix(line, 200);
    }
    return null;
}

pub fn realPath(path: []const u8, buf: *[4096]u8) ?[]const u8 {
    const p = sys.Path.from(path) catch return null;
    const fd = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch return null;
    defer sys.close(fd);
    return sys.pathOf(fd, buf) catch null;
}

/// The outcome of asking for one video's details.
pub const Fetched = union(enum) {
    details: Details,
    problem: Problem,
};

const most_at_once = 4;
const details_timeout_ns = 90 * std.time.ns_per_s;

/// Asks for the details of every id, `most_at_once` at a time. `sink.got(index, fetched)` is
/// called as each finishes, and `sink.idle()` (if it has one) at least twice a second. Returns
/// error.Interrupted if a signal came on `stop_fd`; every child is stopped and reaped before
/// returning, either way. What `fetched` holds is in `arena`; what yt-dlp printed is read into
/// buffers of each slot's own, used again for the next video and freed at the end, so a batch of
/// hundreds doesn't leave hundreds of them in the arena.
pub fn fetchDetails(arena: std.mem.Allocator, tools: *const config.Tools, ids: []const youtube.Id, stop_fd: sys.fd_t, sink: anytype) !void {
    const Slot = struct { child: Child, index: usize };
    const Output = struct { out: std.ArrayList(u8) = .empty, err: std.ArrayList(u8) = .empty };
    // Big blocks, given back whole: page-mapped, so freeing them returns the memory.
    const heap = std.heap.page_allocator;
    var slots: [most_at_once]?Slot = @splat(null);
    var outputs: [most_at_once]Output = @splat(.{});
    var next: usize = 0;
    var running: usize = 0;
    defer for (&slots, &outputs) |*slot, *o| {
        if (slot.*) |*s| _ = s.child.stop(0);
        slot.* = null;
        o.out.deinit(heap);
        o.err.deinit(heap);
    };
    while (next < ids.len or running > 0) {
        // Start as many as there is room for.
        for (&slots, &outputs) |*slot, *o| {
            if (slot.* != null or next >= ids.len) continue;
            const index = next;
            next += 1;
            const args = try detailsArgs(arena, tools, ids[index]);
            const child = Child.start(args.slice()) catch |err| {
                log.errf("details.start_failed", "{s}", .{sys.describe(err)});
                return error.NotStarted;
            };
            // The last video's output went; a rare huge one doesn't stay for the rest.
            for ([_]*std.ArrayList(u8){ &o.out, &o.err }) |list| {
                if (list.capacity > kept_output) list.clearAndFree(heap) else list.clearRetainingCapacity();
            }
            slot.* = .{ .child = child, .index = index };
            running += 1;
        }
        var fds: [1 + most_at_once * 2]linux.pollfd = undefined;
        fds[0] = .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 };
        var count: usize = 1;
        for (slots) |slot| if (slot) |s| {
            if (s.child.out_open) {
                fds[count] = .{ .fd = s.child.out, .events = linux.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (s.child.err_open) {
                fds[count] = .{ .fd = s.child.err, .events = linux.POLL.IN, .revents = 0 };
                count += 1;
            }
        };
        try sys.poll(fds[0..count], 500 * std.time.ns_per_ms);
        if (fds[0].revents != 0) return error.Interrupted;
        const now = sys.monoNs();
        for (&slots, &outputs) |*slot, *o| {
            const s: *Slot = if (slot.*) |*x| x else continue;
            var got: usize = 0;
            if (s.child.out_open and !Child.drain(s.child.out, &o.out, heap, 1024 * 1024, &got)) s.child.closeOut();
            if (s.child.err_open and !Child.drain(s.child.err, &o.err, heap, 64 * 1024, &got)) s.child.closeErr();
            const timed_out = now - s.child.started > details_timeout_ns;
            if (s.child.open() and !timed_out) continue;
            const exit = if (timed_out) s.child.stop(0) else s.child.finish(spawn.wait(s.child.pid) catch spawn.Exit{ .code = 255 });
            const fetched: Fetched = blk: {
                if (timed_out) break :blk .{ .problem = .{ .text = "YouTube took too long to answer. Try again.", .transient = true } };
                // Its strings are made in the arena (`parseDetails` copies them).
                if (exit.success()) if (parseDetails(arena, o.out.items)) |d| break :blk .{ .details = d };
                if (problemFrom(o.err.items)) |p| {
                    // Words cut from the slot's buffer, which the next video reuses: copied.
                    break :blk .{ .problem = .{ .text = arena.dupe(u8, p.text) catch "yt-dlp failed", .transient = p.transient } };
                }
                log.warnf("details.odd_exit", "{f} stderr={s}", .{ exit, o.err.items[0..@min(o.err.items.len, 300)] });
                break :blk .{ .problem = .{ .text = "yt-dlp failed without saying why", .transient = true } };
            };
            if (fetched == .problem) log.notef("details.problem", "{s}: {s}", .{ &ids[s.index], o.err.items[0..@min(o.err.items.len, 400)] });
            sink.got(s.index, fetched);
            slot.* = null;
            running -= 1;
        }
        if (@hasDecl(@TypeOf(sink.*), "idle")) sink.idle();
    }
}

/// What a slot's output buffers may keep between videos (one video's is a few KB).
const kept_output = 256 * 1024;

/// How a download ended.
pub const Outcome = union(enum) {
    /// The finished file, and the speed this run kept up (bytes per second, if it ran long
    /// enough to say).
    done: struct { file: []const u8, speed: ?f64 },
    /// Stopped on request; the next download carries on from here.
    stopped: Stopped,
    failed: Problem,
    /// The real sizes, once yt-dlp knew them, need more room than there is (bytes needed).
    no_room: u64,
};

pub const Stopped = struct {
    /// How far it got, 0 to 1, if known.
    fraction: ?f64,
    /// The whole video's size, if yt-dlp said it (better than the estimate from the details).
    size: ?u64,
};

/// What the person sees while a download runs.
pub const Report = struct {
    parts: *const progress.Parts,
    /// Bytes per second, once known.
    speed: ?f64,
    /// After all bytes are in: merging the parts, adding chapters and so on.
    finishing: ?[]const u8,
};

fn stoppedAt(parts: *const progress.Parts) Stopped {
    const total = parts.totalBytes();
    return .{ .fraction = parts.fraction(), .size = if (total > 0) total else null };
}

/// No output at all for this long means yt-dlp is stuck.
const stall_ns = 3 * 60 * std.time.ns_per_s;

/// Downloads one video. `view.show(report)` is called as progress comes in (at most ~10 times a
/// second). `view.roomFor(bytes)` is asked once, when yt-dlp says the real sizes; false stops it.
/// A signal on `stop_fd` stops it cleanly, keeping what is downloaded.
pub fn download(arena: std.mem.Allocator, tools: *const config.Tools, id: youtube.Id, videos: []const u8, limit: ?u64, stop_fd: sys.fd_t, view: anytype) !Outcome {
    const args = try downloadArgs(arena, tools, id, videos, limit);
    var child = Child.start(args.slice()) catch |err| {
        log.errf("download.start_failed", "{s}", .{sys.describe(err)});
        return error.NotStarted;
    };
    // Whatever fails below, yt-dlp doesn't run on unwatched.
    errdefer _ = child.stop(5 * std.time.ns_per_s);
    var parts: progress.Parts = .{};
    var speed: progress.Speed = .{};
    var finishing: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var pending: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    var shown: u64 = 0;
    var room_checked = false;
    // Progress before the formats line is the subtitles' and the thumbnail's, not the video's.
    var begun = false;
    // The bytes and times of the first and last progress line, for the speed this run kept up.
    var first: ?struct { at: u64, bytes: u64 } = null;
    var latest: struct { at: u64, bytes: u64 } = .{ .at = 0, .bytes = 0 };
    while (child.open()) {
        var fds = [_]linux.pollfd{
            .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (child.out_open) child.out else -1, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (child.err_open) child.err else -1, .events = linux.POLL.IN, .revents = 0 },
        };
        try sys.poll(&fds, std.time.ns_per_s);
        const now = sys.monoNs();
        if (fds[0].revents != 0) {
            const exit = child.stop(5 * std.time.ns_per_s);
            log.eventf("download.stopped", "{s} {f}", .{ &id, exit });
            return .{ .stopped = stoppedAt(&parts) };
        }
        var got: usize = 0;
        if (child.out_open and !Child.drain(child.out, &pending, arena, 1024 * 1024, &got)) child.closeOut();
        if (child.err_open and !Child.drain(child.err, &err, arena, 256 * 1024, &got)) child.closeErr();
        // Bytes read, not the buffers' lengths: those stop growing once full.
        if (got > 0) child.heard = now;
        // Whole lines only; a partial one waits for the rest.
        var changed = false;
        while (std.mem.findScalar(u8, pending.items, '\n')) |nl| {
            const line = pending.items[0..nl];
            switch (parseLine(arena, line)) {
                .begun => begun = true,
                .formats => |f| {
                    begun = true;
                    for (f.ids, f.sizes) |fid, s| if (s) |bytes| parts.announce(fid, bytes);
                    // The estimate from the details can be missing or low; this is the real size.
                    if (!room_checked and parts.totalBytes() > 0) {
                        room_checked = true;
                        if (!view.roomFor(parts.totalBytes())) {
                            const exit = child.stop(5 * std.time.ns_per_s);
                            log.warnf("download.no_room", "{s} size={d} {f}", .{ &id, parts.totalBytes(), exit });
                            return .{ .no_room = parts.totalBytes() };
                        }
                    }
                },
                .progress => |p| if (begun) {
                    parts.report(p.format, p.done, p.total);
                    if (p.finished) parts.finished(p.format);
                    speed.add(now, parts.doneBytes());
                    if (first == null) first = .{ .at = now, .bytes = parts.doneBytes() };
                    latest = .{ .at = now, .bytes = parts.doneBytes() };
                    changed = true;
                },
                .post => |name| {
                    log.notef("download.stage", "{s}", .{name});
                    // A new stage is shown at once: some take only milliseconds.
                    if (finishing == null or !std.mem.eql(u8, finishing.?, name)) shown = 0;
                    finishing = try arena.dupe(u8, name);
                    changed = true;
                },
                .file => |path| file = path,
                .other => if (line.len > 0) log.notef("download.output", "{s}", .{line[0..@min(line.len, 300)]}),
            }
            // Keep the buffer small: the line is handled, drop it.
            std.mem.copyForwards(u8, pending.items, pending.items[nl + 1 ..]);
            pending.shrinkRetainingCapacity(pending.items.len - nl - 1);
        }
        if (changed and now - shown >= 100 * std.time.ns_per_ms) {
            shown = now;
            view.show(.{ .parts = &parts, .speed = speed.perSecond(now), .finishing = finishing });
        }
        if (now - child.heard > stall_ns) {
            _ = child.stop(5 * std.time.ns_per_s);
            log.warnf("download.stalled", "{s}", .{&id});
            return .{ .failed = .{ .text = "It stalled: nothing came for 3 minutes. Run it again to carry on.", .transient = true } };
        }
    }
    const exit = spawn.wait(child.pid) catch spawn.Exit{ .code = 255 };
    _ = child.finish(exit);
    log.eventf("download.exit", "{s} {f}", .{ &id, exit });
    if (exit.success()) {
        var kept: ?f64 = null;
        if (first) |f| if (latest.at > f.at + 3 * std.time.ns_per_s and latest.bytes > f.bytes) {
            kept = @as(f64, @floatFromInt(latest.bytes - f.bytes)) * std.time.ns_per_s / @as(f64, @floatFromInt(latest.at - f.at));
        };
        if (file) |path| return .{ .done = .{ .file = path, .speed = kept } };
        return .{ .failed = .{ .text = "yt-dlp finished but didn't say where the file is", .transient = false } };
    }
    if (problemFrom(err.items)) |p| return .{ .failed = p };
    if (exit == .signal) return .{ .stopped = stoppedAt(&parts) };
    log.warnf("download.odd_exit", "{f} stderr={s}", .{ exit, err.items[0..@min(err.items.len, 300)] });
    return .{ .failed = .{ .text = "yt-dlp failed without saying why", .transient = true } };
}

const testing = std.testing;

test "details are read from yt-dlp's JSON line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = parseDetails(arena.allocator(),
        \\{"id": "Mq7_Tz2-Lw4", "title": "Paper Boats - Live Session | Harbour Sound", "channel": "Harbour Records", "uploader": "x", "duration": 209, "filesize_approx": 48072767, "live_status": "not_live", "availability": "public"}
    ).?;
    try testing.expectEqualStrings("Harbour Records", d.channel);
    try testing.expectEqual(@as(?[]const u8, null), d.uploaded);
    try testing.expectEqualStrings("20251204", parseDetails(arena.allocator(), "{\"id\": \"x\", \"title\": \"t\", \"upload_date\": \"20251204\"}").?.uploaded.?);
    try testing.expectEqual(@as(?[]const u8, null), parseDetails(arena.allocator(), "{\"id\": \"x\", \"title\": \"t\", \"upload_date\": \"2025-12\"}").?.uploaded);
    try testing.expectEqual(@as(?u32, 209), d.duration);
    try testing.expectEqual(@as(?u64, 48_072_767), d.size);
    try testing.expect(!d.live);
    // Nulls, a float duration, no channel, and a live stream.
    const e = parseDetails(arena.allocator(),
        \\{"id": "aqz-KE-bpKQ", "title": "t", "channel": null, "uploader": "Up", "duration": 12.6, "filesize_approx": null, "live_status": "is_upcoming"}
    ).?;
    try testing.expectEqualStrings("Up", e.channel);
    try testing.expectEqual(@as(?u32, 13), e.duration);
    try testing.expectEqual(@as(?u64, null), e.size);
    try testing.expect(e.live);
    // The formats line: sizes where known, bitrate times length where not (an HLS stream).
    const hls = parseDetails(arena.allocator(),
        \\{"id": "Rk4-Vn8_YpQ", "title": "t", "channel": "c", "duration": 2109, "filesize_approx": 33220819, "live_status": "not_live"}
        \\[{"filesize": null, "filesize_approx": null, "tbr": 5036.926}, {"filesize": 33220819, "filesize_approx": 33220720, "tbr": 126.015}]
    ).?;
    try testing.expect(hls.size.? > 1_350_000_000 and hls.size.? < 1_370_000_000);
    const dash = parseDetails(arena.allocator(),
        \\{"id": "Rk4-Vn8_YpQ", "title": "t", "channel": "c", "duration": 2109, "filesize_approx": 379769541}
        \\[{"filesize": 346548722, "filesize_approx": 346548606, "tbr": 1314.552}, {"filesize": 33220819, "tbr": 126.015}]
    ).?;
    try testing.expectEqual(@as(?u64, 379_769_541), dash.size);
    // One combined format: no formats list, yt-dlp's estimate stands.
    const single = parseDetails(arena.allocator(), "{\"id\": \"x\", \"title\": \"t\", \"filesize_approx\": 5000}\nNA\n").?;
    try testing.expectEqual(@as(?u64, 5000), single.size);
    // Nothing to go on for one of them: yt-dlp's estimate stands.
    const unknown = parseDetails(arena.allocator(), "{\"id\": \"x\", \"title\": \"t\", \"filesize_approx\": 5000}\n[{\"tbr\": null}, {\"filesize\": 7}]").?;
    try testing.expectEqual(@as(?u64, 5000), unknown.size);
    try testing.expect(parseDetails(arena.allocator(), "NA") == null);
    try testing.expect(parseDetails(arena.allocator(), "{\"id\": \"x\"}") == null);
    try testing.expect(parseDetails(arena.allocator(), "{\"id\": \"x\", \"title\": \"t\", \"duration\": -5, \"filesize_approx\": 1e300}").?.duration == null);
}

test "errors read plainly, and the network is told apart" {
    const gone = problemFrom("WARNING: something\nERROR: [youtube] aaaaaaaaaaa: This video is unavailable\n").?;
    try testing.expectEqualStrings("This video is unavailable", gone.text);
    try testing.expect(!gone.transient);
    const cut = problemFrom("ERROR: [youtube:truncated_id] MxIEUzBJn8: Incomplete YouTube ID MxIEUzBJn8. URL looks truncated.").?;
    try testing.expectEqualStrings("MxIEUzBJn8: Incomplete YouTube ID MxIEUzBJn8. URL looks truncated.", cut.text);
    const offline = problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: Unable to download API page: HTTPSConnection(host='www.youtube.com', port=443): Failed to establish a new connection: [Errno 101] Network is unreachable").?;
    try testing.expect(offline.transient);
    try testing.expectEqualStrings("Can't reach YouTube. Check the connection and try again.", offline.text);
    try testing.expectEqualStrings("Interrupted by user", problemFrom("ERROR: Interrupted by user").?.text);
    // The disk's errors carry an Errno too; they are not the network.
    const full = problemFrom("ERROR: unable to write data: [Errno 28] No space left on device").?;
    try testing.expectEqualStrings("The disk is full. Free some space, then run it again to carry on.", full.text);
    try testing.expect(!full.transient);
    const denied = problemFrom("ERROR: unable to open for writing: [Errno 13] Permission denied: '/v/x.part'").?;
    try testing.expect(std.mem.find(u8, denied.text, "Permission denied") != null and !denied.transient);
    try testing.expect(problemFrom("ERROR: [Errno 113] No route to host").?.transient);
    try testing.expect(problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: Unable to download API page: <urlopen error [Errno -3] Temporary failure in name resolution>").?.transient);
    try testing.expect(problemFrom("ERROR: unable to download video data: <urlopen error [Errno 111] connection refused>").?.transient);
    // YouTube refusing for now keeps its words, and is asked again.
    const bot = problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: Sign in to confirm you’re not a bot. Use --cookies-from-browser or --cookies for the authentication.").?;
    try testing.expect(bot.transient and std.mem.startsWith(u8, bot.text, "Sign in to confirm"));
    try testing.expect(problemFrom("ERROR: unable to download video data: HTTP Error 403: Forbidden").?.transient);
    const busy = problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: Unable to download API page: HTTP Error 429: Too Many Requests").?;
    try testing.expect(busy.transient and std.mem.find(u8, busy.text, "Too Many Requests") != null);
    try testing.expect(problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: The page needs to be reloaded. Try again later.").?.transient);
    try testing.expect(!problemFrom("ERROR: [youtube] Mq7_Tz2-Lw4: Private video. Sign in if you've been granted access").?.transient);
    try testing.expect(problemFrom("WARNING: only a warning\n") == null);
    try testing.expect(problemFrom("") == null);
}

test "download lines: formats, progress, finishing and the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = parseLine(a, "[tape-formats] {\"duration\": 209, \"formats\": [{\"format_id\": \"399\", \"filesize\": 44288733, \"filesize_approx\": 44288731, \"tbr\": 1693.2}, {\"format_id\": \"251\", \"filesize\": null, \"filesize_approx\": 3784032}]}").formats;
    try testing.expectEqualStrings("251", f.ids[1]);
    try testing.expectEqual(@as(?u64, 44_288_733), f.sizes[0]);
    try testing.expectEqual(@as(?u64, 3_784_032), f.sizes[1]);
    // Seen for real: an HLS stream with no size. yt-dlp's plain list would have been
    // `[33220819]` for two formats; per-format records keep each size with its format, and the
    // missing one is the bitrate times the length.
    const hls = parseLine(a, "[tape-formats] {\"duration\": 2109, \"formats\": [{\"format_id\": \"616\", \"tbr\": 5036.926}, {\"format_id\": \"251\", \"filesize\": 33220819, \"filesize_approx\": 33220720, \"tbr\": 126.015}]}").formats;
    try testing.expect(hls.sizes[0].? > 1_320_000_000 and hls.sizes[0].? < 1_340_000_000);
    try testing.expectEqual(@as(?u64, 33_220_819), hls.sizes[1]);
    const nothing = parseLine(a, "[tape-formats] {\"duration\": null, \"formats\": [{\"format_id\": \"616\"}]}").formats;
    try testing.expectEqual(@as(?u64, null), nothing.sizes[0]);
    // One combined format has no requested_formats: yt-dlp prints NA. The download has begun.
    try testing.expect(parseLine(a, "[tape-formats] {\"duration\": 209, \"formats\": NA}") == .begun);
    const p = parseLine(a, "[tape-progress] 399 downloading 1024 44288733 NA").progress;
    try testing.expectEqualStrings("399", p.format);
    try testing.expectEqual(@as(u64, 1024), p.done);
    try testing.expectEqual(@as(?u64, 44_288_733), p.total);
    try testing.expect(!p.finished);
    const q = parseLine(a, "[tape-progress] 18 downloading 5000 NA 90000.5\r").progress;
    try testing.expectEqual(@as(?u64, 90000), q.total);
    try testing.expect(parseLine(a, "[tape-progress] 251 finished 3784034 3784034 NA").progress.finished);
    try testing.expectEqualStrings("Merger", parseLine(a, "[tape-post] Merger started").post);
    try testing.expectEqualStrings(
        "/v/Harbour Records/Paper Boats \u{ff5c} x [Mq7_Tz2-Lw4].mkv",
        parseLine(a, "[tape-file] \"/v/Harbour Records/Paper Boats \\uff5c x [Mq7_Tz2-Lw4].mkv\"").file,
    );
    for ([_][]const u8{ "", "[tape-progress]", "[tape-progress] 399", "[tape-file] not json", "[download] 5%" }) |bad| {
        try testing.expect(parseLine(a, bad) == .other);
    }
}

test "the arguments spell everything out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tools: config.Tools = .{ .ytdlp = try sys.Path.from("/x/yt-dlp"), .node = try sys.Path.from("/n/node") };
    const args = try downloadArgs(arena.allocator(), &tools, "Mq7_Tz2-Lw4".*, "/home/a/Videos/tape", 3_000_000);
    var joined: std.ArrayList(u8) = .empty;
    for (args.slice()) |arg| {
        try joined.appendSlice(arena.allocator(), std.mem.span(arg));
        try joined.append(arena.allocator(), '|');
    }
    const all = joined.items;
    for ([_][]const u8{
        "/x/yt-dlp|--ignore-config|--no-playlist|",
        "|--js-runtimes|node:/n/node|",
        "|-f|bv*[height<=1080]+ba/b[height<=1080]|",
        "|--limit-rate|3000000|",
        "|--sponsorblock-mark|all|",
        "|-P|/home/a/Videos/tape|",
        "|-o|%(channel,uploader|Unknown)s/%(title).150B [%(id)s].%(ext)s|",
        "|--|https://www.youtube.com/watch?v=Mq7_Tz2-Lw4|",
    }) |want| if (std.mem.find(u8, all, want) == null) {
        std.debug.print("missing {s} in {s}\n", .{ want, all });
        return error.TestUnexpectedResult;
    };
    // Nothing that would cut SponsorBlock segments out.
    try testing.expect(std.mem.find(u8, all, "sponsorblock-remove") == null);
    // Full speed: no limit at all.
    const full = try downloadArgs(arena.allocator(), &tools, "Mq7_Tz2-Lw4".*, "/v", null);
    for (full.slice()) |arg| try testing.expect(!std.mem.eql(u8, std.mem.span(arg), "--limit-rate"));
    const none: config.Tools = .{ .ytdlp = try sys.Path.from("/x/yt-dlp"), .node = null };
    const d = try detailsArgs(arena.allocator(), &none, "Mq7_Tz2-Lw4".*);
    for (d.slice()) |arg| try testing.expect(!std.mem.eql(u8, std.mem.span(arg), "--js-runtimes"));
}

test "how yt-dlp was installed, from where it really is" {
    try testing.expectEqual(Installed.uv, installedBy("/home/a/.local/share/uv/tools/yt-dlp/bin/yt-dlp"));
    try testing.expectEqual(Installed.pipx, installedBy("/home/a/.local/share/pipx/venvs/yt-dlp/bin/yt-dlp"));
    try testing.expectEqual(Installed.system, installedBy("/usr/bin/yt-dlp"));
    try testing.expectEqual(Installed.own, installedBy("/home/a/bin/yt-dlp"));
}

test "output keeps its tail, however it comes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var into: std.ArrayList(u8) = .empty;
    try keepTail(&into, a, "abc", 5);
    try keepTail(&into, a, "def", 5);
    try testing.expectEqualStrings("bcdef", into.items);
    try keepTail(&into, a, "0123456789", 5);
    try testing.expectEqualStrings("56789", into.items);
    try keepTail(&into, a, "x", 5);
    try testing.expectEqualStrings("6789x", into.items);
}

test "a run keeps stdout and stderr apart, and its tails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    // 40 KB of noise, then the words that matter: only the last 16 KB is kept.
    const ran = try run(arena.allocator(), &.{ "/bin/sh", "-c", "head -c 40000 /dev/zero | tr '\\0' x >&2; echo >&2; echo 'ERROR: the end' >&2; echo 2026.11.23" }, 10 * std.time.ns_per_s, fds[0]);
    try testing.expect(ran.exit.success());
    try testing.expectEqualStrings("2026.11.23\n", ran.stdout);
    try testing.expectEqual(@as(usize, 16 * 1024), ran.stderr.len);
    try testing.expectEqualStrings("the end", lastLine(ran.stderr).?);
}

test "a failed update says why in its last words" {
    try testing.expectEqualStrings("network unreachable", lastLine("Resolving…\nerror: network unreachable\n\n").?);
    try testing.expectEqualStrings("You installed yt-dlp with pip", lastLine("ERROR: You installed yt-dlp with pip").?);
    try testing.expect(lastLine(" \n\n") == null);
    // Cut to 200 bytes, never inside a character.
    var long: [300]u8 = undefined;
    for (0..150) |i| long[i * 2 ..][0..2].* = "é".*;
    const cut = lastLine(&long).?;
    try testing.expectEqual(@as(usize, 200), cut.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}
