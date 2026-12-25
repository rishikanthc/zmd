const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ---- the library ----
    const zmd_mod = b.addModule("zmd", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

    // The template language (src/template, a port of knap). Its regex filters use PCRE2 (C).
    const template_mod = b.addModule("template", .{ .root_source_file = b.path("src/template/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addPcre2(b, template_mod);

    // The `zmd` command line, including `zmd template`.
    const strip = b.option(bool, "strip", "Strip debug info from the zmd executable (release archives use this)");
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zmd", .module = zmd_mod },
            .{ .name = "template", .module = template_mod },
        },
    });
    cli_mod.addOptions("build_options", templateOptions(b, true));
    const cli = b.addExecutable(.{ .name = "zmd", .root_module = cli_mod });
    b.installArtifact(cli);

    if (b.isRoot()) {
        // Documentation uses the library's HTML extension API, not a second parser.
        const docs_renderer = b.addExecutable(.{ .name = "zmd-docs-render", .root_module = b.createModule(.{
            .root_source_file = b.path("docs/site/render.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmd", .module = zmd_mod }},
        }) });
        b.step("docs-render", "Build the documentation HTML renderer").dependOn(&b.addInstallArtifact(docs_renderer, .{}).step);
    }

    // Static library with the C ABI (include/zmd.h). No libc at build time:
    // malloc/free resolve against the app at link time.
    // The template engine (include/zmd_template.h) bundles PCRE2 (C), so it needs libc
    // headers at build time. -Dtemplates=false builds the Markdown-only library.
    const with_templates = b.option(bool, "templates", "Include the template engine C API (default: true)") orelse true;
    const ios_sysroot = b.option([]const u8, "ios-sysroot", "iOS SDK path for the iOS slices' libc headers (default: Zig's bundled Darwin headers)");
    // On non-Apple targets Zig adds no libc headers unless asked, so request them
    // for PCRE2. A static archive never bundles libc, so this only adds headers.
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = with_templates and !target.result.os.tag.isDarwin(),
    });
    lib_mod.addOptions("build_options", templateOptions(b, with_templates));
    if (with_templates) addPcre2(b, lib_mod);
    const lib = b.addLibrary(.{ .name = "zmd", .linkage = .static, .root_module = lib_mod });
    b.installArtifact(lib);
    b.installFile("include/zmd.h", "include/zmd.h");
    b.installFile("include/zmd_template.h", "include/zmd_template.h");

    // C test against the header + static lib.
    const ctest_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    ctest_mod.addCSourceFile(.{ .file = b.path("tests/c_api_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
    ctest_mod.addIncludePath(b.path("include"));
    ctest_mod.linkLibrary(lib);
    const ctest = b.addExecutable(.{ .name = "c_api_test", .root_module = ctest_mod });

    // C test of the template engine API.
    const ctpl_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    ctpl_mod.addCSourceFile(.{ .file = b.path("tests/c_tpl_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
    ctpl_mod.addIncludePath(b.path("include"));
    ctpl_mod.linkLibrary(lib);
    const ctpl = b.addExecutable(.{ .name = "c_tpl_test", .root_module = ctpl_mod });

    // Apple slices for the XCFramework (see scripts/make-xcframework.sh).
    const apple = b.step("apple", "Build static libs for macOS, iOS and the iOS simulator");
    const slices = [_]struct { name: []const u8, query: std.Target.Query }{
        .{ .name = "macos-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } } },
        .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } } },
        .{ .name = "ios-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .os_version_min = .{ .semver = .{ .major = 16, .minor = 0, .patch = 0 } } } },
        .{ .name = "ios-sim-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator, .os_version_min = .{ .semver = .{ .major = 16, .minor = 0, .patch = 0 } } } },
        .{ .name = "ios-sim-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .ios, .abi = .simulator, .os_version_min = .{ .semver = .{ .major = 16, .minor = 0, .patch = 0 } } } },
    };
    for (slices) |sl| {
        const resolved = b.resolveTargetQuery(sl.query);
        const slice_mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = resolved,
            .optimize = .ReleaseFast,
            .strip = true,
        });
        // PCRE2's C sources need libc headers. Zig doesn't add any for iOS targets, so use
        // the iOS SDK when given, else Zig's bundled Darwin headers (enough for PCRE2).
        const is_ios = sl.query.os_tag.? == .ios;
        slice_mod.addOptions("build_options", templateOptions(b, with_templates));
        if (with_templates) {
            addPcre2(b, slice_mod);
            if (is_ios) slice_mod.addSystemIncludePath(if (ios_sysroot) |root|
                .{ .cwd_relative = b.fmt("{s}/usr/include", .{root}) }
            else
                std.Build.LazyPath.zig_lib.path(b, "libc/include/any-darwin-any"));
        }
        const slib = b.addLibrary(.{ .name = "zmd", .linkage = .static, .root_module = slice_mod });
        apple.dependOn(&b.addInstallFileWithDir(slib.getEmittedBin(), .{ .custom = b.fmt("apple/{s}", .{sl.name}) }, "libzmd.a").step);
    }

    // Fuzzer: ReleaseSafe keeps bounds and overflow checks on.
    const fuzz = b.addExecutable(.{ .name = "zmd-fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/fuzz.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseSafe }) }},
    }) });
    b.step("fuzz", "Build the fuzzer (zig-out/bin/zmd-fuzz)").dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    // Edit fuzzer: random edits on live documents, each checked against a
    // full parse (src/incremental.zig).
    const fuzz_edit = b.addExecutable(.{ .name = "zmd-fuzz-edit", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/fuzz_edit.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseSafe }) }},
    }) });
    b.step("fuzz-edit", "Build the edit fuzzer (zig-out/bin/zmd-fuzz-edit)").dependOn(&b.addInstallArtifact(fuzz_edit, .{}).step);
    // Canvas fuzzer: random canvases round-tripped through the Markdown
    // file and JSON Canvas forms; mutated layouts thrown at the decoder.
    const fuzz_canvas = b.addExecutable(.{ .name = "zmd-fuzz-canvas", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/fuzz_canvas.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .safe }) }},
    }) });
    b.step("fuzz-canvas", "Build the canvas fuzzer (zig-out/bin/zmd-fuzz-canvas)").dependOn(&b.addInstallArtifact(fuzz_canvas, .{}).step);
    const repro_edit = b.addExecutable(.{ .name = "zmd-repro-edit", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/repro_edit.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .Debug }) }},
    }) });
    b.step("repro-edit", "Build zig-out/bin/zmd-repro-edit").dependOn(&b.addInstallArtifact(repro_edit, .{}).step);

    // Reference wasm shim for a canvas app (Examples/canvas-wasm): proves
    // zmd.canvas builds freestanding; smoke.mjs drives it from Node.
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .simd128, .bulk_memory, .nontrapping_fptoint, .sign_ext }),
    });
    const wasm_opt: std.builtin.OptimizeMode = if (optimize == .debug) .small else optimize;
    const canvas_wasm = b.addExecutable(.{ .name = "zmd-canvas", .root_module = b.createModule(.{
        .root_source_file = b.path("Examples/canvas-wasm/canvas.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
        .strip = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = wasm_target, .optimize = wasm_opt }) }},
    }) });
    canvas_wasm.entry = .disabled;
    canvas_wasm.rdynamic = true;
    const install_canvas_wasm = b.addInstallArtifact(canvas_wasm, .{});
    b.step("canvas-wasm", "Build the reference canvas wasm module (zig-out/bin/zmd-canvas.wasm)").dependOn(&install_canvas_wasm.step);
    const smoke = b.addSystemCommand(&.{ "node", "Examples/canvas-wasm/smoke.mjs" });
    smoke.addArtifactArg(canvas_wasm);
    b.step("test-canvas-wasm", "Build the canvas wasm module and run its Node smoke test").dependOn(&smoke.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize }) });
    const test_step = b.step("test", "Run unit tests and the C API test");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(ctest).step);
    if (with_templates) test_step.dependOn(&b.addRunArtifact(ctpl).step);

    // ---- template language tests ----
    const template_test_mod = b.createModule(.{
        .root_source_file = b.path("src/template/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPcre2(b, template_test_mod);
    const template_tests = b.addTest(.{ .root_module = template_test_mod });
    const template_test_step = b.step("test-template", "Run the template engine tests");
    template_test_step.dependOn(&b.addRunArtifact(template_tests).step);
    if (with_templates) test_step.dependOn(template_test_step);

    // ---- md4c (C), for benchmarking and conformance comparison ----
    // Lazy, and only requested when zmd is the root project: packages that
    // depend on zmd never fetch it.
    if (!b.isRoot()) return;
    const md4c_dep = b.lazyDependency("md4c", .{}) orelse return;
    const md4c_mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    md4c_mod.addCSourceFiles(.{
        .root = md4c_dep.path("src"),
        .files = &.{ "md4c.c", "md4c-html.c", "entity.c" },
        .flags = &.{ "-O3", "-DNDEBUG" },
    });
    md4c_mod.addIncludePath(md4c_dep.path("src"));
    const md4c = b.addLibrary(.{ .name = "md4c", .root_module = md4c_mod, .linkage = .static });

    const md4c_cli_mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    md4c_cli_mod.addCSourceFiles(.{ .root = md4c_dep.path("md2html"), .files = &.{ "md2html.c", "cmdline.c" }, .flags = &.{ "-DMD_VERSION_MAJOR=0", "-DMD_VERSION_MINOR=5", "-DMD_VERSION_RELEASE=2" } });
    md4c_cli_mod.addIncludePath(md4c_dep.path("src"));
    md4c_cli_mod.linkLibrary(md4c);
    const md4c_cli = b.addExecutable(.{ .name = "md4c-md2html", .root_module = md4c_cli_mod });

    // ---- typing benchmark: a keystroke, full vs incremental re-parse ----
    const typing = b.addExecutable(.{ .name = "zmd-typing", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/typing.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .imports = &.{.{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseFast }) }},
    }) });
    b.step("bench-typing", "Build the typing benchmark (zig-out/bin/zmd-typing FILES)").dependOn(&b.addInstallArtifact(typing, .{}).step);

    // ---- benchmark ----
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zmd", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseFast }) },
        },
    });
    bench_mod.linkLibrary(md4c);
    const bench = b.addExecutable(.{ .name = "zmd-bench", .root_module = bench_mod });

    const tools = b.step("tools", "Build benchmark + conformance tools");
    for ([_]*std.Build.Step.Compile{ md4c_cli, bench }) |exe| {
        tools.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}

/// Compile the vendored PCRE2 (third_party/pcre2, 8-bit, UTF) into `mod`, so the
/// static libraries ship it too.
fn addPcre2(b: *std.Build, mod: *std.Build.Module) void {
    mod.addCSourceFiles(.{
        .root = b.path("third_party/pcre2"),
        .files = &.{
            "pcre2_auto_possess.c", "pcre2_chartables.c", "pcre2_chkdint.c",      "pcre2_compile.c",
            "pcre2_config.c",       "pcre2_context.c",    "pcre2_convert.c",      "pcre2_dfa_match.c",
            "pcre2_error.c",        "pcre2_extuni.c",     "pcre2_find_bracket.c", "pcre2_maketables.c",
            "pcre2_match.c",        "pcre2_match_data.c", "pcre2_newline.c",      "pcre2_ord2utf.c",
            "pcre2_pattern_info.c", "pcre2_script_run.c", "pcre2_serialize.c",    "pcre2_string_utils.c",
            "pcre2_study.c",        "pcre2_substitute.c", "pcre2_substring.c",    "pcre2_tables.c",
            "pcre2_ucd.c",          "pcre2_valid_utf.c",  "pcre2_xclass.c",
        },
        .flags = &.{
            "-O2",               "-DHAVE_CONFIG_H",   "-DPCRE2_CODE_UNIT_WIDTH=8", "-DSUPPORT_UNICODE",
            "-DPCRE2_STATIC",    "-DHAVE_STDINT_H=1", "-DHAVE_INTTYPES_H=1",       "-DHAVE_MEMMOVE=1",
            "-DHAVE_STRERROR=1",
        },
    });
    mod.addIncludePath(b.path("third_party/pcre2"));
}

fn templateOptions(b: *std.Build, enabled: bool) *std.Build.Step.Options {
    const o = b.addOptions();
    o.addOption(bool, "templates", enabled);
    o.addOption([]const u8, "version", @import("build.zig.zon").version);
    return o;
}
