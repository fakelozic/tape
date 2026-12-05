//! Fuzzy matching for the window's search: each word typed must turn up, in order, in one of a
//! video's fields (title, channel, note), its letters close together but not necessarily side
//! by side. "bbb 60" finds "Big Buck Bunny 60fps". Case doesn't count, for ASCII letters;
//! other letters (Hindi, Japanese, accented) must match as written.

const std = @import("std");

/// How well `query` matches: null if some word of it isn't found in any field. Higher is better.
pub fn score(query: []const u8, fields: []const []const u8) ?u32 {
    var total: u32 = 0;
    var words = std.mem.tokenizeAny(u8, query, " \t");
    var any = false;
    while (words.next()) |word| {
        any = true;
        var best: ?u32 = null;
        for (fields, 0..) |field, i| {
            // The first field (the title) counts a little more than the rest.
            const s = wordScore(word, field) orelse continue;
            const weighted = if (i == 0) s + s / 4 else s;
            if (best == null or weighted > best.?) best = weighted;
        }
        total += best orelse return null;
    }
    return if (any) total else null;
}

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

/// A letter that starts a word: the first, or one after a space or punctuation.
fn startsWord(hay: []const u8, i: usize) bool {
    if (i == 0) return true;
    const before = hay[i - 1];
    return !std.ascii.isAlphanumeric(before) and before < 0x80;
}

/// One word against one field: as a whole (best at the start of a word), else letter by letter
/// in the shortest stretch that has them all.
fn wordScore(word: []const u8, hay: []const u8) ?u32 {
    if (word.len == 0 or word.len > hay.len) return null;
    // Whole, anywhere.
    var best: ?u32 = null;
    var i: usize = 0;
    while (i + word.len <= hay.len) : (i += 1) {
        var same = true;
        for (word, 0..) |c, k| if (lower(hay[i + k]) != lower(c)) {
            same = false;
            break;
        };
        if (!same) continue;
        const s: u32 = 1000 + @as(u32, @intCast(word.len)) * 20 + (if (startsWord(hay, i)) @as(u32, 300) else 0);
        if (best == null or s > best.?) best = s;
    }
    if (best) |b| return b;
    // Letter by letter: from each place the first letter is, the stretch to the last one.
    var shortest: ?usize = null;
    var starts: u32 = 0;
    for (hay, 0..) |c, start| {
        if (lower(c) != lower(word[0])) continue;
        var k: usize = 1;
        var at = start + 1;
        var on_starts: u32 = if (startsWord(hay, start)) 1 else 0;
        while (k < word.len and at < hay.len) : (at += 1) {
            if (lower(hay[at]) == lower(word[k])) {
                if (startsWord(hay, at)) on_starts += 1;
                k += 1;
            }
        }
        if (k < word.len) break; // From further on there is less left: none will do.
        const span = at - start;
        if (shortest == null or span < shortest.? or (span == shortest.? and on_starts > starts)) {
            shortest = span;
            starts = on_starts;
        }
    }
    const span = shortest orelse return null;
    // Letters far apart match nearly anything: past 4 times the word's length, it isn't one.
    if (span > word.len * 4 + 4) return null;
    const gaps: u32 = @intCast(span - word.len);
    const base: u32 = 500 + @as(u32, @intCast(word.len)) * 10 + starts * 60;
    return base -| gaps * 25;
}

const testing = std.testing;

test "whole words beat scattered letters, and case doesn't count" {
    const title = "Big Buck Bunny 60fps 4K – Official Blender Foundation Short Film";
    try testing.expect(score("bunny", &.{title}) != null);
    try testing.expect(score("BUNNY", &.{title}) != null);
    try testing.expect(score("bbb", &.{title}) != null);
    try testing.expect(score("bunny", &.{title}).? > score("bny", &.{title}).?);
    try testing.expect(score("blender film", &.{title}) != null);
}

test "every word must be found, in some field" {
    const fields = [_][]const u8{ "How an SSD actually stores your data", "Branch Education", "for the weekend" };
    try testing.expect(score("ssd branch", &fields) != null);
    try testing.expect(score("weekend", &fields) != null);
    try testing.expect(score("ssd cooking", &fields) == null);
    try testing.expect(score("", &fields) == null);
    try testing.expect(score("   ", &fields) == null);
}

test "letters spread across the whole title don't count as a match" {
    try testing.expect(score("zzz", &.{"Paper Boats – Live Session"}) == null);
    try testing.expect(score("pbs", &.{"Paper Boats – Live Session"}) != null);
    try testing.expect(score("ml", &.{"Paper Boats – Live Session | Harbour Sound | Mira Lane"}) != null);
    try testing.expect(score("phone", &.{"Paper Boats – Live Session | Harbour Sound | Mira Lane"}) == null);
}

test "a word's start ranks above its middle; the title above the channel" {
    try testing.expect(score("live", &.{"Live at home"}).? > score("live", &.{"Olive oil"}).?);
    try testing.expect(score("rain", &.{ "Rain on a roof", "" }).? > score("rain", &.{ "Roof", "Rain channel" }).?);
}

test "other scripts match as written" {
    const title = "दिल से रे — ए. आर. रहमान | 千与千寻 主题曲 🎵";
    try testing.expect(score("दिल", &.{title}) != null);
    try testing.expect(score("千寻", &.{title}) != null);
    try testing.expect(score("x千", &.{title}) == null);
}
