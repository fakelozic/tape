//! `zig build` builds tape into zig-out/bin, `zig build test` runs every unit test.
//! Release: `-Doptimize=safe`. Links glibc: for `wcwidth` (how wide a title is in a terminal),
//! and later for libmpv.

const std = @import("std");

/// The Wayland protocols the window speaks, turned into libwayland tables at build time
/// (tools/wlgen.zig).
const protocols = [_][]const u8{
    "protocols/wayland.xml",
    "protocols/xdg-shell.xml",
    "protocols/viewporter.xml",
    "protocols/xdg-decoration-unstable-v1.xml",
    "protocols/fractional-scale-v1.xml",
    "protocols/cursor-shape-v1.xml",
    "protocols/xdg-activation-v1.xml",
    "protocols/ext-background-effect-v1.xml",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = optimize != .debug;
    const strip = b.option(bool, "strip", "Leave out symbols (default: in release builds)") orelse release;
    const version = b.option([]const u8, "version", "The version tape reports") orelse "0.1.0";
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const wlgen = b.addExecutable(.{
        .name = "wlgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/wlgen.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const gen = b.addRunArtifact(wlgen);
    const generated = gen.addOutputFileArg("wayland.zig");
    for (protocols) |xml| gen.addFileArg(b.path(xml));
    const wayland = b.createModule(.{ .root_source_file = generated });

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        // Canaries on stack buffers, the way C programs are built with -fstack-protector-strong.
        .stack_protector = if (release) true else null,
    });
    module.addOptions("build_options", options);
    module.addImport("wayland", wayland);
    const exe = b.addExecutable(.{ .name = "tape", .root_module = module });
    // Loaded at a random address (ASLR), with full RELRO and BIND_NOW (on by default).
    exe.pie = true;
    b.installArtifact(exe);

    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const tests = b.addTest(.{ .root_module = module, .filters = filters });
    b.step("test", "Run every unit test").dependOn(&b.addRunArtifact(tests).step);
}
