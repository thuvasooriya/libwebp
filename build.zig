const std = @import("std");
const builtin = @import("builtin");
const build_zon = @import("build.zig.zon");
const zbh = @import("zig_build_helper");

const project_name = @tagName(build_zon.name);
const version_string = build_zon.version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const upstream = b.dependency("upstream", .{});

    var ctx = BuildContext.init(b, target, optimize, upstream);

    const sharpyuv = ctx.addSharpyuv();
    const libwebp = ctx.addLibwebp(sharpyuv);
    const libwebpdemux = ctx.addLibwebpdemux(libwebp);
    const libwebpmux = ctx.addLibwebpmux(libwebp);

    if (ctx.options.build_tools) {
        ctx.addTools(sharpyuv, libwebp, libwebpdemux, libwebpmux);
    }

    // CI step: cross-compile for all targets and create release archives
    const ci_step = b.step("ci", "Build release archives for all targets");
    addCiTargets(b, ci_step, upstream);
}

const BuildContext = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    upstream: *std.Build.Dependency,
    options: Options,
    simd: zbh.Simd,
    platform: zbh.Platform,
    config: *std.Build.Step.ConfigHeader,
    config_wrapper: std.Build.LazyPath,
    cflags: []const []const u8,

    const Options = struct {
        enable_simd: bool,
        near_lossless: bool,
        swap_16bit_csp: bool,
        threading: bool,
        build_tools: bool,
        shared: bool,
        linkage: std.builtin.LinkMode,
        libpng: zbh.Dependencies.Mode,
        png_dep: ?*std.Build.Step.Compile,
        libjpeg: zbh.Dependencies.Mode,
        jpeg_dep: ?*std.Build.Step.Compile,
        libgif: zbh.Dependencies.Mode,
        gif_dep: ?*std.Build.Step.Compile,
        libtiff: zbh.Dependencies.Mode,
        tiff_dep: ?*std.Build.Step.Compile,
        sdl_viewer: zbh.Dependencies.Mode,
        sdl_dep: ?*std.Build.Step.Compile,
    };

    fn init(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        upstream: *std.Build.Dependency,
    ) BuildContext {
        const enable_simd = b.option(bool, "enable-simd", "Enable SIMD optimizations (x86 SSE2/SSE4.1/AVX2 + ARM NEON; default: true)") orelse true;
        const near_lossless = b.option(bool, "near-lossless", "Enable near-lossless encoding (default: true)") orelse true;
        const swap_16bit_csp = b.option(bool, "swap-16bit-csp", "Enable byte swap for 16 bit colorspaces (default: false)") orelse false;
        const threading = b.option(bool, "threading", "Enable multithreading support (default: true)") orelse true;
        const build_tools = b.option(bool, "build-tools", "Build command line tools (default: true)") orelse true;
        const shared = b.option(bool, "shared", "Build shared libraries (default: false)") orelse false;
        const libpng = b.option(zbh.Dependencies.Mode, "libpng", "PNG support: static (bundled), linked (system), none (default: static)") orelse .static;
        const libjpeg = b.option(zbh.Dependencies.Mode, "libjpeg", "JPEG support: static (bundled), linked (system), none (default: static)") orelse .static;
        const libgif = b.option(zbh.Dependencies.Mode, "libgif", "GIF support: static (bundled), linked (system), none (default: static)") orelse .static;
        const libtiff = b.option(zbh.Dependencies.Mode, "libtiff", "TIFF support: static (bundled), linked (system), none (default: static)") orelse .static;
        const sdl_viewer = b.option(
            zbh.Dependencies.Mode,
            "sdl-viewer",
            "SDL viewer support (builds vwebp_sdl, not upstream OpenGL vwebp): static, linked, none (default: none)",
        ) orelse b.option(
            zbh.Dependencies.Mode,
            "sdl",
            "DEPRECATED: use -Dsdl-viewer. Builds SDL viewer vwebp_sdl.",
        ) orelse .none;

        const png_dep: ?*std.Build.Step.Compile = if (libpng == .static)
            if (b.lazyDependency("libpng", .{ .target = target, .optimize = optimize })) |dep|
                dep.artifact("png")
            else
                null
        else
            null;

        const jpeg_dep: ?*std.Build.Step.Compile = if (libjpeg == .static)
            if (b.lazyDependency("libjpeg-turbo", .{ .target = target, .optimize = optimize })) |dep|
                dep.artifact("jpeg")
            else
                null
        else
            null;

        const gif_dep: ?*std.Build.Step.Compile = if (libgif == .static)
            if (b.lazyDependency("giflib", .{ .target = target, .optimize = optimize })) |dep|
                dep.artifact("gif")
            else
                null
        else
            null;

        const tiff_dep: ?*std.Build.Step.Compile = if (libtiff == .static)
            if (b.lazyDependency("libtiff", .{ .target = target, .optimize = optimize })) |dep|
                dep.artifact("tiff")
            else
                null
        else
            null;

        const sdl_dep: ?*std.Build.Step.Compile = if (sdl_viewer == .static)
            if (b.lazyDependency("sdl", .{ .target = target, .optimize = optimize })) |dep|
                dep.artifact("SDL2")
            else
                null
        else
            null;

        const simd = zbh.Simd.detect(target.result, enable_simd);
        const platform = zbh.Platform.detect(target.result);

        var flags = zbh.Flags.Builder.init(b.allocator);
        flags.appendSlice(zbh.Flags.C.warnings);
        flags.append("-DHAVE_CONFIG_H");
        flags.appendIf(swap_16bit_csp, "-DWEBP_SWAP_16BIT_CSP=1");

        const options = Options{
            .enable_simd = enable_simd,
            .near_lossless = near_lossless,
            .swap_16bit_csp = swap_16bit_csp,
            .threading = threading,
            .build_tools = build_tools,
            .shared = shared,
            .linkage = if (shared) .dynamic else .static,
            .libpng = libpng,
            .png_dep = png_dep,
            .libjpeg = libjpeg,
            .jpeg_dep = jpeg_dep,
            .libgif = libgif,
            .gif_dep = gif_dep,
            .libtiff = libtiff,
            .tiff_dep = tiff_dep,
            .sdl_viewer = sdl_viewer,
            .sdl_dep = sdl_dep,
        };

        const config = createConfigHeader(b, upstream, platform, simd, options);
        const config_wrapper = zbh.Config.createHeaderWrapper(b, "webp/config.h", "src/webp/config.h");

        return .{
            .b = b,
            .target = target,
            .optimize = optimize,
            .upstream = upstream,
            .options = options,
            .simd = simd,
            .platform = platform,
            .config = config,
            .config_wrapper = config_wrapper,
            .cflags = flags.items(),
        };
    }

    fn createConfigHeader(
        b: *std.Build,
        upstream: *std.Build.Dependency,
        platform: zbh.Platform,
        simd: zbh.Simd,
        options: Options,
    ) *std.Build.Step.ConfigHeader {
        return b.addConfigHeader(.{
            .style = .{ .cmake = upstream.path("cmake/config.h.in") },
            .include_path = "src/webp/config.h",
        }, .{
            .HAVE_BUILTIN_BSWAP16 = 1,
            .HAVE_BUILTIN_BSWAP32 = 1,
            .HAVE_BUILTIN_BSWAP64 = 1,
            .HAVE_UNISTD_H = zbh.Config.boolToInt(platform.is_posix),
            .HAVE_O_BINARY = zbh.Config.boolToInt(platform.is_windows),
            .WORDS_BIGENDIAN = zbh.Config.boolToInt(platform.is_big_endian),
            .WEBP_HAVE_SDL = zbh.Config.boolToInt(options.sdl_viewer != .none),
            .WEBP_HAVE_GIF = zbh.Config.boolToInt(options.libgif != .none),
            .WEBP_HAVE_JPEG = zbh.Config.boolToInt(options.libjpeg != .none),
            .WEBP_HAVE_PNG = zbh.Config.boolToInt(options.libpng != .none),
            .WEBP_HAVE_TIFF = zbh.Config.boolToInt(options.libtiff != .none),
            .WEBP_NEAR_LOSSLESS = zbh.Config.boolToInt(options.near_lossless),
            .WEBP_USE_THREAD = zbh.Config.boolToInt(options.threading),
            .WEBP_HAVE_SSE2 = zbh.Config.boolToInt(simd.sse2),
            .WEBP_HAVE_SSE41 = zbh.Config.boolToInt(simd.sse4_1),
            .WEBP_HAVE_AVX2 = zbh.Config.boolToInt(simd.avx2),
            .WEBP_HAVE_NEON = zbh.Config.boolToOptInt(simd.neon),
            .LT_OBJDIR = ".libs/",
            .PROJECT_NAME = project_name,
            .PACKAGE = project_name,
            .PACKAGE_BUGREPORT = "https://github.com/webmproject/libwebp/issues",
            .PACKAGE_NAME = project_name,
            .PACKAGE_STRING = project_name ++ " " ++ version_string,
            .PACKAGE_TARNAME = project_name,
            .PACKAGE_URL = "https://developers.google.com/speed/webp",
            .PACKAGE_VERSION = version_string,
            .VERSION = version_string,
        });
    }

    fn addLib(ctx: *BuildContext, name: []const u8, linkage: std.builtin.LinkMode) *std.Build.Step.Compile {
        const lib = ctx.b.addLibrary(.{
            .name = name,
            .root_module = ctx.b.createModule(.{
                .target = ctx.target,
                .optimize = ctx.optimize,
                .link_libc = true,
            }),
            .linkage = linkage,
        });
        lib.addConfigHeader(ctx.config);
        lib.addIncludePath(ctx.config_wrapper);
        lib.addIncludePath(ctx.upstream.path("."));
        lib.addIncludePath(ctx.upstream.path("src"));
        return lib;
    }

    fn addSources(
        ctx: *BuildContext,
        lib: *std.Build.Step.Compile,
        files: []const []const u8,
        simd_flag: ?[]const u8,
    ) void {
        const flags = if (simd_flag) |flag|
            ctx.appendFlag(flag)
        else
            ctx.cflags;

        lib.addCSourceFiles(.{
            .root = ctx.upstream.path(""),
            .files = files,
            .flags = flags,
        });
    }

    fn appendFlag(ctx: *BuildContext, flag: []const u8) []const []const u8 {
        var flags = zbh.Flags.Builder.init(ctx.b.allocator);
        flags.appendSlice(ctx.cflags);
        flags.append(flag);
        return flags.items();
    }

    fn addSharpyuv(ctx: *BuildContext) *std.Build.Step.Compile {
        const lib = ctx.addLib("sharpyuv", ctx.options.linkage);
        ctx.addSources(lib, sources.sharpyuv, null);
        if (ctx.simd.sse2) ctx.addSources(lib, &.{"sharpyuv/sharpyuv_sse2.c"}, "-msse2");
        if (ctx.simd.neon) ctx.addSources(lib, &.{"sharpyuv/sharpyuv_neon.c"}, null);
        lib.installHeadersDirectory(ctx.upstream.path("sharpyuv"), "webp/sharpyuv", .{
            .include_extensions = &.{ "sharpyuv.h", "sharpyuv_csp.h" },
        });
        ctx.b.installArtifact(lib);
        return lib;
    }

    fn addLibwebp(ctx: *BuildContext, sharpyuv: *std.Build.Step.Compile) *std.Build.Step.Compile {
        const lib = ctx.addLib("webp", ctx.options.linkage);
        lib.linkLibrary(sharpyuv);

        ctx.addSources(lib, sources.dec, null);
        ctx.addSources(lib, sources.enc, null);
        ctx.addSources(lib, sources.utils_common_base, null);
        // Keep thread_utils compiled for required worker interface symbols.
        // WEBP_USE_THREAD controls whether multithreaded paths are enabled.
        ctx.addSources(lib, &.{"src/utils/thread_utils.c"}, null);
        ctx.addSources(lib, sources.utils_enc, null);
        ctx.addSources(lib, &(sources.dsp_common.* ++ sources.dsp_enc.*), null);

        if (ctx.simd.sse2) ctx.addSources(lib, sources.dsp_sse2, "-msse2");
        if (ctx.simd.sse4_1) ctx.addSources(lib, sources.dsp_sse41, "-msse4.1");
        if (ctx.simd.avx2) ctx.addSources(lib, sources.dsp_avx2, "-mavx2");
        if (ctx.simd.neon) ctx.addSources(lib, sources.dsp_neon, null);

        ctx.platform.linkPosixLibs(lib);

        inline for (headers.webp) |h| lib.installHeader(ctx.upstream.path(h[0]), h[1]);
        ctx.b.installArtifact(lib);
        return lib;
    }

    fn addLibwebpdemux(ctx: *BuildContext, libwebp: *std.Build.Step.Compile) *std.Build.Step.Compile {
        const lib = ctx.addLib("webpdemux", ctx.options.linkage);
        lib.linkLibrary(libwebp);
        ctx.addSources(lib, sources.demux, null);
        inline for (headers.demux) |h| lib.installHeader(ctx.upstream.path(h[0]), h[1]);
        ctx.b.installArtifact(lib);
        return lib;
    }

    fn addLibwebpmux(ctx: *BuildContext, libwebp: *std.Build.Step.Compile) *std.Build.Step.Compile {
        const lib = ctx.addLib("webpmux", ctx.options.linkage);
        lib.linkLibrary(libwebp);
        ctx.addSources(lib, sources.mux, null);
        inline for (headers.mux) |h| lib.installHeader(ctx.upstream.path(h[0]), h[1]);
        ctx.b.installArtifact(lib);
        return lib;
    }

    fn addTools(
        ctx: *BuildContext,
        sharpyuv: *std.Build.Step.Compile,
        libwebp: *std.Build.Step.Compile,
        libwebpdemux: *std.Build.Step.Compile,
        libwebpmux: *std.Build.Step.Compile,
    ) void {
        const imageioutil = ctx.addToolLib("imageioutil", sources.imageio_util, &.{libwebp});
        imageioutil.addIncludePath(ctx.upstream.path("examples"));

        const imagedec = ctx.addToolLib("imagedec", sources.imageio_dec, &.{ libwebp, libwebpdemux, imageioutil });
        zbh.Dependencies.linkStaticOrSystem(imagedec, ctx.options.libpng, ctx.options.png_dep, "png");
        zbh.Dependencies.linkStaticOrSystem(imagedec, ctx.options.libjpeg, ctx.options.jpeg_dep, "jpeg");
        zbh.Dependencies.linkStaticOrSystem(imagedec, ctx.options.libgif, ctx.options.gif_dep, "gif");
        zbh.Dependencies.linkStaticOrSystem(imagedec, ctx.options.libtiff, ctx.options.tiff_dep, "tiff");

        const imageenc = ctx.addToolLib("imageenc", sources.imageio_enc, &.{ libwebp, imageioutil });
        zbh.Dependencies.linkStaticOrSystem(imageenc, ctx.options.libpng, ctx.options.png_dep, "png");

        const exampleutil = ctx.addToolLib("exampleutil", sources.example_util, &.{imageioutil});

        const tools = .{
            .{ "cwebp", "examples/cwebp.c", &[_]*std.Build.Step.Compile{ sharpyuv, libwebp, imageioutil, imagedec, exampleutil } },
            .{ "dwebp", "examples/dwebp.c", &[_]*std.Build.Step.Compile{ sharpyuv, libwebp, libwebpdemux, imageioutil, imagedec, imageenc, exampleutil } },
            .{ "webpinfo", "examples/webpinfo.c", &[_]*std.Build.Step.Compile{ sharpyuv, libwebp, imageioutil, exampleutil } },
            .{ "webpmux", "examples/webpmux.c", &[_]*std.Build.Step.Compile{ sharpyuv, libwebp, libwebpmux, imageioutil, exampleutil } },
            .{ "img2webp", "examples/img2webp.c", &[_]*std.Build.Step.Compile{ sharpyuv, libwebp, libwebpmux, imageioutil, imagedec, exampleutil } },
        };

        inline for (tools) |tool| {
            ctx.addTool(tool[0], tool[1], tool[2]);
        }

        // Build gif2webp if GIF support is enabled
        if (ctx.options.libgif != .none) {
            const gif2webp = ctx.b.addExecutable(.{
                .name = "gif2webp",
                .root_module = ctx.b.createModule(.{
                    .target = ctx.target,
                    .optimize = ctx.optimize,
                    .link_libc = true,
                }),
            });
            gif2webp.linkLibrary(sharpyuv);
            gif2webp.linkLibrary(libwebp);
            gif2webp.linkLibrary(libwebpmux);
            gif2webp.linkLibrary(imageioutil);
            gif2webp.linkLibrary(exampleutil);
            if (ctx.options.gif_dep) |gif| gif2webp.linkLibrary(gif);
            if (ctx.options.libgif == .linked) gif2webp.linkSystemLibrary("gif");
            gif2webp.addConfigHeader(ctx.config);
            gif2webp.addIncludePath(ctx.config_wrapper);
            gif2webp.addIncludePath(ctx.upstream.path("."));
            gif2webp.addIncludePath(ctx.upstream.path("src"));
            gif2webp.addCSourceFiles(.{
                .root = ctx.upstream.path(""),
                .files = &.{ "examples/gif2webp.c", "examples/gifdec.c" },
                .flags = ctx.cflags,
            });
            ctx.b.installArtifact(gif2webp);
        }

        // Build SDL viewer (extras/vwebp_sdl.c) when requested.
        // This is intentionally distinct from upstream OpenGL/GLUT vwebp.
        if (ctx.options.sdl_viewer != .none) {
            const vwebp = ctx.b.addExecutable(.{
                .name = "vwebp_sdl",
                .root_module = ctx.b.createModule(.{
                    .target = ctx.target,
                    .optimize = ctx.optimize,
                    .link_libc = true,
                }),
            });
            vwebp.linkLibrary(sharpyuv);
            vwebp.linkLibrary(libwebp);
            vwebp.linkLibrary(libwebpdemux);
            vwebp.linkLibrary(imageioutil);
            vwebp.linkLibrary(exampleutil);
            if (ctx.options.sdl_dep) |sdl_lib| vwebp.linkLibrary(sdl_lib);
            if (ctx.options.sdl_viewer == .linked) vwebp.linkSystemLibrary("SDL2");
            vwebp.addConfigHeader(ctx.config);
            vwebp.addIncludePath(ctx.config_wrapper);
            vwebp.addIncludePath(ctx.upstream.path("."));
            vwebp.addIncludePath(ctx.upstream.path("src"));
            vwebp.addIncludePath(ctx.upstream.path("extras"));
            vwebp.addCSourceFiles(.{
                .root = ctx.upstream.path(""),
                .files = &.{
                    "extras/vwebp_sdl.c",
                    "extras/webp_to_sdl.c",
                },
                .flags = ctx.cflags,
            });
            ctx.b.installArtifact(vwebp);
        }
    }

    fn addToolLib(
        ctx: *BuildContext,
        name: []const u8,
        srcs: []const []const u8,
        deps: []const *std.Build.Step.Compile,
    ) *std.Build.Step.Compile {
        const lib = ctx.addLib(name, .static);
        for (deps) |dep| lib.linkLibrary(dep);
        ctx.addSources(lib, srcs, null);
        return lib;
    }

    fn addTool(
        ctx: *BuildContext,
        name: []const u8,
        src: []const u8,
        deps: []const *std.Build.Step.Compile,
    ) void {
        const exe = ctx.b.addExecutable(.{
            .name = name,
            .root_module = ctx.b.createModule(.{
                .target = ctx.target,
                .optimize = ctx.optimize,
                .link_libc = true,
            }),
        });
        for (deps) |dep| exe.linkLibrary(dep);
        exe.addConfigHeader(ctx.config);
        exe.addIncludePath(ctx.config_wrapper);
        exe.addIncludePath(ctx.upstream.path("."));
        exe.addIncludePath(ctx.upstream.path("src"));
        exe.addCSourceFile(.{ .file = ctx.upstream.path(src), .flags = ctx.cflags });
        ctx.b.installArtifact(exe);
    }
};

const sources = struct {
    const sharpyuv = &[_][]const u8{
        "sharpyuv/sharpyuv.c",
        "sharpyuv/sharpyuv_cpu.c",
        "sharpyuv/sharpyuv_csp.c",
        "sharpyuv/sharpyuv_dsp.c",
        "sharpyuv/sharpyuv_gamma.c",
    };

    const dec = &[_][]const u8{
        "src/dec/alpha_dec.c",
        "src/dec/buffer_dec.c",
        "src/dec/frame_dec.c",
        "src/dec/idec_dec.c",
        "src/dec/io_dec.c",
        "src/dec/quant_dec.c",
        "src/dec/tree_dec.c",
        "src/dec/vp8_dec.c",
        "src/dec/vp8l_dec.c",
        "src/dec/webp_dec.c",
    };

    const enc = &[_][]const u8{
        "src/enc/alpha_enc.c",
        "src/enc/analysis_enc.c",
        "src/enc/backward_references_cost_enc.c",
        "src/enc/backward_references_enc.c",
        "src/enc/config_enc.c",
        "src/enc/cost_enc.c",
        "src/enc/filter_enc.c",
        "src/enc/frame_enc.c",
        "src/enc/histogram_enc.c",
        "src/enc/iterator_enc.c",
        "src/enc/near_lossless_enc.c",
        "src/enc/picture_enc.c",
        "src/enc/picture_csp_enc.c",
        "src/enc/picture_psnr_enc.c",
        "src/enc/picture_rescale_enc.c",
        "src/enc/picture_tools_enc.c",
        "src/enc/predictor_enc.c",
        "src/enc/quant_enc.c",
        "src/enc/syntax_enc.c",
        "src/enc/token_enc.c",
        "src/enc/tree_enc.c",
        "src/enc/vp8l_enc.c",
        "src/enc/webp_enc.c",
    };

    const utils_common_base = &[_][]const u8{
        "src/utils/bit_reader_utils.c",
        "src/utils/color_cache_utils.c",
        "src/utils/filters_utils.c",
        "src/utils/huffman_utils.c",
        "src/utils/palette.c",
        "src/utils/quant_levels_dec_utils.c",
        "src/utils/rescaler_utils.c",
        "src/utils/random_utils.c",
        "src/utils/utils.c",
    };

    const utils_enc = &[_][]const u8{
        "src/utils/bit_writer_utils.c",
        "src/utils/huffman_encode_utils.c",
        "src/utils/quant_levels_utils.c",
    };

    const dsp_common = &[_][]const u8{
        "src/dsp/alpha_processing.c",
        "src/dsp/cpu.c",
        "src/dsp/dec.c",
        "src/dsp/dec_clip_tables.c",
        "src/dsp/filters.c",
        "src/dsp/lossless.c",
        "src/dsp/rescaler.c",
        "src/dsp/upsampling.c",
        "src/dsp/yuv.c",
    };

    const dsp_enc = &[_][]const u8{
        "src/dsp/cost.c",
        "src/dsp/enc.c",
        "src/dsp/lossless_enc.c",
        "src/dsp/ssim.c",
    };

    const dsp_sse2 = &[_][]const u8{
        "src/dsp/alpha_processing_sse2.c",
        "src/dsp/dec_sse2.c",
        "src/dsp/filters_sse2.c",
        "src/dsp/lossless_sse2.c",
        "src/dsp/rescaler_sse2.c",
        "src/dsp/upsampling_sse2.c",
        "src/dsp/yuv_sse2.c",
        "src/dsp/cost_sse2.c",
        "src/dsp/enc_sse2.c",
        "src/dsp/lossless_enc_sse2.c",
        "src/dsp/ssim_sse2.c",
    };

    const dsp_sse41 = &[_][]const u8{
        "src/dsp/alpha_processing_sse41.c",
        "src/dsp/dec_sse41.c",
        "src/dsp/lossless_sse41.c",
        "src/dsp/upsampling_sse41.c",
        "src/dsp/yuv_sse41.c",
        "src/dsp/enc_sse41.c",
        "src/dsp/lossless_enc_sse41.c",
    };

    const dsp_avx2 = &[_][]const u8{
        "src/dsp/lossless_enc_avx2.c",
        "src/dsp/lossless_avx2.c",
    };

    const dsp_neon = &[_][]const u8{
        "src/dsp/alpha_processing_neon.c",
        "src/dsp/dec_neon.c",
        "src/dsp/filters_neon.c",
        "src/dsp/lossless_neon.c",
        "src/dsp/rescaler_neon.c",
        "src/dsp/upsampling_neon.c",
        "src/dsp/yuv_neon.c",
        "src/dsp/cost_neon.c",
        "src/dsp/enc_neon.c",
        "src/dsp/lossless_enc_neon.c",
    };

    const demux = &[_][]const u8{ "src/demux/anim_decode.c", "src/demux/demux.c" };
    const mux = &[_][]const u8{ "src/mux/anim_encode.c", "src/mux/muxedit.c", "src/mux/muxinternal.c", "src/mux/muxread.c" };

    const imageio_util = &[_][]const u8{"imageio/imageio_util.c"};
    const imageio_dec = &[_][]const u8{
        "imageio/image_dec.c",
        "imageio/jpegdec.c",
        "imageio/metadata.c",
        "imageio/pngdec.c",
        "imageio/pnmdec.c",
        "imageio/tiffdec.c",
        "imageio/webpdec.c",
        "imageio/wicdec.c",
    };
    const imageio_enc = &[_][]const u8{"imageio/image_enc.c"};
    const example_util = &[_][]const u8{"examples/example_util.c"};
};

const headers = struct {
    const webp = &[_][2][]const u8{
        .{ "src/webp/decode.h", "webp/decode.h" },
        .{ "src/webp/encode.h", "webp/encode.h" },
        .{ "src/webp/types.h", "webp/types.h" },
        .{ "src/webp/mux_types.h", "webp/mux_types.h" },
        .{ "src/webp/format_constants.h", "webp/format_constants.h" },
    };
    const demux = &[_][2][]const u8{
        .{ "src/webp/demux.h", "webp/demux.h" },
        .{ "src/webp/decode.h", "webp/decode.h" },
        .{ "src/webp/mux_types.h", "webp/mux_types.h" },
        .{ "src/webp/types.h", "webp/types.h" },
    };
    const mux = &[_][2][]const u8{
        .{ "src/webp/mux.h", "webp/mux.h" },
        .{ "src/webp/mux_types.h", "webp/mux_types.h" },
        .{ "src/webp/types.h", "webp/types.h" },
    };
};

fn addCiTargets(b: *std.Build, ci_step: *std.Build.Step, upstream: *std.Build.Dependency) void {
    const version = zbh.Dependencies.extractVersionFromUrl(build_zon.dependencies.upstream.url) orelse version_string;

    // Write version file for CI
    const write_version = b.addWriteFiles();
    _ = write_version.add("version", version);
    ci_step.dependOn(&b.addInstallFile(write_version.getDirectory().path(b, "version"), "version").step);

    const install_path = b.getInstallPath(.prefix, ".");

    for (zbh.Ci.standard) |target_str| {
        const target = zbh.Ci.resolve(b, target_str);
        const simd = zbh.Simd.detect(target.result, true);
        const platform = zbh.Platform.detect(target.result);
        const png_dep: ?*std.Build.Step.Compile = if (b.lazyDependency("libpng", .{ .target = target, .optimize = .ReleaseFast })) |dep|
            dep.artifact("png")
        else
            null;
        const jpeg_dep: ?*std.Build.Step.Compile = if (b.lazyDependency("libjpeg-turbo", .{ .target = target, .optimize = .ReleaseFast })) |dep|
            dep.artifact("jpeg")
        else
            null;
        const gif_dep: ?*std.Build.Step.Compile = if (b.lazyDependency("giflib", .{ .target = target, .optimize = .ReleaseFast })) |dep|
            dep.artifact("gif")
        else
            null;
        const tiff_dep: ?*std.Build.Step.Compile = if (b.lazyDependency("libtiff", .{ .target = target, .optimize = .ReleaseFast })) |dep|
            dep.artifact("tiff")
        else
            null;

        // Build cflags for this target
        var flags = zbh.Flags.Builder.init(b.allocator);
        flags.appendSlice(zbh.Flags.C.warnings);
        flags.append("-DHAVE_CONFIG_H");

        // Create config header for this target
        const config = b.addConfigHeader(.{
            .style = .{ .cmake = upstream.path("cmake/config.h.in") },
            .include_path = "src/webp/config.h",
        }, .{
            .HAVE_BUILTIN_BSWAP16 = 1,
            .HAVE_BUILTIN_BSWAP32 = 1,
            .HAVE_BUILTIN_BSWAP64 = 1,
            .HAVE_UNISTD_H = zbh.Config.boolToInt(platform.is_posix),
            .HAVE_O_BINARY = zbh.Config.boolToInt(platform.is_windows),
            .WORDS_BIGENDIAN = zbh.Config.boolToInt(platform.is_big_endian),
            .WEBP_HAVE_SDL = 0,
            .WEBP_HAVE_GIF = 1,
            .WEBP_HAVE_JPEG = 1,
            .WEBP_HAVE_PNG = 1,
            .WEBP_HAVE_TIFF = 1,
            .WEBP_NEAR_LOSSLESS = 1,
            .WEBP_USE_THREAD = 1,
            .WEBP_HAVE_SSE2 = zbh.Config.boolToInt(simd.sse2),
            .WEBP_HAVE_SSE41 = zbh.Config.boolToInt(simd.sse4_1),
            .WEBP_HAVE_AVX2 = zbh.Config.boolToInt(simd.avx2),
            .WEBP_HAVE_NEON = zbh.Config.boolToOptInt(simd.neon),
            .LT_OBJDIR = ".libs/",
            .PROJECT_NAME = project_name,
            .PACKAGE = project_name,
            .PACKAGE_BUGREPORT = "https://github.com/webmproject/libwebp/issues",
            .PACKAGE_NAME = project_name,
            .PACKAGE_STRING = project_name ++ " " ++ version_string,
            .PACKAGE_TARNAME = project_name,
            .PACKAGE_URL = "https://developers.google.com/speed/webp",
            .PACKAGE_VERSION = version_string,
            .VERSION = version_string,
        });
        const config_wrapper = zbh.Config.createHeaderWrapper(b, "webp/config.h", "src/webp/config.h");

        // Helper to create libraries for CI target
        const CiContext = struct {
            b: *std.Build,
            target: std.Build.ResolvedTarget,
            upstream: *std.Build.Dependency,
            simd: zbh.Simd,
            platform: zbh.Platform,
            config: *std.Build.Step.ConfigHeader,
            config_wrapper: std.Build.LazyPath,
            cflags: []const []const u8,

            fn addLib(self: @This(), name: []const u8) *std.Build.Step.Compile {
                const lib = self.b.addLibrary(.{
                    .name = name,
                    .root_module = self.b.createModule(.{
                        .target = self.target,
                        .optimize = .ReleaseFast,
                        .link_libc = true,
                    }),
                    .linkage = .static,
                });
                lib.addConfigHeader(self.config);
                lib.addIncludePath(self.config_wrapper);
                lib.addIncludePath(self.upstream.path("."));
                lib.addIncludePath(self.upstream.path("src"));
                return lib;
            }

            fn addSources(self: @This(), lib: *std.Build.Step.Compile, files: []const []const u8, simd_flag: ?[]const u8) void {
                const src_flags = if (simd_flag) |flag| blk: {
                    var f = zbh.Flags.Builder.init(self.b.allocator);
                    f.appendSlice(self.cflags);
                    f.append(flag);
                    break :blk f.items();
                } else self.cflags;

                lib.addCSourceFiles(.{
                    .root = self.upstream.path(""),
                    .files = files,
                    .flags = src_flags,
                });
            }
        };

        const ci = CiContext{
            .b = b,
            .target = target,
            .upstream = upstream,
            .simd = simd,
            .platform = platform,
            .config = config,
            .config_wrapper = config_wrapper,
            .cflags = flags.items(),
        };

        // Build sharpyuv
        const sharpyuv = ci.addLib("sharpyuv");
        ci.addSources(sharpyuv, sources.sharpyuv, null);
        if (simd.sse2) ci.addSources(sharpyuv, &.{"sharpyuv/sharpyuv_sse2.c"}, "-msse2");
        if (simd.neon) ci.addSources(sharpyuv, &.{"sharpyuv/sharpyuv_neon.c"}, null);

        // Build libwebp
        const libwebp = ci.addLib("webp");
        libwebp.linkLibrary(sharpyuv);
        ci.addSources(libwebp, sources.dec, null);
        ci.addSources(libwebp, sources.enc, null);
        ci.addSources(libwebp, sources.utils_common_base, null);
        ci.addSources(libwebp, &.{"src/utils/thread_utils.c"}, null);
        ci.addSources(libwebp, sources.utils_enc, null);
        ci.addSources(libwebp, &(sources.dsp_common.* ++ sources.dsp_enc.*), null);
        if (simd.sse2) ci.addSources(libwebp, sources.dsp_sse2, "-msse2");
        if (simd.sse4_1) ci.addSources(libwebp, sources.dsp_sse41, "-msse4.1");
        if (simd.avx2) ci.addSources(libwebp, sources.dsp_avx2, "-mavx2");
        if (simd.neon) ci.addSources(libwebp, sources.dsp_neon, null);
        platform.linkPosixLibs(libwebp);

        // Build libwebpdemux
        const libwebpdemux = ci.addLib("webpdemux");
        libwebpdemux.linkLibrary(libwebp);
        ci.addSources(libwebpdemux, sources.demux, null);

        // Build libwebpmux
        const libwebpmux = ci.addLib("webpmux");
        libwebpmux.linkLibrary(libwebp);
        ci.addSources(libwebpmux, sources.mux, null);

        // Build tools
        const tools = [_]struct { name: []const u8, src: []const u8 }{
            .{ .name = "cwebp", .src = "examples/cwebp.c" },
            .{ .name = "dwebp", .src = "examples/dwebp.c" },
            .{ .name = "webpinfo", .src = "examples/webpinfo.c" },
            .{ .name = "webpmux", .src = "examples/webpmux.c" },
            .{ .name = "img2webp", .src = "examples/img2webp.c" },
        };

        // Build helper libs for tools
        const imageioutil = ci.addLib("imageioutil");
        imageioutil.addIncludePath(upstream.path("examples"));
        imageioutil.linkLibrary(libwebp);
        ci.addSources(imageioutil, sources.imageio_util, null);

        const imagedec = ci.addLib("imagedec");
        imagedec.addIncludePath(upstream.path("examples"));
        imagedec.linkLibrary(libwebp);
        imagedec.linkLibrary(libwebpdemux);
        imagedec.linkLibrary(imageioutil);
        if (png_dep) |dep| imagedec.linkLibrary(dep);
        if (jpeg_dep) |dep| imagedec.linkLibrary(dep);
        if (gif_dep) |dep| imagedec.linkLibrary(dep);
        if (tiff_dep) |dep| imagedec.linkLibrary(dep);
        ci.addSources(imagedec, sources.imageio_dec, null);

        const imageenc = ci.addLib("imageenc");
        imageenc.addIncludePath(upstream.path("examples"));
        imageenc.linkLibrary(libwebp);
        imageenc.linkLibrary(imageioutil);
        if (png_dep) |dep| imageenc.linkLibrary(dep);
        ci.addSources(imageenc, sources.imageio_enc, null);

        const exampleutil = ci.addLib("exampleutil");
        exampleutil.addIncludePath(upstream.path("examples"));
        exampleutil.linkLibrary(imageioutil);
        ci.addSources(exampleutil, sources.example_util, null);

        const archive_root = b.fmt("{s}-{s}-{s}", .{ project_name, version, target_str });

        // Target directory
        const target_lib_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/lib", .{archive_root}) };
        const target_bin_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/bin", .{archive_root}) };
        const target_include_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/include", .{archive_root}) };

        // Install libraries
        const install_sharpyuv = b.addInstallArtifact(sharpyuv, .{ .dest_dir = .{ .override = target_lib_dir } });
        const install_webp = b.addInstallArtifact(libwebp, .{ .dest_dir = .{ .override = target_lib_dir } });
        const install_demux = b.addInstallArtifact(libwebpdemux, .{ .dest_dir = .{ .override = target_lib_dir } });
        const install_mux = b.addInstallArtifact(libwebpmux, .{ .dest_dir = .{ .override = target_lib_dir } });

        // Install headers
        const install_headers = b.addInstallDirectory(.{
            .source_dir = upstream.path("src/webp"),
            .install_dir = target_include_dir,
            .install_subdir = "webp",
            .include_extensions = &.{".h"},
        });
        const install_sharpyuv_headers = b.addInstallDirectory(.{
            .source_dir = upstream.path("sharpyuv"),
            .install_dir = target_include_dir,
            .install_subdir = "webp/sharpyuv",
            .include_extensions = &.{ "sharpyuv.h", "sharpyuv_csp.h" },
        });

        // Build and install executables
        var exe_steps: [tools.len]*std.Build.Step.InstallArtifact = undefined;
        inline for (tools, 0..) |tool, i| {
            const exe = b.addExecutable(.{
                .name = tool.name,
                .root_module = b.createModule(.{
                    .target = target,
                    .optimize = .ReleaseFast,
                    .link_libc = true,
                }),
            });
            exe.linkLibrary(sharpyuv);
            exe.linkLibrary(libwebp);
            exe.linkLibrary(libwebpdemux);
            exe.linkLibrary(libwebpmux);
            exe.linkLibrary(imageioutil);
            exe.linkLibrary(imagedec);
            exe.linkLibrary(imageenc);
            exe.linkLibrary(exampleutil);
            if (png_dep) |dep| exe.linkLibrary(dep);
            if (jpeg_dep) |dep| exe.linkLibrary(dep);
            if (gif_dep) |dep| exe.linkLibrary(dep);
            if (tiff_dep) |dep| exe.linkLibrary(dep);
            exe.addConfigHeader(config);
            exe.addIncludePath(config_wrapper);
            exe.addIncludePath(upstream.path("."));
            exe.addIncludePath(upstream.path("src"));
            exe.addIncludePath(upstream.path("examples"));
            exe.addCSourceFile(.{ .file = upstream.path(tool.src), .flags = ci.cflags });
            exe_steps[i] = b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = target_bin_dir } });
        }

        const gif2webp = b.addExecutable(.{
            .name = "gif2webp",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = .ReleaseFast,
                .link_libc = true,
            }),
        });
        gif2webp.linkLibrary(sharpyuv);
        gif2webp.linkLibrary(libwebp);
        gif2webp.linkLibrary(libwebpmux);
        gif2webp.linkLibrary(imageioutil);
        gif2webp.linkLibrary(exampleutil);
        if (gif_dep) |dep| gif2webp.linkLibrary(dep);
        gif2webp.addConfigHeader(config);
        gif2webp.addIncludePath(config_wrapper);
        gif2webp.addIncludePath(upstream.path("."));
        gif2webp.addIncludePath(upstream.path("src"));
        gif2webp.addCSourceFiles(.{
            .root = upstream.path(""),
            .files = &.{ "examples/gif2webp.c", "examples/gifdec.c" },
            .flags = ci.cflags,
        });
        const install_gif2webp = b.addInstallArtifact(gif2webp, .{ .dest_dir = .{ .override = target_bin_dir } });

        // Create archive
        const archive = zbh.Archive.create(b, archive_root, platform.is_windows, install_path);
        archive.step.dependOn(&install_sharpyuv.step);
        archive.step.dependOn(&install_webp.step);
        archive.step.dependOn(&install_demux.step);
        archive.step.dependOn(&install_mux.step);
        archive.step.dependOn(&install_headers.step);
        archive.step.dependOn(&install_sharpyuv_headers.step);
        for (&exe_steps) |exe_step| {
            archive.step.dependOn(&exe_step.step);
        }
        archive.step.dependOn(&install_gif2webp.step);
        ci_step.dependOn(&archive.step);
    }
}
