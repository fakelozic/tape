//! JSON with comments (`//` and `/* */`) and trailing commas, as people write it by hand.
//! Pure. Comments and trailing commas become spaces, so the plain JSON that comes out has every
//! byte at the same place and the same line: a JSON error can point at the line the person sees.
//! Also finds where a new entry goes at the end of the top-level array, so tape can add a link
//! without touching anything else in the file.

const std = @import("std");

pub const Error = error{
    /// A `/*` comment that never ends.
    UnterminatedComment,
    /// A string that never ends.
    UnterminatedString,
};

/// Where the scan stopped, for error messages.
pub const Place = struct { line: u32, column: u32 };

/// The 1-based line and column of `offset` in `text`.
pub fn placeOf(text: []const u8, offset: usize) Place {
    var line: u32 = 1;
    var column: u32 = 1;
    for (text[0..@min(offset, text.len)]) |c| {
        if (c == '\n') {
            line += 1;
            column = 1;
        } else if (c & 0xc0 != 0x80) {
            // A column counts characters, not bytes.
            column += 1;
        }
    }
    return .{ .line = line, .column = column };
}

const State = enum { code, string, string_escape, line_comment, block_comment, block_comment_star };

/// Blanks comments (keeping their newlines) in `out`, a copy of `text` of the same length.
/// `error_at` gets the offset where an unterminated comment or string started.
fn blankComments(text: []const u8, out: []u8, error_at: *usize) Error!void {
    @memcpy(out, text);
    // A byte order mark is not JSON. Editors on other systems add one.
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) @memset(out[0..3], ' ');
    var state: State = .code;
    var started: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        switch (state) {
            .code => if (c == '"') {
                state = .string;
                started = i;
            } else if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
                state = .line_comment;
                out[i] = ' ';
            } else if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
                state = .block_comment;
                started = i;
                out[i] = ' ';
                out[i + 1] = ' ';
                i += 1;
            },
            .string => if (c == '\\') {
                state = .string_escape;
            } else if (c == '"') {
                state = .code;
            } else if (c == '\n') {
                // JSON strings can't hold a raw newline; the JSON parser reports it at its place.
                state = .code;
            },
            .string_escape => state = .string,
            .line_comment => if (c == '\n') {
                state = .code;
            } else {
                out[i] = ' ';
            },
            .block_comment, .block_comment_star => {
                if (c != '\n') out[i] = ' ';
                if (state == .block_comment_star and c == '/') {
                    state = .code;
                } else {
                    state = if (c == '*') .block_comment_star else .block_comment;
                }
            },
        }
    }
    switch (state) {
        .block_comment, .block_comment_star => {
            error_at.* = started;
            return error.UnterminatedComment;
        },
        .string, .string_escape => {
            error_at.* = started;
            return error.UnterminatedString;
        },
        else => {},
    }
}

/// Whether `pos` in `text` is inside a `/* */` comment (one that began before it).
pub fn inBlockComment(text: []const u8, pos: usize) bool {
    var state: State = .code;
    var i: usize = 0;
    while (i < @min(pos, text.len)) : (i += 1) {
        const c = text[i];
        state = switch (state) {
            .code => if (c == '"')
                .string
            else if (c == '/' and i + 1 < text.len and text[i + 1] == '/')
                .line_comment
            else if (c == '/' and i + 1 < text.len and text[i + 1] == '*') blk: {
                i += 1;
                break :blk .block_comment;
            } else .code,
            .string => if (c == '\\') .string_escape else if (c == '"' or c == '\n') .code else .string,
            .string_escape => .string,
            .line_comment => if (c == '\n') .code else .line_comment,
            .block_comment, .block_comment_star => if (state == .block_comment_star and c == '/')
                .code
            else if (c == '*') .block_comment_star else .block_comment,
        };
    }
    return state == .block_comment or state == .block_comment_star;
}

/// Whether `text` holds nothing but space and comments (an empty file, or the comments of one).
pub fn onlyComments(allocator: std.mem.Allocator, text: []const u8) bool {
    var at: usize = 0;
    const blanked = withoutComments(allocator, text, &at) catch return false;
    defer allocator.free(blanked);
    for (blanked) |c| if (!isSpace(c) and c != 0xef and c != 0xbb and c != 0xbf) return false;
    return true;
}

/// Blanks commas that are followed only by space before `]` or `}`. `json` has no comments left.
fn blankTrailingCommas(json: []u8) void {
    var in_string = false;
    var escaped = false;
    var last_comma: ?usize = null;
    for (json, 0..) |c, i| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"' or c == '\n') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => {
                in_string = true;
                last_comma = null;
            },
            ',' => last_comma = i,
            ']', '}' => {
                if (last_comma) |at| json[at] = ' ';
                last_comma = null;
            },
            ' ', '\t', '\r', '\n' => {},
            else => last_comma = null,
        }
    }
}

/// `text` with its comments blanked and trailing commas kept: what `appendPoint` reads.
pub fn withoutComments(allocator: std.mem.Allocator, text: []const u8, error_at: *usize) (Error || std.mem.Allocator.Error)![]u8 {
    const out = try allocator.alloc(u8, text.len);
    errdefer allocator.free(out);
    try blankComments(text, out, error_at);
    return out;
}

/// Plain JSON with every byte where it was in `text`. `error_at` is set on failure.
pub fn toJson(allocator: std.mem.Allocator, text: []const u8, error_at: *usize) (Error || std.mem.Allocator.Error)![]u8 {
    const out = try allocator.alloc(u8, text.len);
    errdefer allocator.free(out);
    try blankComments(text, out, error_at);
    blankTrailingCommas(out);
    return out;
}

/// How to add an entry to the end of the top-level array.
pub const Append = struct {
    /// Where a comma goes after the last entry, if it has none.
    comma_at: ?usize,
    /// Where the new line goes.
    insert_at: usize,
    /// Whether the new line needs a newline in front (the `]` shares a line with something).
    newline_before: bool,
    /// The last entry's indentation, to line up with it (2 spaces in an empty array).
    indent: []const u8,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Finds the end of the top-level array in `text`. Null if the file isn't an array.
/// `blanked` is `text` with comments blanked but trailing commas kept.
pub fn appendPoint(text: []const u8, blanked: []const u8) ?Append {
    // The array's `[` is the first thing in the file, and its `]` the last.
    var start: usize = 0;
    while (start < blanked.len and isSpace(blanked[start])) start += 1;
    if (start == blanked.len or blanked[start] != '[') return null;
    var end = blanked.len;
    while (end > start and isSpace(blanked[end - 1])) end -= 1;
    if (end <= start + 1 or blanked[end - 1] != ']') return null;
    const close = end - 1;

    // The last thing before `]`: the `[` itself, a comma, or the end of the last entry.
    var last = close;
    while (last > start and isSpace(blanked[last - 1])) last -= 1;
    const before = blanked[last - 1];
    const comma_at: ?usize = if (before == '[' or before == ',') null else last;

    // The `]` alone on its line (after spaces and comments): the new line goes right before that line.
    var line_start = close;
    while (line_start > 0 and blanked[line_start - 1] != '\n') line_start -= 1;
    var alone = true;
    for (blanked[line_start..close]) |c| if (!isSpace(c)) {
        alone = false;
    };
    // That line may begin inside a block comment that ends before `]`: a line put there would
    // be inside the comment.
    if (inBlockComment(text, line_start)) alone = false;

    var indent: []const u8 = "  ";
    if (before != '[') {
        // The line where the last entry starts. Close enough: the line of its last character.
        var entry_line = last - 1;
        while (entry_line > 0 and text[entry_line - 1] != '\n') entry_line -= 1;
        var spaces = entry_line;
        while (spaces < text.len and (text[spaces] == ' ' or text[spaces] == '\t')) spaces += 1;
        // Only when the entry has a line of its own: `[ "a",` would give no indent at all.
        if (blanked[spaces] != '[' and spaces > entry_line) indent = text[entry_line..spaces];
    }
    return .{
        .comma_at = comma_at,
        .insert_at = if (alone) line_start else close,
        .newline_before = !alone,
        .indent = indent,
    };
}

/// `text` with `entry` (already JSON, like `"https://…"`) added as the array's last entry.
/// Each new entry gets its own line and a trailing comma, so the next one needs no change above it.
pub fn appendEntry(allocator: std.mem.Allocator, text: []const u8, at: Append, entry: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (at.comma_at) |comma| {
        try out.appendSlice(allocator, text[0..comma]);
        try out.append(allocator, ',');
        try out.appendSlice(allocator, text[comma..at.insert_at]);
    } else {
        try out.appendSlice(allocator, text[0..at.insert_at]);
    }
    if (at.newline_before) try out.append(allocator, '\n');
    try out.appendSlice(allocator, at.indent);
    try out.appendSlice(allocator, entry);
    try out.appendSlice(allocator, ",\n");
    try out.appendSlice(allocator, text[at.insert_at..]);
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

fn plain(text: []const u8) ![]u8 {
    var at: usize = 0;
    return toJson(testing.allocator, text, &at);
}

test "comments and trailing commas become spaces, in place" {
    const text =
        \\// my videos
        \\[
        \\  "a", /* first */
        \\  "b // not a comment", // second
        \\  { "url": "c", "note": "x /* y */", },
        \\]
    ;
    const json = try plain(text);
    defer testing.allocator.free(json);
    try testing.expectEqual(text.len, json.len);
    try testing.expectEqual(std.mem.count(u8, text, "\n"), std.mem.count(u8, json, "\n"));
    try testing.expect(std.mem.find(u8, json, "my videos") == null);
    try testing.expect(std.mem.find(u8, json, "first") == null);
    try testing.expect(std.mem.find(u8, json, "\"b // not a comment\"") != null);
    try testing.expect(std.mem.find(u8, json, "\"x /* y */\"") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);
}

test "escaped quotes and slashes inside strings stay strings" {
    const json = try plain("[\"a\\\"//b\", \"c\\\\\", // gone\n]");
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("a\"//b", parsed.value.array.items[0].string);
    try testing.expectEqualStrings("c\\", parsed.value.array.items[1].string);
}

test "an unterminated comment or string says where it started" {
    var at: usize = 0;
    try testing.expectError(error.UnterminatedComment, toJson(testing.allocator, "[\n \"a\", /* oops\n]", &at));
    try testing.expectEqual(Place{ .line = 2, .column = 7 }, placeOf("[\n \"a\", /* oops\n]", at));
    try testing.expectError(error.UnterminatedString, toJson(testing.allocator, "[\"abc", &at));
    try testing.expectEqual(@as(usize, 1), at);
}

test "a byte order mark is ignored" {
    const json = try plain("\xef\xbb\xbf[\"a\"]");
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
}

fn appended(text: []const u8, entry: []const u8) ![]u8 {
    const blanked = try testing.allocator.alloc(u8, text.len);
    defer testing.allocator.free(blanked);
    var at: usize = 0;
    try blankComments(text, blanked, &at);
    const point = appendPoint(text, blanked) orelse return error.NotAnArray;
    return appendEntry(testing.allocator, text, point, entry);
}

fn expectAppended(text: []const u8, want: []const u8) !void {
    const got = try appended(text, "\"new\"");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
    // And it still reads.
    const json = try plain(got);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try testing.expectEqualStrings("new", items[items.len - 1].string);
}

test "adding keeps everything else as it was" {
    // The usual file: entries on their own lines, trailing commas, comments.
    try expectAppended(
        \\// watch later
        \\[
        \\  "a",
        \\  "b", // fav
        \\]
        \\
    ,
        \\// watch later
        \\[
        \\  "a",
        \\  "b", // fav
        \\  "new",
        \\]
        \\
    );
    // No trailing comma on the last entry: one is added right after it, before its comment.
    try expectAppended("[\n    \"a\" // fav\n]\n", "[\n    \"a\", // fav\n    \"new\",\n]\n");
    // An empty array.
    try expectAppended("[\n]\n", "[\n  \"new\",\n]\n");
    try expectAppended("[]", "[\n  \"new\",\n]");
    // Everything on one line.
    try expectAppended("[\"a\", \"b\"]", "[\"a\", \"b\",\n  \"new\",\n]");
    // An object entry, and a comment after the closing bracket.
    try expectAppended("[\n\t{ \"url\": \"a\" }\n] // end\n", "[\n\t{ \"url\": \"a\" },\n\t\"new\",\n] // end\n");
    // A block comment holding brackets just before the end.
    try expectAppended("[\n  \"a\",\n  /* ] [ */\n]", "[\n  \"a\",\n  /* ] [ */\n  \"new\",\n]");
}

test "a block comment ending on the last line is left whole" {
    try expectAppended("[\n  \"a\",\n  /* note\n  */ ]", "[\n  \"a\",\n  /* note\n  */ \n  \"new\",\n]");
    try testing.expect(inBlockComment("a /* b\n c */ d", 7));
    try testing.expect(!inBlockComment("a /* b\n c */ d", 13));
    try testing.expect(!inBlockComment("\"/*\" x", 5));
    try testing.expect(!inBlockComment("// /*\n x", 7));
}

test "only comments" {
    try testing.expect(onlyComments(testing.allocator, ""));
    try testing.expect(onlyComments(testing.allocator, "  \n// a\n/* b */\n"));
    try testing.expect(!onlyComments(testing.allocator, "// a\n[]"));
    try testing.expect(!onlyComments(testing.allocator, "/* never closed"));
}

test "only an array can be added to" {
    try testing.expectError(error.NotAnArray, appended("{}", "\"x\""));
    try testing.expectError(error.NotAnArray, appended("", "\"x\""));
    try testing.expectError(error.NotAnArray, appended("// only a comment\n", "\"x\""));
    try testing.expectError(error.NotAnArray, appended("[\"a\"] extra", "\"x\""));
}

test "random text never crashes it" {
    var prng = std.Random.DefaultPrng.init(0x15c);
    const r = prng.random();
    var buf: [64]u8 = undefined;
    const alphabet = "[]{},:\"\\/* \n\tab";
    for (0..20_000) |_| {
        const len = r.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var at: usize = 0;
        const json = toJson(testing.allocator, buf[0..len], &at) catch continue;
        defer testing.allocator.free(json);
        try testing.expectEqual(len, json.len);
        const blanked = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(blanked);
        try blankComments(buf[0..len], blanked, &at);
        if (appendPoint(buf[0..len], blanked)) |point| {
            const out = try appendEntry(testing.allocator, buf[0..len], point, "\"z\"");
            testing.allocator.free(out);
        }
    }
}
