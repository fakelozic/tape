//! The band between the window's rounded edge and a rounded box just inside one of its corners:
//! how wide it is at the sides, at 45° and all along the box's curve. Concentric corners (outer
//! radius = inner radius + inset, the outer curve a little rounder than the inner one) keep it the
//! same width all the way round. tape's corner is the house corner, not concentric with its
//! content; player.zig's test uses this to check that the corner keeps clear of the panel and the
//! "List" pill. The method is Folio's (`src/platform/chrome.zig`, `band`).

const std = @import("std");
const Shape = @import("zui").draw.canvas.Shape;

/// A window corner.
pub const Corner = enum { top_left, top_right, bottom_left, bottom_right };

/// The band between the window's edge and a box drawn just inside one of its corners, in device
/// pixels.
pub const Band = struct {
    /// From the window's left (or right) edge to the box's.
    side_x: f32,
    /// From the window's top (or bottom) edge to the box's.
    side_y: f32,
    /// From the box's corner curve where it faces the window's corner at 45°, out along that
    /// normal to the window's edge.
    diagonal: f32,
    /// The narrowest and the widest the band is along the box's corner curve, each measured out
    /// along the curve's normal.
    least: f32,
    most: f32,
};

/// Measures the band between `window`'s edge and `inner`'s at corner `at`: both are device
/// shapes, whose edge is where |x|^e + |y|^e = r^e in each corner (tape's shader draws that
/// curve half covered).
pub fn band(window: Shape, inner: Shape, at: Corner) Band {
    const left = at == .top_left or at == .bottom_left;
    const top = at == .top_left or at == .top_right;
    // Work in the corner's own frame: u and v count inward from the window's two edges.
    const side_x: f64 = if (left) (inner.cx - inner.hw) - (window.cx - window.hw) else (window.cx + window.hw) - (inner.cx + inner.hw);
    const side_y: f64 = if (top) (inner.cy - inner.hh) - (window.cy - window.hh) else (window.cy + window.hh) - (inner.cy + inner.hh);
    const r: f64 = inner.r;
    const e: f64 = inner.e;
    const steps = 90;
    var least: f64 = std.math.inf(f64);
    var most: f64 = 0;
    var diagonal: f64 = 0;
    for (0..steps + 1) |i| {
        const t = std.math.pi / 2.0 * @as(f64, @floatFromInt(i)) / steps;
        // A point on the box's corner curve, measured from the curve's centre (qx, qy >= 0)...
        const qx = r * std.math.pow(f64, @max(@cos(t), 0), 2 / e);
        const qy = r * std.math.pow(f64, @max(@sin(t), 0), 2 / e);
        // ...and its outward normal, the gradient of (qx/r)^e + (qy/r)^e, towards the corner.
        var nx = std.math.pow(f64, qx / r, e - 1);
        var ny = std.math.pow(f64, qy / r, e - 1);
        if (i == steps / 2) {
            nx = 1;
            ny = 1;
        }
        const len = @sqrt(nx * nx + ny * ny);
        const gap = outTo(window, side_x + r - qx, side_y + r - qy, -nx / len, -ny / len);
        least = @min(least, gap);
        most = @max(most, gap);
        if (i == steps / 2) diagonal = gap;
    }
    return .{
        .side_x = @floatCast(side_x),
        .side_y = @floatCast(side_y),
        .diagonal = @floatCast(diagonal),
        .least = @floatCast(least),
        .most = @floatCast(most),
    };
}

/// How far from (`u`, `v`), inside `window`'s corner frame, the ray along (`dx`, `dy`) (a unit
/// vector pointing out) meets the window's edge.
fn outTo(window: Shape, u: f64, v: f64, dx: f64, dy: f64) f64 {
    const R: f64 = window.r;
    const E: f64 = window.e;
    const inside = struct {
        fn at(rr: f64, ee: f64, x: f64, y: f64) bool {
            if (x < 0 or y < 0) return false;
            if (x >= rr or y >= rr) return true;
            return std.math.pow(f64, (rr - x) / rr, ee) + std.math.pow(f64, (rr - y) / rr, ee) <= 1;
        }
    }.at;
    var lo: f64 = 0;
    var hi: f64 = u + v + 1;
    for (0..80) |_| {
        const mid = (lo + hi) / 2;
        if (inside(R, E, u + mid * dx, v + mid * dy)) lo = mid else hi = mid;
    }
    return (lo + hi) / 2;
}

test "a circle around a circle, its radius plus the inset, keeps the band even" {
    // A box with corners of radius 10, 6 px inside a window with radius 16: exactly concentric.
    const window = Shape.init(.{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 100 }, 16, 2);
    const inner = Shape.init(.{ .x0 = 6, .y0 = 6, .x1 = 194, .y1 = 94 }, 10, 2);
    for ([_]Corner{ .top_left, .top_right, .bottom_left, .bottom_right }) |at| {
        const b = band(window, inner, at);
        try std.testing.expectApproxEqAbs(@as(f32, 6), b.diagonal, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 6), b.least, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 6), b.most, 1e-3);
    }
    // A tighter window corner widens the band at 45°.
    const tight = band(Shape.init(.{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 100 }, 4, 2), inner, .top_left);
    try std.testing.expect(tight.diagonal > 8);
}
