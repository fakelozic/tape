//! The list as both the commands and the window see it: the links file and the records brought
//! in line with each other, the 14-day rule applied, and the rows in display order. Also the
//! changes both make to the records, so they make them the same way.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const log = @import("zui").os.log;
const config = @import("config.zig");
const links_mod = @import("links.zig");
const library = @import("library.zig");
const youtube = @import("youtube.zig");
const ytdlp = @import("ytdlp.zig");
const order = @import("order.zig");

const Library = library.Library;
const Video = library.Video;

/// The links, the records brought in line with them, and what the 14-day rule just deleted.
pub const View = struct {
    links: links_mod.Loaded,
    lib: Library,
    cleaned: []const library.Due,
    /// The display order: To watch, then Watched. Numbers are positions here, from 1.
    rows: []Row,
    to_watch: usize,
    /// Videos whose link was taken out, most recently first, until the 14-day rule forgets
    /// them. Their rows have no entry.
    removed: []Row = &.{},
    /// Things that went wrong on the way, as sentences, that didn't stop anything.
    warnings: []const []const u8 = &.{},
    /// The versions of the files this view was made from (or wrote): a change seen later that
    /// leaves both as they are is this view's own.
    seen: Seen = .{},

    pub fn video(self: *const View, row: *const Row) *Video {
        return self.videoOf(row).?;
    }

    /// The row's record: where it was when the view was made (checked), or looked for.
    pub fn videoOf(self: *const View, row: *const Row) ?*Video {
        if (row.at < self.lib.videos.items.len) {
            const v = &self.lib.videos.items[row.at];
            if (std.mem.eql(u8, v.id, &row.id)) return v;
        }
        return self.lib.find(&row.id);
    }

    pub fn rowOf(self: *const View, id: youtube.Id) ?*Row {
        for (self.rows) |*r| if (std.mem.eql(u8, &r.id, &id)) return r;
        return null;
    }
};

pub const Row = struct {
    /// Its line in the links file; null for a removed video.
    entry: ?*const links_mod.Entry,
    id: youtube.Id,
    /// Where its record is in the view's library.
    at: u32 = std.math.maxInt(u32),
    /// What ordering and grouping used.
    item: order.Item,
};

pub const Seen = struct {
    links: sys.Version = .unknown,
    state: sys.Version = .unknown,

    /// Whether both files are still the versions seen.
    pub fn current(self: Seen, paths: *const config.Paths) bool {
        const state_file = paths.stateFile();
        return self.links.same(sys.versionAt(paths.links.z())) and self.state.same(sys.versionAt(state_file.z()));
    }
};

fn oom() why.Error {
    return why.fail(.state, "out of memory", .{});
}

/// Loads everything and applies the rules: new links get records, removed links are marked,
/// files deleted by hand are noticed, and what the 14-day rule says is due is deleted.
pub fn refresh(arena: std.mem.Allocator, paths: *const config.Paths, now: i64) why.Error!View {
    var warnings: std.ArrayList([]const u8) = .empty;
    var seen: Seen = .{};
    // What is only compared or written (the records' bytes, twice; what is due) goes when this
    // returns, not with the view: a long list's records are megabytes.
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // First, so making the links file can't race a `tape add`.
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    var loaded = try links_mod.loadSeen(arena, paths.links.slice(), &seen.links);
    if (!loaded.exists) {
        // The first run makes the file, so there is something to find and edit.
        var none: [0]links_mod.Added = .{};
        try links_mod.add(scratch, paths.links.slice(), &.{}, &none);
        loaded = try links_mod.loadSeen(arena, paths.links.slice(), &seen.links);
        log.eventf("links.created", "{s}", .{paths.links.slice()});
    }
    const state_file = paths.stateFile();
    var lib = try Library.loadSeen(arena, state_file.slice(), &seen.state);
    if (lib.reset) |aside| {
        warnings.append(arena, std.fmt.allocPrint(arena, "tape's records were damaged; they were moved to {s} and tape started afresh.", .{aside}) catch return oom()) catch return oom();
    }
    const before = lib.encodeIn(scratch) catch return oom();
    lib.reconcile(&loaded.links, now) catch return oom();
    for (lib.videos.items) |*v| if (v.file) |f| if (!library.fileThere(f)) {
        log.eventf("library.file_gone", "{s} {s}", .{ v.id, f });
        v.file = null;
        v.downloaded = null;
    };
    var due: std.ArrayList(library.Due) = .empty;
    lib.due(now, &due) catch return oom();
    var done: std.ArrayList(library.Due) = .empty;
    for (due.items) |d| {
        const gone = library.deleteFiles(paths.videos.slice(), d.id) catch |err| {
            log.errf("library.delete_failed", "{s} {s}", .{ &d.id, sys.describe(err) });
            warnings.append(arena, std.fmt.allocPrint(arena, "Couldn't delete the files of {s}: {s}. Will try again next time.", .{ &d.id, sys.describe(err) }) catch return oom()) catch return oom();
            continue;
        };
        log.eventf("library.deleted", "{s} reason={s} files={d}", .{ &d.id, @tagName(d.reason), gone });
        lib.applyDue(d, now);
        done.append(arena, d) catch return oom();
    }
    const after = lib.encodeIn(scratch) catch return oom();
    if (!std.mem.eql(u8, before, after)) try Library.saveEncoded(state_file.slice(), after, &seen.state);
    var view = try makeView(arena, loaded, lib, done.items);
    view.warnings = warnings.items;
    view.seen = seen;
    return view;
}

pub fn makeView(arena: std.mem.Allocator, loaded: links_mod.Loaded, lib: Library, cleaned: []const library.Due) why.Error!View {
    var view: View = .{ .links = loaded, .lib = lib, .cleaned = cleaned, .rows = &.{}, .to_watch = 0 };
    var rows: std.ArrayList(Row) = .empty;
    const at = view.lib.index(arena) catch return oom();
    // To watch, then Watched; each newest first (added, or watched), grouped as chosen.
    for (0..2) |pass| {
        var items: std.ArrayList(order.Item) = .empty;
        for (view.links.links.entries, 0..) |*e, i| {
            const id = e.id orelse continue;
            const v = &view.lib.videos.items[at.get(id) orelse continue];
            const watched = v.watched != null;
            if (watched != (pass == 1)) continue;
            items.append(arena, .{ .when = if (watched) v.watched else v.added, .line = e.line, .channel = v.channel, .index = i }) catch return oom();
        }
        order.arrange(items.items, view.lib.group);
        for (items.items) |it| {
            const e = &view.links.links.entries[it.index];
            rows.append(arena, .{ .entry = e, .id = e.id.?, .at = at.get(e.id.?).?, .item = it }) catch return oom();
        }
        if (pass == 0) view.to_watch = rows.items.len;
    }
    view.rows = rows.items;
    var removed: std.ArrayList(Row) = .empty;
    for (view.lib.videos.items, 0..) |*v, i| {
        const since = v.missing orelse continue;
        const id = v.idBytes() orelse continue;
        removed.append(arena, .{ .entry = null, .id = id, .at = @intCast(i), .item = .{ .when = since, .line = 0, .channel = v.channel } }) catch return oom();
    }
    std.mem.sort(Row, removed.items, {}, removedLater);
    view.removed = removed.items;
    return view;
}

fn removedLater(_: void, a: Row, b: Row) bool {
    return a.item.when.? > b.item.when.?;
}

/// Deletes a removed video's files and forgets it now, instead of when the 14-day rule would.
/// Null (nothing done) if its link is back in the list. Returns how many files went.
pub fn forget(arena: std.mem.Allocator, paths: *const config.Paths, id: youtube.Id) why.Error!?usize {
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    const state_file = paths.stateFile();
    var lib = try Library.load(arena, state_file.slice());
    const v = lib.find(&id) orelse return null;
    if (v.missing == null) return null;
    // The records may not have seen the latest links file yet: a link put back meanwhile
    // (another tape, an editor) keeps it.
    const links = try links_mod.load(arena, paths.links.slice());
    if (links.links.find(id) != null) return null;
    const gone = library.deleteFiles(paths.videos.slice(), id) catch |err|
        return why.fail(.state, "couldn't delete its files: {s}", .{sys.describe(err)});
    lib.applyDue(.{ .id = id, .reason = .removed }, library.clock());
    try lib.save(state_file.slice());
    log.eventf("library.forgotten", "{s} files={d}", .{ &id, gone });
    return gone;
}

/// Records what came back for `ids` on the newest records (a download may have finished
/// meanwhile), and returns them.
pub fn recordDetails(arena: std.mem.Allocator, paths: *const config.Paths, ids: []const youtube.Id, results: []const ?ytdlp.Fetched) why.Error!Library {
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    const state_file = paths.stateFile();
    var lib = try Library.load(arena, state_file.slice());
    const now = library.clock();
    for (ids, results) |id, maybe| {
        const fetched = maybe orelse continue;
        const v = lib.getOrAdd(id) catch return oom();
        applyDetails(v, fetched, now);
    }
    try lib.save(state_file.slice());
    return lib;
}

pub fn applyDetails(v: *Video, fetched: ytdlp.Fetched, now: i64) void {
    v.checked = now;
    switch (fetched) {
        .details => |d| {
            v.title = d.title;
            if (d.uploaded) |u| v.uploaded = u;
            v.channel = d.channel;
            v.duration = d.duration;
            if (v.file == null) v.size = d.size;
            v.live = d.live;
            v.problem = null;
            v.transient = false;
        },
        .problem => |p| {
            v.problem = p.text;
            v.transient = p.transient;
        },
    }
}

/// The videos whose details should be asked for: missing, or (with `force`) with a problem.
pub fn missingDetails(arena: std.mem.Allocator, view: *const View, now: i64, force: bool) []youtube.Id {
    var ids: std.ArrayList(youtube.Id) = .empty;
    for (view.rows) |r| {
        const v = view.videoOf(&r) orelse continue;
        const wanted = if (force) (!v.hasDetails() or v.problem != null) else v.needsDetails(now);
        if (wanted) ids.append(arena, r.id) catch {};
    }
    return ids.items;
}

/// Changes one record under the state lock: loads the newest records, calls `change(video)`,
/// saves. Returns the records as saved.
pub fn change(arena: std.mem.Allocator, paths: *const config.Paths, id: youtube.Id, ctx: anytype, comptime changeFn: fn (@TypeOf(ctx), *Library, *Video) void) why.Error!Library {
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    const state_file = paths.stateFile();
    var lib = try Library.load(arena, state_file.slice());
    const v = lib.getOrAdd(id) catch return oom();
    changeFn(ctx, &lib, v);
    try lib.save(state_file.slice());
    return lib;
}

/// Changes the list-wide settings (speed, grouping) under the state lock.
pub fn changeSettings(arena: std.mem.Allocator, paths: *const config.Paths, ctx: anytype, comptime changeFn: fn (@TypeOf(ctx), *Library) void) why.Error!Library {
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    const state_file = paths.stateFile();
    var lib = try Library.load(arena, state_file.slice());
    changeFn(ctx, &lib);
    try lib.save(state_file.slice());
    return lib;
}

/// What a download's end changed in the records.
pub const Recorded = union(enum) {
    /// The file's size.
    done: u64,
    /// How far it got, 0 to 1.
    stopped: f64,
    failed: []const u8,
    /// Bytes needed.
    no_room: u64,
};

/// Records how a download ended, on the newest records. `capped`: it ran at half speed, so its
/// speed says nothing about the connection.
pub fn recordDownload(arena: std.mem.Allocator, paths: *const config.Paths, id: youtube.Id, outcome: ytdlp.Outcome, capped: bool) why.Error!Recorded {
    const lock = try library.lockState(paths.state.slice());
    defer sys.close(lock);
    const state_file = paths.stateFile();
    var lib = try Library.load(arena, state_file.slice());
    const v = lib.getOrAdd(id) catch return oom();
    switch (outcome) {
        .done => |done| {
            const file = done.file;
            // Only a run without a cap shows what the connection can do.
            if (!capped) if (done.speed) |kept| lib.measured(kept);
            const p = sys.Path.from(file) catch return why.fail(.download, "the file name is too long", .{});
            const stat = sys.stat(p.z(), true) catch return why.fail(.download, "yt-dlp said {s}, but it isn't there", .{file});
            v.file = file;
            v.downloaded = library.clock();
            v.size = stat.size;
            v.partial = null;
            v.deleted = null;
            // Downloaded again after the 14-day rule deleted it: it is to watch again (as the
            // window's "Download again" does), not due for deleting at once.
            v.watched = null;
            try lib.save(state_file.slice());
            return .{ .done = stat.size };
        },
        .stopped => |stopped| {
            const f = stopped.fraction orelse 0;
            if (f > 0) v.partial = @floatCast(f);
            // yt-dlp's sizes beat the estimate from the details.
            if (stopped.size) |size| if (v.file == null) {
                v.size = size;
            };
            try lib.save(state_file.slice());
            return .{ .stopped = f };
        },
        .failed => |p| {
            log.errf("download.failed", "{s} {s}", .{ &id, p.text });
            return .{ .failed = p.text };
        },
        .no_room => |size| return .{ .no_room = size },
    }
}

extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;
/// glibc's struct statvfs on 64-bit Linux.
const Statvfs = extern struct {
    bsize: c_ulong,
    frsize: c_ulong,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    favail: u64,
    fsid: c_ulong,
    flag: c_ulong,
    namemax: c_ulong,
    spare: [6]c_int,
};

/// Free bytes where `folder` is, for the person (not root's reserve). Null if it can't be said.
pub fn freeBytes(folder: []const u8) ?u64 {
    const p = sys.Path.from(folder) catch return null;
    var s: Statvfs = undefined;
    if (statvfs(p.z(), &s) != 0) return null;
    return s.bavail * s.frsize;
}

/// The parts and the joined file exist together for a moment: room for both, plus some.
pub fn spaceNeeded(size: u64) u64 {
    return size *| 2 +| 200_000_000;
}

/// Whether a video of `size` bytes fits in `videos`. True if it can't be said.
pub fn fitsOnDisk(videos: []const u8, size: u64) bool {
    const free = freeBytes(videos) orelse return true;
    return free >= spaceNeeded(size);
}
