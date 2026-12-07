//! The OpenGL ES 3 calls tape makes, loaded from libGLESv2 at run time.

const load = @import("load.zig");

pub const Enum = c_uint;
pub const Uint = c_uint;
pub const Int = c_int;
pub const Sizei = c_int;
pub const Float = f32;

pub const TRIANGLES: Enum = 0x0004;
pub const TRIANGLE_STRIP: Enum = 0x0005;
pub const BLEND: Enum = 0x0BE2;
pub const SCISSOR_TEST: Enum = 0x0C11;
pub const ONE: Enum = 1;
pub const ONE_MINUS_SRC_ALPHA: Enum = 0x0303;
pub const FUNC_ADD: Enum = 0x8006;
pub const COLOR_BUFFER_BIT: Uint = 0x4000;
pub const ARRAY_BUFFER: Enum = 0x8892;
pub const STREAM_DRAW: Enum = 0x88E0;
pub const STATIC_DRAW: Enum = 0x88E4;
pub const FLOAT: Enum = 0x1406;
pub const UNSIGNED_BYTE: Enum = 0x1401;
pub const TEXTURE_2D: Enum = 0x0DE1;
pub const TEXTURE0: Enum = 0x84C0;
pub const TEXTURE_MIN_FILTER: Enum = 0x2801;
pub const TEXTURE_MAG_FILTER: Enum = 0x2800;
pub const TEXTURE_WRAP_S: Enum = 0x2802;
pub const TEXTURE_WRAP_T: Enum = 0x2803;
pub const LINEAR: Int = 0x2601;
pub const LINEAR_MIPMAP_LINEAR: Int = 0x2703;
pub const CLAMP_TO_EDGE: Int = 0x812F;
pub const RGBA: Enum = 0x1908;
pub const RGBA8: Enum = 0x8058;
pub const R8: Enum = 0x8229;
pub const RED: Enum = 0x1903;
pub const UNPACK_ALIGNMENT: Enum = 0x0CF5;
pub const PACK_ALIGNMENT: Enum = 0x0D05;
pub const UNPACK_ROW_LENGTH: Enum = 0x0CF2;
pub const VERTEX_SHADER: Enum = 0x8B31;
pub const FRAGMENT_SHADER: Enum = 0x8B30;
pub const COMPILE_STATUS: Enum = 0x8B81;
pub const LINK_STATUS: Enum = 0x8B82;
pub const FRAMEBUFFER: Enum = 0x8D40;
pub const COLOR_ATTACHMENT0: Enum = 0x8CE0;
pub const FRAMEBUFFER_COMPLETE: Enum = 0x8CD5;
pub const RENDERBUFFER: Enum = 0x8D41;
pub const MAX_TEXTURE_SIZE: Enum = 0x0D33;
pub const VENDOR: Enum = 0x1F00;
pub const RENDERER: Enum = 0x1F01;
pub const VERSION: Enum = 0x1F02;
pub const PROGRAM_BINARY_LENGTH: Enum = 0x8741;
pub const PROGRAM_BINARY_RETRIEVABLE_HINT: Enum = 0x8257;

pub const Api = struct {
    glCreateShader: *const fn (kind: Enum) callconv(.c) Uint,
    glShaderSource: *const fn (shader: Uint, count: Sizei, strings: [*]const [*:0]const u8, lengths: ?[*]const Int) callconv(.c) void,
    glCompileShader: *const fn (shader: Uint) callconv(.c) void,
    glGetShaderiv: *const fn (shader: Uint, name: Enum, out: *Int) callconv(.c) void,
    glGetShaderInfoLog: *const fn (shader: Uint, size: Sizei, len: ?*Sizei, log: [*]u8) callconv(.c) void,
    glDeleteShader: *const fn (shader: Uint) callconv(.c) void,
    glCreateProgram: *const fn () callconv(.c) Uint,
    glAttachShader: *const fn (program: Uint, shader: Uint) callconv(.c) void,
    glBindAttribLocation: *const fn (program: Uint, index: Uint, name: [*:0]const u8) callconv(.c) void,
    glLinkProgram: *const fn (program: Uint) callconv(.c) void,
    glReleaseShaderCompiler: *const fn () callconv(.c) void,
    glDeleteProgram: *const fn (program: Uint) callconv(.c) void,
    glProgramParameteri: *const fn (program: Uint, name: Enum, value: Int) callconv(.c) void,
    glGetProgramBinary: *const fn (program: Uint, size: Sizei, len: ?*Sizei, format: *Enum, out: *anyopaque) callconv(.c) void,
    glProgramBinary: *const fn (program: Uint, format: Enum, binary: *const anyopaque, len: Sizei) callconv(.c) void,
    glGetString: *const fn (name: Enum) callconv(.c) ?[*:0]const u8,
    glGetProgramiv: *const fn (program: Uint, name: Enum, out: *Int) callconv(.c) void,
    glGetProgramInfoLog: *const fn (program: Uint, size: Sizei, len: ?*Sizei, log: [*]u8) callconv(.c) void,
    glUseProgram: *const fn (program: Uint) callconv(.c) void,
    glGetUniformLocation: *const fn (program: Uint, name: [*:0]const u8) callconv(.c) Int,
    glUniform1i: *const fn (loc: Int, v: Int) callconv(.c) void,
    glUniform1f: *const fn (loc: Int, v: Float) callconv(.c) void,
    glUniform2f: *const fn (loc: Int, a: Float, b: Float) callconv(.c) void,
    glUniform4f: *const fn (loc: Int, a: Float, b: Float, c: Float, d: Float) callconv(.c) void,
    glGenBuffers: *const fn (n: Sizei, out: [*]Uint) callconv(.c) void,
    glDeleteBuffers: *const fn (n: Sizei, ids: [*]const Uint) callconv(.c) void,
    glBindBuffer: *const fn (target: Enum, id: Uint) callconv(.c) void,
    glBufferData: *const fn (target: Enum, size: isize, data: ?*const anyopaque, usage: Enum) callconv(.c) void,
    glBufferSubData: *const fn (target: Enum, offset: isize, size: isize, data: *const anyopaque) callconv(.c) void,
    glGenVertexArrays: *const fn (n: Sizei, out: [*]Uint) callconv(.c) void,
    glBindVertexArray: *const fn (id: Uint) callconv(.c) void,
    glEnableVertexAttribArray: *const fn (index: Uint) callconv(.c) void,
    glVertexAttribPointer: *const fn (index: Uint, size: Int, kind: Enum, normalized: u8, stride: Sizei, offset: ?*const anyopaque) callconv(.c) void,
    glVertexAttribDivisor: *const fn (index: Uint, divisor: Uint) callconv(.c) void,
    glDrawArraysInstanced: *const fn (mode: Enum, first: Int, count: Sizei, instances: Sizei) callconv(.c) void,
    glDrawArrays: *const fn (mode: Enum, first: Int, count: Sizei) callconv(.c) void,
    glGenTextures: *const fn (n: Sizei, out: [*]Uint) callconv(.c) void,
    glDeleteTextures: *const fn (n: Sizei, ids: [*]const Uint) callconv(.c) void,
    glBindTexture: *const fn (target: Enum, id: Uint) callconv(.c) void,
    glActiveTexture: *const fn (unit: Enum) callconv(.c) void,
    glTexImage2D: *const fn (target: Enum, level: Int, internal: Int, w: Sizei, h: Sizei, border: Int, format: Enum, kind: Enum, data: ?*const anyopaque) callconv(.c) void,
    glTexSubImage2D: *const fn (target: Enum, level: Int, x: Int, y: Int, w: Sizei, h: Sizei, format: Enum, kind: Enum, data: *const anyopaque) callconv(.c) void,
    glTexParameteri: *const fn (target: Enum, name: Enum, value: Int) callconv(.c) void,
    glGenerateMipmap: *const fn (target: Enum) callconv(.c) void,
    glPixelStorei: *const fn (name: Enum, value: Int) callconv(.c) void,
    glViewport: *const fn (x: Int, y: Int, w: Sizei, h: Sizei) callconv(.c) void,
    glScissor: *const fn (x: Int, y: Int, w: Sizei, h: Sizei) callconv(.c) void,
    glClearColor: *const fn (r: Float, g: Float, b: Float, a: Float) callconv(.c) void,
    glClear: *const fn (mask: Uint) callconv(.c) void,
    glEnable: *const fn (cap: Enum) callconv(.c) void,
    glDisable: *const fn (cap: Enum) callconv(.c) void,
    glBlendFunc: *const fn (src: Enum, dst: Enum) callconv(.c) void,
    glBlendEquation: *const fn (mode: Enum) callconv(.c) void,
    glColorMask: *const fn (r: u8, g: u8, b: u8, a: u8) callconv(.c) void,
    glBindSampler: *const fn (unit: Uint, sampler: Uint) callconv(.c) void,
    glDeleteVertexArrays: *const fn (n: Sizei, ids: [*]const Uint) callconv(.c) void,
    glGetError: *const fn () callconv(.c) Enum,
    glGetIntegerv: *const fn (name: Enum, out: *Int) callconv(.c) void,
    glReadPixels: *const fn (x: Int, y: Int, w: Sizei, h: Sizei, format: Enum, kind: Enum, out: *anyopaque) callconv(.c) void,
    glFinish: *const fn () callconv(.c) void,
    glFlush: *const fn () callconv(.c) void,
    glGenFramebuffers: *const fn (n: Sizei, out: [*]Uint) callconv(.c) void,
    glDeleteFramebuffers: *const fn (n: Sizei, ids: [*]const Uint) callconv(.c) void,
    glBindFramebuffer: *const fn (target: Enum, id: Uint) callconv(.c) void,
    glFramebufferTexture2D: *const fn (target: Enum, attachment: Enum, textarget: Enum, texture: Uint, level: Int) callconv(.c) void,
    glCheckFramebufferStatus: *const fn (target: Enum) callconv(.c) Enum,
};

pub const Lib = load.Library(Api, "libGLESv2.so.2");
