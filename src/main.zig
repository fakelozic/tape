//! tape: YouTube videos to watch later, downloaded, without a browser.
//! Step 1 is the core as commands (cli.zig); the window comes in step 2.

const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const log = @import("log.zig");
const signals = @import("signals.zig");
const config = @import("config.zig");
const text = @import("text.zig");
const cli = @import("cli.zig");

/// A panic is logged first, then reported as usual.
pub const panic = std.debug.FullPanic(struct {
    fn onPanic(msg: []const u8, address: ?usize) noreturn {
        log.panicked(msg, address);
        std.debug.defaultPanic(msg, address);
    }
}.onPanic);

pub fn main(init: std.process.Init.Minimal) u8 {
    sys.environ = init.environ.block.slice;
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
        log.start(.cli, log.newRun(&run_buf), paths.logs.slice(), paths.home.slice());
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
        log.start(.window, log.newRun(&run_buf), paths.logs.slice(), paths.home.slice());
        log.note("app.start", "tape window");
    } else |_| {}
    const code = app.run(std.heap.c_allocator, stop) catch |e| return fail(e);
    log.notef("app.end", "code={d}", .{code});
    log.flush();
    return code;
}

/// `tape preview OUT.png [WxH] [SCALE] [SCENE]`: the window's look, drawn off screen (not in the
/// usage: it is for checking the design and for tests).
fn preview(args: []const []const u8) u8 {
    const gui_preview = @import("gui/preview.zig");
    var w: u32 = 860;
    var h: u32 = 660;
    var scale: f32 = 1;
    var scene: gui_preview.Scene = .list;
    for (args[1..]) |a| {
        if (std.mem.findScalar(u8, a, 'x')) |x| {
            w = std.fmt.parseInt(u32, a[0..x], 10) catch w;
            h = std.fmt.parseInt(u32, a[x + 1 ..], 10) catch h;
        } else if (std.meta.stringToEnum(gui_preview.Scene, a)) |s| {
            scene = s;
        } else {
            scale = std.fmt.parseFloat(f32, a) catch scale;
        }
    }
    gui_preview.run(std.heap.c_allocator, args[0], w, h, scale, scene) catch |e| return fail(e);
    return 0;
}

fn fail(e: why.Error) u8 {
    var buf: [600]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "tape: {f}\n", .{&why.last}) catch "tape: failed\n";
    sys.writeAll(2, line) catch {};
    // Before logging starts (a usage error) the line above says it all; don't echo it twice.
    if (log.started()) log.errf("app.failed", "{f}", .{&why.last});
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
    _ = @import("sys.zig");
    _ = @import("sync.zig");
    _ = @import("private_file.zig");
    _ = @import("spawn.zig");
    _ = @import("signals.zig");
    _ = @import("log.zig");
    _ = @import("log/record.zig");
    _ = @import("log/files.zig");
    _ = @import("log/limit.zig");
    _ = @import("gui/atlas.zig");
    _ = @import("gui/icons.zig");
    _ = @import("gui/png.zig");
    _ = @import("gui/player.zig");
}
