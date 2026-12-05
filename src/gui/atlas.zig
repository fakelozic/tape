//! A texture of small pictures (glyphs, icons) packed in shelves. Pixels are kept on the CPU too,
//! so packing works without a GPU (tests) and only the changed rows are uploaded.
//! When it is full it is emptied, and everything in it is drawn again on demand: `generation`
//! tells the caches their entries are stale.

const std = @import("std");
const gfx = @import("gfx.zig");
const gl = @import("gl.zig");

pub const Slot = struct { x: u32, y: u32, w: u32, h: u32 };

pub const Atlas = struct {
    gpa: std.mem.Allocator,
    size: u32,
    format: gfx.Renderer.Format,
    pixels: []u8,
    shelf_x: u32 = 0,
    shelf_y: u32 = 0,
    shelf_h: u32 = 0,
    /// Rows changed since the last upload: [first, end).
    dirty: ?[2]u32 = null,
    texture: gl.Uint = 0,
    generation: u32 = 1,

    pub fn init(gpa: std.mem.Allocator, size: u32, format: gfx.Renderer.Format) !Atlas {
        const bytes: u32 = if (format == .rgba) 4 else 1;
        const pixels = try gpa.alloc(u8, size * size * bytes);
        @memset(pixels, 0);
        return .{ .gpa = gpa, .size = size, .format = format, .pixels = pixels };
    }

    pub fn deinit(self: *Atlas) void {
        self.gpa.free(self.pixels);
    }

    fn bpp(self: *const Atlas) u32 {
        return if (self.format == .rgba) 4 else 1;
    }

    /// Room for a `w`×`h` picture, with a pixel of space around it so filtering never bleeds.
    /// Null when the atlas is full (call `clear`) or the picture can never fit.
    pub fn alloc(self: *Atlas, w: u32, h: u32) ?Slot {
        const pw = w + 2;
        const ph = h + 2;
        if (pw > self.size or ph > self.size) return null;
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
        @memset(self.pixels, 0);
        self.shelf_x = 0;
        self.shelf_y = 0;
        self.shelf_h = 0;
        self.generation +%= 1;
        self.dirty = .{ 0, self.size };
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

    /// Sends what changed to the GPU (making the texture the first time).
    pub fn upload(self: *Atlas, r: *const gfx.Renderer) void {
        if (self.texture == 0) {
            self.texture = r.texture(self.size, self.size, self.format, self.pixels);
            self.dirty = null;
            return;
        }
        const d = self.dirty orelse return;
        const b = self.bpp();
        r.update(self.texture, 0, d[0], self.size, d[1] - d[0], self.format, self.pixels[d[0] * self.size * b .. d[1] * self.size * b]);
        self.dirty = null;
    }
};

test "packs in shelves and says when full" {
    var a = try Atlas.init(std.testing.allocator, 64, .alpha);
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
