//! tape: YouTube videos to watch later, downloaded, without a browser.
//! Step 1 is the core as commands (cli.zig); the window comes in step 2.

const std = @import("std");
const env = @import("env.zig");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const log = @import("zui").os.log;
const signals = @import("zui").os.signals;
const config = @import("config.zig");
const text = @import("text.zig");
const cli = @import("cli.zig");

/// Started with stdin, stdout or stderr closed (by a launcher), the first file tape opens
/// would become one of them, and a message meant for the terminal would land in it (state.json,
/// say). /dev/null takes each closed one first.
fn keepStandardFds() void {
    const linux = std.os.linux;
    for (0..3) |fd| {
        if (linux.errno(linux.fcntl(@intCast(fd), linux.F.GETFD, 0)) != .BADF) continue;
        // The lowest free number: this one.
        const rc = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(rc) != .SUCCESS) return;
    }
}

/// Less memory in every thread (see zui's `os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = @import("zui").os.signal_stack_size };

/// A panic is logged first, then reported as usual.
pub const panic = std.debug.FullPanic(struct {
    fn onPanic(msg: []const u8, address: ?usize) noreturn {
        log.panicked(msg, address);
        std.debug.defaultPanic(msg, address);
    }
}.onPanic);

pub fn main(init: std.process.Init.Minimal) u8 {
    keepStandardFds();
    env.environ = .of(init.environ);
    log.setApp("tape");
    signals.ignorePipe();
    // Before anything else, so a Ctrl-C can't land half-way through writing a file: it becomes
    // something to read, and only the waits for yt-dlp look at it.
    const stop = signals.block() catch {
        sys.writeAll(2, "tape: can't watch for Ctrl-C\n") catch {};
        return 1;
    };
    text.init();

    var arg_buf: [256][]const u8 = undefined;
    var count: usize = 0;
    var args = init.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (count == arg_buf.len) return fail(why.fail(.usage, "Too many arguments. Try tape --help", .{}));
        arg_buf[count] = arg;
        count += 1;
    }
    if (count >= 2 and std.mem.eql(u8, arg_buf[0], "preview")) return preview(arg_buf[1..count]);
    if (count >= 1 and std.mem.eql(u8, arg_buf[0], "window")) {
        if (count > 1) return fail(why.fail(.usage, "tape window takes nothing after it. Try tape --help", .{}));
        return window(stop);
    }
    const command = cli.parse(arg_buf[0..count]) catch |e| return fail(e);

    if (config.Paths.fromEnv()) |paths| {
        var run_buf: [16]u8 = undefined;
        log.start(.{ .app = "tape", .process = "cli", .run = log.newRun(&run_buf), .folder = paths.logs.slice(), .home = paths.home.slice() });
        log.notef("app.start", "tape command={s}", .{@tagName(command)});
    } else |_| {}

    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const code = cli.run(arena_state.allocator(), command, stop) catch |e| return fail(e);
    log.notef("app.end", "code={d}", .{code});
    log.flush();
    return code;
}

/// `tape window`: the list in a window, with the player.
fn window(stop: sys.fd_t) u8 {
    const app = @import("gui/app.zig");
    if (config.Paths.fromEnv()) |paths| {
        var run_buf: [16]u8 = undefined;
        log.start(.{ .app = "tape", .process = "window", .run = log.newRun(&run_buf), .folder = paths.logs.slice(), .home = paths.home.slice() });
        log.note("app.start", "tape window");
    } else |_| {}
    const only_nvidia = @import("gui/egl.zig").preferNvidia();
    const code = app.run(std.heap.c_allocator, stop) catch |e| {
        if (only_nvidia and why.Why.last.kind == .library) return againWithAllVendors(e);
        return fail(e);
    };
    log.notef("app.end", "code={d}", .{code});
    log.flush();
    return code;
}

/// `tape window` again, as a new program in this process, with every EGL vendor (see
/// egl.preferNvidia): glvnd reads its choice once, when it starts.
fn againWithAllVendors(e: why.Error) u8 {
    log.warnf("egl.fallback", "NVIDIA's EGL alone didn't work ({f}); starting again with every vendor", .{&why.Why.last});
    log.flush();
    var vars: [512:null]?[*:0]const u8 = @splat(null);
    var n: usize = 0;
    for (env.environ.block) |maybe| {
        if (n == vars.len - 1) break;
        vars[n] = maybe orelse continue;
        n += 1;
    }
    vars[n] = "TAPE_EGL_ALL=1";
    const argv = [_:null]?[*:0]const u8{ "tape", "window" };
    _ = std.os.linux.execve("/proc/self/exe", &argv, &vars);
    return fail(e);
}

/// `tape preview OUT.png [WxH] [SCALE] [SCENE] [light]`: the window's look, drawn off screen (not in the
/// usage: it is for checking the design and for tests).
fn preview(args: []const []const u8) u8 {
    const gui_preview = @import("gui/preview.zig");
    var w: u32 = 960;
    var h: u32 = 640;
    var scale: f32 = 1;
    var scene: gui_preview.Scene = .list;
    var dark = true;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "light")) {
            dark = false;
        } else if (std.mem.findScalar(u8, a, 'x')) |x| {
            w = std.fmt.parseInt(u32, a[0..x], 10) catch w;
            h = std.fmt.parseInt(u32, a[x + 1 ..], 10) catch h;
        } else if (std.meta.stringToEnum(gui_preview.Scene, a)) |s| {
            scene = s;
        } else {
            scale = std.fmt.parseFloat(f32, a) catch scale;
        }
    }
    gui_preview.run(std.heap.c_allocator, args[0], w, h, scale, scene, dark) catch |e| return fail(e);
    return 0;
}

fn fail(e: why.Error) u8 {
    var buf: [600]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "tape: {f}\n", .{&why.Why.last}) catch "tape: failed\n";
    sys.writeAll(2, line) catch {};
    // Before logging starts (a usage error) the line above says it all; don't echo it twice.
    if (log.started()) log.errf("app.failed", "{f}", .{&why.Why.last});
    log.flush();
    return if (e == error.Usage) 2 else 1;
}

test {
    _ = @import("youtube.zig");
    _ = @import("jsonc.zig");
    _ = @import("why.zig");
    _ = @import("links.zig");
    _ = @import("config.zig");
    _ = @import("library.zig");
    _ = @import("progress.zig");
    _ = @import("ytdlp.zig");
    _ = @import("text.zig");
    _ = @import("cli.zig");
    _ = @import("order.zig");
    _ = @import("model.zig");
    _ = @import("scope.zig");
    _ = @import("gui/app.zig");
    _ = @import("gui/ui.zig");
    _ = @import("gui/atlas.zig");
    _ = @import("gui/gfx.zig");
    _ = @import("gui/palette.zig");
    _ = @import("gui/thumbs.zig");
    _ = @import("gui/window.zig");
    _ = @import("gui/fonts.zig");
    _ = @import("gui/icons.zig");
    _ = @import("gui/player.zig");
    _ = @import("gui/speed.zig");
    _ = @import("gui/controls.zig");
    _ = @import("gui/fit.zig");
    _ = @import("gui/settle_test.zig");
}
