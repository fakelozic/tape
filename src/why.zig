//! tape's failures, with their words. zui's `Why` carries the words beside the error; this file
//! gives tape's kinds and sentences.

const std = @import("std");
const zui = @import("zui");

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

    /// The Zig error for each kind, so `try` works and callers can switch on it.
    pub const Error = error{ Usage, Links, State, Tool, Download, Busy };

    pub fn err(kind: Kind) Kind.Error {
        return switch (kind) {
            .usage => error.Usage,
            .links => error.Links,
            .state => error.State,
            .tool => error.Tool,
            .download, .refused => error.Download,
            .busy => error.Busy,
            .library => error.Tool,
        };
    }

    /// What people read.
    pub fn write(kind: Kind, d: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (kind) {
            .usage, .busy => try w.writeAll(d),
            .links => try w.print("Can't read the links file: {s}", .{d}),
            .state => try w.print("Can't keep tape's records: {s}", .{d}),
            .tool => try w.print("yt-dlp isn't usable: {s}", .{d}),
            .download => try w.print("The download didn't finish: {s}", .{d}),
            .refused => try w.print("Can't download it: {s}", .{d}),
            .library => try w.print("A system library isn't usable: {s}", .{d}),
        }
    }
};

pub const Error = Kind.Error;

/// A failure and its words. This thread's last one is `Why.last`.
pub const Why = zui.os.Why(Kind);

/// Records a failure in `Why.last` and returns its error, for `return why.fail(...)`.
pub const fail = Why.fail;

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
