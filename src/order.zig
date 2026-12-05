//! The order the list is shown in: newest first, optionally in groups by channel or by date.
//! Pure, so the window (step 2) shows exactly what `tape list` shows, numbers included.
//!
//! "Newest" is when the video came into tape (added); in Watched it is when it was watched.
//! A video whose time isn't known (added before tape kept the time, or typed into the links file
//! while tape wasn't running) counts as older than every known one, and among those a later line
//! of the links file is newer, since adding appends.

const std = @import("std");

/// How the list is grouped. Saved in the state, like the speed.
pub const Group = enum {
    none,
    channel,
    date,

    pub fn parse(word: []const u8) ?Group {
        return std.meta.stringToEnum(Group, word);
    }
};

/// What ordering needs to know about one row.
pub const Item = struct {
    /// Seconds since 1970: added (To watch) or watched (Watched). Null if not known.
    when: ?i64,
    /// Its line in the links file.
    line: u32,
    /// "" if not known yet.
    channel: []const u8,
    /// The caller's own index, carried along; ordering ignores it.
    index: usize = 0,
};

/// Newer first.
fn newer(_: void, a: Item, b: Item) bool {
    if (a.when != null and b.when != null and a.when.? != b.when.?) return a.when.? > b.when.?;
    if ((a.when == null) != (b.when == null)) return a.when != null;
    return a.line > b.line;
}

/// Puts `items` in display order: newest first, then (for `.channel`) each channel's videos
/// together, channels in the order of their newest video. Date groups need no moving: newest
/// first already keeps each day together.
pub fn arrange(items: []Item, group: Group) void {
    std.sort.block(Item, items, {}, newer);
    if (group != .channel) return;
    // A stable pass: for each channel in order of first appearance, its items, in order.
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        // Pull the later items of items[i]'s channel up behind it, keeping everyone's order.
        var j = i + 1;
        while (j < items.len) : (j += 1) {
            if (!std.mem.eql(u8, items[j].channel, items[i].channel)) continue;
            const moved = items[j];
            std.mem.copyBackwards(Item, items[i + 2 .. j + 1], items[i + 1 .. j]);
            items[i + 1] = moved;
            i += 1;
        }
    }
}

/// The heading a row belongs under, or null when the list isn't grouped. Rows with the same
/// heading are next to each other after `arrange`.
pub fn heading(item: Item, group: Group, now: i64, offset: i64) ?Heading {
    return switch (group) {
        .none => null,
        .channel => .{ .channel = item.channel },
        .date => .{ .date = DateGroup.of(item.when, now, offset) },
    };
}

pub const Heading = union(enum) {
    channel: []const u8,
    date: DateGroup,

    pub fn eql(a: Heading, b: Heading) bool {
        return switch (a) {
            .channel => |c| b == .channel and std.mem.eql(u8, c, b.channel),
            .date => |d| b == .date and d == b.date,
        };
    }

    pub fn words(self: Heading) []const u8 {
        return switch (self) {
            .channel => |c| if (c.len > 0) c else "Channel not known yet",
            .date => |d| d.words(),
        };
    }
};

pub const DateGroup = enum {
    today,
    yesterday,
    this_week,
    this_month,
    earlier,

    /// By calendar day where the person is (`offset` = seconds east of UTC), not by 24-hour spans.
    pub fn of(when: ?i64, now: i64, offset: i64) DateGroup {
        const at = when orelse return .earlier;
        const days = @divFloor(now + offset, 86_400) - @divFloor(at + offset, 86_400);
        if (days <= 0) return .today;
        if (days == 1) return .yesterday;
        if (days < 7) return .this_week;
        if (days < 30) return .this_month;
        return .earlier;
    }

    pub fn words(self: DateGroup) []const u8 {
        return switch (self) {
            .today => "Today",
            .yesterday => "Yesterday",
            .this_week => "This week",
            .this_month => "This month",
            .earlier => "Earlier",
        };
    }
};

extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
/// glibc's struct tm on 64-bit Linux.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

/// Seconds east of UTC where the person is now (from TZ or /etc/localtime), 0 if unknown.
pub fn utcOffset(now: i64) i64 {
    var tm: Tm = undefined;
    if (localtime_r(&now, &tm) == null) return 0;
    return tm.gmtoff;
}

const testing = std.testing;

fn order(items: []Item) [8]u32 {
    var lines: [8]u32 = @splat(0);
    for (items, 0..) |it, i| lines[i] = it.line;
    return lines;
}

test "newest first; unknown times after known ones, later lines first" {
    var items = [_]Item{
        .{ .when = 100, .line = 1, .channel = "a" },
        .{ .when = null, .line = 2, .channel = "b" },
        .{ .when = 300, .line = 3, .channel = "a" },
        .{ .when = null, .line = 4, .channel = "c" },
        .{ .when = 200, .line = 5, .channel = "b" },
        .{ .when = 300, .line = 6, .channel = "c" },
    };
    arrange(&items, .none);
    // 300 (line 6 beats 3 on a tie), 300, 200, 100, then unknown: line 4, line 2.
    try testing.expectEqualSlices(u32, &.{ 6, 3, 5, 1, 4, 2 }, order(&items)[0..6]);
}

test "by channel: channels in order of their newest video, newest first inside" {
    var items = [_]Item{
        .{ .when = 10, .line = 1, .channel = "Blender" },
        .{ .when = 50, .line = 2, .channel = "Harbour" },
        .{ .when = 40, .line = 3, .channel = "Blender" },
        .{ .when = 30, .line = 4, .channel = "Harbour" },
        .{ .when = 20, .line = 5, .channel = "Talks" },
        .{ .when = 5, .line = 6, .channel = "" },
        .{ .when = 45, .line = 7, .channel = "Talks" },
    };
    arrange(&items, .channel);
    // Harbour (50, 30), Talks (45, 20), Blender (40, 10), unknown (5).
    try testing.expectEqualSlices(u32, &.{ 2, 4, 7, 5, 3, 1, 6 }, order(&items)[0..7]);
    // Every channel's rows are together.
    var seen: [8][]const u8 = undefined;
    var n: usize = 0;
    for (items, 0..) |it, i| if (i == 0 or !std.mem.eql(u8, it.channel, items[i - 1].channel)) {
        for (seen[0..n]) |s| try testing.expect(!std.mem.eql(u8, s, it.channel));
        seen[n] = it.channel;
        n += 1;
    };
    try testing.expectEqualStrings("Channel not known yet", (Heading{ .channel = "" }).words());
}

test "date groups go by calendar day where the person is" {
    const day = 86_400;
    // 2026-12-05 00:30 in India (+05:30) is 2026-12-04 19:00 UTC.
    const ist: i64 = 5 * 3600 + 1800;
    const now: i64 = 1_796_410_800; // 2026-12-04T19:00:00Z
    try testing.expectEqual(DateGroup.today, DateGroup.of(now - 60, now, ist));
    // 23:50 the evening before, there: yesterday, though only 40 minutes ago.
    try testing.expectEqual(DateGroup.yesterday, DateGroup.of(now - 40 * 60, now, ist));
    // In UTC, the same moment 40 minutes ago is still today.
    try testing.expectEqual(DateGroup.today, DateGroup.of(now - 40 * 60, now, 0));
    try testing.expectEqual(DateGroup.this_week, DateGroup.of(now - 3 * day, now, ist));
    try testing.expectEqual(DateGroup.this_month, DateGroup.of(now - 20 * day, now, ist));
    try testing.expectEqual(DateGroup.earlier, DateGroup.of(now - 40 * day, now, ist));
    try testing.expectEqual(DateGroup.earlier, DateGroup.of(null, now, ist));
    // A clock set back: still today, not a negative day.
    try testing.expectEqual(DateGroup.today, DateGroup.of(now + day, now, ist));
}

test "group words" {
    try testing.expectEqual(Group.channel, Group.parse("channel").?);
    try testing.expectEqual(@as(?Group, null), Group.parse("Channel"));
    try testing.expectEqualStrings("This week", DateGroup.this_week.words());
    try testing.expect((Heading{ .date = .today }).eql(.{ .date = .today }));
    try testing.expect(!(Heading{ .date = .today }).eql(.{ .channel = "x" }));
}

test "the offset comes from the system and is sane" {
    const off = utcOffset(1_796_410_800);
    try testing.expect(off >= -14 * 3600 and off <= 14 * 3600);
}
