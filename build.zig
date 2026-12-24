const std = @import("std");

/// Libraries every program using wstk links (resolved with pkg-config),
/// and whose headers wstk.h and wstk-client.h include.
/// The "wstk" module links them, and the image decoders' below, so a
/// program lists only libraries of its own.
const core_libs = [_][]const u8{
    "wayland-client",
    "xkbcommon",
    "freetype2",
    "fontconfig",
    // Text shaping, and the order of right-to-left text.
    "harfbuzz",
    "fribidi",
};

/// The image formats src/render/raster/codec.c decodes, each through a
/// library, and each a build option. Only PNG is on by default; a program
/// that loads others turns them on, as in
/// `b.dependency("wstk", .{ .svg = true })`. A program links only the
/// decoders it asked for and their libraries (librsvg alone brings in
/// some 30 shared libraries); raster.loadImage fails with
/// error.BadFormat on the rest. XPM and PPM are decoded in Zig and always
/// load.
const image_formats = [_]ImageFormat{
    .{ .name = "png", .lib = "libpng", .default = true },
    .{ .name = "jpeg", .lib = "libjpeg" },
    .{ .name = "tiff", .lib = "libtiff-4" },
    .{ .name = "webp", .lib = "libwebp" },
    .{ .name = "svg", .lib = "librsvg-2.0" },
};

const ImageFormat = struct { name: []const u8, lib: []const u8, default: bool = false };

/// Wayland client protocols from wayland-protocols that wstk generates
/// headers and glue code for: the ones client.zig needs, then ones its
/// programs use, which their c.h includes when they do.
const client_protocols = [_]struct { []const u8, []const u8 }{
    .{ "stable/xdg-shell/xdg-shell.xml", "xdg-shell" },
    .{ "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", "xdg-decoration-unstable-v1" },
    .{ "stable/viewporter/viewporter.xml", "viewporter" },
    .{ "staging/fractional-scale/fractional-scale-v1.xml", "fractional-scale-v1" },
    .{ "staging/cursor-shape/cursor-shape-v1.xml", "cursor-shape-v1" },
    .{ "staging/xdg-activation/xdg-activation-v1.xml", "xdg-activation-v1" },
    .{ "unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml", "keyboard-shortcuts-inhibit-unstable-v1" },
    // cursor-shape's glue code refers to the tablet tool interface.
    .{ "stable/tablet/tablet-v2.xml", "tablet-v2" },
    .{ "stable/linux-dmabuf/linux-dmabuf-v1.xml", "linux-dmabuf-v1" },
    .{ "staging/ext-session-lock/ext-session-lock-v1.xml", "ext-session-lock-v1" },
    .{ "unstable/xdg-output/xdg-output-unstable-v1.xml", "xdg-output-unstable-v1" },
    .{ "staging/alpha-modifier/alpha-modifier-v1.xml", "alpha-modifier-v1" },
    .{ "unstable/xdg-foreign/xdg-foreign-unstable-v2.xml", "xdg-foreign-unstable-v2" },
};

/// Client protocols from this tree's protocol/ that WayStep's programs
/// use: WayStep's own Dock protocol, which the compositor builds its
/// server side from too (wstk.path("protocol/waystep-dock-v1.xml")), and
/// wlroots protocols that wayland-protocols lacks.
const own_protocols = [_][]const u8{
    "waystep-dock-v1",
    "wlr-foreign-toplevel-management-unstable-v1",
    "wlr-layer-shell-unstable-v1",
    "wlr-output-management-unstable-v1",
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
    for (core_libs) |lib| tc.linkSystemLibrary(lib, .{});
    // libpulse's headers, for sound.zig; the tests do not call it.
    tc.linkSystemLibrary("libpulse", .{});

    // The image decoders the program asked for; wstk's own tests decode
    // every format.
    var asked: [image_formats.len]bool = undefined;
    for (image_formats, &asked) |f, *on| {
        on.* = b.option(bool, f.name, b.fmt("Decode {s} images (default: {})", .{ f.name, f.default })) orelse f.default;
    }
    const codec = addCodec(b, target, optimize, asked);
    const test_codec = addCodec(b, target, optimize, @splat(true));

    // The client protocols' headers, for programs' "c" modules (see
    // addIncludes), and their glue code, also a static library so that a
    // program links only the interfaces it uses.
    const wp = std.mem.trimEnd(u8, b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" }), "\n");
    var xmls: [client_protocols.len + own_protocols.len]Protocol = undefined;
    for (client_protocols, xmls[0..client_protocols.len]) |p, *x| x.* = .{ .{ .cwd_relative = b.pathJoin(&.{ wp, p[0] }) }, p[1] };
    for (own_protocols, xmls[client_protocols.len..]) |name, *x| x.* = .{ b.path(b.fmt("protocol/{s}.xml", .{name})), name };
    const protocols = clientProtocols(b, &xmls);
    b.addNamedLazyPath("protocols", protocols.include);
    const glue = b.addLibrary(.{
        .name = "wstk-protocols",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    glue.root_module.linkSystemLibrary("wayland-client", .{});
    for (protocols.glue) |g| glue.root_module.addCSourceFile(.{ .file = g });

    // The toolkit. A program adds the "c" import itself, so that it and
    // the toolkit see the same C types.
    const toolkit = b.addModule("wstk", .{
        .root_source_file = b.path("src/wstk.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    toolkit.linkLibrary(glue);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });
    for ([_]*std.Build.Module{ toolkit, mod }, [_]Codec{ codec, test_codec }) |m, k| {
        for (core_libs) |lib| m.linkSystemLibrary(lib, .{});
        for (image_formats, k.formats) |f, on| if (on) m.linkSystemLibrary(f.lib, .{});
        m.linkLibrary(k.lib);
    }
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

/// The image decoders for `formats` (in image_formats' order), as a static
/// library so that a program links them, and their libraries, only when
/// it loads images. The others are stubs that fail (see codec.c).
const Codec = struct { lib: *std.Build.Step.Compile, formats: [image_formats.len]bool };

fn addCodec(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, formats: [image_formats.len]bool) Codec {
    const lib = b.addLibrary(.{
        .name = "wstk-codec",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    var flags: std.ArrayList([]const u8) = .empty;
    for (image_formats, formats) |f, on| {
        if (on) {
            lib.root_module.linkSystemLibrary(f.lib, .{});
        } else {
            flags.append(b.allocator, b.fmt("-DWS_RASTER_NO_{s}", .{std.ascii.allocUpperString(b.allocator, f.name) catch @panic("OOM")})) catch @panic("OOM");
        }
    }
    lib.root_module.addCSourceFile(.{ .file = b.path("src/render/raster/codec.c"), .flags = flags.items });
    return .{ .lib = lib, .formats = formats };
}

/// Puts wstk's headers on a program's "c" module: wstk.h, wstk-client.h
/// and the protocol headers wstk generates, with the include paths of
/// the libraries they name. `wstk` is the program's dependency on wstk.
pub fn addIncludes(wstk: *std.Build.Dependency, tc: *std.Build.Step.TranslateC) void {
    tc.addIncludePath(wstk.path("src"));
    tc.addIncludePath(wstk.namedLazyPath("protocols"));
    for (core_libs) |lib| tc.linkSystemLibrary(lib, .{});
}

/// A Wayland protocol's XML file and the name of the files generated
/// from it, such as "xdg-shell" for xdg-shell-client-protocol.h and
/// xdg-shell-protocol.c.
pub const Protocol = struct { std.Build.LazyPath, []const u8 };

pub const ClientProtocols = struct {
    /// The directory holding the client headers.
    include: std.Build.LazyPath,
    /// The glue code, one C file for each protocol.
    glue: []const std.Build.LazyPath,
};

/// Client headers and glue code for Wayland protocols, with
/// wayland-scanner: wstk's own, and those a program uses beyond them.
pub fn clientProtocols(b: *std.Build, protocols: []const Protocol) ClientProtocols {
    const dir = b.addWriteFiles();
    const glue = b.allocator.alloc(std.Build.LazyPath, protocols.len) catch @panic("OOM");
    for (protocols, glue) |p, *g| {
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(p[0]);
        const h = b.fmt("{s}-client-protocol.h", .{p[1]});
        _ = dir.addCopyFile(header.addOutputFileArg(h), h);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(p[0]);
        g.* = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{p[1]}));
    }
    return .{ .include = dir.getDirectory(), .glue = glue };
}
