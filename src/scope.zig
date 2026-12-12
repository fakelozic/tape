//! A systemd unit of tape's own, so a system monitor shows tape and everything it starts (yt-dlp,
//! ffmpeg, node, curl) as one application with one memory total.
//!
//! Started from the desktop's menu, tape usually has one already (KDE: app-tape@….service;
//! GNOME: app-gnome-tape-….scope), and its children, being forked from it, are in it too. Started
//! from a terminal it shares the terminal's; then `tape window` asks the person's systemd to move
//! it into app-tape-PID.scope, as the desktops do. Without systemd (or busctl) nothing changes.

const std = @import("std");
const env = @import("env.zig");
const sys = @import("zui").os.sys;
const spawn = @import("zui").os.spawn;
const log = @import("zui").os.log;

/// The unit named last in the contents of /proc/self/cgroup (cgroup v2: "0::/a/b/c.scope" gives
/// "c.scope"); null when there is none (cgroup v1 only, or the root).
pub fn unitOf(cgroup_file: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, cgroup_file, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "0::")) {
        const path = std.mem.trimEnd(u8, line[3..], " \r");
        const slash = std.mem.findScalarLast(u8, path, '/') orelse return null;
        const last = path[slash + 1 ..];
        return if (last.len == 0) null else last;
    };
    return null;
}

/// Whether `unit` is an application unit for tape: "app-", then "tape" among its words
/// (app-tape@….service, app-tape-….scope, app-gnome-tape-….scope).
pub fn isTapes(unit: []const u8) bool {
    if (!std.mem.startsWith(u8, unit, "app-")) return false;
    var words = std.mem.tokenizeAny(u8, unit, "-@.");
    while (words.next()) |w| if (std.mem.eql(u8, w, "tape")) return true;
    return false;
}

/// When tape isn't in a unit of its own, starts busctl to ask systemd for one, and returns its
/// pid, for `finish`; null when nothing was needed or possible. It runs while the window opens.
pub fn start() ?spawn.pid_t {
    var buf: [512]u8 = undefined;
    // No unit named (the root of a container's cgroups, or cgroup v1 only): not one of tape's.
    const unit = current(&buf) orelse "/";
    if (isTapes(unit)) return null;
    const busctl = if (env.get("TAPE_BUSCTL")) |given| (sys.Path.from(given) catch return null) else spawn.onPath(env.environ, "busctl") orelse return null;
    const pid = std.os.linux.getpid();
    var name_buf: [48]u8 = undefined;
    var pid_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "app-tape-{d}.scope", .{pid}, 0) catch unreachable;
    const pid_z = std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{pid}, 0) catch unreachable;
    const argv = [_][*:0]const u8{
        busctl.z(),           "--user",                   "--quiet",                   "--timeout=3",
        "call",               "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
        "StartTransientUnit", "ssa(sv)a(sa(sv))",         name.ptr,                    "fail",
        // Its properties: this process, a name for it, beside the other applications, and
        // forgotten when tape ends.
        "4",                  "PIDs",                     "au",                        "1",
        pid_z.ptr,            "Description",              "s",                         "tape - Watch Later",
        "Slice",              "s",                        "app.slice",                 "CollectMode",
        "s",                  "inactive-or-failed",       "0",
    };
    const child = spawn.spawn(busctl.z(), &argv, .{ .environ = env.environ }) catch |err| {
        log.notef("scope.failed", "busctl: {s}", .{sys.describe(err)});
        return null;
    };
    log.eventf("scope.asked", "{s} (was in {s})", .{ name, unit });
    return child;
}

/// The unit this process is in now (from /proc/self/cgroup), in `buf`.
fn current(buf: *[512]u8) ?[]const u8 {
    const fd = sys.open("/proc/self/cgroup", .{ .ACCMODE = .RDONLY }, 0) catch return null;
    const len = sys.read(fd, buf) catch 0;
    sys.close(fd);
    return unitOf(buf[0..len]);
}

/// Waits up to `most_ns` for the move to be done, before tape starts its helpers: a program
/// started before it would stay behind. busctl ends when systemd has queued the job; the move
/// itself is seen in /proc/self/cgroup. True when busctl ended (it is collected then); false
/// leaves it running, for the caller to collect later.
pub fn finish(child: spawn.pid_t, most_ns: u64) bool {
    const until = sys.monoNs() + most_ns;
    var ended = false;
    while (true) {
        if (!ended) {
            // Collected elsewhere or gone: ended all the same.
            const got = spawn.tryWait(child) catch blk: {
                ended = true;
                break :blk null;
            };
            if (got) |exit| {
                ended = true;
                if (!exit.success()) {
                    log.notef("scope.failed", "busctl: {f}", .{exit});
                    return true;
                }
            }
        }
        if (ended) {
            var buf: [512]u8 = undefined;
            // Not seen under test (a fake busctl, a private cgroup namespace): don't wait on it.
            if (env.get("TAPE_BUSCTL") != null) return true;
            if (current(&buf)) |unit| if (isTapes(unit)) return true;
        }
        if (sys.monoNs() >= until) {
            log.note("scope.slow", "systemd didn't move tape in time");
            return ended;
        }
        sys.sleepNs(2 * std.time.ns_per_ms);
    }
}

const testing = std.testing;

test "the unit is the last part of the cgroup path" {
    try testing.expectEqualStrings("app-tape@79fd.service", unitOf("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-tape@79fd.service\n").?);
    try testing.expectEqualStrings("ghostty-1.scope", unitOf("0::/user.slice/a/ghostty-1.scope").?);
    try testing.expectEqual(@as(?[]const u8, null), unitOf("0::/\n"));
    try testing.expectEqual(@as(?[]const u8, null), unitOf("12:pids:/user.slice\n"));
    try testing.expectEqual(@as(?[]const u8, null), unitOf(""));
}

test "tape's own units are known, others aren't" {
    try testing.expect(isTapes("app-tape@79fde066cec14a8c9d0caff3beb07824.service"));
    try testing.expect(isTapes("app-tape-1234.scope"));
    try testing.expect(isTapes("app-gnome-tape-1234.scope"));
    try testing.expect(!isTapes("app-com.mitchellh.ghostty-1234.scope"));
    try testing.expect(!isTapes("app-tapes-1.scope"));
    try testing.expect(!isTapes("tape-1.scope"));
    try testing.expect(!isTapes("app-mixtape@1.service"));
}
