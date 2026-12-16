const std = @import("std");

/// Libraries wstk links (resolved with pkg-config). A program that imports
/// it links these too.
const system_libs = [_][]const u8{
    "xkbcommon",
    "freetype2",
    "fontconfig",
    "libpng",
    "libjpeg",
    // The image decoders (src/render/raster/codec.c).
    "libtiff-4",
    "libwebp",
    "librsvg-2.0",
};

/// wstk is a module that programs build from its source (src/wstk.zig)
/// with a "c" module of their own; see the README. This build runs its
/// unit tests.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig 0.17 has no @cImport: C headers are translated once here and
    // imported as @import("c").
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    // libpulse's headers, for sound.zig; the tests do not call it.
    tc.linkSystemLibrary("libpulse", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    mod.addCSourceFile(.{ .file = b.path("src/render/raster/codec.c") });
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
