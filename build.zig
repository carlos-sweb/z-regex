const std = @import("std");

/// The module layers (docs/REGEX_TIERS_PLAN.md, F2e): each module may import
/// only the modules listed as its `deps`, so dependencies go downwards. This
/// table is the single source of truth: the module graph is built from it,
/// and `check-layers` checks the sources against it.
pub const Layer = struct {
    name: []const u8,
    /// The module's root file; the module owns that file's directory.
    root: []const u8,
    deps: []const []const u8,
};

/// The test aggregator of the leaf layers (see `test-leaves` below).
const leaves_tests_root = "src/leaves_tests.zig";

pub const layers = [_]Layer{
    .{ .name = "ir", .root = "src/ir/root.zig", .deps = &.{} },
    .{ .name = "unicode", .root = "src/unicode/root.zig", .deps = &.{} },
    .{ .name = "utils", .root = "src/utils/root.zig", .deps = &.{} },
    .{ .name = "subject", .root = "src/subject/root.zig", .deps = &.{} },
    .{ .name = "jit", .root = "src/jit/root.zig", .deps = &.{"build_options"} },
    .{ .name = "frontend", .root = "src/frontend/root.zig", .deps = &.{ "ir", "unicode", "build_options" } },
    .{ .name = "tier0", .root = "src/tier0/root.zig", .deps = &.{ "ir", "utils", "subject" } },
    .{ .name = "tier1", .root = "src/tier1/root.zig", .deps = &.{ "ir", "unicode", "utils", "subject", "tier0" } },
    // tier2 -> tier0 (F6a): lookaheads without captures run on T0's VM
    // (`existsAnchoredMatch`, docs/REGEX_TIERS_PLAN.md §4.4 D-B).
    // tier2 -> jit (J1): native x86-64 JIT for the T2 backtracker.
    .{ .name = "tier2", .root = "src/tier2/root.zig", .deps = &.{ "ir", "unicode", "utils", "subject", "tier0", "jit", "build_options" } },
    .{ .name = "zregex", .root = "src/main.zig", .deps = &.{ "ir", "unicode", "utils", "subject", "frontend", "tier0", "tier1", "tier2", "build_options" } },
};

/// Generated modules a layer may import besides the layers above:
/// `build_options` (`force_backtracker`, F4a(5): the second integration
/// test binary runs every test on the backtracker; `properties_of_strings`,
/// F5c 2c; `enable_jit`, J1).
const generated_modules = [_][]const u8{"build_options"};

/// `-Dproperties_of_strings` (F5c 2c, default true): false leaves out the
/// six properties of strings other than `Emoji_Keycap_Sequence` (they are
/// UnsupportedFeature) and their table (~30 KB). Set by `build` before the
/// modules are created.
var properties_of_strings: bool = true;

/// `-Djit` (J1, default true on supported x86-64 OSes): false compiles out
/// all native JIT codegen and runs every pattern on the interpreters.
var enable_jit: bool = true;

/// One build of the whole module graph (per target/optimize mode).
const Modules = struct {
    by_name: std.StringArrayHashMapUnmanaged(*std.Build.Module),

    fn get(self: Modules, name: []const u8) *std.Build.Module {
        return self.by_name.get(name).?;
    }
};

/// Create every layer's module with exactly its declared imports. With
/// `public`, `zregex` is the package's exported module (`b.addModule`); the
/// others are always internal.
fn addModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: bool) Modules {
    return addModulesWith(b, target, optimize, public, false);
}

/// `addModules`, with `force_backtracker`: a pattern compiled without an
/// explicit `CompileOptions.force_tier` runs on the backtracker (tests only).
fn addModulesWith(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: bool, force_backtracker: bool) Modules {
    var mods: Modules = .{ .by_name = .empty };
    const options = b.addOptions();
    options.addOption(bool, "force_backtracker", force_backtracker);
    options.addOption(bool, "properties_of_strings", properties_of_strings);
    options.addOption(bool, "enable_jit", enable_jit);
    mods.by_name.put(b.allocator, generated_modules[0], options.createModule()) catch @panic("OOM");
    for (layers) |layer| {
        const opts: std.Build.Module.CreateOptions = .{
            .root_source_file = b.path(layer.root),
            .target = target,
            .optimize = optimize,
        };
        const m = if (public and std.mem.eql(u8, layer.name, "zregex")) b.addModule("zregex", opts) else b.createModule(opts);
        for (layer.deps) |dep| m.addImport(dep, mods.get(dep));
        mods.by_name.put(b.allocator, layer.name, m) catch @panic("OOM");
    }
    return mods;
}

/// The C ABI module (src/c_api.zig), on top of `zregex` only.
fn addCApiModule(b: *std.Build, mods: Modules, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
    });
    m.addImport("zregex", mods.get("zregex"));
    return m;
}

/// A layer's declared deps, from the table.
fn depsOf(name: []const u8) []const []const u8 {
    for (layers) |layer| if (std.mem.eql(u8, layer.name, name)) return layer.deps;
    unreachable;
}

const Canary = struct {
    /// The layer the canary pretends to be (it gets that layer's deps).
    layer: []const u8,
    /// Its root file: `bad` must fail with `expect`; `good` must compile.
    bad: []const u8,
    good: []const u8,
    expect: []const u8,
    /// Extra files next to it (for the relative-path canary).
    extra: []const [2][]const u8 = &.{},
};

const canaries = [_]Canary{
    .{
        .layer = "tier0",
        .bad = "pub fn f() usize {\n    return @import(\"unicode\").tables.RANGES_L.len;\n}\n",
        .good = "pub fn f() usize {\n    return @sizeOf(@import(\"ir\").hir.Flags);\n}\n",
        .expect = "no module named 'unicode' available within module 'tier0'",
    },
    .{
        .layer = "tier1",
        .bad = "pub fn f() usize {\n    return @sizeOf(@import(\"tier2\").ExecLimits);\n}\n",
        .good = "pub fn f() usize {\n    return @sizeOf(@import(\"tier0\").hir.Flags);\n}\n",
        .expect = "no module named 'tier2' available within module 'tier1'",
    },
    .{
        // F6a's edge goes down only: tier2 may import tier0, not back.
        .layer = "tier0",
        .bad = "pub fn f() usize {\n    return @sizeOf(@import(\"tier2\").ExecLimits);\n}\n",
        .good = "pub fn f() usize {\n    return @sizeOf(@import(\"utils\").budget.Budget);\n}\n",
        .expect = "no module named 'tier2' available within module 'tier0'",
    },
    .{
        .layer = "tier0",
        .bad = "pub fn f() usize {\n    return @import(\"../unicode/properties.zig\").x;\n}\n",
        .good = "pub fn f() usize {\n    return @import(\"helper.zig\").x;\n}\n",
        .expect = "import of file outside module path",
        .extra = &.{ .{ "unicode/properties.zig", "pub const x: usize = 1;\n" }, .{ "helper.zig", "pub const x: usize = 1;\n" } },
    },
    .{
        // J1: `jit` is a leaf layer (only `build_options`); it may never pull
        // `tier2` or `unicode` into its dependency graph.
        .layer = "jit",
        .bad = "pub fn f() usize {\n    return @sizeOf(@import(\"tier2\").ExecLimits);\n}\n",
        .good = "pub fn f() usize {\n    return @intFromBool(@import(\"build_options\").enable_jit);\n}\n",
        .expect = "no module named 'tier2' available within module 'jit'",
    },
};

/// Each canary is compiled twice as a module named after its layer, with that
/// layer's deps from the table: `bad` must fail with exactly `expect` (so a
/// typo, which fails differently, doesn't pass), `good` must compile (so the
/// file is otherwise sound). Granting the forbidden edge in the table makes
/// `bad` compile, and the step fails. The sources are generated into the
/// build cache, never committed.
fn addCanaries(b: *std.Build, mods: Modules, target: std.Build.ResolvedTarget, step: *std.Build.Step) void {
    for (canaries, 0..) |canary, i| {
        for ([_]bool{ true, false }) |bad| {
            const files = b.addWriteFiles();
            const dir = b.fmt("canary{d}/{s}", .{ i, if (bad) "bad" else "good" });
            const root = files.add(b.fmt("{s}/{s}/root.zig", .{ dir, canary.layer }), if (bad) canary.bad else canary.good);
            for (canary.extra) |e| {
                // `extra` paths are relative to the layer directory's parent
                // (unicode/...) or to the layer directory itself (helper.zig).
                const sub = if (std.mem.indexOfScalar(u8, e[0], '/') != null) b.fmt("{s}/{s}", .{ dir, e[0] }) else b.fmt("{s}/{s}/{s}", .{ dir, canary.layer, e[0] });
                _ = files.add(sub, e[1]);
            }
            const main = files.add(b.fmt("{s}/main.zig", .{dir}), b.fmt("test {{\n    _ = &@import(\"{s}\").f;\n}}\n", .{canary.layer}));
            const layer_mod = b.createModule(.{ .root_source_file = root, .target = target, .optimize = .Debug });
            for (depsOf(canary.layer)) |dep| layer_mod.addImport(dep, mods.get(dep));
            const main_mod = b.createModule(.{ .root_source_file = main, .target = target, .optimize = .Debug });
            main_mod.addImport(canary.layer, layer_mod);
            const t = b.addTest(.{ .name = b.fmt("canary{d}-{s}", .{ i, if (bad) "bad" else "good" }), .root_module = main_mod });
            if (bad) t.expect_errors = .{ .contains = canary.expect };
            step.dependOn(&t.step);
        }
    }
}

pub fn build(b: *std.Build) void {
    // Standard target and optimize options
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    properties_of_strings = b.option(bool, "properties_of_strings", "The six properties of strings other than Emoji_Keycap_Sequence and their table (default true)") orelse true;
    enable_jit = b.option(bool, "jit", "Enable native JIT compilation (x86_64/aarch64/riscv64) for Tier 2 backtracker (default true)") orelse true;

    // Module for the exported C ABI (src/c_api.zig), declared in include/zregex.h.
    // Built as the shared library consumed by FFI callers (including the test262
    // conformance harness) and C/C++ consumers via zig-out/include/zregex.h.
    // Public module exposed to downstream consumers via the Zig package manager
    // (e.g. `b.dependency("zregex", .{}).module("zregex")`), with the
    // internal layer modules underneath it.
    const mods = addModules(b, target, optimize, true);
    const lib_module = mods.get("zregex");
    const c_api_module = addCApiModule(b, mods, target, optimize);

    // =============================================================================
    // Library Compilation
    // =============================================================================

    // Shared library (.so, .dylib, .dll) with its C ABI header (include/zregex.h).
    const shared_lib = b.addLibrary(.{
        .name = "zregex",
        .root_module = c_api_module,
        .version = .{ .major = 1, .minor = 0, .patch = 0 },
        .linkage = .dynamic,
    });
    shared_lib.installHeader(b.path("include/zregex.h"), "zregex.h");
    b.installArtifact(shared_lib);

    // Precompiled library + Zig SDK (`zig build lib -Doptimize=ReleaseFast`):
    // -Dlinkage=static (default): installs `zig-out/lib/libzregex.a` (zero libc),
    //   `zig-out/sdk/zregex_sdk.zig`, and `zig-out/include/zregex.h`
    // -Dlinkage=dynamic|both:     also installs `zig-out/lib/libzregex.so` (or .dylib)
    // Exports all 40 official `zregex_*` C-ABI symbols plus `zregex_sdk_*`.
    const LibLinkage = enum { static, dynamic, both };
    const lib_linkage = b.option(LibLinkage, "linkage", "Library linkage for `zig build lib`: static (default), dynamic, or both") orelse .static;
    const strip_lib = optimize != .debug;

    const lib_step = b.step("lib", "Build precompiled libzregex (.a default, or -Dlinkage=dynamic|both) + SDK + C header");
    {
        const install_sdk = b.addInstallFile(b.path("sdk/zregex_sdk.zig"), "sdk/zregex_sdk.zig");
        lib_step.dependOn(&install_sdk.step);

        if (lib_linkage == .static or lib_linkage == .both) {
            const sdk_static_mod = b.createModule(.{
                .root_source_file = b.path("sdk/sdk_abi.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
                .pic = true,
            });
            sdk_static_mod.addImport("zregex", lib_module);
            sdk_static_mod.addImport("c_api", c_api_module);

            const static_lib = b.addLibrary(.{
                .name = "zregex",
                .root_module = sdk_static_mod,
                .linkage = .static,
            });
            static_lib.installHeader(b.path("include/zregex.h"), "zregex.h");
            const install_static = b.addInstallArtifact(static_lib, .{});
            lib_step.dependOn(&install_static.step);
        }

        if (lib_linkage == .dynamic or lib_linkage == .both) {
            const sdk_dyn_mod = b.createModule(.{
                .root_source_file = b.path("sdk/sdk_abi.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
                .link_libc = true,
            });
            sdk_dyn_mod.addImport("zregex", lib_module);
            sdk_dyn_mod.addImport("c_api", c_api_module);

            const dyn_lib = b.addLibrary(.{
                .name = "zregex",
                .root_module = sdk_dyn_mod,
                .version = .{ .major = 1, .minor = 0, .patch = 1 },
                .linkage = .dynamic,
            });
            dyn_lib.installHeader(b.path("include/zregex.h"), "zregex.h");
            const install_dyn = b.addInstallArtifact(dyn_lib, .{});
            lib_step.dependOn(&install_dyn.step);
        }
    }

    // =============================================================================
    // Testing
    // =============================================================================

    // Unit tests: one test binary per layer module, compiled with only the
    // modules that layer may import, so the tests obey the layering too.
    // The leaf layers (no deps) share one binary, `test-leaves`
    // (src/leaves_tests.zig): each binary costs ~25 s to compile in
    // ReleaseSafe whatever its size (F4a step 0).
    const test_step = b.step("test", "Run all tests");
    const unit_test_step = b.step("test-unit", "Run unit tests only");
    for (layers) |layer| {
        if (layer.deps.len == 0) continue;
        const layer_tests = b.addTest(.{ .name = b.fmt("test-{s}", .{layer.name}), .root_module = mods.get(layer.name) });
        const run_layer_tests = b.addRunArtifact(layer_tests);
        test_step.dependOn(&run_layer_tests.step);
        unit_test_step.dependOn(&run_layer_tests.step);
    }
    const leaves_tests = b.addTest(.{ .name = "test-leaves", .root_module = b.createModule(.{
        .root_source_file = b.path(leaves_tests_root),
        .target = target,
        .optimize = optimize,
    }) });
    const run_leaves_tests = b.addRunArtifact(leaves_tests);
    test_step.dependOn(&run_leaves_tests.step);
    unit_test_step.dependOn(&run_leaves_tests.step);

    // Tests for the exported C ABI (src/c_api.zig), which has its own root.
    const c_api_tests = b.addTest(.{
        .root_module = c_api_module,
    });
    const run_c_api_tests = b.addRunArtifact(c_api_tests);

    // Compile and run a C11 consumer against include/zregex.h and libzregex
    // to verify the header matches all 40 exported symbols and struct layouts.
    const c_header_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_header_test_mod.addCSourceFile(.{
        .file = b.path("tests/c_api_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-pedantic" },
    });
    c_header_test_mod.addIncludePath(b.path("include"));
    c_header_test_mod.linkLibrary(shared_lib);
    const c_header_test_exe = b.addExecutable(.{
        .name = "test-c-header",
        .root_module = c_header_test_mod,
    });
    const run_c_header_test = b.addRunArtifact(c_header_test_exe);
    const c_header_test_step = b.step("test-c-header", "Compile and run tests/c_api_test.c against include/zregex.h and libzregex");
    c_header_test_step.dependOn(&run_c_header_test.step);

    // Layer check (docs/REGEX_TIERS_PLAN.md, F2e), its own step: a textual
    // lint of every @import against the layer table, plus canaries that must
    // fail to compile with the exact error the layering produces, each next
    // to a control that must compile.
    const check_layers_step = b.step("check-layers", "Check the module layering: import lint and compile-error canaries");
    const lint_exe = b.addExecutable(.{
        .name = "check_layers",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/check_layers.zig"), .target = b.graph.host, .optimize = .Debug }),
    });
    const run_lint = b.addRunArtifact(lint_exe);
    run_lint.setCwd(b.path("."));
    run_lint.addArg("src");
    var leaf_names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (layers) |layer| {
        const deps = std.mem.join(b.allocator, ",", layer.deps) catch @panic("OOM");
        run_lint.addArg(b.fmt("{s}={s}={s}", .{ layer.name, layer.root, deps }));
        if (layer.deps.len == 0) leaf_names.append(b.allocator, layer.name) catch @panic("OOM");
    }
    const leaves = std.mem.join(b.allocator, ",", leaf_names.items) catch @panic("OOM");
    run_lint.addArg(b.fmt("+test-leaves={s}={s}", .{ leaves_tests_root, leaves }));
    run_lint.addArg("c_api=src/c_api.zig=zregex");
    run_lint.has_side_effects = true;
    check_layers_step.dependOn(&run_lint.step);
    addCanaries(b, mods, target, check_layers_step);

    // Forced analysis (tests/layers/ref_all.zig): each layer's public API is
    // walked recursively in a test binary whose only import is that layer, so
    // a forbidden import anywhere reachable fails to compile. Part of
    // check-layers, not `test`: it added 77 % to `zig build test` in
    // ReleaseSafe (F2e measurement); compiling is the check, nothing runs.
    const ref_all = b.createModule(.{ .root_source_file = b.path("tests/layers/ref_all.zig"), .target = target, .optimize = optimize });
    const layer_sources = b.addWriteFiles();
    for (layers) |layer| {
        const src = layer_sources.add(b.fmt("{s}.zig", .{layer.name}), b.fmt(
            \\test "forced analysis of the {s} module" {{
            \\    @import("ref_all").refAllDeclsRecursive(@import("{s}"));
            \\}}
            \\
        , .{ layer.name, layer.name }));
        const m = b.createModule(.{ .root_source_file = src, .target = target, .optimize = optimize });
        m.addImport("ref_all", ref_all);
        m.addImport(layer.name, mods.get(layer.name));
        const analysis_tests = b.addTest(.{ .name = b.fmt("analysis-{s}", .{layer.name}), .root_module = m });
        check_layers_step.dependOn(&analysis_tests.step);
    }

    // Create integration test executable
    const integration_module = b.createModule(.{
        .root_source_file = b.path("tests/integration_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_module.addImport("zregex", lib_module);

    const integration_tests = b.addTest(.{
        .root_module = integration_module,
    });

    const run_integration_tests = b.addRunArtifact(integration_tests);

    test_step.dependOn(&run_c_api_tests.step);
    test_step.dependOn(&run_c_header_test.step);
    test_step.dependOn(&run_integration_tests.step);
    unit_test_step.dependOn(&run_c_api_tests.step);

    const integration_test_step = b.step("test-integration", "Run integration tests only");
    integration_test_step.dependOn(&run_integration_tests.step);

    // The same integration tests with every pattern on the backtracker
    // (F4a(5)): since F4a(3) T0 patterns run on the VM, and without this run
    // the backtracker would lose their coverage until F6a rewrites it. Tests
    // about routing itself skip here (`zregex.force_backtracker`). Always
    // Debug, whatever -Doptimize says: it is a coverage run (with every
    // safety check), and a second ReleaseSafe graph cost ~45 s of LLVM in
    // `zig build test` (93 -> 138 s, against the 150 s trigger).
    const bt_module = b.createModule(.{
        .root_source_file = b.path("tests/integration_tests.zig"),
        .target = target,
        .optimize = .Debug,
    });
    bt_module.addImport("zregex", addModulesWith(b, target, .Debug, false, true).get("zregex"));
    const bt_tests = b.addTest(.{ .name = "test-integration-backtracker", .root_module = bt_module });
    const run_bt_tests = b.addRunArtifact(bt_tests);
    test_step.dependOn(&run_bt_tests.step);
    integration_test_step.dependOn(&run_bt_tests.step);

    // Bytecode snapshot (tests/snapshots/bytecode.txt, checked by
    // tests/bytecode_snapshot.zig inside `test`): rewrite its outcomes after
    // a justified bytecode change (docs/REGEX_TIERS_PLAN.md, F2c policy).
    const snapshot_update_module = b.createModule(.{
        .root_source_file = b.path("tests/snapshot_update.zig"),
        .target = target,
        .optimize = optimize,
    });
    snapshot_update_module.addImport("zregex", lib_module);
    const snapshot_update_exe = b.addExecutable(.{
        .name = "snapshot-update",
        .root_module = snapshot_update_module,
    });
    const run_snapshot_update = b.addRunArtifact(snapshot_update_exe);
    run_snapshot_update.addFileArg2(b.path("tests/snapshots/bytecode.txt"), .{ .make_absolute = true });
    run_snapshot_update.has_side_effects = true;
    const snapshot_update_step = b.step("update-bytecode-snapshot", "Rewrite tests/snapshots/bytecode.txt for the current compiler");
    snapshot_update_step.dependOn(&run_snapshot_update.step);

    // Conformance sample against test262-derived cases (see
    // docs/ECMASCRIPT_COMPATIBILITY_PLAN.md Phase 6). Kept out of the
    // default `test` step deliberately: it's an informational pass-rate
    // report, not a pass/fail gate on 100% JS conformance.
    const conformance_module = b.createModule(.{
        .root_source_file = b.path("tests/test262_conformance.zig"),
        .target = target,
        .optimize = optimize,
    });
    conformance_module.addImport("zregex", lib_module);

    const conformance_tests = b.addTest(.{
        .root_module = conformance_module,
    });
    const run_conformance_tests = b.addRunArtifact(conformance_tests);
    run_conformance_tests.has_side_effects = true; // always show the pass-rate summary

    const conformance_step = b.step("test-conformance", "Run test262-derived conformance sample");
    conformance_step.dependOn(&run_conformance_tests.step);

    // Parser fuzz stress (tests/fuzz_stress.zig, docs/REGEX_TIERS_PLAN.md
    // F0d): 20,000 generated patterns, ~16 s in Debug. Kept out of the
    // default `test` step deliberately (run by hand or in weekly CI); the
    // corpus part of the fuzzer stays in `test`.
    const fuzz_stress_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_stress.zig"),
        .target = target,
        .optimize = optimize,
    });
    fuzz_stress_module.addImport("zregex", lib_module);

    const fuzz_stress_tests = b.addTest(.{
        .root_module = fuzz_stress_module,
    });
    const run_fuzz_stress_tests = b.addRunArtifact(fuzz_stress_tests);

    const fuzz_stress_step = b.step("test-fuzz-stress", "Parser fuzz stress: 20,000 generated patterns (manual or weekly CI)");
    fuzz_stress_step.dependOn(&run_fuzz_stress_tests.step);

    // test262 gate (scripts/test262, docs/REGEX_TIERS_PLAN.md F0b). Opt-in: it
    // needs Node, `npm ci --prefix scripts/test262` and the pinned test262
    // checkout from scripts/test262/fetch.sh. Always runs against a
    // ReleaseSafe build so engine bugs surface as crashes, not silent UB.
    const safe_mods = addModules(b, target, .ReleaseSafe, false);
    const test262_lib = b.addLibrary(.{
        .name = "zregex-test262",
        .root_module = addCApiModule(b, safe_mods, target, .ReleaseSafe),
        .linkage = .dynamic,
    });
    const run_test262 = b.addSystemCommand(&.{ "node", "scripts/test262/run.mjs", "--check-baseline", "scripts/test262/baseline.json", "--lib" });
    run_test262.addArtifactArg(test262_lib);
    run_test262.has_side_effects = true;
    const test262_step = b.step("test262", "Run test262 against the committed baseline (needs Node + scripts/test262/fetch.sh)");
    test262_step.dependOn(&run_test262.step);

    // The same run with the subject as WTF-8 (F3d): a cross-check against
    // its own baseline, part of each phase's closing gate, not of every
    // commit (docs/REGEX_TIERS_PLAN.md). The default run above is UTF-16.
    const run_test262_wtf8 = b.addSystemCommand(&.{ "node", "scripts/test262/run.mjs", "--encoding", "wtf8", "--check-baseline", "scripts/test262/baseline-wtf8.json", "--out", "zig-out/test262/results-wtf8.json", "--lib" });
    run_test262_wtf8.addArtifactArg(test262_lib);
    run_test262_wtf8.has_side_effects = true;
    const test262_wtf8_step = b.step("test262-wtf8", "Run test262 with WTF-8 subjects against scripts/test262/baseline-wtf8.json (phase gate)");
    test262_wtf8_step.dependOn(&run_test262_wtf8.step);

    // Differential test against V8 (scripts/test262/differential.mjs,
    // docs/REGEX_TIERS_PLAN.md F1c): generated patterns with captures and
    // backreferences, compared with Node's own RegExp. A manual tool for
    // suspected capture regressions, not a gate: known deviations show up
    // too, so compare against a reference run.
    const run_differential = b.addSystemCommand(&.{ "node", "scripts/test262/differential.mjs", "--lib" });
    run_differential.addArtifactArg(test262_lib);
    run_differential.has_side_effects = true;
    const differential_step = b.step("differential-v8", "Compare zregex with V8 on generated patterns (needs Node + koffi)");
    differential_step.dependOn(&run_differential.step);

    // Lookbehind differential against V8 (E1): every pattern of
    // tests/corpus/lookbehind.tsv, checked against the committed reference
    // run; fails on any new or changed pattern.
    const run_lbdiff_v8 = b.addSystemCommand(&.{ "node", "scripts/test262/lbdiff-v8.mjs", "--check", "tests/differential/reference/lbdiff-v8-f7c0.json", "--lib" });
    run_lbdiff_v8.addArtifactArg(test262_lib);
    run_lbdiff_v8.has_side_effects = true;
    const lbdiff_v8_step = b.step("lbdiff-v8", "Compare zregex with V8 on the lookbehind corpus against its reference (needs Node + koffi)");
    lbdiff_v8_step.dependOn(&run_lbdiff_v8.step);

    // F0c (docs/REGEX_TIERS_PLAN.md §5.6): tier histogram of a regex corpus
    // built by scripts/f0c/extract.mjs. `zig build f0c -- corpus.tsv`.
    const f0c_module = b.createModule(.{ .root_source_file = b.path("tools/f0c.zig"), .target = target, .optimize = .ReleaseSafe });
    f0c_module.addImport("zregex", addModules(b, target, .ReleaseSafe, false).get("zregex"));
    const run_f0c = b.addRunArtifact(b.addExecutable(.{ .name = "f0c", .root_module = f0c_module }));
    run_f0c.addPassthruArgs();
    const f0c_step = b.step("f0c", "Tier histogram of a regex corpus (scripts/f0c/extract.mjs output)");
    f0c_step.dependOn(&run_f0c.step);

    // E1 P2 (docs/plans/E1.md): the lookbehind oracle without V8. Fails on
    // any discrepancy between (?<=B) and "^(?:B)$ matches some slice ending
    // at the position".
    const lbdiff_module = b.createModule(.{ .root_source_file = b.path("tools/lbdiff.zig"), .target = target, .optimize = .ReleaseSafe });
    lbdiff_module.addImport("zregex", addModules(b, target, .ReleaseSafe, false).get("zregex"));
    const run_lbdiff = b.addRunArtifact(b.addExecutable(.{ .name = "lbdiff", .root_module = lbdiff_module }));
    run_lbdiff.setCwd(b.path("."));
    run_lbdiff.has_side_effects = true;
    const lbdiff_step = b.step("lbdiff", "Lookbehind oracle without V8: (?<=B) against ^(?:B)$ on the slices ending at each position");
    lbdiff_step.dependOn(&run_lbdiff.step);

    // Internal differentials of the gate (scripts/gate.sh; F7c-1 brought
    // them from the scratch tools of F4a, F4b, F5a and F6a). Each runs on the
    // corpora in tests/corpus and takes its files and flags after `--`:
    // - pfdiff: T0's prefilters and tagged VM against the backtracker and
    //   the plain VM (`--slots out.tsv files...`: all slots, two passes vs
    //   one);
    // - t1diff: what the dispatcher routes from T1 to the VM, against the
    //   backtracker (UTF-16 discrepancies to stdout, for V8 arbitration);
    // - lldiff: LookLinear on vs off on the backtracker;
    // - dfadiff: T0 as routed (fast paths and the DFA, code unit and code
    //   point) against the plain VM, all slots, every index.
    const safe_zregex = addModules(b, target, .ReleaseSafe, false).get("zregex");
    for ([_][]const u8{ "pfdiff", "t1diff", "lldiff", "dfadiff", "jitdiff" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})), .target = target, .optimize = .ReleaseSafe });
        m.addImport("zregex", safe_zregex);
        const run = b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = m }));
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.addPassthruArgs();
        b.step(name, b.fmt("Internal differential {s} (scripts/gate.sh; files after --)", .{name})).dependOn(&run.step);
    }

    // `v` with `i` differential against V8 (F7c-0), checked against its
    // reference run: fails on any changed outcome or any compiled pattern
    // that differs from V8.
    const run_ivdiff = b.addSystemCommand(&.{ "node", "scripts/test262/ivdiff.mjs", "--check", "tests/differential/reference/ivdiff-f7c0.json", "--lib" });
    run_ivdiff.addArtifactArg(test262_lib);
    run_ivdiff.has_side_effects = true;
    b.step("ivdiff", "Compare zregex with V8 on every i+v pattern of the corpora against its reference (needs Node + koffi)").dependOn(&run_ivdiff.step);

    // `u`/`v` execution differential against V8 (ROADMAP_COMPLETE 6.6):
    // generated Unicode patterns over astral pairs, lone surrogates,
    // LineTerminators and Unicode case folding, in both UTF-16 and WTF-8.
    const run_udiff = b.addSystemCommand(&.{ "node", "scripts/test262/udiff-v8.mjs", "--check", "tests/differential/reference/udiff-v8-ref.json", "--lib" });
    run_udiff.addArtifactArg(test262_lib);
    run_udiff.has_side_effects = true;
    b.step("udiff-v8", "Compare zregex with V8 on generated u/v patterns (astrals, surrogates, LS/PS, UTF-16 & WTF-8)").dependOn(&run_udiff.step);

    // Callgrind probe (E1 P3): fixed work per case on the forward path,
    // `cgprobe N`. Not in the gate. Under valgrind, build with a baseline CPU:
    // `zig build cgprobe -Dcpu=x86_64_v3 --prefix DIR`.
    const cg_module = b.createModule(.{ .root_source_file = b.path("tools/cgprobe.zig"), .target = target, .optimize = .ReleaseFast });
    cg_module.addImport("zregex", addModules(b, target, .ReleaseFast, false).get("zregex"));
    b.step("cgprobe", "Build the callgrind probe (tools/cgprobe.zig)").dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "cgprobe", .root_module = cg_module }), .{}).step);

    // Performance baseline (bench/bench.zig, docs/REGEX_TIERS_PLAN.md F0d).
    // Always ReleaseFast, whatever -Doptimize says, so numbers are comparable.
    const bench_zregex = addModules(b, target, .ReleaseFast, false).get("zregex");
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_module.addImport("zregex", bench_zregex);
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_module });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.setCwd(b.path("."));
    run_bench.addArg("zig-out/bench/results.json");
    run_bench.has_side_effects = true;
    const bench_step = b.step("bench", "Run the performance baseline (ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    // Cross-engine benchmark, z-regex's harness (bench/compare/,
    // docs/BENCHMARKS.md). Always ReleaseFast, like `bench`.
    const xbench_module = b.createModule(.{
        .root_source_file = b.path("bench/compare/zregex_xbench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    xbench_module.addImport("zregex", bench_zregex);
    const xbench_exe = b.addExecutable(.{ .name = "zregex_xbench", .root_module = xbench_module });
    const install_xbench = b.addInstallArtifact(xbench_exe, .{});
    const xbench_step = b.step("xbench", "Build the cross-engine benchmark's z-regex harness (bench/compare/)");
    xbench_step.dependOn(&install_xbench.step);

    // =============================================================================
    // Library-specific build steps
    // =============================================================================

    const shared_step = b.step("shared", "Build the shared library (FFI target for the conformance harness)");
    shared_step.dependOn(&shared_lib.step);

    // =============================================================================
    // Examples
    // =============================================================================
    // Wired into the build graph so a stale example (e.g. removed stdlib API)
    // fails `zig build examples` instead of rotting unnoticed.

    const examples_step = b.step("examples", "Build all examples");
    const example_names = [_][]const u8{
        "basic_usage",
        "capture_groups",
        "find_all",
        "validation",
        "zero_alloc_host",
    };
    for (example_names) |name| {
        const example_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        example_module.addImport("zregex", lib_module);

        const example_exe = b.addExecutable(.{
            .name = name,
            .root_module = example_module,
        });
        examples_step.dependOn(&b.addInstallArtifact(example_exe, .{}).step);
    }
}
