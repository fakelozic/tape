//! What a frame shows when a glyph atlas fills up while it is being built. The real list screen,
//! fonts, icons, painter and uploads, with atlases far too small, against the same frames with
//! atlases that never fill: every frame must come out the same, pixel for pixel, the first time.
//! OpenGL is played by a few functions that keep what is uploaded, so what is compared is what
//! the GPU would have had, not the atlas's own copy.

const std = @import("std");
const gl = @import("gl.zig");
const gfx = @import("gfx.zig");
const fonts_mod = @import("fonts.zig");
const ui_mod = @import("ui.zig");
const Atlas = @import("atlas.zig").Atlas;
const t = std.testing;

/// Textures, and nothing else of OpenGL.
const Fake = struct {
    const Texture = struct { w: usize = 0, h: usize = 0, bpp: usize = 0, pixels: []u8 = &.{} };
    /// Texture `n` is the `n - 1`th.
    var textures: std.ArrayList(Texture) = .empty;
    var bound: gl.Uint = 0;
    var uploaded: usize = 0;

    fn gen(n: gl.Sizei, out: [*]gl.Uint) callconv(.c) void {
        for (out[0..@intCast(n)]) |*id| {
            textures.append(t.allocator, .{}) catch unreachable;
            id.* = @intCast(textures.items.len);
        }
    }
    fn bind(_: gl.Enum, id: gl.Uint) callconv(.c) void {
        bound = id;
    }
    fn parameter(_: gl.Enum, _: gl.Enum, _: gl.Int) callconv(.c) void {}
    fn pixelStore(_: gl.Enum, _: gl.Int) callconv(.c) void {}
    fn store(_: gl.Enum, _: gl.Int, _: gl.Int, w: gl.Sizei, h: gl.Sizei, _: gl.Int, format: gl.Enum, _: gl.Enum, data: ?*const anyopaque) callconv(.c) void {
        const tex = &textures.items[bound - 1];
        t.allocator.free(tex.pixels);
        tex.* = .{ .w = @intCast(w), .h = @intCast(h), .bpp = if (format == gl.RGBA) 4 else 1 };
        tex.pixels = t.allocator.alloc(u8, tex.w * tex.h * tex.bpp) catch unreachable;
        @memcpy(tex.pixels, @as([*]const u8, @ptrCast(data.?))[0..tex.pixels.len]);
        uploaded += tex.pixels.len;
    }
    fn update(_: gl.Enum, _: gl.Int, x: gl.Int, y: gl.Int, w: gl.Sizei, h: gl.Sizei, _: gl.Enum, _: gl.Enum, data: *const anyopaque) callconv(.c) void {
        const tex = &textures.items[bound - 1];
        std.debug.assert(x == 0 and w == tex.w); // whole rows, as the atlas sends them
        const to = tex.pixels[@as(usize, @intCast(y)) * tex.w * tex.bpp ..][0 .. @as(usize, @intCast(h)) * tex.w * tex.bpp];
        @memcpy(to, @as([*]const u8, @ptrCast(data))[0..to.len]);
        uploaded += to.len;
    }

    fn renderer(api: *gl.Api) gfx.Renderer {
        api.glGenTextures = gen;
        api.glBindTexture = bind;
        api.glTexParameteri = parameter;
        api.glPixelStorei = pixelStore;
        api.glTexImage2D = store;
        api.glTexSubImage2D = update;
        var r: gfx.Renderer = undefined;
        r.api = api;
        return r;
    }

    fn forget() void {
        for (textures.items) |tex| t.allocator.free(tex.pixels);
        textures.clearAndFree(t.allocator);
        uploaded = 0;
    }
};

const Sizes = struct { alpha: u32, alpha_limit: u32, colour: u32, colour_limit: u32 };
const roomy: Sizes = .{ .alpha = 2048, .alpha_limit = 2048, .colour = 2048, .colour_limit = 2048 };

const width = 620;
const height = 460;

/// A list screen of its own, drawn frame by frame as `App.draw` does.
const Rig = struct {
    fonts: fonts_mod.Fonts,
    ui: ui_mod.Ui,
    painter: gfx.Painter,
    api: gl.Api,
    renderer: gfx.Renderer,
    now: u64,

    fn init(self: *Rig, sizes: Sizes) !void {
        self.fonts = fonts_mod.Fonts.init(t.allocator) catch return error.SkipZigTest; // no HarfBuzz here
        self.fonts.alpha.deinit();
        self.fonts.alpha = try Atlas.init(t.allocator, sizes.alpha, sizes.alpha_limit, .alpha, false);
        self.fonts.colour.deinit();
        self.fonts.colour = try Atlas.init(t.allocator, sizes.colour, sizes.colour_limit, .rgba, true);
        self.ui = .init(t.allocator, &self.fonts);
        self.painter = .{ .gpa = t.allocator };
        self.api = undefined;
        self.renderer = Fake.renderer(&self.api);
        self.fonts.attach(&self.renderer);
        self.now = std.time.ns_per_s;
    }

    fn deinit(self: *Rig) void {
        self.painter.deinit();
        self.ui.deinit();
        self.fonts.deinit();
    }

    fn frame(self: *Rig, screen: *const ui_mod.Screen) void {
        self.frameAt(screen, 1);
    }

    fn frameAt(self: *Rig, screen: *const ui_mod.Screen, scale: f32) void {
        self.fonts.nextFrame();
        self.painter.reset(scale);
        ui_mod.Ui.drawWindow(&self.painter, width, height, true, self.ui.pal.bg);
        self.ui.draw(&self.painter, screen, width, height, self.now);
        self.now += 16 * std.time.ns_per_ms;
        self.fonts.settle(&self.painter, &self.ui.icons);
        self.fonts.upload(&self.renderer);
    }

    /// The frame as the textures have it: every picture from an atlas, in its colour, over what
    /// was drawn before it. Boxes are plain here (their soft edges are the shader's).
    fn pixels(self: *const Rig, out: []f32) void {
        @memset(out, 0);
        for (self.painter.batches.items) |b| for (self.painter.instances.items[b.start..][0..b.count]) |inst| {
            const kind = inst.params[1];
            const texture: ?Fake.Texture = if (kind == 2 or kind == 3) Fake.textures.items[b.texture - 1] else null;
            const x0: usize = @intFromFloat(std.math.clamp(@max(inst.rect[0], inst.clip[0]), 0, width));
            const y0: usize = @intFromFloat(std.math.clamp(@max(inst.rect[1], inst.clip[1]), 0, height));
            const x1: usize = @intFromFloat(std.math.clamp(@min(inst.rect[0] + inst.rect[2], inst.clip[2]), 0, width));
            const y1: usize = @intFromFloat(std.math.clamp(@min(inst.rect[1] + inst.rect[3], inst.clip[3]), 0, height));
            for (y0..@max(y0, y1)) |y| for (x0..@max(x0, x1)) |x| {
                var c: [4]f32 = inst.color;
                if (texture) |tex| {
                    const u = inst.uv[0] + (inst.uv[2] - inst.uv[0]) * (@as(f32, @floatFromInt(x)) + 0.5 - inst.rect[0]) / inst.rect[2];
                    const v = inst.uv[1] + (inst.uv[3] - inst.uv[1]) * (@as(f32, @floatFromInt(y)) + 0.5 - inst.rect[1]) / inst.rect[3];
                    const tx: usize = @intFromFloat(u * @as(f32, @floatFromInt(tex.w)));
                    const ty: usize = @intFromFloat(v * @as(f32, @floatFromInt(tex.h)));
                    const texel = tex.pixels[(ty * tex.w + tx) * tex.bpp ..][0..tex.bpp];
                    for (&c, 0..) |*ch, i| {
                        const value = @as(f32, @floatFromInt(texel[if (tex.bpp == 4) i else 0])) / 255;
                        ch.* = value * if (kind == 3) inst.color[i] else inst.color[3];
                    }
                }
                for (out[(y * width + x) * 4 ..][0..4], c) |*to, from| to.* = from + to.* * (1 - c[3]);
            };
        };
    }
};

/// Two screens given the same things to show, one with small atlases.
const Pair = struct {
    small: Rig,
    big: Rig,
    a: []f32,
    b: []f32,

    fn init(self: *Pair, sizes: Sizes) !void {
        errdefer Fake.forget();
        try self.small.init(sizes);
        errdefer self.small.deinit();
        try self.big.init(roomy);
        errdefer self.big.deinit();
        self.a = try t.allocator.alloc(f32, width * height * 4);
        errdefer t.allocator.free(self.a);
        self.b = try t.allocator.alloc(f32, width * height * 4);
    }

    fn deinit(self: *Pair) void {
        t.allocator.free(self.a);
        t.allocator.free(self.b);
        self.small.deinit();
        self.big.deinit();
        Fake.forget();
    }

    fn frame(self: *Pair, screen: *const ui_mod.Screen) void {
        self.small.frame(screen);
        self.big.frame(screen);
    }

    /// The last frame came out the same, and so did everything building it leaves behind.
    fn same(self: *Pair) !void {
        self.small.pixels(self.a);
        self.big.pixels(self.b);
        try t.expect(std.mem.eql(u8, std.mem.sliceAsBytes(self.a), std.mem.sliceAsBytes(self.b)));
        try self.sameState();
        // The reference never had to settle anything.
        try t.expectEqual(@as(u32, 1), self.big.fonts.alpha.generation);
        try t.expectEqual(@as(u32, 1), self.big.fonts.colour.generation);
    }

    fn sameState(self: *Pair) !void {
        const x = &self.small.ui;
        const y = &self.big.ui;
        try t.expectEqual(y.hits.items.len, x.hits.items.len);
        for (y.hits.items, x.hits.items) |h, g| try t.expect(h.id == g.id and std.meta.eql(h.rect, g.rect));
        try t.expectEqual(y.row_rects.items.len, x.row_rects.items.len);
        try t.expectEqual(y.scroll.exact, x.scroll.exact);
        try t.expectEqual(y.animating, x.animating);
        try t.expectEqual(y.hot, x.hot);
        try t.expectEqual(y.tip_shown, x.tip_shown);
        try t.expectEqual(y.wake_at, x.wake_at);
        try t.expectEqual(y.fades.count(), x.fades.count());
        var it = y.fades.iterator();
        while (it.next()) |e| try t.expectEqual(e.value_ptr.*, x.fades.get(e.key_ptr.*).?);
    }
};

/// A row whose words (and sizes, through `about`) differ from the others'.
fn makeRow(arena: std.mem.Allocator, n: usize, emoji: bool) !ui_mod.Row {
    var id: [11]u8 = undefined;
    _ = try std.fmt.bufPrint(&id, "row{d:0>8}", .{n});
    var title: std.ArrayList(u8) = .empty;
    var random = std.Random.DefaultPrng.init(n);
    // First, so a title cut short still shows them.
    if (emoji) for (0..6) |_| try title.print(arena, "{u}", .{0x1F600 + @as(u21, random.random().uintLessThan(u8, 64))});
    for (0..24) |_| {
        // Letters most fonts have: Latin, Greek and Cyrillic.
        const c: u21 = switch (random.random().uintLessThan(u8, 4)) {
            0 => 'A' + @as(u21, random.random().uintLessThan(u8, 26)),
            1 => 'a' + @as(u21, random.random().uintLessThan(u8, 26)),
            2 => 0x3B1 + @as(u21, random.random().uintLessThan(u8, 17)),
            else => 0x410 + @as(u21, random.random().uintLessThan(u8, 64)),
        };
        try title.print(arena, "{u}", .{c});
    }
    return .{
        .id = id,
        .title = title.items,
        .about = try arena.print("Channel {d} · 3:{d:0>2}", .{ n * 37, n % 60 }),
        .length = try arena.print("{d}:{d:0>2}", .{ n, n * 7 % 60 }),
        .seen = if (n % 3 == 0) @as(f32, @floatFromInt(n % 10)) / 10 else null,
        .button = .{ .main = n % 2 == 0, .ring = if (n % 4 == 1) .{ .part = 0.5, .moving = false } else null, .tip = "Play", .action = .{ .play = id } },
    };
}

fn makeRows(arena: std.mem.Allocator, count: usize, emoji: bool) ![]ui_mod.Row {
    const rows = try arena.alloc(ui_mod.Row, count);
    for (rows, 0..) |*r, n| r.* = try makeRow(arena, n, emoji);
    return rows;
}

fn screenOf(rows: []const ui_mod.Row) ui_mod.Screen {
    return .{ .rows = rows, .tab = .later, .name = "Watch later", .counts = .{ rows.len, 3, 1, 2 }, .foot = "some videos" };
}

test "scrolling past a full atlas, every frame is right the first time" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const rows = try makeRows(arena_state.allocator(), 60, false);
    const screen = screenOf(rows);
    var p: Pair = undefined;
    try p.init(.{ .alpha = 224, .alpha_limit = 224, .colour = 64, .colour_limit = 64 });
    defer p.deinit();
    var emptied: usize = 0;
    var quiet: usize = 0;
    for (0..260) |n| {
        // The pointer rests on a button and then on another, so fades and tooltips are under way.
        for ([_]*ui_mod.Ui{ &p.small.ui, &p.big.ui }) |ui| {
            if (n % 70 == 5) _ = ui.motion(width - 30, 40 + @as(f32, @floatFromInt(n % 3)) * 30);
            // Down the list and back, and down again.
            if (n % 20 < 12) _ = ui.wheel(if (n % 160 < 80) 30 else -30, true, p.small.now);
        }
        const before = p.small.fonts.alpha.generation;
        p.frame(&screen);
        try p.same();
        try t.expect(!p.small.fonts.alpha.full);
        // Once for a frame that overflows, never for one that fits.
        const times = p.small.fonts.alpha.generation - before;
        try t.expect(times <= 1);
        if (times == 1) emptied += 1 else quiet += 1;
    }
    try t.expect(emptied > 5 and quiet > 100);
    // What each frame shows does fit, so the atlas never grew.
    try t.expectEqual(@as(u32, 224), p.small.fonts.alpha.size);
}

test "while the list glides, all of it moves by the same: no line hops a moment after the picture beside it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const screen = screenOf(try makeRows(arena_state.allocator(), 40, false));
    defer Fake.forget();
    var rig: Rig = undefined;
    try rig.init(roomy);
    defer rig.deinit();
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        var before: std.ArrayList([4]f32) = .empty;
        defer before.deinit(t.allocator);
        var moved: usize = 0;
        for (0..60) |n| {
            if (n == 1 or n == 4 or n == 30) _ = rig.ui.wheel(15, true, rig.now);
            rig.frameAt(&screen, scale);
            // What is drawn among the videos, without the scroll bar.
            var now: std.ArrayList([4]f32) = .empty;
            const list = rig.ui.list_rect;
            for (rig.painter.instances.items) |inst| {
                const r = inst.rect;
                if (inst.clip[1] == @round(list.y * scale) and r[0] + r[2] < (width - 12) * scale) try now.append(t.allocator, r);
            }
            defer {
                before.deinit(t.allocator);
                before = now;
            }
            if (n == 0) continue;
            // One distance for everything that was there and still is.
            const by = for (0..300) |d| {
                if (allMoved(before.items, now.items, @floatFromInt(d), (list.y + 90) * scale)) break d;
            } else {
                return error.SomethingMovedOnItsOwn;
            };
            if (by > 0) moved += 1;
        }
        try t.expect(moved > 15);
        rig.ui.scroll.jump(0);
    }
}

/// Whether each box of `before` that is still below `top` after moving up by `d` is in `now`.
fn allMoved(before: []const [4]f32, now: []const [4]f32, d: f32, top: f32) bool {
    for (before) |b| {
        if (b[1] - d < top) continue;
        for (now) |r| {
            // Circles lie between pixels: a float's last digits don't count.
            if (@abs(r[0] - b[0]) + @abs(r[1] - b[1] + d) + @abs(r[2] - b[2]) + @abs(r[3] - b[3]) < 0.01) break;
        } else return false;
    }
    return true;
}

test "a frame that fits uploads only what is new, and keeps nothing it doesn't use" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const screen = screenOf(try makeRows(arena_state.allocator(), 4, false));
    defer Fake.forget();
    var rig: Rig = undefined;
    try rig.init(.{ .alpha = 512, .alpha_limit = 1024, .colour = 64, .colour_limit = 64 });
    defer rig.deinit();
    for (0..20) |_| rig.frame(&screen);
    Fake.uploaded = 0;
    rig.frame(&screen);
    try t.expectEqual(@as(usize, 0), Fake.uploaded);
    try t.expectEqual(@as(u32, 1), rig.fonts.alpha.generation);
    // A new word: some rows, not the whole texture.
    var rows = try arena_state.allocator().dupe(ui_mod.Row, screen.rows);
    rows[1].title = "Qualitätsjahrgang";
    rig.frame(&screenOf(rows));
    try t.expect(Fake.uploaded > 0 and Fake.uploaded < 512 * 200);
    // One note for each picture drawn from the atlas.
    var pictures: usize = 0;
    for (rig.painter.instances.items) |inst| pictures += @intFromBool(inst.params[1] == 3);
    try t.expectEqual(pictures, rig.painter.uses.items.len);
}

test "a frame too big for the atlas makes it grow before it is shown, and only then" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const rows = try makeRows(arena_state.allocator(), 40, false);
    const screen = screenOf(rows);
    var p: Pair = undefined;
    // The first frame overflows 64 and, packed alone, 64 and 128 again.
    try p.init(.{ .alpha = 64, .alpha_limit = 1024, .colour = 64, .colour_limit = 64 });
    defer p.deinit();
    const name = p.small.fonts.alpha.texture;
    p.frame(&screen);
    try p.same();
    const size = p.small.fonts.alpha.size;
    try t.expect(size == 256 or size == 512);
    try t.expectEqual(name, p.small.fonts.alpha.texture);
    try t.expectEqual(@as(usize, size), Fake.textures.items[name - 1].w);
    // The same frame again: nothing left to do.
    const generation = p.small.fonts.alpha.generation;
    p.frame(&screen);
    try p.same();
    try t.expectEqual(generation, p.small.fonts.alpha.generation);
    for (0..80) |_| {
        for ([_]*ui_mod.Ui{ &p.small.ui, &p.big.ui }) |ui| _ = ui.wheel(60, true, p.small.now);
        p.frame(&screen);
        try p.same();
    }
    try t.expect(p.small.fonts.alpha.size <= 512);
}

test "past the limit, buttons stay, the rest comes back as soon as it fits, and nothing is drawn over and over" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const rows = try makeRows(arena_state.allocator(), 40, false);
    const screen = screenOf(rows);
    var p: Pair = undefined;
    try p.init(.{ .alpha = 64, .alpha_limit = 128, .colour = 64, .colour_limit = 64 });
    defer p.deinit();
    const fonts = &p.small.fonts;
    p.frame(&screen);
    try p.sameState();
    try t.expectEqual(@as(u32, 128), fonts.alpha.size);
    try t.expect(fonts.alpha.short != null);
    // Every picture is either exactly right or not there at all, and every icon is there.
    const shown = try checkPartial(&p);
    try t.expect(shown.left_out > 0 and shown.glyphs > 0);
    // Settled fades aside, the same frame gives the same picture, with nothing packed again.
    for (0..60) |_| p.frame(&screen);
    p.small.pixels(p.a);
    const generation = fonts.alpha.generation;
    Fake.uploaded = 0;
    p.small.frame(&screen);
    try t.expectEqual(@as(usize, 0), Fake.uploaded);
    try t.expectEqual(generation, fonts.alpha.generation);
    p.small.pixels(p.b);
    try t.expect(std.mem.eql(u8, std.mem.sliceAsBytes(p.a), std.mem.sliceAsBytes(p.b)));
    // Fewer rows: all of it shows again, with words that were left out before.
    var few = screenOf(rows[0..1]);
    few.side = false;
    for (0..3) |_| {
        p.frame(&few);
        p.small.pixels(p.a);
        p.big.pixels(p.b);
        try t.expect(std.mem.eql(u8, std.mem.sliceAsBytes(p.a), std.mem.sliceAsBytes(p.b)));
        try t.expect(!fonts.alpha.full);
    }
}

const Shown = struct { glyphs: usize = 0, left_out: usize = 0 };

/// Compares each picture from the atlases with the reference's, texel by texel.
fn checkPartial(p: *Pair) !Shown {
    var shown: Shown = .{};
    var wanted = p.big.painter.uses.items;
    for (p.small.painter.uses.items) |u| {
        const inst = p.small.painter.instances.items[u.instance];
        if (inst.rect[2] == 0) {
            // Left out, or a space (which the reference has no shape for).
            try t.expect(u.picture == .glyph);
            if (wanted.len > 0 and std.meta.eql(u.picture, wanted[0].picture) and std.meta.eql(u.at, wanted[0].at)) {
                wanted = wanted[1..];
                shown.left_out += 1;
            }
            continue;
        }
        const ref = p.big.painter.instances.items[wanted[0].instance];
        try t.expectEqual(wanted[0].picture, u.picture);
        wanted = wanted[1..];
        try t.expectEqual(ref.rect, inst.rect);
        try t.expectEqual(ref.color, inst.color);
        const small = if (u.color) &p.small.fonts.colour else &p.small.fonts.alpha;
        const big = if (u.color) &p.big.fonts.colour else &p.big.fonts.alpha;
        for (0..@intFromFloat(inst.rect[3])) |y| try t.expectEqualSlices(u8, texels(big, ref.uv, inst.rect, y), texels(small, inst.uv, inst.rect, y));
        shown.glyphs += @intFromBool(u.picture == .glyph);
    }
    try t.expectEqual(@as(usize, 0), wanted.len);
    return shown;
}

/// Row `y` of a picture, from the texture (not the atlas's own pixels).
fn texels(atlas: *const Atlas, uv: [4]f32, rect: [4]f32, y: usize) []const u8 {
    const tex = Fake.textures.items[atlas.texture - 1];
    const x0: usize = @intFromFloat(uv[0] * @as(f32, @floatFromInt(tex.w)));
    const y0: usize = @intFromFloat(uv[1] * @as(f32, @floatFromInt(tex.h)));
    return tex.pixels[((y0 + y) * tex.w + x0) * tex.bpp ..][0 .. @as(usize, @intFromFloat(rect[2])) * tex.bpp];
}

fn hasEmoji(rig: *Rig) bool {
    const line = rig.fonts.shape("😀", .{}, 1);
    rig.painter.reset(1);
    rig.fonts.drawLine(&rig.painter, line, 10, 20, gfx.Color.white(1));
    defer rig.painter.reset(1);
    return rig.painter.uses.items.len == 1 and rig.painter.uses.items[0].color;
}

test "emoji: the colour atlas is emptied, grows and runs out the same way, along with the other" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const rows = try makeRows(arena_state.allocator(), 60, true);
    const screen = screenOf(rows);
    {
        var p: Pair = undefined;
        try p.init(.{ .alpha = 64, .alpha_limit = 512, .colour = 32, .colour_limit = 256 });
        defer p.deinit();
        if (!hasEmoji(&p.small)) return error.SkipZigTest; // no colour font here
        var both: usize = 0;
        var grown: usize = 0;
        for (0..160) |n| {
            if (n > 5) for ([_]*ui_mod.Ui{ &p.small.ui, &p.big.ui }) |ui| {
                _ = ui.wheel(50, true, p.small.now);
            };
            const before = [_]u32{ p.small.fonts.alpha.generation, p.small.fonts.colour.generation, p.small.fonts.colour.size };
            p.frame(&screen);
            try p.same();
            both += @intFromBool(p.small.fonts.alpha.generation != before[0] and p.small.fonts.colour.generation != before[1]);
            grown += @intFromBool(p.small.fonts.colour.size != before[2]);
        }
        try t.expect(both > 0 and grown > 0);
        try t.expect(p.small.fonts.colour.generation > 1 + grown);
    }
    {
        var p: Pair = undefined;
        try p.init(.{ .alpha = 1024, .alpha_limit = 1024, .colour = 32, .colour_limit = 64 });
        defer p.deinit();
        for (0..40) |_| {
            p.frame(&screen);
            const shown = try checkPartial(&p);
            try t.expect(shown.left_out > 0);
        }
        try t.expectEqual(@as(u32, 64), p.small.fonts.colour.size);
        // Only the colour atlas ran out.
        try t.expectEqual(@as(u32, 1), p.small.fonts.alpha.generation);
        try t.expectEqual(@as(u32, 3), p.small.fonts.colour.generation);
    }
}

test "without the memory to grow, the atlas stays whole and what fits is shown" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const screen = screenOf(try makeRows(arena_state.allocator(), 40, false));
    var p: Pair = undefined;
    try p.init(.{ .alpha = 64, .alpha_limit = 64, .colour = 64, .colour_limit = 64 });
    defer p.deinit();
    const alpha = &p.small.fonts.alpha;
    alpha.deinit();
    const name = alpha.texture;
    alpha.* = try Atlas.init(failing.allocator(), 128, 1024, .alpha, false);
    alpha.texture = name;
    failing.fail_index = failing.alloc_index;
    p.frame(&screen);
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(@as(u32, 128), alpha.size);
    try t.expectEqual(@as(usize, 128 * 128), alpha.pixels.len);
    const shown = try checkPartial(&p);
    try t.expect(shown.left_out > 0 and shown.glyphs > 0);
}

test "a keycap comes whole from one font, and is never cut in half" {
    defer Fake.forget();
    var rig: Rig = undefined;
    try rig.init(roomy);
    defer rig.deinit();
    if (!hasEmoji(&rig)) return error.SkipZigTest;
    const text = "a1️⃣#️⃣b#⃣ 12";
    const line = rig.fonts.shape(text, .{}, 1);
    for ([_][2]usize{ .{ 1, 8 }, .{ 8, 15 }, .{ 16, 20 } }, 0..) |part, n| {
        var face: ?u16 = null;
        var glyphs: usize = 0;
        for (line.glyphs) |g| if (g.cluster >= part[0] and g.cluster < part[1]) {
            try t.expectEqual(part[0], g.cluster);
            if (face) |f| try t.expectEqual(f, g.face) else face = g.face;
            try t.expect(g.glyph != 0); // not the font's "missing" box
            glyphs += 1;
        };
        // An emoji is one picture.
        if (n < 2) try t.expectEqual(@as(usize, 1), glyphs) else try t.expect(glyphs >= 1);
    }
    var max: f32 = 0;
    while (max < line.width) : (max += 0.5) {
        const cut = rig.fonts.fit(text, .{}, 1, max);
        for ([_][2]usize{ .{ 1, 8 }, .{ 8, 15 }, .{ 16, 20 } }) |part| try t.expect(cut <= part[0] or cut >= part[1]);
    }
}
