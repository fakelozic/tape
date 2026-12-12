//! The links file, `~/.config/tape/links.jsonc`: the person's own list, edited by hand or by
//! pasting in tape. tape only ever adds to the end of it, keeping comments and layout.
//!
//!     // Videos to watch later.
//!     [
//!       "https://www.youtube.com/watch?v=Mq7_Tz2-Lw4",
//!       { "url": "https://youtu.be/…", "note": "for the weekend" },
//!     ]

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const jsonc = @import("jsonc.zig");
const youtube = @import("youtube.zig");
const private_file = @import("zui").os.private_file;

/// A links file is a few KB; this is thousands of links.
pub const most_bytes = 1024 * 1024;
pub const most_entries = 5000;

/// What a new links file starts with.
pub const template =
    \\// tape: videos to watch later. One link per line, in quotes, with a comma after it.
    \\// Paste in tape, or edit this file; tape fills in titles and lengths.
    \\// A note is fine too: { "url": "https://youtu.be/…", "note": "for the weekend" },
    \\// Lines starting with // are comments.
    \\[
    \\]
    \\
;

pub const Entry = struct {
    /// Where it is in the file, from 1.
    line: u32,
    /// The link as written.
    url: []const u8 = "",
    /// The person's note, or empty.
    note: []const u8 = "",
    /// The video, or null when `problem` says why there is none.
    id: ?youtube.Id = null,
    problem: ?[]const u8 = null,
};

pub const Links = struct {
    entries: []Entry,

    /// The first entry for `id`.
    pub fn find(self: *const Links, id: youtube.Id) ?*const Entry {
        for (self.entries) |*e| if (e.id) |got| if (std.mem.eql(u8, &got, &id)) return e;
        return null;
    }

    /// How many entries name a video.
    pub fn videoCount(self: *const Links) usize {
        var n: usize = 0;
        for (self.entries) |e| n += @intFromBool(e.id != null);
        return n;
    }
};

/// Reads the entries of `text`. Problems with one entry stay with it; a file that isn't a JSON
/// list is an error with the line and column, so the person can fix it.
pub fn parse(arena: std.mem.Allocator, text: []const u8) why.Error!Links {
    if (text.len > most_bytes) return why.fail(.links, "it is over 1 MB, which is far more than a list of links", .{});
    var error_at: usize = 0;
    const json = jsonc.toJson(arena, text, &error_at) catch |err| {
        const at = jsonc.placeOf(text, error_at);
        return switch (err) {
            error.UnterminatedComment => why.fail(.links, "line {d}: a /* comment is never closed with */", .{at.line}),
            error.UnterminatedString => why.fail(.links, "line {d}: a quote is never closed", .{at.line}),
            error.OutOfMemory => why.fail(.state, "out of memory", .{}),
        };
    };
    var scanner = std.json.Scanner.initCompleteInput(arena, json);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    return walk(arena, &scanner, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => why.fail(.state, "out of memory", .{}),
        error.NotAList => why.fail(.links, "it must be a list: links inside [ and ]", .{}),
        error.TooMany => why.fail(.links, "it has more than {d} entries", .{most_entries}),
        else => {
            // An empty file reads as nothing at all, which is fine.
            if (std.mem.trim(u8, json, " \t\r\n").len == 0) return .{ .entries = &.{} };
            const at = jsonc.placeOf(text, @intCast(diagnostics.getByteOffset()));
            return why.fail(.links, "line {d}, column {d}: this isn't valid here. A missing comma or quote?", .{ at.line, at.column });
        },
    };
}

const WalkError = std.json.Scanner.AllocError || std.json.Scanner.NextError || error{ NotAList, TooMany };

fn walk(arena: std.mem.Allocator, scanner: *std.json.Scanner, diagnostics: *const std.json.Diagnostics) WalkError!Links {
    if (try scanner.next() != .array_begin) return error.NotAList;
    var entries: std.ArrayList(Entry) = .empty;
    while (true) {
        const token = try scanner.nextAlloc(arena, .alloc_always);
        const line: u32 = @intCast(diagnostics.getLine());
        switch (token) {
            .array_end => break,
            .allocated_string => |url| try entries.append(arena, fromUrl(line, url, "")),
            .object_begin => try entries.append(arena, try fromObject(arena, scanner, line)),
            .array_begin => {
                try scanner.skipUntilStackHeight(1);
                try entries.append(arena, .{ .line = line, .problem = "a list inside the list; each entry is one link" });
            },
            else => try entries.append(arena, .{ .line = line, .problem = "not a link: each entry is a link in quotes" }),
        }
        if (entries.items.len > most_entries) return error.TooMany;
    }
    if (try scanner.next() != .end_of_document) return error.SyntaxError;
    try markDuplicates(arena, entries.items);
    return .{ .entries = entries.items };
}

fn fromObject(arena: std.mem.Allocator, scanner: *std.json.Scanner, line: u32) WalkError!Entry {
    var url: ?[]const u8 = null;
    var note: []const u8 = "";
    var problem: ?[]const u8 = null;
    while (true) {
        const key = switch (try scanner.nextAlloc(arena, .alloc_always)) {
            .object_end => break,
            .allocated_string => |k| k,
            else => return error.SyntaxError,
        };
        const value = try scanner.nextAlloc(arena, .alloc_always);
        const text: ?[]const u8 = switch (value) {
            .allocated_string => |s| s,
            .object_begin, .array_begin => blk: {
                try scanner.skipUntilStackHeight(2);
                break :blk null;
            },
            else => null,
        };
        if (std.mem.eql(u8, key, "url")) {
            url = text orelse {
                problem = "the \"url\" must be a link in quotes";
                continue;
            };
        } else if (std.mem.eql(u8, key, "note")) {
            note = text orelse "";
        }
        // Anything else is kept for later versions and ignored now.
    }
    if (problem) |p| return .{ .line = line, .note = note, .problem = p };
    const link = url orelse return .{ .line = line, .note = note, .problem = "no \"url\" in this entry" };
    return fromUrl(line, link, note);
}

fn fromUrl(line: u32, url: []const u8, note: []const u8) Entry {
    return switch (youtube.classify(url)) {
        .video => |id| .{ .line = line, .url = url, .note = note, .id = id },
        .problem => |p| .{ .line = line, .url = url, .note = note, .problem = p.text() },
    };
}

/// A video listed twice is shown once, at its first place; later copies say where the first is.
/// One look-up per entry (thousands of entries, read on every change).
fn markDuplicates(arena: std.mem.Allocator, entries: []Entry) !void {
    var first_line: std.AutoHashMapUnmanaged(youtube.Id, u32) = .empty;
    defer first_line.deinit(arena);
    try first_line.ensureTotalCapacity(arena, @intCast(entries.len));
    for (entries) |*e| {
        const id = e.id orelse continue;
        const got = first_line.getOrPutAssumeCapacity(id);
        if (!got.found_existing) {
            got.value_ptr.* = e.line;
            continue;
        }
        e.id = null;
        e.problem = duplicateText(got.value_ptr.*);
    }
}

/// Static words for "the same video as line N", for the first lines; later ones say less.
fn duplicateText(line: u32) []const u8 {
    const texts = comptime blk: {
        var all: [100][]const u8 = undefined;
        for (&all, 0..) |*t, i| t.* = std.fmt.comptimePrint("the same video as line {d}", .{i});
        break :blk all;
    };
    return if (line < texts.len) texts[line] else "the same video as an earlier line";
}

/// The file's text and what it says. A missing file is an empty list.
pub const Loaded = struct {
    text: []const u8,
    links: Links,
    exists: bool,
};

pub fn load(arena: std.mem.Allocator, path: []const u8) why.Error!Loaded {
    return loadSeen(arena, path, null);
}

/// `load`, and `seen` (if given) gets the version of the file read.
pub fn loadSeen(arena: std.mem.Allocator, path: []const u8, seen: ?*sys.Version) why.Error!Loaded {
    const p = sys.Path.from(path) catch return why.fail(.links, "the path is too long", .{});
    // Sized by the file (a few KB), not the most it may be.
    const text = private_file.readAlloc(arena, p.z(), most_bytes, seen) catch |err| switch (err) {
        error.NotFound => {
            // A link to a file that isn't there (a dotfiles folder moved): not a first run.
            // Making a new file would replace the link, and every video would count as removed.
            const is_link = if (sys.stat(p.z(), false)) |st| st.kind == .link else |_| false;
            if (is_link) {
                var target: [4096]u8 = undefined;
                const len = std.os.linux.readlinkat(std.os.linux.AT.FDCWD, p.z(), &target, target.len);
                const shown = if (sys.check(len)) |n| target[0..n] else |_| "somewhere";
                return why.fail(.links, "{s} links to {s}, which isn't there. Put that file back (or remove the link to start a new list)", .{ path, shown });
            }
            return .{ .text = "", .links = .{ .entries = &.{} }, .exists = false };
        },
        error.TooLarge => return why.fail(.links, "it is over 1 MB, which is far more than a list of links", .{}),
        error.NotAFile => return why.fail(.links, "{s} is not a file", .{path}),
        error.OutOfMemory => return why.fail(.state, "out of memory", .{}),
        else => return why.fail(.links, "{s}: {s}", .{ path, sys.describe(err) }),
    };
    return .{ .text = text, .links = try parse(arena, text), .exists = true };
}

/// What happened to one pasted link.
pub const Added = union(enum) {
    added: youtube.Id,
    /// Already in the file, at this line.
    already: struct { id: youtube.Id, line: u32 },
    refused: youtube.Problem,
};

/// Adds each of `pasted` to the end of the file at `path` (creating it if needed) as a plain
/// watch link. `results` gets one answer per link. The file is replaced in one step.
pub fn add(arena: std.mem.Allocator, path: []const u8, pasted: []const []const u8, results: []Added) why.Error!void {
    std.debug.assert(results.len == pasted.len);
    // Another program (an editor) may save the file while tape works on it: then do it again
    // on what it saved, rather than writing over it.
    var tries: u8 = 0;
    while (!try addOnce(arena, path, pasted, results, tries < 3)) tries += 1;
}

/// Whether the file at `path` still holds what `loaded` read: the bytes only, nothing parsed.
fn unchanged(arena: std.mem.Allocator, path: []const u8, loaded: Loaded) bool {
    const p = sys.Path.from(path) catch return false;
    const now = private_file.readAlloc(arena, p.z(), most_bytes, null) catch |err| return err == error.NotFound and !loaded.exists;
    return loaded.exists and std.mem.eql(u8, now, loaded.text);
}

/// `add`, once: false (nothing written) when the file changed meanwhile and `careful`.
/// Every new link goes in one edit, read back once: a paste of hundreds of links costs about
/// what one does.
fn addOnce(arena: std.mem.Allocator, path: []const u8, pasted: []const []const u8, results: []Added, careful: bool) why.Error!bool {
    const loaded = try load(arena, path);
    var text: []const u8 = if (loaded.exists) loaded.text else template;
    // An empty file, or one with only comments (the list emptied by hand): a list goes after
    // what is there.
    if (loaded.exists and jsonc.onlyComments(arena, text)) {
        const blank = std.mem.trim(u8, text, " \t\r\n").len == 0;
        const gap: []const u8 = if (blank or std.mem.endsWith(u8, text, "\n")) "" else "\n";
        text = std.mem.concat(arena, u8, &.{ if (blank) "" else text, gap, if (blank) template else "[\n]\n" }) catch
            return why.fail(.state, "out of memory", .{});
    }
    const old_entries: []const Entry = if (loaded.exists) loaded.links.entries else &.{};
    // Where each video already is (its line), and the ones added now (line 0 until written).
    var lines: std.AutoHashMapUnmanaged(youtube.Id, u32) = .empty;
    lines.ensureTotalCapacity(arena, @intCast(old_entries.len + pasted.len)) catch return why.fail(.state, "out of memory", .{});
    for (old_entries) |e| if (e.id) |id| {
        const got = lines.getOrPutAssumeCapacity(id);
        if (!got.found_existing) got.value_ptr.* = e.line;
    };
    // The new entries, one per line, as `jsonc.appendEntry` would add them one by one.
    var added: std.ArrayList(u8) = .empty;
    var indent: []const u8 = "";
    var point: ?jsonc.Append = null;
    var new_count: usize = 0;
    for (pasted, results) |one, *result| {
        const id = switch (youtube.classify(one)) {
            .problem => |p| {
                result.* = .{ .refused = p };
                continue;
            },
            .video => |id| id,
        };
        const got = lines.getOrPutAssumeCapacity(id);
        if (got.found_existing) {
            // Its line is filled in below for one added just now.
            result.* = .{ .already = .{ .id = id, .line = got.value_ptr.* } };
            continue;
        }
        got.value_ptr.* = 0;
        if (point == null) {
            var error_at: usize = 0;
            const blanked = jsonc.withoutComments(arena, text, &error_at) catch return why.fail(.links, "it can't be read; fix it first", .{});
            point = jsonc.appendPoint(text, blanked) orelse
                return why.fail(.links, "it must be a list: links inside [ and ]. Nothing was added", .{});
            indent = point.?.indent;
        }
        var url_buf: [43]u8 = undefined;
        if (new_count > 0) added.print(arena, ",\n{s}", .{indent}) catch return why.fail(.state, "out of memory", .{});
        added.print(arena, "\"{s}\"", .{youtube.watchUrl(id, &url_buf)}) catch return why.fail(.state, "out of memory", .{});
        new_count += 1;
        result.* = .{ .added = id };
    }
    if (new_count > 0) {
        text = jsonc.appendEntry(arena, text, point.?, added.items) catch return why.fail(.state, "out of memory", .{});
        // Read back what will be written: an addition must never leave a file tape can't read.
        const links = parse(arena, text) catch return why.fail(.links, "adding would break it, so nothing was added", .{});
        var found: usize = 0;
        for (links.entries) |e| if (e.id) |id| if (lines.getPtr(id)) |line| if (line.* == 0) {
            line.* = e.line;
            found += 1;
        };
        if (found != new_count) return why.fail(.links, "adding would break it, so nothing was added", .{});
        for (results) |*r| if (r.* == .already and r.already.line == 0) {
            r.already.line = lines.get(r.already.id).?;
        };
    }
    if (loaded.exists and new_count == 0) return true;
    if (careful and !unchanged(arena, path, loaded)) return false;
    // Replace what a link points to, not the link: the file may live in a dotfiles folder.
    var real_buf: [4096]u8 = undefined;
    const target = if (loaded.exists) realPath(path, &real_buf) orelse path else path;
    if (sys.Path.from(target)) |t| {
        if (t.parent()) |folder| sys.makePath(folder, 0o700) catch |err|
            return why.fail(.links, "{s}: {s}", .{ folder, sys.describe(err) });
    } else |_| return why.fail(.links, "the path is too long", .{});
    private_file.replace(target, text) catch |err| return why.fail(.links, "{s}: {s}", .{ target, sys.describe(err) });
    return true;
}

/// Where one entry of the top-level array is in the text: [start, end).
const Span = struct { start: usize, end: usize };

/// The spans of the top-level entries, from plain JSON with every byte in place (`jsonc.toJson`).
fn entrySpans(arena: std.mem.Allocator, json: []const u8) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    var i: usize = 0;
    while (i < json.len and isSpace(json[i])) i += 1;
    if (i == json.len or json[i] != '[') return error.NotAList;
    i += 1;
    while (true) {
        while (i < json.len and (isSpace(json[i]) or json[i] == ',')) i += 1;
        if (i >= json.len) return error.NotAList;
        if (json[i] == ']') break;
        const start = i;
        var depth: usize = 0;
        while (i < json.len) {
            const c = json[i];
            if (c == '"') {
                i += 1;
                while (i < json.len and json[i] != '"') : (i += 1) {
                    if (json[i] == '\\') i += 1;
                }
                i += 1;
            } else if (c == '{' or c == '[') {
                depth += 1;
                i += 1;
            } else if (c == '}' or c == ']') {
                if (depth == 0) break;
                depth -= 1;
                i += 1;
            } else if (depth == 0 and (c == ',' or isSpace(c))) {
                break;
            } else i += 1;
            if (depth == 0 and (c == '"' or c == '}' or c == ']')) break;
        }
        try spans.append(arena, .{ .start = start, .end = @min(i, json.len) });
    }
    return spans.items;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// `text` without the entry at `span`: its whole line (and a comment after it on that line)
/// when it has a line of its own, else just the entry and its comma.
fn cut(arena: std.mem.Allocator, text: []const u8, blanked: []const u8, span: Span) ![]u8 {
    var start = span.start;
    var end = span.end;
    var line_start = start;
    while (line_start > 0 and (blanked[line_start - 1] == ' ' or blanked[line_start - 1] == '\t')) line_start -= 1;
    // Blanked space at the start may be the end of a block comment from the lines above:
    // that line is not the entry's alone.
    const own_start = (line_start == 0 or blanked[line_start - 1] == '\n') and !jsonc.inBlockComment(text, line_start);
    var after = end;
    while (after < blanked.len and (blanked[after] == ' ' or blanked[after] == '\t')) after += 1;
    if (after < blanked.len and blanked[after] == ',') after += 1;
    const comma_end = after;
    // Comments are blanked: spaces up to the newline mean only a comment (or nothing) is left.
    while (after < blanked.len and (blanked[after] == ' ' or blanked[after] == '\t' or blanked[after] == '\r')) after += 1;
    // Likewise a block comment that starts after the entry and goes on past the line.
    const own_end = (after == blanked.len or blanked[after] == '\n') and !jsonc.inBlockComment(text, after);
    if (own_start and own_end) {
        start = line_start;
        end = if (after < blanked.len) after + 1 else after;
    } else {
        end = comma_end;
    }
    return std.mem.concat(arena, u8, &.{ text[0..start], text[end..] });
}

/// Takes `id`'s entry out of the file, keeping everything else as it is. Returns the text the
/// file had before (to put back, for undo), or null if the video isn't in it.
pub fn remove(arena: std.mem.Allocator, path: []const u8, id: youtube.Id) why.Error!?[]const u8 {
    // As in `add`: an editor's save in between is redone on, not written over.
    var tries: u8 = 0;
    while (true) : (tries += 1) {
        if (try removeOnce(arena, path, id, tries < 3)) |done| return done.before;
    }
}

/// `remove`, once: null (nothing written) when the file changed meanwhile and `careful`.
fn removeOnce(arena: std.mem.Allocator, path: []const u8, id: youtube.Id, careful: bool) why.Error!?struct { before: ?[]const u8 } {
    const loaded = try load(arena, path);
    if (!loaded.exists or loaded.links.find(id) == null) return .{ .before = null };
    const text = withoutEntry(arena, loaded.text, id) catch |err| switch (err) {
        error.OutOfMemory => return why.fail(.state, "out of memory", .{}),
        else => return why.fail(.links, "it can't be read as a list; nothing was removed", .{}),
    };
    // Read back what will be written: a removal must never leave a file tape can't read.
    const check = parse(arena, text) catch return why.fail(.links, "removing would break it, so nothing was removed", .{});
    if (check.find(id) != null) return why.fail(.links, "removing would break it, so nothing was removed", .{});
    if (careful and !unchanged(arena, path, loaded)) return null;
    try write(path, text);
    return .{ .before = loaded.text };
}

/// Undoes `remove` (`before` is what it returned): puts the old text back if nobody changed the
/// file since, else adds the link again at the end.
pub fn restore(arena: std.mem.Allocator, path: []const u8, before: []const u8, id: youtube.Id) why.Error!void {
    // As in `add`: an editor's save in between is looked at again, not written over.
    var tries: u8 = 0;
    while (tries < 3) : (tries += 1) {
        const loaded = try load(arena, path);
        if (!loaded.exists) break;
        if (loaded.links.find(id) != null) return;
        const w = withoutEntry(arena, before, id) catch break;
        if (!std.mem.eql(u8, w, loaded.text)) break;
        if (!unchanged(arena, path, loaded)) continue;
        return write(path, before);
    }
    var results: [1]Added = undefined;
    var url_buf: [43]u8 = undefined;
    try add(arena, path, &.{youtube.watchUrl(id, &url_buf)}, &results);
}

/// `text` with `id`'s entries taken out, as `remove` would leave it.
fn withoutEntry(arena: std.mem.Allocator, text: []const u8, id: youtube.Id) ![]const u8 {
    var error_at: usize = 0;
    const json = try jsonc.toJson(arena, text, &error_at);
    const spans = try entrySpans(arena, json);
    var out = text;
    var n = spans.len;
    while (n > 0) {
        n -= 1;
        const span = spans[n];
        const one = try std.mem.concat(arena, u8, &.{ "[", json[span.start..span.end], "]" });
        const alone = parse(arena, one) catch continue;
        if (alone.entries.len != 1) continue;
        const got = switch (youtube.classify(alone.entries[0].url)) {
            .video => |v| v,
            .problem => continue,
        };
        if (!std.mem.eql(u8, &got, &id)) continue;
        const blank_now = try jsonc.withoutComments(arena, out, &error_at);
        out = try cut(arena, out, blank_now, span);
    }
    return out;
}

fn write(path: []const u8, text: []const u8) why.Error!void {
    var real_buf: [4096]u8 = undefined;
    const target = realPath(path, &real_buf) orelse path;
    private_file.replace(target, text) catch |err| return why.fail(.links, "{s}: {s}", .{ target, sys.describe(err) });
}

fn realPath(path: []const u8, buf: *[4096]u8) ?[]const u8 {
    const p = sys.Path.from(path) catch return null;
    const fd = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch return null;
    defer sys.close(fd);
    return sys.pathOf(fd, buf) catch null;
}

const testing = std.testing;

fn parsed(arena: *std.heap.ArenaAllocator, text: []const u8) !Links {
    return parse(arena.allocator(), text);
}

test "strings, objects, notes, comments and problems, each with its line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const links = try parsed(&arena,
        \\// watch later
        \\[
        \\  "https://youtu.be/Mq7_Tz2-Lw4",
        \\  { "url": "https://www.youtube.com/watch?v=aqz-KE-bpKQ", "note": "Big Buck Bunny", "extra": [1, {"a": 2}] },
        \\  "https://vimeo.com/1",
        \\  42,
        \\  { "note": "no url" },
        \\  "https://m.youtube.com/watch?v=Mq7_Tz2-Lw4&pp=x",
        \\  { "url": 7 },
        \\  ["nested"],
        \\  "https://youtube.com/watch?v=Mq7_Tz2-Lw4", // escaped M, the same video again
        \\]
    );
    const e = links.entries;
    try testing.expectEqual(@as(usize, 9), e.len);
    try testing.expectEqualStrings("Mq7_Tz2-Lw4", &e[0].id.?);
    try testing.expectEqual(@as(u32, 3), e[0].line);
    try testing.expectEqualStrings("aqz-KE-bpKQ", &e[1].id.?);
    try testing.expectEqualStrings("Big Buck Bunny", e[1].note);
    try testing.expectEqual(@as(u32, 4), e[1].line);
    try testing.expectEqualStrings("not a YouTube link", e[2].problem.?);
    try testing.expect(e[3].problem != null and e[3].id == null);
    try testing.expectEqualStrings("no \"url\" in this entry", e[4].problem.?);
    try testing.expectEqualStrings("the same video as line 3", e[5].problem.?);
    try testing.expectEqualStrings("the \"url\" must be a link in quotes", e[6].problem.?);
    try testing.expect(e[7].problem != null);
    try testing.expectEqualStrings("the same video as line 3", e[8].problem.?);
    try testing.expectEqual(@as(u32, 11), e[8].line);
    try testing.expectEqual(@as(usize, 2), links.videoCount());
}

test "a broken file says where" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.Links, parsed(&arena, "[\n  \"a\"\n  \"b\"\n]"));
    try testing.expect(std.mem.startsWith(u8, why.Why.last.detail(), "line 3, column 3"));
    try testing.expectError(error.Links, parsed(&arena, "{ \"url\": \"a\" }"));
    try testing.expectError(error.Links, parsed(&arena, "[\"a\", /* never closed\n]"));
    try testing.expectEqualStrings("line 1: a /* comment is never closed with */", why.Why.last.detail());
    try testing.expectError(error.Links, parsed(&arena, "[\"a\"] [\"b\"]"));
    try testing.expectError(error.Links, parsed(&arena, "[\"a\""));
    // Empty is an empty list, not an error.
    try testing.expectEqual(@as(usize, 0), (try parsed(&arena, "  \n// nothing yet\n")).entries.len);
    try testing.expectEqual(@as(usize, 0), (try parsed(&arena, template)).entries.len);
}

test "adding: new file, duplicates, refusals, and comments kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try private_file.testing_dir.make("links-add");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "config", "tape", "links.jsonc" });

    var results: [4]Added = undefined;
    try add(a, path.slice(), &.{
        "https://m.youtube.com/watch?v=Mq7_Tz2-Lw4&pp=ygUEdGVzdA%3D%3D",
        "https://www.youtube.com/playlist?list=PL1",
        "youtu.be/Mq7_Tz2-Lw4",
        "https://youtu.be/aqz-KE-bpKQ?si=tracking",
    }, &results);
    try testing.expect(results[0] == .added);
    try testing.expectEqual(youtube.Problem.playlist, results[1].refused);
    try testing.expectEqual(@as(u32, 6), results[2].already.line);
    try testing.expect(results[3] == .added);

    const loaded = try load(a, path.slice());
    try testing.expect(std.mem.startsWith(u8, loaded.text, "// tape: videos to watch later."));
    try testing.expect(std.mem.endsWith(u8, loaded.text,
        \\[
        \\  "https://www.youtube.com/watch?v=Mq7_Tz2-Lw4",
        \\  "https://www.youtube.com/watch?v=aqz-KE-bpKQ",
        \\]
        \\
    ));

    // A file the person wrote, with a comment at the end, through a symbolic link.
    const mine = try sys.Path.join(&.{ folder.slice(), "mine.jsonc" });
    try private_file.replace(mine.slice(), "[\n    { \"url\": \"https://youtu.be/Mq7_Tz2-Lw4\", \"note\": \"song\" } // keep\n]\n// end\n");
    const link = try sys.Path.join(&.{ folder.slice(), "link.jsonc" });
    _ = try sys.check(std.os.linux.symlinkat(mine.z(), std.os.linux.AT.FDCWD, link.z()));
    var one: [1]Added = undefined;
    try add(a, link.slice(), &.{"aqz-KE-bpKQ"}, &one);
    try testing.expect(one[0] == .added);
    try testing.expectEqual(sys.Kind.link, (try sys.stat(link.z(), false)).kind);
    const after = try load(a, mine.slice());
    try testing.expectEqualStrings(
        "[\n    { \"url\": \"https://youtu.be/Mq7_Tz2-Lw4\", \"note\": \"song\" }, // keep\n    \"https://www.youtube.com/watch?v=aqz-KE-bpKQ\",\n]\n// end\n",
        after.text,
    );

    // A file that isn't a list is left alone.
    try private_file.replace(mine.slice(), "{ \"oops\": true }\n");
    try testing.expectError(error.Links, add(a, mine.slice(), &.{"aqz-KE-bpKQ"}, &one));
    var raw: [64]u8 = undefined;
    try testing.expectEqualStrings("{ \"oops\": true }\n", try private_file.read(mine.z(), &raw));
}

test "removing an entry keeps everything else, and undo puts it back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try private_file.testing_dir.make("links-remove");
    defer private_file.testing_dir.removeTree(dir.slice()) catch {};
    const path = try std.fmt.allocPrint(arena, "{s}/links.jsonc", .{dir.slice()});
    const text =
        \\// my list
        \\[
        \\  "https://youtu.be/aaaaaaaaaaa", // the first
        \\  { "url": "https://youtu.be/bbbbbbbbbbb", "note": "two, with a comma" },
        \\  "https://youtu.be/ccccccccccc", "https://youtu.be/ddddddddddd",
        \\  /* a block */ "https://youtu.be/eeeeeeeeeee"
        \\]
        \\
    ;
    try write(path, text);
    const b = "bbbbbbbbbbb".*;
    const before = (try remove(arena, path, b)).?;
    try testing.expectEqualStrings(text, before);
    const after = (try load(arena, path)).text;
    try testing.expectEqualStrings(
        \\// my list
        \\[
        \\  "https://youtu.be/aaaaaaaaaaa", // the first
        \\  "https://youtu.be/ccccccccccc", "https://youtu.be/ddddddddddd",
        \\  /* a block */ "https://youtu.be/eeeeeeeeeee"
        \\]
        \\
    , after);
    // Undo, with nothing changed since: exactly the old text.
    try restore(arena, path, before, b);
    try testing.expectEqualStrings(text, (try load(arena, path)).text);

    // Two on a line: only the one goes, and its comma.
    _ = (try remove(arena, path, "ccccccccccc".*)).?;
    try testing.expect(std.mem.find(u8, (try load(arena, path)).text, "  \"https://youtu.be/ddddddddddd\",\n") != null);
    // The last entry, without a comma, after a block comment.
    _ = (try remove(arena, path, "eeeeeeeeeee".*)).?;
    const last = try load(arena, path);
    try testing.expectEqual(@as(usize, 3), last.links.videoCount());
    try testing.expect(last.links.find("eeeeeeeeeee".*) == null);
    // Not there: nothing happens.
    try testing.expect((try remove(arena, path, "zzzzzzzzzzz".*)) == null);
    // Undo after the file changed: the link comes back at the end instead.
    const before_a = (try remove(arena, path, "aaaaaaaaaaa".*)).?;
    var results: [1]Added = undefined;
    try add(arena, path, &.{"https://youtu.be/fffffffffff"}, &results);
    try restore(arena, path, before_a, "aaaaaaaaaaa".*);
    const final = try load(arena, path);
    try testing.expect(final.links.find("aaaaaaaaaaa".*) != null);
    try testing.expect(final.links.find("fffffffffff".*) != null);
}

test "an empty or comment-only file takes a link" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try private_file.testing_dir.make("links-empty");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "links.jsonc" });
    var one: [1]Added = undefined;
    // Empty: it becomes the usual new file.
    try private_file.replace(path.slice(), "");
    try add(a, path.slice(), &.{"aqz-KE-bpKQ"}, &one);
    try testing.expect(one[0] == .added);
    const first = try load(a, path.slice());
    try testing.expect(std.mem.startsWith(u8, first.text, template[0..20]));
    try testing.expectEqual(@as(usize, 1), first.links.videoCount());
    // Only comments: they stay, and the list goes after them.
    try private_file.replace(path.slice(), "// mine\n/* keep */");
    try add(a, path.slice(), &.{"aqz-KE-bpKQ"}, &one);
    try testing.expectEqualStrings("// mine\n/* keep */\n[\n  \"https://www.youtube.com/watch?v=aqz-KE-bpKQ\",\n]\n", (try load(a, path.slice())).text);
}

test "removing next to a block comment over several lines keeps it closed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try private_file.testing_dir.make("links-block");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "links.jsonc" });
    try private_file.replace(path.slice(),
        \\[
        \\  /* old
        \\  */ "https://youtu.be/aaaaaaaaaaa",
        \\  "https://youtu.be/bbbbbbbbbbb", /* next
        \\  one */
        \\  "https://youtu.be/ccccccccccc",
        \\]
        \\
    );
    _ = (try remove(a, path.slice(), "aaaaaaaaaaa".*)).?;
    _ = (try remove(a, path.slice(), "bbbbbbbbbbb".*)).?;
    const left = try load(a, path.slice());
    try testing.expectEqual(@as(usize, 1), left.links.videoCount());
    // Only the entries and their commas go: both comments stay closed.
    try testing.expectEqualStrings(
        \\[
        \\  /* old
        \\  */ 
        \\   /* next
        \\  one */
        \\  "https://youtu.be/ccccccccccc",
        \\]
        \\
    , left.text);
}

test "a link to a missing file is an error, not a new list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [4096]u8 = undefined;
    const dir = try sys.pathOf(tmp.dir.handle, &dir_buf);
    const link = try sys.Path.join(&.{ dir, "links.jsonc" });
    const gone = try sys.Path.join(&.{ dir, "moved", "links.jsonc" });
    _ = try sys.check(std.os.linux.symlink(gone.z(), link.z()));
    try testing.expectError(error.Links, load(arena.allocator(), link.slice()));
    var results: [1]Added = undefined;
    try testing.expectError(error.Links, add(arena.allocator(), link.slice(), &.{"https://youtu.be/Mq7_Tz2-Lw4"}, &results));
    // The link is still a link.
    try testing.expectEqual(sys.Kind.link, (try sys.stat(link.z(), false)).kind);
}

test "many links in one paste make the same file as one at a time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try private_file.testing_dir.make("links-add-many");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const together = try sys.Path.join(&.{ folder.slice(), "together.jsonc" });
    const apart = try sys.Path.join(&.{ folder.slice(), "apart.jsonc" });
    const starts = [_][]const u8{
        "[\"https://youtu.be/Mq7_Tz2-Lw4\"]\n",
        "[\n    \"https://youtu.be/Mq7_Tz2-Lw4\" // first\n]\n",
        "// nothing yet\n",
        "[\n]\n",
    };
    const pasted = [_][]const u8{ "aqz-KE-bpKQ", "not a link", "Rk4-Vn8_YpQ", "https://youtu.be/aqz-KE-bpKQ", "Mq7_Tz2-Lw4", "dQw4w9WgXcQ" };
    for (starts) |start| {
        try private_file.replace(together.slice(), start);
        try private_file.replace(apart.slice(), start);
        var results: [pasted.len]Added = undefined;
        try add(a, together.slice(), &pasted, &results);
        var expected: [pasted.len]Added = undefined;
        for (pasted, 0..) |one, i| try add(a, apart.slice(), &.{one}, expected[i .. i + 1]);
        const got = try load(a, together.slice());
        try testing.expectEqualStrings((try load(a, apart.slice())).text, got.text);
        for (results, expected) |r, e| try testing.expectEqualDeep(e, r);
        // The second copy in the paste points at the line the first was added on.
        try testing.expectEqual(got.links.find("aqz-KE-bpKQ".*).?.line, results[3].already.line);
    }
}

test "duplicates name the first line, however many entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "[\n");
    // Line 2: the first; then 3000 other lines; then the same video again.
    try text.appendSlice(a, "\"youtu.be/Mq7_Tz2-Lw4\",\n");
    for (0..3000) |i| try text.print(a, "\"youtu.be/a{d:0>10}\",\n", .{i});
    try text.appendSlice(a, "\"https://www.youtube.com/watch?v=Mq7_Tz2-Lw4\",\n]\n");
    const links = try parse(a, text.items);
    try testing.expectEqual(@as(usize, 3002), links.entries.len);
    try testing.expectEqual(@as(usize, 3001), links.videoCount());
    const last = links.entries[links.entries.len - 1];
    try testing.expect(last.id == null);
    try testing.expectEqualStrings("the same video as line 2", last.problem.?);
}
