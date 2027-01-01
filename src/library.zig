//! What tape knows about each video, kept in `~/.local/state/tape/state.json`, and the rules
//! that change it: links added or removed, watched, and the 14-day cleanup.
//!
//! Every change is: take the state lock, load, change, replace the file in one step, unlock.
//! So a download finishing can record itself while another command runs.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const youtube = @import("youtube.zig");
const links_mod = @import("links.zig");
const private_file = @import("zui").os.private_file;
const log = @import("zui").os.log;
const order = @import("order.zig");
const linux = std.os.linux;

/// Files of watched videos, and of videos whose link was removed, are kept this long.
pub const keep_days = 14;
pub const day_seconds: i64 = 86_400;
const keep_seconds = keep_days * day_seconds;
/// Network failures are tried again at once; other problems (a private video) after a day.
pub const recheck_seconds: i64 = day_seconds;
/// Times (seconds since 1970) outside 1970..9999 come only from a hand-edited file: kept to
/// that, so working out days left can't overflow.
pub const latest_time: i64 = 253_402_300_799;
/// The state file is never this big; anything larger isn't ours.
const most_bytes = 64 * 1024 * 1024;
const version = 1;

pub const Video = struct {
    id: []const u8,
    title: []const u8 = "",
    channel: []const u8 = "",
    /// Seconds.
    duration: ?u32 = null,
    /// Bytes: yt-dlp's estimate until downloaded, then the file's real size.
    size: ?u64 = null,
    /// Live now or not started yet: nothing to download until it ends.
    live: bool = false,
    /// When the details were last asked for (seconds since 1970).
    checked: ?i64 = null,
    /// Why the details couldn't be had, in yt-dlp's words.
    problem: ?[]const u8 = null,
    /// The problem was the network, so it is worth asking again soon.
    transient: bool = false,
    /// The downloaded file, inside the videos folder.
    file: ?[]const u8 = null,
    downloaded: ?i64 = null,
    /// How far a stopped download got, 0 to 1, so it can say "stopped at 37%".
    partial: ?f32 = null,
    /// Where watching stopped, in seconds.
    position: f64 = 0,
    watched: ?i64 = null,
    /// When the 14-day rule deleted the file.
    deleted: ?i64 = null,
    /// Since when its link is no longer in the links file.
    missing: ?i64 = null,
    /// When tape first saw its link (for newest first). Null for records from before this was
    /// kept.
    added: ?i64 = null,
    /// YouTube's upload date, "YYYYMMDD", once the details are in.
    uploaded: ?[]const u8 = null,

    pub fn idBytes(self: *const Video) ?youtube.Id {
        return youtube.parseId(self.id);
    }

    pub fn hasDetails(self: *const Video) bool {
        return self.title.len > 0;
    }

    /// Whether its details should be asked for (again) now.
    pub fn needsDetails(self: *const Video, now: i64) bool {
        if (self.hasDetails() and self.problem == null) return false;
        const checked = self.checked orelse return true;
        if (self.problem != null and self.transient) return true;
        return now -| checked >= recheck_seconds;
    }

    /// When the 14-day rule deletes a watched video's file: 14 days from watching, or from
    /// downloading if that came later (a file never goes just after it arrived). Null if it
    /// isn't watched.
    pub fn fileDeadline(self: *const Video) ?i64 {
        const watched = self.watched orelse return null;
        return @max(watched, self.downloaded orelse 0) +| keep_seconds;
    }
};

/// See `Video.fileDeadline`.
pub fn fileDeadline(v: *const Video) ?i64 {
    return v.fileDeadline();
}

fn saneTime(t: ?i64) ?i64 {
    const v = t orelse return null;
    return std.math.clamp(v, 0, latest_time);
}

/// How fast downloads go: as fast as the connection allows, or half that, to leave room for
/// everything else.
pub const Speed = enum { full, half };

/// How the window shows the videos: as rows, or as cards with large pictures.
pub const View = enum { list, grid };

/// Half speed before tape has measured the connection: 3 MB/s (24 Mbps).
pub const half_guess: u64 = 3_000_000;

const File = struct {
    tape: u32 = version,
    speed: Speed = .full,
    /// The connection's speed, measured on full-speed downloads (bytes per second).
    line_speed: ?u64 = null,
    group: order.Group = .none,
    /// The player's volume, 0 to 100, as last left.
    volume: f64 = 100,
    /// The window: how it shows the videos, and whether the list of places shows.
    view: View = .list,
    side: bool = true,
    videos: []Video = &.{},
};

pub const Index = std.AutoHashMapUnmanaged(youtube.Id, u32);

pub const Library = struct {
    arena: std.mem.Allocator,
    speed: Speed = .full,
    line_speed: ?u64 = null,
    group: order.Group = .none,
    volume: f64 = 100,
    view: View = .list,
    side: bool = true,
    videos: std.ArrayList(Video) = .empty,
    /// Set when the file on disk was damaged and put aside; the words say where.
    reset: ?[]const u8 = null,

    /// Looks through them all: for finding many, `index` once instead.
    pub fn find(self: *const Library, id: []const u8) ?*Video {
        for (self.videos.items) |*v| if (std.mem.eql(u8, v.id, id)) return v;
        return null;
    }

    /// Where each video is in `videos`, by id. It holds until a video is added or removed.
    pub fn index(self: *const Library, gpa: std.mem.Allocator) !Index {
        var map: Index = .empty;
        try map.ensureTotalCapacity(gpa, @intCast(self.videos.items.len));
        for (self.videos.items, 0..) |*v, i| if (v.idBytes()) |id| map.putAssumeCapacity(id, @intCast(i));
        return map;
    }

    /// The record for `id`, made if needed. Pointers into the library change when it grows.
    pub fn getOrAdd(self: *Library, id: youtube.Id) !*Video {
        if (self.find(&id)) |v| return v;
        const copy = try self.arena.dupe(u8, &id);
        try self.videos.append(self.arena, .{ .id = copy });
        return &self.videos.items[self.videos.items.len - 1];
    }

    pub fn remove(self: *Library, id: []const u8) void {
        for (self.videos.items, 0..) |v, i| if (std.mem.eql(u8, v.id, id)) {
            _ = self.videos.orderedRemove(i);
            return;
        };
    }

    pub fn encode(self: *const Library) ![]u8 {
        return self.encodeIn(self.arena);
    }

    /// The file's bytes, made in `a` (a scratch arena, for bytes only compared or written).
    pub fn encodeIn(self: *const Library, a: std.mem.Allocator) ![]u8 {
        const file: File = .{ .speed = self.speed, .line_speed = self.line_speed, .group = self.group, .volume = self.volume, .view = self.view, .side = self.side, .videos = self.videos.items };
        var out = try std.json.Stringify.valueAlloc(a, file, .{ .whitespace = .indent_1, .emit_null_optional_fields = false });
        out = try a.realloc(out, out.len + 1);
        out[out.len - 1] = '\n';
        return out;
    }

    pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !Library {
        const file = try std.json.parseFromSliceLeaky(File, arena, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (file.tape != version) return error.Version;
        var lib: Library = .{ .arena = arena, .speed = file.speed, .line_speed = file.line_speed, .group = file.group, .view = file.view, .side = file.side };
        lib.setVolume(file.volume);
        var seen: std.AutoHashMapUnmanaged(youtube.Id, void) = .empty;
        try seen.ensureTotalCapacity(arena, @intCast(file.videos.len));
        for (file.videos) |v| {
            // A record must name a real id, once: anything else was edited or damaged.
            const id = youtube.parseId(v.id) orelse continue;
            if (seen.getOrPutAssumeCapacity(id).found_existing) continue;
            // Numbers from a hand-edited file, kept to what they can mean (a percentage or a
            // time out of range would stop the program where it is shown).
            var clean = v;
            if (clean.partial) |f| clean.partial = if (std.math.isFinite(f)) std.math.clamp(f, 0, 1) else null;
            clean.position = if (std.math.isFinite(clean.position)) std.math.clamp(clean.position, 0, 1e7) else 0;
            clean.checked = saneTime(clean.checked);
            clean.downloaded = saneTime(clean.downloaded);
            clean.watched = saneTime(clean.watched);
            clean.deleted = saneTime(clean.deleted);
            clean.missing = saneTime(clean.missing);
            clean.added = saneTime(clean.added);
            try lib.videos.append(arena, clean);
        }
        return lib;
    }

    /// Loads the state. No file is an empty library. A damaged file is put aside as
    /// `state.json.damaged` (so nothing is lost) and tape starts afresh, saying so.
    pub fn load(arena: std.mem.Allocator, path: []const u8) why.Error!Library {
        return loadSeen(arena, path, null);
    }

    /// `load`, and `seen` (if given) gets the version of the file read.
    pub fn loadSeen(arena: std.mem.Allocator, path: []const u8, seen: ?*sys.Version) why.Error!Library {
        const p = sys.Path.from(path) catch return why.fail(.state, "the path is too long", .{});
        // Sized by a look at the open file: another tape replaces it whole (never in place), so
        // what is open stays what was looked at.
        const bytes = private_file.readAlloc(arena, p.z(), most_bytes, seen) catch |err| switch (err) {
            error.NotFound => return .{ .arena = arena },
            error.TooLarge => return why.fail(.state, "{s} is far too large to be tape's", .{path}),
            error.OutOfMemory => return why.fail(.state, "out of memory", .{}),
            else => return why.fail(.state, "{s}: {s}", .{ path, sys.describe(err) }),
        };
        if (decode(arena, bytes)) |lib| return lib else |err| {
            if (err == error.OutOfMemory) return why.fail(.state, "out of memory", .{});
            if (err == error.Version) return why.fail(.state, "{s} was written by a newer tape; update tape", .{path});
            var aside = sys.Path.from(path) catch unreachable;
            const suffix = ".damaged";
            if (aside.len + suffix.len >= aside.buf.len) return why.fail(.state, "{s} is damaged", .{path});
            @memcpy(aside.buf[aside.len..][0..suffix.len], suffix);
            aside.len += suffix.len;
            aside.buf[aside.len] = 0;
            sys.rename(p.z(), aside.z()) catch |e| return why.fail(.state, "{s} is damaged and can't be moved aside: {s}", .{ path, sys.describe(e) });
            log.warnf("state.damaged", "moved aside to {s}", .{aside.slice()});
            var lib: Library = .{ .arena = arena };
            lib.reset = arena.dupe(u8, aside.slice()) catch null;
            return lib;
        }
    }

    pub fn save(self: *const Library, path: []const u8) why.Error!void {
        const bytes = self.encode() catch return why.fail(.state, "out of memory", .{});
        return saveEncoded(path, bytes, null);
    }

    /// Writes `bytes` (from `encode`) as the state at `path`; `seen` (if given) gets the
    /// version written.
    pub fn saveEncoded(path: []const u8, bytes: []const u8, seen: ?*sys.Version) why.Error!void {
        const p = sys.Path.from(path) catch return why.fail(.state, "the path is too long", .{});
        if (p.parent()) |folder| sys.makePath(folder, 0o700) catch |err|
            return why.fail(.state, "{s}: {s}", .{ folder, sys.describe(err) });
        private_file.replaceSeen(path, bytes, seen) catch |err| return why.fail(.state, "{s}: {s}", .{ path, sys.describe(err) });
    }

    /// Keeps the player's volume, 0 to 100 (anything else, as from a hand-edited file, is
    /// clamped; not a number is full).
    pub fn setVolume(self: *Library, v: f64) void {
        self.volume = if (std.math.isNan(v)) 100 else std.math.clamp(v, 0, 100);
    }

    /// The cap for the next download, in bytes per second; null for none.
    pub fn limit(self: *const Library, speed: Speed) ?u64 {
        return switch (speed) {
            .full => null,
            .half => if (self.line_speed) |line| line / 2 else half_guess,
        };
    }

    /// Learns the connection's speed from a full-speed download. A slower run lowers the figure
    /// only a little (the network may just be busy); a faster one raises it at once.
    pub fn measured(self: *Library, bytes_per_second: f64) void {
        if (!(bytes_per_second > 10_000 and bytes_per_second < 1e11)) return;
        const seen: u64 = @intFromFloat(bytes_per_second);
        const old = self.line_speed orelse {
            self.line_speed = seen;
            return;
        };
        self.line_speed = @max(seen, old - old / 10);
    }

    /// Brings the records in line with the links file: a record for every video in it, and a
    /// "missing since" mark on those whose link was removed (cleared if it comes back).
    pub fn reconcile(self: *Library, links: *const links_mod.Links, now: i64) !void {
        // By id, both ways: a list of thousands would otherwise be looked through for each one.
        var at = try self.index(self.arena);
        var listed: std.AutoHashMapUnmanaged(youtube.Id, void) = .empty;
        for (links.entries) |e| if (e.id) |id| {
            try listed.put(self.arena, id, {});
            const v = if (at.get(id)) |i| &self.videos.items[i] else blk: {
                const copy = try self.arena.dupe(u8, &id);
                try self.videos.append(self.arena, .{ .id = copy, .added = now });
                try at.put(self.arena, id, @intCast(self.videos.items.len - 1));
                break :blk &self.videos.items[self.videos.items.len - 1];
            };
            v.missing = null;
        };
        for (self.videos.items) |*v| {
            const id = v.idBytes() orelse continue;
            if (!listed.contains(id) and v.missing == null) v.missing = now;
        }
    }

    /// What the 14-day rule removes now. `out` gets the ids; nothing is changed yet.
    pub fn due(self: *const Library, now: i64, out: *std.ArrayList(Due)) !void {
        for (self.videos.items) |v| {
            const id = v.idBytes() orelse continue;
            if (v.missing) |since| if (now -| since >= keep_seconds) {
                try out.append(self.arena, .{ .id = id, .reason = .removed });
                continue;
            };
            if (v.fileDeadline()) |at| if (now >= at and v.deleted == null and v.file != null) {
                try out.append(self.arena, .{ .id = id, .reason = .watched });
            };
        }
    }

    /// Records that `d`'s files are gone: a watched video keeps its entry, a removed one is forgotten.
    pub fn applyDue(self: *Library, d: Due, now: i64) void {
        switch (d.reason) {
            .removed => self.remove(&d.id),
            .watched => if (self.find(&d.id)) |v| {
                v.file = null;
                v.partial = null;
                v.deleted = now;
            },
        }
    }
};

pub const Due = struct {
    id: youtube.Id,
    reason: enum { watched, removed },
};

/// Deletes every file of `id` inside `videos` (one folder deep, as tape lays them out):
/// finished files and leftover pieces, recognised by `[<id>]` in their names. Channel folders
/// left empty go too. Returns how many files went. Nothing outside `videos` is ever touched.
pub fn deleteFiles(videos: []const u8, id: youtube.Id) sys.Error!usize {
    var mark: [13]u8 = undefined;
    mark[0] = '[';
    @memcpy(mark[1..12], &id);
    mark[12] = ']';
    return deleteIn(videos, &mark, 0);
}

fn deleteIn(folder: []const u8, mark: []const u8, depth: u8) sys.Error!usize {
    const p = sys.Path.from(folder) catch return 0;
    const dir = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => return 0,
        else => return err,
    };
    defer sys.close(dir);
    var count: usize = 0;
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = try sys.check(linux.getdents64(dir, &buf, buf.len));
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
            const name_z: [*:0]const u8 = @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.sliceTo(name_z, 0);
            at += entry.reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = sys.Path.join(&.{ folder, name }) catch continue;
            const kind = sys.entryKind(dir, name_z, entry.type);
            if (kind == .directory) {
                if (depth == 0) {
                    count += try deleteIn(child.slice(), mark, 1);
                    // Only an empty folder can be removed; one with other files stays.
                    _ = linux.unlinkat(linux.AT.FDCWD, child.z(), linux.AT.REMOVEDIR);
                }
            } else if (kind == .file and isFileOf(name, mark)) {
                try sys.unlink(child.z());
                count += 1;
            }
        }
    }
    return count;
}

/// Whether `name` is a file of the video `mark` ("[id]") names: yt-dlp writes "TITLE [id].EXT",
/// pieces as "TITLE [id].f399.webm.part" and the like. The mark must be the last bracketed part
/// and an extension must follow: a title quoting another video's "[id]" isn't that video's.
pub fn isFileOf(name: []const u8, mark: []const u8) bool {
    const at = std.mem.findLast(u8, name, mark) orelse return false;
    const rest = name[at + mark.len ..];
    return rest.len > 1 and rest[0] == '.' and std.mem.findScalar(u8, rest, '[') == null;
}

/// Whether a recorded file is still there (the person may have deleted it by hand).
pub fn fileThere(path: []const u8) bool {
    const p = sys.Path.from(path) catch return false;
    const s = sys.stat(p.z(), true) catch return false;
    return s.kind == .file;
}

/// The state lock: held while loading, changing and saving, never while waiting on the network.
pub fn lockState(folder: []const u8) why.Error!sys.fd_t {
    sys.makePath(folder, 0o700) catch |err| return why.fail(.state, "{s}: {s}", .{ folder, sys.describe(err) });
    const path = sys.Path.join(&.{ folder, "state.lock" }) catch return why.fail(.state, "the path is too long", .{});
    const fd = private_file.forLock(path.z()) catch |err| return why.fail(.state, "{s}: {s}", .{ path.slice(), sys.describe(err) });
    // Others hold it for milliseconds. Ten seconds means something is stuck.
    const deadline = sys.monoNs() + 10 * std.time.ns_per_s;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        const got = sys.tryLock(fd) catch |err| {
            sys.close(fd);
            return why.fail(.state, "{s}", .{sys.describe(err)});
        };
        if (got) return fd;
        if (sys.monoNs() >= deadline) {
            sys.close(fd);
            return why.fail(.busy, "Another tape has held the records for 10 seconds. Is one stuck?", .{});
        }
        sys.sleepNs(lockPause(tries));
    }
}

/// How long to wait before asking for the state lock again, after `tries` refusals: 1 ms, then
/// twice as long each time up to 20 ms. Held for milliseconds, it is mostly free again at once.
fn lockPause(tries: u32) u64 {
    const ms: u64 = @min(@as(u64, 1) << @intCast(@min(tries, 5)), 20);
    return ms * std.time.ns_per_ms;
}

/// One download at a time: two writers of the same file break it, and the bandwidth cap is
/// meant for all of tape. The lock file says which video, for `tape list`.
pub fn lockDownload(folder: []const u8, id: youtube.Id) why.Error!sys.fd_t {
    sys.makePath(folder, 0o700) catch |err| return why.fail(.state, "{s}: {s}", .{ folder, sys.describe(err) });
    const path = sys.Path.join(&.{ folder, "download.lock" }) catch return why.fail(.state, "the path is too long", .{});
    const fd = private_file.forLock(path.z()) catch |err| return why.fail(.state, "{s}: {s}", .{ path.slice(), sys.describe(err) });
    // `downloading` (another tape's list, its window) takes a shared lock for a moment; a real
    // download holds it for minutes. So a refusal waits a little first.
    var tries: u32 = 0;
    const got = while (true) : (tries += 1) {
        const ok = sys.tryLock(fd) catch |err| {
            sys.close(fd);
            return why.fail(.state, "{s}", .{sys.describe(err)});
        };
        if (ok or tries == 10) break ok;
        sys.sleepNs(10 * std.time.ns_per_ms);
    };
    if (!got) {
        sys.close(fd);
        var buf: [11]u8 = undefined;
        if (downloading(folder, &buf)) |other| {
            if (std.mem.eql(u8, other, &id)) return why.fail(.busy, "That video is downloading already.", .{});
            return why.fail(.busy, "Another download is running ({s}). tape downloads one video at a time.", .{other});
        }
        return why.fail(.busy, "Another download is running. tape downloads one video at a time.", .{});
    }
    _ = linux.ftruncate(fd, 0);
    sys.writeAll(fd, &id) catch {};
    return fd;
}

/// The id of the download running now, if any.
pub fn downloading(folder: []const u8, buf: *[11]u8) ?[]const u8 {
    const path = sys.Path.join(&.{ folder, "download.lock" }) catch return null;
    const fd = sys.open(path.z(), .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true }, 0) catch return null;
    defer sys.close(fd);
    // A shared lock that can be had means nobody holds the exclusive one.
    const rc = linux.flock(fd, std.posix.LOCK.SH | std.posix.LOCK.NB);
    if (linux.errno(rc) == .SUCCESS) {
        _ = linux.flock(fd, std.posix.LOCK.UN);
        return null;
    }
    const n = sys.read(fd, buf) catch return null;
    return if (n == 11 and youtube.parseId(buf) != null) buf[0..11] else null;
}

/// Seconds since 1970.
pub fn clock() i64 {
    return @intCast(sys.wallNs() / std.time.ns_per_s);
}

const testing = std.testing;

fn ids(texts: []const []const u8) ![]links_mod.Entry {
    const entries = try testing.allocator.alloc(links_mod.Entry, texts.len);
    for (texts, entries, 0..) |t, *e, i| e.* = .{ .line = @intCast(i + 1), .url = t, .id = youtube.parseId(t).? };
    return entries;
}

test "records follow the links file, and survive a round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lib: Library = .{ .arena = arena.allocator() };
    const entries = try ids(&.{ "Mq7_Tz2-Lw4", "aqz-KE-bpKQ" });
    defer testing.allocator.free(entries);
    try lib.reconcile(&.{ .entries = entries }, 1000);
    try testing.expectEqual(@as(usize, 2), lib.videos.items.len);
    const v = lib.find("Mq7_Tz2-Lw4").?;
    v.title = "Paper Boats | \"8K\" \u{0928}\u{093e}\u{0935}";
    v.duration = 209;
    v.position = 61.5;
    v.watched = 999;

    // One link removed: marked, not forgotten.
    try lib.reconcile(&.{ .entries = entries[1..] }, 2000);
    try testing.expectEqual(@as(?i64, 2000), lib.find("Mq7_Tz2-Lw4").?.missing);
    try testing.expectEqual(@as(?i64, null), lib.find("aqz-KE-bpKQ").?.missing);
    // And back again.
    try lib.reconcile(&.{ .entries = entries }, 3000);
    try testing.expectEqual(@as(?i64, null), lib.find("Mq7_Tz2-Lw4").?.missing);

    const bytes = try lib.encode();
    var back = try Library.decode(arena.allocator(), bytes);
    const w = back.find("Mq7_Tz2-Lw4").?;
    try testing.expectEqualStrings(v.title, w.title);
    try testing.expectEqual(@as(?u32, 209), w.duration);
    try testing.expectEqual(@as(f64, 61.5), w.position);
    try testing.expectEqual(@as(?i64, 999), w.watched);
    // Fields left out stay out of the file.
    try testing.expect(std.mem.find(u8, bytes, "\"file\"") == null);
}

test "damaged or foreign state is refused, odd records dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Version, Library.decode(a, "{\"tape\":2,\"videos\":[]}"));
    try testing.expect(std.meta.isError(Library.decode(a, "{\"tape\":1,\"videos\":[")));
    try testing.expect(std.meta.isError(Library.decode(a, "[]")));
    var lib = try Library.decode(a,
        \\{"tape":1,"future":{"x":1},"videos":[
        \\ {"id":"Mq7_Tz2-Lw4","title":"a","later":true},
        \\ {"id":"Mq7_Tz2-Lw4","title":"copy"},
        \\ {"id":"../../etc/x","title":"bad"},
        \\ {"id":"aqz-KE-bpKQ"}
        \\]}
    );
    try testing.expectEqual(@as(usize, 2), lib.videos.items.len);
    try testing.expectEqualStrings("a", lib.find("Mq7_Tz2-Lw4").?.title);
}

test "a damaged file is put aside, not overwritten" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const folder = try private_file.testing_dir.make("state-damaged");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "state.json" });
    try private_file.replace(path.slice(), "{ this is not json");
    const lib = try Library.load(arena.allocator(), path.slice());
    try testing.expect(lib.reset != null);
    var buf: [64]u8 = undefined;
    const aside = try sys.Path.join(&.{ folder.slice(), "state.json.damaged" });
    try testing.expectEqualStrings("{ this is not json", try private_file.read(aside.z(), &buf));
    // A newer tape's file is left alone and is an error.
    try private_file.replace(path.slice(), "{\"tape\":9,\"videos\":[]}");
    try testing.expectError(error.State, Library.load(arena.allocator(), path.slice()));
    // Saving makes the folder, and loading reads it back.
    const deeper = try sys.Path.join(&.{ folder.slice(), "a", "b", "state.json" });
    var lib2: Library = .{ .arena = arena.allocator() };
    _ = try lib2.getOrAdd("Mq7_Tz2-Lw4".*);
    try lib2.save(deeper.slice());
    try testing.expectEqual(@as(usize, 1), (try Library.load(arena.allocator(), deeper.slice())).videos.items.len);
}

test "full or half speed, half of what the connection really does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lib: Library = .{ .arena = arena.allocator() };
    try testing.expectEqual(@as(?u64, null), lib.limit(.full));
    try testing.expectEqual(@as(?u64, half_guess), lib.limit(.half));
    lib.measured(11_000_000);
    try testing.expectEqual(@as(?u64, 5_500_000), lib.limit(.half));
    // A slow run (busy network) lowers it by a tenth at most; a fast one raises it.
    lib.measured(1_000_000);
    try testing.expectEqual(@as(?u64, 9_900_000), lib.line_speed);
    lib.measured(12_000_000);
    try testing.expectEqual(@as(?u64, 12_000_000), lib.line_speed);
    lib.measured(std.math.nan(f64));
    lib.measured(-1);
    try testing.expectEqual(@as(?u64, 12_000_000), lib.line_speed);
    lib.speed = .half;
    const back = try Library.decode(arena.allocator(), try lib.encode());
    try testing.expectEqual(Speed.half, back.speed);
    try testing.expectEqual(@as(?u64, 12_000_000), back.line_speed);
    // Old files without the fields read as full speed, nothing measured, full volume.
    const old = try Library.decode(arena.allocator(), "{\"tape\":1,\"videos\":[]}");
    try testing.expectEqual(Speed.full, old.speed);
    try testing.expectEqual(@as(f64, 100), old.volume);
}

test "numbers out of range in the file are kept in range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lib = try Library.decode(arena.allocator(),
        \\{"tape":1,"videos":[{"id":"Mq7_Tz2-Lw4","partial":-0.1,"position":-5},
        \\{"id":"Rk4-Vn8_YpQ","partial":7,"position":1e300}]}
    );
    try testing.expectEqual(@as(?f32, 0), lib.videos.items[0].partial);
    try testing.expectEqual(@as(f64, 0), lib.videos.items[0].position);
    try testing.expectEqual(@as(?f32, 1), lib.videos.items[1].partial);
    try testing.expectEqual(@as(f64, 1e7), lib.videos.items[1].position);
}

test "the player's volume is kept, within 0 to 100" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lib: Library = .{ .arena = arena.allocator() };
    lib.setVolume(35);
    const back = try Library.decode(arena.allocator(), try lib.encode());
    try testing.expectEqual(@as(f64, 35), back.volume);
    const loud = try Library.decode(arena.allocator(), "{\"tape\":1,\"volume\":250,\"videos\":[]}");
    try testing.expectEqual(@as(f64, 100), loud.volume);
    const below = try Library.decode(arena.allocator(), "{\"tape\":1,\"volume\":-3,\"videos\":[]}");
    try testing.expectEqual(@as(f64, 0), below.volume);
    lib.setVolume(std.math.nan(f64));
    try testing.expectEqual(@as(f64, 100), lib.volume);
}

test "how the window shows the videos is kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lib: Library = .{ .arena = arena.allocator(), .view = .grid, .side = false };
    const back = try Library.decode(arena.allocator(), try lib.encode());
    try testing.expectEqual(View.grid, back.view);
    try testing.expect(!back.side);
    const old = try Library.decode(arena.allocator(), "{\"tape\":1,\"videos\":[]}");
    try testing.expectEqual(View.list, old.view);
    try testing.expect(old.side);
}

test "details are asked again for network failures at once, other problems after a day" {
    var v: Video = .{ .id = "Mq7_Tz2-Lw4" };
    try testing.expect(v.needsDetails(0));
    v.title = "x";
    try testing.expect(!v.needsDetails(0));
    v = .{ .id = "Mq7_Tz2-Lw4", .checked = 100, .problem = "This video is unavailable" };
    try testing.expect(!v.needsDetails(100 + recheck_seconds - 1));
    try testing.expect(v.needsDetails(100 + recheck_seconds));
    v.transient = true;
    try testing.expect(v.needsDetails(101));
}

test "the 14-day rule: watched files go, removed links go entirely, nothing early" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lib: Library = .{ .arena = arena.allocator() };
    const t0: i64 = 1_800_000_000;
    (try lib.getOrAdd("aaaaaaaaaaa".*)).* = .{ .id = "aaaaaaaaaaa", .file = "/v/a.mkv", .watched = t0 };
    (try lib.getOrAdd("bbbbbbbbbbb".*)).* = .{ .id = "bbbbbbbbbbb", .file = "/v/b.mkv", .watched = t0 + 10 };
    (try lib.getOrAdd("ccccccccccc".*)).* = .{ .id = "ccccccccccc", .missing = t0 };
    (try lib.getOrAdd("ddddddddddd".*)).* = .{ .id = "ddddddddddd", .file = "/v/d.mkv" };
    // Watched long ago but already deleted: nothing more to do.
    (try lib.getOrAdd("eeeeeeeeeee".*)).* = .{ .id = "eeeeeeeeeee", .watched = t0 - 90 * day_seconds, .deleted = t0 };

    var due: std.ArrayList(Due) = .empty;
    try lib.due(t0 + keep_seconds - 1, &due);
    try testing.expectEqual(@as(usize, 0), due.items.len);

    try lib.due(t0 + keep_seconds, &due);
    try testing.expectEqual(@as(usize, 2), due.items.len);
    for (due.items) |d| lib.applyDue(d, t0 + keep_seconds);
    try testing.expectEqual(@as(?[]const u8, null), lib.find("aaaaaaaaaaa").?.file);
    try testing.expectEqual(@as(?i64, t0 + keep_seconds), lib.find("aaaaaaaaaaa").?.deleted);
    try testing.expect(lib.find("ccccccccccc") == null);
    try testing.expectEqualStrings("/v/b.mkv", lib.find("bbbbbbbbbbb").?.file.?);
    try testing.expectEqualStrings("/v/d.mkv", lib.find("ddddddddddd").?.file.?);
}

test "a watched file's deadline counts from the later of watching and downloading" {
    const t0: i64 = 1_800_000_000;
    var v: Video = .{ .id = "aaaaaaaaaaa", .watched = t0 };
    try testing.expectEqual(@as(?i64, t0 + keep_seconds), v.fileDeadline());
    v.downloaded = t0 + 5 * day_seconds;
    try testing.expectEqual(@as(?i64, t0 + 5 * day_seconds + keep_seconds), v.fileDeadline());
    v.watched = null;
    try testing.expectEqual(@as(?i64, null), v.fileDeadline());
}

test "times from a hand-edited file can't overflow the day sums" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text =
        \\{"tape":1,"videos":[{"id":"aaaaaaaaaaa","file":"/v/a.mkv","watched":9223372036854775807,"downloaded":-9223372036854775808,"missing":-9223372036854775807,"checked":-9223372036854775807}]}
    ;
    var lib = try Library.decode(arena.allocator(), text);
    const v = lib.find("aaaaaaaaaaa").?;
    try testing.expectEqual(@as(?i64, latest_time), v.watched);
    try testing.expectEqual(@as(?i64, 0), v.downloaded);
    try testing.expectEqual(@as(?i64, 0), v.missing);
    var due: std.ArrayList(Due) = .empty;
    try lib.due(1_800_000_000, &due);
    try testing.expectEqual(@as(usize, 1), due.items.len);
    _ = v.needsDetails(std.math.minInt(i64));
}

test "deleting touches only that video's files, inside the videos folder" {
    const folder = try private_file.testing_dir.make("delete-files");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const names = [_][]const u8{
        "Chan/Song [Mq7_Tz2-Lw4].mkv",
        "Chan/Song [Mq7_Tz2-Lw4].f399.mp4.part",
        "Chan/Other [aqz-KE-bpKQ].mkv",
        "Solo/Only [Mq7_Tz2-Lw4].webm",
        "Mine/Mq7_Tz2-Lw4 notes.txt",
        "top [Mq7_Tz2-Lw4].mkv",
    };
    for (names) |n| {
        const p = try sys.Path.join(&.{ folder.slice(), n });
        try sys.makePath(p.parent().?, 0o700);
        try private_file.replace(p.slice(), "x");
    }
    // A link inside pointing out of the folder is never followed.
    const outside = try private_file.testing_dir.make("delete-outside");
    defer private_file.testing_dir.removeTree(outside.slice()) catch {};
    const victim = try sys.Path.join(&.{ outside.slice(), "Keep [Mq7_Tz2-Lw4].mkv" });
    try private_file.replace(victim.slice(), "keep");
    const link = try sys.Path.join(&.{ folder.slice(), "Linked" });
    _ = try sys.check(linux.symlinkat(outside.z(), linux.AT.FDCWD, link.z()));

    try testing.expectEqual(@as(usize, 4), try deleteFiles(folder.slice(), "Mq7_Tz2-Lw4".*));
    const kept = [_][]const u8{ "Chan/Other [aqz-KE-bpKQ].mkv", "Mine/Mq7_Tz2-Lw4 notes.txt" };
    for (kept) |n| try testing.expect(fileThere((try sys.Path.join(&.{ folder.slice(), n })).slice()));
    try testing.expect(fileThere(victim.slice()));
    // The emptied channel folder is gone; the others stay.
    try testing.expectError(error.NotFound, sys.stat((try sys.Path.join(&.{ folder.slice(), "Solo" })).z(), false));
    try testing.expectEqual(@as(usize, 0), try deleteFiles("/nonexistent/tape-videos", "Mq7_Tz2-Lw4".*));
}

test "one download at a time, and the list can see which" {
    const folder = try private_file.testing_dir.make("download-lock");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    var buf: [11]u8 = undefined;
    try testing.expect(downloading(folder.slice(), &buf) == null);
    const fd = try lockDownload(folder.slice(), "Mq7_Tz2-Lw4".*);
    try testing.expectEqualStrings("Mq7_Tz2-Lw4", downloading(folder.slice(), &buf).?);
    // flock is per open file, so a second open in this process is refused like another process.
    try testing.expectError(error.Busy, lockDownload(folder.slice(), "aqz-KE-bpKQ".*));
    try testing.expect(std.mem.find(u8, why.Why.last.detail(), "Mq7_Tz2-Lw4") != null);
    sys.close(fd);
    try testing.expect(downloading(folder.slice(), &buf) == null);
    const state = try lockState(folder.slice());
    sys.close(state);
}

test "a look at the lock while a download starts doesn't refuse it" {
    const folder = try private_file.testing_dir.make("download-lock-look");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "download.lock" });
    const look = try private_file.forLock(path.z());
    // What `downloading` holds for a moment, held here for 30 ms by another thread.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(look, std.posix.LOCK.SH | std.posix.LOCK.NB)));
    const t = try std.Thread.spawn(.{}, struct {
        fn run(fd: sys.fd_t) void {
            sys.sleepNs(30 * std.time.ns_per_ms);
            sys.close(fd);
        }
    }.run, .{look});
    const fd = try lockDownload(folder.slice(), "Mq7_Tz2-Lw4".*);
    t.join();
    sys.close(fd);
}

test "only a video's own files are its files" {
    const m = "[Mq7_Tz2-Lw4]";
    try testing.expect(isFileOf("Paper Boats [Mq7_Tz2-Lw4].mkv", m));
    try testing.expect(isFileOf("Paper Boats [Mq7_Tz2-Lw4].f399.webm.part", m));
    try testing.expect(isFileOf("Paper Boats [Mq7_Tz2-Lw4].en.vtt", m));
    // Another video whose title quotes this one's id.
    try testing.expect(!isFileOf("Reply to [Mq7_Tz2-Lw4]. Part 2 [Rk4-Vn8_YpQ].mkv", m));
    try testing.expect(!isFileOf("About [Mq7_Tz2-Lw4] [Rk4-Vn8_YpQ].mkv", m));
    try testing.expect(!isFileOf("notes [Mq7_Tz2-Lw4]", m));
    try testing.expect(!isFileOf("Paper Boats [Rk4-Vn8_YpQ].mkv", m));
}

test "waiting for the state lock starts short and backs off to 20 ms" {
    const ms = std.time.ns_per_ms;
    const want = [_]u64{ 1, 2, 4, 8, 16, 20, 20 };
    for (want, 0..) |w, i| try testing.expectEqual(w * ms, lockPause(@intCast(i)));
    try testing.expectEqual(20 * ms, lockPause(std.math.maxInt(u32)));
    // A lock another holder gives up after a moment is taken well inside the 10 s.
    const folder = try private_file.testing_dir.make("state-lock-wait");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const held = try lockState(folder.slice());
    const t = try std.Thread.spawn(.{}, struct {
        fn run(fd: sys.fd_t) void {
            sys.sleepNs(30 * ms);
            sys.close(fd);
        }
    }.run, .{held});
    const start = sys.monoNs();
    const fd = try lockState(folder.slice());
    t.join();
    sys.close(fd);
    try testing.expect(sys.monoNs() - start < 2 * std.time.ns_per_s);
}

test "the version read is the version on disk until another write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const folder = try private_file.testing_dir.make("state-seen");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "state.json" });
    var seen: sys.Version = .unknown;
    _ = try Library.loadSeen(arena.allocator(), path.slice(), &seen);
    try testing.expect(seen == .absent);
    try testing.expect(seen.same(sys.versionAt(path.z())));
    var lib: Library = .{ .arena = arena.allocator() };
    _ = try lib.getOrAdd("Mq7_Tz2-Lw4".*);
    var wrote: sys.Version = .unknown;
    try Library.saveEncoded(path.slice(), try lib.encode(), &wrote);
    try testing.expect(wrote.same(sys.versionAt(path.z())));
    _ = try Library.loadSeen(arena.allocator(), path.slice(), &seen);
    try testing.expect(seen.same(wrote));
    // Another writer (a `tape` command): a new version, though the bytes are the same.
    try lib.save(path.slice());
    try testing.expect(!seen.same(sys.versionAt(path.z())));
}
