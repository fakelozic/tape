//! Text for the terminal: how many columns a title takes (Hindi, Chinese and emoji are not one
//! column per letter), cutting it to fit with "…", and making text from the internet safe to
//! print: a title is someone else's text, and control characters in it could drive the terminal.

const std = @import("std");

extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]u8;
extern "c" fn wcwidth(c: i32) c_int;
const LC_CTYPE = 0;

/// Loads glibc's character widths. Called once, first thing; without it every letter is 1.
pub fn init() void {
    _ = setlocale(LC_CTYPE, "C.UTF-8");
}

/// Columns one character takes: 0 for combining marks, 2 for wide ones, 1 otherwise.
fn columns(c: u21) usize {
    const w = wcwidth(@intCast(c));
    return if (w < 0) 1 else @intCast(w);
}

/// Control characters (C0, DEL and C1) and the bidirectional overrides that can reorder a line.
fn unsafe(c: u21) bool {
    return c < 0x20 or c == 0x7f or (c >= 0x80 and c < 0xa0) or
        (c >= 0x202a and c <= 0x202e) or (c >= 0x2066 and c <= 0x2069);
}

/// The characters of `s`, with bad UTF-8 as U+FFFD and unsafe characters as spaces.
const Chars = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *Chars) ?struct { c: u21, bytes: []const u8 } {
        if (self.i >= self.s.len) return null;
        const start = self.i;
        const len = std.unicode.utf8ByteSequenceLength(self.s[start]) catch {
            self.i += 1;
            return .{ .c = 0xfffd, .bytes = "\u{fffd}" };
        };
        if (start + len > self.s.len) {
            self.i = self.s.len;
            return .{ .c = 0xfffd, .bytes = "\u{fffd}" };
        }
        const c = std.unicode.utf8Decode(self.s[start .. start + len]) catch {
            self.i += 1;
            return .{ .c = 0xfffd, .bytes = "\u{fffd}" };
        };
        self.i += len;
        if (unsafe(c)) return .{ .c = ' ', .bytes = " " };
        return .{ .c = c, .bytes = self.s[start..self.i] };
    }
};

/// How many columns `s` takes once made safe.
pub fn width(s: []const u8) usize {
    var it: Chars = .{ .s = s };
    var w: usize = 0;
    while (it.next()) |ch| w += columns(ch.c);
    return w;
}

/// `s` made safe and cut to at most `cols` columns, ending in "…" if cut. Returns the columns used.
pub fn fit(w: *std.Io.Writer, s: []const u8, cols: usize) std.Io.Writer.Error!usize {
    if (cols == 0) return 0;
    const total = width(s);
    const room = if (total <= cols) cols else cols - 1;
    var it: Chars = .{ .s = s };
    var used: usize = 0;
    while (it.next()) |ch| {
        const cw = columns(ch.c);
        if (used + cw > room) break;
        try w.writeAll(ch.bytes);
        used += cw;
    }
    if (total > cols) {
        try w.writeAll("…");
        used += 1;
    }
    return used;
}

/// `s` fitted into exactly `cols` columns: cut, or padded with spaces.
pub fn column(w: *std.Io.Writer, s: []const u8, cols: usize, side: enum { left, right }) std.Io.Writer.Error!void {
    if (side == .right) {
        const used = @min(width(s), cols);
        try w.splatByteAll(' ', cols - used);
        _ = try fit(w, s, cols);
        return;
    }
    const used = try fit(w, s, cols);
    try w.splatByteAll(' ', cols - used);
}

/// `s` made safe, uncut.
pub fn safe(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    var it: Chars = .{ .s = s };
    while (it.next()) |ch| try w.writeAll(ch.bytes);
}

const testing = std.testing;

fn fitted(s: []const u8, cols: usize) ![]const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    _ = try fit(&w, s, cols);
    return w.buffered();
}

test "widths of scripts people use" {
    init();
    try testing.expectEqual(@as(usize, 5), width("hello"));
    // Fullwidth bar from a title, CJK and an emoji take two columns each.
    try testing.expectEqual(@as(usize, 2), width("\u{ff5c}"));
    try testing.expectEqual(@as(usize, 4), width("日本"));
    try testing.expectEqual(@as(usize, 2), width("\u{1f3b5}"));
    // Devanagari: the vowel sign below is a combining mark, no column of its own.
    try testing.expectEqual(@as(usize, 1), width("\u{0915}\u{0941}"));
    // Bad bytes count as one replacement character.
    try testing.expectEqual(@as(usize, 2), width("a\xff"));
}

test "titles are cut to fit with an ellipsis, never mid-character" {
    init();
    try testing.expectEqualStrings("hello", try fitted("hello", 5));
    try testing.expectEqualStrings("hel…", try fitted("hello", 4));
    try testing.expectEqualStrings("日…", try fitted("日本語", 4));
    try testing.expectEqualStrings("…", try fitted("日本語", 1));
    try testing.expectEqualStrings("", try fitted("abc", 0));
}

test "control characters from a title can't reach the terminal" {
    init();
    const hostile = "evil\x1b]0;owned\x07\x1b[2J\r\ntitle\u{202e}txt.exe\u{85}";
    const out = try fitted(hostile, 200);
    for (out) |c| try testing.expect(c >= 0x20 and c != 0x7f);
    try testing.expect(std.mem.find(u8, out, "\u{202e}") == null);
    try testing.expect(std.mem.find(u8, out, "\u{85}") == null);
    try testing.expect(std.mem.find(u8, out, "owned") != null);
}

test "columns pad or cut to the exact width" {
    init();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try column(&w, "ab", 4, .left);
    try column(&w, "3:29", 6, .right);
    try column(&w, "日本語", 4, .left);
    try testing.expectEqualStrings("ab    3:29日… ", w.buffered());
}
