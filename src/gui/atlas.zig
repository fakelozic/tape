//! A texture of small pictures (glyphs, icons) packed in shelves. Pixels are kept on the CPU too,
//! so packing works without a GPU (tests) and only the changed rows are uploaded.
//! When a picture doesn't fit, nothing is thrown away while the frame is being built (shapes
//! already in it point at the pixels): the atlas only notes it is `full`. Once the frame is built,
//! and before any of it is uploaded, `Fonts.settle` empties it, packs what the frame shows, and
//! lets it grow (to `limit`) only if that alone doesn't fit. `generation` tells the caches their
//! entries are stale.
//! A lazy atlas (the colour one: emoji are rare) has no pixels, on the CPU or the GPU, until the
//! first picture goes in; its texture name exists from the start, so it can be drawn with.

const std = @import("std");
const gfx = @import("gfx.zig");
const gl = @import("gl.zig");
const fonts = @import("fonts.zig");
const icons = @import("icons.zig");

pub const Slot = struct { x: u32, y: u32, w: u32, h: u32 };

/// Why a glyph or an icon has no slot: no room left in the atlas this frame, or it can't be drawn
/// at all.
pub const Error = error{ Full, Undrawable };

/// What a shape of the frame shows from an atlas, so that it can be found its place again without
/// building the frame again.
pub const Use = struct {
    /// Which of the painter's shapes.
    instance: u32,
    /// The pen on the baseline (a glyph) or the top left corner (an icon), physical pixels.
    at: [2]f32,
    picture: union(enum) { glyph: fonts.GlyphKey, icon: icons.Key },
    /// In the colour atlas, not the alpha one.
    color: bool,
};

pub const Atlas = struct {
    gpa: std.mem.Allocator,
    size: u32,
    /// `size` never grows past this. OpenGL ES 3 promises textures of 2048.
    limit: u32,
    format: gfx.Renderer.Format,
    /// Empty until the first `alloc` for a lazy atlas.
    pixels: []u8 = &.{},
    /// The texture has its size and pixels (a lazy one's name comes first).
    stored: bool = false,
    shelf_x: u32 = 0,
    shelf_y: u32 = 0,
    shelf_h: u32 = 0,
    /// Rows changed since the last upload: [first, end).
    dirty: ?[2]u32 = null,
    texture: gl.Uint = 0,
    generation: u32 = 1,
    /// Something this frame shows didn't fit: `Fonts.settle` must pack it again.
    full: bool = false,
    /// What was packed when not all of it fitted even at `limit` (`Fonts.settle`): the same again
    /// would only leave the same out.
    short: ?struct { generation: u32, uses: u64 } = null,

    pub fn init(gpa: std.mem.Allocator, size: u32, limit: u32, format: gfx.Renderer.Format, lazy: bool) !Atlas {
        var a: Atlas = .{ .gpa = gpa, .size = size, .limit = limit, .format = format };
        if (!lazy) try a.makePixels();
        return a;
    }

    fn makePixels(self: *Atlas) !void {
        const pixels = try self.gpa.alloc(u8, self.size * self.size * self.bpp());
        @memset(pixels, 0);
        self.pixels = pixels;
        // All of it goes up at the next upload (the texture had none).
        self.dirty = .{ 0, self.size };
    }

    pub fn deinit(self: *Atlas) void {
        self.gpa.free(self.pixels);
        self.pixels = &.{};
    }

    fn bpp(self: *const Atlas) u32 {
        return if (self.format == .rgba) 4 else 1;
    }

    /// Whether a `w`×`h` picture fits in an empty atlas as big as this one may get (if not,
    /// emptying it won't help).
    pub fn couldHold(self: *const Atlas, w: u32, h: u32) bool {
        return w +| 2 <= self.limit and h +| 2 <= self.limit;
    }

    /// Room for a picture the frame being built shows, or `Full`: from then on this frame's new
    /// pictures wait for `Fonts.settle`, and what is in the atlas stays.
    pub fn room(self: *Atlas, w: u32, h: u32) Error!Slot {
        if (!self.couldHold(w, h)) return error.Undrawable;
        if (self.full) return error.Full;
        return self.alloc(w, h) orelse {
            self.full = true;
            return error.Full;
        };
    }

    /// Room for a `w`×`h` picture, with a pixel of space around it so filtering never bleeds.
    /// Null when the atlas is full or the picture is bigger than it.
    pub fn alloc(self: *Atlas, w: u32, h: u32) ?Slot {
        const pw = w + 2;
        const ph = h + 2;
        if (pw > self.size or ph > self.size) return null;
        if (self.pixels.len == 0) self.makePixels() catch return null;
        if (self.shelf_x + pw > self.size) {
            self.shelf_y += self.shelf_h;
            self.shelf_x = 0;
            self.shelf_h = 0;
        }
        if (self.shelf_y + ph > self.size) return null;
        const slot: Slot = .{ .x = self.shelf_x + 1, .y = self.shelf_y + 1, .w = w, .h = h };
        self.shelf_x += pw;
        self.shelf_h = @max(self.shelf_h, ph);
        return slot;
    }

    /// Copies rows of `slot.w` pixels (`stride` bytes apart) into the slot.
    pub fn put(self: *Atlas, slot: Slot, rows: []const u8, stride: usize) void {
        const b = self.bpp();
        for (0..slot.h) |y| {
            const dst = ((slot.y + y) * self.size + slot.x) * b;
            @memcpy(self.pixels[dst..][0 .. slot.w * b], rows[y * stride ..][0 .. slot.w * b]);
        }
        self.markDirty(slot.y, slot.y + slot.h);
    }

    /// The slot's pixels, to write in place (then `markDirty`).
    pub fn row(self: *Atlas, slot: Slot, y: u32) []u8 {
        const b = self.bpp();
        const start = ((slot.y + y) * self.size + slot.x) * b;
        return self.pixels[start..][0 .. slot.w * b];
    }

    pub fn markDirty(self: *Atlas, first: u32, end: u32) void {
        if (self.dirty) |d| {
            self.dirty = .{ @min(d[0], first), @max(d[1], end) };
        } else self.dirty = .{ first, end };
    }

    pub fn clear(self: *Atlas) void {
        self.shelf_x = 0;
        self.shelf_y = 0;
        self.shelf_h = 0;
        self.generation +%= 1;
        if (self.pixels.len == 0) return;
        @memset(self.pixels, 0);
        self.dirty = .{ 0, self.size };
    }

    /// Twice as wide and tall, and empty. False, with nothing changed, at `limit` or without the
    /// memory for it.
    pub fn grow(self: *Atlas) bool {
        const size = self.size * 2;
        if (size > self.limit) return false;
        const pixels = self.gpa.alloc(u8, size * size * self.bpp()) catch return false;
        self.gpa.free(self.pixels);
        self.pixels = pixels;
        self.size = size;
        // The texture keeps its name (shapes of this frame use it) and gets its new size, whole,
        // at the next upload.
        self.stored = false;
        self.clear();
        return true;
    }

    /// Texture coordinates of a slot.
    pub fn uv(self: *const Atlas, slot: Slot) [4]f32 {
        const s: f32 = @floatFromInt(self.size);
        return .{
            @as(f32, @floatFromInt(slot.x)) / s,
            @as(f32, @floatFromInt(slot.y)) / s,
            @as(f32, @floatFromInt(slot.x + slot.w)) / s,
            @as(f32, @floatFromInt(slot.y + slot.h)) / s,
        };
    }

    /// Sends what changed to the GPU (naming the texture the first time, and giving it its
    /// pixels once there are some).
    pub fn upload(self: *Atlas, r: *const gfx.Renderer) void {
        if (self.texture == 0) self.texture = r.textureName();
        if (self.pixels.len == 0) return;
        if (!self.stored) {
            r.store(self.texture, self.size, self.size, self.format, self.pixels);
            self.stored = true;
            self.dirty = null;
            return;
        }
        const d = self.dirty orelse return;
        const b = self.bpp();
        r.update(self.texture, 0, d[0], self.size, d[1] - d[0], self.format, self.pixels[d[0] * self.size * b .. d[1] * self.size * b]);
        self.dirty = null;
    }
};

test "a lazy atlas has no pixels until the first picture, and empties without making any" {
    var a = try Atlas.init(std.testing.allocator, 64, 64, .rgba, true);
    defer a.deinit();
    try std.testing.expectEqual(@as(usize, 0), a.pixels.len);
    const gen = a.generation;
    a.clear();
    try std.testing.expectEqual(@as(usize, 0), a.pixels.len);
    try std.testing.expect(a.generation != gen);
    // Too big for it: still nothing made.
    try std.testing.expect(a.alloc(70, 1) == null);
    try std.testing.expectEqual(@as(usize, 0), a.pixels.len);
    const slot = a.alloc(4, 4).?;
    try std.testing.expectEqual(@as(usize, 64 * 64 * 4), a.pixels.len);
    // All of it is uploaded the first time (the texture had no pixels).
    try std.testing.expectEqual([2]u32{ 0, 64 }, a.dirty.?);
    a.put(slot, &@as([4 * 4 * 4]u8, @splat(7)), 16);
    try std.testing.expectEqual(@as(u8, 7), a.row(slot, 3)[15]);
}

test "packs in shelves and says when full" {
    var a = try Atlas.init(std.testing.allocator, 64, 64, .alpha, false);
    defer a.deinit();
    const s1 = a.alloc(20, 10).?;
    const s2 = a.alloc(20, 12).?;
    try std.testing.expectEqual(@as(u32, 1), s1.x);
    try std.testing.expectEqual(@as(u32, 23), s2.x);
    // The third doesn't fit beside them: a new shelf under the taller one.
    const s3 = a.alloc(30, 5).?;
    try std.testing.expectEqual(@as(u32, 15), s3.y);
    try std.testing.expect(a.alloc(70, 1) == null);
    var n: usize = 0;
    while (a.alloc(10, 10) != null) n += 1;
    try std.testing.expect(n > 5);
    const gen = a.generation;
    a.clear();
    try std.testing.expect(a.generation != gen);
    try std.testing.expect(a.alloc(10, 10) != null);
}
