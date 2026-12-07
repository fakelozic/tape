//! Where tape keeps things, and which programs it runs. Nothing here touches the disk except
//! reading `~/.config/user-dirs.dirs` for the Videos folder.

const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const spawn = @import("spawn.zig");
const private_file = @import("private_file.zig");

pub const Paths = struct {
    home: sys.Path,
    /// The person's list: `~/.config/tape/links.jsonc`.
    links: sys.Path,
    /// `~/.local/state/tape`: state.json, the locks and logs/.
    state: sys.Path,
    logs: sys.Path,
    /// `~/Videos/tape`: downloads, and the only place tape ever deletes files.
    videos: sys.Path,

    pub fn fromEnv() why.Error!Paths {
        const home = sys.getenv("HOME") orelse return why.fail(.usage, "HOME is not set", .{});
        if (home.len == 0 or home[0] != '/') return why.fail(.usage, "HOME is not an absolute path", .{});
        return fromHome(home, xdg("XDG_CONFIG_HOME"), xdg("XDG_STATE_HOME"));
    }

    pub fn fromHome(home: []const u8, config_home: ?[]const u8, state_home: ?[]const u8) why.Error!Paths {
        var config_buf: sys.Path = undefined;
        const config = config_home orelse blk: {
            config_buf = sys.Path.join(&.{ home, ".config" }) catch return tooLong();
            break :blk config_buf.slice();
        };
        var state_buf: sys.Path = undefined;
        const state_root = state_home orelse blk: {
            state_buf = sys.Path.join(&.{ home, ".local/state" }) catch return tooLong();
            break :blk state_buf.slice();
        };
        const state = sys.Path.join(&.{ state_root, "tape" }) catch return tooLong();
        // `stateFile` can't fail later.
        _ = sys.Path.join(&.{ state.slice(), "state.json" }) catch return tooLong();
        var videos_buf: [4096]u8 = undefined;
        const videos_root = videosFolder(home, config, &videos_buf);
        return .{
            .home = sys.Path.from(home) catch return tooLong(),
            .links = sys.Path.join(&.{ config, "tape", "links.jsonc" }) catch return tooLong(),
            .state = state,
            .logs = sys.Path.join(&.{ state.slice(), "logs" }) catch return tooLong(),
            .videos = sys.Path.join(&.{ videos_root, "tape" }) catch return tooLong(),
        };
    }

    pub fn stateFile(self: *const Paths) sys.Path {
        return sys.Path.join(&.{ self.state.slice(), "state.json" }) catch unreachable;
    }
};

fn tooLong() why.Error {
    return why.fail(.usage, "HOME is too long", .{});
}

/// An XDG variable, only if it is an absolute path (the spec says to ignore anything else).
fn xdg(name: []const u8) ?[]const u8 {
    const value = sys.getenv(name) orelse return null;
    return if (value.len > 0 and value[0] == '/') value else null;
}

/// The Videos folder from `user-dirs.dirs` (it may be translated, like ~/Vidéos), else ~/Videos.
fn videosFolder(home: []const u8, config: []const u8, buf: *[4096]u8) []const u8 {
    // `buf` holds one answer: the file's, else (written only then) ~/Videos.
    if (videosFromFile(home, config, buf)) |found| return found;
    return std.fmt.bufPrint(buf, "{s}/Videos", .{home}) catch home;
}

fn videosFromFile(home: []const u8, config: []const u8, buf: *[4096]u8) ?[]const u8 {
    const path = sys.Path.join(&.{ config, "user-dirs.dirs" }) catch return null;
    var text_buf: [16 * 1024]u8 = undefined;
    const text = private_file.read(path.z(), &text_buf) catch return null;
    return parseUserDirs(text, home, buf);
}

/// `XDG_VIDEOS_DIR="$HOME/Videos"` from the file's text. Only the two forms the spec allows:
/// "$HOME/…" or an absolute path. A folder that is $HOME itself means "none", so null.
pub fn parseUserDirs(text: []const u8, home: []const u8, buf: *[4096]u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const prefix = "XDG_VIDEOS_DIR=\"";
        if (!std.mem.startsWith(u8, line, prefix) or line.len < prefix.len + 1 or line[line.len - 1] != '"') continue;
        const value = line[prefix.len .. line.len - 1];
        // "$HOME" then "/" or nothing: "$HOMEX/…" is not $HOME (and so not allowed).
        const at_home = std.mem.startsWith(u8, value, "$HOME") and (value.len == "$HOME".len or value["$HOME".len] == '/');
        const resolved = if (at_home)
            std.fmt.bufPrint(buf, "{s}{s}", .{ home, value["$HOME".len..] }) catch return null
        else if (value.len > 0 and value[0] == '/')
            std.fmt.bufPrint(buf, "{s}", .{value}) catch return null
        else
            return null;
        const trimmed = std.mem.trimEnd(u8, resolved, "/");
        if (trimmed.len == 0 or samePath(trimmed, home)) return null;
        return trimmed;
    }
    return null;
}

/// Whether two absolute paths name the same place, written differently ("/a//b/" and "/a/b").
fn samePath(a: []const u8, b: []const u8) bool {
    var x = std.mem.tokenizeScalar(u8, a, '/');
    var y = std.mem.tokenizeScalar(u8, b, '/');
    while (true) {
        const one = x.next();
        const two = y.next();
        if (one == null or two == null) return one == null and two == null;
        if (!std.mem.eql(u8, one.?, two.?)) return false;
    }
}

/// The programs tape runs.
pub const Tools = struct {
    ytdlp: sys.Path,
    /// Node, for YouTube's JavaScript check. Null: yt-dlp is left to find a runtime itself.
    node: ?sys.Path,

    /// `$TAPE_YTDLP`, then `~/.local/bin/yt-dlp` (where `uv tool` puts it, ahead of an older
    /// system copy), then PATH. Desktop apps don't have `~/.local/bin` or mise on PATH, so the
    /// fixed places come before PATH, not after.
    pub fn find(home: []const u8) why.Error!Tools {
        return .{
            .ytdlp = findYtdlp(home) orelse return why.fail(.tool, "it isn't installed. Install it with: uv tool install 'yt-dlp[default]'", .{}),
            .node = findNode(home),
        };
    }
};

fn findYtdlp(home: []const u8) ?sys.Path {
    if (sys.getenv("TAPE_YTDLP")) |given| {
        const p = sys.Path.from(given) catch return null;
        return if (spawn.runnable(p.z())) p else null;
    }
    if (sys.Path.join(&.{ home, ".local/bin/yt-dlp" })) |p| {
        if (spawn.runnable(p.z())) return p;
    } else |_| {}
    return spawn.onPath("yt-dlp");
}

/// uv, to update a yt-dlp it installed: `$TAPE_UV`, PATH, then where its installers and mise put it
/// (desktop apps don't have those on PATH).
pub fn findUv(home: []const u8) ?sys.Path {
    if (sys.getenv("TAPE_UV")) |given| {
        const p = sys.Path.from(given) catch return null;
        return if (spawn.runnable(p.z())) p else null;
    }
    if (spawn.onPath("uv")) |p| return p;
    for ([_][]const u8{ ".local/bin/uv", ".cargo/bin/uv", ".local/share/mise/installs/uv/latest/.mise-bins/uv", ".local/share/mise/shims/uv" }) |rel| {
        const p = sys.Path.join(&.{ home, rel }) catch continue;
        if (spawn.runnable(p.z())) return p;
    }
    return null;
}

fn findNode(home: []const u8) ?sys.Path {
    if (sys.getenv("TAPE_NODE")) |given| {
        const p = sys.Path.from(given) catch return null;
        return if (spawn.runnable(p.z())) p else null;
    }
    if (spawn.onPath("node")) |p| return p;
    const mise = sys.Path.join(&.{ home, ".local/share/mise/installs/node/latest/bin/node" }) catch return null;
    return if (spawn.runnable(mise.z())) mise else null;
}

const testing = std.testing;

test "paths follow HOME and the XDG variables" {
    const p = try Paths.fromHome("/home/someone", null, null);
    try testing.expectEqualStrings("/home/someone/.config/tape/links.jsonc", p.links.slice());
    try testing.expectEqualStrings("/home/someone/.local/state/tape", p.state.slice());
    try testing.expectEqualStrings("/home/someone/.local/state/tape/logs", p.logs.slice());
    try testing.expectEqualStrings("/home/someone/.local/state/tape/state.json", p.stateFile().slice());
    const q = try Paths.fromHome("/h", "/cfg", "/st");
    try testing.expectEqualStrings("/cfg/tape/links.jsonc", q.links.slice());
    try testing.expectEqualStrings("/st/tape", q.state.slice());
}

test "the Videos folder comes from user-dirs.dirs" {
    var buf: [4096]u8 = undefined;
    const file =
        \\# This file is written by xdg-user-dirs-update
        \\XDG_DESKTOP_DIR="$HOME/Desktop"
        \\XDG_VIDEOS_DIR="$HOME/Vidéos"
        \\
    ;
    try testing.expectEqualStrings("/home/a/Vidéos", parseUserDirs(file, "/home/a", &buf).?);
    try testing.expectEqualStrings("/data/films", parseUserDirs("XDG_VIDEOS_DIR=\"/data/films/\"", "/home/a", &buf).?);
    // "$HOME/" alone means the folder is turned off; a relative path is not allowed.
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"$HOME/\"", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"films\"", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=$HOME/Videos", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("", "/home/a", &buf) == null);
    // "$HOME//" is $HOME too; "$HOMEfoo" isn't $HOME at all.
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"$HOME//\"", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"$HOME\"", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"$HOMEfoo\"", "/home/a", &buf) == null);
    try testing.expect(parseUserDirs("XDG_VIDEOS_DIR=\"$HOMEfoo/v\"", "/home/a", &buf) == null);
    try testing.expectEqualStrings("/home/a//films", parseUserDirs("XDG_VIDEOS_DIR=\"$HOME//films\"", "/home/a", &buf).?);
}

test "the fallback isn't overwritten by a value that didn't fit" {
    var buf: [4096]u8 = undefined;
    // No user-dirs.dirs here: ~/Videos.
    try testing.expectEqualStrings("/home/a/Videos", videosFolder("/home/a", "/nonexistent/config", &buf));
}

test "a state folder too long for state.json is refused up front" {
    // logs/ still fits, state.json doesn't.
    var home: [4081]u8 = undefined;
    @memset(&home, 'h');
    home[0] = '/';
    try testing.expectError(error.Usage, Paths.fromHome("/h", "/c", &home));
}
