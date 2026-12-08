const std = @import("std");

/// Example programs under `examples/`, compiled to WebAssembly and used as
/// fixtures by the integration tests and the statistics tool.
const zig_examples = [_]struct {
    name: []const u8,
    root: []const u8,
    /// A pure-Zig file holding the example's logic. The tests compile it
    /// natively and use it as the reference the Udon run is compared with.
    core: ?[]const u8 = null,
    /// Size by default; speed where the example is a benchmark.
    optimize: std.builtin.OptimizeMode = .ReleaseSmall,
    /// An ordinary program with a `main`, built for `wasm32-wasi`, rather
    /// than a freestanding module that exports Udon events.
    wasi: bool = false,
    /// `__udon_meta` JSON kept beside the source instead of in the module.
    meta: ?[]const u8 = null,
}{
    .{ .name = "wasm-bench", .root = "examples/wasm-bench/main.zig" },
    .{ .name = "udon-orbit", .root = "examples/udon-orbit/main.zig" },
    .{ .name = "pi", .root = "examples/pi/main.zig", .core = "examples/pi/core.zig" },
    .{ .name = "mandelbrot", .root = "examples/mandelbrot/main.zig", .core = "examples/mandelbrot/core.zig" },
    .{ .name = "image-codec", .root = "examples/image-codec/main.zig", .core = "examples/image-codec/core.zig" },
    .{ .name = "ragdoll", .root = "examples/ragdoll/main.zig", .core = "examples/ragdoll/core.zig" },
    .{ .name = "blockfall", .root = "examples/blockfall/main.zig", .core = "examples/blockfall/core.zig" },
    .{ .name = "bench-zig", .root = "examples/bench/zig/main.zig", .optimize = .ReleaseFast },
    .{ .name = "sort-bench-zig", .root = "examples/sort-bench/zig/main.zig", .optimize = .ReleaseFast },
    .{ .name = "grid-bench", .root = "examples/grid-bench/main.zig", .core = "examples/grid-bench/core.zig", .optimize = .ReleaseFast },
    .{ .name = "wasi-hello", .root = "examples/wasi-hello/main.zig", .wasi = true },
    // The language packs' `conformance/julia` reference, and the Unity
    // Julia gallery's lane until the packs' own lanes are generated
    // (`zig build unity -Dlangpacks=…`).
    .{ .name = "julia-reference", .root = "sdk/conformance/reference/julia.zig", .optimize = .ReleaseFast, .meta = "sdk/conformance/reference/julia.meta.json" },
};

const std_bench_workloads = [_][]const u8{
    "poly-matmul",
    "poly-stencil",
    "embench-crc32",
    "embench-sha256",
    "embench-fsm",
    "coremark-list",
    "algo-sort",
    "algo-dijkstra",
    "clbg-nbody",
    "clbg-bintree",
    "int64-mont",
    "vm-dispatch",
    "lz-codec",
    "kmp-search",
};

/// Rust examples (Cargo workspace members). Only built with `-Drust`.
const rust_examples = [_]struct {
    name: []const u8,
    artifact: []const u8,
    /// Built for `wasm32-wasip1` (needs that target installed) instead of
    /// the workspace's freestanding default.
    wasi: bool = false,
}{
    .{ .name = "wasm-bench-rs", .artifact = "wasm_bench_rs.wasm" },
    .{ .name = "wasm-bench-alloc-rs", .artifact = "wasm_bench_alloc_rs.wasm" },
    .{ .name = "udon-orbit-rs", .artifact = "udon_orbit_rs.wasm" },
    .{ .name = "bench-rs", .artifact = "bench_rs.wasm" },
    .{ .name = "sort-bench-rs", .artifact = "sort_bench_rs.wasm" },
    .{ .name = "grid-bench-rs", .artifact = "grid_bench_rs.wasm" },
    .{ .name = "bench-wasi-rs", .artifact = "bench_wasi_rs.wasm", .wasi = true },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_rust = b.option(bool, "rust", "Also build and test the Rust examples (needs cargo and the wasm32v1-none target)") orelse false;
    const with_mruby = b.option(bool, "mruby", "Also build and run the mruby interpreter benchmark (needs make, ruby with rake, a host C compiler and git)") orelse false;
    const linux_wasm = b.option([]const u8, "linux", "Path to a vmlinux.wasm (examples/linux): also translate it and boot it as far as one thread goes");
    const with_rhai = b.option(bool, "rhai", "Also build and run the Rhai interpreter benchmark (needs cargo, the wasm32-wasip1 target and the rhai crate)") orelse false;
    const langpacks = b.option([]const u8, "langpacks", "Julia gallery lanes from sdk/packs and examples/langpacks (comma-separated ids or \"all\")");
    const langpack_dirs = b.option([]const u8, "langpack-dirs", "`zig build unity`: also write Julia gallery lanes for the packs in these directories (comma separated; a pack or a directory of packs)");

    // ---- library modules ----
    const test_nodes = resolveTestCatalog(b);
    const wasm_mod = b.addModule("wasm", .{ .root_source_file = b.path("src/wasm/root.zig"), .target = target });
    const udon_mod = b.addModule("udon", .{ .root_source_file = b.path("src/udon/root.zig"), .target = target });
    udon_mod.addAnonymousImport("test_nodes", .{
        .root_source_file = test_nodes orelse b.addWriteFiles().add("missing-catalog", ""),
    });
    const translator_mod = b.addModule("translator", .{
        .root_source_file = b.path("src/translator/root.zig"),
        .target = target,
        .imports = &.{ .{ .name = "wasm", .module = wasm_mod }, .{ .name = "udon", .module = udon_mod } },
    });
    const lib_mod = b.addModule("wasdon_zig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "wasm", .module = wasm_mod },
            .{ .name = "udon", .module = udon_mod },
            .{ .name = "translator", .module = translator_mod },
        },
    });

    // Turns the Linux kernel into the Unity example's program. Shared by the
    // CLI's hidden `linux-boot` subcommand, `zig build unity` and the tests.
    const linux_boot = b.createModule(.{
        .root_source_file = b.path("tools/linux_boot.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wasdon_zig", .module = lib_mod }},
    });
    linux_boot.addAnonymousImport("vmlinux.udon_meta.json", .{ .root_source_file = b.path("examples/linux/vmlinux.udon_meta.json") });

    // ---- CLI ----
    const build_options = b.addOptions();
    const version = b.option([]const u8, "version", "Version the CLI reports (default: the checked-out vX.Y.Z tag, else 0.0.0-dev)") orelse tagVersion(b);
    build_options.addOption([]const u8, "version", version);
    const exe = b.addExecutable(.{
        .name = "wasdon_zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "wasdon_zig", .module = lib_mod }, .{ .name = "linux_boot", .module = linux_boot } },
        }),
    });
    exe.root_module.addOptions("build_options", build_options);
    b.installArtifact(exe);
    b.getInstallStep().dependOn(&b.addInstallBinFile(exe.getEmittedBin(), if (target.result.os.tag == .windows) "wasdon.exe" else "wasdon").step);
    b.installDirectory(.{ .source_dir = b.path("sdk"), .install_dir = .prefix, .install_subdir = "share/wasdon", .exclude_extensions = &.{".pyc"} });
    inline for (.{ "NodeCatalog.csproj", "CompiledRegistries.cs", "SourceRegistries.cs", "Program.cs", "global.json", "packages.lock.json" }) |file| {
        b.installFile("tools/node-catalog/" ++ file, "share/wasdon/node-catalog/" ++ file);
    }
    const version_file = b.addWriteFiles().add("VERSION", b.fmt("{s}\n", .{version}));
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(version_file, .prefix, "share/wasdon/VERSION").step);
    b.installDirectory(.{ .source_dir = b.path("skills"), .install_dir = .prefix, .install_subdir = "share/wasdon/skills" });
    const run_cmd = b.addSystemCommand(&.{b.getInstallPath(.bin, if (target.result.os.tag == .windows) "wasdon.exe" else "wasdon")});
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the CLI (arguments after --)").dependOn(&run_cmd.step);

    // ---- example WASM modules ----
    // MVP plus the post-MVP features the translator lowers cheaply: bulk
    // memory copies/fills become single externs, the others a few
    // instructions (docs/producer_guide.md §1).
    const wasm_features = std.Target.wasm.featureSet(&.{ .bulk_memory_opt, .sign_ext, .nontrapping_fptoint, .mutable_globals });
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = wasm_features,
    });
    const wasi_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = wasm_features,
    });
    const examples_step = b.step("examples", "Build the example WASM modules into zig-out/wasm/");
    const core_tests = b.step("test-example-cores", "Run the native unit tests of the examples' logic");

    // The integration tests and the statistics tool share one module that
    // embeds every example binary by name.
    const fixtures = b.createModule(.{
        .root_source_file = b.path("test/fixtures.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wasdon_zig", .module = lib_mod }},
    });
    const options = b.addOptions();
    options.addOption(bool, "with_rust", with_rust);
    options.addOption(bool, "with_rhai", with_rhai);
    options.addOption(bool, "with_mruby", with_mruby);
    options.addOption(bool, "with_linux", linux_wasm != null);
    fixtures.addOptions("build_options", options);
    // The UdonSharp side of the benchmark is Udon Assembly already.
    fixtures.addAnonymousImport("bench-usharp.uasm", .{ .root_source_file = b.path("examples/bench/usharp/UdonBench.uasm") });

    // Udon bindings shared by the examples.
    const udon_api = b.createModule(.{ .root_source_file = b.path("examples/udon/udon.zig"), .target = wasm_target, .optimize = .ReleaseSmall });

    for (zig_examples) |ex| {
        const wasm_exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(ex.root),
                .target = if (ex.wasi) wasi_target else wasm_target,
                .optimize = ex.optimize,
                .imports = if (ex.wasi) &.{} else &.{.{ .name = "udon", .module = udon_api }},
            }),
        });
        if (ex.wasi) {
            // The default megabytes of stack would all be allocated as
            // Udon memory.
            wasm_exe.stack_size = 64 * 1024;
        } else {
            wasm_exe.entry = .disabled;
            wasm_exe.rdynamic = true;
        }
        examples_step.dependOn(&b.addInstallArtifact(wasm_exe, .{ .dest_dir = .{ .override = .{ .custom = "wasm" } } }).step);
        fixtures.addAnonymousImport(b.fmt("{s}.wasm", .{ex.name}), .{ .root_source_file = wasm_exe.getEmittedBin() });
        if (ex.meta) |meta| fixtures.addAnonymousImport(b.fmt("{s}.meta.json", .{ex.name}), .{ .root_source_file = b.path(meta) });
        if (ex.core) |core| {
            const core_mod = b.createModule(.{ .root_source_file = b.path(core), .target = target, .optimize = optimize });
            fixtures.addImport(b.fmt("{s}-core", .{ex.name}), core_mod);
            core_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = core_mod })).step);
        }
    }

    const wasm_input = b.createModule(.{ .root_source_file = b.path("examples/std-bench/input.zig") });
    const native_input = b.createModule(.{ .root_source_file = b.path("examples/std-bench/input.zig") });
    for (std_bench_workloads) |workload| {
        const name = b.fmt("bench-{s}", .{workload});
        const core = b.path(b.fmt("examples/std-bench/{s}/core.zig", .{workload}));
        const wasm_exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/std-bench/main.zig"),
                .target = wasm_target,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "udon", .module = udon_api },
                    .{ .name = "core", .module = b.createModule(.{
                        .root_source_file = core,
                        .imports = &.{.{ .name = "input", .module = wasm_input }},
                    }) },
                },
            }),
        });
        wasm_exe.entry = .disabled;
        wasm_exe.rdynamic = true;
        wasm_exe.stack_size = 32 * 1024;
        examples_step.dependOn(&b.addInstallArtifact(wasm_exe, .{ .dest_dir = .{ .override = .{ .custom = "wasm" } } }).step);
        fixtures.addAnonymousImport(b.fmt("{s}.wasm", .{name}), .{ .root_source_file = wasm_exe.getEmittedBin() });
        fixtures.addImport(b.fmt("{s}-core", .{name}), b.createModule(.{
            .root_source_file = core,
            .imports = &.{.{ .name = "input", .module = native_input }},
        }));
    }

    if (with_rust) {
        const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked", "--quiet" });
        // The WASI programs are not default members of the workspace.
        const cargo_wasi = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked", "--quiet", "--target", "wasm32-wasip1", "-p", "bench-wasi-rs" });
        cargo_wasi.step.dependOn(&cargo.step);
        for (rust_examples) |ex| {
            const copy = b.addWriteFiles();
            copy.step.dependOn(if (ex.wasi) &cargo_wasi.step else &cargo.step);
            const triple = if (ex.wasi) "wasm32-wasip1" else "wasm32v1-none";
            const bin = copy.addCopyFile(b.path(b.fmt("target/{s}/release/{s}", .{ triple, ex.artifact })), ex.artifact);
            fixtures.addAnonymousImport(b.fmt("{s}.wasm", .{ex.name}), .{ .root_source_file = bin });
            examples_step.dependOn(&b.addInstallFileWithDir(bin, .{ .custom = "wasm" }, b.fmt("{s}.wasm", .{ex.name})).step);
        }
    }

    if (with_rhai) {
        // A whole scripting engine: 3 360 functions, a megabyte of
        // WebAssembly. Not part of `-Drust` because of what it downloads
        // and how long it runs.
        const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--quiet", "--target", "wasm32-wasip1", "-p", "rhai-bench" });
        const copy = b.addWriteFiles();
        copy.step.dependOn(&cargo.step);
        const bin = copy.addCopyFile(b.path("target/wasm32-wasip1/release/rhai_bench.wasm"), "rhai_bench.wasm");
        fixtures.addAnonymousImport("rhai-bench-rs.wasm", .{ .root_source_file = bin });
        examples_step.dependOn(&b.addInstallFileWithDir(bin, .{ .custom = "wasm" }, "rhai-bench-rs.wasm").step);
    }

    if (linux_wasm) |path| {
        fixtures.addAnonymousImport("vmlinux.wasm", .{ .root_source_file = .{ .cwd_relative = path } });
        fixtures.addAnonymousImport("vmlinux.udon_meta.json", .{ .root_source_file = b.path("examples/linux/vmlinux.udon_meta.json") });
    }

    if (with_mruby) {
        // mruby's own build system (rake), with `zig cc` as the compiler.
        const make = b.addSystemCommand(&.{ "make", "--quiet", "-C", "examples/mruby-bench" });
        const copy = b.addWriteFiles();
        copy.step.dependOn(&make.step);
        const bin = copy.addCopyFile(b.path("examples/mruby-bench/build/mruby_bench.wasm"), "mruby_bench.wasm");
        fixtures.addAnonymousImport("mruby-bench.wasm", .{ .root_source_file = bin });
        examples_step.dependOn(&b.addInstallFileWithDir(bin, .{ .custom = "wasm" }, "mruby-bench.wasm").step);
    }

    // ---- tests ----
    const test_step = b.step("test", "Run unit and integration tests");
    const missing_catalog_fail = if (test_nodes == null)
        b.addFail("no Udon node catalog found for tests; run `zig build && zig-out/bin/wasdon nodes setup` (requires .NET 8 SDK), export `Library/Wasdon/udon_nodes.txt` from Unity, or pass `-Dtest-catalog=<path>` / `WASDON_NODE_CATALOG=<path>`")
    else
        null;
    const sdk_test = b.addSystemCommand(&.{if (b.graph.host.result.os.tag == .windows) "python" else "python3"});
    sdk_test.addFileArg(b.path("tools/test_sdk.py"));
    sdk_test.addArg(b.getInstallPath(.bin, if (target.result.os.tag == .windows) "wasdon.exe" else "wasdon"));
    sdk_test.step.dependOn(b.getInstallStep());
    b.step("test-sdk", "Test language packs and networked switch templates").dependOn(&sdk_test.step);
    if (missing_catalog_fail) |fail| {
        test_step.dependOn(&fail.step);
    } else {
        for ([_]*std.Build.Module{ wasm_mod, udon_mod, translator_mod, lib_mod, exe.root_module }) |m| {
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
        }
        const integration = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/examples_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "wasdon_zig", .module = lib_mod },
                    .{ .name = "fixtures", .module = fixtures },
                    .{ .name = "linux_boot", .module = linux_boot },
                },
            }),
        });
        // The checked-in Unity assets must be what the translator produces now.
        for (zig_examples) |ex| {
            // Julia lanes live in Examples/Julia/ and are checked below.
            if (std.mem.startsWith(u8, ex.name, "julia-")) continue;
            integration.root_module.addAnonymousImport(b.fmt("unity/{s}.wasm", .{ex.name}), .{
                .root_source_file = b.path(b.fmt("unity/Wasdon/Examples/{s}.wasm", .{ex.name})),
            });
        }
        if (with_rust) {
            for ([_][]const u8{ "sort-bench-rs", "grid-bench-rs" }) |name| {
                integration.root_module.addAnonymousImport(b.fmt("unity/{s}.wasm", .{name}), .{
                    .root_source_file = b.path(b.fmt("unity/Wasdon/Examples/{s}.wasm", .{name})),
                });
            }
        }
        // Every Julia gallery lane is checked and run against the reference
        // kernel; the reference lane must also be what the translator writes now.
        const julia_lanes = juliaLanes(b);
        const lane_options = b.addOptions();
        lane_options.addOption([]const []const u8, "julia_lanes", julia_lanes);
        integration.root_module.addOptions("build_options", lane_options);
        const sidecars = b.addWriteFiles();
        for (julia_lanes) |id| {
            const path = b.fmt("unity/Wasdon/Examples/Julia/julia-{s}.udon_meta.json", .{id});
            const present = if (b.build_root.handle.access(b.graph.io, path, .{})) |_| true else |_| false;
            integration.root_module.addAnonymousImport(b.fmt("julia/{s}.json", .{id}), .{
                .root_source_file = if (present) b.path(path) else sidecars.add(b.fmt("empty-{s}", .{id}), ""),
            });
            integration.root_module.addAnonymousImport(b.fmt("julia/{s}.wasm", .{id}), .{
                .root_source_file = b.path(b.fmt("unity/Wasdon/Examples/Julia/julia-{s}.wasm", .{id})),
            });
        }
        test_step.dependOn(&b.addRunArtifact(integration).step);
        test_step.dependOn(core_tests);
    }

    // ---- Unity assets ----
    const unity_exe = b.addExecutable(.{
        .name = "unity_assets",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/unity_assets.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "wasdon_zig", .module = lib_mod },
                .{ .name = "fixtures", .module = fixtures },
                .{ .name = "linux_boot", .module = linux_boot },
            },
        }),
    });
    unity_exe.root_module.addAnonymousImport("julia-reference.source", .{ .root_source_file = b.path("sdk/conformance/reference/julia.zig") });
    const unity_run = b.addRunArtifact(unity_exe);
    unity_run.addArg(b.pathFromRoot("unity/Wasdon/Examples"));
    if (langpacks != null or langpack_dirs != null) {
        // Pack lanes are built by the CLI, as `wasdon language conformance`
        // builds `conformance/julia`: a staged copy with fresh bindings.
        const check_lanes = b.addRunArtifact(unity_exe);
        check_lanes.addArgs(&.{ b.pathFromRoot("unity/Wasdon/Examples"), "--check-lanes" });
        if (missing_catalog_fail == null) test_step.dependOn(&check_lanes.step);
        for ([_]*std.Build.Step.Run{ unity_run, check_lanes }) |run| {
            run.step.dependOn(b.getInstallStep());
            run.addArgs(&.{ "--cli", b.getInstallPath(.bin, if (target.result.os.tag == .windows) "wasdon.exe" else "wasdon") });
            run.addArgs(&.{ "--packs-root", b.pathFromRoot("sdk/packs") });
            run.addArgs(&.{ "--example-packs", b.pathFromRoot("examples/langpacks") });
            if (langpacks) |list| run.addArgs(&.{ "--langpacks", list });
            if (langpack_dirs) |list| run.addArgs(&.{ "--langpack-dirs", list });
            run.has_side_effects = true;
        }
    }
    b.step("unity", "Regenerate the examples' Unity assets in unity/Wasdon/Examples/ (-Dlangpacks adds Julia gallery lanes)").dependOn(&unity_run.step);

    // ---- statistics ----
    const stats_exe = b.addExecutable(.{
        .name = "stats",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/stats.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{ .{ .name = "wasdon_zig", .module = lib_mod }, .{ .name = "fixtures", .module = fixtures } },
        }),
    });
    const stats_run = b.addRunArtifact(stats_exe);
    if (b.args) |args| stats_run.addArgs(args);
    b.step("stats", "Translate and run every example; print size and executed-instruction counts").dependOn(&stats_run.step);

    // ---- fuzzing (docs/fuzzing.md) ----
    // `zig build test` runs every fuzz target over its seed corpus
    // (test/fuzz/corpus/) and a fixed number of deterministic inputs.
    // `zig build fuzz` builds the same tests on their own, safety-checked
    // and optimized: `zig build fuzz --fuzz` fuzzes them until stopped,
    // `--fuzz=<iterations>` for a bounded run.
    const fuzz_step = b.step("fuzz", "Run the fuzz tests (add --fuzz to fuzz continuously, --fuzz=N for N iterations)");
    if (missing_catalog_fail) |fail| {
        fuzz_step.dependOn(&fail.step);
    } else {
        const fuzz_seeds = b.addTest(.{
            .name = "fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/fuzz.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "wasdon_zig", .module = lib_mod }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(fuzz_seeds).step);
        const fuzz_tests = b.addTest(.{
            .name = "fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/fuzz.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
                .imports = &.{.{ .name = "wasdon_zig", .module = lib_mod }},
            }),
        });
        fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
    }
}

/// Locate the Udon node catalog embedded by test binaries: explicit
/// `-Dtest-catalog`, then `WASDON_NODE_CATALOG`, then project-local
/// `Library/Wasdon/udon_nodes.txt` or `.wasdon/udon_nodes.txt` walking up from
/// the repository root and working directory.
fn resolveTestCatalog(b: *std.Build) ?std.Build.LazyPath {
    if (b.option([]const u8, "test-catalog", "Node catalog used by test binaries")) |path|
        return .{ .cwd_relative = path };
    if (b.graph.environ_map.get("WASDON_NODE_CATALOG")) |path|
        if (path.len > 0) return .{ .cwd_relative = path };
    const io = b.graph.io;
    const roots = [_]?[]const u8{
        b.build_root.handle.realPathFileAlloc(io, ".", b.allocator) catch null,
        std.process.currentPathAlloc(io, b.allocator) catch null,
    };
    for (roots) |maybe_root| {
        var dir = maybe_root orelse continue;
        while (true) {
            for ([_][]const u8{ "Library/Wasdon/udon_nodes.txt", ".wasdon/udon_nodes.txt" }) |rel| {
                const candidate = std.fs.path.join(b.allocator, &.{ dir, rel }) catch @panic("OOM");
                std.Io.Dir.cwd().access(io, candidate, .{}) catch continue;
                return .{ .cwd_relative = candidate };
            }
            dir = std.fs.path.dirname(dir) orelse break;
        }
    }
    return null;
}

/// The version of a release build: the tag on the checked-out commit
/// (`v0.3.0` -> `0.3.0`), so tagged CI builds report their release.
fn tagVersion(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "-C", b.build_root.path orelse ".", "describe", "--tags", "--exact-match", "--match", "v[0-9]*" }, &code, .ignore) catch return "0.0.0-dev";
    const tag = std.mem.trim(u8, out, " \r\n");
    return if (tag.len > 1 and tag[0] == 'v') tag[1..] else "0.0.0-dev";
}

/// The ids of the Julia gallery lanes checked in under
/// `unity/Wasdon/Examples/Julia/` (`julia-<id>.wasm`), sorted.
fn juliaLanes(b: *std.Build) []const []const u8 {
    const io = b.graph.io;
    var lanes: std.ArrayList([]const u8) = .empty;
    var dir = b.build_root.handle.openDir(io, "unity/Wasdon/Examples/Julia", .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "julia-") or !std.mem.endsWith(u8, entry.name, ".wasm")) continue;
        lanes.append(b.allocator, b.dupe(entry.name["julia-".len .. entry.name.len - ".wasm".len])) catch @panic("OOM");
    }
    std.mem.sort([]const u8, lanes.items, {}, struct {
        fn lessThan(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.lessThan);
    return lanes.items;
}
