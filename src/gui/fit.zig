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

/// The video as mpv sizes it: the picture's shape (its display size, `video-out-params/dw` ×
/// `dh`) and the video's own rows (`h`), both turned if it was filmed sideways. The rows matter
/// too: mpv decides from them which side to fit the picture to first (`shown`).
pub const Picture = struct { w: i64, h: i64, rows: i64 };

/// The window's size before T fitted it (what it goes back to), and the one T gave it.
made: ?struct { from: Size, to: Size } = null,
/// The video closed while the desktop decided the size: back to `from` once the window floats.
waiting: bool = false,

/// T, in a floating window of size `now`: the size to take, or null when there is nothing to do.
/// `picture`: the video, once known. `least`: the smallest window. `scale`: device pixels per
/// logical one.
pub fn toggle(self: *Fit, now: Size, picture: ?Picture, least: Size, scale: f32) ?Size {
    if (self.resized(now, true)) |size| return size;
    if (self.made) |made| {
        self.* = .{};
        return made.from;
    }
    const size = trimmed(now, picture orelse return null, least, scale) orelse return null;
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

/// How many pixels the side the picture reaches across may lose, for a size mpv draws with no
/// band. At 1× there always is one within two (the test below tries many shapes and sizes).
const reach = 2;

/// A window of size `now` without the bands around the picture, which keeps its size: the side
/// the picture reaches across stays (or loses a pixel or two), the other shrinks to it (never
/// below `least`). Null when there are none or they can't be trimmed.
///
/// No bands as mpv draws them, not as the shapes say: mpv's picture is whole device pixels,
/// rounded down (`shown`), so a window rounded to the picture's shape can be a pixel wider or
/// taller than the picture, and mpv leaves that pixel black along its right or bottom edge. The
/// size is one mpv fills (`fills`). At other scales than 1× the device sizes are coarser, and
/// there may be none within `reach`: then the nearest, and the band stays.
fn trimmed(now: Size, picture: Picture, least: Size, scale: f32) ?Size {
    if (fills(now, picture, scale)) return null;
    const shape = [2]i64{ picture.w, picture.h };
    // A window wider than the picture has bands at its sides: its height stays and its width is
    // cut. Otherwise the other way round.
    const cut: usize = if (@as(i64, now[0]) * shape[1] > @as(i64, now[1]) * shape[0]) 0 else 1;
    const keep = 1 - cut;
    // The size nearest the picture's shape, for when no size near it has no band.
    var nearest: ?Size = null;
    var k = now[keep];
    while (k >= @max(least[keep], now[keep] - reach)) : (k -= 1) {
        // The picture's shape is k × `num` / `shape[keep]` along the cut side: the whole pixels
        // either side of that, the nearer first (a half rounds up).
        const num = @as(i64, k) * shape[cut];
        const below = @divFloor(num, shape[keep]);
        const rest = num - below * shape[keep];
        const above = below + @intFromBool(rest != 0);
        const sides = if (2 * rest >= shape[keep]) [2]i64{ above, below } else [2]i64{ below, above };
        for (sides) |side| {
            if (side > now[cut]) continue; // T never makes the window bigger
            var size: Size = undefined;
            size[keep] = k;
            size[cut] = @intCast(@max(side, least[cut]));
            if (k == now[keep]) nearest = nearest orelse size;
            if (side >= least[cut] and fills(size, picture, scale)) return size;
        }
    }
    const size = nearest orelse return null;
    return if (std.meta.eql(size, now)) null else size;
}

/// Whether the picture reaches all four edges of a window of `size` at `scale`, as mpv draws it
/// into the player's texture: the window in device pixels, rounded as `Player.draw` rounds it.
/// A picture a pixel bigger than the window is cut at its edge, not banded: that fills too.
fn fills(size: Size, picture: Picture, scale: f32) bool {
    const box = [2]i64{ device(size[0], scale), device(size[1], scale) };
    const got = shown(box, picture);
    return got[0] >= box[0] and got[1] >= box[1];
}

fn device(side: i32, scale: f32) i64 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(side)) * scale));
}

/// The picture's size in a box of `box` device pixels, as mpv 0.41 works it out
/// (`aspect_calc_panscan` in video/out/aspect.c, with tape's options: no panscan, no zoom, square
/// screen pixels). First across the whole width; if that is taller than the box, or shorter than
/// the video's own rows, across the whole height instead, if that isn't wider than the box. In
/// single floats, truncated, as mpv has it. mpv centres the picture by halving the room left over,
/// truncated too, so a band of one pixel lands at the right or the bottom.
fn shown(box: [2]i64, picture: Picture) [2]i64 {
    const f = struct {
        fn f(v: i64) f32 {
            return @floatFromInt(v);
        }
    }.f;
    var size = [2]i64{ box[0], @intFromFloat(f(box[0]) / f(picture.w) * f(picture.h)) };
    if (size[1] > box[1] or size[1] < picture.rows) {
        const across: i64 = @intFromFloat(f(box[1]) / f(picture.h) * f(picture.w));
        if (across <= box[0]) size = .{ across, box[1] };
    }
    return size;
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const wide_video: Picture = .{ .w = 1920, .h = 1080, .rows = 1080 };
const tall_video: Picture = .{ .w = 1080, .h = 1920, .rows = 1920 };
const smallest: Size = .{ 360, 320 };

fn expectSize(want: ?Size, got: ?Size) !void {
    try testing.expectEqual(want, got);
}

test "T trims the bands, and the picture keeps its size" {
    // Bands above and below: the width stays. At the sides: the height stays.
    try expectSize(.{ 860, 484 }, trimmed(.{ 860, 660 }, wide_video, smallest, 1));
    try expectSize(.{ 746, 420 }, trimmed(.{ 1200, 420 }, wide_video, smallest, 1));
    try expectSize(.{ 371, 660 }, trimmed(.{ 860, 660 }, tall_video, smallest, 1));
    try expectSize(.{ 400, 712 }, trimmed(.{ 400, 900 }, tall_video, smallest, 1));
    // No width-860 window has no band for this one: a pixel narrower.
    try expectSize(.{ 859, 366 }, trimmed(.{ 860, 660 }, .{ .w = 2560, .h = 1090, .rows = 1090 }, smallest, 1));
    // No bands: nothing to do.
    try expectSize(null, trimmed(.{ 960, 540 }, wide_video, smallest, 1));
    // Never below the smallest window, nor bigger than it was.
    try expectSize(.{ 500, 320 }, trimmed(.{ 500, 600 }, wide_video, smallest, 1));
    try expectSize(null, trimmed(.{ 360, 500 }, tall_video, smallest, 1));
    try expectSize(null, trimmed(smallest, wide_video, smallest, 1));
    try expectSize(.{ 360, 660 }, trimmed(.{ 860, 660 }, .{ .w = 1, .h = 1 << 40, .rows = 1 << 40 }, smallest, 1));
}

test "T leaves no black line where mpv rounds the picture down" {
    // A portrait video, 663 high: its shape is 372.94 wide. 373, the nearest, is a pixel wider
    // than the 372 mpv draws, and that pixel showed black down the window's right edge.
    try testing.expectEqual([2]i64{ 372, 663 }, shown(.{ 373, 663 }, tall_video));
    try expectSize(.{ 372, 663 }, trimmed(.{ 860, 663 }, tall_video, smallest, 1));
    // From the window with the line, T takes the pixel off.
    try expectSize(.{ 372, 663 }, trimmed(.{ 373, 663 }, tall_video, smallest, 1));
    // A small video in a bigger window: mpv fits the width first, and a 444-wide window shows a
    // 789-high picture, a black row under it in a 790-high one.
    const small_tall: Picture = .{ .w = 360, .h = 640, .rows = 640 };
    try testing.expectEqual([2]i64{ 444, 789 }, shown(.{ 444, 790 }, small_tall));
    try expectSize(.{ 444, 789 }, trimmed(.{ 900, 790 }, small_tall, smallest, 1));
}

test "T never grows the window, leaves no band at 1x, and a fitted one has nothing left to trim" {
    const videos = [_]Picture{
        wide_video,                              tall_video,
        .{ .w = 1280, .h = 720, .rows = 720 },   .{ .w = 720, .h = 1280, .rows = 1280 },
        .{ .w = 640, .h = 360, .rows = 360 },    .{ .w = 360, .h = 640, .rows = 640 },
        .{ .w = 854, .h = 480, .rows = 480 },    .{ .w = 480, .h = 854, .rows = 854 },
        .{ .w = 4, .h = 3, .rows = 1080 },       .{ .w = 1, .h = 1, .rows = 1080 },
        .{ .w = 2560, .h = 1090, .rows = 1090 }, .{ .w = 886, .h = 1920, .rows = 1920 },
        .{ .w = 1080, .h = 1350, .rows = 1350 }, .{ .w = 1440, .h = 1080, .rows = 1080 },
    };
    for (videos) |video| for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        var w: i32 = 360;
        while (w < 1600) : (w += 5) {
            var h: i32 = 320;
            while (h < 1000) : (h += 7) {
                const size = trimmed(.{ w, h }, video, smallest, scale) orelse continue;
                try testing.expect(size[0] <= w and size[1] <= h);
                // The side the picture reaches across keeps all but a pixel or two.
                try testing.expect(size[0] >= w - reach or size[1] >= h - reach);
                if (scale != 1) continue;
                // Unless the smallest window stops it, mpv's picture fills it.
                if (size[0] > smallest[0] and size[1] > smallest[1]) try testing.expect(fills(size, video, 1));
                try expectSize(null, trimmed(size, video, smallest, 1));
            }
        }
    };
}

test "T again goes back, unless the window was resized since" {
    var fit: Fit = .{};
    try expectSize(.{ 860, 484 }, fit.toggle(.{ 860, 660 }, wide_video, smallest, 1));
    // Tape's own resize, the focus, another scale: the same size again.
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    try expectSize(.{ 860, 660 }, fit.toggle(.{ 860, 484 }, wide_video, smallest, 1));
    try expectSize(.{ 860, 484 }, fit.toggle(.{ 860, 660 }, wide_video, smallest, 1));
    // Dragged bigger: that size counts now, also when its event hasn't been seen yet.
    try expectSize(.{ 1100, 619 }, fit.toggle(.{ 1100, 800 }, wide_video, smallest, 1));
    try expectSize(.{ 1100, 800 }, fit.toggle(.{ 1100, 619 }, wide_video, smallest, 1));
    // Dragged away and back to the very size T gave: the person's size, with nothing to undo.
    try expectSize(.{ 1100, 619 }, fit.toggle(.{ 1100, 800 }, wide_video, smallest, 1));
    try expectSize(null, fit.resized(.{ 1000, 700 }, true));
    try expectSize(null, fit.resized(.{ 1100, 619 }, true));
    try expectSize(null, fit.toggle(.{ 1100, 619 }, wide_video, smallest, 1));
}

test "T with nothing to do leaves nothing to go back to" {
    var fit: Fit = .{};
    try expectSize(null, fit.toggle(.{ 960, 540 }, wide_video, smallest, 1));
    try expectSize(null, fit.toggle(.{ 360, 500 }, tall_video, smallest, 1));
    try testing.expectEqual(null, fit.made);
    // Trimmed as far as the smallest window goes: that is the size to recognise.
    try expectSize(.{ 360, 500 }, fit.toggle(.{ 800, 500 }, tall_video, smallest, 1));
    try expectSize(.{ 800, 500 }, fit.toggle(.{ 360, 500 }, tall_video, smallest, 1));
}

test "the list gets the size from before T, or the one dragged since" {
    var fit: Fit = .{};
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest, 1);
    try expectSize(.{ 860, 660 }, fit.closed(.{ 860, 484 }, true));
    try expectSize(null, fit.resized(.{ 860, 660 }, true));
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest, 1);
    try expectSize(null, fit.resized(.{ 1000, 720 }, true));
    try expectSize(null, fit.closed(.{ 1000, 720 }, true));
    // Never fitted: nothing waits, for this video or the next.
    try expectSize(null, fit.closed(.{ 1000, 720 }, true));
    try expectSize(null, fit.closed(.{ 1600, 1000 }, false));
    try testing.expect(!fit.waiting);
}

test "fullscreen, maximized and snapped sizes don't end a fit" {
    var fit: Fit = .{};
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest, 1);
    try expectSize(null, fit.resized(.{ 1600, 1000 }, false));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    // Closed meanwhile: back once it floats, once.
    try expectSize(null, fit.resized(.{ 800, 1000 }, false));
    try expectSize(null, fit.closed(.{ 800, 1000 }, false));
    try expectSize(null, fit.resized(.{ 800, 1000 }, false));
    try expectSize(.{ 860, 660 }, fit.resized(.{ 860, 484 }, true));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
    // It floats at another size: that one stays.
    _ = fit.toggle(.{ 860, 660 }, wide_video, smallest, 1);
    try expectSize(null, fit.closed(.{ 1600, 1000 }, false));
    try expectSize(null, fit.resized(.{ 900, 700 }, true));
    try expectSize(null, fit.resized(.{ 860, 484 }, true));
}
