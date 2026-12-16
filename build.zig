const std = @import("std");

/// Libraries wstk links (resolved with pkg-config). The "wstk" module links
/// them; a program needs only the headers its "c" module includes.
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

/// wstk is the module "wstk", which programs build from source and give a
/// "c" module of their own; see the README. This build also runs its unit
/// tests.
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

    // The image decoders, as a static library so that a program links them,
    // and their libraries, only when it loads images.
    const codec = b.addLibrary(.{
        .name = "wstk-codec",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    for (system_libs) |lib| codec.root_module.linkSystemLibrary(lib, .{});
    codec.root_module.addCSourceFile(.{ .file = b.path("src/render/raster/codec.c") });

    // The toolkit. A program adds the "c" import itself, so that it and
    // the toolkit see the same C types.
    const toolkit = b.addModule("wstk", .{
        .root_source_file = b.path("src/wstk.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });
    for ([_]*std.Build.Module{ toolkit, mod }) |m| {
        for (system_libs) |lib| m.linkSystemLibrary(lib, .{});
        m.linkLibrary(codec);
    }
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
