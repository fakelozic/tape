//! Writes RGBA pictures as PNG files, uncompressed (stored deflate blocks): for tests and for
//! looking at what the window drew, not for anything that needs to be small.

const std = @import("std");

/// `rgba` is `w`×`h` straight-alpha pixels, top row first.
pub fn encode(gpa: std.mem.Allocator, w: u32, h: u32, rgba: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (0..h) |y| {
        try raw.append(gpa, 0);
        try raw.appendSlice(gpa, rgba[y * w * 4 ..][0 .. w * 4]);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var at: usize = 0;
    while (true) {
        const n = @min(raw.items.len - at, 65535);
        const last = at + n == raw.items.len;
        try z.append(gpa, @intFromBool(last));
        const len: u16 = @intCast(n);
        try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
        try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
        try z.appendSlice(gpa, raw.items[at..][0..n]);
        at += n;
        if (last) break;
    }
    try z.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, std.hash.Adler32.hash(raw.items))));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8; // bits
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, &out, "IHDR", &ihdr);
    try chunk(gpa, &out, "IDAT", z.items);
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try out.appendSlice(gpa, &sum);
}

/// Premultiplied, bottom row first (as OpenGL reads) to straight, top row first.
pub fn fromGl(pixels: []u8, w: u32, h: u32) void {
    const row = w * 4;
    var tmp: [16384]u8 = undefined;
    for (0..h / 2) |y| {
        const a = pixels[y * row ..][0..row];
        const b = pixels[(h - 1 - y) * row ..][0..row];
        var done: usize = 0;
        while (done < row) {
            const n = @min(tmp.len, row - done);
            @memcpy(tmp[0..n], a[done..][0..n]);
            @memcpy(a[done..][0..n], b[done..][0..n]);
            @memcpy(b[done..][0..n], tmp[0..n]);
            done += n;
        }
    }
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const al = pixels[i + 3];
        if (al == 0 or al == 255) continue;
        for (0..3) |c| pixels[i + c] = @intCast(@min(255, (@as(u32, pixels[i + c]) * 255 + al / 2) / al));
    }
}

test "a picture comes out as a PNG with the right header and length" {
    const gpa = std.testing.allocator;
    var px: [3 * 2 * 4]u8 = @splat(200);
    const png = try encode(gpa, 3, 2, &px);
    defer gpa.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    try std.testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    // 8 + IHDR 25 + IDAT (12 + 2 + 5 + 2*(1+12) + 4) + IEND 12
    try std.testing.expectEqual(@as(usize, 8 + 25 + 12 + 2 + 5 + 26 + 4 + 12), png.len);
}
