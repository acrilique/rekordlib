const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const OneLibraryMode = enum { off, @"vendored-sqlcipher", @"system-sqlcipher" };
    const onelibrary_mode = b.option(
        OneLibraryMode,
        "onelibrary",
        "OneLibrary store backend: vendored-sqlcipher (default; rl_-prefixed SQLCipher amalgamation, which embeds SQLite, via zig cc), system-sqlcipher (consumer-provided), or off",
    ) orelse .@"vendored-sqlcipher";

    const onelibrary_options = b.addOptions();
    onelibrary_options.addOption(OneLibraryMode, "onelibrary", onelibrary_mode);

    // The vendored-sqlcipher build renames every sqlite3_/sqlcipher_ export to rl_*;
    // the system-sqlcipher build binds the consumer's own unprefixed SQLCipher.
    const onelibrary_c_header = switch (onelibrary_mode) {
        .@"system-sqlcipher" => "vendor/sqlcipher/sqlite3.h",
        .off, .@"vendored-sqlcipher" => "vendor/sqlcipher/rl_sqlite3.h",
    };
    const onelibrary_translate = b.addTranslateC(.{
        .root_source_file = b.path(onelibrary_c_header),
        .target = target,
        .optimize = optimize,
    });

    // The library is one module: every file reaches the others by relative
    // import (see `src/root.zig`); only the translated C API and the build
    // options enter as module imports.
    const rekordlib = b.addModule("rekordlib", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c", .module = onelibrary_translate.createModule() },
            .{ .name = "options", .module = onelibrary_options.createModule() },
        },
    });
    switch (onelibrary_mode) {
        .off => {},
        .@"vendored-sqlcipher" => {
            rekordlib.addCSourceFile(.{
                .file = b.path("vendor/sqlcipher/rl_sqlcipher.c"),
                .flags = &sqlcipher_flags,
            });
            rekordlib.link_libc = true;
        },
        .@"system-sqlcipher" => {
            rekordlib.link_libc = true;
            rekordlib.linkSystemLibrary("sqlcipher", .{});
        },
    }

    const lib = b.addLibrary(.{
        .name = "rekordlib",
        .root_module = rekordlib,
    });

    b.installArtifact(lib);

    const install_docs = b.addInstallDirectory(.{
        .source_dir = lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation");
    docs_step.dependOn(&install_docs.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("test/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rekordlib", .module = rekordlib },
        },
    });

    // `test/usage.zig` checks the document's snippets against its own.
    test_mod.addAnonymousImport("usage_md", .{ .root_source_file = b.path("docs/USAGE.md") });

    const tests = b.addTest(.{
        .root_module = test_mod,
    });

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    // Tests of private declarations live next to them in `src/`.
    const src_tests = b.addTest(.{
        .root_module = rekordlib,
    });
    test_step.dependOn(&b.addRunArtifact(src_tests).step);

    // Symbol-prefix verification for the vendored amalgamation: every defined
    // global in the compiled object must be rl_-prefixed, so the vendored
    // SQLCipher cannot collide with a consumer-embedded one. Runs
    // only via `zig build onelibrary-symbols` (needs python3 + nm), so `zig build
    // test` stays host-tool free; run it when regenerating the rename
    // artifacts from a new upstream.
    const onelibrary_symbols_step = b.step("onelibrary-symbols", "Verify rl_ symbol prefixing of the vendored SQLCipher object");
    if (onelibrary_mode == .@"vendored-sqlcipher") {
        const obj_mod = b.createModule(.{
            .target = b.graph.host,
            .root_source_file = b.path("vendor/sqlcipher/check_root.zig"),
        });
        obj_mod.addCSourceFile(.{
            .file = b.path("vendor/sqlcipher/rl_sqlcipher.c"),
            .flags = &sqlcipher_flags,
        });
        obj_mod.link_libc = true;
        const obj = b.addObject(.{
            .name = "rl_sqlcipher",
            .root_module = obj_mod,
        });
        const verify = b.addSystemCommand(&.{ "python3", "tools/gen_prefix.py", "--verify" });
        verify.addFileArg(obj.getEmittedBin());
        onelibrary_symbols_step.dependOn(&verify.step);
    }

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/pdb_bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rekordlib", .module = rekordlib },
        },
    });

    const bench_exe = b.addExecutable(.{
        .name = "pdb_bench",
        .root_module = bench_mod,
    });

    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run pdb benchmarks (pass -Doptimize=fast)");
    bench_step.dependOn(&run_bench.step);
}

/// Compile flags for the vendored SQLCipher amalgamation (see
/// vendor/sqlcipher/README.md for the rationale of each).
const sqlcipher_flags = [_][]const u8{
    "-DSQLITE_HAS_CODEC",
    "-DSQLCIPHER_CRYPTO_CUSTOM=rl_sqlcipher_zig_provider_setup",
    "-DSQLITE_EXTRA_INIT=sqlcipher_extra_init",
    "-DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown",
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_TEMP_STORE=2",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLCIPHER_OMIT_DLLMAIN",
    "-DSQLCIPHER_OMIT_LOG_DEVICE",
    "-DSQLCIPHER_OMIT_LOG",
};
