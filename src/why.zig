//! tape's failures, with their words. Zig errors carry no data, so the words travel beside them
//! in a `Why`: fixed size, so it never allocates. The shape is lull's.

const std = @import("std");

/// Everything that can go wrong, grouped by what the person can do about it.
pub const Kind = enum {
    /// Bad arguments: tape says how to use it.
    usage,
    /// The links file can't be read or understood: the person fixes the file.
    links,
    /// tape's own state or folders can't be read or written.
    state,
    /// yt-dlp is missing or broken.
    tool,
    /// A download didn't finish.
    download,
    /// A download can't start: unavailable, live, or no room for it.
    refused,
    /// Another tape is doing that already.
    busy,
    /// A system library the window needs can't be loaded.
    library,
};

pub const Error = error{ Usage, Links, State, Tool, Download, Busy };

pub const Why = struct {
    kind: Kind = .state,
    buf: [480]u8 = undefined,
    len: usize = 0,

    pub fn make(kind: Kind, comptime fmt: []const u8, args: anytype) Why {
        var why: Why = .{ .kind = kind };
        const text = std.fmt.bufPrint(&why.buf, fmt, args) catch blk: {
            // Too long: keep what fits, cut on a character boundary.
            var cut = why.buf.len - 3;
            while (cut > 0 and (why.buf[cut] & 0xc0) == 0x80) cut -= 1;
            @memcpy(why.buf[cut..][0..3], "...");
            break :blk why.buf[0 .. cut + 3];
        };
        why.len = text.len;
        return why;
    }

    pub fn detail(self: *const Why) []const u8 {
        return self.buf[0..self.len];
    }

    /// What people read.
    pub fn format(self: *const Why, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const d = self.detail();
        switch (self.kind) {
            .usage, .busy => try w.writeAll(d),
            .links => try w.print("Can't read the links file: {s}", .{d}),
            .state => try w.print("Can't keep tape's records: {s}", .{d}),
            .tool => try w.print("yt-dlp isn't usable: {s}", .{d}),
            .download => try w.print("The download didn't finish: {s}", .{d}),
            .refused => try w.print("Can't download it: {s}", .{d}),
            .library => try w.print("A system library isn't usable: {s}", .{d}),
        }
    }

    pub fn err(self: *const Why) Error {
        return switch (self.kind) {
            .usage => error.Usage,
            .links => error.Links,
            .state => error.State,
            .tool => error.Tool,
            .download, .refused => error.Download,
            .busy => error.Busy,
            .library => error.Tool,
        };
    }
};

/// The words of this thread's last failure. Set just before returning the error, read right after.
pub threadlocal var last: Why = .{};

/// Records a failure and returns its error, for `return why.fail(...)`.
pub fn fail(kind: Kind, comptime fmt: []const u8, args: anytype) Error {
    last = Why.make(kind, fmt, args);
    return last.err();
}

test "failures read as sentences, and long ones are cut on a character" {
    var buf: [600]u8 = undefined;
    const links = Why.make(.links, "line {d}: {s}", .{ 3, "a comma is missing" });
    try std.testing.expectEqualStrings("Can't read the links file: line 3: a comma is missing", try std.fmt.bufPrint(&buf, "{f}", .{&links}));
    var long: [900]u8 = undefined;
    @memset(&long, 'x');
    // A Devanagari letter (3 bytes) across the cut.
    @memcpy(long[476..479], "\xe0\xa4\x95");
    const cut = Why.make(.state, "{s}", .{&long});
    try std.testing.expect(cut.len <= 480);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.detail()));
}
