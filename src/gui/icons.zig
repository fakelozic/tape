//! The icons, from the design's SVG paths (24×24, round line ends), drawn on the CPU at the size
//! they show and kept in the alpha atlas. Strokes are measured by distance to the path, so ends
//! and joins come out round; fills use the non-zero rule, 4×4 samples a pixel.
//! AFTER ZUI 0.5.0: these are the signs all our apps share; take zui's own set if it has one then.

const std = @import("std");
const gfx = @import("gfx.zig");
const atlas_mod = @import("atlas.zig");

pub const Icon = enum {
    /// Shows and hides the list of places.
    side,
    search,
    paste,
    dots,
    close,
    /// The places.
    later,
    down,
    eye,
    trash,
    /// What can be done with a video.
    play,
    pause,
    stop,
    arrow,
    again,
    outside,
    folder,
    doc,
    /// The footer.
    list,
    grid,
    /// The player.
    back,
    back10,
    forward10,
    volume,
    muted,
    subtitles,
    fullscreen,
    unfullscreen,
    /// Double chevrons, for the player's seek badge.
    rewind,
    fast_forward,
    /// The window's own buttons, as `zui.ui.window_buttons` draws them.
    minimize,
    maximize,
    restore,
    shut,
};

/// An SVG path: its line, `width` thick, and how much of what it encloses is filled.
const Part = struct { d: []const u8, width: f32 = 1.75, fill: f32 = 0 };

/// How much a sign's body is filled: as in all our apps, faintly.
const light = 0.22;

fn parts(icon: Icon) []const Part {
    return switch (icon) {
        .side => &.{
            .{ .d = "M4.5 3.75h15a2.25 2.25 0 0 1 2.25 2.25v12a2.25 2.25 0 0 1-2.25 2.25h-15a2.25 2.25 0 0 1-2.25-2.25V6a2.25 2.25 0 0 1 2.25-2.25M8.25 3.75v16.5" },
            .{ .d = "M2.25 3.75h6v16.5h-6z", .width = 0, .fill = light },
        },
        .search => &.{
            .{ .d = "M17.25 10.5a6.75 6.75 0 1 1-13.5 0 6.75 6.75 0 1 1 13.5 0", .fill = light },
            .{ .d = "M15.5 15.5l5.5 5.5" },
        },
        .paste => &.{.{ .d = "M8 5H6.5A1.5 1.5 0 0 0 5 6.5v13A1.5 1.5 0 0 0 6.5 21h11a1.5 1.5 0 0 0 1.5-1.5v-13A1.5 1.5 0 0 0 17.5 5H16M9.2 3h5.6a1.2 1.2 0 0 1 1.2 1.2v1.6a1.2 1.2 0 0 1-1.2 1.2H9.2A1.2 1.2 0 0 1 8 5.8V4.2A1.2 1.2 0 0 1 9.2 3zM12 11v6M9 14h6" }},
        .dots => &.{.{ .d = "M5 12h.01M12 12h.01M19 12h.01", .width = 3.6 }},
        .close => &.{.{ .d = "M6 6l12 12M18 6L6 18" }},
        .later => &.{
            .{ .d = "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0", .fill = light },
            .{ .d = "M12 6.8V12l3.3 2.1" },
        },
        .down => &.{.{ .d = "M11.25 3v11.6M6 9.75L11.25 15l5.25-5.25M2.25 15.75V18a2.25 2.25 0 0 0 2.25 2.25H18a2.25 2.25 0 0 0 2.25-2.25v-2.25" }},
        .eye => &.{
            .{ .d = "M2 12Q12-3 22 12 12 27 2 12", .fill = light },
            .{ .d = "M15 12a3 3 0 1 1-6 0 3 3 0 1 1 6 0" },
        },
        .trash => &.{
            .{ .d = "M5.25 6.75V19.5a2.25 2.25 0 0 0 2.25 2.25h9a2.25 2.25 0 0 0 2.25-2.25V6.75", .fill = light },
            .{ .d = "M3 6.75h18M8.25 6.75V4.5a2.25 2.25 0 0 1 2.25-2.25h3a2.25 2.25 0 0 1 2.25 2.25v2.25M9.75 11.25v6M14.25 11.25v6" },
        },
        .play => &.{.{ .d = "M7 4.8v14.4a.8.8 0 0 0 1.2.7l11.3-7.2a.8.8 0 0 0 0-1.4L8.2 4.1A.8.8 0 0 0 7 4.8Z", .fill = 1 }},
        .pause => &.{.{ .d = "M7 5h4v14H7zM13 5h4v14h-4z", .width = 0, .fill = 1 }},
        .stop => &.{.{ .d = "M7.5 7.5h9v9h-9z", .fill = 1 }},
        .arrow => &.{.{ .d = "M12 5v14M6.5 13.5L12 19l5.5-5.5" }},
        .again => &.{.{ .d = "M3.75 5.25v6h6M3.75 11.25a8.3 8.3 0 1 1 2 7" }},
        .outside => &.{.{ .d = "M13.5 3.75h6.75v6.75M20.25 3.75l-9 9M18.75 14.25V18a2.25 2.25 0 0 1-2.25 2.25H6a2.25 2.25 0 0 1-2.25-2.25V7.5a2.25 2.25 0 0 1 2.25-2.25h3.75" }},
        .folder => &.{.{ .d = "M2.25 18V6a2.25 2.25 0 0 1 2.25-2.25h4.3q1.2 0 1.9.9l1.6 2.1h7.2a2.25 2.25 0 0 1 2.25 2.25v9a2.25 2.25 0 0 1-2.25 2.25h-15a2.25 2.25 0 0 1-2.25-2.25", .fill = light }},
        .doc => &.{
            .{ .d = "M12.75 2.25H7.5a2.25 2.25 0 0 0-2.25 2.25v15a2.25 2.25 0 0 0 2.25 2.25h9a2.25 2.25 0 0 0 2.25-2.25V8.25z", .fill = light },
            .{ .d = "M12.75 2.25v6h6M9.4 12.75h5.2M9.4 17.25h5.2" },
        },
        .list => &.{.{ .d = "M8.25 5h12M8.25 12h12M8.25 19h12M3.75 5h.1M3.75 12h.1M3.75 19h.1" }},
        .grid => &.{.{ .d = "M3.75 3.75h6v6h-6zM14.25 3.75h6v6h-6zM3.75 14.25h6v6h-6zM14.25 14.25h6v6h-6z", .fill = light }},
        .back => &.{.{ .d = "M15 5l-7 7 7 7" }},
        // The player's own signs are bolder than the list's: they lie over a moving picture.
        .back10 => &.{.{ .d = "M3 12a9 9 0 1 0 3-6.7L3 8M3 3v5h5", .width = 2 }},
        .forward10 => &.{.{ .d = "M21 12a9 9 0 1 1-3-6.7L21 8M21 3v5h-5", .width = 2 }},
        .volume => &.{
            .{ .d = "M11 5L6 9H2v6h4l5 4z", .width = 2, .fill = 1 },
            .{ .d = "M15.5 8.5a5 5 0 0 1 0 7M19 5a10 10 0 0 1 0 14", .width = 2 },
        },
        .muted => &.{
            .{ .d = "M11 5L6 9H2v6h4l5 4z", .width = 2, .fill = 1 },
            .{ .d = "M15.5 9.5l5 5M20.5 9.5l-5 5", .width = 2 },
        },
        .subtitles => &.{.{ .d = "M6 5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3V8a3 3 0 0 1 3-3zM10 10.5a2 2 0 1 0 0 3M17 10.5a2 2 0 1 0 0 3", .width = 2 }},
        .fullscreen => &.{.{ .d = "M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5", .width = 2 }},
        .unfullscreen => &.{.{ .d = "M9 4v5H4M15 4v5h5M9 20v-5H4M15 20v-5h5", .width = 2 }},
        .rewind => &.{.{ .d = "M11.5 6l-6 6 6 6M18.5 6l-6 6 6 6", .width = 2.4 }},
        .fast_forward => &.{.{ .d = "M5.5 6l6 6-6 6M12.5 6l6 6-6 6", .width = 2.4 }},
        .minimize => &.{.{ .d = "M6 12h12", .width = 2.6 }},
        .maximize => &.{.{ .d = "M7.5 6h9a1.5 1.5 0 0 1 1.5 1.5v9a1.5 1.5 0 0 1-1.5 1.5h-9a1.5 1.5 0 0 1-1.5-1.5v-9a1.5 1.5 0 0 1 1.5-1.5Z", .width = 2.6 }},
        .restore => &.{.{ .d = "M6 9h7.5a1.5 1.5 0 0 1 1.5 1.5v7.5a1.5 1.5 0 0 1-1.5 1.5h-7.5a1.5 1.5 0 0 1-1.5-1.5v-7.5a1.5 1.5 0 0 1 1.5-1.5ZM9 4.5h7.5a3 3 0 0 1 3 3v7.5", .width = 2.6 }},
        .shut => &.{.{ .d = "M6 6l12 12M18 6L6 18", .width = 2.6 }},
    };
}

const Vec = struct { x: f32, y: f32 };

/// A path flattened into polylines.
const Outline = struct {
    points: std.ArrayList(Vec) = .empty,
    /// Where each polyline starts in `points`, and whether it is closed.
    starts: std.ArrayList(struct { at: usize, closed: bool }) = .empty,
};

const Parser = struct {
    d: []const u8,
    i: usize = 0,

    fn skip(p: *Parser) void {
        while (p.i < p.d.len and (p.d[p.i] == ' ' or p.d[p.i] == ',' or p.d[p.i] == '\n')) p.i += 1;
    }

    fn command(p: *Parser) ?u8 {
        p.skip();
        if (p.i < p.d.len and std.ascii.isAlphabetic(p.d[p.i])) {
            p.i += 1;
            return p.d[p.i - 1];
        }
        return null;
    }

    fn hasNumber(p: *Parser) bool {
        p.skip();
        if (p.i >= p.d.len) return false;
        const c = p.d[p.i];
        return std.ascii.isDigit(c) or c == '-' or c == '.' or c == '+';
    }

    fn number(p: *Parser) f32 {
        p.skip();
        const start = p.i;
        if (p.i < p.d.len and (p.d[p.i] == '-' or p.d[p.i] == '+')) p.i += 1;
        var dot = false;
        while (p.i < p.d.len) : (p.i += 1) {
            const c = p.d[p.i];
            if (c == '.') {
                if (dot) break;
                dot = true;
            } else if (!std.ascii.isDigit(c)) break;
        }
        return std.fmt.parseFloat(f32, p.d[start..p.i]) catch 0;
    }

    /// Arc flags may be written without separators ("a1 1 0 1 1 2 3" or "a1 1 0 11 2 3").
    fn flag(p: *Parser) bool {
        p.skip();
        if (p.i >= p.d.len) return false;
        const c = p.d[p.i];
        p.i += 1;
        return c == '1';
    }
};

fn flatten(gpa: std.mem.Allocator, d: []const u8, out: *Outline) !void {
    var p: Parser = .{ .d = d };
    var cur: Vec = .{ .x = 0, .y = 0 };
    var start: Vec = cur;
    var last_ctrl: ?Vec = null;
    var cmd: u8 = 'M';
    while (true) {
        if (p.command()) |c| {
            cmd = c;
        } else if (!p.hasNumber()) break;
        const rel = std.ascii.isLower(cmd);
        const base: Vec = if (rel) cur else .{ .x = 0, .y = 0 };
        switch (std.ascii.toUpper(cmd)) {
            'M' => {
                cur = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                start = cur;
                try out.starts.append(gpa, .{ .at = out.points.items.len, .closed = false });
                try out.points.append(gpa, cur);
                // Further pairs after a move are lines.
                cmd = if (rel) 'l' else 'L';
                last_ctrl = null;
            },
            'L' => {
                cur = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                try out.points.append(gpa, cur);
                last_ctrl = null;
            },
            'H' => {
                cur.x = (if (rel) cur.x else 0) + p.number();
                try out.points.append(gpa, cur);
                last_ctrl = null;
            },
            'V' => {
                cur.y = (if (rel) cur.y else 0) + p.number();
                try out.points.append(gpa, cur);
                last_ctrl = null;
            },
            'C', 'S' => {
                const upper = std.ascii.toUpper(cmd);
                const c1: Vec = if (upper == 'C') .{ .x = base.x + p.number(), .y = base.y + p.number() } else if (last_ctrl) |lc| .{ .x = 2 * cur.x - lc.x, .y = 2 * cur.y - lc.y } else cur;
                const c2: Vec = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                const end: Vec = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                const steps = 16;
                for (1..steps + 1) |k| {
                    const t: f32 = @as(f32, @floatFromInt(k)) / steps;
                    const u = 1 - t;
                    try out.points.append(gpa, .{
                        .x = u * u * u * cur.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x,
                        .y = u * u * u * cur.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y,
                    });
                }
                last_ctrl = c2;
                cur = end;
            },
            // A parabola: one handle for both ends.
            'Q' => {
                const c: Vec = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                const end: Vec = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                const steps = 16;
                for (1..steps + 1) |k| {
                    const t: f32 = @as(f32, @floatFromInt(k)) / steps;
                    const u = 1 - t;
                    try out.points.append(gpa, .{
                        .x = u * u * cur.x + 2 * u * t * c.x + t * t * end.x,
                        .y = u * u * cur.y + 2 * u * t * c.y + t * t * end.y,
                    });
                }
                last_ctrl = null;
                cur = end;
            },
            'A' => {
                const rx = p.number();
                const ry = p.number();
                const rot = p.number();
                const large = p.flag();
                const sweep = p.flag();
                const end: Vec = .{ .x = base.x + p.number(), .y = base.y + p.number() };
                try arc(gpa, out, cur, end, rx, ry, rot, large, sweep);
                cur = end;
                last_ctrl = null;
            },
            'Z' => {
                if (out.starts.items.len > 0) out.starts.items[out.starts.items.len - 1].closed = true;
                cur = start;
                last_ctrl = null;
            },
            else => break,
        }
    }
}

/// SVG's endpoint arc, as points (the spec's appendix B.2.4).
fn arc(gpa: std.mem.Allocator, out: *Outline, from: Vec, to: Vec, rx_in: f32, ry_in: f32, rot_deg: f32, large: bool, sweep: bool) !void {
    var rx = @abs(rx_in);
    var ry = @abs(ry_in);
    if (rx == 0 or ry == 0) return out.points.append(gpa, to);
    const phi = rot_deg * std.math.pi / 180;
    const cp = @cos(phi);
    const sp = @sin(phi);
    const dx = (from.x - to.x) / 2;
    const dy = (from.y - to.y) / 2;
    const x1 = cp * dx + sp * dy;
    const y1 = -sp * dx + cp * dy;
    const lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
    if (lambda > 1) {
        rx *= @sqrt(lambda);
        ry *= @sqrt(lambda);
    }
    const num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
    const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    var k = @sqrt(@max(0, num / den));
    if (large == sweep) k = -k;
    const cx1 = k * rx * y1 / ry;
    const cy1 = -k * ry * x1 / rx;
    const cx = cp * cx1 - sp * cy1 + (from.x + to.x) / 2;
    const cy = sp * cx1 + cp * cy1 + (from.y + to.y) / 2;
    const a1 = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
    var da = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - a1;
    if (sweep and da < 0) da += 2 * std.math.pi;
    if (!sweep and da > 0) da -= 2 * std.math.pi;
    const steps: usize = @max(4, @as(usize, @intFromFloat(@abs(da) * @max(rx, ry) * 2)));
    for (1..steps + 1) |i| {
        const a = a1 + da * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const ex = rx * @cos(a);
        const ey = ry * @sin(a);
        try out.points.append(gpa, .{ .x = cp * ex - sp * ey + cx, .y = sp * ex + cp * ey + cy });
    }
}

fn polylines(o: *const Outline, callback: anytype) void {
    for (o.starts.items, 0..) |s, n| {
        const end = if (n + 1 < o.starts.items.len) o.starts.items[n + 1].at else o.points.items.len;
        callback.line(o.points.items[s.at..end], s.closed);
    }
}

fn segmentDistance(p: Vec, a: Vec, b: Vec) f32 {
    const abx = b.x - a.x;
    const aby = b.y - a.y;
    const len2 = abx * abx + aby * aby;
    const t = if (len2 == 0) 0 else std.math.clamp(((p.x - a.x) * abx + (p.y - a.y) * aby) / len2, 0, 1);
    const qx = a.x + t * abx - p.x;
    const qy = a.y + t * aby - p.y;
    return @sqrt(qx * qx + qy * qy);
}

/// Draws `icon` into `out` (`size`×`size` alpha), each pixel the most of any part's coverage.
pub fn render(gpa: std.mem.Allocator, icon: Icon, size: u32, out: []u8) !void {
    @memset(out, 0);
    const k = @as(f32, @floatFromInt(size)) / 24.0;
    for (parts(icon)) |part| {
        var o: Outline = .{};
        defer o.points.deinit(gpa);
        defer o.starts.deinit(gpa);
        try flatten(gpa, part.d, &o);
        // Into pixels.
        for (o.points.items) |*pt| {
            pt.x *= k;
            pt.y *= k;
        }
        const half = part.width * k / 2;
        for (0..size) |py| for (0..size) |px| {
            const centre: Vec = .{ .x = @as(f32, @floatFromInt(px)) + 0.5, .y = @as(f32, @floatFromInt(py)) + 0.5 };
            var cover: f32 = 0;
            if (part.width > 0) {
                var best: f32 = 1e9;
                for (o.starts.items, 0..) |s, n| {
                    const end = if (n + 1 < o.starts.items.len) o.starts.items[n + 1].at else o.points.items.len;
                    const pts = o.points.items[s.at..end];
                    if (pts.len == 1) best = @min(best, segmentDistance(centre, pts[0], pts[0]));
                    for (1..pts.len) |i| best = @min(best, segmentDistance(centre, pts[i - 1], pts[i]));
                    if (s.closed and pts.len > 1) best = @min(best, segmentDistance(centre, pts[pts.len - 1], pts[0]));
                }
                cover = std.math.clamp(half - best + 0.5, 0, 1);
            }
            if (part.fill > 0) {
                var inside: u32 = 0;
                for (0..4) |sy| for (0..4) |sx| {
                    const sp: Vec = .{
                        .x = @as(f32, @floatFromInt(px)) + (@as(f32, @floatFromInt(sx)) + 0.5) / 4,
                        .y = @as(f32, @floatFromInt(py)) + (@as(f32, @floatFromInt(sy)) + 0.5) / 4,
                    };
                    if (winding(&o, sp) != 0) inside += 1;
                };
                cover = @max(cover, part.fill * @as(f32, @floatFromInt(inside)) / 16);
            }
            const v: u8 = @intFromFloat(@round(cover * 255));
            const i = py * size + px;
            out[i] = @max(out[i], v);
        };
    }
}

/// Non-zero winding number of `p` (every polyline counts as closed for filling).
fn winding(o: *const Outline, p: Vec) i32 {
    var w: i32 = 0;
    for (o.starts.items, 0..) |s, n| {
        const end = if (n + 1 < o.starts.items.len) o.starts.items[n + 1].at else o.points.items.len;
        const pts = o.points.items[s.at..end];
        if (pts.len < 2) continue;
        for (0..pts.len) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % pts.len];
            if (a.y <= p.y) {
                if (b.y > p.y and (b.x - a.x) * (p.y - a.y) - (p.x - a.x) * (b.y - a.y) > 0) w += 1;
            } else if (b.y <= p.y and (b.x - a.x) * (p.y - a.y) - (p.x - a.x) * (b.y - a.y) < 0) w -= 1;
        }
    }
    return w;
}

pub const Key = struct { icon: Icon, size: u32 };
const Entry = struct { slot: atlas_mod.Slot, generation: u32 };

/// Icons drawn so far, by size, in the alpha atlas they share with glyphs.
pub const Cache = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    /// Draws `icon` `size` logical pixels square, centred on (`cx`, `cy`).
    pub fn draw(self: *Cache, atlas: *atlas_mod.Atlas, painter: *gfx.Painter, icon: Icon, cx: f32, cy: f32, size: f32, color: gfx.Color) void {
        const s = painter.scale;
        const px: u32 = @intFromFloat(@round(size * s));
        if (px == 0) return;
        const key: Key = .{ .icon = icon, .size = px };
        const slot: ?atlas_mod.Slot = self.find(atlas, key) catch |err| switch (err) {
            error.Full => null, // `Fonts.settle` finds it room
            error.Undrawable => return,
        };
        const f: f32 = @floatFromInt(px);
        const c = painter.toPhys(cx, cy);
        const at = [2]f32{ gfx.whole(c[0] - f / 2), gfx.whole(c[1] - f / 2) };
        const u = painter.use(atlas.texture, .{ .at = at, .picture = .{ .icon = key }, .color = false }, color) orelse return;
        if (slot) |s_| place(atlas, painter, u, s_);
    }

    /// Where icon `key` is in the atlas, drawn into it if it wasn't there.
    pub fn find(self: *Cache, atlas: *atlas_mod.Atlas, key: Key) atlas_mod.Error!atlas_mod.Slot {
        if (self.entries.get(key)) |e| if (e.generation == atlas.generation) return e.slot;
        const px = key.size;
        const slot = try atlas.room(px, px);
        const pixels = self.gpa.alloc(u8, px * px) catch return error.Undrawable;
        defer self.gpa.free(pixels);
        render(self.gpa, key.icon, px, pixels) catch return error.Undrawable;
        atlas.put(slot, pixels, px);
        self.entries.put(self.gpa, key, .{ .slot = slot, .generation = atlas.generation }) catch {};
        return slot;
    }

    pub fn place(atlas: *const atlas_mod.Atlas, painter: *gfx.Painter, u: atlas_mod.Use, slot: atlas_mod.Slot) void {
        painter.place(u, .{ u.at[0], u.at[1], @floatFromInt(slot.w), @floatFromInt(slot.h) }, atlas.uv(slot));
    }
};

test "every icon draws something" {
    const gpa = std.testing.allocator;
    var buf: [48 * 48]u8 = undefined;
    for (std.enums.values(Icon)) |icon| {
        try render(gpa, icon, 48, &buf);
        var ink: usize = 0;
        for (buf) |v| ink += @intFromBool(v > 128);
        std.testing.expect(ink > 30) catch |err| {
            std.debug.print("{s}: {d} dark pixels\n", .{ @tagName(icon), ink });
            return err;
        };
        if (std.c.getenv("TAPE_SHOW_ICONS") != null) {
            std.debug.print("{s}\n", .{@tagName(icon)});
            for (0..24) |y| {
                for (0..48) |x| std.debug.print("{s}", .{if (buf[y * 2 * 48 + x] > 170) "#" else if (buf[y * 2 * 48 + x] > 60) "+" else "."});
                std.debug.print("\n", .{});
            }
        }
    }
}

test "a filled square is solid inside and empty outside" {
    var buf: [24 * 24]u8 = undefined;
    try render(std.testing.allocator, .stop, 24, &buf);
    try std.testing.expectEqual(@as(u8, 255), buf[12 * 24 + 12]);
    try std.testing.expectEqual(@as(u8, 0), buf[2 * 24 + 2]);
}
