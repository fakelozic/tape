//! T's sizes: the window takes the shape of the picture it shows, and goes back. Only sizes
//! here (logical pixels, without the shadow); app.zig asks the window for them.
//!
//! The way back holds for as long as the window has the size T gave it. Any other size while it
//! floats means the person (or the desktop) resized it since: that size counts from then on, and
//! T fits the picture in it afresh. Focus, scale and the desktop's own sizes (fullscreen,
//! maximized, snapped) don't end a fit.

const std = @import("std");

const Fit = @This();

pub const Size = [2]i32;

/// The window's size before T fitted it (what it goes back to), and the one T gave it.
made: ?struct { from: Size, to: Size } = null,
/// The video closed while the desktop decided the size: back to `from` once the window floats.
waiting: bool = false,

/// T, in a floating window of size `now`: the size to take, or null when there is nothing to do.
/// `picture`: the picture's shape, once known. `least`: the smallest window.
pub fn toggle(self: *Fit, now: Size, picture: ?[2]i64, least: Size) ?Size {
    if (self.resized(now, true)) |size| return size;
    if (self.made) |made| {
        self.* = .{};
        return made.from;
    }
    const size = trimmed(now, picture orelse return null, least) orelse return null;
    self.made = .{ .from = now, .to = size };
    return size;
}

/// The window's size may have changed: to `now`. Returns the size to go back to, if a video that
/// closed left one and the window floats again.
pub fn resized(self: *Fit, now: Size, floating: bool) ?Size {
    if (!floating) return null;
    const made = self.made orelse return null;
    const ours = std.meta.eql(made.to, now);
    if (ours and !self.waiting) return null;
    self.* = .{};
    return if (ours) made.from else null;
}

/// The video closed: the size the list goes back to, if T's still holds and the window floats.
pub fn closed(self: *Fit, now: Size, floating: bool) ?Size {
    self.waiting = self.made != null;
    return self.resized(now, floating);
}

/// A window of size `now` without the bands around the picture, which keeps its size: the side
/// the picture fills stays, the other shrinks to it (never below `least`). Null when there are
/// none, to the pixel, or they can't be trimmed.
fn trimmed(now: Size, picture: [2]i64, least: Size) ?Size {
    const tall = scaled(now[0], picture[1], picture[0]);
    const wide = scaled(now[1], picture[0], picture[1]);
    // One side rounded from the other is the picture's shape already. Rounding it back could take
    // off another pixel, as if there were bands.
    if (tall == now[1] or wide == now[0]) return null;
    const size: Size = if (tall < now[1])
        .{ now[0], @max(least[1], @as(i32, @intCast(tall))) }
    else
        .{ @max(least[0], @as(i32, @intCast(wide))), now[1] };
    return if (std.meta.eql(size, now)) null else size;
}

/// `side` × `a` / `b`, to the nearest pixel.
fn scaled(side: i32, a: i64, b: i64) i64 {
    return @divTrunc(@as(i64, side) * a + @divTrunc(b, 2), b);
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const wide_video: [2]i64 = .{ 1920, 1080 };
const tall_video: [2]i64 = .{ 1080, 1920 };
const smallest: Size = .{ 360, 320 };

fn expectSize(want: ?Size, got: ?Size) !void {
    try testing.expectEqual(want, got);
}

test "T trims the bands, and the picture keeps its size" {
    // Bands above and below: the width stays. At the sides: the height stays.
    try expectSize(.{ 860, 484 }, trimmed(.{ 860, 660 }, wide_video, smallest));
    try expectSize(.{ 747, 420 }, trimmed(.{ 1200, 420 }, wide_video, smallest));
    try expectSize(.{ 371, 660 }, trimmed(.{ 860, 660 }, tall_video, smallest));
    try expectSize(.{ 400, 711 }, trimmed(.{ 400, 900 }, tall_video, smallest));
    try expectSize(.{ 860, 366 }, trimmed(.{ 860, 660 }, .{ 2560, 1090 }, smallest));
    // No bands: nothing to do.
    try expectSize(null, trimmed(.{ 960, 540 }, wide_video, smallest));
    // Never below the smallest window, nor bigger than it was.
    try expectSize(.{ 500, 320 }, trimmed(.{ 500, 600 }, wide_video, smallest));
    try expectSize(null, trimmed(.{ 360, 500 }, tall_video, smallest));
    try expectSize(null, trimmed(smallest, wide_video, smallest));
    try expectSize(.{ 360, 660 }, trimmed(.{ 860, 660 }, .{ 1, 1 << 40 }, smallest));
}

test "T never grows the window, and a fitted one has nothing left to trim" {
    for ([_][2]i64{ wide_video, tall_video, .{ 4, 3 }, .{ 1, 1 }, .{ 2560, 1090 }, .{ 886, 1920 } }) |video| {
        var w: i32 = 360;
        while (w < 1400) : (w += 13) {
            var h: i32 = 320;
            while (h < 1100) : (h += 7) {
                const size = trimmed(.{ w, h }, video, smallest) orelse continue;
                try testing.expect(size[0] <= w and size[1] <= h);
                try testing.expect(size[0] == w or size[1] == h);
                try expectSize(null, trimmed(size, video, smallest));
            }
        }
    }
}

test "T again goes back, unless the window was resized since" {
    var fit: Fit = .{};
    try expectSize(.{ 860, 484 }, fit.toggle(.{ 860, 660 }, wide_video, smallest));
    // Tape's own resize, the focus, another scale: the same size again.
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    try expectSize(.{ 860, 660 }, fit.toggle(.{ 860, 484 }, wide_video, smallest));
    try expectSize(.{ 860, 484 }, fit.toggle(.{ 860, 660 }, wide_video, smallest));
    // Dragged bigger: that size counts now, also when its event hasn't been seen yet.
    try expectSize(.{ 1100, 619 }, fit.toggle(.{ 1100, 800 }, wide_video, smallest));
    try expectSize(.{ 1100, 800 }, fit.toggle(.{ 1100, 619 }, wide_video, smallest));
    // Dragged away and back to the very size T gave: the person's size, with nothing to undo.
    try expectSize(.{ 1100, 619 }, fit.toggle(.{ 1100, 800 }, wide_video, smallest));
    try expectSize(null, fit.resized(.{ 1000, 700 }, true));
    try expectSize(null, fit.resized(.{ 1100, 619 }, true));
    try expectSize(null, fit.toggle(.{ 1100, 619 }, wide_video, smallest));
}

test "T with nothing to do leaves nothing to go back to" {
    var fit: Fit = .{};
    try expectSize(null, fit.toggle(.{ 960, 540 }, wide_video, smallest));
    try expectSize(null, fit.toggle(.{ 360, 500 }, tall_video, smallest));
    try testing.expectEqual(null, fit.made);
    // Trimmed as far as the smallest window goes: that is the size to recognise.
    try expectSize(.{ 360, 500 }, fit.toggle(.{ 800, 500 }, tall_video, smallest));
    try expectSize(.{ 800, 500 }, fit.toggle(.{ 360, 500 }, tall_video, smallest));
}

test "the list gets the size from before T, or the one dragged since" {
    var fit: Fit = .{};
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest);
    try expectSize(.{ 860, 660 }, fit.closed(.{ 860, 484 }, true));
    try expectSize(null, fit.resized(.{ 860, 660 }, true));
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest);
    try expectSize(null, fit.resized(.{ 1000, 720 }, true));
    try expectSize(null, fit.closed(.{ 1000, 720 }, true));
    // Never fitted: nothing waits, for this video or the next.
    try expectSize(null, fit.closed(.{ 1000, 720 }, true));
    try expectSize(null, fit.closed(.{ 1600, 1000 }, false));
    try testing.expect(!fit.waiting);
}

test "fullscreen, maximized and snapped sizes don't end a fit" {
    var fit: Fit = .{};
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest);
    try expectSize(null, fit.resized(.{ 1600, 1000 }, false));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    // Closed meanwhile: back once it floats, once.
    try expectSize(null, fit.resized(.{ 800, 1000 }, false));
    try expectSize(null, fit.closed(.{ 800, 1000 }, false));
    try expectSize(null, fit.resized(.{ 800, 1000 }, false));
    try expectSize(.{ 860, 660 }, fit.resized(.{ 860, 484 }, true));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    // It floats at another size: that one stays.
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest);
    try expectSize(null, fit.closed(.{ 1600, 1000 }, false));
    try expectSize(null, fit.resized(.{ 900, 700 }, true));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
}
