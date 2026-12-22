//! The playback speed: 0.25× to 4×, chosen on one slider. The marks stand evenly along it, so the
//! slow side mirrors the fast one with 1× in the middle; between two marks the speed runs straight.

const std = @import("std");

pub const least: f64 = 0.25;
pub const most: f64 = 4;

pub const Mark = struct {
    speed: f64,
    /// Its number stands under it. The others are only small lines, to keep the slider calm.
    words: ?[]const u8 = null,
};

pub const marks = [_]Mark{
    .{ .speed = 0.25, .words = "0.25" },
    .{ .speed = 0.35 },
    .{ .speed = 0.5, .words = "0.5" },
    .{ .speed = 0.75 },
    .{ .speed = 1, .words = "1" },
    .{ .speed = 1.5 },
    .{ .speed = 2, .words = "2" },
    .{ .speed = 3 },
    .{ .speed = 4, .words = "4" },
};
const gaps: f64 = marks.len - 1;

/// A press this near a mark (logical pixels) means the mark.
const press_hold: f32 = 10;
/// Dragging past one, it holds on this near it: little, so the speeds beside it can be had too.
const drag_hold: f32 = 4;

/// The nearest speed on offer: in steps of 0.05.
pub fn tidy(v: f64) f64 {
    if (std.math.isNan(v)) return 1;
    return @round(std.math.clamp(v, least, most) * 20) / 20;
}

/// How far along the slider `v` is, 0 to 1.
pub fn place(v: f64) f32 {
    const s = std.math.clamp(v, least, most);
    var i: usize = 0;
    while (i + 2 < marks.len and s > marks[i + 1].speed) i += 1;
    const a = marks[i].speed;
    const b = marks[i + 1].speed;
    return @floatCast((@as(f64, @floatFromInt(i)) + (s - a) / (b - a)) / gaps);
}

/// The speed `f` (0 to 1) along the slider.
fn along(f: f64) f64 {
    const x = std.math.clamp(f, 0, 1) * gaps;
    const i: usize = @intFromFloat(@min(@floor(x), gaps - 1));
    const a = marks[i].speed;
    const b = marks[i + 1].speed;
    return a + (x - @as(f64, @floatFromInt(i))) * (b - a);
}

/// The speed for a pointer `x` pixels into a slider `width` long: just pressed, or dragging.
pub fn at(x: f32, width: f32, how: enum { press, drag }) f64 {
    const hold = if (how == .press) press_hold else drag_hold;
    for (marks) |m| if (@abs(x - place(m.speed) * width) < hold) return m.speed;
    return tidy(along(x / @max(width, 1)));
}

/// One step faster or slower: 0.05, and 0.1 from 2× up.
pub fn step(v: f64, faster: bool) f64 {
    const big = if (faster) v > 1.99 else v > 2.01;
    const by: f64 = if (big) 0.1 else 0.05;
    return tidy(if (faster) v + by else v - by);
}

/// The speed as the button shows it: "1.25×".
pub fn words(buf: []u8, v: f64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}×", .{tidy(v)}) catch "";
}

test "the marks stand evenly, the slow side mirroring the fast one" {
    const t = std.testing;
    for (marks, 0..) |m, i| try t.expectApproxEqAbs(@as(f32, @floatFromInt(i)) / 8, place(m.speed), 1e-6);
    try t.expectEqual(@as(f32, 0.5), place(1));
    try t.expectEqual(@as(f32, 0), place(0.1));
    try t.expectEqual(@as(f32, 1), place(9));
}

test "every speed on offer is where the slider puts it" {
    var v = least;
    while (v <= most + 0.001) : (v += 0.05) {
        const s = tidy(v);
        try std.testing.expectApproxEqAbs(s, tidy(along(place(s))), 1e-9);
    }
}

test "a press near a mark means the mark; dragging, only right at it" {
    const t = std.testing;
    const w: f32 = 268;
    const two = place(2) * w;
    try t.expectEqual(@as(f64, 2), at(two + 9, w, .press));
    try t.expectEqual(@as(f64, 2), at(two - 3, w, .drag));
    try t.expect(at(two + 9, w, .drag) > 2);
    // Past the ends: the ends.
    try t.expectEqual(least, at(-30, w, .press));
    try t.expectEqual(most, at(w + 30, w, .drag));
}

test "steps of 0.05, and of 0.1 from 2× up" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 1.05), step(1, true));
    try t.expectEqual(@as(f64, 0.95), step(1, false));
    try t.expectEqual(@as(f64, 2), step(1.95, true));
    try t.expectEqual(@as(f64, 2.1), step(2, true));
    try t.expectEqual(@as(f64, 2), step(2.1, false));
    try t.expectEqual(@as(f64, 1.95), step(2, false));
    try t.expectEqual(most, step(most, true));
    try t.expectEqual(least, step(least, false));
}

test "the speed in words" {
    var b: [16]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("1×", words(&b, 1));
    try t.expectEqualStrings("0.35×", words(&b, 0.35));
    try t.expectEqualStrings("1.15×", words(&b, 1.1500001));
    try t.expectEqualStrings("4×", words(&b, 7));
    try t.expectEqualStrings("1×", words(&b, std.math.nan(f64)));
}
