//! `tape window`: the list in a window. The main thread draws and handles input; worker threads
//! ask YouTube for details, download (one video at a time, like the commands), and fetch
//! thumbnails, and tell the main thread through a queue that wakes its poll.
//!
//! The records are the same files the commands use, changed the same way (model.zig), so a
//! `tape add` in a terminal shows up here, and the other way round.

const std = @import("std");
const env = @import("../env.zig");
const zui = @import("zui");
const sys = zui.os.sys;
const why = @import("../why.zig");
const log = zui.os.log;
const sync = zui.os.sync;
const spawn = zui.os.spawn;
const scope = @import("../scope.zig");
const config = @import("../config.zig");
const model = @import("../model.zig");
const library = @import("../library.zig");
const links_mod = @import("../links.zig");
const youtube = @import("../youtube.zig");
const ytdlp = @import("../ytdlp.zig");
const Field = zui.Field;
const Question = zui.find.Question;
const fieldKey = zui.runner.fieldKey;
const progress = @import("../progress.zig");
const order = @import("../order.zig");
const private_file = zui.os.private_file;
const signals = zui.os.signals;
const text_mod = @import("../text.zig");
const window_mod = @import("window.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const ui_mod = @import("ui.zig");
const thumbs = @import("thumbs.zig");
const player_mod = @import("player.zig");
const Fit = @import("fit.zig");
const linux = std.os.linux;

const Id = youtube.Id;
/// How often details that failed for a network problem are asked for again on their own.
const retry_ns = 5 * 60 * std.time.ns_per_s;
/// How long a toast (and its Undo) stays.
const toast_ns = 7 * std.time.ns_per_s;
const Window = window_mod.Window;

const queue_size = 512;
/// Room kept in the queue for a worker's last message, which must arrive (its thread is joined
/// then, and the row leaves "Downloading"): the frequent messages stop short of it.
const queue_reserved = 64;

const Message = union(enum) {
    /// A worker changed the records.
    reload,
    /// A details batch ended.
    details_done,
    /// Asking yt-dlp's version, or updating it, ended (see `App.tools_out`).
    tools_done,
    /// The download's progress changed (see `App.snapshot`).
    progress,
    download_done: DownloadEnd,
    /// `width`: what it was made for (the window's scale, or where it is shown, may have changed since).
    thumb: struct { id: Id, picture: ?thumbs.Picture, for_good: bool, width: u32 },
};

const DownloadEnd = struct {
    id: Id,
    /// What to say, already in words.
    words: [200]u8 = undefined,
    len: usize = 0,
    ok: bool,

    fn set(self: *DownloadEnd, comptime fmt: []const u8, args: anytype) void {
        self.len = text_mod.printCut(&self.words, fmt, args).len;
    }
};

/// What the download shows, written by its thread, read by the main thread.
const Snapshot = struct {
    id: Id,
    started: u64,
    first_progress: ?u64 = null,
    done: u64 = 0,
    total: u64 = 0,
    speed: ?f64 = null,
    finishing: [48]u8 = undefined,
    finishing_len: usize = 0,
    began: bool = false,
};

const Undo = union(enum) {
    /// Moved to Watched: back to To watch, at the place it had.
    watched: struct { id: Id, position: f64 },
    unwatched: struct { id: Id, at: i64 },
    removed: struct { id: Id, before: []const u8 },
    /// Added just now. What was never here before goes without a trace; what was in the trash goes back there.
    added: struct { ids: [8]Id, new: [8]bool, len: usize },
};

const ToolsJob = enum { version, update };

const ToolsOut = struct {
    /// yt-dlp's line in the options.
    line: [160]u8 = undefined,
    line_len: usize = 0,
    /// What to say when it ends ("" for nothing).
    say: [300]u8 = undefined,
    say_len: usize = 0,

    fn setLine(self: *ToolsOut, comptime fmt: []const u8, args: anytype) void {
        self.line_len = text_mod.printCut(&self.line, fmt, args).len;
    }

    fn setSay(self: *ToolsOut, comptime fmt: []const u8, args: anytype) void {
        self.say_len = text_mod.printCut(&self.say, fmt, args).len;
    }
};

const Thumb = struct {
    texture: u32 = 0,
    state: enum { wanted, fetching, ready, failed } = .wanted,
    /// Wanted as large as a card is, and when a card last showed it.
    large: bool = false,
    shown: u64 = 0,
    /// For a failure that may pass (offline): when to try again.
    retry_at: u64 = 0,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    paths: config.Paths,
    stop_signal: sys.fd_t,
    window: *Window,
    renderer: gfx.Renderer,
    fonts: fonts_mod.Fonts,
    ui: ui_mod.Ui,
    painter: gfx.Painter,
    running: bool = true,
    dirty: bool = true,

    // The model, rebuilt on every change in a fresh arena.
    arena: std.heap.ArenaAllocator,
    view: ?model.View = null,
    /// Counts the views made: what was worked out from one (a search's rows) is for it only.
    view_gen: u64 = 0,
    /// The versions of the files the view was made from: a change inotify reports that leaves
    /// them as they are (tape's own write, seen already) needs no reload.
    seen: model.Seen = .{},
    search_cache: SearchCache,
    problem: ?[]const u8 = null,
    tab: ui_mod.Tab = .later,
    /// Watch later shows only what is downloaded, until one goes to another place.
    here: bool = false,
    /// The desktop: dark or light, and RyOS's own colours.
    desk: zui.dbus.look.Follow = .{},
    /// The search box is open; what is typed in it.
    search_open: bool = false,
    search: Field = .{},
    /// The text asked for from the clipboard is for the search box, not a link to add.
    paste_to_search: bool = false,
    offset: i64 = 0,
    last_refresh: u64 = 0,
    /// The name of the file `links.jsonc` links to, when it is a link (its edits count too).
    links_target: [256]u8 = undefined,
    links_target_len: usize = 0,
    refresh_due: ?u64 = null,
    inotify: sys.fd_t = -1,

    // Workers.
    queue: sync.Queue(Message, queue_size) = .{},
    details_thread: ?std.Thread = null,
    details_stop: sys.fd_t = -1,
    // yt-dlp's version (asked once the options first open), and updating it.
    tools_thread: ?std.Thread = null,
    tools_stop: sys.fd_t = -1,
    tools_job: ToolsJob = .version,
    ytdlp_asked: bool = false,
    ytdlp_words: [160]u8 = undefined,
    ytdlp_words_len: usize = 0,
    /// Written by the tools thread; read once it has ended.
    tools_out: ToolsOut = .{},
    fetching: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// When each video's details were last asked for by this window, so a network problem is
    /// asked about again every few minutes, not in a loop.
    asked: std.AutoHashMapUnmanaged(Id, u64) = .empty,
    download_thread: ?std.Thread = null,
    download_stop: sys.fd_t = -1,
    download_queue: std.ArrayList(Id) = .empty,
    /// The download running, as the main thread knows it (only it reads and writes this; the
    /// worker changes `snapshot`, under its lock).
    downloading_id: ?Id = null,
    snapshot_lock: sync.Mutex = .{},
    snapshot: ?Snapshot = null,
    thumb_thread: ?std.Thread = null,
    thumb_stop: sys.fd_t = -1,
    thumb_queue: sync.Queue(struct { id: Id, width: u32 }, 1024) = .{},
    /// The width a row's pictures are made at (device pixels), for the window's scale.
    thumb_width: u32 = thumbs.shown_width,
    /// How many are wanted as large as a card.
    thumbs_large: usize = 0,
    /// When to give freed memory back to the system: 2 s after the last frame drawn (starting up,
    /// thumbnails, a refresh leave much of it freed but held). Never while frames keep coming.
    trim_at: ?u64 = null,
    /// Another tape's download (`tape download` in a terminal), looked at twice a second at most:
    /// each look takes the lock file's shared lock for a moment, which a download starting then
    /// would find taken.
    other_buf: [11]u8 = undefined,
    other_len: usize = 0,
    other_at: u64 = 0,
    thumbs: std.AutoHashMapUnmanaged(Id, Thumb) = .empty,
    /// Thumbnails wanted that didn't fit in the queue yet.
    thumbs_left: bool = false,
    /// The scale `ui.sign` was made for.
    sign_scale: f32 = 0,

    toast: ?ui_mod.Toast = null,
    toast_buf: [512]u8 = undefined,
    undo: ?Undo = null,
    undo_arena: std.heap.ArenaAllocator,
    /// Programs started for the person (xdg-open), reaped when they end.
    children: std.ArrayList(spawn.pid_t) = .empty,
    frame_arena: std.heap.ArenaAllocator,
    player: ?*player_mod.Player = null,
    playing_id: ?Id = null,
    /// T's fit of the window to the video, and the way back from it.
    fit: Fit = .{},
    /// Subtitles stay on from one video to the next, once turned on.
    subs_on: bool = false,
    /// When the place in the playing video was last written down, and what was written (or
    /// read when it opened).
    last_saved: u64 = 0,
    last_saved_pos: f64 = 0,
    last_saved_vol: f64 = 100,

    // -----------------------------------------------------------------------------------------

    fn post(self: *App, m: Message) void {
        const room = queue_size - queue_reserved;
        switch (m) {
            // When the main thread is far behind, one is waiting already: these say only "look
            // again" (the records, the snapshot).
            .reload, .progress => _ = self.queue.pushBelow(m, room),
            // One lost would never be asked for again: it waits for room, unless tape is closing.
            .thumb => while (!self.queue.pushBelow(m, room)) {
                var stop = [_]linux.pollfd{.{ .fd = self.thumb_stop, .events = linux.POLL.IN, .revents = 0 }};
                sys.poll(&stop, 10 * std.time.ns_per_ms) catch {};
                if (stop[0].revents != 0) {
                    if (m.thumb.picture) |pic| self.gpa.free(pic.pixels);
                    return;
                }
            },
            .details_done, .download_done, .tools_done => {
                const until = sys.monoNs() + 5 * std.time.ns_per_s;
                while (!self.queue.push(m)) {
                    if (sys.monoNs() >= until) return log.warn("window.queue_full", "a worker's end was lost");
                    sys.sleepNs(std.time.ns_per_ms);
                }
            },
        }
    }

    fn say(self: *App, comptime fmt: []const u8, args: anytype, undo: ?Undo) void {
        // Formatted aside first: the arguments may be the toast showing now (copying a buffer
        // onto itself is a crash).
        var buf: [self.toast_buf.len]u8 = undefined;
        // Too long (a long title in it): cut, never lost.
        const formatted = text_mod.printCut(&buf, fmt, args);
        @memcpy(self.toast_buf[0..formatted.len], formatted);
        const words = self.toast_buf[0..formatted.len];
        self.toast = .{ .words = words, .undo = undo != null, .since = sys.monoNs() };
        _ = self.undo_arena.reset(.retain_capacity);
        self.undo = undo;
        if (undo) |u| switch (u) {
            .removed => |r| {
                const copy = self.undo_arena.allocator().dupe(u8, r.before) catch "";
                self.undo = .{ .removed = .{ .id = r.id, .before = copy } };
            },
            else => {},
        };
        self.dirty = true;
    }

    fn sayError(self: *App) void {
        self.say("{f}", .{&why.Why.last}, null);
    }

    // -----------------------------------------------------------------------------------------
    // The model.

    /// Loads the links and records again (and applies the 14-day rule), then starts what is
    /// missing: details, thumbnails.
    fn refresh(self: *App) void {
        // The attempt counts: a failing one (a broken links file) is tried again in 10 minutes
        // or when the file changes, not on every pass of the loop.
        self.last_refresh = sys.monoNs();
        var next = std.heap.ArenaAllocator.init(self.gpa);
        const now = library.clock();
        // Whatever this finds, any reload that was waiting is done by it.
        self.refresh_due = null;
        const view = model.refresh(next.allocator(), &self.paths, now) catch {
            next.deinit();
            // Not known what is on disk now: the next change reported reloads.
            self.seen = .{};
            const words = std.fmt.allocPrint(self.arena.allocator(), "{f}", .{&why.Why.last}) catch "Can't read the list.";
            log.warnf("window.refresh_failed", "{s}", .{words});
            // Keep showing what there was; say what is wrong.
            self.problem = words;
            self.say("{s}", .{words}, null);
            return;
        };
        // Rows worked out from the old view point into its arena, which goes now.
        self.search_cache.clear();
        self.view_gen +%= 1;
        self.arena.deinit();
        self.arena = next;
        self.view = view;
        self.seen = view.seen;
        self.problem = null;
        self.offset = order.utcOffset(now);
        for (view.warnings) |w| self.say("{s}", .{w}, null);
        if (view.cleaned.len > 0) {
            self.say("Deleted the files of {d} video{s} kept 14 days.", .{ view.cleaned.len, if (view.cleaned.len == 1) "" else "s" }, null);
        }
        self.dirty = true;
        self.forgetThumbs();
        self.fetchMissing(false);
        self.wantThumbs();
    }

    /// yt-dlp is being updated: nothing else may run it until that ends (`toolsDone`).
    fn updating(self: *const App) bool {
        return self.tools_thread != null and self.tools_job == .update;
    }

    fn fetchMissing(self: *App, force: bool) void {
        const view = self.view orelse return;
        if (self.details_thread != null or self.updating()) return;
        const all = model.missingDetails(self.arena.allocator(), &view, library.clock(), force);
        const now = sys.monoNs();
        var ids: std.ArrayList(Id) = .empty;
        for (all) |id| {
            if (!force) if (self.asked.get(id)) |at| if (now -| at < retry_ns) continue;
            ids.append(self.arena.allocator(), id) catch {};
        }
        if (ids.items.len == 0) return;
        self.startDetails(ids.items);
    }

    fn startDetails(self: *App, ids: []const Id) void {
        if (self.details_thread != null or self.updating()) return;
        const owned = self.gpa.dupe(Id, ids) catch return;
        const now = sys.monoNs();
        for (owned) |id| {
            self.fetching.put(self.gpa, id, {}) catch {};
            self.asked.put(self.gpa, id, now) catch {};
        }
        sys.drain(self.details_stop);
        self.details_thread = std.Thread.spawn(.{}, detailsMain, .{ self, owned }) catch {
            self.gpa.free(owned);
            self.fetching.clearRetainingCapacity();
            return;
        };
        self.dirty = true;
    }

    fn detailsMain(self: *App, ids: []Id) void {
        defer self.gpa.free(ids);
        defer self.post(.details_done);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const tools = config.Tools.find(self.paths.home.slice()) catch {
            log.warnf("window.no_ytdlp", "{f}", .{&why.Why.last});
            return;
        };
        const Sink = struct {
            app: *App,
            arena: std.mem.Allocator,
            ids: []const Id,
            // What came back and isn't written yet. Each write is the whole list, synced to
            // disk (and read again by the window): the first soon, so the list fills in at once,
            // then together every 2 s for a long list arriving many a second.
            got_ids: std.ArrayList(Id) = .empty,
            got_details: std.ArrayList(?ytdlp.Fetched) = .empty,
            pace: WritePace = .{},

            pub fn got(sink: *@This(), index: usize, fetched: ytdlp.Fetched) void {
                sink.got_ids.append(sink.arena, sink.ids[index]) catch return;
                sink.got_details.append(sink.arena, fetched) catch {
                    _ = sink.got_ids.pop();
                    return;
                };
                if (sink.pace.waiting_since == null) sink.pace.waiting_since = sys.monoNs();
                sink.idle();
            }

            pub fn idle(sink: *@This()) void {
                if (sink.pace.due(sys.monoNs())) sink.write();
            }

            fn write(sink: *@This()) void {
                if (sink.got_ids.items.len == 0) return;
                defer {
                    sink.got_ids.clearRetainingCapacity();
                    sink.got_details.clearRetainingCapacity();
                    sink.pace.wrote(sys.monoNs());
                }
                // Its own arena: the whole records are read and written each time, and a batch
                // of hundreds would otherwise keep every copy until it ends.
                var scratch = std.heap.ArenaAllocator.init(sink.app.gpa);
                defer scratch.deinit();
                _ = model.recordDetails(scratch.allocator(), &sink.app.paths, sink.got_ids.items, sink.got_details.items) catch {
                    log.warnf("window.details_record_failed", "{f}", .{&why.Why.last});
                    return;
                };
                sink.app.post(.reload);
            }
        };
        var sink: Sink = .{ .app = self, .arena = arena, .ids = ids };
        // What came before a stop is kept too.
        defer sink.write();
        ytdlp.fetchDetails(arena, &tools, ids, self.details_stop, &sink) catch |err| {
            if (err != error.Interrupted) log.warnf("window.details_failed", "{s}", .{@errorName(err)});
        };
    }

    /// Thumbnails of videos no longer listed go, with their textures.
    fn forgetThumbs(self: *App) void {
        const view = self.view orelse return;
        // A set of what is listed: a list of thousands, checked against each of thousands of
        // thumbnails, would take a while on every reload.
        var listed: std.AutoHashMapUnmanaged(Id, void) = .empty;
        defer listed.deinit(self.gpa);
        listed.ensureTotalCapacity(self.gpa, @intCast(view.rows.len + view.removed.len)) catch return;
        for (view.rows) |row| listed.putAssumeCapacity(row.id, {});
        for (view.removed) |row| listed.putAssumeCapacity(row.id, {});
        var gone: std.ArrayList(Id) = .empty;
        defer gone.deinit(self.gpa);
        var it = self.thumbs.iterator();
        while (it.next()) |e| {
            if (!listed.contains(e.key_ptr.*)) gone.append(self.gpa, e.key_ptr.*) catch return;
        }
        if (gone.items.len == 0) return;
        _ = self.window.begin();
        for (gone.items) |id| if (self.thumbs.fetchRemove(id)) |kv| {
            if (kv.value.texture != 0) self.renderer.deleteTexture(kv.value.texture);
            if (kv.value.large) self.thumbs_large -= 1;
        };
    }

    fn wantThumbs(self: *App) void {
        const view = self.view orelse return;
        const now = sys.monoNs();
        self.thumbs_left = false;
        for ([_][]model.Row{ view.rows, view.removed }) |list| for (list) |row| {
            const got = self.thumbs.getOrPut(self.gpa, row.id) catch continue;
            if (!got.found_existing) got.value_ptr.* = .{};
            const t = got.value_ptr;
            if (t.state == .failed and t.retry_at != 0 and now >= t.retry_at) t.state = .wanted;
            if (t.state != .wanted) continue;
            if (self.thumb_queue.push(.{ .id = row.id, .width = self.widthOf(t) })) t.state = .fetching else {
                // The queue is full (a list longer than it): the rest as it empties.
                self.thumbs_left = true;
                return;
            }
        };
    }

    /// How wide (device pixels) the picture of one is to be now.
    fn widthOf(self: *const App, t: *const Thumb) u32 {
        return if (t.large) @max(thumbs.card_width, self.thumb_width) else self.thumb_width;
    }

    /// The last frame showed these as cards: they get large pictures (from the disk; the small one shows meanwhile), and
    /// what no card has shown for longest gives its own back.
    fn wantLarge(self: *App, ids: []const Id) void {
        const now = sys.monoNs();
        var any = false;
        for (ids) |id| if (self.thumbs.getPtr(id)) |t| {
            t.shown = now;
            if (t.large or t.state != .ready) continue;
            t.large = true;
            t.state = .wanted;
            self.thumbs_large += 1;
            any = true;
        };
        while (self.thumbs_large > @max(thumbs.most_large, ids.len)) {
            var oldest: ?*Thumb = null;
            var it = self.thumbs.valueIterator();
            while (it.next()) |t| if (t.large and t.shown != now and (oldest == null or t.shown < oldest.?.shown)) {
                oldest = t;
            };
            const t = oldest orelse break;
            t.large = false;
            self.thumbs_large -= 1;
            if (t.state == .ready) t.state = .wanted;
            any = true;
        }
        if (any) self.wantThumbs();
    }

    fn thumbMain(self: *App) void {
        while (true) {
            var fds = [_]linux.pollfd{
                .{ .fd = self.thumb_stop, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = self.thumb_queue.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            // Both are eventfds: nothing to do until one of them is written.
            sys.poll(&fds, std.math.maxInt(u64)) catch {};
            if (fds[0].revents != 0) return;
            sys.drain(self.thumb_queue.wake_fd);
            while (self.thumb_queue.pop()) |want| {
                var for_good = false;
                const pic = thumbs.get(self.gpa, self.paths.home.slice(), want.id, want.width, self.thumb_stop, &for_good);
                self.post(.{ .thumb = .{ .id = want.id, .picture = pic, .for_good = for_good, .width = want.width } });
                var check = [_]linux.pollfd{.{ .fd = self.thumb_stop, .events = linux.POLL.IN, .revents = 0 }};
                sys.poll(&check, 0) catch {};
                if (check[0].revents != 0) return;
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Downloads.

    fn isDownloading(self: *const App, id: Id) bool {
        const d = self.downloading_id orelse return false;
        return std.mem.eql(u8, &d, &id);
    }

    fn download(self: *App, id: Id) void {
        if (self.downloading_id != null or self.updating()) {
            if (self.isDownloading(id)) return;
            for (self.download_queue.items) |q| if (std.mem.eql(u8, &q, &id)) return;
            self.download_queue.append(self.gpa, id) catch return;
            if (self.updating())
                self.say("Waiting: it starts once yt-dlp is updated.", .{}, null)
            else
                self.say("Waiting: it starts after the current download.", .{}, null);
            return;
        }
        self.startDownload(id);
    }

    fn startDownload(self: *App, id: Id) void {
        const view = self.view orelse return;
        // yt-dlp is being replaced: it starts when that ends.
        if (self.updating()) {
            self.download_queue.insert(self.gpa, 0, id) catch {};
            return;
        }
        const lib = view.lib;
        self.snapshot_lock.lock();
        self.snapshot = .{ .id = id, .started = sys.monoNs() };
        self.snapshot_lock.unlock();
        self.downloading_id = id;
        sys.drain(self.download_stop);
        const limit = lib.limit(lib.speed);
        self.download_thread = std.Thread.spawn(.{}, downloadMain, .{ self, id, limit }) catch {
            self.snapshot_lock.lock();
            self.snapshot = null;
            self.snapshot_lock.unlock();
            self.downloading_id = null;
            self.say("Can't start the download: no thread.", .{}, null);
            return;
        };
        self.dirty = true;
    }

    const Progress = struct {
        app: *App,

        pub fn show(self: *Progress, report: ytdlp.Report) void {
            const a = self.app;
            a.snapshot_lock.lock();
            if (a.snapshot) |*s| {
                const now = sys.monoNs();
                if (s.first_progress == null) s.first_progress = now;
                s.began = true;
                s.done = report.parts.doneBytes();
                s.total = report.parts.totalBytes();
                s.speed = report.speed;
                if (report.finishing) |f| {
                    const n = @min(f.len, s.finishing.len);
                    @memcpy(s.finishing[0..n], f[0..n]);
                    s.finishing_len = n;
                } else s.finishing_len = 0;
            }
            a.snapshot_lock.unlock();
            a.post(.progress);
        }

        pub fn roomFor(self: *Progress, bytes: u64) bool {
            return model.fitsOnDisk(self.app.paths.videos.slice(), bytes);
        }
    };

    fn downloadMain(self: *App, id: Id, limit: ?u64) void {
        var end: DownloadEnd = .{ .id = id, .ok = false };
        defer self.post(.{ .download_done = end });
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const paths = &self.paths;

        const lock = library.lockDownload(paths.state.slice(), id) catch {
            end.set("{f}", .{&why.Why.last});
            return;
        };
        defer sys.close(lock);
        const tools = config.Tools.find(paths.home.slice()) catch {
            end.set("{f}", .{&why.Why.last});
            return;
        };
        // Details first, if they are missing or had a problem: the size, and whether it can be had.
        var lib = library.Library.load(arena, paths.stateFile().slice()) catch {
            end.set("{f}", .{&why.Why.last});
            return;
        };
        var v = (lib.find(&id) orelse {
            end.set("That video isn't in the list any more.", .{});
            return;
        }).*;
        if (v.missing != null) {
            end.set("That video was removed from the list.", .{});
            return;
        }
        if (v.needsDetails(library.clock()) or v.problem != null) {
            const Sink = struct {
                got_one: ?ytdlp.Fetched = null,
                pub fn got(sink: *@This(), _: usize, fetched: ytdlp.Fetched) void {
                    sink.got_one = fetched;
                }
            };
            var sink: Sink = .{};
            ytdlp.fetchDetails(arena, &tools, &.{id}, self.download_stop, &sink) catch |err| {
                if (err == error.Interrupted) {
                    end.set("Stopped before the download began.", .{});
                    return;
                }
                end.set("yt-dlp can't be started: {s}", .{@errorName(err)});
                return;
            };
            const one = [_]?ytdlp.Fetched{sink.got_one};
            lib = model.recordDetails(arena, paths, &.{id}, &one) catch {
                end.set("{f}", .{&why.Why.last});
                return;
            };
            self.post(.reload);
            v = (lib.find(&id) orelse {
                end.set("That video isn't in the list any more.", .{});
                return;
            }).*;
            if (v.missing != null) {
                end.set("That video was removed from the list.", .{});
                return;
            }
        }
        if (v.problem) |p| if (!v.transient) {
            end.set("Can't download it. YouTube says: {s}", .{p});
            return;
        };
        if (v.problem) |p| {
            end.set("Couldn't reach YouTube: {s}", .{p});
            return;
        }
        if (v.live) {
            end.set("It is live or hasn't started yet; download it after it ends.", .{});
            return;
        }
        sys.makePath(paths.videos.slice(), 0o755) catch |err| {
            end.set("Can't make {s}: {s}", .{ paths.videos.slice(), sys.describe(err) });
            return;
        };
        if (v.size) |size| if (!model.fitsOnDisk(paths.videos.slice(), size)) {
            var a: [24]u8 = undefined;
            var b: [24]u8 = undefined;
            end.set("Not enough space: {s} free, about {s} needed.", .{ progress.size(&a, model.freeBytes(paths.videos.slice()) orelse 0), progress.size(&b, model.spaceNeeded(size)) });
            return;
        };
        log.eventf("download.start", "{s} window limit={?d}", .{ &id, limit });
        var view: Progress = .{ .app = self };
        const outcome = ytdlp.download(arena, &tools, id, paths.videos.slice(), limit, self.download_stop, &view) catch |err| {
            end.set("The download didn't start: {s}", .{@errorName(err)});
            return;
        };
        const recorded = model.recordDownload(arena, paths, id, outcome, limit != null) catch {
            end.set("{f}", .{&why.Why.last});
            return;
        };
        var a: [24]u8 = undefined;
        switch (recorded) {
            .done => |size| {
                end.ok = true;
                end.set("Downloaded ({s}): {s}", .{ progress.size(&a, size), text_mod.utf8Prefix(v.title, 120) });
            },
            .stopped => |f| {
                end.ok = true;
                if (f < 0.01) end.set("Stopped.", .{}) else end.set("Stopped at {d}%. Downloading it again carries on from there.", .{@as(u32, @intFromFloat(@floor(f * 100)))});
            },
            .failed => |t| end.set("The download didn't finish: {s}", .{t}),
            .no_room => |size| end.set("Not enough space: about {s} needed.", .{progress.size(&a, model.spaceNeeded(size))}),
        }
    }

    fn stopDownload(self: *App, id: Id) void {
        for (self.download_queue.items, 0..) |q, i| if (std.mem.eql(u8, &q, &id)) {
            _ = self.download_queue.orderedRemove(i);
            self.say("Taken off the queue.", .{}, null);
            self.dirty = true;
            return;
        };
        if (self.isDownloading(id)) sys.wake(self.download_stop);
    }

    fn downloadEnded(self: *App, end: DownloadEnd) void {
        if (self.download_thread) |t| t.join();
        self.download_thread = null;
        self.snapshot_lock.lock();
        self.snapshot = null;
        self.snapshot_lock.unlock();
        self.downloading_id = null;
        self.say("{s}", .{end.words[0..end.len]}, null);
        self.refresh();
        if (self.download_queue.items.len > 0 and self.running) {
            const next = self.download_queue.orderedRemove(0);
            self.startDownload(next);
        }
    }

    // -----------------------------------------------------------------------------------------
    // Actions.

    fn video(self: *App, id: Id) ?*library.Video {
        const view = self.view orelse return null;
        return view.lib.find(&id);
    }

    fn act(self: *App, action: ui_mod.Action) void {
        self.dirty = true;
        switch (action) {
            .window => |which| switch (which) {
                .minimize => self.window.minimize(),
                .maximize => self.window.toggleMaximized(),
                .close => self.running = false,
            },
            .download => |id| {
                const v = self.video(id) orelse return;
                // Downloading a watched video again brings it back to Watch later.
                if (v.watched != null) {
                    self.setWatched(id, false, false);
                    self.go(.later);
                }
                self.download(id);
            },
            .stop => |id| self.stopDownload(id),
            .play => |id| self.play(id),
            .remove => |id| self.remove(id),
            .mark_watched => |id| self.setWatched(id, true, true),
            .unwatch => |id| self.setWatched(id, false, true),
            .delete_file => |id| self.deleteFile(id),
            .open_page => |id| {
                var buf: [43]u8 = undefined;
                self.open(youtube.watchUrl(id, &buf));
            },
            .retry => |id| {
                if (self.details_thread != null) {
                    self.say("Still asking YouTube about the others; try again in a moment.", .{}, null);
                    return;
                }
                self.startDetails(&.{id});
            },
            .paste => self.paste(false),
            .go => |tab| {
                if (self.search_open) self.closeSearch();
                self.go(tab);
            },
            .view => |v| self.setLayout(.{ .view = v }),
            .toggle_side => self.setLayout(.{ .side = if (self.view) |v| !v.lib.side else true }),
            .put_back => |id| self.putBack(id),
            .forget => |id| self.forget(id),
            .toggle_here => {
                self.here = !self.here;
                self.ui.scroll.jump(0);
                self.dirty = true;
            },
            .toggle_search => if (self.search_open) self.closeSearch() else self.openSearch(),
            .point_search => |x| self.search.place(self.ui.searchByte(self.search.text(), x), false),
            .update_ytdlp => self.startTools(.update),
            .speed => |s| self.setSpeed(s),
            .toggle_settings, .menu, .ask_empty, .cancel => {},
            .empty_trash => self.emptyTrash(),
            .group => |g| self.setGroup(g),
            .open_videos => {
                sys.makePath(self.paths.videos.slice(), 0o755) catch {};
                self.open(self.paths.videos.slice());
            },
            .open_links => self.open(self.paths.links.slice()),
            .undo => self.doUndo(),
        }
    }

    fn openSearch(self: *App) void {
        self.search_open = true;
        self.dirty = true;
    }

    fn closeSearch(self: *App) void {
        self.search_open = false;
        self.search.set(self.gpa, "", 0);
        self.searchChanged();
    }

    /// Empties the box; Ctrl+Z brings the words back.
    fn clearSearch(self: *App) void {
        self.search.pickAll();
        self.search.erase(self.gpa, .back, .letter);
        self.searchChanged();
    }

    /// Gives the search box a key. False: it means something else.
    fn searchKey(self: *App, k: *const window_mod.Key) bool {
        const was = self.search.changes;
        if (!fieldKey(&self.search, self.gpa, &k.event())) return false;
        // Moving the caret leaves the list where it is.
        if (self.search.changes != was) self.searchChanged();
        return true;
    }

    fn searchChanged(self: *App) void {
        // The best match is at the top: show it.
        self.ui.scroll.jump(0);
        self.dirty = true;
    }

    /// What is typed in the search box, if it is open ("" otherwise).
    fn query(self: *const App) []const u8 {
        if (!self.search_open) return "";
        return std.mem.trim(u8, self.search.text(), " ");
    }

    /// `matching`, kept until the view, the tab or the words change: every frame (a hover, a
    /// download's progress) would otherwise score and sort the whole list again.
    fn found(self: *App, view: *const model.View, list: []const model.Row, q: []const u8) []const model.Row {
        if (self.search_cache.get(self.view_gen, self.tab, q)) |kept| return kept;
        const made = matching(self.search_cache.begin(), view, list, q) catch return &.{};
        self.search_cache.put(self.view_gen, self.tab, q, made);
        return made;
    }

    /// The rows of `list` that match `q`, best first (in the list's order when as good).
    fn matching(arena: std.mem.Allocator, view: *const model.View, list: []const model.Row, q: []const u8) ![]const model.Row {
        const Scored = struct {
            row: model.Row,
            score: u32,
            fn better(_: void, a: @This(), b: @This()) bool {
                return a.score > b.score;
            }
        };
        const question: Question = .init(q);
        var hits: std.ArrayList(Scored) = .empty;
        // Mistakes are forgiven only when nothing fits without them.
        for ([_]bool{ false, true }) |slips| {
            for (list) |*row| {
                const v = view.videoOf(row) orelse continue;
                const note = if (row.entry) |e| e.note else "";
                const s = question.score(&.{ v.title, v.channel, note }, .{ .slips = slips, .shorter = false });
                // A whole id finds its video, too.
                if (s > 0 or std.mem.eql(u8, q, &row.id)) try hits.append(arena, .{ .row = row.*, .score = s });
            }
            if (hits.items.len > 0) break;
        }
        // A stable sort: equally good ones keep the list's order.
        std.mem.sort(Scored, hits.items, {}, Scored.better);
        const out = try arena.alloc(model.Row, hits.items.len);
        for (hits.items, out) |f, *o| o.* = f.row;
        return out;
    }

    /// Asks for yt-dlp's version, or updates it, on a thread of its own.
    fn startTools(self: *App, job: ToolsJob) void {
        if (self.tools_thread != null) return;
        if (job == .update) {
            if (self.download_thread != null or self.details_thread != null)
                return self.say("yt-dlp is busy with a download or details; update it when that ends.", .{}, null);
            self.setYtdlpWords("Updating… (it can take a minute)", .{});
        } else self.setYtdlpWords("Checking the version…", .{});
        self.ytdlp_asked = true;
        self.tools_job = job;
        self.tools_out = .{};
        sys.drain(self.tools_stop);
        self.tools_thread = std.Thread.spawn(.{}, toolsMain, .{ self, job }) catch {
            self.setYtdlpWords("", .{});
            return self.say("Couldn't start a thread for it.", .{}, null);
        };
        self.dirty = true;
    }

    fn setYtdlpWords(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.ytdlp_words_len = text_mod.printCut(&self.ytdlp_words, fmt, args).len;
    }

    fn toolsMain(self: *App, job: ToolsJob) void {
        defer self.post(.tools_done);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const out = &self.tools_out;
        const home = self.paths.home.slice();
        const tools = config.Tools.find(home) catch {
            out.setLine("Not found. Install it: uv tool install 'yt-dlp[default]'", .{});
            if (job == .update) out.setSay("yt-dlp isn't installed. Install it with: uv tool install 'yt-dlp[default]'", .{});
            return;
        };
        var real_buf: [4096]u8 = undefined;
        const how = ytdlp.installedBy(ytdlp.realPath(tools.ytdlp.slice(), &real_buf) orelse tools.ytdlp.slice());
        const by = switch (how) {
            .uv => "installed with uv",
            .pipx => "installed with pipx",
            .system => "from the system's packages",
            .own => "yt-dlp's own build",
        };
        switch (job) {
            .version => if (ytdlp.version(arena, &tools, self.tools_stop) catch return) |v|
                out.setLine("Version {s} · {s}", .{ v, by })
            else
                out.setLine("It doesn't answer: {s}", .{tools.ytdlp.slice()}),
            .update => {
                const result = ytdlp.update(arena, &tools, home, self.tools_stop) catch |err| {
                    if (err == error.Interrupted) return;
                    out.setLine("{s}", .{by});
                    out.setSay("Couldn't update yt-dlp: {s}.", .{@errorName(err)});
                    return;
                };
                switch (result) {
                    .updated => |u| {
                        out.setLine("Version {s} · {s}", .{ u.to, by });
                        out.setSay("yt-dlp updated: {s} → {s}.", .{ u.from, u.to });
                    },
                    .newest => |v| {
                        out.setLine("Version {s} · {s}", .{ v, by });
                        out.setSay("yt-dlp is already the newest ({s}).", .{v});
                    },
                    .failed => |words| {
                        const v = (ytdlp.version(arena, &tools, self.tools_stop) catch return) orelse "?";
                        out.setLine("Version {s} · {s}", .{ v, by });
                        out.setSay("Couldn't update yt-dlp: {s}", .{words});
                    },
                }
            },
        }
    }

    fn toolsDone(self: *App) void {
        if (self.tools_thread) |t| t.join();
        self.tools_thread = null;
        const out = &self.tools_out;
        self.setYtdlpWords("{s}", .{out.line[0..out.line_len]});
        if (out.say_len > 0) self.say("{s}", .{out.say[0..out.say_len]}, null);
        self.dirty = true;
        if (!self.running) return;
        // What waited for the update: details, and downloads asked for meanwhile.
        self.fetchMissing(false);
        if (self.downloading_id == null and self.download_queue.items.len > 0) {
            const next = self.download_queue.orderedRemove(0);
            self.startDownload(next);
        }
    }

    fn go(self: *App, tab: ui_mod.Tab) void {
        self.tab = tab;
        self.here = false;
        self.ui.scroll.jump(0);
        self.dirty = true;
    }

    /// Keeps how the window shows the videos.
    fn setLayout(self: *App, new: struct { view: ?library.View = null, side: ?bool = null }) void {
        const Change = struct {
            new: @TypeOf(new),
            fn apply(c: *@This(), lib: *library.Library) void {
                if (c.new.view) |v| lib.view = v;
                if (c.new.side) |s| lib.side = s;
            }
        };
        const now = if (self.view) |v| v.lib.view else return;
        if (new.view == now) return;
        var ch: Change = .{ .new = new };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        _ = model.changeSettings(scratch.allocator(), &self.paths, &ch, Change.apply) catch return self.sayError();
        if (new.view != null) self.ui.scroll.to(0, sys.monoNs());
        self.refresh();
    }

    fn setWatched(self: *App, id: Id, watched: bool, speak: bool) void {
        const Change = struct {
            watched: bool,
            had: ?i64 = null,
            position: f64 = 0,
            fn apply(c: *@This(), _: *library.Library, v: *library.Video) void {
                c.had = v.watched;
                c.position = v.position;
                if (c.watched) {
                    if (v.watched == null) v.watched = library.clock();
                    v.position = 0;
                } else {
                    v.watched = null;
                    v.deleted = null;
                }
            }
        };
        var ch: Change = .{ .watched = watched };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const lib = model.change(scratch.allocator(), &self.paths, id, &ch, Change.apply) catch return self.sayError();
        if (speak) {
            const v = lib.find(&id);
            if (watched) {
                // Undo brings back the place it had (if it wasn't watched before).
                const undo: ?Undo = if (ch.had == null) .{ .watched = .{ .id = id, .position = ch.position } } else null;
                if (v != null and v.?.file != null) self.say("Marked as watched. The file is kept for 14 days.", .{}, undo) else self.say("Marked as watched.", .{}, undo);
            } else self.say("Back in Watch later.", .{}, if (ch.had) |at| Undo{ .unwatched = .{ .id = id, .at = at } } else null);
        }
        self.refresh();
    }

    fn deleteFile(self: *App, id: Id) void {
        if (self.isDownloading(id)) return self.say("It is downloading; stop it first.", .{}, null);
        const gone = library.deleteFiles(self.paths.videos.slice(), id) catch |err| return self.say("Couldn't delete the file: {s}", .{sys.describe(err)}, null);
        const Change = struct {
            fn apply(_: void, _: *library.Library, v: *library.Video) void {
                v.file = null;
                v.downloaded = null;
                v.partial = null;
                if (v.watched != null) v.deleted = library.clock();
            }
        };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        _ = model.change(scratch.allocator(), &self.paths, id, {}, Change.apply) catch return self.sayError();
        log.eventf("window.deleted_file", "{s} files={d}", .{ &id, gone });
        self.say("The download is deleted.", .{}, null);
        self.refresh();
    }

    fn remove(self: *App, id: Id) void {
        if (self.isDownloading(id)) sys.wake(self.download_stop);
        for (self.download_queue.items, 0..) |q, i| if (std.mem.eql(u8, &q, &id)) {
            _ = self.download_queue.orderedRemove(i);
            break;
        };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const before = blk: {
            const lock = library.lockState(self.paths.state.slice()) catch return self.sayError();
            defer sys.close(lock);
            break :blk links_mod.remove(scratch.allocator(), self.paths.links.slice(), id) catch return self.sayError();
        };
        if (before) |b| {
            self.say("Moved to trash. It stays there for 14 days.", .{}, .{ .removed = .{ .id = id, .before = b } });
        }
        self.refresh();
    }

    /// Brings a removed video back: its link goes at the end of the links file, and it returns
    /// to where it was (Watch later or Watched), its records untouched.
    fn putBack(self: *App, id: Id) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var results: [1]links_mod.Added = undefined;
        var url_buf: [43]u8 = undefined;
        {
            const lock = library.lockState(self.paths.state.slice()) catch return self.sayError();
            defer sys.close(lock);
            links_mod.add(scratch.allocator(), self.paths.links.slice(), &.{youtube.watchUrl(id, &url_buf)}, &results) catch return self.sayError();
        }
        const watched = if (self.video(id)) |v| v.watched != null else false;
        self.say("Back in {s}.", .{if (watched) "Watched" else "Watch later"}, null);
        self.refresh();
    }

    /// Forgets a video in the trash now, and deletes its files.
    fn forget(self: *App, id: Id) void {
        if (self.isDownloading(id)) return self.say("Its download is still stopping. Try again in a moment.", .{}, null);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const gone = model.forget(scratch.allocator(), &self.paths, id) catch return self.sayError();
        if (gone) |n| self.say("{s}", .{if (n > 0) "Deleted for good, and its file." else "Deleted for good."}, null);
        self.refresh();
    }

    /// Forgets all that is in the trash, and deletes the files. The question was asked (`Ui.asking`).
    fn emptyTrash(self: *App) void {
        const view = self.view orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var gone: usize = 0;
        var stays: usize = 0;
        for (view.removed) |row| {
            // Still stopping: it stays, and can be deleted in a moment.
            if (self.isDownloading(row.id)) {
                stays += 1;
                continue;
            }
            _ = scratch.reset(.retain_capacity);
            if (model.forget(scratch.allocator(), &self.paths, row.id) catch {
                self.sayError();
                return self.refresh();
            }) |_| gone += 1;
        }
        log.eventf("window.emptied_trash", "{d}", .{gone});
        if (stays > 0) self.say("One is still stopping its download, and stays for a moment.", .{}, null) else self.say("The trash is empty.", .{}, null);
        self.refresh();
    }

    fn doUndo(self: *App) void {
        const u = self.undo orelse return;
        self.undo = null;
        self.toast = null;
        switch (u) {
            .watched => |w| {
                const Change = struct {
                    position: f64,
                    fn apply(c: *@This(), _: *library.Library, v: *library.Video) void {
                        v.watched = null;
                        v.deleted = null;
                        v.position = c.position;
                    }
                };
                var ch: Change = .{ .position = w.position };
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                _ = model.change(scratch.allocator(), &self.paths, w.id, &ch, Change.apply) catch return self.sayError();
                self.refresh();
            },
            .unwatched => |w| {
                const Change = struct {
                    at: i64,
                    fn apply(c: *@This(), _: *library.Library, v: *library.Video) void {
                        v.watched = c.at;
                        v.position = 0;
                    }
                };
                var ch: Change = .{ .at = w.at };
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                _ = model.change(scratch.allocator(), &self.paths, w.id, &ch, Change.apply) catch return self.sayError();
                self.refresh();
            },
            .added => |a| {
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                for (a.ids[0..a.len]) |id| {
                    if (self.isDownloading(id)) sys.wake(self.download_stop);
                    {
                        const lock = library.lockState(self.paths.state.slice()) catch return self.sayError();
                        defer sys.close(lock);
                        _ = links_mod.remove(scratch.allocator(), self.paths.links.slice(), id) catch return self.sayError();
                    }
                }
                // What was learned of a new one meanwhile goes too.
                self.refresh();
                for (a.ids[0..a.len], a.new[0..a.len]) |id, new| if (new and !self.isDownloading(id)) {
                    _ = model.forget(scratch.allocator(), &self.paths, id) catch return self.sayError();
                };
                self.refresh();
            },
            .removed => |r| {
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                {
                    const lock = library.lockState(self.paths.state.slice()) catch return self.sayError();
                    defer sys.close(lock);
                    links_mod.restore(scratch.allocator(), self.paths.links.slice(), r.before, r.id) catch return self.sayError();
                }
                self.refresh();
            },
        }
        self.dirty = true;
    }

    fn setSpeed(self: *App, speed: library.Speed) void {
        const Change = struct {
            fn apply(new: library.Speed, lib: *library.Library) void {
                lib.speed = new;
            }
        };
        if (self.view) |v| if (v.lib.speed == speed) return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const lib = model.changeSettings(scratch.allocator(), &self.paths, speed, Change.apply) catch return self.sayError();
        var a: [24]u8 = undefined;
        const running = if (self.downloading_id != null) " The one that is running keeps its speed." else "";
        switch (speed) {
            .full => self.say("Downloads go as fast as they can.{s}", .{running}, null),
            .half => self.say("Downloads take {s} a second, and leave the rest free.{s}", .{ progress.size(&a, lib.limit(.half).?), running }, null),
        }
        self.refresh();
    }

    fn setGroup(self: *App, group: order.Group) void {
        const Change = struct {
            fn apply(new: order.Group, lib: *library.Library) void {
                lib.group = new;
            }
        };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        _ = model.changeSettings(scratch.allocator(), &self.paths, group, Change.apply) catch return self.sayError();
        self.refresh();
    }

    /// Opens a folder, file or link the way the desktop does.
    fn open(self: *App, target: []const u8) void {
        const opener = spawn.onPath(env.environ, "xdg-open") orelse return self.say("xdg-open isn't installed.", .{}, null);
        var buf: [4200]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{target}, 0) catch return;
        const argv = [_][*:0]const u8{ opener.z(), z.ptr };
        const pid = spawn.spawn(opener.z(), &argv, .{ .environ = env.environ, .own_session = true }) catch return self.say("Couldn't open it.", .{}, null);
        self.children.append(self.gpa, pid) catch {};
    }

    fn paste(self: *App, to_search: bool) void {
        self.paste_to_search = to_search;
        if (!self.window.paste()) self.say("What is copied is not a link.", .{}, null);
    }

    fn pasted(self: *App, text: []const u8, dropped: bool) void {
        if (self.paste_to_search and !dropped) {
            // Closed before the text came: it was not meant as a link.
            if (self.search_open) {
                self.search.paste(self.gpa, oneLine(text));
                self.searchChanged();
            }
            return;
        }
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(self.gpa);
        var it = std.mem.tokenizeAny(u8, text, " \t\r\n,");
        while (it.next()) |w| {
            if (words.items.len >= 200) break;
            words.append(self.gpa, w) catch break;
        }
        if (words.items.len == 0) return self.say("Nothing is copied yet.", .{}, null);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const results = scratch.allocator().alloc(links_mod.Added, words.items.len) catch return;
        {
            const lock = library.lockState(self.paths.state.slice()) catch return self.sayError();
            defer sys.close(lock);
            links_mod.add(scratch.allocator(), self.paths.links.slice(), words.items, results) catch return self.sayError();
        }
        var added: usize = 0;
        var already: usize = 0;
        var refused: ?youtube.Problem = null;
        for (results) |r| switch (r) {
            .added => added += 1,
            .already => already += 1,
            .refused => |p| refused = p,
        };
        // Undo for a few; a long list added by mistake is for the trash.
        var back: Undo = .{ .added = .{ .ids = undefined, .new = undefined, .len = 0 } };
        for (results) |r| if (r == .added and added <= back.added.ids.len) {
            const a = &back.added;
            a.ids[a.len] = r.added;
            a.new[a.len] = self.video(r.added) == null;
            a.len += 1;
        };
        const undo: ?Undo = if (back.added.len > 0) back else null;
        const from = if (dropped) "" else " from the clipboard";
        if (added == 1) {
            self.say("Added{s}.", .{from}, undo);
        } else if (added > 1) {
            self.say("Added {d} videos{s}.", .{ added, from }, undo);
        } else if (already > 0) {
            self.say("It is in the list already.", .{}, null);
        } else if (refused) |p| {
            if (words.items.len == 1) self.say("This isn't a link to a YouTube video: {s}.", .{p.text()}, null) else self.say("There is no link to a YouTube video in this.", .{}, null);
        }
        if (added > 0) {
            if (self.search_open) self.closeSearch();
            self.go(.later);
            self.refresh();
        }
    }

    fn play(self: *App, id: Id) void {
        const v = self.video(id) orelse return;
        const file = v.file orelse return self.say("It isn't downloaded yet.", .{}, null);
        if (self.player != null) return;
        if (!library.fileThere(file)) {
            self.say("The file isn't there any more; download it again.", .{}, null);
            self.refresh();
            return;
        }
        self.player = player_mod.Player.open(self.gpa, &self.renderer, self.window, &self.fonts, file, v.position, v.title, self.subs_on, self.view.?.lib.volume) catch {
            self.say("{f}", .{&why.Why.last}, null);
            return;
        };
        self.playing_id = id;
        self.last_saved = sys.monoNs();
        self.last_saved_pos = v.position;
        self.last_saved_vol = self.view.?.lib.volume;
        self.window.setFilm(true);
        _ = self.ui.leave();
        self.ui.controls.reset();
        self.window.setAppCursor(.default);
        self.dirty = true;
    }

    /// T: the window takes the video's shape (no black bands), only ever getting smaller, so
    /// it stays on the screen. T again goes back, unless the window was resized since.
    fn fitToVideo(self: *App, p: *player_mod.Player) void {
        const win = self.window;
        // Fullscreen, maximized or snapped, the desktop decides the size: T does nothing (and
        // the size to go back to is kept for when it floats again).
        if (!win.floating()) return;
        const v = p.videoSize();
        const w = win.width;
        const h = win.height;
        const size = self.fit.toggle(.{ w, h }, v, .{ window_mod.min_width, window_mod.min_height }, win.scale) orelse return;
        if (self.fit.made == null) return self.fitBack(size);
        log.eventf("window.fit", "{d}x{d} -> {d}x{d} video={d}x{d} rows={d}", .{ w, h, size[0], size[1], v.?.w, v.?.h, v.?.rows });
        _ = win.setSize(size[0], size[1]);
    }

    /// The player closed: remember where it stopped, and if it reached the end, move the video
    /// to Watched (with undo).
    fn playerClosed(self: *App) void {
        const p = self.player orelse return;
        const id = self.playing_id.?;
        const position = p.position();
        const finished = p.finished();
        const volume = p.volume;
        self.subs_on = p.subtitlesOn();
        p.close();
        // libmpv's decoders and buffers are freed now: give the memory back to the system.
        _ = malloc_trim(0);
        self.player = null;
        self.playing_id = null;
        self.window.setFilm(false);
        // Closing down (or the compositor is gone): record the place, ask nothing of the window.
        const live = self.running and !self.window.broken;
        if (live) {
            if (self.window.states.fullscreen) self.window.setFullscreen(false);
            // The size from before T comes back now, or once the window floats again.
            self.fitBack(self.fit.closed(.{ self.window.width, self.window.height }, self.window.floating()));
        }
        const Change = struct {
            position: f64,
            finished: bool,
            volume: f64,
            /// Whether it was in To watch before (only then is "Finished" news, with an undo).
            was_new: bool = false,
            fn apply(c: *@This(), lib: *library.Library, v: *library.Video) void {
                lib.setVolume(c.volume);
                c.was_new = v.watched == null;
                if (c.finished) {
                    v.position = 0;
                    if (v.watched == null) v.watched = library.clock();
                } else v.position = c.position;
            }
        };
        var ch: Change = .{ .position = position, .finished = finished, .volume = volume };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        _ = model.change(scratch.allocator(), &self.paths, id, &ch, Change.apply) catch return self.sayError();
        if (!live) return;
        if (finished and ch.was_new) {
            self.say("Finished, and marked as watched. The file is kept for 14 days.", .{}, .{ .watched = .{ .id = id, .position = position } });
        } else if (!finished and position > 5) {
            var buf: [16]u8 = undefined;
            self.say("Saved your place: {s}", .{progress.clock(&buf, @intFromFloat(position))}, null);
        }
        self.refresh();
    }

    /// Back to the size from before T, if the fit says so.
    fn fitBack(self: *App, to: ?Fit.Size) void {
        const size = to orelse return;
        log.eventf("window.fit_back", "{d}x{d} -> {d}x{d}", .{ self.window.width, self.window.height, size[0], size[1] });
        _ = self.window.setSize(size[0], size[1]);
    }

    // -----------------------------------------------------------------------------------------
    // Rows for the screen.

    fn otherDownload(self: *App) ?[]const u8 {
        const now = sys.monoNs();
        if (self.other_at == 0 or now -% self.other_at >= 500 * std.time.ns_per_ms) {
            self.other_at = now;
            self.other_len = if (library.downloading(self.paths.state.slice(), &self.other_buf)) |o| o.len else 0;
        }
        return if (self.other_len == 0) null else self.other_buf[0..self.other_len];
    }

    /// The videos of a place, or what a search found in it (`Watch later`, `Downloaded` and `Watched` are searched together,
    /// the trash on its own).
    fn listOf(self: *App, view: *const model.View) []const model.Row {
        const q = self.query();
        if (self.tab == .trash) return if (q.len > 0) self.found(view, view.removed, q) else view.removed;
        if (q.len > 0) return self.found(view, view.rows, q);
        return if (self.tab == .watched) view.rows[view.to_watch..] else view.rows[0..view.to_watch];
    }

    /// Begun, and its file is here.
    fn begun(v: *const library.Video) bool {
        return v.file != null and v.watched == null and v.position > 5;
    }

    /// What the window shows: the shelf of what was begun (at most `most`), and the others.
    fn rows(self: *App, arena: std.mem.Allocator, most: usize) struct { shelf: []ui_mod.Row, others: []ui_mod.Row } {
        const view = self.view orelse return .{ .shelf = &.{}, .others = &.{} };
        const now = library.clock();
        const searching = self.query().len > 0;
        const grid = view.lib.view == .grid;
        var shelf: std.ArrayList(ui_mod.Row) = .empty;
        var out: std.ArrayList(ui_mod.Row) = .empty;
        var previous: ?order.Heading = null;
        const other = self.otherDownload();
        self.snapshot_lock.lock();
        const snap = self.snapshot;
        self.snapshot_lock.unlock();
        for (self.listOf(&view)) |*row| {
            const v = view.videoOf(row) orelse continue;
            if ((self.tab == .downloaded or self.here) and !searching and v.file == null) continue;
            if (self.tab == .trash) {
                out.append(arena, self.trashRow(arena, row, v, now)) catch {};
                continue;
            }
            const made = self.rowOf(arena, row, v, now, snap, other);
            if (self.tab == .later and !searching and shelf.items.len < most and begun(v)) {
                shelf.append(arena, made) catch {};
                continue;
            }
            out.append(arena, made) catch {};
            if (searching) continue;
            const r = &out.items[out.items.len - 1];
            // Cards have no groups: a line of them would end half empty at each.
            if (self.tab == .later and !grid) if (order.heading(row.item, view.lib.group, now, self.offset)) |h| {
                if (previous == null or !h.eql(previous.?)) r.heading = h.words();
                previous = h;
                continue;
            };
            if (out.items.len == 1 and shelf.items.len > 0) r.heading = "The others";
        }
        return .{ .shelf = shelf.items, .others = out.items };
    }

    /// What every video has: its name, picture and length.
    fn common(self: *App, arena: std.mem.Allocator, row: *const model.Row, v: *const library.Video) ui_mod.Row {
        var r: ui_mod.Row = .{ .id = row.id, .title = v.title, .about = v.channel };
        if (row.entry) |e| r.note = e.note;
        if (self.thumbs.get(row.id)) |t| r.thumb = t.texture;
        if (v.duration) |d| r.length = clockText(arena, d);
        if (!v.hasDetails()) {
            r.title = std.fmt.allocPrint(arena, "youtu.be/{s}", .{&row.id}) catch "";
            r.untitled = true;
        }
        return r;
    }

    fn rowOf(self: *App, arena: std.mem.Allocator, row: *const model.Row, v: *const library.Video, now: i64, snap: ?Snapshot, other: ?[]const u8) ui_mod.Row {
        const id = row.id;
        var r = self.common(arena, row, v);
        var size_buf: [24]u8 = undefined;
        const size: ?[]const u8 = if (v.size) |s| progress.size(&size_buf, s) else null;
        const running = if (snap) |s| std.mem.eql(u8, &s.id, &id) else false;
        var queued = false;
        for (self.download_queue.items) |waiting| queued = queued or std.mem.eql(u8, &waiting, &id);
        // A download (running or waiting) shows first, whatever else the video is: its Stop
        // must stay reachable.
        if (running) {
            const s = snap.?;
            const part: f32 = if (s.total > 0) @floatCast(@as(f64, @floatFromInt(s.done)) / @as(f64, @floatFromInt(s.total))) else 0;
            r.about = progressWords(arena, s);
            r.note = "";
            r.button = .{ .icon = .stop, .ring = .{ .part = part, .moving = true }, .tip = "Stop", .action = .{ .stop = id } };
        } else if (queued) {
            r.about = if (self.updating()) "Waits until yt-dlp is updated" else "Waits for the download before it";
            r.note = "";
            r.button = .{ .icon = .stop, .ring = .{ .part = 0, .moving = false }, .tip = "Don't download it", .action = .{ .stop = id } };
        } else if (v.watched != null) {
            r.about = about(arena, v.channel, watchedWords(arena, v, now));
            r.button = if (v.file != null) .{ .icon = .play, .main = true, .tip = "Play", .action = .{ .play = id } } else .{ .icon = .arrow, .tip = "Download", .action = .{ .download = id } };
        } else if (other != null and std.mem.eql(u8, other.?, &id)) {
            r.about = "Downloading in a terminal";
        } else if (self.fetching.contains(id) and !v.hasDetails()) {
            r.about = r.title;
            r.title = "Looking it up…";
            r.fetching = true;
        } else if (v.problem) |p| {
            r.warn = true;
            if (!v.transient and !v.hasDetails()) r.title = "Video not available";
            r.about = if (v.transient) p else std.fmt.allocPrint(arena, "YouTube says: {s}", .{p}) catch "";
            r.button = .{ .icon = .again, .tip = "Ask YouTube again", .action = .{ .retry = id } };
        } else if (v.live) {
            r.about = about(arena, v.channel, "It is live, or begins later. Download it when it is over");
        } else if (v.file != null) {
            r.about = about(arena, v.channel, size orelse "");
            const tip = if (begun(v)) std.fmt.allocPrint(arena, "Continue at {s}", .{clockText(arena, @intFromFloat(v.position))}) catch "Play" else "Play";
            r.button = .{ .icon = .play, .main = true, .tip = tip, .action = .{ .play = id } };
            if (begun(v)) if (v.duration) |d| if (d > 0) {
                r.seen = @floatCast(@min(1, v.position / @as(f64, @floatFromInt(d))));
                r.length = std.fmt.allocPrint(arena, "{s} left", .{clockText(arena, d -| @as(u64, @intFromFloat(v.position)))}) catch r.length;
            };
        } else if (v.partial) |f| {
            const words = if (size) |s| std.fmt.allocPrint(arena, "stopped at {d}% of {s}", .{ @as(u32, @intFromFloat(@floor(f * 100))), s }) catch "" else "stopped";
            r.about = about(arena, v.channel, words);
            r.button = .{ .icon = .arrow, .ring = .{ .part = f, .moving = false }, .tip = "Download the rest", .action = .{ .download = id } };
        } else {
            r.about = about(arena, v.channel, if (size) |s| std.fmt.allocPrint(arena, "about {s}", .{s}) catch "" else "");
            r.button = .{ .icon = .arrow, .tip = "Download", .action = .{ .download = id } };
        }
        // The menu: only the open one is drawn, so only it is made.
        if (!self.menuOpenFor(id)) return r;
        var menu: std.ArrayList(ui_mod.MenuItem) = .empty;
        if (running or queued) {
            menu.append(arena, .{ .icon = .stop, .words = "Stop the download", .action = .{ .stop = id } }) catch {};
        } else if (v.file != null) {
            menu.append(arena, .{ .icon = .play, .words = if (begun(v)) "Continue" else "Play", .action = .{ .play = id } }) catch {};
        } else if (v.problem == null and !v.live and !r.fetching) {
            menu.append(arena, .{ .icon = .down, .words = "Download", .action = .{ .download = id } }) catch {};
        }
        // YouTube's answers change (a video made public again, a refusal that passed).
        if (v.problem != null) menu.append(arena, .{ .icon = .again, .words = "Ask YouTube again", .action = .{ .retry = id } }) catch {};
        if (v.watched != null) {
            menu.append(arena, .{ .icon = .later, .words = "Watch again", .action = .{ .unwatch = id } }) catch {};
        } else if (!running and !queued) {
            // Not while it downloads: among the watched its Stop would be out of sight.
            menu.append(arena, .{ .icon = .eye, .words = "Mark as watched", .action = .{ .mark_watched = id } }) catch {};
        }
        menu.append(arena, .{ .icon = .outside, .words = "Open on YouTube", .action = .{ .open_page = id } }) catch {};
        const file = v.file != null and !running;
        if (file) menu.append(arena, .{ .icon = .down, .words = "Delete the download", .action = .{ .delete_file = id }, .separator_before = true }) catch {};
        menu.append(arena, .{ .icon = .trash, .words = "Move to trash", .action = .{ .remove = id }, .separator_before = !file }) catch {};
        r.menu = menu.items;
        return r;
    }

    /// The trash: videos whose link was taken out, until the 14-day rule forgets them.
    fn trashRow(self: *App, arena: std.mem.Allocator, row: *const model.Row, v: *const library.Video, now: i64) ui_mod.Row {
        const id = row.id;
        var r = self.common(arena, row, v);
        const left = library.keep_days * library.day_seconds - (now -| (v.missing orelse now));
        r.about = about(arena, v.channel, inDays(arena, "Gone for good", left));
        r.button = .{ .words = "Put back", .action = .{ .put_back = id } };
        if (!self.menuOpenFor(id)) return r;
        var menu: std.ArrayList(ui_mod.MenuItem) = .empty;
        menu.append(arena, .{ .icon = .again, .words = "Put back", .action = .{ .put_back = id } }) catch {};
        menu.append(arena, .{ .icon = .outside, .words = "Open on YouTube", .action = .{ .open_page = id } }) catch {};
        menu.append(arena, .{ .icon = .trash, .words = "Delete for good", .action = .{ .forget = id }, .separator_before = true }) catch {};
        r.menu = menu.items;
        return r;
    }

    /// "Blender · 155 MB", or only one of the two.
    fn about(arena: std.mem.Allocator, channel: []const u8, words: []const u8) []const u8 {
        if (channel.len == 0) return arena.dupe(u8, words) catch "";
        if (words.len == 0) return channel;
        return std.fmt.allocPrint(arena, "{s} · {s}", .{ channel, words }) catch channel;
    }

    fn inDays(arena: std.mem.Allocator, what: []const u8, seconds: i64) []const u8 {
        const days = @divFloor(seconds +| (library.day_seconds - 1), library.day_seconds);
        if (days <= 1) return std.fmt.allocPrint(arena, "{s} within a day", .{what}) catch what;
        return std.fmt.allocPrint(arena, "{s} in {d} days", .{ what, days }) catch what;
    }

    fn watchedWords(arena: std.mem.Allocator, v: *const library.Video, now: i64) []const u8 {
        if (v.file == null) return if (v.deleted != null) "The file is deleted" else "";
        return inDays(arena, "The file is deleted", (library.fileDeadline(v) orelse now) -| now);
    }

    fn menuOpenFor(self: *const App, id: Id) bool {
        const open_for = self.ui.menu_for orelse return false;
        return std.mem.eql(u8, &open_for, &id);
    }

    fn screen(self: *App, arena: std.mem.Allocator, w: f32) ui_mod.Screen {
        const lib: ?*const library.Library = if (self.view) |*v| &v.lib else null;
        const q = self.query();
        const view = if (lib) |l| l.view else .list;
        const side = if (lib) |l| l.side else true;
        // yt-dlp's version, asked for once, when the options first open.
        if (self.ui.settings_open and !self.ytdlp_asked) self.startTools(.version);
        const lists = self.rows(arena, self.ui.columns(w, side));
        var counts: [std.enums.values(ui_mod.Tab).len]usize = @splat(0);
        // How many of those shown have a file here, and how big those are.
        var disk: u64 = 0;
        if (self.view) |*v| {
            for (v.rows[0..v.to_watch]) |*row| if (v.videoOf(row)) |x| {
                counts[@backingInt(ui_mod.Tab.downloaded)] += @intFromBool(x.file != null);
            };
            counts[@backingInt(ui_mod.Tab.later)] = v.to_watch;
            counts[@backingInt(ui_mod.Tab.watched)] = v.rows.len - v.to_watch;
            counts[@backingInt(ui_mod.Tab.trash)] = v.removed.len;
            for (self.listOf(v)) |*row| if (v.videoOf(row)) |x| if (x.file != null) {
                disk += x.size orelse 0;
            };
        }
        const n = lists.shelf.len + lists.others.len;
        var size_buf: [24]u8 = undefined;
        return .{
            .shelf = lists.shelf,
            .rows = lists.others,
            .words = if (q.len > 0 and n > 0) std.fmt.allocPrint(arena, "{d} found", .{n}) catch "" else "",
            .tab = self.tab,
            .here = self.here,
            .name = if (!self.search_open) self.tab.name() else if (self.tab == .trash) "Search the trash" else "Search",
            .counts = counts,
            .search = if (self.search_open) .{ .text = self.search.text(), .caret = self.search.caret, .picked = self.search.range() } else null,
            .empty = if (self.problem) |p| .{ .title = "The list can't be read", .words = p } else if (q.len > 0) .{
                .title = "Nothing found",
                .words = std.fmt.allocPrint(arena, "No video has “{s}” in its title, channel or note.", .{q}) catch "",
            } else switch (self.tab) {
                .later => if (self.here) .{ .title = "Nothing downloaded" } else .{ .title = "Nothing to watch yet", .words = "Copy a YouTube link, then click the paste icon or press Ctrl+V." },
                .downloaded => .{ .title = "Nothing downloaded" },
                .watched => .{ .title = "Nothing watched yet" },
                .trash => .{ .title = "The trash is empty" },
            },
            .side = side,
            .view = view,
            .now = self.running_download(arena),
            .foot = if (disk > 0)
                std.fmt.allocPrint(arena, "{d} video{s} · {s} on this PC", .{ n, if (n == 1) "" else "s", progress.size(&size_buf, disk) }) catch ""
            else
                std.fmt.allocPrint(arena, "{d} video{s}", .{ n, if (n == 1) "" else "s" }) catch "",
            .speed = if (lib) |l| l.speed else .full,
            .group = if (lib) |l| l.group else .none,
            .ytdlp_words = self.ytdlp_words[0..self.ytdlp_words_len],
            .ytdlp_busy = self.tools_thread != null,
            .toast = self.toast,
            .floating = self.window.framed(),
            .active = self.window.states.activated,
            .maximized = self.window.states.maximized,
        };
    }

    /// The download that runs, for the card under the places.
    fn running_download(self: *App, arena: std.mem.Allocator) @FieldType(ui_mod.Screen, "now") {
        self.snapshot_lock.lock();
        const snap = self.snapshot;
        self.snapshot_lock.unlock();
        const s = snap orelse return null;
        const v = self.video(s.id) orelse return null;
        const waiting = self.download_queue.items.len;
        return .{
            .heading = if (waiting > 0) std.fmt.allocPrint(arena, "Downloading, {d} waiting", .{waiting}) catch "Downloading" else "Downloading",
            .title = if (v.hasDetails()) v.title else "Looking it up…",
            .part = if (s.total > 0) @floatCast(@as(f64, @floatFromInt(s.done)) / @as(f64, @floatFromInt(s.total))) else 0,
            .left = blk: {
                const left = timeLeft(arena, s);
                // It begins a line here.
                break :blk if (std.mem.startsWith(u8, left, "less")) "Less than a minute left" else left;
            },
        };
    }

    // -----------------------------------------------------------------------------------------
    // The loop.

    fn draw(self: *App) void {
        self.trim_at = sys.monoNs() + 2 * std.time.ns_per_s;
        // Every frame, the player's too: lines it shaped (its clock, the seek bar's tooltip) are
        // forgotten once unused, not kept until the list draws again.
        self.fonts.nextFrame();
        const frame = self.window.begin();
        _ = self.frame_arena.reset(.retain_capacity);
        const arena = self.frame_arena.allocator();
        const now = sys.monoNs();
        self.painter.reset(frame.scale);
        // Moved to a screen of another scale: the pictures are made again at its size (from the
        // cache on disk), the old ones shown meanwhile.
        const tw = thumbs.widthFor(frame.scale);
        if (tw != self.thumb_width) {
            self.thumb_width = tw;
            var it = self.thumbs.valueIterator();
            while (it.next()) |t| if (t.state == .ready) {
                t.state = .wanted;
            };
            self.wantThumbs();
        }
        if (self.ui.sign == 0 or self.sign_scale != frame.scale) self.makeSign(frame.scale);
        const m: f32 = @floatFromInt(self.window.marginNow());
        self.painter.dx = m;
        self.painter.dy = m;
        const w: f32 = @floatFromInt(self.window.width);
        const h: f32 = @floatFromInt(self.window.height);
        if (self.player) |p| {
            p.accent = self.ui.pal.film_hot;
            p.draw(&self.painter, &self.ui.icons, w, h, now, self.window.framed());
            if (hits_file) |path| self.dumpPlayerHits(arena, path, p);
        } else {
            ui_mod.Ui.drawWindow(&self.painter, w, h, self.window.framed(), self.ui.pal.bg);
            const s = self.screen(arena, w);
            const hand = self.ui.hand;
            self.ui.draw(&self.painter, &s, w, h, now);
            // Something else came under a pointer that stayed still.
            if (self.ui.hand != hand) self.window.setAppCursor(if (self.ui.hand) .pointer else .default);
            if (hits_file) |path| self.dumpHits(arena, path);
            self.wantLarge(self.ui.cards.items);
        }
        // If a glyph atlas filled up on the way, every glyph and icon of this frame gets its place
        // again before anything is shown.
        self.fonts.settle(&self.painter, &self.ui.icons);
        self.fonts.upload(&self.renderer);
        if (self.player) |p| p.render(frame.w, frame.h);
        self.renderer.draw(&self.painter, frame.w, frame.h, gfx.clear);
        self.window.present(gfx.window_radius);
        if (self.player) |p| p.presented();
        self.dirty = if (self.player) |p| p.animating else self.ui.animating;
    }

    /// The app's sign in the title bar, made for the size it has there.
    /// AFTER ZUI 0.5.0: `zui.icon` draws the SVG itself; `tape.png` and this go.
    fn makeSign(self: *App, scale: f32) void {
        self.sign_scale = scale;
        var pic = zui.draw.png.decode(self.gpa, @embedFile("tape.png")) catch return;
        defer pic.deinit(self.gpa);
        const small = thumbs.shrink(self.gpa, pic.rgba, pic.width, pic.height, @intFromFloat(@round(20 * scale))) catch return;
        defer self.gpa.free(small.pixels);
        if (self.ui.sign != 0) self.renderer.deleteTexture(self.ui.sign);
        self.ui.sign = self.renderer.texture(small.w, small.h, .rgba, small.pixels);
    }

    /// For the window tests: where every button is, as JSON lines, after each frame.
    fn dumpHits(self: *App, arena: std.mem.Allocator, path: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        for (self.ui.hits.items) |hit| {
            const a = hit.action orelse continue;
            const id: []const u8 = switch (a) {
                inline else => |payload| if (@TypeOf(payload) == Id) &payload else "",
            };
            // One of a few: which one is part of its name.
            const which: []const u8 = switch (a) {
                inline .go, .view, .speed, .group => |x| @tagName(x),
                else => "",
            };
            out.print(arena, "{{\"action\":\"{s}{s}{s}\",\"id\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1},\"w\":{d:.1},\"h\":{d:.1}}}\n", .{ @tagName(a), if (which.len > 0) "_" else "", which, id, hit.rect.x, hit.rect.y, hit.rect.w, hit.rect.h }) catch return;
        }
        private_file.replace(path, out.items) catch {};
    }

    fn dumpPlayerHits(self: *App, arena: std.mem.Allocator, path: []const u8, p: *player_mod.Player) void {
        _ = self;
        var out: std.ArrayList(u8) = .empty;
        for (p.hits.items) |hit| {
            out.print(arena, "{{\"action\":\"player_{s}\",\"id\":\"\",\"x\":{d:.1},\"y\":{d:.1},\"w\":{d:.1},\"h\":{d:.1}}}\n", .{ @tagName(hit.what), hit.rect.x, hit.rect.y, hit.rect.w, hit.rect.h }) catch return;
        }
        // `time` is what the seek bar shows (a seek's place until mpv is there), `mpv_time` mpv's;
        // `nudge` the seconds on the ±badge (negative: back), 0 when none shows.
        const nudge: f64 = if (p.nudge) |n| (if (n.forward) n.seconds else -n.seconds) else 0;
        out.print(arena, "{{\"action\":\"player_state\",\"id\":\"\",\"time\":{d:.2},\"mpv_time\":{d:.2},\"duration\":{d:.2},\"paused\":{},\"loaded\":{},\"chapters\":{d},\"subs\":{d},\"subs_on\":{},\"volume\":{d:.1},\"muted\":{},\"shown\":{d:.2},\"failed\":{},\"nudge\":{d:.0},\"speed\":{d:.2},\"mpv_speed\":{d:.2},\"speed_open\":{},\"x\":0,\"y\":0,\"w\":0,\"h\":0}}\n", .{ p.shownTime(), p.time, p.duration, p.paused, p.loaded, p.chapters.items.len, p.sub_tracks, p.subs_on, p.volume, p.muted, p.shown, p.failed != null, nudge, p.speed, p.mpvSpeed(), p.speed_open }) catch return;
        private_file.replace(path, out.items) catch {};
    }

    fn handle(self: *App, input: window_mod.Input) void {
        if (hits_file != null) switch (input) {
            .button => |b| log.eventf("test.button", "{d} {s} at {d:.0},{d:.0} player={}", .{ b.button, if (b.pressed) "down" else "up", b.x, b.y, self.player != null }),
            else => {},
        };
        // Ctrl+Q and Ctrl+W close the window from anywhere, the player too (Caps Lock or not).
        if (input == .key and input.key.pressed and input.key.ctrl and
            (input.key.shortcut == 'q' or input.key.shortcut == 'w'))
        {
            self.running = false;
            return;
        }
        if (input == .resized) self.fitBack(self.fit.resized(.{ self.window.width, self.window.height }, self.window.floating()));
        if (self.player) |p| {
            switch (p.handle(input, self.window)) {
                .none => {},
                .redraw => self.dirty = true,
                .close => self.playerClosed(),
                .fullscreen => self.window.setFullscreen(!self.window.states.fullscreen),
                .move => self.window.startMove(),
                .minimize => self.window.minimize(),
                .maximize => self.window.toggleMaximized(),
                .shut => self.running = false,
                .fit => self.fitToVideo(p),
            }
            if (input == .close) self.running = false;
            return;
        }
        switch (input) {
            .motion => |m| {
                const r = self.ui.motion(m.x, m.y);
                self.respond(r);
            },
            .leave => self.respond(self.ui.leave()),
            .button => |b| {
                if (b.button == window_mod.button_back and b.pressed) {
                    if (self.search_open) self.closeSearch() else if (self.tab != .later) self.go(.later);
                    return;
                }
                const right = b.button == window_mod.button_right;
                if (b.button != window_mod.button_left and !right) return;
                const r = self.ui.button(b.x, b.y, b.pressed, right);
                self.respond(r);
            },
            .scroll => |s| self.respond(self.ui.wheel(s.dy, s.wheel, sys.monoNs())),
            .key => |k| if (k.pressed) self.key(k),
            .focus, .resized => self.dirty = true,
            .text => |t| self.pasted(t.bytes, t.dropped),
            .close => self.running = false,
        }
    }

    fn respond(self: *App, r: ui_mod.Ui.Response) void {
        if (r.redraw) self.dirty = true;
        if (r.move_window) self.window.startMove();
        if (r.maximize) self.window.toggleMaximized();
        if (r.cursor_pointer) |hand| self.window.setAppCursor(if (hand) .pointer else .default);
        if (r.action) |a| self.act(a);
    }

    fn key(self: *App, k: window_mod.Key) void {
        const xk = keysyms;
        self.dirty = true;
        // The key's own letter: neither Caps Lock nor another layout turns the shortcuts off.
        const sym = k.shortcut;
        if (k.ctrl and sym == 'f') return self.openSearch();
        if (k.ctrl and sym == 'd') return if (!k.repeat) self.act(.{ .go = if (self.tab == .downloaded and !self.search_open) .later else .downloaded });
        if (self.search_open) {
            if (k.ctrl and !k.alt and sym == 'u') return self.clearSearch();
            if (self.searchKey(&k)) return;
        } else if (!k.ctrl and !k.alt and k.sym == '/') return self.openSearch();
        if (k.ctrl and sym == 'v') {
            if (!k.repeat) self.paste(self.search_open);
            return;
        }
        if (k.ctrl and (sym == 'q' or sym == 'w')) {
            self.running = false;
            return;
        }
        if ((k.ctrl and sym == 'r') or sym == xk.F5) {
            self.refresh();
            self.fetchMissing(true);
            return;
        }
        switch (k.sym) {
            xk.Escape => if (!self.ui.escape() and self.search_open) self.closeSearch(),
            xk.Page_Down, ' ' => self.ui.scroll.by(self.ui.pageHeight(), sys.monoNs()),
            xk.Page_Up => self.ui.scroll.by(-self.ui.pageHeight(), sys.monoNs()),
            xk.Down => self.ui.scroll.by(60, sys.monoNs()),
            xk.Up => self.ui.scroll.by(-60, sys.monoNs()),
            xk.Home => self.ui.scroll.to(0, sys.monoNs()),
            xk.End => self.ui.scroll.to(1e9, sys.monoNs()),
            // The next place, and with Shift the one before.
            xk.Tab, xk.ISO_Left_Tab => {
                const n = std.enums.values(ui_mod.Tab).len;
                const back = k.shift or k.sym == xk.ISO_Left_Tab;
                self.act(.{ .go = @fromBackingInt(@intCast((@backingInt(self.tab) + @as(usize, if (back) n - 1 else 1)) % n)) });
            },
            else => {},
        }
    }

    fn handleMessage(self: *App, m: Message) void {
        switch (m) {
            // Soon, not now: details arrive many a second for a long list, and each reload
            // reads the whole list; the write that came with it (seen by inotify) joins in too.
            .reload => if (self.refresh_due == null) {
                self.refresh_due = sys.monoNs() + 100 * std.time.ns_per_ms;
            },
            .tools_done => self.toolsDone(),
            .details_done => {
                if (self.details_thread) |t| t.join();
                self.details_thread = null;
                self.fetching.clearRetainingCapacity();
                self.refresh();
            },
            // Drawn only where it shows: not behind the player. The card under the places shows it even
            // where the video itself is scrolled away.
            .progress => if (self.player == null) {
                self.dirty = true;
            },
            .download_done => |end| self.downloadEnded(end),
            .thumb => |t| {
                defer if (self.thumbs_left) self.wantThumbs();
                const entry = self.thumbs.getPtr(t.id) orelse {
                    if (t.picture) |pic| self.gpa.free(pic.pixels);
                    return;
                };
                if (t.picture) |pic| {
                    defer self.gpa.free(pic.pixels);
                    _ = self.window.begin();
                    // Made again for a new scale: the old one goes.
                    if (entry.texture != 0) self.renderer.deleteTexture(entry.texture);
                    entry.texture = self.renderer.texture(pic.w, pic.h, .rgba, pic.pixels);
                    entry.state = .ready;
                    // Made for another scale or place than it has now: shown, and made again.
                    if (t.width != self.widthOf(entry)) {
                        entry.state = .wanted;
                        self.wantThumbs();
                    }
                } else {
                    entry.state = .failed;
                    // Offline, perhaps: try again in a while. A video without one: never.
                    entry.retry_at = if (t.for_good) 0 else sys.monoNs() + 10 * 60 * std.time.ns_per_s;
                }
                // Drawn again only if it shows: the thumbnails of a long list come in for a
                // minute or more, mostly for rows out of sight (or behind the player).
                if (self.player == null and self.ui.shows(t.id)) self.dirty = true;
            },
        }
    }

    fn readInotify(self: *App) void {
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = sys.read(self.inotify, &buf) catch return;
            if (n == 0) return;
            var at: usize = 0;
            while (at + @sizeOf(linux.inotify_event) <= n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[at]));
                const name_bytes = buf[at + @sizeOf(linux.inotify_event) ..][0..ev.len];
                const name = std.mem.sliceTo(name_bytes, 0);
                const target = self.links_target[0..self.links_target_len];
                if (std.mem.eql(u8, name, "links.jsonc") or std.mem.eql(u8, name, "state.json") or
                    (target.len > 0 and std.mem.eql(u8, name, target)))
                {
                    // Soon, not now: a burst of writes is one reload.
                    if (self.refresh_due == null) self.refresh_due = sys.monoNs() + 150 * std.time.ns_per_ms;
                }
                at += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
    }

    fn watchFiles(self: *App) void {
        const fd = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return;
        self.inotify = @intCast(fd);
        const mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE;
        // The first time, its folder isn't there yet: made now, so the watch holds (tape would
        // make it for the first link anyway).
        if (self.paths.links.parent()) |folder| sys.makePath(folder, 0o700) catch {};
        const dirs = [_][]const u8{ self.paths.links.parent() orelse "", self.paths.state.slice() };
        for (dirs) |d| {
            const p = sys.Path.from(d) catch continue;
            _ = linux.inotify_add_watch(self.inotify, p.z(), mask);
        }
        // The links file may be a link into a dotfiles folder: watch where it really is too.
        var real: [4096]u8 = undefined;
        const fdl = sys.open(self.paths.links.z(), .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch return;
        defer sys.close(fdl);
        const target = sys.pathOf(fdl, &real) catch return;
        const tp = sys.Path.from(target) catch return;
        const base = target[if (std.mem.findScalarLast(u8, target, '/')) |i| i + 1 else 0..];
        if (base.len <= self.links_target.len) {
            @memcpy(self.links_target[0..base.len], base);
            self.links_target_len = base.len;
        }
        if (tp.parent()) |folder| {
            const fp = sys.Path.from(folder) catch return;
            _ = linux.inotify_add_watch(self.inotify, fp.z(), mask);
        }
    }

    fn reap(self: *App) void {
        var i: usize = 0;
        while (i < self.children.items.len) {
            if (spawn.tryWait(self.children.items[i]) catch null) |_| {
                _ = self.children.swapRemove(i);
            } else i += 1;
        }
    }

    fn loop(self: *App) void {
        while (self.running and !self.window.broken) {
            while (self.window.next()) |input| self.handle(input);
            if (!self.running) break;
            if (self.player) |p| if (p.wants_frame) {
                self.dirty = true;
            };
            if (self.dirty and self.window.canDraw()) self.draw();
            // Handles what is already queued, claims the Wayland fd for reading and sends what
            // we wrote: `dispatch` after poll reads or gives it back.
            self.window.prepare();

            // How long to sleep. Animation is paced by the compositor's frame callbacks (on the
            // Wayland fd), not by a timer; a time already past only asks for a frame, so the
            // loop never spins while it can't draw (minimised, say).
            const now = sys.monoNs();
            var deadline: u64 = now + 60 * std.time.ns_per_s;
            if (self.trim_at) |t| {
                if (now >= t) {
                    self.trim_at = null;
                    _ = malloc_trim(0);
                } else deadline = @min(deadline, t);
            }
            const Wake = struct {
                fn at(app: *App, d: *u64, t: u64, n: u64) void {
                    if (t <= n) app.dirty = true else d.* = @min(d.*, t);
                }
            };
            // Tooltips are the list's: behind the player, its last pointer doesn't count.
            if (self.player == null) if (self.ui.tipDeadline()) |t| Wake.at(self, &deadline, t, now);
            if (self.player == null) if (self.ui.wake_at) |t| Wake.at(self, &deadline, t, now);
            if (self.window.repeatDeadline()) |t| deadline = @min(deadline, t);
            // Not while a video plays: closing it reloads anyway (and a due time left in the
            // past must not make the poll spin).
            if (self.player == null) if (self.refresh_due) |t| {
                deadline = @min(deadline, t);
            };
            if (self.toast) |t| {
                // Gone after 7 s (it has faded out by then): forget it, or its time would stay
                // a deadline in the past and the loop would spin.
                if (now -| t.since >= toast_ns) {
                    self.toast = null;
                    self.undo = null;
                    self.dirty = true;
                } else deadline = @min(deadline, t.since + toast_ns);
            }
            if (self.player) |p| if (p.deadline()) |t| Wake.at(self, &deadline, t, now);
            if (self.dirty and self.window.canDraw()) deadline = now;
            // `prepare` may have queued input (a frame-callback wait inside EGL can read it):
            // the fd won't say so, so don't sleep on it.
            if (self.window.hasInput()) deadline = now;
            var fds: [7]linux.pollfd = undefined;
            var n: usize = 0;
            fds[n] = .{ .fd = self.window.fd(), .events = self.window.pollEvents(), .revents = 0 };
            n += 1;
            fds[n] = .{ .fd = self.queue.wake_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
            fds[n] = .{ .fd = self.stop_signal, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
            fds[n] = .{ .fd = self.inotify, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
            if (self.window.transferFd()) |t| {
                fds[n] = .{ .fd = t, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            if (self.player) |p| {
                fds[n] = .{ .fd = p.wake_fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            const desk: ?usize = if (self.desk.fd >= 0) n else null;
            if (desk != null) {
                fds[n] = .{ .fd = self.desk.fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            sys.poll(fds[0..n], if (deadline > now) deadline - now else 0) catch {};
            self.window.dispatch(fds[0].revents);
            if (desk) |i| if (fds[i].revents != 0 and self.desk.again()) {
                self.ui.setLook(self.desk.now);
                self.dirty = true;
            };
            if (fds[1].revents != 0) {
                sys.drain(self.queue.wake_fd);
                while (self.queue.pop()) |m| self.handleMessage(m);
            }
            if (fds[2].revents != 0) {
                if (signals.take(self.stop_signal)) |_| self.running = false;
            }
            if (fds[3].revents != 0) self.readInotify();
            if (self.window.transferFd() != null) self.window.readTransfer();
            if (self.player) |p| {
                if (p.wake()) self.dirty = true;
                if (p.ended) {
                    self.playerClosed();
                } else if (later_save(self)) {
                    self.savePlace();
                }
            }
            const later = sys.monoNs();
            self.window.repeatNow(later);
            if (self.player == null) if (self.ui.tipDeadline()) |t| if (later >= t) {
                self.dirty = true;
            };
            if (self.player == null) {
                if (self.refresh_due) |t| if (later >= t) {
                    self.refresh_due = null;
                    // Both files as the view last saw them (tape's own write, reported after
                    // the reload that followed it): nothing to do.
                    if (!self.seen.current(&self.paths)) self.refresh();
                };
                // The day changes, files reach 14 days: look again now and then.
                if (later -| self.last_refresh > 10 * 60 * std.time.ns_per_s) self.refresh();
            }
            self.reap();
        }
    }

    /// While a video plays, its place is written down every 15 s, so a crash or a power cut
    /// loses little.
    fn later_save(self: *App) bool {
        return sys.monoNs() -| self.last_saved > 15 * std.time.ns_per_s;
    }

    fn savePlace(self: *App) void {
        const p = self.player orelse return;
        const id = self.playing_id orelse return;
        self.last_saved = sys.monoNs();
        const at = p.position();
        if (!p.loaded or at < 1) return;
        const Change = struct {
            position: f64,
            volume: f64,
            fn apply(c: *@This(), lib: *library.Library, v: *library.Video) void {
                v.position = c.position;
                lib.setVolume(c.volume);
            }
        };
        // Paused, or nothing new: no write (each is the whole records, synced to disk).
        if (!placeMoved(self.last_saved_pos, self.last_saved_vol, at, p.volume)) return;
        var ch: Change = .{ .position = at, .volume = p.volume };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        _ = model.change(scratch.allocator(), &self.paths, id, &ch, Change.apply) catch return;
        self.last_saved_pos = at;
        self.last_saved_vol = p.volume;
    }

    fn shutdown(self: *App) void {
        if (self.player) |_| self.playerClosed();
        // Stop the workers: a download keeps what it has (it carries on next time).
        if (self.download_thread) |t| {
            sys.wake(self.download_stop);
            t.join();
            // Its last message: record nothing more, the worker recorded the stop itself.
            while (self.queue.pop()) |m| switch (m) {
                .thumb => |th| if (th.picture) |pic| self.gpa.free(pic.pixels),
                else => {},
            };
        }
        if (self.details_thread) |t| {
            sys.wake(self.details_stop);
            t.join();
        }
        if (self.tools_thread) |t| {
            sys.wake(self.tools_stop);
            t.join();
        }
        if (self.thumb_thread) |t| {
            sys.wake(self.thumb_stop);
            t.join();
        }
        while (self.queue.pop()) |m| switch (m) {
            .thumb => |th| if (th.picture) |pic| self.gpa.free(pic.pixels),
            else => {},
        };
    }

    /// Frees what the app holds, after `shutdown` (the workers have ended). The window's GL
    /// context is still there.
    fn deinit(self: *App) void {
        _ = self.window.begin();
        var it = self.thumbs.valueIterator();
        while (it.next()) |t| if (t.texture != 0) self.renderer.deleteTexture(t.texture);
        if (self.ui.sign != 0) self.renderer.deleteTexture(self.ui.sign);
        self.desk.deinit();
        self.thumbs.deinit(self.gpa);
        self.fetching.deinit(self.gpa);
        self.asked.deinit(self.gpa);
        self.download_queue.deinit(self.gpa);
        self.children.deinit(self.gpa);
        self.arena.deinit();
        self.search_cache.arena.deinit();
        self.search.deinit(self.gpa);
        self.undo_arena.deinit();
        self.frame_arena.deinit();
        for ([_]sys.fd_t{ self.queue.wake_fd, self.thumb_queue.wake_fd, self.details_stop, self.tools_stop, self.download_stop, self.thumb_stop, self.inotify }) |fd| {
            if (fd >= 0) sys.close(fd);
        }
        self.fonts.deinit();
        self.renderer.deinit();
    }
};

/// The rows a search found, kept while what they came from stays: the view (`gen`), the tab
/// and the words. They point into the view's arena, so a new view clears them (`clear`).
const SearchCache = struct {
    arena: std.heap.ArenaAllocator,
    gen: u64 = 0,
    tab: ui_mod.Tab = .later,
    words: [Field.most]u8 = undefined,
    words_len: usize = 0,
    rows: ?[]const model.Row = null,

    fn get(self: *const SearchCache, gen: u64, tab: ui_mod.Tab, q: []const u8) ?[]const model.Row {
        const kept = self.rows orelse return null;
        if (self.gen != gen or self.tab != tab or !std.mem.eql(u8, self.words[0..self.words_len], q)) return null;
        return kept;
    }

    /// Where to make new rows: the kept ones go.
    fn begin(self: *SearchCache) std.mem.Allocator {
        self.rows = null;
        _ = self.arena.reset(.retain_capacity);
        return self.arena.allocator();
    }

    fn put(self: *SearchCache, gen: u64, tab: ui_mod.Tab, q: []const u8, made: []const model.Row) void {
        @memcpy(self.words[0..q.len], q);
        self.words_len = q.len;
        self.gen = gen;
        self.tab = tab;
        self.rows = made;
    }

    fn clear(self: *SearchCache) void {
        self.rows = null;
        _ = self.arena.reset(.free_all);
    }
};

/// How the details of a batch are written: the first soon after it comes back (the list fills
/// in at once), then at most every 2 s (each write is all the records, synced to disk).
const WritePace = struct {
    /// When the oldest result not yet written came.
    waiting_since: ?u64 = null,
    written_at: ?u64 = null,

    const first_ns = 500 * std.time.ns_per_ms;
    const every_ns = 2 * std.time.ns_per_s;

    fn due(self: WritePace, now: u64) bool {
        const since = self.waiting_since orelse return false;
        if (self.written_at) |at| return now -| at >= every_ns;
        return now -| since >= first_ns;
    }

    fn wrote(self: *WritePace, now: u64) void {
        self.waiting_since = null;
        self.written_at = now;
    }
};

/// Whether the place in a video (or its volume) moved enough since the last write to be worth
/// another: a second or more, or any change of volume.
fn placeMoved(saved_pos: f64, saved_vol: f64, pos: f64, vol: f64) bool {
    return !(@abs(pos - saved_pos) < 1.0) or vol != saved_vol;
}

fn clockText(arena: std.mem.Allocator, seconds: u64) []const u8 {
    var buf: [16]u8 = undefined;
    return arena.dupe(u8, progress.clock(&buf, seconds)) catch "";
}

/// "37% of 420 MB · 4 min left".
fn progressWords(arena: std.mem.Allocator, s: Snapshot) []const u8 {
    if (s.finishing_len > 0) {
        return std.fmt.allocPrint(arena, "Almost there: {s}", .{finishingWords(s.finishing[0..s.finishing_len])}) catch "";
    }
    if (!s.began) return "Starting…";
    var a: [24]u8 = undefined;
    if (s.total == 0) return std.fmt.allocPrint(arena, "{s} so far", .{progress.size(&a, s.done)}) catch "";
    const pct: u32 = @intFromFloat(@floor(@as(f64, @floatFromInt(s.done)) * 100 / @as(f64, @floatFromInt(s.total))));
    const left = timeLeft(arena, s);
    return std.fmt.allocPrint(arena, "{d}% of {s}{s}{s}", .{ pct, progress.size(&a, s.total), if (left.len > 0) " · " else "", left }) catch "";
}

/// "4 min left", once its speed has settled.
fn timeLeft(arena: std.mem.Allocator, s: Snapshot) []const u8 {
    if (s.finishing_len > 0) return "Almost there";
    const speed = s.speed orelse return "";
    const since = s.first_progress orelse return "";
    if (s.total == 0 or sys.monoNs() -| since < 3 * std.time.ns_per_s) return "";
    const left = progress.secondsLeft(s.total -| s.done, speed) orelse return "";
    return leftWords(arena, left);
}

fn leftWords(arena: std.mem.Allocator, seconds: u64) []const u8 {
    if (seconds < 60) return "less than a minute left";
    const minutes = (seconds + 30) / 60;
    if (minutes < 60) return std.fmt.allocPrint(arena, "{d} min left", .{minutes}) catch "";
    return std.fmt.allocPrint(arena, "{d} h {d} min left", .{ minutes / 60, minutes % 60 }) catch "";
}

test "how long it still takes, in words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { u64, []const u8 }{ .{ 0, "less than a minute left" }, .{ 59, "less than a minute left" }, .{ 60, "1 min left" }, .{ 269, "4 min left" }, .{ 3590, "1 h 0 min left" }, .{ 5400, "1 h 30 min left" } }) |c|
        try std.testing.expectEqualStrings(c[1], leftWords(arena.allocator(), c[0]));
}

fn finishingWords(stage: []const u8) []const u8 {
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

extern "c" fn malloc_trim(pad: usize) c_int;

/// `$TAPE_HITS`: where the window tests read the buttons' places from.
var hits_file: ?[]const u8 = null;

pub const keysyms = struct {
    pub const Escape: u32 = 0xff1b;
    pub const Return: u32 = 0xff0d;
    pub const Tab: u32 = 0xff09;
    pub const ISO_Left_Tab: u32 = 0xfe20;
    pub const BackSpace: u32 = 0xff08;
    pub const Left: u32 = 0xff51;
    pub const Up: u32 = 0xff52;
    pub const Right: u32 = 0xff53;
    pub const Down: u32 = 0xff54;
    pub const Page_Up: u32 = 0xff55;
    pub const Page_Down: u32 = 0xff56;
    pub const Home: u32 = 0xff50;
    pub const End: u32 = 0xff57;
    pub const Delete: u32 = 0xffff;
    pub const KP_0: u32 = 0xffb0;
    pub const F5: u32 = 0xffc2;
    pub const F11: u32 = 0xffc8;
};

/// The first line of what was pasted that has something in it, or nothing where it isn't text.
fn oneLine(text: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return "";
    return std.mem.trim(u8, std.mem.sliceTo(std.mem.trim(u8, text, " \t\r\n"), '\n'), " \t\r");
}

test "only one line is pasted into the search" {
    for ([_][2][]const u8{ .{ "lo-fi", "lo-fi" }, .{ "\n  slow TV \r\nmore\n", "slow TV" }, .{ "  \n", "" }, .{ "\xff\xfe", "" } }) |c|
        try std.testing.expectEqualStrings(c[1], oneLine(c[0]));
}

test "what a search finds, and what comes first" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const videos = [_][4][]const u8{
        .{ "aaaaaaaaaaa", "Paper Boats – Live Session | Harbour Sound | Mira Lane", "Harbour Records", "" },
        .{ "bbbbbbbbbbb", "Big Buck Bunny 60fps 4K – Official Blender Foundation Short Film", "Blender", "" },
        .{ "Mq7_Tz2-Lw4", "How an SSD actually stores your data", "Branch Education", "for the weekend" },
        .{ "ddddddddddd", "Café con leche: un día en Bogotá", "Rutas Lentas", "" },
        .{ "eeeeeeeeeee", "दिल से रे — ए. आर. रहमान | 千与千寻 主题曲 🎵", "Live Archive", "" },
        .{ "fffffffffff", "Rain on a tin roof", "Quiet Hours", "" },
        .{ "ggggggggggg", "Roofs of old towns", "Rain Channel", "" },
    };
    var view: model.View = undefined;
    view.lib = .{ .arena = arena };
    var entries: [videos.len]@import("../links.zig").Entry = undefined;
    var list: [videos.len]model.Row = undefined;
    for (videos, &entries, &list, 0..) |v, *e, *r, i| {
        try view.lib.videos.append(arena, .{ .id = v[0], .title = v[1], .channel = v[2] });
        e.* = .{ .line = 1, .note = v[3] };
        r.* = .{ .entry = e, .id = v[0][0..11].*, .at = @intCast(i), .item = .{ .when = 0, .line = 1, .channel = v[2] } };
    }
    // What is typed, and the first letters of the ids it finds, in order.
    for ([_][2][]const u8{
        .{ "boats", "a" },       .{ "SESSION live", "a" }, .{ "bbb", "b" },
        .{ "60 bunny", "b" },    .{ "ssd branch", "M" },   .{ "weekend", "M" },
        .{ "ssd cooking", "" },  .{ "cafe bogota", "d" },
        .{ "CAFÉ", "d" },
        .{ "दिल", "e" },
        .{ "千寻", "e" },
        // The title before the channel; as good as each other, in the list's order.
        .{ "live", "ae" },       .{ "rain", "fg" },        .{ "roof", "gf" },
        // A mistake counts only when nothing fits without it.
        .{ "bunney", "b" },      .{ "blendr film", "b" },  .{ "harbuor", "a" },
        .{ "Mq7_Tz2-Lw4", "M" }, .{ "zzzzz", "" },
    }) |c| {
        const found = try App.matching(arena, &view, &list, c[0]);
        var got: [videos.len]u8 = undefined;
        for (found, got[0..found.len]) |r, *g| g.* = r.id[0];
        t.expectEqualStrings(c[1], got[0..found.len]) catch |e| {
            std.debug.print("typed: {s}\n", .{c[0]});
            return e;
        };
    }
}

test "keys while the search is open and while it isn't" {
    const t = std.testing;
    const xk = keysyms;
    // Only what the keys touch.
    var app: App = undefined;
    app.gpa = t.allocator;
    app.ui = .init(t.allocator, &app.fonts);
    defer app.ui.deinit();
    app.ui.scroll.limit(5000);
    app.search = .{};
    defer app.search.deinit(t.allocator);
    app.search_open = false;
    app.tab = .later;
    app.here = false;
    app.running = true;
    const press = struct {
        fn it(a: *App, sym: u32, mods: struct { ctrl: bool = false, shift: bool = false }) void {
            var k: window_mod.Key = .{ .sym = sym, .shortcut = sym, .pressed = true, .ctrl = mods.ctrl, .shift = mods.shift, .alt = false };
            if (sym < 0x7f and !mods.ctrl) {
                k.text_buf[0] = @intCast(sym);
                k.text_len = 1;
            }
            a.key(k);
        }
    }.it;
    // Closed: Space, Home and End are the list's, and a letter types nothing.
    for ([_]u32{ ' ', xk.Home, xk.End, xk.Home, xk.Left, xk.Delete, 's' }) |s| press(&app, s, .{});
    try t.expectEqualStrings("", app.search.text());
    press(&app, ' ', .{});
    const down = app.ui.scroll.heading();
    try t.expect(down > 0);
    // Opened, the letters go into it, "/" and Space too; the best match shows from the top.
    press(&app, '/', .{});
    try t.expect(app.search_open and app.search.text().len == 0);
    for ("slow tv/x") |c| press(&app, c, .{});
    try t.expectEqualStrings("slow tv/x", app.search.text());
    try t.expectEqual(0, app.ui.scroll.heading());
    // The caret moves and nothing else does; Up and Down are still the list's.
    press(&app, xk.Down, .{});
    const at = app.ui.scroll.heading();
    try t.expect(at > 0);
    press(&app, xk.Left, .{});
    press(&app, xk.End, .{});
    press(&app, xk.Home, .{});
    try t.expectEqual(0, app.search.caret);
    try t.expectEqual(at, app.ui.scroll.heading());
    press(&app, xk.Delete, .{});
    try t.expectEqualStrings("low tv/x", app.search.text());
    try t.expectEqual(0, app.ui.scroll.heading());
    press(&app, xk.Right, .{ .shift = true });
    try t.expectEqualStrings("l", app.search.picked());
    press(&app, 'g', .{});
    press(&app, xk.End, .{});
    press(&app, xk.BackSpace, .{ .ctrl = true });
    try t.expectEqualStrings("gow tv/", app.search.text());
    press(&app, 'z', .{ .ctrl = true });
    try t.expectEqualStrings("gow tv/x", app.search.text());
    press(&app, 'z', .{ .ctrl = true, .shift = true });
    try t.expectEqualStrings("gow tv/", app.search.text());
    press(&app, 'a', .{ .ctrl = true });
    press(&app, 'r', .{});
    try t.expectEqualStrings("r", app.search.text());
    // Ctrl+U and the × empty it, and that can be taken back.
    press(&app, 'u', .{ .ctrl = true });
    try t.expectEqualStrings("", app.search.text());
    press(&app, 'z', .{ .ctrl = true });
    try t.expectEqualStrings("r", app.search.text());
    // Pasted text goes where the caret is.
    press(&app, xk.Home, .{});
    app.paste_to_search = true;
    app.pasted("lo-fi \n more", false);
    try t.expectEqualStrings("lo-fir", app.search.text());
    // Escape closes it, and nothing of it is left.
    press(&app, xk.Escape, .{});
    try t.expect(!app.search_open and app.running);
    press(&app, 'f', .{ .ctrl = true });
    press(&app, 'z', .{ .ctrl = true });
    try t.expect(app.search_open and app.search.text().len == 0);
    // Only what is downloaded, there and back; the search closes.
    press(&app, 'd', .{ .ctrl = true });
    try t.expect(app.tab == .downloaded and !app.search_open);
    press(&app, 'd', .{ .ctrl = true });
    try t.expect(app.tab == .later);
    // Tab goes through the places, and with Shift back.
    for ([_]ui_mod.Tab{ .downloaded, .watched, .trash, .later }) |place| {
        press(&app, xk.Tab, .{});
        try t.expectEqual(place, app.tab);
    }
    press(&app, xk.Tab, .{ .shift = true });
    try t.expectEqual(ui_mod.Tab.trash, app.tab);
}

test "a search's rows are kept for the same view, tab and words only" {
    const t = std.testing;
    var cache: SearchCache = .{ .arena = .init(t.allocator) };
    defer cache.arena.deinit();
    try t.expect(cache.get(1, .later, "boats") == null);
    const a = cache.begin();
    const made = try a.alloc(model.Row, 2);
    for (made) |*r| r.* = .{ .entry = null, .id = "Mq7_Tz2-Lw4".*, .item = .{ .when = 0, .line = 0, .channel = "" } };
    cache.put(1, .later, "boats", made);
    try t.expectEqual(@as(usize, 2), cache.get(1, .later, "boats").?.len);
    try t.expect(cache.get(1, .later, "boat") == null);
    try t.expect(cache.get(1, .trash, "boats") == null);
    // A new view (a refresh): its rows point into the arena that went.
    try t.expect(cache.get(2, .later, "boats") == null);
    cache.clear();
    try t.expect(cache.get(1, .later, "boats") == null);
}

test "details are written soon at first, then every 2 s, never with nothing new" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    var pace: WritePace = .{};
    try t.expect(!pace.due(10_000 * ms));
    pace.waiting_since = 1000 * ms;
    try t.expect(!pace.due(1400 * ms));
    try t.expect(pace.due(1500 * ms));
    pace.wrote(1500 * ms);
    try t.expect(!pace.due(5000 * ms));
    pace.waiting_since = 1600 * ms;
    try t.expect(!pace.due(3000 * ms));
    try t.expect(pace.due(3500 * ms));
}

test "a paused video's place isn't written again" {
    const t = std.testing;
    try t.expect(!placeMoved(42, 80, 42, 80));
    try t.expect(!placeMoved(42, 80, 42.9, 80));
    try t.expect(placeMoved(42, 80, 43.1, 80));
    try t.expect(placeMoved(42, 80, 30, 80));
    try t.expect(placeMoved(42, 80, 42, 70));
    try t.expect(placeMoved(42, 80, std.math.nan(f64), 80));
}

/// Opens the window and runs until it closes. Returns the exit code.
pub fn run(gpa: std.mem.Allocator, stop_signal: sys.fd_t) why.Error!u8 {
    const paths = try config.Paths.fromEnv();
    hits_file = env.get("TAPE_HITS");
    // One window at a time: a second would download the same things.
    sys.makePath(paths.state.slice(), 0o700) catch {};
    const lock_path = sys.Path.join(&.{ paths.state.slice(), "window.lock" }) catch return why.fail(.state, "the path is too long", .{});
    const lock = private_file.forLock(lock_path.z()) catch |err| return why.fail(.state, "{s}: {s}", .{ lock_path.slice(), sys.describe(err) });
    defer sys.close(lock);
    if (!(sys.tryLock(lock) catch false)) return why.fail(.busy, "tape's window is open already.", .{});
    // One memory total for tape and its helpers in a system monitor (see scope.zig).
    const asking = scope.start();
    // Not left behind when the window can't be made (tape may start again in this process).
    errdefer if (asking) |pid| {
        _ = scope.finish(pid, std.time.ns_per_s);
    };

    // Asked first: it is answered while the window is made.
    var desk: zui.dbus.look.Follow = .init(gpa, env.environ);
    const window = Window.open(gpa, "tape", "tape") catch |err| {
        desk.deinit();
        return err;
    };
    defer window.close();

    const program_file = thumbs.cached(paths.home.slice(), "gl-program.bin") catch null;
    const renderer = try gfx.Renderer.init(if (program_file) |f| f.slice() else null);
    const app = gpa.create(App) catch return why.fail(.state, "out of memory", .{});
    defer gpa.destroy(app);
    app.* = .{
        .gpa = gpa,
        .paths = paths,
        .stop_signal = stop_signal,
        .window = window,
        .renderer = renderer,
        .fonts = try fonts_mod.Fonts.init(gpa),
        .ui = undefined,
        .desk = desk,
        .painter = .{ .gpa = gpa },
        .arena = .init(gpa),
        .search_cache = .{ .arena = .init(gpa) },
        .undo_arena = .init(gpa),
        .frame_arena = .init(gpa),
    };
    // Its helpers start below: in tape's unit, so after the move.
    // Last, before the window goes (its GL context is needed): see `deinit`.
    defer app.deinit();
    if (asking) |pid| if (!scope.finish(pid, std.time.ns_per_s)) app.children.append(gpa, pid) catch {};
    app.fonts.attach(&app.renderer);
    app.ui = ui_mod.Ui.init(gpa, &app.fonts);
    app.desk.settle(zui.dbus.look.limit_ns);
    app.ui.setLook(app.desk.now);
    defer app.ui.deinit();
    defer app.painter.deinit();
    app.queue.wake_fd = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.thumb_queue.wake_fd = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.details_stop = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.tools_stop = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.download_stop = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.thumb_stop = sys.eventFd() catch return why.fail(.state, "no eventfd", .{});
    app.thumb_width = thumbs.widthFor(window.scale);
    app.thumb_thread = std.Thread.spawn(.{}, App.thumbMain, .{app}) catch null;
    app.watchFiles();
    app.refresh();
    log.eventf("window.open", "{d}x{d} scale={d:.2}", .{ window.width, window.height, window.scale });
    app.loop();
    app.shutdown();
    log.event("window.closed", "");
    return 0;
}
