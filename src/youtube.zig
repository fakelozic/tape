//! YouTube links: which video a link points to, and the one tidy link tape writes back.
//! Pure. Every form people paste is accepted: watch pages on www., m. and music., youtu.be,
//! shorts, live, embed, with or without https://, with tracking bits like `si=` and `pp=`.

const std = @import("std");

/// A video id: always 11 characters from A-Z a-z 0-9 - _.
pub const Id = [11]u8;

/// What a pasted link is.
pub const Link = union(enum) {
    video: Id,
    /// A YouTube link that isn't one video. tape can't use it (yet), and says why.
    problem: Problem,
};

pub const Problem = enum {
    /// Not a YouTube address at all.
    not_youtube,
    /// A playlist page without a video in it.
    playlist,
    /// A channel page.
    channel,
    /// A YouTube page that names no video, or an id that is cut short.
    no_video,

    /// What the list shows for it.
    pub fn text(self: Problem) []const u8 {
        return switch (self) {
            .not_youtube => "not a YouTube link",
            .playlist => "a playlist; add its videos one by one for now",
            .channel => "a channel, not a video",
            .no_video => "no video in this link (cut short?)",
        };
    }
};

pub fn isIdChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

/// An id at the start of `text`: exactly 11 id characters, then the end or something else.
fn idAt(text: []const u8) ?Id {
    if (text.len < 11) return null;
    for (text[0..11]) |c| if (!isIdChar(c)) return null;
    if (text.len > 11 and isIdChar(text[11])) return null;
    return text[0..11].*;
}

/// A whole string that is an id and nothing else.
pub fn parseId(text: []const u8) ?Id {
    if (text.len != 11) return null;
    return idAt(text);
}

/// The value of `name` in a query string like `a=1&v=ID&b=2`, or null.
fn queryValue(query: []const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitAny(u8, query, "&;");
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Which video `pasted` points to.
pub fn classify(pasted: []const u8) Link {
    const text = std.mem.trim(u8, pasted, " \t\r\n");
    if (parseId(text)) |id| return .{ .video = id };

    var rest = text;
    for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (rest.len >= scheme.len and eqlIgnoreCase(rest[0..scheme.len], scheme)) {
            rest = rest[scheme.len..];
            break;
        }
    }
    const host_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    var host = rest[0..host_end];
    // A port or a trailing dot never changes the site.
    if (std.mem.findScalar(u8, host, ':')) |colon| host = host[0..colon];
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    for ([_][]const u8{ "www.", "m.", "music." }) |prefix| {
        if (host.len > prefix.len and eqlIgnoreCase(host[0..prefix.len], prefix)) {
            host = host[prefix.len..];
            break;
        }
    }
    const after_host = rest[host_end..];
    const fragment_at = std.mem.findScalar(u8, after_host, '#') orelse after_host.len;
    const no_fragment = after_host[0..fragment_at];
    const query_at = std.mem.findScalar(u8, no_fragment, '?');
    const path = if (query_at) |q| no_fragment[0..q] else no_fragment;
    const query = if (query_at) |q| no_fragment[q + 1 ..] else "";

    if (eqlIgnoreCase(host, "youtu.be")) {
        const id_text = std.mem.trimStart(u8, path, "/");
        return if (idAt(id_text)) |id| .{ .video = id } else .{ .problem = .no_video };
    }
    const youtube = eqlIgnoreCase(host, "youtube.com") or eqlIgnoreCase(host, "youtube-nocookie.com");
    if (!youtube) return .{ .problem = .not_youtube };

    // /watch?v=ID (and /watch/?v=ID); a video inside a playlist is still that video.
    const trimmed_path = std.mem.trimEnd(u8, path, "/");
    if (eqlIgnoreCase(trimmed_path, "/watch")) {
        const value = queryValue(query, "v") orelse return .{ .problem = .no_video };
        return if (parseId(value)) |id| .{ .video = id } else .{ .problem = .no_video };
    }
    for ([_][]const u8{ "/shorts/", "/live/", "/embed/", "/v/", "/e/" }) |prefix| {
        if (path.len > prefix.len and eqlIgnoreCase(path[0..prefix.len], prefix)) {
            return if (idAt(path[prefix.len..])) |id| .{ .video = id } else .{ .problem = .no_video };
        }
    }
    if (eqlIgnoreCase(trimmed_path, "/playlist")) return .{ .problem = .playlist };
    if (std.mem.startsWith(u8, path, "/@")) return .{ .problem = .channel };
    for ([_][]const u8{ "/channel/", "/c/", "/user/" }) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return .{ .problem = .channel };
    }
    return .{ .problem = .no_video };
}

/// The link tape writes: `https://www.youtube.com/watch?v=ID`, nothing else.
pub fn watchUrl(id: Id, buf: *[43]u8) []const u8 {
    return std.fmt.bufPrint(buf, "https://www.youtube.com/watch?v={s}", .{&id}) catch unreachable;
}

const testing = std.testing;

fn expectVideo(text: []const u8, want: []const u8) !void {
    const link = classify(text);
    if (link != .video) {
        std.debug.print("expected a video from {s}, got {any}\n", .{ text, link });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(want, &link.video);
}

fn expectProblem(text: []const u8, want: Problem) !void {
    const link = classify(text);
    if (link != .problem or link.problem != want) {
        std.debug.print("expected {s} from {s}, got {any}\n", .{ @tagName(want), text, link });
        return error.TestUnexpectedResult;
    }
}

test "every way people paste a video" {
    const id = "Mq7_Tz2-Lw4";
    for ([_][]const u8{
        "https://www.youtube.com/watch?v=Mq7_Tz2-Lw4",
        "https://m.youtube.com/watch?v=Mq7_Tz2-Lw4&pp=ygUEdGVzdA%3D%3D",
        "http://youtube.com/watch?feature=share&v=Mq7_Tz2-Lw4&t=42s",
        "youtube.com/watch?v=Mq7_Tz2-Lw4",
        "www.youtube.com/watch/?v=Mq7_Tz2-Lw4",
        "HTTPS://WWW.YOUTUBE.COM/watch?v=Mq7_Tz2-Lw4",
        "https://music.youtube.com/watch?v=Mq7_Tz2-Lw4&list=RDAMVM",
        "https://www.youtube.com/watch?v=Mq7_Tz2-Lw4&list=PL123&index=4",
        "https://youtu.be/Mq7_Tz2-Lw4",
        "https://youtu.be/Mq7_Tz2-Lw4?si=AbCdEf&t=10",
        "youtu.be/Mq7_Tz2-Lw4",
        "https://www.youtube.com/shorts/Mq7_Tz2-Lw4",
        "https://youtube.com/shorts/Mq7_Tz2-Lw4?feature=share",
        "https://www.youtube.com/live/Mq7_Tz2-Lw4?si=x",
        "https://www.youtube.com/embed/Mq7_Tz2-Lw4",
        "https://www.youtube-nocookie.com/embed/Mq7_Tz2-Lw4?start=3",
        "https://www.youtube.com/v/Mq7_Tz2-Lw4",
        "https://www.youtube.com:443/watch?v=Mq7_Tz2-Lw4",
        "https://www.youtube.com./watch?v=Mq7_Tz2-Lw4",
        "https://www.youtube.com/watch?v=Mq7_Tz2-Lw4#t=30",
        "  https://youtu.be/Mq7_Tz2-Lw4 \n",
        "Mq7_Tz2-Lw4",
    }) |text| try expectVideo(text, id);
    try expectVideo("https://youtu.be/a-b_c-D_e12", "a-b_c-D_e12");
}

test "links that are not one video say why" {
    try expectProblem("https://www.youtube.com/playlist?list=PL123", .playlist);
    try expectProblem("https://www.youtube.com/@HarbourRecords", .channel);
    try expectProblem("https://www.youtube.com/channel/UC123", .channel);
    try expectProblem("https://www.youtube.com/c/Name", .channel);
    try expectProblem("https://www.youtube.com/user/Name", .channel);
    try expectProblem("https://www.youtube.com/", .no_video);
    try expectProblem("https://www.youtube.com/watch?v=MxIEUzBJn8", .no_video);
    try expectProblem("https://www.youtube.com/watch?v=Mq7_Tz2-Lw4X", .no_video);
    try expectProblem("https://www.youtube.com/watch?vv=Mq7_Tz2-Lw4", .no_video);
    try expectProblem("https://youtu.be/", .no_video);
    try expectProblem("https://youtu.be/short", .no_video);
    try expectProblem("https://vimeo.com/12345", .not_youtube);
    try expectProblem("https://notyoutube.com/watch?v=Mq7_Tz2-Lw4", .not_youtube);
    try expectProblem("https://youtube.com.evil.example/watch?v=Mq7_Tz2-Lw4", .not_youtube);
    try expectProblem("", .not_youtube);
    try expectProblem("hello world", .not_youtube);
    try expectProblem("Mq7_Tz2-Lw4!", .not_youtube);
}

test "the link tape writes is the plain watch page" {
    var buf: [43]u8 = undefined;
    try testing.expectEqualStrings("https://www.youtube.com/watch?v=Mq7_Tz2-Lw4", watchUrl("Mq7_Tz2-Lw4".*, &buf));
}

test "random bytes never crash it" {
    var prng = std.Random.DefaultPrng.init(0x7a9e);
    const r = prng.random();
    var buf: [80]u8 = undefined;
    const alphabet = "youtu.be/watch?v=&Mq7_Tz2-Lw4:#%-_ \x00\xff";
    for (0..20_000) |_| {
        const len = r.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        switch (classify(buf[0..len])) {
            .video => |id| for (id) |c| try testing.expect(isIdChar(c)),
            .problem => {},
        }
    }
}
