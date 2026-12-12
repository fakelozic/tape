//! tape's commands. Step 1 has no window yet: everything the window will do is here first, as
//! commands, so it can be tried and tested from a terminal.

const std = @import("std");
const env = @import("env.zig");
const version = @import("build_options").version;
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const log = @import("zui").os.log;
const config = @import("config.zig");
const links_mod = @import("links.zig");
const library = @import("library.zig");
const youtube = @import("youtube.zig");
const ytdlp = @import("ytdlp.zig");
const progress = @import("progress.zig");
const text = @import("text.zig");
const order = @import("order.zig");
const model = @import("model.zig");
const linux = std.os.linux;

const Library = library.Library;
const Video = library.Video;

pub const usage =
    \\tape: YouTube videos to watch later, downloaded, without a browser.
    \\
    \\Usage:
    \\  tape                  the list (same as tape list)
    \\  tape window           the list in a window, with the player (what the
    \\                        desktop's tape icon opens)
    \\  tape list             the list: To watch, then Watched, with numbers
    \\  tape add LINK...      add YouTube links to the list (what pasting will do)
    \\  tape download N       download video N, with progress and time left;
    \\                        Ctrl-C stops it, and running it again carries on.
    \\                        --half or --full for this download only
    \\  tape speed [full|half] downloads at full speed, or half the connection,
    \\                        to leave room for everything else (shown if no word)
    \\  tape group [none|channel|date]
    \\                        group the list by channel, or by the day each video
    \\                        was added (shown if no word). Newest is always first
    \\  tape watched N        move N to Watched; its file is deleted 14 days later
    \\  tape unwatched N      move N back to To watch
    \\  tape path N           print where N's file is (to play it: mpv "$(tape path N)")
    \\  tape fetch            ask YouTube again for details that are missing
    \\  tape clean            delete what the 14-day rule says is due, and say what's next
    \\  tape --help, --version
    \\
    \\N is the number in tape list, or a link or video id.
    \\Links live in ~/.config/tape/links.jsonc (edit it freely: comments are fine).
    \\Downloads go to ~/Videos/tape: at most 1080p, sponsor segments marked as
    \\chapters (nothing is cut).
    \\
;

pub const Command = union(enum) {
    list: struct { fetch: bool = true },
    add: []const []const u8,
    download: struct { which: []const u8, speed: ?library.Speed = null },
    speed: ?library.Speed,
    group: ?order.Group,
    watched: []const u8,
    unwatched: []const u8,
    path: []const u8,
    fetch,
    clean,
    help,
    version,
};

pub fn parse(args: []const []const u8) why.Error!Command {
    if (args.len == 0) return .{ .list = .{} };
    const name = args[0];
    const rest = args[1..];
    if (eql(name, "--help") or eql(name, "-h") or eql(name, "help")) return .help;
    if (eql(name, "--version") or eql(name, "-V")) return .version;
    if (eql(name, "list") or eql(name, "ls")) {
        if (rest.len == 0) return .{ .list = .{} };
        if (rest.len == 1 and eql(rest[0], "--no-fetch")) return .{ .list = .{ .fetch = false } };
        return why.fail(.usage, "tape list takes no arguments except --no-fetch", .{});
    }
    if (eql(name, "add")) {
        if (rest.len == 0) return why.fail(.usage, "Give a link: tape add https://youtu.be/…", .{});
        return .{ .add = rest };
    }
    if (eql(name, "download")) {
        var which: ?[]const u8 = null;
        var speed: ?library.Speed = null;
        for (rest) |arg| {
            if (eql(arg, "--half")) {
                speed = .half;
            } else if (eql(arg, "--full")) {
                speed = .full;
            } else if (which == null) {
                which = arg;
            } else return why.fail(.usage, "Download one video at a time: tape download N", .{});
        }
        return .{ .download = .{ .which = which orelse return why.fail(.usage, "Say which video: tape download N (N from tape list)", .{}), .speed = speed } };
    }
    if (eql(name, "speed")) {
        if (rest.len == 0) return .{ .speed = null };
        if (rest.len == 1 and eql(rest[0], "full")) return .{ .speed = .full };
        if (rest.len == 1 and eql(rest[0], "half")) return .{ .speed = .half };
        return why.fail(.usage, "tape speed full, or tape speed half", .{});
    }
    if (eql(name, "group")) {
        if (rest.len == 0) return .{ .group = null };
        if (rest.len == 1) if (order.Group.parse(rest[0])) |g| return .{ .group = g };
        return why.fail(.usage, "tape group none, tape group channel, or tape group date", .{});
    }
    if (eql(name, "fetch")) return if (rest.len == 0) .fetch else why.fail(.usage, "tape fetch takes no arguments", .{});
    if (eql(name, "clean")) return if (rest.len == 0) .clean else why.fail(.usage, "tape clean takes no arguments", .{});
    inline for (.{ "watched", "unwatched", "path" }) |one| {
        if (eql(name, one)) {
            if (rest.len != 1) return why.fail(.usage, "Say which video: tape " ++ one ++ " N (N from tape list)", .{});
            return @unionInit(Command, one, rest[0]);
        }
    }
    // `tape 3` would be a natural guess; say what it could mean.
    return why.fail(.usage, "Unknown command \"{s}\". Try tape --help", .{name[0..@min(name.len, 60)]});
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Exit codes.
pub const interrupted: u8 = 130;

/// What every command works with.
const Ctx = struct {
    arena: std.mem.Allocator,
    paths: config.Paths,
    /// Becomes readable when Ctrl-C (or SIGTERM, SIGHUP) arrives.
    stop: sys.fd_t,
    out: std.Io.Writer.Allocating,
    tty: bool,
    err_tty: bool,
    color: bool,
    cols: usize,
    now: i64,

    fn w(self: *Ctx) *std.Io.Writer {
        return &self.out.writer;
    }

    /// Sends what was written so far to stdout. A closed stdout (`tape list | head`) is fine.
    fn flush(self: *Ctx) void {
        sys.writeAll(1, self.out.written()) catch {};
        self.out.clearRetainingCapacity();
    }

    fn style(self: *Ctx, which: Style) void {
        if (!self.color) return;
        self.w().writeAll(which.code()) catch {};
    }
};

const Style = enum {
    reset,
    bold,
    dim,
    accent,
    warn,

    fn code(self: Style) []const u8 {
        return switch (self) {
            .reset => "\x1b[0m",
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            // The green of the mpv controls, #8fb26a.
            .accent => "\x1b[38;2;143;178;106m",
            .warn => "\x1b[38;2;214;140;110m",
        };
    }
};

fn terminalColumns(fd: sys.fd_t) ?usize {
    var ws: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))) != .SUCCESS) return null;
    return if (ws.col >= 20) ws.col else null;
}

pub fn run(arena: std.mem.Allocator, command: Command, stop: sys.fd_t) why.Error!u8 {
    switch (command) {
        .help => {
            sys.writeAll(1, usage) catch {};
            return 0;
        },
        .version => {
            sys.writeAll(1, "tape " ++ version ++ "\n") catch {};
            return 0;
        },
        else => {},
    }
    const tty = sys.isTerminal(1);
    const no_color = env.get("NO_COLOR") != null or eql(env.get("TERM") orelse "", "dumb");
    var ctx: Ctx = .{
        .arena = arena,
        .paths = try config.Paths.fromEnv(),
        .stop = stop,
        .out = .init(arena),
        .tty = tty,
        .err_tty = sys.isTerminal(2),
        .color = tty and !no_color,
        .cols = terminalColumns(1) orelse 100,
        .now = library.clock(),
    };
    defer ctx.flush();
    return switch (command) {
        .list => |l| list(&ctx, l.fetch),
        .add => |urls| add(&ctx, urls),
        .download => |d| download(&ctx, d.which, d.speed),
        .speed => |speed| setSpeed(&ctx, speed),
        .group => |group| setGroup(&ctx, group),
        .watched => |which| setWatched(&ctx, which, true),
        .unwatched => |which| setWatched(&ctx, which, false),
        .path => |which| path(&ctx, which),
        .fetch => fetch(&ctx),
        .clean => clean(&ctx),
        .help, .version => unreachable,
    };
}

const View = model.View;
const Row = model.Row;

/// Loads everything and applies the rules (see model.refresh), saying on stderr what went wrong
/// on the way.
fn refresh(ctx: *Ctx) why.Error!View {
    const view = try model.refresh(ctx.arena, &ctx.paths, ctx.now);
    for (view.warnings) |w| warnLine(ctx, "{s}", .{w});
    return view;
}

fn makeView(ctx: *Ctx, loaded: links_mod.Loaded, lib: Library, cleaned: []const library.Due) why.Error!View {
    return model.makeView(ctx.arena, loaded, lib, cleaned);
}

fn oom() why.Error {
    return why.fail(.state, "out of memory", .{});
}

/// A line on stderr, now (not buffered with stdout).
fn warnLine(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
    _ = ctx;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "tape: " ++ fmt ++ "\n", args) catch return;
    sys.writeAll(2, line) catch {};
}

/// Which row `which` means: a number from the list, or a link or id in it.
fn resolve(view: *const View, which: []const u8) why.Error!*const Row {
    if (std.fmt.parseInt(usize, which, 10)) |n| {
        if (n == 0 or n > view.rows.len) {
            if (view.rows.len == 0) return why.fail(.usage, "The list is empty. Add a link first: tape add LINK", .{});
            return why.fail(.usage, "There is no video {d}; tape list shows 1 to {d}.", .{ n, view.rows.len });
        }
        return &view.rows[n - 1];
    } else |_| {}
    const id = switch (youtube.classify(which)) {
        .video => |id| id,
        .problem => |p| return why.fail(.usage, "\"{s}\" isn't a number from tape list or a video: {s}", .{ which[0..@min(which.len, 80)], p.text() }),
    };
    for (view.rows) |*r| if (std.mem.eql(u8, &r.id, &id)) return r;
    return why.fail(.usage, "That video isn't in the list. Add it first: tape add {s}", .{&id});
}

fn numberOf(view: *const View, row: *const Row) usize {
    return (@intFromPtr(row) - @intFromPtr(view.rows.ptr)) / @sizeOf(Row) + 1;
}

/// `id`'s number in `view` (as tape list shows it), if it is listed.
fn numberOfId(view: *const View, id: youtube.Id) ?usize {
    for (view.rows, 1..) |r, i| if (std.mem.eql(u8, &r.id, &id)) return i;
    return null;
}

/// Columns for the list's numbers: two at least, more for a long list (1000 and up).
fn numberWidth(rows: usize) usize {
    var digits: usize = 1;
    var n = rows;
    while (n >= 10) : (n /= 10) digits += 1;
    return @max(digits, 2);
}

// ---------------------------------------------------------------------------------------------
// Details from YouTube.

const Sink = struct {
    results: []?ytdlp.Fetched,
    done: usize = 0,
    total: usize,
    show: bool,

    pub fn got(self: *Sink, index: usize, fetched: ytdlp.Fetched) void {
        self.results[index] = fetched;
        self.done += 1;
        if (self.show) self.status();
    }

    fn status(self: *const Sink) void {
        var buf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "\r\x1b[KGetting details from YouTube: {d} of {d}…", .{ self.done, self.total }) catch return;
        sys.writeAll(2, line) catch {};
    }
};

/// Asks YouTube for the details of `ids`, then records them. False if Ctrl-C stopped it.
fn getDetails(ctx: *Ctx, view: *View, ids: []const youtube.Id) why.Error!bool {
    return (try getDetailsCounted(ctx, view, ids)).complete;
}

const Asked = struct { complete: bool, answered: []const ?ytdlp.Fetched };

/// `getDetails`, saying which came back (null where Ctrl-C stopped it first).
fn getDetailsCounted(ctx: *Ctx, view: *View, ids: []const youtube.Id) why.Error!Asked {
    if (ids.len == 0) return .{ .complete = true, .answered = &.{} };
    const tools = try config.Tools.find(ctx.paths.home.slice());
    if (tools.node == null) log.warn("tools.no_node", "no Node found; yt-dlp may get fewer formats");
    const results = ctx.arena.alloc(?ytdlp.Fetched, ids.len) catch return oom();
    @memset(results, null);
    var sink: Sink = .{ .results = results, .total = ids.len, .show = ctx.err_tty };
    if (sink.show) sink.status();
    var stopped = false;
    ytdlp.fetchDetails(ctx.arena, &tools, ids, ctx.stop, &sink) catch |err| switch (err) {
        error.Interrupted => stopped = true,
        error.NotStarted => return why.fail(.tool, "{s} can't be started: {s}", .{ tools.ytdlp.slice(), @tagName(sys.last) }),
        error.OutOfMemory => return oom(),
        else => return why.fail(.tool, "{s}", .{sys.describe(err)}),
    };
    if (sink.show) sys.writeAll(2, "\r\x1b[K") catch {};

    // Record them on the newest records: a download may have finished meanwhile.
    const lib = try model.recordDetails(ctx.arena, &ctx.paths, ids, results);
    view.* = try makeView(ctx, view.links, lib, view.cleaned);
    return .{ .complete = !stopped, .answered = results };
}

fn missingDetails(ctx: *Ctx, view: *const View, force: bool) []youtube.Id {
    return model.missingDetails(ctx.arena, view, ctx.now, force);
}

// ---------------------------------------------------------------------------------------------
// tape list

fn list(ctx: *Ctx, fetch_missing: bool) why.Error!u8 {
    var view = try refresh(ctx);
    var stopped = false;
    if (fetch_missing) {
        const ids = missingDetails(ctx, &view, false);
        stopped = !(getDetails(ctx, &view, ids) catch |err| blk: {
            // Without yt-dlp the list still shows what is known.
            if (err != error.Tool) return err;
            warnLine(ctx, "{f}", .{&why.Why.last});
            break :blk true;
        });
    }
    try printList(ctx, &view);
    if (stopped) {
        warnLine(ctx, "Stopped before all details came. Run tape list again for the rest.", .{});
        return interrupted;
    }
    return 0;
}

fn printList(ctx: *Ctx, view: *const View) why.Error!void {
    const w = ctx.w();
    var buf: [128]u8 = undefined;
    printCleaned(ctx, view);
    if (view.links.links.entries.len == 0) {
        w.print("No videos yet. Add one with: tape add LINK\nor put links in {s}\n", .{ctx.paths.links.slice()}) catch {};
        return;
    }
    var downloading_buf: [11]u8 = undefined;
    const busy = library.downloading(ctx.paths.state.slice(), &downloading_buf);

    // Columns: number, title, channel, length, size, state. The title takes what is left.
    const num_w: usize = numberWidth(view.rows.len);
    const chan_w: usize = if (ctx.cols >= 110) 18 else if (ctx.cols >= 80) 14 else 0;
    // "1:02:05" plus the gap after the channel.
    const len_w: usize = 8;
    const size_w: usize = 8;
    const state_w: usize = if (ctx.cols >= 90) 24 else 14;
    const fixed = 1 + num_w + 2 + (if (chan_w > 0) chan_w + 2 else 0) + len_w + 1 + size_w + 2 + state_w;
    const title_w = if (ctx.cols > fixed + 12) ctx.cols - fixed else 12;

    const offset = order.utcOffset(ctx.now);
    for (0..2) |section| {
        const first = if (section == 0) 0 else view.to_watch;
        const last = if (section == 0) view.to_watch else view.rows.len;
        if (section == 1 and first == last) break;
        if (section == 1) w.writeAll("\n") catch {};
        ctx.style(.bold);
        w.writeAll(if (section == 0) "To watch" else "Watched") catch {};
        ctx.style(.reset);
        w.writeAll("\n") catch {};
        if (section == 0 and first == last) {
            ctx.style(.dim);
            w.writeAll("  Nothing left. Add more with tape add LINK\n") catch {};
            ctx.style(.reset);
        }
        var previous: ?order.Heading = null;
        for (view.rows[first..last], first..) |*row, i| {
            const v = view.video(row);
            if (order.heading(row.item, view.lib.group, ctx.now, offset)) |h| {
                if (previous == null or !h.eql(previous.?)) {
                    w.writeAll("  ") catch {};
                    ctx.style(.accent);
                    _ = text.fit(w, h.words(), title_w + num_w) catch 0;
                    ctx.style(.reset);
                    w.writeAll("\n") catch {};
                }
                previous = h;
            }
            const n = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch "";
            w.writeAll(" ") catch {};
            text.column(w, n, num_w, .right) catch {};
            w.writeAll("  ") catch {};
            var short_buf: [32]u8 = undefined;
            const title = if (v.title.len > 0) v.title else std.fmt.bufPrint(&short_buf, "youtu.be/{s}", .{&row.id}) catch row.entry.?.url;
            if (!v.hasDetails()) ctx.style(.dim);
            text.column(w, title, title_w, .left) catch {};
            if (!v.hasDetails()) ctx.style(.reset);
            if (chan_w > 0) {
                w.writeAll("  ") catch {};
                ctx.style(.dim);
                text.column(w, v.channel, chan_w, .left) catch {};
                ctx.style(.reset);
            }
            const length = if (v.duration) |d| progress.clock(&buf, d) else "";
            text.column(w, length, len_w, .right) catch {};
            w.writeAll(" ") catch {};
            var size_buf: [24]u8 = undefined;
            const size_text: []const u8 = if (v.size) |s| blk: {
                const plain = progress.size(&size_buf, s);
                break :blk if (v.file == null) std.fmt.bufPrint(&buf, "~{s}", .{plain}) catch plain else plain;
            } else "";
            text.column(w, size_text, size_w, .right) catch {};
            w.writeAll("  ") catch {};
            printState(ctx, v, busy, section == 1, state_w);
            w.writeAll("\n") catch {};
            if (row.entry.?.note.len > 0) {
                w.writeAll(" ") catch {};
                w.splatByteAll(' ', num_w + 2) catch {};
                ctx.style(.dim);
                _ = text.fit(w, row.entry.?.note, title_w) catch 0;
                ctx.style(.reset);
                w.writeAll("\n") catch {};
            }
        }
        if (section == 0) printProblems(ctx, view);
    }
}

fn printState(ctx: *Ctx, v: *const Video, busy: ?[]const u8, watched: bool, cols: usize) void {
    const w = ctx.w();
    var buf: [96]u8 = undefined;
    if (busy) |id| if (std.mem.eql(u8, id, v.id)) {
        ctx.style(.accent);
        text.column(w, "downloading…", cols, .left) catch {};
        ctx.style(.reset);
        return;
    };
    if (watched) {
        ctx.style(.dim);
        const words: []const u8 = if (v.file != null) blk: {
            const left = (v.fileDeadline() orelse ctx.now) -| ctx.now;
            const days = @max(@divFloor(left +| (library.day_seconds - 1), library.day_seconds), 0);
            // Narrow terminals get the short form, so the number isn't cut off.
            const short = cols < 20;
            if (days <= 1) break :blk if (short) "file: 1 day" else "file goes in a day";
            break :blk (if (short) std.fmt.bufPrint(&buf, "file: {d} days", .{days}) else std.fmt.bufPrint(&buf, "file goes in {d} days", .{days})) catch "";
        } else if (v.deleted != null) "file deleted" else "";
        text.column(w, words, cols, .left) catch {};
        ctx.style(.reset);
        return;
    }
    if (v.file != null) {
        ctx.style(.accent);
        text.column(w, "downloaded", cols, .left) catch {};
        ctx.style(.reset);
        return;
    }
    if (v.problem) |p| {
        ctx.style(.warn);
        _ = text.fit(w, p, cols + 40) catch 0;
        ctx.style(.reset);
        return;
    }
    if (v.live) {
        ctx.style(.warn);
        text.column(w, if (cols < 23) "live: wait" else "live: wait till it ends", cols, .left) catch {};
        ctx.style(.reset);
        return;
    }
    if (v.partial) |f| {
        const words = if (f < 0.01) "stopped near the start" else std.fmt.bufPrint(&buf, "stopped at {d}%", .{@as(u32, @intFromFloat(@floor(f * 100)))}) catch "";
        text.column(w, words, cols, .left) catch {};
        return;
    }
    if (!v.hasDetails()) {
        ctx.style(.dim);
        text.column(w, "details not in yet", cols, .left) catch {};
        ctx.style(.reset);
    }
}

/// Entries that name no usable video, by line, so the person can fix the file.
fn printProblems(ctx: *Ctx, view: *const View) void {
    const w = ctx.w();
    var any = false;
    for (view.links.links.entries) |e| {
        const problem = e.problem orelse continue;
        if (!any) w.writeAll("\n") catch {};
        any = true;
        ctx.style(.warn);
        w.print("  line {d}: ", .{e.line}) catch {};
        _ = text.fit(w, problem, 60) catch 0;
        ctx.style(.reset);
        if (e.url.len > 0) {
            ctx.style(.dim);
            w.writeAll("  ") catch {};
            _ = text.fit(w, e.url, 60) catch 0;
            ctx.style(.reset);
        }
        w.writeAll("\n") catch {};
    }
    if (any) {
        ctx.style(.dim);
        w.print("  (in {s})\n", .{ctx.paths.links.slice()}) catch {};
        ctx.style(.reset);
    }
}

fn printCleaned(ctx: *Ctx, view: *const View) void {
    if (view.cleaned.len == 0) return;
    var watched: usize = 0;
    var removed: usize = 0;
    for (view.cleaned) |d| if (d.reason == .watched) {
        watched += 1;
    } else {
        removed += 1;
    };
    ctx.style(.dim);
    if (watched > 0) ctx.w().print("Deleted the files of {d} video{s} watched 14 days ago.\n", .{ watched, plural(watched) }) catch {};
    if (removed > 0) ctx.w().print("Deleted the files of {d} video{s} removed from the list 14 days ago.\n", .{ removed, plural(removed) }) catch {};
    ctx.style(.reset);
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

// ---------------------------------------------------------------------------------------------
// tape add

fn add(ctx: *Ctx, urls: []const []const u8) why.Error!u8 {
    const results = ctx.arena.alloc(links_mod.Added, urls.len) catch return oom();
    {
        // Two adds at once would each read the file and the second write would drop the first's
        // link. The state lock makes them take turns (held only while the file is changed).
        const lock = try library.lockState(ctx.paths.state.slice());
        defer sys.close(lock);
        try links_mod.add(ctx.arena, ctx.paths.links.slice(), urls, results);
    }
    var view = try refresh(ctx);
    var new: std.ArrayList(youtube.Id) = .empty;
    var refused = false;
    for (urls, results) |url, r| switch (r) {
        .added => |id| new.append(ctx.arena, id) catch {},
        .already => |a| ctx.w().print("Already in the list (line {d} of the links file): {s}\n", .{ a.line, &a.id }) catch {},
        .refused => |p| {
            refused = true;
            ctx.w().writeAll("Not added: ") catch {};
            _ = text.fit(ctx.w(), url, 80) catch 0;
            ctx.w().print(" is {s}.\n", .{p.text()}) catch {};
        },
    };
    if (new.items.len > 0) {
        ctx.flush();
        const complete = getDetails(ctx, &view, new.items) catch |err| blk: {
            if (err != error.Tool) return err;
            warnLine(ctx, "{f}", .{&why.Why.last});
            break :blk true;
        };
        for (new.items) |id| {
            const v = view.lib.find(&id) orelse continue;
            const row = for (view.rows) |*r| {
                if (std.mem.eql(u8, &r.id, &id)) break r;
            } else null;
            ctx.w().print("Added {d}: ", .{if (row) |r| numberOf(&view, r) else 0}) catch {};
            if (v.hasDetails()) {
                _ = text.fit(ctx.w(), v.title, 70) catch 0;
                var buf: [16]u8 = undefined;
                if (v.duration) |d| ctx.w().print(" ({s})", .{progress.clock(&buf, d)}) catch {};
            } else {
                ctx.w().writeAll(&id) catch {};
                if (v.problem) |p| {
                    ctx.w().writeAll(" (") catch {};
                    _ = text.fit(ctx.w(), p, 80) catch 0;
                    ctx.w().writeAll(")") catch {};
                }
            }
            ctx.w().writeAll("\n") catch {};
        }
        if (!complete) return interrupted;
    }
    return if (refused) 1 else 0;
}

// ---------------------------------------------------------------------------------------------
// tape download

const Progress = struct {
    ctx: *Ctx,
    started: u64,
    /// When the first progress came, for holding back the time left until the speed settles.
    first: ?u64 = null,
    /// For pipes and logs: a line at every tenth, not a bar.
    last_tenth: i32 = -1,

    pub fn roomFor(self: *Progress, bytes: u64) bool {
        return fitsOnDisk(self.ctx, bytes);
    }

    pub fn show(self: *Progress, report: ytdlp.Report) void {
        const parts = report.parts;
        const fraction = parts.fraction() orelse 0;
        const now = sys.monoNs();
        if (self.first == null) self.first = now;
        const settled = now - self.first.? >= settle_ns;
        if (!self.ctx.tty) {
            const tenth: i32 = @intFromFloat(@floor(fraction * 10));
            if (tenth == self.last_tenth and report.finishing == null) return;
            if (report.finishing != null and self.last_tenth == 11) return;
            self.last_tenth = if (report.finishing != null) 11 else tenth;
        }
        var line_buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line_buf);
        const color = self.ctx.color;
        if (self.ctx.tty) w.writeAll("\r\x1b[K") catch {};
        const percent: u32 = @intFromFloat(@floor(fraction * 100));
        w.print("  {d:>3}%  ", .{percent}) catch {};
        // The bar: 24 cells, each in eighths for a smooth edge.
        const cells = 24;
        const eighths: usize = @intFromFloat(@floor(fraction * cells * 8));
        if (color) w.writeAll(Style.accent.code()) catch {};
        for (0..cells) |i| {
            const filled = @min(@as(usize, 8), eighths -| i * 8);
            w.writeAll(switch (filled) {
                8 => "█",
                0 => "",
                else => ([_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" })[filled],
            }) catch {};
            if (filled == 0) {
                if (color) w.writeAll("\x1b[2m") catch {};
                w.writeAll("·") catch {};
                if (color) w.writeAll("\x1b[22m") catch {};
            }
        }
        if (color) w.writeAll(Style.reset.code()) catch {};
        var a: [24]u8 = undefined;
        var b: [24]u8 = undefined;
        if (parts.totalBytes() == 0) {
            w.print("  {s} so far", .{progress.size(&a, parts.doneBytes())}) catch {};
        } else w.print("  {s} of {s}", .{ progress.size(&a, parts.doneBytes()), progress.size(&b, parts.totalBytes()) }) catch {};
        if (report.finishing) |stage| {
            w.print("  finishing ({s})…", .{finishingWords(stage)}) catch {};
        } else if (report.speed) |s| {
            w.print("  {s}/s", .{progress.size(&a, @intFromFloat(s))}) catch {};
            if (!settled or parts.totalBytes() == 0) {
                // The first seconds are a slow ramp-up: a time left from them is wildly long.
            } else if (progress.secondsLeft(parts.totalBytes() -| parts.doneBytes(), s)) |left| {
                w.print("  {s} left", .{progress.clock(&b, left)}) catch {};
            }
        }
        if (!self.ctx.tty) w.writeAll("\n") catch {};
        sys.writeAll(1, w.buffered()) catch {};
    }
};

/// How long the speed has to settle before a time left is shown.
const settle_ns = 3 * std.time.ns_per_s;

fn finishingWords(stage: []const u8) []const u8 {
    // yt-dlp's post-processor names (Merger, Metadata, EmbedThumbnail, FFmpegEmbedSubtitle,
    // SponsorBlock, ModifyChapters, MoveFiles) change between versions; match loosely.
    const words = [_]struct { []const u8, []const u8 }{
        .{ "Merge", "joining picture and sound" },
        .{ "Thumbnail", "adding the thumbnail" },
        .{ "Subtitle", "adding subtitles" },
        .{ "SponsorBlock", "marking sponsor chapters" },
        .{ "Chapters", "marking sponsor chapters" },
        .{ "Metadata", "adding chapters and details" },
        .{ "Move", "moving into place" },
    };
    for (words) |pair| if (std.mem.find(u8, stage, pair[0]) != null) return pair[1];
    return "tidying up";
}

fn freeBytes(folder: []const u8) ?u64 {
    return model.freeBytes(folder);
}

fn spaceNeeded(size: u64) u64 {
    return model.spaceNeeded(size);
}

fn fitsOnDisk(ctx: *Ctx, size: u64) bool {
    return model.fitsOnDisk(ctx.paths.videos.slice(), size);
}

fn noRoom(ctx: *Ctx, size: u64) why.Error {
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    const free = freeBytes(ctx.paths.videos.slice()) orelse 0;
    return why.fail(.refused, "not enough space in {s}: {s} free, about {s} needed", .{ ctx.paths.videos.slice(), progress.size(&a, free), progress.size(&b, spaceNeeded(size)) });
}

fn download(ctx: *Ctx, which: []const u8, speed_once: ?library.Speed) why.Error!u8 {
    var view = try refresh(ctx);
    const row = try resolve(&view, which);
    var n = numberOf(&view, row);
    const id = row.id;
    var video = view.lib.find(&id).?;
    if (video.file) |f| {
        ctx.w().print("Already downloaded: {s}\n", .{f}) catch {};
        return 0;
    }
    // Details first: the title to show, the size to check the disk for, and whether it can be had.
    if (video.needsDetails(ctx.now) or video.problem != null) {
        if (!try getDetails(ctx, &view, &.{id})) return interrupted;
        // A new view: the records changed (another tape may have removed it meanwhile), and the
        // list's order with them (grouped by channel, a channel just learnt).
        video = view.lib.find(&id) orelse return why.fail(.usage, "that video isn't in the list any more", .{});
        if (video.missing != null) return why.fail(.usage, "that video was removed from the list", .{});
        n = numberOfId(&view, id) orelse n;
    }
    if (video.problem) |p| {
        if (!video.transient) return why.fail(.refused, "YouTube says: {s}", .{p});
    }
    if (video.live) return why.fail(.refused, "it is live or hasn't started yet; download it after it ends", .{});

    const lock = try library.lockDownload(ctx.paths.state.slice(), id);
    defer sys.close(lock);
    sys.makePath(ctx.paths.videos.slice(), 0o755) catch |err|
        return why.fail(.download, "{s}: {s}", .{ ctx.paths.videos.slice(), sys.describe(err) });
    if (video.size) |size| if (!fitsOnDisk(ctx, size)) return noRoom(ctx, size);
    const tools = try config.Tools.find(ctx.paths.home.slice());
    const speed = speed_once orelse view.lib.speed;
    const limit = view.lib.limit(speed);

    ctx.style(.bold);
    _ = text.fit(ctx.w(), if (video.title.len > 0) video.title else &id, ctx.cols -| 2) catch 0;
    ctx.style(.reset);
    ctx.w().writeAll("\n") catch {};
    if (limit) |bytes| {
        var a: [24]u8 = undefined;
        ctx.style(.dim);
        ctx.w().print("  half speed: up to {s}/s\n", .{progress.size(&a, bytes)}) catch {};
        ctx.style(.reset);
    }
    ctx.flush();

    log.eventf("download.start", "{s} n={d} limit={?d}", .{ &id, n, limit });
    var view_progress: Progress = .{ .ctx = ctx, .started = sys.monoNs() };
    const outcome = ytdlp.download(ctx.arena, &tools, id, ctx.paths.videos.slice(), limit, ctx.stop, &view_progress) catch |err| switch (err) {
        error.NotStarted => return why.fail(.tool, "{s} can't be started: {s}", .{ tools.ytdlp.slice(), @tagName(sys.last) }),
        error.OutOfMemory => return oom(),
        else => return why.fail(.download, "{s}", .{sys.describe(err)}),
    };
    if (ctx.tty) sys.writeAll(1, "\r\x1b[K") catch {};
    const seconds = (sys.monoNs() - view_progress.started) / std.time.ns_per_s;

    // Record the result on the newest records.
    var buf: [24]u8 = undefined;
    var clock_buf: [16]u8 = undefined;
    switch (try model.recordDownload(ctx.arena, &ctx.paths, id, outcome, limit != null)) {
        .done => |size| {
            ctx.style(.accent);
            ctx.w().print("Downloaded {s} in {s}.", .{ progress.size(&buf, size), progress.clock(&clock_buf, seconds) }) catch {};
            ctx.style(.reset);
            ctx.w().print(" Play it with: mpv \"$(tape path {d})\"\n", .{n}) catch {};
            return 0;
        },
        .stopped => |f| {
            if (f == 0) {
                ctx.w().print("Stopped before the download began. Run tape download {d} to start it.\n", .{n}) catch {};
            } else if (f >= 0.999) {
                ctx.w().print("Stopped while finishing. Run tape download {d} again to finish it.\n", .{n}) catch {};
            } else if (f < 0.01) {
                ctx.w().print("Stopped just after it began. Run tape download {d} again to carry on from there.\n", .{n}) catch {};
            } else {
                const pct: u32 = @intFromFloat(@floor(f * 100));
                ctx.w().print("Stopped at {d}%. Run tape download {d} again to carry on from there.\n", .{ pct, n }) catch {};
            }
            return interrupted;
        },
        .failed => |text_| return why.fail(.download, "{s}", .{text_}),
        .no_room => |size| {
            if (ctx.tty) sys.writeAll(1, "\n") catch {};
            return noRoom(ctx, size);
        },
    }
}

// ---------------------------------------------------------------------------------------------
// tape watched / unwatched / path / fetch / clean

fn setWatched(ctx: *Ctx, which: []const u8, watched: bool) why.Error!u8 {
    var view = try refresh(ctx);
    const row = try resolve(&view, which);
    const lock = try library.lockState(ctx.paths.state.slice());
    defer sys.close(lock);
    const state_file = ctx.paths.stateFile();
    var lib = try Library.load(ctx.arena, state_file.slice());
    const v = lib.getOrAdd(row.id) catch return oom();
    const name = if (v.title.len > 0) v.title else &row.id;
    if (watched) {
        if (v.watched == null) v.watched = ctx.now;
        try lib.save(state_file.slice());
        ctx.w().writeAll("Moved to Watched: ") catch {};
        _ = text.fit(ctx.w(), name, 70) catch 0;
        if (v.file != null) {
            ctx.w().print("\nIts file is kept {d} days, then deleted.\n", .{library.keep_days}) catch {};
        } else ctx.w().writeAll("\n") catch {};
    } else {
        v.watched = null;
        const had_file = v.deleted == null;
        v.deleted = null;
        try lib.save(state_file.slice());
        view = try makeView(ctx, view.links, lib, &.{});
        const now_row = for (view.rows) |*r| {
            if (std.mem.eql(u8, &r.id, &row.id)) break r;
        } else null;
        ctx.w().writeAll("Back in To watch: ") catch {};
        _ = text.fit(ctx.w(), name, 70) catch 0;
        ctx.w().writeAll("\n") catch {};
        if (!had_file and v.file == null) if (now_row) |r|
            ctx.w().print("Its file was deleted; download it again with: tape download {d}\n", .{numberOf(&view, r)}) catch {};
    }
    return 0;
}

fn setSpeed(ctx: *Ctx, speed: ?library.Speed) why.Error!u8 {
    const lock = try library.lockState(ctx.paths.state.slice());
    defer sys.close(lock);
    const state_file = ctx.paths.stateFile();
    var lib = try Library.load(ctx.arena, state_file.slice());
    if (speed) |s| {
        lib.speed = s;
        try lib.save(state_file.slice());
    }
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    switch (lib.speed) {
        .full => ctx.w().writeAll("Downloads go at full speed.\n") catch {},
        .half => if (lib.line_speed) |line|
            ctx.w().print("Downloads go at half speed: up to {s}/s, half of the {s}/s tape measured.\n", .{ progress.size(&a, line / 2), progress.size(&b, line) }) catch {}
        else
            ctx.w().print("Downloads go at half speed: up to {s}/s until tape has measured the connection on a full-speed download.\n", .{progress.size(&a, library.half_guess)}) catch {},
    }
    return 0;
}

fn setGroup(ctx: *Ctx, group: ?order.Group) why.Error!u8 {
    const lock = try library.lockState(ctx.paths.state.slice());
    defer sys.close(lock);
    const state_file = ctx.paths.stateFile();
    var lib = try Library.load(ctx.arena, state_file.slice());
    if (group) |g| {
        lib.group = g;
        try lib.save(state_file.slice());
    }
    ctx.w().writeAll(switch (lib.group) {
        .none => "The list isn't grouped: newest first.\n",
        .channel => "The list is grouped by channel: newest first, in each channel too.\n",
        .date => "The list is grouped by the day each video was added: newest first.\n",
    }) catch {};
    return 0;
}

fn path(ctx: *Ctx, which: []const u8) why.Error!u8 {
    var view = try refresh(ctx);
    const row = try resolve(&view, which);
    const v = view.lib.find(&row.id).?;
    const file = v.file orelse return why.fail(.usage, "Video {d} isn't downloaded. Download it with: tape download {d}", .{ numberOf(&view, row), numberOf(&view, row) });
    ctx.w().print("{s}\n", .{file}) catch {};
    return 0;
}

fn fetch(ctx: *Ctx) why.Error!u8 {
    var view = try refresh(ctx);
    const ids = missingDetails(ctx, &view, true);
    if (ids.len == 0) {
        ctx.w().writeAll("Every video has its details already.\n") catch {};
        return 0;
    }
    const asked = try getDetailsCounted(ctx, &view, ids);
    // Only what came back counts: after Ctrl-C the rest wasn't asked about.
    var answered: usize = 0;
    var problems: usize = 0;
    for (ids, asked.answered) |id, got| {
        if (got == null) continue;
        answered += 1;
        if (view.lib.find(&id)) |v| problems += @intFromBool(v.problem != null);
    }
    if (asked.complete) {
        ctx.w().print("Asked about {d} video{s}: {d} fine, {d} with a problem (tape list shows which).\n", .{ ids.len, plural(ids.len), answered - problems, problems }) catch {};
        return 0;
    }
    ctx.w().print("Stopped after {d} of {d} video{s}: {d} fine, {d} with a problem. Run tape fetch again for the rest.\n", .{ answered, ids.len, plural(ids.len), answered - problems, problems }) catch {};
    return interrupted;
}

fn clean(ctx: *Ctx) why.Error!u8 {
    const view = try refresh(ctx);
    printCleaned(ctx, &view);
    if (view.cleaned.len == 0) ctx.w().writeAll("Nothing is due for deleting.\n") catch {};
    // What comes next, soonest first.
    var next: ?i64 = null;
    var count: usize = 0;
    for (view.lib.videos.items) |v| {
        // Only files wait (a removed video without one just leaves the bin).
        if (v.file == null) continue;
        const due = if (v.missing) |m| m +| library.keep_days * library.day_seconds else if (v.deleted == null) v.fileDeadline() orelse continue else continue;
        count += 1;
        next = if (next) |n| @min(n, due) else due;
    }
    if (next) |due| {
        const days = @max(@divFloor((due -| ctx.now) +| (library.day_seconds - 1), library.day_seconds), 0);
        ctx.w().print("{d} video{s} waiting; the next file goes in {d} day{s}.\n", .{ count, plural(count), days, plural(@intCast(days)) }) catch {};
    }
    return 0;
}

const testing = std.testing;

test "commands and their arguments" {
    try testing.expect((try parse(&.{})) == .list);
    try testing.expect(!(try parse(&.{ "list", "--no-fetch" })).list.fetch);
    try testing.expectEqualStrings("3", (try parse(&.{ "download", "3" })).download.which);
    const half = (try parse(&.{ "download", "--half", "3" })).download;
    try testing.expectEqualStrings("3", half.which);
    try testing.expectEqual(@as(?library.Speed, .half), half.speed);
    try testing.expectEqual(@as(?library.Speed, .full), (try parse(&.{ "speed", "full" })).speed);
    try testing.expectEqual(@as(?library.Speed, null), (try parse(&.{"speed"})).speed);
    try testing.expectError(error.Usage, parse(&.{ "speed", "fast" }));
    try testing.expectEqual(@as(?order.Group, .channel), (try parse(&.{ "group", "channel" })).group);
    try testing.expectEqual(@as(?order.Group, null), (try parse(&.{"group"})).group);
    try testing.expectError(error.Usage, parse(&.{ "group", "title" }));
    try testing.expectEqual(@as(usize, 2), (try parse(&.{ "add", "a", "b" })).add.len);
    try testing.expect((try parse(&.{"--help"})) == .help);
    try testing.expect((try parse(&.{"--version"})) == .version);
    try testing.expectError(error.Usage, parse(&.{"download"}));
    try testing.expectError(error.Usage, parse(&.{ "download", "1", "2" }));
    try testing.expectError(error.Usage, parse(&.{"add"}));
    try testing.expectError(error.Usage, parse(&.{"3"}));
    try testing.expectError(error.Usage, parse(&.{ "list", "x" }));
}

test "list numbers get the columns they need" {
    try testing.expectEqual(@as(usize, 2), numberWidth(0));
    try testing.expectEqual(@as(usize, 2), numberWidth(99));
    try testing.expectEqual(@as(usize, 3), numberWidth(100));
    try testing.expectEqual(@as(usize, 4), numberWidth(1000));
    try testing.expectEqual(@as(usize, 4), numberWidth(5000));
}

test "finishing stages read as words" {
    try testing.expectEqualStrings("joining picture and sound", finishingWords("Merger"));
    try testing.expectEqualStrings("adding chapters and details", finishingWords("Metadata"));
    try testing.expectEqualStrings("adding subtitles", finishingWords("FFmpegEmbedSubtitle"));
    try testing.expectEqualStrings("tidying up", finishingWords("SomethingNew"));
}
