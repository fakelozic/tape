//! Drawing with OpenGL ES 3: every shape is one instance of a quad, drawn by one shader that
//! knows a few kinds: rounded boxes (squircle or round corners, with an optional border), soft
//! shadows, images clipped to a rounded box, and alpha masks (glyphs and icons) in a colour.
//!
//! Callers give logical pixels; the painter multiplies by the scale. Instances are drawn in the
//! order they were added, in as few draw calls as the textures allow.

const std = @import("std");
const gl = @import("gl.zig");
const why = @import("../why.zig");
const Use = @import("atlas.zig").Use;
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const private_file = @import("zui").os.private_file;

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub fn hex(h: u24) Color {
        return .{
            .r = @as(f32, @floatFromInt(h >> 16)) / 255.0,
            .g = @as(f32, @floatFromInt((h >> 8) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt(h & 0xff)) / 255.0,
        };
    }

    pub fn rgba(h: u24, a: f32) Color {
        var c = hex(h);
        c.a = a;
        return c;
    }

    pub fn white(a: f32) Color {
        return .{ .r = 1, .g = 1, .b = 1, .a = a };
    }

    pub fn alpha(c: Color, k: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * k };
    }

    /// Straight from `a` to `b`.
    pub fn mix(a: Color, b: Color, t: f32) Color {
        return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t, .a = a.a + (b.a - a.a) * t };
    }

    /// `top` painted over `under` (source-over, straight alpha): one colour that looks like both.
    pub fn over(top: Color, under: Color) Color {
        const a = top.a + under.a * (1 - top.a);
        if (a <= 0) return clear;
        const k = under.a * (1 - top.a);
        return .{
            .r = (top.r * top.a + under.r * k) / a,
            .g = (top.g * top.a + under.g * k) / a,
            .b = (top.b * top.a + under.b * k) / a,
            .a = a,
        };
    }

    fn premultiplied(c: Color) [4]f32 {
        return .{ c.r * c.a, c.g * c.a, c.b * c.a, c.a };
    }
};

pub const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }

    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }

    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }
};

/// How a corner curves: Apple's continuous squircle (a superellipse, as CSS `corner-shape:
/// squircle`), a circle's arc (for things that are circles), or the window's own corner
/// (`window_exponent`).
pub const Corner = enum { squircle, round, window };

/// The squircle's superellipse exponent: |x|^n + |y|^n = r^n in each corner. Any n above 2
/// meets the straight sides with zero curvature (G2); higher is tighter. The fragment shader's
/// `box` builds m^5 by multiplying.
pub const squircle_exponent: f32 = 5;
comptime {
    std.debug.assert(squircle_exponent == 5); // `box` in fragment_source multiplies out m^5
}

/// The window's corner while it floats: the house corner, radius 10 at exponent 2^1.25 (CSS
/// `superellipse(1.25)`), the same as Folio's, tally's, buzz's and glance's, so the person's
/// windows look alike. Rounder than the squircle, and still above 2, so the curve meets the sides
/// without a jump in curvature (G2). It leaves the square corner by 2.53 px at 45°.
/// What sits near the corners (the player's panel and pills, the list's capsules) is tape's own
/// and isn't fitted to this curve: the gap between it and the window's edge is wider at 45° than
/// along the sides, and that's accepted. The test in player.zig checks that the curve never comes
/// nearer the panel or the "List" pill than the sides do. The window's blur and opaque regions
/// (`window.Drawn`, which mirrors `box` below), its resize corners, its
/// shadow and the video's clip all use these two numbers.
pub const window_radius: f32 = 10;
pub const window_exponent: f32 = 2.3784142;
comptime {
    // `box` in fragment_source takes the general power for any exponent between its two exact
    // cases (2: a circle's arc, 5: the squircle).
    std.debug.assert(window_exponent > 2.001 and window_exponent < 4.999);
}

const Kind = enum(u8) { shape = 0, shadow = 1, image = 2, mask = 3, blur = 4 };

/// One quad, as the shader reads it. Everything in physical pixels.
const Instance = extern struct {
    rect: [4]f32,
    clip: [4]f32,
    color: [4]f32,
    border: [4]f32,
    uv: [4]f32,
    /// radius, kind, border width (or shadow softness), corner exponent.
    params: [4]f32,
};

const Batch = struct { texture: gl.Uint, start: usize, count: usize };

const vertex_source =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec4 a_rect;
    \\layout(location = 1) in vec4 a_clip;
    \\layout(location = 2) in vec4 a_color;
    \\layout(location = 3) in vec4 a_border;
    \\layout(location = 4) in vec4 a_uv;
    \\layout(location = 5) in vec4 a_params;
    \\uniform vec2 u_size;
    \\out vec2 v_local;
    \\out vec2 v_uv;
    \\out vec2 v_pos;
    \\flat out vec4 v_clip;
    \\flat out vec4 v_color;
    \\flat out vec4 v_border;
    \\flat out vec4 v_params;
    \\flat out vec2 v_half;
    \\void main() {
    \\    vec2 corner = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));
    \\    // Room around the box for its soft edge: a pixel, or the shadow's spread.
    \\    float pad = a_params.y == 1.0 ? a_params.z * 2.0 + 1.0 : 1.0;
    \\    vec2 pos = a_rect.xy - pad + corner * (a_rect.zw + 2.0 * pad);
    \\    v_half = a_rect.zw * 0.5;
    \\    v_local = pos - (a_rect.xy + v_half);
    \\    vec2 t = (pos - a_rect.xy) / max(a_rect.zw, vec2(1e-3));
    \\    v_uv = mix(a_uv.xy, a_uv.zw, t);
    \\    v_pos = pos;
    \\    v_clip = a_clip;
    \\    v_color = a_color;
    \\    v_border = a_border;
    \\    v_params = a_params;
    \\    gl_Position = vec4(pos / u_size * vec2(2.0, -2.0) + vec2(-1.0, 1.0), 0.0, 1.0);
    \\}
;

const fragment_source =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_local;
    \\in vec2 v_uv;
    \\in vec2 v_pos;
    \\flat in vec4 v_clip;
    \\flat in vec4 v_color;
    \\flat in vec4 v_border;
    \\flat in vec4 v_params;
    \\flat in vec2 v_half;
    \\uniform sampler2D u_tex;
    \\out vec4 frag;
    \\// Distance to the edge of a box with corners of radius r: round (e = 2), squircle (e = 5),
    \\// or the window's corner (any e between). window.zig's `Drawn.coverage` copies this and the
    \\// anti-aliasing below for the blur region: change them together.
    \\float box(vec2 p, vec2 b, float r, float e) {
    \\    // Never 0: n * r below must still give the distance outside a square corner (0 there
    \\    // half-painted a pixel all round square boxes).
    \\    r = max(min(r, min(b.x, b.y)), 1e-3);
    \\    vec2 q = abs(p) - b + r;
    \\    // Away from the corners, in from both sides by at least the radius, m below is (0, 0),
    \\    // so its norm is 0 whatever e is: the same value without a pow. That is most of a big
    \\    // box's pixels, and every pixel inside a square one (radius 0: a maximized window and
    \\    // its video, which fill the surface, so none of their pixels needs a pow).
    \\    if (q.x <= 0.0 && q.y <= 0.0) return min(max(q.x, q.y), 0.0) - r;
    \\    vec2 m = max(q, 0.0) / r;
    \\    // The e-norm of m. m >= 0, so pow is defined (a 0 base only with a positive exponent).
    \\    float n;
    \\    if (e < 2.001) {
    \\        n = length(m);
    \\    } else if (e > 4.999) {
    \\        // The squircle's 5-norm: the powers by multiplying, so one pow call, not three
    \\        // (each is an exp and a log).
    \\        vec2 m2 = m * m;
    \\        vec2 m5 = m2 * m2 * m;
    \\        n = pow(m5.x + m5.y, 0.2);
    \\    } else {
    \\        n = pow(pow(m.x, e) + pow(m.y, e), 1.0 / e);
    \\    }
    \\    return n * r + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\void main() {
    \\    if (v_pos.x < v_clip.x || v_pos.y < v_clip.y || v_pos.x >= v_clip.z || v_pos.y >= v_clip.w) discard;
    \\    float kind = v_params.y;
    \\    if (kind == 3.0) {
    \\        frag = v_color * texture(u_tex, v_uv).r;
    \\        return;
    \\    }
    \\    float d = box(v_local, v_half, v_params.x, v_params.w);
    \\    if (kind == 1.0) {
    \\        float s = max(v_params.z, 0.5);
    \\        frag = v_color * (1.0 - smoothstep(-s, s, d));
    \\        return;
    \\    }
    \\    float aa = max(fwidth(d), 1e-3);
    \\    float inside = clamp(0.5 - d / aa, 0.0, 1.0);
    \\    if (kind == 2.0) {
    \\        vec4 t = texture(u_tex, v_uv);
    \\        // An opaque picture (the video): alpha 1, so what isn't covered (premultiplied, it
    \\        // is black) never lets the desktop through.
    \\        if (v_params.z > 0.5) t.a = 1.0;
    \\        frag = t * v_color.a * inside;
    \\        return;
    \\    }
    \\    if (kind == 4.0) {
    \\        // Frosted glass: a 5x5 box of samples from a small mipmap level, so the blur is
    \\        // strong and even; then a little more colour, like backdrop-filter's saturate().
    \\        float lod = v_params.z;
    \\        vec2 step = exp2(lod) / vec2(textureSize(u_tex, 0));
    \\        vec3 c = vec3(0.0);
    \\        for (int i = -2; i <= 2; i++)
    \\            for (int j = -2; j <= 2; j++)
    \\                c += textureLod(u_tex, v_uv + vec2(float(i), float(j)) * step, lod).rgb;
    \\        c /= 25.0;
    \\        float grey = dot(c, vec3(0.2126, 0.7152, 0.0722));
    \\        c = max(mix(vec3(grey), c, 1.25), 0.0);
    \\        frag = vec4(c, 1.0) * v_color.a * inside;
    \\        return;
    \\    }
    \\    float bw = v_params.z;
    \\    if (bw > 0.0) {
    \\        float inner = clamp(0.5 - (d + bw) / aa, 0.0, 1.0);
    \\        frag = (v_color * inner + v_border * (1.0 - inner)) * inside;
    \\    } else {
    \\        frag = v_color * inside;
    \\    }
    \\}
;

pub const Renderer = struct {
    api: *const gl.Api,
    program: gl.Uint,
    vao: gl.Uint,
    vbo: gl.Uint,
    vbo_bytes: usize = 0,
    u_size: gl.Int,
    u_tex: gl.Int,
    /// A 1×1 white texture, bound when a batch needs none.
    blank: gl.Uint,

    /// `cache`: a file to keep the drawing program in, compiled, for the next start. NVIDIA's
    /// shader compiler takes ~33 MB once woken, and keeps them; a program loaded whole never
    /// wakes it.
    pub fn init(cache: ?[]const u8) why.Error!Renderer {
        const api = try gl.Lib.get();
        const key = programKey(api);
        const program = if (cache) |c| loadProgram(api, c, key) orelse try buildProgram(api, c, key) else try buildProgram(api, null, key);
        var r: Renderer = .{
            .api = api,
            .program = program,
            .vao = 0,
            .vbo = 0,
            .u_size = api.glGetUniformLocation(program, "u_size"),
            .u_tex = api.glGetUniformLocation(program, "u_tex"),
            .blank = 0,
        };
        api.glGenVertexArrays(1, @ptrCast(&r.vao));
        api.glGenBuffers(1, @ptrCast(&r.vbo));
        api.glBindVertexArray(r.vao);
        api.glBindBuffer(gl.ARRAY_BUFFER, r.vbo);
        for (0..6) |i| {
            const index: gl.Uint = @intCast(i);
            api.glEnableVertexAttribArray(index);
            api.glVertexAttribPointer(index, 4, gl.FLOAT, 0, @sizeOf(Instance), @ptrFromInt(i * 16));
            api.glVertexAttribDivisor(index, 1);
        }
        api.glBindVertexArray(0);
        r.blank = r.texture(1, 1, .rgba, &[_]u8{ 255, 255, 255, 255 });
        return r;
    }

    const cache_magic = "tape-glp";
    const cache_most = 4 << 20;

    /// What a kept program must have been made from: these shaders, by this driver.
    fn programKey(api: *const gl.Api) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(vertex_source);
        h.update(fragment_source);
        for ([_]gl.Enum{ gl.VENDOR, gl.RENDERER, gl.VERSION }) |name| {
            if (api.glGetString(name)) |s| h.update(std.mem.span(s));
            h.update("\x00");
        }
        return h.final();
    }

    /// The program kept in `path`, if it was made from these shaders by this driver and the
    /// driver takes it.
    fn loadProgram(api: *const gl.Api, path: []const u8, key: u64) ?gl.Uint {
        const p = sys.Path.from(path) catch return null;
        const buf = std.heap.page_allocator.alloc(u8, cache_most) catch return null;
        defer std.heap.page_allocator.free(buf);
        const data = private_file.read(p.z(), buf) catch return null;
        if (data.len <= 20 or !std.mem.eql(u8, data[0..8], cache_magic)) return null;
        if (std.mem.readInt(u64, data[8..16], .little) != key) return null;
        const format = std.mem.readInt(u32, data[16..20], .little);
        const program = api.glCreateProgram();
        api.glProgramBinary(program, format, data[20..].ptr, @intCast(data.len - 20));
        var ok: gl.Int = 0;
        api.glGetProgramiv(program, gl.LINK_STATUS, &ok);
        if (ok == 0) {
            api.glDeleteProgram(program);
            log.note("gfx.program", "the kept program was refused; compiling");
            return null;
        }
        return program;
    }

    /// Compiles and links the program, and keeps it in `cache` for the next start.
    fn buildProgram(api: *const gl.Api, cache: ?[]const u8, key: u64) why.Error!gl.Uint {
        const vs = try compile(api, gl.VERTEX_SHADER, vertex_source);
        const fs = try compile(api, gl.FRAGMENT_SHADER, fragment_source);
        const program = api.glCreateProgram();
        api.glAttachShader(program, vs);
        api.glAttachShader(program, fs);
        if (cache != null) api.glProgramParameteri(program, gl.PROGRAM_BINARY_RETRIEVABLE_HINT, 1);
        api.glLinkProgram(program);
        api.glDeleteShader(vs);
        api.glDeleteShader(fs);
        var ok: gl.Int = 0;
        api.glGetProgramiv(program, gl.LINK_STATUS, &ok);
        if (ok == 0) {
            var words: [1024]u8 = undefined;
            var len: gl.Sizei = 0;
            api.glGetProgramInfoLog(program, words.len, &len, &words);
            return why.fail(.library, "the drawing program didn't link: {s}", .{words[0..@intCast(len)]});
        }
        if (cache) |c| keepProgram(api, program, c, key);
        // The only program: the driver may free its shader compiler now.
        api.glReleaseShaderCompiler();
        return program;
    }

    fn keepProgram(api: *const gl.Api, program: gl.Uint, path: []const u8, key: u64) void {
        var size: gl.Int = 0;
        api.glGetProgramiv(program, gl.PROGRAM_BINARY_LENGTH, &size);
        if (size <= 0 or size > cache_most - 20) return;
        const buf = std.heap.page_allocator.alloc(u8, 20 + @as(usize, @intCast(size))) catch return;
        defer std.heap.page_allocator.free(buf);
        var got: gl.Sizei = 0;
        var format: gl.Enum = 0;
        api.glGetProgramBinary(program, size, &got, &format, buf[20..].ptr);
        if (got <= 0) return;
        @memcpy(buf[0..8], cache_magic);
        std.mem.writeInt(u64, buf[8..16], key, .little);
        std.mem.writeInt(u32, buf[16..20], format, .little);
        const p = sys.Path.from(path) catch return;
        if (p.parent()) |folder| sys.makePath(folder, 0o700) catch return;
        private_file.replace(path, buf[0 .. 20 + @as(usize, @intCast(got))]) catch |err| {
            log.notef("gfx.program", "can't keep the program: {s}", .{sys.describe(err)});
            return;
        };
        log.eventf("gfx.program", "kept, {d} bytes", .{got});
    }

    fn compile(api: *const gl.Api, kind: gl.Enum, source: [:0]const u8) why.Error!gl.Uint {
        const shader = api.glCreateShader(kind);
        const sources = [_][*:0]const u8{source.ptr};
        api.glShaderSource(shader, 1, &sources, null);
        api.glCompileShader(shader);
        var ok: gl.Int = 0;
        api.glGetShaderiv(shader, gl.COMPILE_STATUS, &ok);
        if (ok == 0) {
            var words: [1024]u8 = undefined;
            var len: gl.Sizei = 0;
            api.glGetShaderInfoLog(shader, words.len, &len, &words);
            return why.fail(.library, "a shader didn't compile: {s}", .{words[0..@intCast(len)]});
        }
        return shader;
    }

    /// Gives back the GL objects (the context must be current).
    pub fn deinit(self: *Renderer) void {
        const api = self.api;
        api.glDeleteTextures(1, @ptrCast(&self.blank));
        api.glDeleteBuffers(1, @ptrCast(&self.vbo));
        api.glDeleteVertexArrays(1, @ptrCast(&self.vao));
        api.glDeleteProgram(self.program);
        self.* = undefined;
    }

    pub const Format = enum { rgba, alpha };

    /// A texture with linear filtering, from tightly packed rows (or empty, if `pixels` is null).
    pub fn texture(self: *const Renderer, w: u32, h: u32, format: Format, pixels: ?[]const u8) gl.Uint {
        const id = self.textureName();
        self.store(id, w, h, format, pixels);
        return id;
    }

    /// A texture with linear filtering and no pixels yet (`store` gives it some): a name to
    /// draw with before there is anything in it.
    pub fn textureName(self: *const Renderer) gl.Uint {
        const api = self.api;
        var id: gl.Uint = 0;
        api.glGenTextures(1, @ptrCast(&id));
        api.glBindTexture(gl.TEXTURE_2D, id);
        api.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        api.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        api.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        api.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        return id;
    }

    /// Gives texture `id` its size and pixels, from tightly packed rows (or empty, if null).
    pub fn store(self: *const Renderer, id: gl.Uint, w: u32, h: u32, format: Format, pixels: ?[]const u8) void {
        const api = self.api;
        api.glBindTexture(gl.TEXTURE_2D, id);
        api.glPixelStorei(gl.UNPACK_ALIGNMENT, 1);
        const internal: gl.Enum = if (format == .rgba) gl.RGBA8 else gl.R8;
        const fmt: gl.Enum = if (format == .rgba) gl.RGBA else gl.RED;
        api.glTexImage2D(gl.TEXTURE_2D, 0, @intCast(internal), @intCast(w), @intCast(h), 0, fmt, gl.UNSIGNED_BYTE, if (pixels) |px| px.ptr else null);
    }

    pub fn update(self: *const Renderer, id: gl.Uint, x: u32, y: u32, w: u32, h: u32, format: Format, pixels: []const u8) void {
        const api = self.api;
        api.glBindTexture(gl.TEXTURE_2D, id);
        api.glPixelStorei(gl.UNPACK_ALIGNMENT, 1);
        const fmt: gl.Enum = if (format == .rgba) gl.RGBA else gl.RED;
        api.glTexSubImage2D(gl.TEXTURE_2D, 0, @intCast(x), @intCast(y), @intCast(w), @intCast(h), fmt, gl.UNSIGNED_BYTE, pixels.ptr);
    }

    pub fn deleteTexture(self: *const Renderer, id: gl.Uint) void {
        self.api.glDeleteTextures(1, @ptrCast(&id));
    }

    /// Draws what `painter` collected into the bound framebuffer of `w`×`h` pixels, after clearing
    /// it to `background`.
    pub fn draw(self: *Renderer, painter: *const Painter, w: u32, h: u32, background: Color) void {
        const api = self.api;
        api.glViewport(0, 0, @intCast(w), @intCast(h));
        // State libmpv (or a driver) may have left behind, set to what this draw counts on:
        // before the clear too, which a mask or scissor would cut.
        api.glDisable(gl.SCISSOR_TEST);
        api.glColorMask(1, 1, 1, 1);
        const bg = background.premultiplied();
        api.glClearColor(bg[0], bg[1], bg[2], bg[3]);
        api.glClear(gl.COLOR_BUFFER_BIT);
        if (painter.instances.items.len == 0) return;
        api.glEnable(gl.BLEND);
        api.glBlendEquation(gl.FUNC_ADD);
        api.glBlendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
        api.glBindSampler(0, 0);
        api.glUseProgram(self.program);
        api.glUniform2f(self.u_size, @floatFromInt(w), @floatFromInt(h));
        api.glUniform1i(self.u_tex, 0);
        api.glActiveTexture(gl.TEXTURE0);
        api.glBindVertexArray(self.vao);
        api.glBindBuffer(gl.ARRAY_BUFFER, self.vbo);
        const bytes = painter.instances.items.len * @sizeOf(Instance);
        if (bytes > self.vbo_bytes) {
            self.vbo_bytes = std.math.ceilPowerOfTwoAssert(usize, bytes);
            api.glBufferData(gl.ARRAY_BUFFER, @intCast(self.vbo_bytes), null, gl.STREAM_DRAW);
        }
        api.glBufferSubData(gl.ARRAY_BUFFER, 0, @intCast(bytes), painter.instances.items.ptr);
        for (painter.batches.items) |b| {
            api.glBindTexture(gl.TEXTURE_2D, if (b.texture != 0) b.texture else self.blank);
            // Instances start at b.start: point the attributes there.
            for (0..6) |i| api.glVertexAttribPointer(@intCast(i), 4, gl.FLOAT, 0, @sizeOf(Instance), @ptrFromInt(b.start * @sizeOf(Instance) + i * 16));
            api.glDrawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, @intCast(b.count));
        }
        api.glBindVertexArray(0);
    }
};

/// Collects one frame's shapes.
pub const Painter = struct {
    gpa: std.mem.Allocator,
    instances: std.ArrayList(Instance) = .empty,
    batches: std.ArrayList(Batch) = .empty,
    /// What the frame shows from the atlases.
    uses: std.ArrayList(Use) = .empty,
    scale: f32 = 1,
    /// In physical pixels.
    clip: [4]f32 = .{ 0, 0, 1e9, 1e9 },
    clips: [16][4]f32 = undefined,
    depth: usize = 0,
    /// Everything drawn is multiplied by this (a dimmed row, a fading panel).
    opacity: f32 = 1,
    /// Where logical (0, 0) is, in logical pixels: the window inside its shadow margin.
    dx: f32 = 0,
    dy: f32 = 0,

    pub fn reset(self: *Painter, scale: f32) void {
        self.instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.uses.clearRetainingCapacity();
        self.dx = 0;
        self.dy = 0;
        self.scale = scale;
        self.clip = .{ 0, 0, 1e9, 1e9 };
        self.depth = 0;
        self.opacity = 1;
    }

    pub fn deinit(self: *Painter) void {
        self.instances.deinit(self.gpa);
        self.batches.deinit(self.gpa);
        self.uses.deinit(self.gpa);
    }

    /// Only draws inside `r` (logical pixels) until `popClip`. Nested clips intersect.
    pub fn pushClip(self: *Painter, r: Rect) void {
        if (self.depth < self.clips.len) self.clips[self.depth] = self.clip;
        self.depth += 1;
        const s = self.scale;
        const x = r.x + self.dx;
        const y = r.y + self.dy;
        self.clip = .{
            @max(self.clip[0], @round(x * s)),
            @max(self.clip[1], @round(y * s)),
            @min(self.clip[2], @round((x + r.w) * s)),
            @min(self.clip[3], @round((y + r.h) * s)),
        };
    }

    pub fn popClip(self: *Painter) void {
        self.depth -= 1;
        if (self.depth < self.clips.len) self.clip = self.clips[self.depth];
    }

    /// The clip in logical pixels, for skipping what can't show.
    pub fn visible(self: *const Painter, r: Rect) bool {
        const s = self.scale;
        const x = r.x + self.dx;
        const y = r.y + self.dy;
        return x * s < self.clip[2] and y * s < self.clip[3] and (x + r.w) * s > self.clip[0] and (y + r.h) * s > self.clip[1];
    }

    /// A logical point in physical pixels.
    pub fn toPhys(self: *const Painter, x: f32, y: f32) [2]f32 {
        return .{ (x + self.dx) * self.scale, (y + self.dy) * self.scale };
    }

    /// A shape from an atlas, still to be given its place (`place`) or left out (`leaveOut`).
    /// Null without the memory for it: then there is no shape either.
    pub fn use(self: *Painter, texture: gl.Uint, u: struct { at: [2]f32, picture: @FieldType(Use, "picture"), color: bool }, color: Color) ?Use {
        self.uses.ensureUnusedCapacity(self.gpa, 1) catch return null;
        const n = self.instances.items.len;
        if (u.color) {
            self.imagePhysical(texture, 0, 0, 0, 0, @splat(0), color.a);
        } else self.mask(texture, 0, 0, 0, 0, @splat(0), color);
        if (self.instances.items.len == n) return null;
        const made: Use = .{ .instance = @intCast(n), .at = u.at, .picture = u.picture, .color = u.color };
        self.uses.appendAssumeCapacity(made);
        self.leaveOut(made);
        return made;
    }

    /// Puts the shape of `u` where its picture goes (`x`, `y`, `w`, `h`, physical pixels).
    pub fn place(self: *Painter, u: Use, rect: [4]f32, uv: [4]f32) void {
        const inst = &self.instances.items[u.instance];
        inst.rect = rect;
        inst.uv = uv;
    }

    /// The shape of `u` shows nothing: it is far outside any window.
    pub fn leaveOut(self: *Painter, u: Use) void {
        self.place(u, .{ -1e6, -1e6, 0, 0 }, @splat(0));
    }

    fn add(self: *Painter, texture: gl.Uint, inst: Instance) void {
        // Shapes and shadows read no texture, so they can join any batch.
        const needs = texture != 0;
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            if (!needs or last.texture == texture or last.texture == 0) {
                // The instance first: out of memory, the batch must not count one it hasn't.
                self.instances.append(self.gpa, inst) catch return;
                if (needs) last.texture = texture;
                last.count += 1;
                return;
            }
        }
        self.batches.ensureUnusedCapacity(self.gpa, 1) catch return;
        self.instances.append(self.gpa, inst) catch return;
        self.batches.appendAssumeCapacity(.{ .texture = texture, .start = self.instances.items.len - 1, .count = 1 });
    }

    fn phys(self: *const Painter, r: Rect) [4]f32 {
        const s = self.scale;
        return .{ (r.x + self.dx) * s, (r.y + self.dy) * s, r.w * s, r.h * s };
    }

    /// As `phys`, with the edges on whole device pixels: a box at x = 10.5 would otherwise have
    /// soft, two-pixel edges (and a 1 px line would be a grey 2 px one). Never thinner than a pixel.
    fn snapped(self: *const Painter, r: Rect) [4]f32 {
        return snap(self.phys(r));
    }

    /// The superellipse exponent the shader draws `corner` with.
    pub fn exponent(corner: Corner) f32 {
        return switch (corner) {
            .squircle => squircle_exponent,
            .round => 2,
            .window => window_exponent,
        };
    }

    /// A filled box with rounded corners.
    pub fn box(self: *Painter, r: Rect, radius: f32, corner: Corner, fill: Color) void {
        self.boxBorder(r, radius, corner, fill, clear, 0);
    }

    /// A filled box with a border of `width` logical pixels inside its edge.
    pub fn boxBorder(self: *Painter, r: Rect, radius: f32, corner: Corner, fill: Color, border: Color, width: f32) void {
        if (r.w <= 0 or r.h <= 0) return;
        self.add(0, .{
            .rect = self.snapped(r),
            .clip = self.clip,
            .color = fill.alpha(self.opacity).premultiplied(),
            .border = border.alpha(self.opacity).premultiplied(),
            .uv = .{ 0, 0, 1, 1 },
            .params = .{ radius * self.scale, @backingInt(Kind.shape), width * self.scale, exponent(corner) },
        });
    }

    pub fn circle(self: *Painter, cx: f32, cy: f32, radius: f32, fill: Color) void {
        self.box(.{ .x = cx - radius, .y = cy - radius, .w = radius * 2, .h = radius * 2 }, radius, .round, fill);
    }

    pub fn circleBorder(self: *Painter, cx: f32, cy: f32, radius: f32, fill: Color, border: Color, width: f32) void {
        self.boxBorder(.{ .x = cx - radius, .y = cy - radius, .w = radius * 2, .h = radius * 2 }, radius, .round, fill, border, width);
    }

    /// A soft shadow under a box: `soft` is how far it fades, `dy` how far down it falls.
    pub fn shadow(self: *Painter, r: Rect, radius: f32, corner: Corner, soft: f32, dy: f32, color: Color) void {
        var moved = r;
        moved.y += dy;
        self.add(0, .{
            .rect = self.phys(moved),
            .clip = self.clip,
            .color = color.alpha(self.opacity).premultiplied(),
            .border = .{ 0, 0, 0, 0 },
            .uv = .{ 0, 0, 1, 1 },
            .params = .{ radius * self.scale, @backingInt(Kind.shadow), soft * self.scale, exponent(corner) },
        });
    }

    /// A premultiplied RGBA texture in a rounded box. `uv` picks the part of the texture.
    pub fn image(self: *Painter, texture: gl.Uint, r: Rect, radius: f32, uv: [4]f32, opacity: f32) void {
        self.add(texture, .{
            .rect = self.snapped(r),
            .clip = self.clip,
            .color = .{ 1, 1, 1, opacity * self.opacity },
            .border = .{ 0, 0, 0, 0 },
            .uv = uv,
            .params = .{ radius * self.scale, @backingInt(Kind.image), 0, squircle_exponent },
        });
    }

    /// `image`, whole and opaque: what the texture leaves uncovered (its alpha) shows black,
    /// never what is behind the window (the video, letterboxed or not).
    pub fn opaqueImage(self: *Painter, texture: gl.Uint, r: Rect, radius: f32, corner: Corner) void {
        self.add(texture, .{
            .rect = self.snapped(r),
            .clip = self.clip,
            .color = .{ 1, 1, 1, self.opacity },
            .border = .{ 0, 0, 0, 0 },
            .uv = .{ 0, 0, 1, 1 },
            .params = .{ radius * self.scale, @backingInt(Kind.image), 1, exponent(corner) },
        });
    }

    /// The part `uv` of `texture` (which has mipmaps), blurred, in `r`: frosted glass over video.
    pub fn blur(self: *Painter, texture: gl.Uint, r: Rect, radius: f32, corner: Corner, uv: [4]f32, lod: f32) void {
        self.add(texture, .{
            .rect = self.snapped(r),
            .clip = self.clip,
            .color = .{ 1, 1, 1, self.opacity },
            .border = .{ 0, 0, 0, 0 },
            .uv = uv,
            .params = .{ radius * self.scale, @backingInt(Kind.blur), lod, exponent(corner) },
        });
    }

    /// An image placed in physical pixels (a colour glyph).
    pub fn imagePhysical(self: *Painter, texture: gl.Uint, x: f32, y: f32, w: f32, h: f32, uv: [4]f32, opacity: f32) void {
        self.add(texture, .{
            .rect = .{ x, y, w, h },
            .clip = self.clip,
            .color = .{ 1, 1, 1, opacity * self.opacity },
            .border = .{ 0, 0, 0, 0 },
            .uv = uv,
            .params = .{ 0, @backingInt(Kind.image), 0, squircle_exponent },
        });
    }

    /// An alpha mask in `color`, placed in physical pixels (glyphs and icons are drawn at the
    /// size they will show, so they land on whole pixels).
    pub fn mask(self: *Painter, texture: gl.Uint, x: f32, y: f32, w: f32, h: f32, uv: [4]f32, color: Color) void {
        self.add(texture, .{
            .rect = .{ x, y, w, h },
            .clip = self.clip,
            .color = color.alpha(self.opacity).premultiplied(),
            .border = .{ 0, 0, 0, 0 },
            .uv = uv,
            .params = .{ 0, @backingInt(Kind.mask), 0, 4 },
        });
    }
};

/// Device-pixel box `r` (x, y, w, h) with its edges rounded to whole pixels, at least 1 wide.
pub fn snap(r: [4]f32) [4]f32 {
    const x0 = @round(r[0]);
    const y0 = @round(r[1]);
    const x1 = @max(@round(r[0] + r[2]), x0 + 1);
    const y1 = @max(@round(r[1] + r[3]), y0 + 1);
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

test "boxes land on whole pixels" {
    const t = std.testing;
    try t.expectEqual([4]f32{ 11, 4, 1, 22 }, snap(.{ 10.6, 4.2, 1, 22 }));
    try t.expectEqual([4]f32{ 0, 0, 37, 36 }, snap(.{ 0.4, 0, 36.5, 36 }));
    // A hairline stays visible.
    try t.expectEqual([4]f32{ 5, 5, 1, 1 }, snap(.{ 5.2, 5.2, 0.2, 0.2 }));
}

test "out of memory, a batch never counts a shape it lost" {
    const t = std.testing;
    for (0..12) |fail_at| {
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail_at, .resize_fail_index = fail_at });
        var p: Painter = .{ .gpa = failing.allocator() };
        defer p.deinit();
        for (0..40) |n| {
            p.box(.{ .x = @floatFromInt(n), .y = 0, .w = 4, .h = 4 }, 0, .round, Color.white(1));
            // A textured one now and then starts a batch of its own.
            if (n % 7 == 0) p.mask(@intCast(n + 1), 0, 0, 4, 4, .{ 0, 0, 1, 1 }, Color.white(1));
        }
        var counted: usize = 0;
        for (p.batches.items) |b| {
            try t.expect(b.start + b.count <= p.instances.items.len);
            counted += b.count;
        }
        try t.expectEqual(p.instances.items.len, counted);
    }
}
