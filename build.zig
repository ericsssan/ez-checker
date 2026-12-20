const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const es_parser_dep = b.dependency("es_parser", .{
        .target = target,
        .optimize = .ReleaseFast,
    });
    const es_parser_mod = es_parser_dep.module("es-parser");

    const mod = b.addModule("ez-checker", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("es_parser", es_parser_mod);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("es_parser", es_parser_mod);
    // `zig build test -Dtest-filter=<substr>` runs only matching unit tests.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only unit tests whose names contain this (filters only the unit-test binary; other test steps run unfiltered)") orelse &.{};
    const unit_tests = b.addTest(.{ .root_module = test_mod, .filters = test_filters });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // CLI: `ez-checker types <file>...` / `ez-checker type <file>:<line>:<col>`.
    // `zig build` installs it to zig-out/bin/ez-checker.
    const cli_options = b.addOptions();
    cli_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .strip = b.option(bool, "strip", "Strip debug info from the CLI binary"),
    });
    cli_mod.addImport("es_parser", es_parser_mod);
    cli_mod.addImport("ez_checker", mod);
    cli_mod.addOptions("build_options", cli_options);
    const cli_exe = b.addExecutable(.{ .name = "ez-checker", .root_module = cli_mod });
    const install_cli = b.addInstallArtifact(cli_exe, .{});
    b.getInstallStep().dependOn(&install_cli.step);
    // Just the CLI (no oracle/fuzz/zbc) — what the release workflow builds.
    b.step("cli", "Build and install only the ez-checker CLI").dependOn(&install_cli.step);
    const run_cli = b.addRunArtifact(cli_exe);
    run_cli.step.dependOn(b.getInstallStep());
    run_cli.addPassthruArgs();
    b.step("run", "Run the CLI (zig build run -- types file.ts)").dependOn(&run_cli.step);

    // CLI tests: in-process golden tests over tests/cli/ fixtures, plus an
    // end-to-end run of the installed binary (exit codes, stdout).
    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/cli_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_test_mod.addImport("cli", cli_mod);
    const cli_tests = b.addTest(.{ .root_module = cli_test_mod });
    const test_cli_step = b.step("test-cli", "Run the CLI tests");
    test_cli_step.dependOn(&b.addRunArtifact(cli_tests).step);
    {
        const e2e_types = b.addRunArtifact(cli_exe);
        e2e_types.setCwd(b.path("tests/cli/fixtures"));
        e2e_types.addArgs(&.{ "types", "main.ts" });
        e2e_types.addCheck(.{ .expect_stdout_match = "greet(\"world\") : string" });
        e2e_types.expectExitCode(0);
        test_cli_step.dependOn(&e2e_types.step);

        const e2e_type = b.addRunArtifact(cli_exe);
        e2e_type.setCwd(b.path("tests/cli/fixtures"));
        e2e_type.addArgs(&.{ "type", "--json", "main.ts:4:7" });
        e2e_type.addCheck(.{ .expect_stdout_match = "\"type\":\"User\"" });
        e2e_type.expectExitCode(0);
        test_cli_step.dependOn(&e2e_type.step);

        const e2e_usage = b.addRunArtifact(cli_exe);
        e2e_usage.addArgs(&.{"frobnicate"});
        e2e_usage.addCheck(.{ .expect_stderr_match = "unknown command 'frobnicate'" });
        e2e_usage.expectExitCode(2);
        test_cli_step.dependOn(&e2e_usage.step);

        const e2e_missing = b.addRunArtifact(cli_exe);
        e2e_missing.addArgs(&.{ "types", "does-not-exist.ts" });
        e2e_missing.addCheck(.{ .expect_stderr_match = "cannot read does-not-exist.ts" });
        e2e_missing.expectExitCode(1);
        test_cli_step.dependOn(&e2e_missing.step);
    }
    test_step.dependOn(test_cli_step);

    const debug_mod = b.createModule(.{
        .root_source_file = b.path("src/debug_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    debug_mod.addImport("es_parser", es_parser_mod);
    debug_mod.addImport("ez_checker", mod);
    const debug_tests = b.addTest(.{ .root_module = debug_mod });
    const run_debug = b.addRunArtifact(debug_tests);
    const debug_step = b.step("test-debug", "Run debug test");
    debug_step.dependOn(&run_debug.step);

    // Oracle: ez-checker's conformance test suite against the TypeScript corpus.
    // One file (oracle.zig, at the project root so @embedFile can reach oracle/)
    // is the root of BOTH a test and an executable:
    //   zig build test-oracle  — the ratcheting regression gate (its `test` blocks)
    //   zig build run-oracle    — the same sweep as a report-printing executable
    const oracle_test_mod = b.createModule(.{
        .root_source_file = b.path("oracle.zig"),
        .target = target,
        .optimize = optimize,
    });
    oracle_test_mod.addImport("es_parser", es_parser_mod);
    oracle_test_mod.addImport("ez_checker", mod);
    const oracle_tests = b.addTest(.{ .root_module = oracle_test_mod });
    const run_oracle_tests = b.addRunArtifact(oracle_tests);
    const oracle_step = b.step("test-oracle", "Run the TypeScript-corpus conformance gate");
    oracle_step.dependOn(&run_oracle_tests.step);

    const oracle_exe_mod = b.createModule(.{
        .root_source_file = b.path("oracle.zig"),
        .target = target,
        .optimize = optimize,
    });
    oracle_exe_mod.addImport("es_parser", es_parser_mod);
    oracle_exe_mod.addImport("ez_checker", mod);
    const oracle_exe = b.addExecutable(.{
        .name = "oracle",
        .root_module = oracle_exe_mod,
    });
    const install_oracle = b.addInstallArtifact(oracle_exe, .{});
    b.getInstallStep().dependOn(&install_oracle.step);
    const run_oracle = b.addRunArtifact(oracle_exe);
    // Always install (sync zig-out/bin/oracle) before running so that manual
    // `zig-out/bin/oracle --trace ...` invocations never see a stale binary.
    run_oracle.step.dependOn(&install_oracle.step);
    // `zig build run-oracle -- --ref tsc` sweeps the tsc 6 reference instead.
    run_oracle.addPassthruArgs();
    const run_oracle_step = b.step("run-oracle", "Sweep the TypeScript corpus and report conformance");
    run_oracle_step.dependOn(&run_oracle.step);

    // Regenerate the ratchet baseline from the current numbers (never hand-edited).
    const save_baseline = b.addRunArtifact(oracle_exe);
    save_baseline.step.dependOn(&install_oracle.step);
    save_baseline.addArg("--save-baseline");
    const save_baseline_step = b.step("save-baseline", "Overwrite oracle/baseline.lock with the current conformance numbers");
    save_baseline_step.dependOn(&save_baseline.step);

    const refresh_baseline_snapshot = b.addRunArtifact(oracle_exe);
    refresh_baseline_snapshot.step.dependOn(&install_oracle.step);
    refresh_baseline_snapshot.addArg("--refresh-baseline-snapshot");
    const refresh_baseline_snapshot_step = b.step("refresh-baseline-snapshot", "Refresh the observed conformance snapshot in oracle/baseline.lock");
    refresh_baseline_snapshot_step.dependOn(&refresh_baseline_snapshot.step);

    // oracle-snapshot: write per-expression TSV for later diffing.
    //   zig build oracle-snapshot -- out.tsv
    const oracle_snapshot = b.addRunArtifact(oracle_exe);
    oracle_snapshot.addArg("--snapshot");
    oracle_snapshot.addPassthruArgs();
    const oracle_snapshot_step = b.step("oracle-snapshot", "Write per-expression snapshot TSV (zig build oracle-snapshot -- out.tsv)");
    oracle_snapshot_step.dependOn(&oracle_snapshot.step);

    // oracle-diff: compare two snapshots offline.
    //   zig build oracle-diff -- before.tsv after.tsv
    const oracle_diff = b.addRunArtifact(oracle_exe);
    oracle_diff.addArg("--diff");
    oracle_diff.addPassthruArgs();
    const oracle_diff_step = b.step("oracle-diff", "Diff two snapshot TSVs (zig build oracle-diff -- before.tsv after.tsv)");
    oracle_diff_step.dependOn(&oracle_diff.step);

    // oracle-dump: per-expression side-by-side dump for one file pattern.
    //   zig build oracle-dump -- somePattern
    const oracle_dump = b.addRunArtifact(oracle_exe);
    oracle_dump.addArg("--dump");
    oracle_dump.addPassthruArgs();
    const oracle_dump_step = b.step("oracle-dump", "Per-expression tsc vs ez dump for a file pattern (zig build oracle-dump -- pattern)");
    oracle_dump_step.dependOn(&oracle_dump.step);

    // oracle-trace: show all sibling expressions on the same source line.
    //   zig build oracle-trace -- "expr_text"
    //   zig build oracle-trace -- "expr_text" --filter file_pattern
    const oracle_trace = b.addRunArtifact(oracle_exe);
    oracle_trace.addArg("--trace");
    oracle_trace.addPassthruArgs();
    const oracle_trace_step = b.step("oracle-trace", "Trace expr across corpus: all siblings on same source line (zig build oracle-trace -- \"expr\")");
    oracle_trace_step.dependOn(&oracle_trace.step);

    // oracle-diff-cat: diff with category drilldown.
    //   zig build oracle-diff-cat -- before.tsv after.tsv --cat correct wrong --got-contains typeof
    const oracle_diff_cat = b.addRunArtifact(oracle_exe);
    oracle_diff_cat.addArg("--diff-cat");
    oracle_diff_cat.addPassthruArgs();
    const oracle_diff_cat_step = b.step("oracle-diff-cat", "Diff drilldown by category (zig build oracle-diff-cat -- before.tsv after.tsv [--cat c w] [--got str])");
    oracle_diff_cat_step.dependOn(&oracle_diff_cat.step);

    // oracle-ref-diff: rows where the tsc 6 and tsgo references disagree.
    //   zig build oracle-ref-diff -- tsc.tsv tsgo.tsv
    const oracle_ref_diff = b.addRunArtifact(oracle_exe);
    oracle_ref_diff.addArg("--ref-diff");
    oracle_ref_diff.addPassthruArgs();
    const oracle_ref_diff_step = b.step("oracle-ref-diff", "Rows where two references' snapshots disagree (zig build oracle-ref-diff -- tsc.tsv tsgo.tsv)");
    oracle_ref_diff_step.dependOn(&oracle_ref_diff.step);

    // oracle-filter-snap: snapshot just files matching a pattern.
    //   zig build oracle-filter-snap -- pattern out.tsv
    const oracle_filter_snap = b.addRunArtifact(oracle_exe);
    oracle_filter_snap.addArg("--filter-snap");
    oracle_filter_snap.addPassthruArgs();
    const oracle_filter_snap_step = b.step("oracle-filter-snap", "Snapshot files matching pattern (zig build oracle-filter-snap -- pattern out.tsv)");
    oracle_filter_snap_step.dependOn(&oracle_filter_snap.step);

    // Fuzz smoke test — runs each seed once under the normal test runner.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    fuzz_mod.addImport("es_parser", es_parser_mod);
    const fuzz_tests = b.addTest(.{ .root_module = fuzz_mod });
    test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);

    // `zig build fuzz` — stdin-reading binary for AFL++ / honggfuzz.
    //
    // Quick start:
    //   zig build fuzz
    //   mkdir -p corpus && cp src/fuzz.zig corpus/  # bootstrap seed
    //   afl-fuzz -i corpus/ -o findings/ -- ./zig-out/bin/fuzz-ez
    const fuzz_step = b.step("fuzz", "Build AFL++/honggfuzz stdin fuzz target");
    const fuzz_exe_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = .Debug,
    });
    fuzz_exe_mod.addImport("es_parser", es_parser_mod);
    const fuzz_exe = b.addExecutable(.{ .name = "fuzz-ez", .root_module = fuzz_exe_mod });
    b.installArtifact(fuzz_exe);
    fuzz_step.dependOn(&b.addInstallArtifact(fuzz_exe, .{}).step);

    // zbc: run the Zig bug checker over src/.
    const zbc_dep = b.dependency("zbc", .{
        .target = target,
        .optimize = .ReleaseFast,
    });
    const zbc_exe = zbc_dep.artifact("zbc");
    const run_zbc = b.addRunArtifact(zbc_exe);
    // `index_minus_one_without_zero_guard` proves non-emptiness only locally, so
    // it reports four false positives here where the guard is a few lines up
    // (`body.end == 0` returns early; `params_end > params_start`; `has_rest` is
    // only set while scanning a non-empty element list).  Every other invariant
    // runs — the memory-lifetime ones are the reason this step exists.
    run_zbc.addArg("--disable=index_minus_one_without_zero_guard");
    run_zbc.addDirectoryArg(b.path("src"));
    const zbc_step = b.step("zbc", "Run zbc bug checker on src/");
    zbc_step.dependOn(&run_zbc.step);
    b.default_step.dependOn(&run_zbc.step);
}
