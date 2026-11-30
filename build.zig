const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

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

    const module_options: RekordlibModule = .{
        .target = target,
        .optimize = optimize,
        .mode = onelibrary_mode,
        .c = onelibrary_translate.createModule(),
        .options = onelibrary_options.createModule(),
    };
    const rekordlib = b.addModule("rekordlib", module_options.create(b, null));
    module_options.addSqlcipher(b, rekordlib, null);

    // Compiled for its documentation alone: Zig consumers import the module,
    // and the installed `rekordlib` library is the C API below.
    const lib = b.addLibrary(.{
        .name = "rekordlib",
        .root_module = rekordlib,
    });

    const install_docs = b.addInstallDirectory(.{
        .source_dir = lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation");
    docs_step.dependOn(&install_docs.step);

    const rekordlib_pic = b.createModule(module_options.create(b, true));
    module_options.addSqlcipher(b, rekordlib_pic, true);
    const c_header = b.addTranslateC(.{
        .root_source_file = b.path("include/rekordlib.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_header_mod = c_header.createModule();
    const c_api = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
        .imports = &.{
            .{ .name = "rekordlib", .module = rekordlib_pic },
            .{ .name = "rekordlib_h", .module = c_header_mod },
        },
    });
    const c_lib = b.addLibrary(.{
        .name = "rekordlib",
        .linkage = .static,
        .root_module = c_api,
    });
    c_lib.bundle_compiler_rt = true;
    c_lib.bundle_ubsan_rt = true;
    c_lib.installHeader(b.path("include/rekordlib.h"), "rekordlib.h");
    c_lib.installHeader(b.path("include/rekordlib_settings.h"), "rekordlib_settings.h");
    b.installArtifact(c_lib);

    // The header depends on the setting types alone, so the generator runs
    // on the host without SQLCipher, whatever the target and backend.
    const host_options = b.addOptions();
    host_options.addOption(OneLibraryMode, "onelibrary", .off);
    const host_module_options: RekordlibModule = .{
        .target = b.graph.host,
        .optimize = .Debug,
        .mode = .off,
        .c = b.addTranslateC(.{
            .root_source_file = b.path(onelibrary_c_header),
            .target = b.graph.host,
            .optimize = .Debug,
        }).createModule(),
        .options = host_options.createModule(),
    };
    const gen_settings = b.addExecutable(.{
        .name = "gen_c_settings",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_c_settings.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{.{
                .name = "rekordlib",
                .module = b.createModule(host_module_options.create(b, null)),
            }},
        }),
    });
    const update_settings_header = b.addUpdateSourceFiles();
    update_settings_header.addCopyFileToSource(
        b.addRunArtifact(gen_settings).captureStdOut(.{}),
        "include/rekordlib_settings.h",
    );
    const settings_header_step = b.step("c-settings-header", "Regenerate include/rekordlib_settings.h");
    settings_header_step.dependOn(&update_settings_header.step);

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

    const src_tests = b.addTest(.{
        .root_module = rekordlib,
    });
    test_step.dependOn(&b.addRunArtifact(src_tests).step);

    const c_api_test_mod = b.createModule(.{
        .root_source_file = b.path("test/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "rekordlib_h", .module = c_header_mod }},
    });
    c_api_test_mod.linkLibrary(c_lib);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = c_api_test_mod })).step);

    inline for (.{ "c_api_smoke.c", "c_api_smoke.cpp" }) |source| {
        const smoke_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        smoke_mod.addCSourceFile(.{
            .file = b.path("test/" ++ source),
            .flags = &.{ "-Wall", "-Wextra", "-Werror", "-pedantic" },
        });
        smoke_mod.linkLibrary(c_lib);
        const smoke = b.addExecutable(.{ .name = source, .root_module = smoke_mod });
        const run_smoke = b.addRunArtifact(smoke);
        run_smoke.addDirectoryArg(b.path("testdata/complete_export/demo_tracks"));
        run_smoke.expectExitCode(0);
        test_step.dependOn(&run_smoke.step);
    }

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

/// What the `rekordlib` module is built from, so the C API can build a
/// second, position-independent instance of it.
const RekordlibModule = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    mode: OneLibraryMode,
    c: *std.Build.Module,
    options: *std.Build.Module,

    fn create(m: RekordlibModule, b: *std.Build, pic: ?bool) std.Build.Module.CreateOptions {
        return .{
            .root_source_file = b.path("src/root.zig"),
            .target = m.target,
            .optimize = m.optimize,
            .pic = pic,
            .imports = b.graph.arena.dupe(std.Build.Module.Import, &.{
                .{ .name = "c", .module = m.c },
                .{ .name = "options", .module = m.options },
            }) catch @panic("OOM"),
        };
    }

    fn addSqlcipher(m: RekordlibModule, b: *std.Build, module: *std.Build.Module, pic: ?bool) void {
        switch (m.mode) {
            .off => {},
            .@"vendored-sqlcipher" => {
                module.addCSourceFile(.{
                    .file = b.path("vendor/sqlcipher/rl_sqlcipher.c"),
                    .flags = &sqlcipher_flags,
                });
                module.link_libc = true;
                module.addObject(b.addObject(.{
                    .name = "rl_pbkdf2",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("src/pbkdf2_object.zig"),
                        .target = m.target,
                        .optimize = if (m.optimize == .debug) .safe else m.optimize,
                        .pic = pic,
                    }),
                }));
            },
            .@"system-sqlcipher" => {
                module.link_libc = true;
                module.linkSystemLibrary("sqlcipher", .{});
            },
        }
    }
};

const OneLibraryMode = enum { off, @"vendored-sqlcipher", @"system-sqlcipher" };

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
