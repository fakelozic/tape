//! Small files of our own, opened so that a pipe, link or huge file left in their place can't hang
//! startup, redirect a write or eat memory.

const std = @import("std");
const sys = @import("sys.zig");

pub const ReadError = sys.Error || error{ NotAFile, TooLarge };

/// Reads a regular file of at most `buf.len` bytes, without ever waiting on a pipe.
pub fn read(path: [*:0]const u8, buf: []u8) ReadError![]u8 {
    const fd = try sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0);
    defer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    var len: usize = 0;
    while (true) {
        // One byte more than wanted shows a file that is too large.
        var extra: [1]u8 = undefined;
        const into = if (len < buf.len) buf[len..] else extra[0..];
        const got = sys.read(fd, into) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (got == 0) return buf[0..len];
        if (len >= buf.len) return error.TooLarge;
        len += got;
    }
}

/// Reads a regular file into memory from `a`, sized by a look at the open file, at most `most`
/// bytes, without ever waiting on a pipe. `seen`, if given, gets the version of what was read:
/// the open file's, taken before reading, so a change after the look always shows as one.
pub fn readAlloc(a: std.mem.Allocator, path: [*:0]const u8, most: usize, seen: ?*sys.Version) (ReadError || error{OutOfMemory})![]u8 {
    if (seen) |v| v.* = .unknown;
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch |err| {
        if (err == error.NotFound) if (seen) |v| {
            v.* = .absent;
        };
        return err;
    };
    defer sys.close(fd);
    const st, const fp = try sys.fstatFingerprint(fd);
    if (st.kind != .file) return error.NotAFile;
    if (st.size > most) return error.TooLarge;
    // One byte more than the file: a full buffer means it grew while being read (an edit in
    // place); it grows then, up to `most`.
    var buf = try a.alloc(u8, @as(usize, @intCast(st.size)) + 1);
    errdefer a.free(buf);
    var len: usize = 0;
    while (true) {
        if (len == buf.len) {
            if (len > most) return error.TooLarge;
            buf = try a.realloc(buf, @min(most + 1, buf.len * 2));
        }
        const got = sys.read(fd, buf[len..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (got == 0) break;
        len += got;
        if (len > most) return error.TooLarge;
    }
    // Exactly its length, so the caller can free it (the spare byte goes).
    const bytes = try a.realloc(buf, len);
    if (seen) |v| v.* = .{ .file = fp };
    return bytes;
}

/// Temporary names made so far by this process: with the pid, a name no one else uses.
var temp_count = std.atomic.Value(u32).init(0);

/// Replaces `path` so that a power cut leaves all of the old or all of the new.
/// Writes only a file it has just created, so it can't write through a link. The temporary
/// file's name is this process's and this call's own: the window and a command (or two
/// threads) replacing the same file never write into one temporary file.
pub fn replace(path: []const u8, bytes: []const u8) (sys.Error || error{NameTooLong})!void {
    return replaceSeen(path, bytes, null);
}

/// `replace`, and `seen` (if given) gets the version written: the new file's own, so a later
/// look at `path` that differs means someone else replaced it since.
pub fn replaceSeen(path: []const u8, bytes: []const u8, seen: ?*sys.Version) (sys.Error || error{NameTooLong})!void {
    if (seen) |v| v.* = .unknown;
    const target = try sys.Path.from(path);
    // A bare name is in the current folder.
    const folder = try sys.Path.from(target.parent() orelse ".");
    var suffix_buf: [40]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, ".tmp.{d}.{d}", .{ std.os.linux.getpid(), temp_count.fetchAdd(1, .monotonic) }) catch unreachable;
    const temp_path = try sys.Path.join(&.{ path, suffix });
    // `join` put a "/" between: the name goes right after the file's.
    var temp = temp_path;
    std.mem.copyForwards(u8, temp.buf[path.len .. temp.len - 1], temp.buf[path.len + 1 .. temp.len]);
    temp.len -= 1;
    temp.buf[temp.len] = 0;
    return replaceVia(target, folder, temp, bytes, seen);
}

fn replaceVia(target: sys.Path, folder: sys.Path, temp_path: sys.Path, bytes: []const u8, seen: ?*sys.Version) (sys.Error || error{NameTooLong})!void {
    try sys.removeIfThere(temp_path.z());
    const fd = try sys.open(temp_path.z(), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    // A failed write or rename must not leave the new contents lying in the temporary file.
    errdefer sys.removeIfThere(temp_path.z()) catch {};
    {
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
        try sys.fsync(fd);
        try sys.rename(temp_path.z(), target.z());
        // Looked at through the file still open, after the rename (which keeps the inode but
        // moves its ctime): never `path`, which another tape may have replaced again since.
        if (seen) |v| v.* = if (sys.fstatFingerprint(fd)) |r| .{ .file = r[1] } else |_| .unknown;
    }
    // The rename is only durable once the folder is synced.
    const dir = try sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(dir);
    try sys.fsync(dir);
}

/// Opens or creates a file to lock.
pub fn forLock(path: [*:0]const u8) (sys.Error || error{NotAFile})!sys.fd_t {
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    errdefer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    return fd;
}

pub const testing_dir = struct {
    /// A fresh folder for a test, under /tmp, named after the test and this process.
    pub fn make(name: []const u8) !sys.Path {
        var buf: [64]u8 = undefined;
        const leaf = try std.fmt.bufPrint(&buf, "tape-test-{s}-{d}", .{ name, std.os.linux.getpid() });
        const p = try sys.Path.join(&.{ "/tmp", leaf });
        try removeTree(p.slice());
        try sys.makePath(p.slice(), 0o700);
        return p;
    }

    /// Removes a test folder and everything in it, the folder itself included.
    /// A folder that is already gone is fine; anything left behind is an error.
    pub fn removeTree(path: []const u8) !void {
        const p = try sys.Path.from(path);
        const dir = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer sys.close(dir);
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            const n = try sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const entry: *align(1) std.os.linux.dirent64 = @ptrCast(&buf[at]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(std.os.linux.dirent64, "name")])), 0);
                at += entry.reclen;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = try sys.Path.join(&.{ path, name });
                // The inner call removes the subfolder itself, so it must not be removed again here.
                if (entry.type == std.os.linux.DT.DIR) try removeTree(child.slice()) else try sys.unlink(child.z());
            }
        }
        _ = try sys.check(std.os.linux.unlinkat(std.os.linux.AT.FDCWD, p.z(), std.os.linux.AT.REMOVEDIR));
    }
};

test "test folders are removed with what is in them" {
    const folder = try testing_dir.make("remove-tree");
    const inner = try sys.Path.join(&.{ folder.slice(), "a", "b" });
    try sys.makePath(inner.slice(), 0o700);
    for ([_][]const u8{ "first", "a/second", "a/b/third", "last" }) |leaf| {
        const file = try sys.Path.join(&.{ folder.slice(), leaf });
        try replace(file.slice(), "x");
    }
    try testing_dir.removeTree(folder.slice());
    try std.testing.expectError(error.NotFound, sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0));
    try testing_dir.removeTree(folder.slice());
}

test "a bare name is replaced in the current folder, through its own temporary file" {
    const folder = try testing_dir.make("private-relative");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const here = try sys.open(".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer {
        _ = std.os.linux.fchdir(here);
        sys.close(here);
    }
    _ = try sys.check(std.os.linux.chdir(folder.z()));
    try replace("bare.json", "one");
    // A temporary name like the one an older tape used is never touched.
    try replace("bare.json.tmp", "theirs");
    try replace("bare.json", "two");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two", try read("bare.json", &buf));
    try std.testing.expectEqualStrings("theirs", try read("bare.json.tmp", &buf));
}

test "links, pipes and huge files are harmless" {
    const folder = try testing_dir.make("private-file");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const victim = try sys.Path.join(&.{ folder.slice(), "victim" });
    const state = try sys.Path.join(&.{ folder.slice(), "state" });
    const state_tmp = try sys.Path.join(&.{ folder.slice(), "state.tmp" });
    try replace(victim.slice(), "untouched");
    _ = try sys.check(std.os.linux.symlinkat(victim.z(), std.os.linux.AT.FDCWD, state_tmp.z()));
    try replace(state.slice(), "new");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("new", try read(state.z(), buf[0..10]));
    try std.testing.expectEqualStrings("untouched", try read(victim.z(), buf[0..16]));
    try std.testing.expectError(error.TooLarge, read(victim.z(), buf[0..4]));
    const pipe = try sys.Path.join(&.{ folder.slice(), "pipe" });
    _ = try sys.check(std.os.linux.mknodat(std.os.linux.AT.FDCWD, pipe.z(), std.os.linux.S.IFIFO | 0o600, 0));
    try std.testing.expectError(error.NotAFile, read(pipe.z(), buf[0..10]));
    // The old fixed temporary name is left as it was: still a link, its target untouched.
    try std.testing.expectEqual(sys.Kind.link, (try sys.stat(state_tmp.z(), false)).kind);
    // No reader, so the kernel refuses to open it at all: any error will do.
    if (forLock(pipe.z())) |fd| {
        sys.close(fd);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "a file read into memory is sized by itself, and says which version it was" {
    const gpa = std.testing.allocator;
    const folder = try testing_dir.make("private-read-alloc");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "f" });
    var seen: sys.Version = .unknown;
    try std.testing.expectError(error.NotFound, readAlloc(gpa, path.z(), 64, &seen));
    try std.testing.expect(seen == .absent);
    var wrote: sys.Version = .unknown;
    try replaceSeen(path.slice(), "twelve bytes", &wrote);
    const got = try readAlloc(gpa, path.z(), 64, &seen);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("twelve bytes", got);
    try std.testing.expect(seen.same(wrote));
    try std.testing.expect(seen.same(sys.versionAt(path.z())));
    try std.testing.expectError(error.TooLarge, readAlloc(gpa, path.z(), 11, null));
    const exact = try readAlloc(gpa, path.z(), 12, null);
    gpa.free(exact);
    const pipe = try sys.Path.join(&.{ folder.slice(), "pipe" });
    _ = try sys.check(std.os.linux.mknodat(std.os.linux.AT.FDCWD, pipe.z(), std.os.linux.S.IFIFO | 0o600, 0));
    try std.testing.expectError(error.NotAFile, readAlloc(gpa, pipe.z(), 64, null));
    // Never the same as anything: what couldn't be read.
    try std.testing.expect(!(sys.Version{ .unknown = {} }).same(.unknown));
}
