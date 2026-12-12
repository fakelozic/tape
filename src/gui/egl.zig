//! EGL and OpenGL ES 3, loaded at run time: a context drawing into a Wayland surface, or into
//! nothing at all (Mesa's surfaceless platform), so tests can draw frames without a screen.

const std = @import("std");
const env = @import("../env.zig");
const load = @import("load.zig");
const why = @import("../why.zig");
const log = @import("zui").os.log;
const sys = @import("zui").os.sys;

/// Where distributions put NVIDIA's EGL vendor file (glvnd's own two folders).
const nvidia_vendor_files = [_][*:0]const u8{
    "/usr/share/glvnd/egl_vendor.d/10_nvidia.json",
    "/etc/glvnd/egl_vendor.d/10_nvidia.json",
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// glvnd loads every EGL vendor's library when it starts, and Mesa's brings its gallium driver
/// and LLVM along: ~30 MB that tape, drawing with NVIDIA's, never uses. So with NVIDIA's driver
/// running, `tape window` names NVIDIA's alone, before EGL is loaded. True when it did: if the
/// window then can't be made (a laptop's desktop on its other GPU), tape starts again with all of
/// them (`TAPE_EGL_ALL`). Nothing is changed when the person chose vendors themselves.
/// `TAPE_EGL_ONLY`: a vendor file to use instead (for the tests).
pub fn preferNvidia() bool {
    if (env.get("__EGL_VENDOR_LIBRARY_FILENAMES") != null or env.get("__EGL_VENDOR_LIBRARY_DIRS") != null) return false;
    // A handed-over Wayland socket can't be used by a second start.
    if (env.get("TAPE_EGL_ALL") != null or env.get("WAYLAND_SOCKET") != null) return false;
    var given: sys.Path = undefined;
    const file: [*:0]const u8 = if (env.get("TAPE_EGL_ONLY")) |g| blk: {
        given = sys.Path.from(g) catch return false;
        break :blk given.z();
    } else blk: {
        _ = sys.stat("/dev/nvidiactl", true) catch return false;
        for (nvidia_vendor_files) |f| if (sys.stat(f, true)) |_| break :blk f else |_| {};
        return false;
    };
    // libc's environment: the one glvnd reads. tape's own (`env.environ`, for its helpers) is
    // left as it was.
    if (setenv("__EGL_VENDOR_LIBRARY_FILENAMES", file, 1) != 0) return false;
    log.notef("egl.vendor", "{s} alone", .{file});
    return true;
}

pub const Display = ?*anyopaque;
pub const Config = ?*anyopaque;
pub const Context = ?*anyopaque;
pub const Surface = ?*anyopaque;

pub const platform_wayland: c_uint = 0x31D8;
pub const platform_surfaceless: c_uint = 0x31DD;

const NONE: i32 = 0x3038;
const RED_SIZE: i32 = 0x3024;
const GREEN_SIZE: i32 = 0x3023;
const BLUE_SIZE: i32 = 0x3022;
const ALPHA_SIZE: i32 = 0x3021;
const DEPTH_SIZE: i32 = 0x3025;
const STENCIL_SIZE: i32 = 0x3026;
const SAMPLES: i32 = 0x3031;
const SURFACE_TYPE: i32 = 0x3033;
const WINDOW_BIT: i32 = 0x0004;
const PBUFFER_BIT: i32 = 0x0001;
const RENDERABLE_TYPE: i32 = 0x3040;
const OPENGL_ES3_BIT: i32 = 0x0040;
const CONTEXT_MAJOR_VERSION: i32 = 0x3098;
const OPENGL_ES_API: c_uint = 0x30A0;

const EglApi = struct {
    eglGetPlatformDisplay: *const fn (platform: c_uint, native: ?*anyopaque, attribs: ?[*]const isize) callconv(.c) Display,
    eglInitialize: *const fn (d: Display, major: ?*i32, minor: ?*i32) callconv(.c) c_uint,
    eglTerminate: *const fn (d: Display) callconv(.c) c_uint,
    eglBindAPI: *const fn (api: c_uint) callconv(.c) c_uint,
    eglChooseConfig: *const fn (d: Display, attribs: [*]const i32, configs: [*]Config, size: i32, count: *i32) callconv(.c) c_uint,
    eglGetConfigAttrib: *const fn (d: Display, config: Config, attribute: i32, value: *i32) callconv(.c) c_uint,
    eglCreateContext: *const fn (d: Display, config: Config, share: Context, attribs: [*]const i32) callconv(.c) Context,
    eglDestroyContext: *const fn (d: Display, ctx: Context) callconv(.c) c_uint,
    eglCreatePlatformWindowSurface: *const fn (d: Display, config: Config, native: ?*anyopaque, attribs: ?[*]const isize) callconv(.c) Surface,
    eglDestroySurface: *const fn (d: Display, s: Surface) callconv(.c) c_uint,
    eglMakeCurrent: *const fn (d: Display, draw: Surface, read: Surface, ctx: Context) callconv(.c) c_uint,
    eglSwapBuffers: *const fn (d: Display, s: Surface) callconv(.c) c_uint,
    eglSwapInterval: *const fn (d: Display, interval: i32) callconv(.c) c_uint,
    eglGetError: *const fn () callconv(.c) i32,
    eglGetProcAddress: *const fn (name: [*:0]const u8) callconv(.c) ?*anyopaque,
};

pub const WlEglApi = struct {
    wl_egl_window_create: *const fn (surface: *anyopaque, w: c_int, h: c_int) callconv(.c) ?*anyopaque,
    wl_egl_window_resize: *const fn (win: *anyopaque, w: c_int, h: c_int, dx: c_int, dy: c_int) callconv(.c) void,
    wl_egl_window_destroy: *const fn (win: *anyopaque) callconv(.c) void,
};

pub const Egl = load.Library(EglApi, "libEGL.so.1");
pub const WlEgl = load.Library(WlEglApi, "libwayland-egl.so.1");

/// A display, a config and an ES 3 context, current on this thread.
pub const Gpu = struct {
    egl: *const EglApi,
    display: Display,
    config: Config,
    context: Context,

    /// `native` is the `wl_display` for `platform_wayland`, null for `platform_surfaceless`.
    pub fn init(platform: c_uint, native: ?*anyopaque) why.Error!Gpu {
        const egl = try Egl.get();
        const display = egl.eglGetPlatformDisplay(platform, native, null) orelse
            return why.fail(.library, "EGL has no display for this platform (0x{x})", .{egl.eglGetError()});
        if (egl.eglInitialize(display, null, null) == 0)
            return why.fail(.library, "EGL can't start (0x{x})", .{egl.eglGetError()});
        errdefer _ = egl.eglTerminate(display);
        if (egl.eglBindAPI(OPENGL_ES_API) == 0) return why.fail(.library, "EGL has no OpenGL ES", .{});
        const window = platform == platform_wayland;
        const attribs = [_]i32{
            RED_SIZE,        8,
            GREEN_SIZE,      8,
            BLUE_SIZE,       8,
            ALPHA_SIZE,      8,
            SURFACE_TYPE,    if (window) WINDOW_BIT else PBUFFER_BIT,
            RENDERABLE_TYPE, OPENGL_ES3_BIT,
            // 2D only: no depth, stencil or multisampled buffers (each as big as the window).
            DEPTH_SIZE,      0,
            STENCIL_SIZE,    0,
            SAMPLES,         0,
            NONE,
        };
        var configs: [64]Config = undefined;
        var count: i32 = 0;
        if (egl.eglChooseConfig(display, &attribs, &configs, configs.len, &count) == 0 or count == 0)
            return why.fail(.library, "EGL has no 8-bit RGBA config with OpenGL ES 3", .{});
        // The first is the best match, but may have more than 8 bits of alpha or colour (10-bit).
        var config = configs[0];
        for (configs[0..@intCast(count)]) |c| {
            var r: i32 = 0;
            var a: i32 = 0;
            _ = egl.eglGetConfigAttrib(display, c, RED_SIZE, &r);
            _ = egl.eglGetConfigAttrib(display, c, ALPHA_SIZE, &a);
            if (r == 8 and a == 8) {
                config = c;
                break;
            }
        }
        var depth: i32 = 0;
        var stencil: i32 = 0;
        var samples: i32 = 0;
        _ = egl.eglGetConfigAttrib(display, config, DEPTH_SIZE, &depth);
        _ = egl.eglGetConfigAttrib(display, config, STENCIL_SIZE, &stencil);
        _ = egl.eglGetConfigAttrib(display, config, SAMPLES, &samples);
        log.eventf("egl.config", "depth={d} stencil={d} samples={d}", .{ depth, stencil, samples });
        const context_attribs = [_]i32{ CONTEXT_MAJOR_VERSION, 3, NONE };
        const context = egl.eglCreateContext(display, config, null, &context_attribs) orelse
            return why.fail(.library, "EGL can't make an OpenGL ES 3 context (0x{x})", .{egl.eglGetError()});
        if (!window) {
            if (egl.eglMakeCurrent(display, null, null, context) == 0)
                return why.fail(.library, "EGL can't draw without a surface (0x{x})", .{egl.eglGetError()});
        }
        return .{ .egl = egl, .display = display, .config = config, .context = context };
    }

    pub fn deinit(self: *Gpu) void {
        _ = self.egl.eglMakeCurrent(self.display, null, null, null);
        _ = self.egl.eglDestroyContext(self.display, self.context);
        _ = self.egl.eglTerminate(self.display);
    }

    /// A surface for a `wl_egl_window`.
    pub fn windowSurface(self: *Gpu, native: *anyopaque) why.Error!Surface {
        const s = self.egl.eglCreatePlatformWindowSurface(self.display, self.config, native, null) orelse
            return why.fail(.library, "EGL can't draw into the window (0x{x})", .{self.egl.eglGetError()});
        if (self.egl.eglMakeCurrent(self.display, s, s, self.context) == 0)
            return why.fail(.library, "EGL can't use the window (0x{x})", .{self.egl.eglGetError()});
        // Frames are paced by the compositor's frame callbacks, never by blocking in swap.
        _ = self.egl.eglSwapInterval(self.display, 0);
        return s;
    }

    pub fn swap(self: *Gpu, s: Surface) bool {
        return self.egl.eglSwapBuffers(self.display, s) != 0;
    }

    pub fn procAddress(self: *const Gpu, name: [*:0]const u8) ?*anyopaque {
        return self.egl.eglGetProcAddress(name);
    }
};
