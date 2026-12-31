const std = @import("std");
const Build = std.Build;

const assert = std.debug.assert;

const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const test_filter = b.option([]const u8, "test_filter", "Test filter");

    const openssl_lib_name = b.option([]const u8, "openssl_lib_name", "Open SSL lib name | ssl");
    const openssl_lib_path = b.option(Build.LazyPath, "openssl_lib_path", "OpenSSL lib path | /opt/homebrew/opt/openssl@3/lib");
    const openssl_include_path = b.option(Build.LazyPath, "openssl_include_path", "OpenSSL include path | /opt/homebrew/opt/openssl@3/include");

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseSafe
    });

    const translate_c = b.dependency("translate_c", .{});

    // lz4
    const liblz4 = buildLibLz4(b, target, optimize);
    const trans_liblz4: Translator = .init(translate_c, .{
        .c_source_file = b.path("deps/lz4/lib/lz4.h"),
        .target = target,
        .optimize = optimize,
    });
    trans_liblz4.linkLibrary(liblz4);

    // zstd
    const libzstd = buildLibZstd(b, target, optimize);
    const trans_libzstd: Translator = .init(translate_c, .{
        .c_source_file = b.path("deps/zstd/lib/zstd.h"),
        .target = target,
        .optimize = optimize,
    });
    trans_libzstd.linkLibrary(libzstd);

    // openssl
    const trans_libopenssl: Translator = .init(translate_c, .{
        .c_source_file = b.addWriteFiles().add("c.h", 
            \\ #include <openssl/ssl.h>
            \\ #include <openssl/err.h>
        ),
        .target = target,
        .optimize = optimize,
    });

    if (openssl_include_path) |path| {
        trans_libopenssl.addIncludePath(path);
    }

    if (openssl_lib_path) |path| {
        trans_libopenssl.mod.addLibraryPath(path);
    }

    trans_libopenssl.mod.link_libc = true;
    trans_libopenssl.mod.linkSystemLibrary(openssl_lib_name orelse "ssl", .{});
    trans_libopenssl.mod.linkSystemLibrary("crypto", .{});

    // ssl
    const ssl_module = b.createModule(.{
        .root_source_file = b.path("src/ssl/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "openssl", .module = trans_libopenssl.mod },
        },
    });
    const ssl_tests = b.addTest(.{
        .root_module = ssl_module,
        .filters = if (test_filter) |filter| &.{filter} else &.{}
    });
    const run_ssl_tests = b.addRunArtifact(ssl_tests);

    const phantom = b.dependency("phantom", .{
        .target = target,
        .optimize = optimize,
    });

    const zity = b.dependency("zity", .{
        .target = target,
        .release = optimize != .debug,
    });

    // Main
    const exe = b.addExecutable(.{
        .name = "ergo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .debug,
            .imports = &.{
                .{ .name = "ssl", .module = ssl_module },
                .{ .name = "lz4", .module = trans_liblz4.mod },
                .{ .name = "zstd", .module = trans_libzstd.mod },
                .{ .name = "phantom", .module = phantom.module("phantom")},
                .{ .name = "zity", .module = zity.module("zity")},
            },
        }),
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    // Main test
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = if (test_filter) |filter| &.{filter} else &.{}
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);
    // Integration tests launch zig-out/bin/ergo; install the current build first.
    run_exe_tests.step.dependOn(b.getInstallStep());
    // run_exe_tests.stdio = .inherit;
    const test_step = b.step("test", "Run tests");

    test_step.dependOn(b.getInstallStep());
    test_step.dependOn(&run_ssl_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Test conn
    const debug_exe = b.addExecutable(.{
        .name = "debug ergo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("debug.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    debug_exe.root_module.addImport("ssl", ssl_module);
    debug_exe.root_module.addImport("phantom", phantom.module("phantom"));

    b.installArtifact(debug_exe);

    const debug_step = b.step("debug", "Run the app in debug mode");
    const debug_cmd = b.addRunArtifact(debug_exe);
    debug_step.dependOn(&debug_cmd.step);
    debug_cmd.step.dependOn(b.getInstallStep());

    debug_cmd.addPassthruArgs();

    // WAL logger util
    const wal_logger = b.addExecutable(.{
        .name = "wal_logger",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/wal_logger.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_wal_logger = b.addRunArtifact(wal_logger);
    
    run_wal_logger.addPassthruArgs();

    const wal_logger_step = b.step("wal-logger", "Run the WAL logger utility");
    wal_logger_step.dependOn(&run_wal_logger.step);
}

fn buildLibLz4(
b: *std.Build,
target: std.Build.ResolvedTarget,
optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    mod.addCSourceFiles(.{
        .root = b.path("deps/lz4/lib"),
        .files = &.{ "lz4.c" },
        .flags = &[_][]const u8{"-std=c99"},
    });

    const lib = b.addLibrary(.{
        .name = "lz4",
        .root_module = mod,
    });

    lib.installHeader(b.path("deps/lz4/lib/lz4.h"), "lz4/lz4.h");

    return lib;
}

fn buildLibZstd(
b: *std.Build,
target: std.Build.ResolvedTarget,
optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    mod.addCSourceFiles(.{
        .root = b.path("deps/zstd/lib"),
        .files = &.{
            "common/debug.c",
            "common/entropy_common.c",
            "common/error_private.c",
            "common/fse_decompress.c",
            "common/pool.c",
            "common/threading.c",
            "common/xxhash.c",
            "common/zstd_common.c",
            "compress/fse_compress.c",
            "compress/hist.c",
            "compress/huf_compress.c",
            "compress/zstd_compress.c",
            "compress/zstd_compress_literals.c",
            "compress/zstd_compress_sequences.c",
            "compress/zstd_compress_superblock.c",
            "compress/zstd_double_fast.c",
            "compress/zstd_fast.c",
            "compress/zstd_lazy.c",
            "compress/zstd_ldm.c",
            "compress/zstd_opt.c",
            "compress/zstd_preSplit.c",
            "compress/zstdmt_compress.c",
            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = &[_][]const u8{"-std=c99"},
    });

    mod.addAssemblyFile(b.path("deps/zstd/lib/decompress/huf_decompress_amd64.S"));

    const lib = b.addLibrary(.{
        .name = "zstd",
        .root_module = mod,
    });

    lib.installHeader(b.path("deps/zstd/lib/zstd.h"), "zstd/zstd.h");

    return lib;
}
