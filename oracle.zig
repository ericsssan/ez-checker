// ez-checker oracle — validated against the TypeScript compiler's own test
// corpus, treating tsc as the ground-truth oracle (the same corpus TypeScript
// uses to test itself). This one file is both:
//
//   * the test suite   — `zig build test-oracle` runs the `test` block below.
//                         It sweeps EVERY section of EVERY `.types` baseline in
//                         the vendored submodule, compares ez-checker's inferred
//                         type for every expression against tsc's, and FAILS the
//                         build if conformance regresses below the committed
//                         ratchet (oracle/baseline.lock).
//
//   * the executable   — `zig build run-oracle` runs `main()`, doing the same
//                         sweep and printing the same full report.
//
// Honesty is the point: nothing relevant is silently skipped, and the report is
// verbose by default. Multi-section baselines are evaluated as a single program
// (cross-file types resolve correctly). Every baseline expression lands in
// exactly one reported bucket — correct / wrong / coverage-gap / no-node — so
// the denominator can't be shrunk to flatter the rate. The breakdown tables
// cover ALL expression types (not just primitives), grouped by tsc category →
// ez category with a concrete example per row.
//
// Reference: TypeScript 7 (tsgo) `.types` baselines, pinned in
// oracle/baseline.lock and fetched by oracle/fetch-tsgo.sh.  The tsc 6
// baselines in the `typescript/` submodule remain available (`--ref tsc`).
//
// Anchoring strategy (why this is robust):
//   A `.types` section interleaves each source line with `>expr : type` entries
//   for the expressions starting on that line. We collect the non-`>` lines as
//   the "effective source" — *exactly* the text the baseline's expr fragments
//   were sliced from — so parsing it aligns AST node line-numbers and node
//   source-text with the baseline with zero realignment. Both exprs and types
//   can contain " : ", so the split needs care: in tsc 6 baselines it is the
//   decoration line's first `^` column; tsgo baselines have no decoration
//   line, so each candidate split is checked against the source text at the
//   entry's line (`splitBySource`), with ambiguous/unmatched rows counted.
//
// Compiler options (fix #2):
//   Each .types file's header encodes the source path. We read that file and
//   parse its `// @option: value` directives (TypeScript's test-harness
//   equivalent of tsconfig.json) to extract CompilerOpts.  Sections compiled
//   with options ez-checker doesn't yet model are tagged `is_strict` and
//   counted separately — they remain in the denominator (honest) but are
//   broken out in the report.
//
// Cross-file evaluation (fix #3):
//   When a .types file contains multiple sections (19% of the corpus), all
//   compatible sections (ts + dts, or tsx-only, etc.) are concatenated into
//   one source and evaluated with a single checker pass, so types defined in
//   one section are in scope for subsequent sections.

const std = @import("std");
const ez = @import("ez_checker");
const parser = @import("es_parser");
const Checker = ez.Checker;
const ast = parser.ast;
const Ast = ast.Ast;
const NodeIndex = ast.NodeIndex;
const Language = parser.token.Language;

// ── References ────────────────────────────────────────────────────────────
//
// The oracle scores against one of two references.  Both are directories of
// `.types` baselines plus the `tests/cases` sources they were generated from
// (read only for `// @option` directives).
//
//   tsgo — TypeScript 7, the Go compiler (default; the ratchet's reference).
//          Pinned in oracle/baseline.lock (reference_tag / reference_commit /
//          reference_cases_commit / reference_sha256) and fetched into tsgo/ by
//          oracle/fetch-tsgo.sh.  No `^^^` underline lines: the expr/type split
//          is resolved against the source (`splitBySource`).
//   tsc  — TypeScript 6, the `typescript/` submodule.  Kept for the transition
//          (README reports both rates) and as ground truth for the splitter.

pub const RefFormat = enum { tsc, tsgo };

pub const Reference = struct {
    name: []const u8,
    format: RefFormat,
    /// Directories scanned (non-recursively) for `*.types`.
    dirs: []const []const u8,
    /// Root that `//// [tests/cases/...] ////` header paths are relative to.
    ts_root: ?[]const u8,
};

pub const REF_DIR = "typescript/tests/baselines/reference";
pub const TSGO_BASELINES = "tsgo/baselines/tsc/testdata/baselines/reference/submodule";

pub const TSC_REF = Reference{
    .name = "tsc 6 (typescript/ submodule)",
    .format = .tsc,
    .dirs = &.{REF_DIR},
    .ts_root = "typescript",
};

pub const TSGO_REF = Reference{
    .name = "tsgo (TypeScript 7)",
    .format = .tsgo,
    .dirs = &.{ TSGO_BASELINES ++ "/compiler", TSGO_BASELINES ++ "/conformance" },
    .ts_root = "tsgo/cases",
};

const MAX_FILE = 16 * 1024 * 1024;
const MAX_SECTION_SRC = 512 * 1024;
const TOP_N = 16; // rows per breakdown table

// Per-language buckets (informative conformance-by-language table).
const LANG_N = 5;
const LANG_NAMES = [LANG_N][]const u8{ "ts", "d.ts", "tsx", "js", "jsx" };
fn langIdx(l: Language) usize {
    return switch (l) {
        .ts => 0,
        .dts => 1,
        .tsx => 2,
        .js => 3,
        .jsx => 4,
        // Never produced by `Language.fromExtension`, which is the only
        // source of `Language` values in this sweep — a caller-constructed
        // language tag for non-corpus use of es-parser.
        .js_ts => unreachable,
    };
}

// ── Compiler options (parsed from // @ directives in source file) ────────────

const CompilerOpts = struct {
    strict: bool = false,
    strict_null_checks: bool = false,
    strict_set: bool = false, // @strict was written (either value)
    snc_set: bool = false, // @strictNullChecks was written (either value)
    /// package.json `@filename` sections from the source case file (not present
    /// in the .types baseline) — for bare-specifier `exports` resolution.
    package_jsons: []const ez.PackageJsonFile = &.{},
    // @strictBindCallApply directive — tri-state: null = unset (corpus default
    // is ON, except under @strict:false).  Set explicitly to override.
    strict_bind_call_apply: ?bool = null,
    strict_explicitly_false: bool = false, // @strict: false was written explicitly
    no_implicit_any: bool = false,
    no_unchecked_indexed_access: bool = false,
    exact_optional_property_types: bool = false,
    target: Target = .es5,
    /// `@lib` base ES level (highest full `esXXXX` token; partials like
    /// `es2023.intl` and non-ES libs like `dom` are ignored).  Null when `@lib`
    /// is absent → the checker falls back to `target`.
    lib: ?Target = null,
    module: Module = .none,
    jsx: Jsx = .none,
    /// Root identifier of the JSX factory from `@jsxFactory` or `@reactNamespace`.
    /// E.g. `@jsxFactory: h.createElement` → "h", `@reactNamespace: vdom` → "vdom".
    /// Null when neither pragma is set (defaults to "React" in the checker).
    jsx_factory_name: ?[]const u8 = null,
    check_js: bool = false,
    allow_js: bool = false,
    use_define_for_class_fields: bool = false,
    experimental_decorators: bool = false,
    isolate_modules: bool = false,

    pub const Target = enum { es5, es2015, es2016, es2017, es2018, es2019, es2020, es2021, es2022, es2023, esnext, none };
    pub const Module = enum { commonjs, amd, system, umd, es2015, es2020, es2022, esnext, node16, node18, node20, nodenext, none };
    pub const Jsx = enum { react, react_jsx, react_jsxdev, preserve, react_native, none };

    // True when any option is set that ez-checker doesn't model yet — sections
    // compiled under these options are still evaluated and counted in the
    // denominator but reported separately.
    fn needsUnimplementedOpts(self: CompilerOpts) bool {
        return self.jsx != .none
            or self.experimental_decorators
            or self.isolate_modules;
    }

    // Convert to CheckerOpts for passing to the type checker.
    fn toCheckerOpts(self: CompilerOpts) ez.CheckerOpts {
        return .{
            .strict_null_checks = self.strict or self.strict_null_checks,
            // strictNullChecks was EXPLICITLY turned off (@strict:false or
            // @strictNullChecks:false).  Optional parameters are `T | undefined`
            // by default (even with no directive) but collapse to `T` only when
            // strictNullChecks is explicitly disabled.
            .strict_null_checks_explicit_off = self.strict_explicitly_false or
                (self.snc_set and !self.strict_null_checks),
            .no_implicit_any = self.strict or self.no_implicit_any,
            // CallableFunction/NewableFunction overloads for apply/call/bind are
            // the corpus default; the loose base-Function signatures apply only
            // under an explicit @strict:false (or @strictBindCallApply:false).
            .strict_bind_call_apply = if (self.strict_bind_call_apply) |v| v
                else !self.strict_explicitly_false,
            .strict_explicitly_false = self.strict_explicitly_false,
            .no_unchecked_indexed_access = self.no_unchecked_indexed_access,
            .exact_optional_property_types = self.exact_optional_property_types,
            // JSX elements type as `JSX.Element` under React-style modes; under
            // explicit `preserve` they stay `any`.  Default (unset) behaves
            // React-style, matching how tsc's baselines record .tsx files.
            .jsx_react_mode = self.jsx != .preserve,
            .jsx_factory_name = self.jsx_factory_name,
            .use_define_for_class_fields = self.use_define_for_class_fields,
            .target = switch (self.target) {
                .es5    => .es5,
                .es2015 => .es2015,
                .es2016 => .es2016,
                .es2017 => .es2017,
                .es2018 => .es2018,
                .es2019 => .es2019,
                .es2020 => .es2020,
                .es2021 => .es2021,
                .es2022 => .es2022,
                .es2023 => .es2023,
                .esnext => .esnext,
                .none   => .es5,
            },
            .lib = switch (self.lib orelse self.target) {
                .es5    => .es5,
                .es2015 => .es2015,
                .es2016 => .es2016,
                .es2017 => .es2017,
                .es2018 => .es2018,
                .es2019 => .es2019,
                .es2020 => .es2020,
                .es2021 => .es2021,
                .es2022 => .es2022,
                .es2023 => .es2023,
                .esnext => .esnext,
                .none   => .es5,
            },
            .module = switch (self.module) {
                .commonjs => .commonjs,
                .amd      => .amd,
                .system   => .system,
                .umd      => .umd,
                .es2015   => .es2015,
                .es2020   => .es2020,
                .es2022   => .es2022,
                .esnext   => .esnext,
                .node16   => .node16,
                .node18   => .node18,
                .node20   => .node20,
                .nodenext => .nodenext,
                .none     => .none,
            },
        };
    }
};

// Extract "tests/cases/compiler/foo.ts" from "//// [tests/cases/compiler/foo.ts] ////".
fn extractSourcePath(line: []const u8) ?[]const u8 {
    const pre = "//// [";
    const suf = "] ////";
    if (!std.mem.startsWith(u8, line, pre)) return null;
    if (!std.mem.endsWith(u8, line, suf)) return null;
    return line[pre.len .. line.len - suf.len];
}

// Derive the TypeScript submodule root from ref_dir.
// ref_dir is typically "typescript/tests/baselines/reference".
fn tsRoot(ref_dir: []const u8) ?[]const u8 {
    const suf = "tests/baselines/reference";
    if (!std.mem.endsWith(u8, ref_dir, suf)) return null;
    return std.mem.trimEnd(u8, ref_dir[0 .. ref_dir.len - suf.len], "/");
}

fn isTrue(val: []const u8) bool {
    return std.ascii.eqlIgnoreCase(val, "true");
}

/// Overrides fields in `opts` from `(key=value)` pairs embedded in the
/// baseline filename (e.g. `nodeModules1(module=node16).types`).
/// This is necessary when the source directive has a comma-separated list of
/// values (e.g. `// @module: node16,node18,node20,nodenext`), which means
/// tsc generated separate baseline files for each variant.
fn applyVariantOverrides(opts: *CompilerOpts, filename: []const u8) void {
    var rest = filename;
    while (std.mem.indexOfScalar(u8, rest, '(')) |open| {
        rest = rest[open + 1 ..];
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse break;
        const pair = rest[0..close];
        rest = rest[close + 1 ..];
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = std.mem.trim(u8, pair[0..eq], " ");
        const val = std.mem.trim(u8, pair[eq + 1 ..], " ");
        if (std.mem.eql(u8, key, "module")) opts.module = parseModule(val)
        else if (std.mem.eql(u8, key, "target")) opts.target = parseTarget(val)
        else if (std.mem.eql(u8, key, "lib")) opts.lib = parseLib(val)
        else if (std.mem.eql(u8, key, "strict")) {
            opts.strict = isTrue(val);
            opts.strict_set = true;
            // reset: parseSourceOpts may have set it from multi-value "true, false"
            opts.strict_explicitly_false = !opts.strict;
        }
        else if (std.mem.eql(u8, key, "strictNullChecks")) {
            opts.strict_null_checks = isTrue(val);
            opts.snc_set = true;
        }
        else if (std.mem.eql(u8, key, "strictBindCallApply")) opts.strict_bind_call_apply = isTrue(val)
        else if (std.mem.eql(u8, key, "noImplicitAny")) opts.no_implicit_any = isTrue(val)
        else if (std.mem.eql(u8, key, "noUncheckedIndexedAccess")) opts.no_unchecked_indexed_access = isTrue(val)
        else if (std.mem.eql(u8, key, "exactOptionalPropertyTypes")) opts.exact_optional_property_types = isTrue(val)
        else if (std.mem.eql(u8, key, "jsx")) opts.jsx = parseJsx(val)
        else if (std.mem.eql(u8, key, "useDefineForClassFields")) opts.use_define_for_class_fields = isTrue(val)
        else if (std.mem.eql(u8, key, "experimentalDecorators")) opts.experimental_decorators = isTrue(val)
        else if (std.mem.eql(u8, key, "isolatedModules")) opts.isolate_modules = isTrue(val);
    }
}

fn parseTarget(val: []const u8) CompilerOpts.Target {
    const lower = val;
    if (std.ascii.eqlIgnoreCase(lower, "es5"))    return .es5;
    if (std.ascii.eqlIgnoreCase(lower, "es6") or std.ascii.eqlIgnoreCase(lower, "es2015")) return .es2015;
    if (std.ascii.eqlIgnoreCase(lower, "es2016")) return .es2016;
    if (std.ascii.eqlIgnoreCase(lower, "es2017")) return .es2017;
    if (std.ascii.eqlIgnoreCase(lower, "es2018")) return .es2018;
    if (std.ascii.eqlIgnoreCase(lower, "es2019")) return .es2019;
    if (std.ascii.eqlIgnoreCase(lower, "es2020")) return .es2020;
    if (std.ascii.eqlIgnoreCase(lower, "es2021")) return .es2021;
    if (std.ascii.eqlIgnoreCase(lower, "es2022")) return .es2022;
    if (std.ascii.eqlIgnoreCase(lower, "es2023")) return .es2023;
    if (std.ascii.eqlIgnoreCase(lower, "esnext")) return .esnext;
    return .none;
}

/// `@lib` is a comma-separated list (`es2022,es2023.intl,dom`).  Return the
/// highest FULL `esXXXX` token (partials like `es2023.intl` and non-ES libs
/// like `dom` are not matched by parseTarget → skipped); null if none present.
fn parseLib(val: []const u8) ?CompilerOpts.Target {
    var it = std.mem.tokenizeScalar(u8, val, ',');
    var best: ?CompilerOpts.Target = null;
    while (it.next()) |raw| {
        const t = parseTarget(std.mem.trim(u8, raw, " "));
        if (t == .none) continue;
        if (best == null or @intFromEnum(t) > @intFromEnum(best.?)) best = t;
    }
    return best;
}

fn parseModule(val: []const u8) CompilerOpts.Module {
    if (std.ascii.eqlIgnoreCase(val, "commonjs") or std.ascii.eqlIgnoreCase(val, "node")) return .commonjs;
    if (std.ascii.eqlIgnoreCase(val, "amd"))      return .amd;
    if (std.ascii.eqlIgnoreCase(val, "system"))   return .system;
    if (std.ascii.eqlIgnoreCase(val, "umd"))      return .umd;
    if (std.ascii.eqlIgnoreCase(val, "es6") or std.ascii.eqlIgnoreCase(val, "es2015")) return .es2015;
    if (std.ascii.eqlIgnoreCase(val, "es2020"))   return .es2020;
    if (std.ascii.eqlIgnoreCase(val, "es2022"))   return .es2022;
    if (std.ascii.eqlIgnoreCase(val, "esnext"))   return .esnext;
    if (std.ascii.eqlIgnoreCase(val, "node16"))   return .node16;
    if (std.ascii.eqlIgnoreCase(val, "node18"))   return .node18;
    if (std.ascii.eqlIgnoreCase(val, "node20"))   return .node20;
    if (std.ascii.eqlIgnoreCase(val, "nodenext")) return .nodenext;
    return .none;
}

fn parseJsx(val: []const u8) CompilerOpts.Jsx {
    if (std.ascii.eqlIgnoreCase(val, "react"))        return .react;
    if (std.ascii.eqlIgnoreCase(val, "react-jsx"))    return .react_jsx;
    if (std.ascii.eqlIgnoreCase(val, "react-jsxdev")) return .react_jsxdev;
    if (std.ascii.eqlIgnoreCase(val, "preserve"))     return .preserve;
    if (std.ascii.eqlIgnoreCase(val, "react-native")) return .react_native;
    return .none;
}

fn parseSourceOpts(io: std.Io, arena: std.mem.Allocator, ts_root_dir: []const u8, source_rel_path: []const u8) CompilerOpts {
    const full_path = std.fmt.allocPrint(arena, "{s}/{s}", .{ ts_root_dir, source_rel_path }) catch return .{};
    const raw_content = std.Io.Dir.cwd().readFileAlloc(io, full_path, arena, std.Io.Limit.limited(512 * 1024)) catch return .{};
    // Strip UTF-8 BOM (EF BB BF) if present — many TypeScript test files include it,
    // which would otherwise cause the leading `//` check to fail on the first line.
    const content = if (std.mem.startsWith(u8, raw_content, "\xEF\xBB\xBF")) raw_content[3..] else raw_content;
    var opts = CompilerOpts{};
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        // TypeScript's test harness accepts both `// @opt` and `//@opt`
        // (optional space after the `//`).  Require a leading `//` then `@`.
        if (!std.mem.startsWith(u8, line, "//")) break; // stop at first non-directive
        const after_slashes = std.mem.trim(u8, line[2..], " ");
        if (after_slashes.len == 0 or after_slashes[0] != '@') break;
        const rest = after_slashes[1..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
        const key = std.mem.trim(u8, rest[0..colon], " ");
        const val = std.mem.trim(u8, rest[colon + 1 ..], " ");
        // TypeScript test directive keys are case-insensitive (`@noImplicitAny`
        // and `@noimplicitany` are equivalent).
        const ci = std.ascii.eqlIgnoreCase;
        if (ci(key, "filename")) {
            // Per-file directives follow @filename; only @reactNamespace and @jsxFactory
            // are carried forward (they identify the JSX stub; tsxReactEmitNesting is the
            // only conformance test placing these after @filename).
            while (it.next()) |raw2| {
                const line2 = std.mem.trim(u8, raw2, " \r");
                if (line2.len == 0) continue;
                if (!std.mem.startsWith(u8, line2, "//")) break;
                const after2 = std.mem.trim(u8, line2[2..], " ");
                if (after2.len == 0 or after2[0] != '@') break;
                const rest2 = after2[1..];
                const colon2 = std.mem.indexOfScalar(u8, rest2, ':') orelse continue;
                const key2 = std.mem.trim(u8, rest2[0..colon2], " ");
                const val2 = std.mem.trim(u8, rest2[colon2 + 1 ..], " ");
                if (ci(key2, "filename")) continue;
                if (ci(key2, "reactNamespace")) {
                    opts.jsx_factory_name = val2;
                } else if (ci(key2, "jsxFactory")) {
                    const dot2 = std.mem.indexOfScalar(u8, val2, '.') orelse val2.len;
                    opts.jsx_factory_name = val2[0..dot2];
                }
            }
            break;
        }
        if (ci(key, "strict")) {
            opts.strict = isTrue(val);
            if (!opts.strict) opts.strict_explicitly_false = true;
        } else if (ci(key, "strictNullChecks")) {
            opts.strict_null_checks = isTrue(val);
        } else if (ci(key, "strictBindCallApply")) {
            opts.strict_bind_call_apply = isTrue(val);
        } else if (ci(key, "noImplicitAny")) {
            opts.no_implicit_any = isTrue(val);
        } else if (ci(key, "noUncheckedIndexedAccess")) {
            opts.no_unchecked_indexed_access = isTrue(val);
        } else if (ci(key, "exactOptionalPropertyTypes")) {
            opts.exact_optional_property_types = isTrue(val);
        } else if (ci(key, "target")) {
            opts.target = parseTarget(val);
        } else if (ci(key, "lib")) {
            opts.lib = parseLib(val);
        } else if (ci(key, "module")) {
            opts.module = parseModule(val);
        } else if (ci(key, "jsx")) {
            opts.jsx = parseJsx(val);
        } else if (ci(key, "jsxFactory")) {
            // Extract the root identifier: "@jsxFactory: h.createElement" → "h"
            const dot = std.mem.indexOfScalar(u8, val, '.') orelse val.len;
            opts.jsx_factory_name = val[0..dot];
        } else if (ci(key, "reactNamespace")) {
            opts.jsx_factory_name = val;
        } else if (ci(key, "checkJs")) {
            opts.check_js = isTrue(val);
        } else if (ci(key, "allowJs")) {
            opts.allow_js = isTrue(val);
        } else if (ci(key, "useDefineForClassFields")) {
            opts.use_define_for_class_fields = isTrue(val);
        } else if (ci(key, "experimentalDecorators")) {
            opts.experimental_decorators = isTrue(val);
        } else if (ci(key, "isolatedModules")) {
            opts.isolate_modules = isTrue(val);
        }
    }
    opts.package_jsons = extractPackageJsons(arena, content) catch &.{};
    return opts;
}

/// Scan a multi-file test source for `// @filename: …package.json` sections and
/// return each one's name + JSON body (the package.json isn't in the .types
/// baseline, so it must come from the source case file).
fn extractPackageJsons(arena: std.mem.Allocator, content: []const u8) ![]const ez.PackageJsonFile {
    var out = std.ArrayList(ez.PackageJsonFile).empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    var cur_name: ?[]const u8 = null;
    var body = std.ArrayList(u8).empty;
    const flush = struct {
        fn f(a: std.mem.Allocator, o: *std.ArrayList(ez.PackageJsonFile), nm: ?[]const u8, b: *std.ArrayList(u8)) !void {
            if (nm) |n| if (std.mem.endsWith(u8, n, "package.json") and b.items.len > 0) {
                try o.append(a, .{ .name = n, .source = try a.dupe(u8, b.items) });
            };
            b.clearRetainingCapacity();
        }
    }.f;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trim(u8, line, " \t\r");
        const marker = "// @filename:";
        if (std.mem.startsWith(u8, t, marker)) {
            try flush(arena, &out, cur_name, &body);
            cur_name = std.mem.trim(u8, t[marker.len..], " \t\r");
            continue;
        }
        if (cur_name != null and std.mem.endsWith(u8, cur_name.?, "package.json")) {
            try body.appendSlice(arena, line);
            try body.append(arena, '\n');
        }
    }
    try flush(arena, &out, cur_name, &body);
    return out.toOwnedSlice(arena);
}

// ════════════════════════════════════════════════════════════════════════════
//  Public surface
// ════════════════════════════════════════════════════════════════════════════

pub const Options = struct {
    ref: Reference = TSGO_REF,
    filter: ?[]const u8 = null,
    skip: ?[]const u8 = null,
    limit: usize = std.math.maxInt(usize),
    progress: bool = false,
    snap_writer: ?*SnapWriter = null,
};

pub const Stats = struct {
    files_seen: u64 = 0,
    depth_limit_hits: u64 = 0,
    sections_seen: u64 = 0,
    sections_eval: u64 = 0,
    sections_noncode: u64 = 0,
    sections_large: u64 = 0,
    sections_errored: u64 = 0,
    sections_strict: u64 = 0, // sections compiled with options ez-checker doesn't model

    // ── All-types primary metric (fix #1) ─────────────────────────────────
    // Every baseline expression is bucketed: match + wrong + gap + nonode.
    // nonode = seen - comparable - ambiguous (derived).
    seen: u64 = 0,       // every baseline `>expr : type` entry
    comparable: u64 = 0, // …that resolved to a single ez node
    ambiguous: u64 = 0,  // …excluded: conflicting concrete ez nodes at one anchor
    match: u64 = 0,      // correct (all types)
    wrong: u64 = 0,      // ez returned a different concrete type
    gap: u64 = 0,        // ez returned error/unknown/any for a non-gap tsc type

    // ── Primitive sub-metric (kept for historical comparison) ─────────────
    prim_seen: u64 = 0,
    prim_match: u64 = 0,
    prim_wrong: u64 = 0,
    prim_gap: u64 = 0,
    prim_nonode: u64 = 0,
    prim_ambiguous: u64 = 0, // primitive entries excluded as ambiguous

    prim_seen_lang: [LANG_N]u64 = [_]u64{ 0, 0, 0, 0, 0 },
    prim_match_lang: [LANG_N]u64 = [_]u64{ 0, 0, 0, 0, 0 },

    // ── Split quality (tsgo has no underline; see `splitBySource`) ────────
    // Entries stay in every denominator whatever their split; these count
    // how many were scored on a best guess.
    split_ambiguous: u64 = 0,       // several splits fit — leftmost fit scored
    split_unmatched: u64 = 0,       // no expression side found in the source
    split_ambiguous_match: u64 = 0, // …of split_ambiguous, scored correct
    split_unmatched_match: u64 = 0, // …of split_unmatched, scored correct
    /// tsc runs only: the tsgo splitter re-measured against the underline.
    split_check: SplitCheck = .{},
};

pub const Pattern = struct {
    label: []const u8,
    count: u64,
    ex_file: []const u8,
    ex_expr: []const u8,
    ex_want: []const u8,
    ex_got: []const u8,
};

pub const Result = struct {
    ref: Reference,
    stats: Stats,
    wrong: []Pattern,
    gap: []Pattern,
    nonode: []Pattern,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Result) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};

// ── Per-expression snapshot / dump ──────────────────────────────────────────

pub const SnapWriter = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = std.ArrayList(u8).empty,

    pub fn init(gpa: std.mem.Allocator) SnapWriter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(sw: *SnapWriter) void {
        sw.buf.deinit(sw.gpa);
    }

    pub fn writeHeader(sw: *SnapWriter) void {
        sw.buf.appendSlice(sw.gpa, "file\tsection\tline\texpr\twant\tgot\toutcome\n") catch {};
    }

    pub fn writeRow(sw: *SnapWriter, file: []const u8, sec_name: []const u8, line: u32, expr: []const u8, want: []const u8, got: []const u8, outcome: []const u8) void {
        sw.appendEscaped(file);
        sw.buf.append(sw.gpa, '\t') catch {};
        sw.appendEscaped(sec_name);
        sw.buf.print(sw.gpa, "\t{d}\t", .{line}) catch {};
        sw.appendEscaped(expr);
        sw.buf.append(sw.gpa, '\t') catch {};
        sw.appendEscaped(want);
        sw.buf.append(sw.gpa, '\t') catch {};
        sw.appendEscaped(got);
        sw.buf.append(sw.gpa, '\t') catch {};
        sw.appendEscaped(outcome);
        sw.buf.append(sw.gpa, '\n') catch {};
    }

    /// A field's own tabs/newlines would split it into extra columns or extra
    /// rows, which every consumer (the diff, awk one-liners) then skips as
    /// malformed — silently dropping a few hundred multi-line expressions from
    /// any comparison.  Write them as two-character escapes so one logical row
    /// is always one line of exactly seven fields.
    fn appendEscaped(sw: *SnapWriter, s: []const u8) void {
        for (s) |c| {
            const esc: ?[]const u8 = switch (c) {
                '\t' => "\\t",
                '\n' => "\\n",
                '\r' => "\\r",
                else => null,
            };
            if (esc) |e| sw.buf.appendSlice(sw.gpa, e) catch {} else sw.buf.append(sw.gpa, c) catch {};
        }
    }
};

// ════════════════════════════════════════════════════════════════════════════
//  Sweep
// ════════════════════════════════════════════════════════════════════════════

const Collector = struct {
    ra: std.mem.Allocator,
    wrong: *std.StringHashMap(*Pattern),
    gap: *std.StringHashMap(*Pattern),
    nonode: *std.StringHashMap(*Pattern),
    snap: ?*SnapWriter = null,
    current_file: []const u8 = "",

    fn record(self: *Collector, map: *std.StringHashMap(*Pattern), key: []const u8, file: []const u8, expr: []const u8, want: []const u8, got: []const u8) void {
        const gop = map.getOrPut(key) catch return;
        if (!gop.found_existing) {
            const dk = self.ra.dupe(u8, key) catch return;
            gop.key_ptr.* = dk;
            const p = self.ra.create(Pattern) catch return;
            p.* = .{
                .label = dk,
                .count = 0,
                .ex_file = self.ra.dupe(u8, file) catch "",
                .ex_expr = self.ra.dupe(u8, expr) catch "",
                .ex_want = self.ra.dupe(u8, want) catch "",
                .ex_got = self.ra.dupe(u8, got) catch "",
            };
            gop.value_ptr.* = p;
        }
        gop.value_ptr.*.count += 1;
    }
};

/// sha256 identifying a reference's baseline set — the value pinned as
/// `reference_sha256` in oracle/baseline.lock.  Defined so it can be reproduced
/// with stock tools from the directory holding the reference's suite folders
/// (for tsgo v7.0.x, `tsc/testdata/baselines/reference/submodule`):
///
///     find compiler conformance -name '*.types' | LC_ALL=C sort \
///       | xargs shasum -a 256 | shasum -a 256
///
/// i.e. sha256 over `<sha256 hex>  <suite>/<file>\n` lines, sorted bytewise by
/// path.  oracle/fetch-tsgo.sh computes it the same way.
pub fn referenceSha256(io: std.Io, gpa: std.mem.Allocator, ref: Reference) ![64]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var paths = std.ArrayList([]const u8).empty;
    for (ref.dirs) |rd| {
        const suite = std.fs.path.basename(rd);
        var d = try std.Io.Dir.cwd().openDir(io, rd, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |de| {
            if (de.kind != .file or !std.mem.endsWith(u8, de.name, ".types")) continue;
            try paths.append(aa, try std.fmt.allocPrint(aa, "{s}/{s}", .{ suite, de.name }));
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const parent = std.fs.path.dirname(ref.dirs[0]) orelse ".";
    var outer = std.crypto.hash.sha2.Sha256.init(.{});
    for (paths.items) |rel| {
        const full = try std.fmt.allocPrint(aa, "{s}/{s}", .{ parent, rel });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, full, gpa, std.Io.Limit.limited(MAX_FILE * 4));
        defer gpa.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        outer.update(&hex);
        outer.update("  ");
        outer.update(rel);
        outer.update("\n");
    }
    return std.fmt.bytesToHex(outer.finalResult(), .lower);
}

pub fn run(opts: Options) !Result {
    const child = std.heap.page_allocator;
    const arena_ptr = try child.create(std.heap.ArenaAllocator);
    arena_ptr.* = std.heap.ArenaAllocator.init(child);
    errdefer {
        arena_ptr.deinit();
        child.destroy(arena_ptr);
    }
    const ra = arena_ptr.allocator();

    var wrong_map = std.StringHashMap(*Pattern).init(ra);
    var gap_map = std.StringHashMap(*Pattern).init(ra);
    var nonode_map = std.StringHashMap(*Pattern).init(ra);
    var coll = Collector{ .ra = ra, .wrong = &wrong_map, .gap = &gap_map, .nonode = &nonode_map, .snap = opts.snap_writer };

    var threaded = std.Io.Threaded.init(child, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Root for reading test sources (compiler-option parsing, fix #2).
    const ts_root_dir = opts.ref.ts_root;

    // Enumerate every reference directory up front and sweep in name order:
    // a reference can span several directories (tsgo: compiler/ and
    // conformance/), and a fixed order keeps snapshots stable between runs.
    const RefFile = struct { dir: std.Io.Dir, dir_path: []const u8, name: []const u8 };
    var ref_dirs = std.ArrayList(std.Io.Dir).empty;
    defer for (ref_dirs.items) |d| d.close(io);
    var files = std.ArrayList(RefFile).empty;
    for (opts.ref.dirs) |rd| {
        const d = try std.Io.Dir.cwd().openDir(io, rd, .{ .iterate = true });
        try ref_dirs.append(ra, d);
        var dit = d.iterate();
        while (try dit.next(io)) |de| {
            if (de.kind != .file) continue;
            if (!std.mem.endsWith(u8, de.name, ".types")) continue;
            try files.append(ra, .{ .dir = d, .dir_path = rd, .name = try ra.dupe(u8, de.name) });
        }
    }
    std.mem.sort(RefFile, files.items, {}, struct {
        fn lt(_: void, a: RefFile, b: RefFile) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);

    var stats = Stats{};
    var processed: usize = 0;
    var read_failures: usize = 0;
    for (files.items) |entry| {
        const dir = entry.dir;
        if (opts.filter) |f| if (std.mem.indexOf(u8, entry.name, f) == null) continue;
        if (opts.skip) |sl| {
            var skip_it = std.mem.splitScalar(u8, sl, ',');
            var skip = false;
            while (skip_it.next()) |s| {
                if (s.len > 0 and std.mem.indexOf(u8, entry.name, s) != null) {
                    skip = true;
                    break;
                }
            }
            if (skip) continue;
        }
        if (processed >= opts.limit) break;
        processed += 1;
        stats.files_seen += 1;
        coll.current_file = entry.name;

        var file_arena = std.heap.ArenaAllocator.init(child);
        defer file_arena.deinit();
        const fa = file_arena.allocator();

        const content = dir.readFileAlloc(io, entry.name, fa, std.Io.Limit.limited(MAX_FILE)) catch |err| {
            std.debug.print("error: cannot read baseline '{s}/{s}': {s}\n", .{
                entry.dir_path, entry.name, @errorName(err),
            });
            read_failures += 1;
            continue;
        };
        if (opts.progress) std.debug.print("[{d}] {s}\n", .{ processed, entry.name });

        // Parse compiler options from the corresponding source file (fix #2).
        // Then apply (key=value) overrides from the baseline filename — needed for
        // tests that produce multiple baseline variants from a single comma-separated
        // directive (e.g. `// @module: node16,node18,node20,nodenext`).
        const comp_opts: CompilerOpts = blk: {
            var base: CompilerOpts = if (ts_root_dir) |root| inner: {
                const first_nl = std.mem.indexOfScalar(u8, content, '\n') orelse content.len;
                const first_line = std.mem.trim(u8, content[0..first_nl], " \r");
                if (extractSourcePath(first_line)) |rel| {
                    break :inner parseSourceOpts(io, fa, root, rel);
                }
                break :inner CompilerOpts{};
            } else CompilerOpts{};
            applyVariantOverrides(&base, entry.name);
            break :blk base;
        };

        const check: ?*SplitCheck = if (opts.ref.format == .tsc) &stats.split_check else null;
        const sections = parseSections(fa, content, opts.ref.format, check) catch continue;

        // Evaluate sections — either as a combined program (cross-file fix #3)
        // or independently when languages are incompatible.
        const groups = groupSections(fa, sections) catch {
            // fallback: evaluate independently
            for (sections) |sec| {
                stats.sections_seen += 1;
                const lang = Language.fromExtension(sec.name) orelse {
                    stats.sections_noncode += 1;
                    continue;
                };
                if (sec.source.len > MAX_SECTION_SRC) {
                    stats.sections_large += 1;
                    continue;
                }
                const r = evalSection(fa, sec, lang, comp_opts, &coll, &.{});
                accumulateResult(&stats, r, lang, comp_opts);
            }
            continue;
        };

        for (groups) |grp| {
            // Count individual sections (for sections_seen / sections_noncode).
            for (sections[grp.start..grp.end]) |sec| {
                stats.sections_seen += 1;
                if (Language.fromExtension(sec.name) == null) stats.sections_noncode += 1;
            }

            const lang = grp.lang;
            var names_buf: [64][]const u8 = undefined;
            var names_n: usize = 0;
            for (sections[grp.start..grp.end]) |s2| {
                if (names_n >= names_buf.len) break;
                names_buf[names_n] = s2.name;
                names_n += 1;
            }
            // Cross-module resolver context for this group's isolated modules.
            // Module files (names only — for relative spec resolution) cover the
            // whole group's sections.
            var grp_mfs = std.ArrayList(ez.ModuleFile).empty;
            for (sections[grp.start..grp.end]) |s2| {
                grp_mfs.append(fa, .{ .name = s2.name, .start = 0, .end = 0 }) catch {};
            }
            const mctx = fa.create(ModuleCtx) catch null;
            if (mctx) |mc| mc.* = .{
                .arena = fa,
                .sections = sections[grp.start..grp.end],
                .module_files = grp_mfs.items,
                .package_jsons = comp_opts.toCheckerOpts().package_jsons,
                .base_opts = comp_opts.toCheckerOpts(),
            };

            for (grp.units) |unit| {
                if (unit.sec.source.len > MAX_SECTION_SRC) {
                    stats.sections_large += unit.section_count;
                    continue;
                }
                // Both isolated modules and the shared (script) unit get the
                // resolver: scripts can carry dynamic imports (`import('./x')`)
                // that must resolve to sibling module sections.
                const uctx: ?*ModuleCtx = mctx;
                const r = evalSectionFull(fa, unit.sec, lang, comp_opts, &coll, names_buf[0..names_n], uctx, unit.file_path);
                accumulateResultN(&stats, r, lang, comp_opts, unit.section_count);
            }
            if (mctx) |mc| {
                var modules = mc.cache.valueIterator();
                while (modules.next()) |module| {
                    if (module.*) |cm| stats.depth_limit_hits += cm.checker.depthLimitStatus().hits;
                }
            }
        }
    }

    if (read_failures != 0) {
        std.debug.print("error: failed to read {d} selected baseline file(s)\n", .{read_failures});
        return error.BaselineReadFailed;
    }

    return .{
        .ref = opts.ref,
        .stats = stats,
        .wrong = try topPatterns(ra, &wrong_map),
        .gap = try topPatterns(ra, &gap_map),
        .nonode = try topPatterns(ra, &nonode_map),
        .arena = arena_ptr,
    };
}

fn accumulateResult(stats: *Stats, r: SecResult, lang: Language, comp_opts: CompilerOpts) void {
    accumulateResultN(stats, r, lang, comp_opts, 1);
}

fn accumulateResultN(stats: *Stats, r: SecResult, lang: Language, comp_opts: CompilerOpts, n: usize) void {
    stats.depth_limit_hits += r.depth_limit_hits;
    switch (r.status) {
        .errored => {
            stats.sections_errored += n;
        },
        .ok => {
            stats.sections_eval += n;
            if (comp_opts.needsUnimplementedOpts()) stats.sections_strict += n;
            stats.seen += r.seen;
            stats.comparable += r.comparable;
            stats.ambiguous += r.ambiguous;
            stats.match += r.match;
            stats.wrong += r.wrong;
            stats.gap += r.gap;
            stats.prim_seen += r.prim_seen;
            stats.prim_match += r.prim_match;
            stats.prim_wrong += r.prim_wrong;
            stats.prim_gap += r.prim_gap;
            stats.prim_nonode += r.prim_nonode;
            stats.prim_ambiguous += r.prim_ambiguous;
            stats.split_ambiguous += r.split_ambiguous;
            stats.split_unmatched += r.split_unmatched;
            stats.split_ambiguous_match += r.split_ambiguous_match;
            stats.split_unmatched_match += r.split_unmatched_match;
            const li = langIdx(lang);
            stats.prim_seen_lang[li] += r.prim_seen;
            stats.prim_match_lang[li] += r.prim_match;
        },
    }
}

// ── Offline diff between two snapshots ───────────────────────────────────────

fn parseTsvFields(line: []const u8, out: [][]const u8) bool {
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, line, '\t');
    while (it.next()) |f| {
        if (i >= out.len) return false;
        out[i] = f;
        i += 1;
    }
    return i == out.len;
}

/// Join key for a snapshot row: `(file, section, line, expr)` plus the row's
/// OCCURRENCE index among rows sharing that 4-tuple.
///
/// The 4-tuple ALONE IS NOT UNIQUE — 41k of the corpus's 657k rows share one
/// (highest multiplicity: 391), since tsc's baseline scores the same expression
/// text several times on a line.  Keying on it collapsed each duplicate group
/// to its LAST row, so every other row in the group joined against the wrong
/// sibling and the diff reported transitions that never happened: a display-only
/// change came out as 811 correct→gap regressions and a net −8, where the truth
/// was +192 correct with ZERO correct-losses.  Both sweeps enumerate rows in the
/// same order, so the Nth occurrence in `before` is the Nth in `after`.
fn snapJoinKey(aa: std.mem.Allocator, seen: *std.StringHashMap(u32), f: []const []const u8) ![]const u8 {
    const base = try std.fmt.allocPrint(aa, "{s}\t{s}\t{s}\t{s}", .{ f[0], f[1], f[2], f[3] });
    const gop = try seen.getOrPut(base);
    if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 0;
    return std.fmt.allocPrint(aa, "{s}\t#{d}", .{ base, gop.value_ptr.* });
}

/// ez had no answer (any, unknown or error) and now has a wrong one. "Net
/// correct" does not move for these, so the diff counts them on their own.
fn gapToWrong(before: []const u8, after: []const u8) bool {
    return std.mem.eql(u8, before, "gap") and std.mem.eql(u8, after, "wrong");
}

fn runDiff(io: std.Io, gpa: std.mem.Allocator, before_path: []const u8, after_path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const before_bytes = try std.Io.Dir.cwd().readFileAlloc(io, before_path, aa, std.Io.Limit.unlimited);
    const after_bytes  = try std.Io.Dir.cwd().readFileAlloc(io, after_path,  aa, std.Io.Limit.unlimited);

    const BeforeRow = struct { got: []const u8, outcome: []const u8 };
    var before_map = std.StringHashMap(BeforeRow).init(aa);

    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, before_bytes, '\n');
        _ = it.next(); // skip header
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            const key = try snapJoinKey(aa, &seen, &f);
            try before_map.put(key, .{ .got = f[5], .outcome = f[6] });
        }
    }

    const TransKey = struct { before: []const u8, after: []const u8 };
    const TransKeyCtx = struct {
        pub fn hash(_: @This(), k: TransKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.before);
            h.update("|");
            h.update(k.after);
            return h.final();
        }
        pub fn eql(_: @This(), a: TransKey, b: TransKey) bool {
            return std.mem.eql(u8, a.before, b.before) and std.mem.eql(u8, a.after, b.after);
        }
    };
    const Example = struct { file: []const u8, expr: []const u8, want: []const u8, before_got: []const u8, after_got: []const u8 };
    const TransVal = struct { count: u64 = 0, ex: ?Example = null };
    var trans_map = std.HashMap(TransKey, TransVal, TransKeyCtx, 80).init(aa);

    var wrong_changed: u64 = 0;
    var new_count: u64 = 0;
    var matched_count: u64 = 0;
    var after_count: u64 = 0;

    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, after_bytes, '\n');
        _ = it.next(); // skip header
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            after_count += 1;
            const key = try snapJoinKey(aa, &seen, &f);
            if (before_map.get(key)) |br| {
                matched_count += 1;
                const tk = TransKey{ .before = br.outcome, .after = f[6] };
                const gop = try trans_map.getOrPut(tk);
                if (!gop.found_existing) {
                    gop.key_ptr.* = .{ .before = try aa.dupe(u8, br.outcome), .after = try aa.dupe(u8, f[6]) };
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.count += 1;
                if (std.mem.eql(u8, br.outcome, "wrong") and std.mem.eql(u8, f[6], "wrong") and
                    !std.mem.eql(u8, br.got, f[5])) wrong_changed += 1;
                if (gop.value_ptr.ex == null) {
                    gop.value_ptr.ex = .{ .file = f[0], .expr = f[3], .want = f[4], .before_got = br.got, .after_got = f[5] };
                }
            } else {
                new_count += 1;
            }
        }
    }

    const before_count = before_map.count();
    const removed_count = if (before_count > matched_count) before_count - matched_count else 0;

    const TransEntry = struct { before: []const u8, after: []const u8, count: u64, ex: ?Example };
    var list = std.ArrayList(TransEntry).empty;
    var tit = trans_map.iterator();
    while (tit.next()) |entry| {
        try list.append(aa, .{ .before = entry.key_ptr.before, .after = entry.key_ptr.after, .count = entry.value_ptr.count, .ex = entry.value_ptr.ex });
    }
    std.mem.sort(TransEntry, list.items, {}, struct {
        fn lt(_: void, a: TransEntry, b: TransEntry) bool {
            const a_same = std.mem.eql(u8, a.before, a.after);
            const b_same = std.mem.eql(u8, b.before, b.after);
            if (a_same != b_same) return !a_same; // changed transitions first
            return a.count > b.count;
        }
    }.lt);

    std.debug.print("\n════ Oracle Diff ════\n", .{});
    std.debug.print("  before: {s}\n  after:  {s}\n\n", .{ before_path, after_path });
    std.debug.print("  before expressions  : {d}\n", .{before_map.count()});
    std.debug.print("  after expressions   : {d}\n", .{after_count});
    if (new_count > 0)     std.debug.print("  new  (only in after): {d}\n", .{new_count});
    if (removed_count > 0) std.debug.print("  gone (only in before): {d}\n", .{removed_count});
    std.debug.print("\n  Transitions (before → after):\n\n", .{});

    var correct_gain: i64 = 0;
    var correct_loss: i64 = 0;
    var new_wrong: u64 = 0;
    for (list.items) |t| {
        const same = std.mem.eql(u8, t.before, t.after);
        const to_ok = !same and std.mem.eql(u8, t.after, "correct");
        const from_ok = !same and std.mem.eql(u8, t.before, "correct");
        const marker: []const u8 = if (to_ok) "  ++ gain" else if (from_ok) "  -- REGRESSION" else if (gapToWrong(t.before, t.after)) "  -- NEW WRONG" else "";
        std.debug.print("    {s:>10} → {s:<12}  {d:>8}{s}\n", .{ t.before, t.after, t.count, marker });
        if (to_ok) correct_gain += @intCast(t.count);
        if (from_ok) correct_loss += @intCast(t.count);
        if (gapToWrong(t.before, t.after)) new_wrong += t.count;
    }

    const net: i64 = correct_gain - correct_loss;
    std.debug.print("\n  Net correct: {s}{d}  (gain={d} loss={d})\n", .{
        if (net >= 0) @as([]const u8, "+") else "", net, correct_gain, correct_loss,
    });
    std.debug.print("  Gap to wrong: {d}   wrong to another wrong: {d}\n", .{ new_wrong, wrong_changed });

    for (list.items) |t| {
        if (std.mem.eql(u8, t.before, t.after)) continue;
        const interesting = std.mem.eql(u8, t.after, "correct") or std.mem.eql(u8, t.before, "correct") or
            gapToWrong(t.before, t.after);
        if (!interesting) continue;
        const ex = t.ex orelse continue;
        std.debug.print("\n  e.g. {s}→{s}  file={s}  `{s}`\n    want:   {s}\n    before: {s}\n    after:  {s}\n", .{
            t.before, t.after, ex.file,
            ellipsis(ex.expr, 60), ellipsis(ex.want, 60),
            ellipsis(ex.before_got, 60), ellipsis(ex.after_got, 60),
        });
    }
    std.debug.print("\n════════════════════\n", .{});
}

// ── Reference diff: where tsc 6 and tsgo disagree ───────────────────────────
//
// Usage:  oracle --ref-diff tsc.tsv tsgo.tsv   (two `--snapshot` files, one per
// reference).  Rows are joined on (file, section, line, expr, occurrence).  A
// joined row whose (normalised) type differs between the references is a
// reference change, not an ez-checker bug; the count of those where ez-checker
// agrees with tsc 6 is how much of the tsgo-vs-tsc rate gap is "ez learned
// tsc 6's display".

fn runRefDiff(io: std.Io, gpa: std.mem.Allocator, a_path: []const u8, b_path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const a_bytes = try std.Io.Dir.cwd().readFileAlloc(io, a_path, aa, std.Io.Limit.unlimited);
    const b_bytes = try std.Io.Dir.cwd().readFileAlloc(io, b_path, aa, std.Io.Limit.unlimited);

    const Row = struct { want: []const u8, got: []const u8, outcome: []const u8 };
    var a_map = std.StringHashMap(Row).init(aa);
    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, a_bytes, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            const key = try snapJoinKey(aa, &seen, &f);
            try a_map.put(key, .{ .want = f[4], .got = f[5], .outcome = f[6] });
        }
    }

    var b_rows: u64 = 0;
    var joined: u64 = 0;
    var differ: u64 = 0;
    var differ_ez_a: u64 = 0; // ez agrees with A (tsc 6), not B
    var differ_ez_b: u64 = 0; // ez agrees with B (tsgo)
    var b_correct_joined: u64 = 0;
    var a_correct_joined: u64 = 0;
    const Ex = struct { file: []const u8, expr: []const u8, a: []const u8, b: []const u8, got: []const u8 };
    var examples = std.ArrayList(Ex).empty;
    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, b_bytes, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            b_rows += 1;
            const key = try snapJoinKey(aa, &seen, &f);
            const ar = a_map.get(key) orelse continue;
            joined += 1;
            const b_ok = std.mem.eql(u8, f[6], "correct");
            const a_ok = std.mem.eql(u8, ar.outcome, "correct");
            if (b_ok) b_correct_joined += 1;
            if (a_ok) a_correct_joined += 1;
            if (std.mem.eql(u8, ar.want, f[4])) continue;
            differ += 1;
            if (a_ok) differ_ez_a += 1;
            if (b_ok) differ_ez_b += 1;
            if (a_ok and examples.items.len < 12 and examples.items.len * 997 <= differ) {
                try examples.append(aa, .{ .file = f[0], .expr = f[3], .a = ar.want, .b = f[4], .got = f[5] });
            }
        }
    }
    const a_rows = a_map.count();
    std.debug.print("\n════ Reference diff ════\n", .{});
    std.debug.print("  A: {s}  ({d} rows)\n  B: {s}  ({d} rows)\n\n", .{ a_path, a_rows, b_path, b_rows });
    std.debug.print("  joined rows (file, section, line, expr, occurrence) : {d}\n", .{joined});
    std.debug.print("  only in A : {d}\n  only in B : {d}\n", .{ a_rows - joined, b_rows - joined });
    std.debug.print("  joined rows where ez is correct  vs A: {d}   vs B: {d}\n", .{ a_correct_joined, b_correct_joined });
    std.debug.print("\n  A/B disagree on the normalised type : {d}\n", .{differ});
    std.debug.print("  ├─ ez matches A (not an ez bug vs B) : {d}\n", .{differ_ez_a});
    std.debug.print("  ├─ ez matches B                      : {d}\n", .{differ_ez_b});
    std.debug.print("  └─ ez matches neither                : {d}\n", .{differ - differ_ez_a - differ_ez_b});
    for (examples.items) |e| {
        std.debug.print("\n  e.g. {s}: `{s}`\n    A:  {s}\n    B:  {s}\n    ez: {s}\n", .{
            e.file, ellipsis(e.expr, 60), ellipsis(e.a, 70), ellipsis(e.b, 70), ellipsis(e.got, 70),
        });
    }
    std.debug.print("\n════════════════════════\n", .{});
}

// ── Diff drilldown: filter by transition category and/or got value ─────────────

const DiffCatOpts = struct {
    cat_before: ?[]const u8 = null,
    cat_after:  ?[]const u8 = null,
    got_filter: ?[]const u8 = null,
    max_per_file: usize = 8,
};

fn runDiffCat(
    io: std.Io,
    gpa: std.mem.Allocator,
    before_path: []const u8,
    after_path: []const u8,
    dopts: DiffCatOpts,
) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const before_bytes = try std.Io.Dir.cwd().readFileAlloc(io, before_path, aa, std.Io.Limit.unlimited);
    const after_bytes  = try std.Io.Dir.cwd().readFileAlloc(io, after_path,  aa, std.Io.Limit.unlimited);

    const BeforeRow = struct { got: []const u8, outcome: []const u8 };
    var before_map = std.StringHashMap(BeforeRow).init(aa);
    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, before_bytes, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            const key = try snapJoinKey(aa, &seen, &f);
            try before_map.put(key, .{ .got = f[5], .outcome = f[6] });
        }
    }

    const Hit = struct { expr: []const u8, want: []const u8, got_after: []const u8 };
    var file_hits = std.StringHashMap(std.ArrayList(Hit)).init(aa);
    var total: u64 = 0;

    {
        var seen = std.StringHashMap(u32).init(aa);
        var it = std.mem.splitScalar(u8, after_bytes, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(line, &f)) continue;
            const key = try snapJoinKey(aa, &seen, &f);
            const br = before_map.get(key) orelse continue;
            // Skip unchanged transitions unless category filter is set
            if (dopts.cat_before == null and dopts.cat_after == null) {
                if (std.mem.eql(u8, br.outcome, f[6])) continue;
            }
            if (dopts.cat_before) |cb| if (!std.mem.eql(u8, br.outcome, cb)) continue;
            if (dopts.cat_after)  |ca| if (!std.mem.eql(u8, f[6],      ca)) continue;
            if (dopts.got_filter) |gf| if (std.mem.indexOf(u8, f[5], gf) == null) continue;
            total += 1;
            const fk = try aa.dupe(u8, f[0]);
            const gop = try file_hits.getOrPut(fk);
            if (!gop.found_existing) gop.value_ptr.* = std.ArrayList(Hit).empty;
            try gop.value_ptr.append(aa, .{
                .expr     = try aa.dupe(u8, f[3]),
                .want     = try aa.dupe(u8, f[4]),
                .got_after = try aa.dupe(u8, f[5]),
            });
        }
    }

    std.debug.print("\n════ Diff Drilldown ════\n", .{});
    std.debug.print("  before: {s}\n  after:  {s}\n", .{ before_path, after_path });
    if (dopts.cat_before != null or dopts.cat_after != null)
        std.debug.print("  transition: {s} → {s}\n", .{ dopts.cat_before orelse "*", dopts.cat_after orelse "*" });
    if (dopts.got_filter) |gf|
        std.debug.print("  got-contains: \"{s}\"\n", .{gf});
    std.debug.print("  matches: {d}  files: {d}\n\n", .{ total, file_hits.count() });

    const FileEntry = struct { name: []const u8, hits: []Hit };
    var flist = std.ArrayList(FileEntry).empty;
    var fit = file_hits.iterator();
    while (fit.next()) |e|
        try flist.append(aa, .{ .name = e.key_ptr.*, .hits = e.value_ptr.items });
    std.mem.sort(FileEntry, flist.items, {}, struct {
        fn lt(_: void, a: FileEntry, b: FileEntry) bool { return a.hits.len > b.hits.len; }
    }.lt);

    for (flist.items) |fe| {
        std.debug.print("  [{d:>4}]  {s}\n", .{ fe.hits.len, fe.name });
        const show = @min(fe.hits.len, dopts.max_per_file);
        for (fe.hits[0..show]) |h| {
            std.debug.print("         {s:<45}  want={s:<25}  got={s}\n", .{
                ellipsis(h.expr, 45), ellipsis(h.want, 25), ellipsis(h.got_after, 40),
            });
        }
        if (fe.hits.len > dopts.max_per_file)
            std.debug.print("         ... +{d} more\n", .{ fe.hits.len - dopts.max_per_file });
        std.debug.print("\n", .{});
    }
    std.debug.print("════════════════════\n", .{});
}

// ── Inference trace: show all sibling expressions on the same source lines ─────
//
// Usage:  zig build oracle-trace -- "expr_text"
//     or: zig build oracle-trace -- "expr_text" --filter file_pattern
//
// For each source line where expr_text appears, prints every expression on
// that line together with its want/got types, so you can see what the
// surrounding context inferred and why a particular expression went wrong.

fn runTrace(gpa: std.mem.Allocator, snap: *const SnapWriter, expr_pat: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // Pass 1: collect group keys (file+section+line) that contain a matching expr.
    var matching_groups = std.StringHashMap(void).init(aa);
    var total_matches: u32 = 0;
    {
        var it = std.mem.splitScalar(u8, snap.buf.items, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const row = std.mem.trimEnd(u8, raw, "\r");
            if (row.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(row, &f)) continue;
            if (std.mem.indexOf(u8, f[3], expr_pat) == null) continue;
            total_matches += 1;
            const gk = try std.fmt.allocPrint(aa, "{s}\t{s}\t{s}", .{ f[0], f[1], f[2] });
            try matching_groups.put(gk, {});
        }
    }

    if (total_matches == 0) {
        std.debug.print("\nNo expressions matching '{s}' found.\n", .{expr_pat});
        return;
    }

    std.debug.print("\n════ Trace: '{s}' ════\n", .{expr_pat});
    std.debug.print("Matching rows: {d}  unique source lines: {d}\n\n", .{
        total_matches, matching_groups.count(),
    });

    // Pass 2: print each matching group (all expressions on the same source line).
    var prev_gk: []const u8 = "";
    var group_n: u32 = 0;
    {
        var it = std.mem.splitScalar(u8, snap.buf.items, '\n');
        _ = it.next();
        while (it.next()) |raw| {
            const row = std.mem.trimEnd(u8, raw, "\r");
            if (row.len == 0) continue;
            var f: [7][]const u8 = undefined;
            if (!parseTsvFields(row, &f)) continue;
            const gk = try std.fmt.allocPrint(aa, "{s}\t{s}\t{s}", .{ f[0], f[1], f[2] });
            if (!matching_groups.contains(gk)) {
                aa.free(gk);
                continue;
            }
            if (!std.mem.eql(u8, gk, prev_gk)) {
                group_n += 1;
                std.debug.print("[{d}] {s}  §{s}  line {s}\n", .{ group_n, f[0], f[1], f[2] });
                prev_gk = gk; // arena-owned, stable
            } else {
                aa.free(gk);
            }
            const is_match = std.mem.indexOf(u8, f[3], expr_pat) != null;
            const pfx: []const u8 = if (is_match) " >" else "  ";
            const ok: []const u8 = if (std.mem.eql(u8, f[6], "correct")) "OK"
                else if (std.mem.eql(u8, f[6], "wrong")) "WRONG"
                else f[6];
            std.debug.print("{s} {s:<50}  want={s:<25}  got={s:<30}  {s}\n", .{
                pfx,
                ellipsis(f[3], 50), ellipsis(f[4], 25), ellipsis(f[5], 30),
                ok,
            });
        }
    }
    std.debug.print("\n════════════════════\n", .{});
}

// ── Single-file / filtered dump ───────────────────────────────────────────────

fn printDump(snap: *SnapWriter) void {
    std.debug.print("\n════ Expression Dump ════\n", .{});
    std.debug.print("{s:<60}  {s:<40}  {s:<40}  {s}\n", .{ "expr", "want (tsc)", "got (ez)", "outcome" });
    std.debug.print("{s}\n", .{"─────────────────────────────────────────────────────────── ──────────────────────────────────────── ──────────────────────────────────────── ────────"});
    var it = std.mem.splitScalar(u8, snap.buf.items, '\n');
    _ = it.next(); // skip header
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var f: [7][]const u8 = undefined;
        if (!parseTsvFields(line, &f)) continue;
        const marker: []const u8 = switch (f[6][0]) {
            'c' => "  OK",
            'w' => "  WRONG",
            'g' => "  gap",
            'n' => "  no-node",
            'a' => "  ambig",
            else => "",
        };
        std.debug.print("{s:<60}  {s:<40}  {s:<40}  {s}{s}\n", .{
            ellipsis(f[3], 60), ellipsis(f[4], 40), ellipsis(f[5], 40), f[6], marker,
        });
    }
    std.debug.print("════════════════════════\n", .{});
}

// ── Cross-file section grouping (fix #3) ─────────────────────────────────────

const SectionGroup = struct {
    start: usize,  // index into sections slice (inclusive)
    end: usize,    // index into sections slice (exclusive)
    lang: Language,
    units: []EvalUnit,
};

const EvalUnit = struct {
    sec: Section,
    section_count: usize,
    /// Importer path for the (isolated) module unit — empty for the shared
    /// ambient+script unit.  Drives relative module resolution.
    file_path: []const u8 = "",
    /// True for an isolated module unit (gets the cross-module resolver).
    is_module: bool = false,
};

/// True when a section is a MODULE — a non-`.d.ts` file with a top-level
/// `import`/`export`.  Such a file has its own module scope in tsc (declarations
/// don't leak globally), so the oracle evaluates it in isolation.  Ambient
/// `.d.ts` and plain script files stay in the shared global program.
fn sectionIsModule(sec: Section) bool {
    if (Language.fromExtension(sec.name) == .dts) return false;
    return hasTopLevelImportExport(sec.source);
}

/// True when `src` has a top-level (brace depth 0) `import`/`export` — a nested
/// `export class` inside `namespace X {}` is a member, not a module marker.
fn hasTopLevelImportExport(src: []const u8) bool {
    var i: usize = 0;
    var depth: i32 = 0;
    while (i < src.len) {
        while (i < src.len and (src[i] == ' ' or src[i] == '\t')) i += 1;
        const line_start = i;
        var j = i;
        while (j < src.len and src[j] != '\n') j += 1;
        const line = src[line_start..j];
        if (depth == 0 and (std.mem.startsWith(u8, line, "import ") or
            std.mem.startsWith(u8, line, "import(") or
            std.mem.startsWith(u8, line, "import\"") or
            std.mem.startsWith(u8, line, "import'") or
            std.mem.startsWith(u8, line, "export ") or
            std.mem.startsWith(u8, line, "export{") or
            std.mem.startsWith(u8, line, "export*") or
            std.mem.startsWith(u8, line, "export=") or
            std.mem.startsWith(u8, line, "export default")))
        {
            return true;
        }
        for (line) |c| {
            if (c == '{') depth += 1 else if (c == '}') depth -= 1;
        }
        i = j + 1;
    }
    return false;
}

/// True for an ambient global `.d.ts` — a declaration file with NO top-level
/// import/export, so its declarations are global to the whole compilation
/// (visible across language groups).  A `.d.ts` WITH a top-level export is an
/// external module, not a global ambient, and is excluded.
fn dtsIsAmbientGlobal(sec: Section) bool {
    if (Language.fromExtension(sec.name) != .dts) return false;
    return !hasTopLevelImportExport(sec.source);
}

// A multi-section group needs whole-program (concatenated) evaluation when any
// section carries a quoted `declare module "<spec>" { … }` — either a cross-file
// augmentation merging into a sibling/ambient module, or an ambient external
// module definition (`declare module "C"`) that importers resolve.  Per-module
// isolation evaluates each section in its own scope and can't reproduce either.
fn groupNeedsConcat(sections: []const Section, start: usize, end: usize) bool {
    if (end - start < 2) return false;
    for (sections[start..end]) |sec| {
        if (std.mem.indexOf(u8, sec.source, "declare module \"") != null or
            std.mem.indexOf(u8, sec.source, "declare module '") != null) return true;
    }
    return false;
}

// Classify language for grouping: .dts is compatible with .ts (ambient decls).
fn groupLang(lang: Language) u8 {
    return switch (lang) {
        .ts, .dts => 0, // ts+dts go together
        .tsx => 1,
        .js, .jsx => 2,
        .js_ts => unreachable, // see langIdx
    };
}

fn combinedLangFor(sections: []const Section, start: usize, end: usize) ?Language {
    var has_ts = false;
    var has_tsx = false;
    var has_js = false;
    for (sections[start..end]) |sec| {
        const lang = Language.fromExtension(sec.name) orelse continue;
        switch (lang) {
            .ts, .dts => has_ts = true,
            .tsx => has_tsx = true,
            .js_ts => unreachable, // see langIdx
            .js, .jsx => has_js = true,
        }
    }
    // Return the dominant language for parsing.
    if (has_ts and !has_tsx and !has_js) return .ts;
    if (has_tsx and !has_ts and !has_js) return .tsx;
    if (has_js and !has_ts and !has_tsx) return .js;
    if (has_ts and has_tsx and !has_js) return .tsx; // jsx parser handles ts subset
    return null; // incompatible mix — can't combine
}

// Count newline characters + 1 = number of lines in s.
fn countLines(s: []const u8) u32 {
    var n: u32 = 1;
    for (s) |c| if (c == '\n') { n += 1; };
    return n;
}

fn groupSections(arena: std.mem.Allocator, sections: []const Section) ![]SectionGroup {
    var groups = std.ArrayList(SectionGroup).empty;

    // Ambient global `.d.ts` sections are visible to EVERY other section in the
    // compilation, even across language groups (e.g. a `react.d.ts` declaring
    // `namespace JSX` is in scope for a sibling `.tsx`).  Collect them once and
    // prepend as source-only context to every unit (deduped against the unit's
    // own sections).
    var ambient = std.ArrayList(usize).empty;
    for (sections, 0..) |sec, si| {
        if (dtsIsAmbientGlobal(sec)) try ambient.append(arena, si);
    }
    const ambient_dts = ambient.items;

    var i: usize = 0;
    while (i < sections.len) {
        // Find a run of sections that share a compatible language group.
        const start = i;
        const first_lang = Language.fromExtension(sections[i].name);
        if (first_lang == null) {
            // Non-code section — skip as a group of one (caller handles noncode).
            i += 1;
            continue;
        }
        const grp_key = groupLang(first_lang.?);
        var end = start + 1;
        while (end < sections.len) : (end += 1) {
            const l = Language.fromExtension(sections[end].name) orelse break;
            if (groupLang(l) != grp_key) break;
        }

        const combined_lang = combinedLangFor(sections, start, end) orelse {
            // Can't combine — emit one group per section.
            for (sections[start..end], start..) |sec, si| {
                const sl = Language.fromExtension(sec.name) orelse {
                    i = si + 1;
                    continue;
                };
                const u = try arena.alloc(EvalUnit, 1);
                u[0] = .{ .sec = sec, .section_count = 1 };
                try groups.append(arena, .{ .start = si, .end = si + 1, .lang = sl, .units = u });
            }
            i = end;
            continue;
        };

        // Hybrid: a group containing a cross-file module augmentation
        // (`declare module "<spec>" { … }`) relies on every section sharing one
        // scope so the augmentation merges into its target — per-module
        // isolation can't reconstruct that merge.  Keep such groups whole
        // (the legacy single-program behaviour); isolate everything else.
        if (groupNeedsConcat(sections, start, end)) {
            var all_idx = std.ArrayList(usize).empty;
            for (start..end) |si| {
                if (Language.fromExtension(sections[si].name) != null) try all_idx.append(arena, si);
            }
            const u = try arena.alloc(EvalUnit, 1);
            u[0] = .{
                .sec = try buildUnitSection(arena, sections, ambient_dts, all_idx.items, null),
                .section_count = end - start,
            };
            try groups.append(arena, .{ .start = start, .end = end, .lang = combined_lang, .units = u });
            i = end;
            continue;
        }

        // Partition: ambient `.d.ts` + plain script files share one global
        // program (`shared`, dts first); each module file is isolated.
        var shared = std.ArrayList(usize).empty; // section indices, dts-first
        var modules = std.ArrayList(usize).empty;
        for (start..end) |si| {
            if (Language.fromExtension(sections[si].name) == .dts) try shared.append(arena, si);
        }
        for (start..end) |si| {
            const l = Language.fromExtension(sections[si].name) orelse continue;
            if (l == .dts) continue;
            if (sectionIsModule(sections[si])) try modules.append(arena, si) else try shared.append(arena, si);
        }

        var units = std.ArrayList(EvalUnit).empty;
        if (shared.items.len > 0) {
            const sec = try buildUnitSection(arena, sections, ambient_dts, shared.items, null);
            try units.append(arena, .{ .sec = sec, .section_count = shared.items.len });
        }
        for (modules.items) |mi| {
            var parts = std.ArrayList(usize).empty;
            for (shared.items) |s| try parts.append(arena, s);
            try parts.append(arena, mi);
            const sec = try buildUnitSection(arena, sections, ambient_dts, parts.items, mi);
            try units.append(arena, .{
                .sec = sec,
                .section_count = 1,
                .file_path = sections[mi].name,
                .is_module = true,
            });
        }
        if (units.items.len == 0) {
            const sec = try buildUnitSection(arena, sections, ambient_dts, shared.items, null);
            try units.append(arena, .{ .sec = sec, .section_count = end - start });
        }
        try groups.append(arena, .{
            .start = start,
            .end = end,
            .lang = combined_lang,
            .units = try units.toOwnedSlice(arena),
        });
        i = end;
    }
    return groups.toOwnedSlice(arena);
}

/// Concatenate the given section indices (in order) into one program source,
/// "\n"-joined, line-remapping entries.  `entries_only` (when non-null)
/// restricts scored entries to that single section index (an isolated module
/// unit must not re-score its shared prelude).  module_files cover every
/// included section for in-source module resolution.
///
/// `context` indices are emitted as SOURCE-ONLY prelude (never scored) and are
/// skipped when they already appear in `indices` — used to make ambient `.d.ts`
/// globals visible across LANGUAGE groups (a `.d.ts` declaring `namespace JSX`
/// is global to a sibling `.tsx`, but the two live in different oracle groups).
fn buildUnitSection(
    arena: std.mem.Allocator,
    sections: []const Section,
    context: []const usize,
    indices: []const usize,
    entries_only: ?usize,
) !Section {
    var src_parts = std.ArrayList([]const u8).empty;
    var all_entries = std.ArrayList(Entry).empty;
    var mod_files = std.ArrayList(ez.ModuleFile).empty;
    var line_offset: u32 = 0;
    var byte_offset: u32 = 0;
    // Ambient context prelude — source only, no scored entries; skip any index
    // already present in `indices` (which carries its own source + entries).
    for (context) |si| {
        if (std.mem.indexOfScalar(usize, indices, si) != null) continue;
        const sec = sections[si];
        try mod_files.append(arena, .{
            .name = sec.name,
            .start = byte_offset,
            .end = byte_offset + @as(u32, @intCast(sec.source.len)),
        });
        try src_parts.append(arena, sec.source);
        byte_offset += @as(u32, @intCast(sec.source.len)) + 1;
        line_offset += countLines(sec.source);
    }
    for (indices) |si| {
        const sec = sections[si];
        const include = if (entries_only) |only| (si == only) else true;
        if (include) {
            for (sec.entries) |e| {
                try all_entries.append(arena, .{ .line = e.line + line_offset, .expr = e.expr, .type_str = e.type_str, .split = e.split });
            }
        }
        try mod_files.append(arena, .{
            .name = sec.name,
            .start = byte_offset,
            .end = byte_offset + @as(u32, @intCast(sec.source.len)),
        });
        try src_parts.append(arena, sec.source);
        byte_offset += @as(u32, @intCast(sec.source.len)) + 1;
        line_offset += countLines(sec.source);
    }
    return Section{
        .name = if (indices.len > 0) sections[indices[0]].name else "",
        .source = try std.mem.join(arena, "\n", src_parts.items),
        .entries = try all_entries.toOwnedSlice(arena),
        .module_files = try mod_files.toOwnedSlice(arena),
    };
}

fn topPatterns(ra: std.mem.Allocator, map: *std.StringHashMap(*Pattern)) ![]Pattern {
    var list = std.ArrayList(Pattern).empty;
    var it = map.valueIterator();
    while (it.next()) |vp| try list.append(ra, vp.*.*);
    std.mem.sort(Pattern, list.items, {}, struct {
        fn gt(_: void, a: Pattern, b: Pattern) bool {
            return a.count > b.count;
        }
    }.gt);
    return list.toOwnedSlice(ra);
}

pub fn pct(num: u64, den: u64) f64 {
    if (den == 0) return 0;
    return 100.0 * @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
}

// ── type categories (for grouping divergences) ──────────────────────────────

fn isNumericLiteralStr(t: []const u8) bool {
    if (t.len == 0) return false;
    var saw_digit = false;
    for (t, 0..) |c, i| {
        if (c >= '0' and c <= '9') saw_digit = true else if (c == '-' and i == 0) {} else if (c == '.') {} else return false;
    }
    return saw_digit;
}

fn typeCategory(t: []const u8) []const u8 {
    const kws = [_][]const u8{
        "string", "number",  "boolean", "void",   "undefined",
        "null",   "never",   "any",     "unknown", "bigint",
        "object", "symbol",  "error",
    };
    for (kws) |k| if (std.mem.eql(u8, t, k)) return k;
    if (t.len == 0) return "(empty)";
    if (t[0] == '"') return "string-literal";
    if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false")) return "boolean-literal";
    if (isNumericLiteralStr(t)) return "number-literal";
    if (std.mem.indexOf(u8, t, " | ") != null) return "union";
    if (std.mem.indexOf(u8, t, "=>") != null or t[0] == '(') return "function";
    if (t[0] == '{') return "object";
    if (std.mem.endsWith(u8, t, "[]")) return "array";
    if (std.mem.indexOfScalar(u8, t, '<') != null) return "generic";
    return "named/other";
}

// ── baseline parsing ───────────────────────────────────────────────────────

/// How an entry's `expr : type` body was split.  tsc 6 baselines carry a
/// `>   : ^^^^` underline whose first `^` column is the exact boundary; tsgo
/// (TypeScript 7) baselines have no underline, so the boundary is resolved
/// against the reconstructed source (see `splitBySource`).
const SplitKind = enum(u8) {
    /// tsc format: boundary from the underline's first `^` column.
    caret,
    /// tsgo format: the body has a single ` : `, or exactly one ` : ` split has
    /// a well-formed type side and an expression side found verbatim in the
    /// source at the entry's line.
    unique,
    /// tsgo format: more than one split fits; scored by the leftmost fit.
    ambiguous,
    /// Several ` : ` and no split's expression side is found in the source (or,
    /// in tsc format, there was no underline); scored by the leftmost
    /// well-formed type split.
    unmatched,
};

const Entry = struct {
    line: u32,
    expr: []const u8,
    type_str: []const u8,
    split: SplitKind = .caret,
};

const Section = struct {
    name: []const u8,
    source: []u8,
    entries: []Entry,
    /// For a combined multi-file group: each constituent section's byte span in
    /// `source` (for the checker's in-memory module resolver).  Empty otherwise.
    module_files: []const ez.ModuleFile = &.{},
};

/// Agreement between the source-based (tsgo) splitter and the underline (tsc)
/// boundary, measured on tsc 6 baselines where the underline is ground truth.
/// This is the splitter's own test: every tsc run re-measures it.
/// ORACLE_SPLIT_DEBUG=1: print every split-check disagreement (tsc runs).
var split_debug = false;

pub const SplitCheck = struct {
    total: u64 = 0,
    unique_agree: u64 = 0,
    unique_disagree: u64 = 0,
    ambiguous_agree: u64 = 0,
    ambiguous_disagree: u64 = 0,
    unmatched_agree: u64 = 0,
    unmatched_disagree: u64 = 0,
    none: u64 = 0,
};

fn isDecoration(body: []const u8) bool {
    var has_caret = false;
    for (body) |c| switch (c) {
        '^' => has_caret = true,
        ' ', '~', ':' => {},
        else => return false,
    };
    return has_caret;
}

fn isSectionHeader(l: []const u8) bool {
    return l.len >= 8 and std.mem.startsWith(u8, l, "=== ") and std.mem.endsWith(u8, l, " ===");
}

const Split = struct { expr: []const u8, type_str: []const u8, kind: SplitKind = .caret };

fn splitEntry(entry_body: []const u8, deco_body: ?[]const u8) ?Split {
    if (deco_body) |deco| {
        const caret = std.mem.indexOfScalar(u8, deco, '^') orelse return null;
        if (caret >= entry_body.len) return null;
        const type_str = std.mem.trim(u8, entry_body[caret..], " \r");
        var expr = std.mem.trimEnd(u8, entry_body[0..caret], " \r");
        if (std.mem.endsWith(u8, expr, ":")) expr = std.mem.trimEnd(u8, expr[0 .. expr.len - 1], " \r");
        expr = std.mem.trim(u8, expr, " ");
        if (type_str.len == 0) return null;
        return .{ .expr = expr, .type_str = type_str };
    }
    const idx = std.mem.lastIndexOf(u8, entry_body, " : ") orelse return null;
    const expr = std.mem.trim(u8, entry_body[0..idx], " ");
    const type_str = std.mem.trim(u8, entry_body[idx + 3 ..], " \r");
    if (type_str.len == 0) return null;
    return .{ .expr = expr, .type_str = type_str, .kind = .unmatched };
}

/// Could `ty` be a whole printed type?  The type printer emits ` : ` only inside
/// a conditional type (`A extends B ? C : D`) or inside a quoted literal, so
/// outside quotes every ` : ` must close an earlier ` ? `, and brackets must
/// balance.  This rejects every split that cuts a ternary or a parenthesised
/// expression in half (`a ? b` / `c : number`).
fn typeWellFormed(ty: []const u8) bool {
    var depth: i32 = 0;
    var open_q: u32 = 0;
    var i: usize = 0;
    while (i < ty.len) {
        const c = ty[i];
        switch (c) {
            '"', '\'', '`' => {
                i += 1;
                while (i < ty.len and ty[i] != c) : (i += 1) {
                    if (ty[i] == '\\') i += 1;
                }
                if (i >= ty.len) return false;
                i += 1;
                continue;
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;
                if (depth < 0) return false;
            },
            ' ' => {
                if (std.mem.startsWith(u8, ty[i..], " ? ")) open_q += 1;
                if (std.mem.startsWith(u8, ty[i..], " : ")) {
                    if (open_q == 0) return false;
                    open_q -= 1;
                }
            },
            else => {},
        }
        i += 1;
    }
    return depth == 0;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

/// Does `expr` occur in `source` starting at some column of the line
/// `[ls, le)`?  Line breaks in the source are skipped, as the baseline walker
/// deletes them from multi-line node text.  Identifier boundaries are respected
/// so `a` does not match the start of `ab`.
fn exprInLine(source: []const u8, ls: usize, le: usize, expr: []const u8) bool {
    if (expr.len == 0) return false;
    var c = ls;
    while (c < le) : (c += 1) {
        if (source[c] != expr[0]) continue;
        if (c > ls and isIdentChar(expr[0]) and isIdentChar(source[c - 1])) continue;
        var i = c;
        var j: usize = 0;
        while (j < expr.len and i < source.len) {
            const sc = source[i];
            if (sc == '\n' or sc == '\r') {
                i += 1;
                continue;
            }
            if (sc != expr[j]) break;
            i += 1;
            j += 1;
        }
        if (j != expr.len) continue;
        if (i < source.len and isIdentChar(expr[expr.len - 1]) and isIdentChar(source[i])) continue;
        return true;
    }
    return false;
}

/// tsgo split.  With a single ` : ` there is nothing to choose.  Otherwise try
/// every ` : ` boundary; keep those whose type side is well-formed and whose
/// expression side appears in the source at the entry's line.  One fit →
/// `.unique`; several → `.ambiguous` (leftmost fit kept as the best guess);
/// none → `.unmatched` (leftmost well-formed type split).
fn splitBySource(source: []const u8, starts: []const u32, line: u32, body: []const u8) ?Split {
    if (line >= starts.len) return null;
    // A single ` : ` leaves no choice (this includes the empty expression of
    // an error-recovery node, `> : any`).
    if (std.mem.count(u8, body, " : ") == 1) {
        const idx = std.mem.indexOf(u8, body, " : ").?;
        const ty = std.mem.trim(u8, body[idx + 3 ..], " \r");
        if (ty.len == 0) return null;
        return .{ .expr = std.mem.trim(u8, body[0..idx], " "), .type_str = ty, .kind = .unique };
    }
    const ls: usize = starts[line];
    const le: usize = if (line + 1 < starts.len) starts[line + 1] - 1 else source.len;
    var n_fit: u32 = 0;
    var best: ?Split = null;
    var first_typeok: ?Split = null;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body, pos, " : ")) |idx| : (pos = idx + 1) {
        const expr = std.mem.trim(u8, body[0..idx], " ");
        const ty = std.mem.trim(u8, body[idx + 3 ..], " \r");
        if (expr.len == 0 or ty.len == 0) continue;
        if (!typeWellFormed(ty)) continue;
        if (first_typeok == null) first_typeok = .{ .expr = expr, .type_str = ty, .kind = .unmatched };
        if (!exprInLine(source, ls, le, expr)) continue;
        n_fit += 1;
        if (best == null) best = .{ .expr = expr, .type_str = ty, .kind = .unique };
    }
    if (best) |b| {
        var r = b;
        if (n_fit > 1) r.kind = .ambiguous;
        return r;
    }
    if (first_typeok) |f| return f;
    var r = splitEntry(body, null) orelse return null;
    r.kind = .unmatched;
    return r;
}

fn collectSection(arena: std.mem.Allocator, name: []const u8, body: []const []const u8, format: RefFormat, check: ?*SplitCheck) !Section {
    var src_lines = std.ArrayList([]const u8).empty;
    var entries = std.ArrayList(Entry).empty;
    // Entries whose split is resolved against the full source once it is known
    // (a multi-line expression continues on source lines that follow it).
    const Pending = struct { line: u32, body: []const u8, caret: ?Split };
    var pending = std.ArrayList(Pending).empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const line = body[i];
        if (line.len > 0 and line[0] == '>') {
            const entry_body = line[1..];
            if (isDecoration(entry_body)) continue;
            if (std.mem.indexOf(u8, entry_body, " : ") == null and
                std.mem.indexOf(u8, entry_body, " :") == null) continue;
            if (src_lines.items.len == 0) continue;
            const src_line: u32 = @intCast(src_lines.items.len - 1);
            switch (format) {
                .tsc => {
                    const deco: ?[]const u8 = blk: {
                        if (i + 1 < body.len and body[i + 1].len > 0 and body[i + 1][0] == '>') {
                            const nb = body[i + 1][1..];
                            if (isDecoration(nb)) break :blk nb;
                        }
                        break :blk null;
                    };
                    const se = splitEntry(entry_body, deco);
                    if (se) |s| {
                        try entries.append(arena, .{ .line = src_line, .expr = s.expr, .type_str = s.type_str, .split = s.kind });
                    }
                    if (check != null and deco != null) {
                        try pending.append(arena, .{ .line = src_line, .body = entry_body, .caret = se });
                    }
                },
                .tsgo => try pending.append(arena, .{ .line = src_line, .body = entry_body, .caret = null }),
            }
        } else {
            try src_lines.append(arena, line);
        }
    }
    const source = try std.mem.join(arena, "\n", src_lines.items);
    if (pending.items.len > 0) {
        const starts = try lineStarts(arena, source);
        for (pending.items) |p| {
            const r = splitBySource(source, starts, p.line, p.body);
            switch (format) {
                .tsgo => if (r) |s| {
                    if (split_debug and s.kind != .unique) std.debug.print("split {s} {s}:{d}\n  `{s}` : `{s}`\n", .{ @tagName(s.kind), name, p.line, s.expr, s.type_str });
                    try entries.append(arena, .{ .line = p.line, .expr = s.expr, .type_str = s.type_str, .split = s.kind });
                },
                .tsc => {
                    const ck = check.?;
                    const truth = p.caret orelse continue;
                    ck.total += 1;
                    const s = r orelse {
                        ck.none += 1;
                        continue;
                    };
                    const agree = std.mem.eql(u8, s.expr, truth.expr) and std.mem.eql(u8, s.type_str, truth.type_str);
                    if (!agree and split_debug) std.debug.print("split-check {s}:{d} {s}\n  caret: `{s}` : `{s}`\n  src:   `{s}` : `{s}`\n", .{ name, p.line, @tagName(s.kind), truth.expr, truth.type_str, s.expr, s.type_str });
                    switch (s.kind) {
                        .unique => if (agree) {
                            ck.unique_agree += 1;
                        } else {
                            ck.unique_disagree += 1;
                        },
                        .ambiguous => if (agree) {
                            ck.ambiguous_agree += 1;
                        } else {
                            ck.ambiguous_disagree += 1;
                        },
                        .unmatched, .caret => if (agree) {
                            ck.unmatched_agree += 1;
                        } else {
                            ck.unmatched_disagree += 1;
                        },
                    }
                },
            }
        }
    }
    return .{
        .name = name,
        .source = source,
        .entries = try entries.toOwnedSlice(arena),
    };
}

fn parseSections(arena: std.mem.Allocator, content: []const u8, format: RefFormat, check: ?*SplitCheck) ![]Section {
    var lines = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| try lines.append(arena, std.mem.trimEnd(u8, l, "\r"));
    if (lines.items.len < 3) return &.{};
    if (!std.mem.startsWith(u8, lines.items[0], "//// [")) return &.{};

    var sections = std.ArrayList(Section).empty;
    var i: usize = 1;
    while (i < lines.items.len) {
        if (!isSectionHeader(lines.items[i])) {
            i += 1;
            continue;
        }
        const name = lines.items[i][4 .. lines.items[i].len - 4];
        i += 1;
        const start = i;
        while (i < lines.items.len and !isSectionHeader(lines.items[i])) : (i += 1) {}
        try sections.append(arena, try collectSection(arena, name, lines.items[start..i], format, check));
    }
    return sections.toOwnedSlice(arena);
}

// ── type-string normalization ──────────────────────────────────────────────

fn isPrimitiveType(s: []const u8) bool {
    var it = std.mem.splitSequence(u8, s, " | ");
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " ");
        if (!isPrimitiveAtom(p)) return false;
    }
    return true;
}

fn isPrimitiveAtom(p: []const u8) bool {
    const kws = [_][]const u8{
        "string", "number",  "boolean", "void",   "undefined",
        "null",   "never",   "any",     "unknown", "bigint",
        "object", "symbol",  "true",    "false",
    };
    for (kws) |k| if (std.mem.eql(u8, p, k)) return true;
    if (p.len == 0) return false;
    if (p[0] == '"' and p[p.len - 1] == '"') return true;
    return isNumericLiteralStr(p);
}

// Sort the members of a simple union or intersection (fix #5).
// Skips sorting if the type contains structural characters that would make
// naive splitting ambiguous (e.g. `{ x: A | B }` must not be split on " | ").
fn sortMembers(arena: std.mem.Allocator, s: []const u8, sep: []const u8) !?[]const u8 {
    for (s) |c| switch (c) {
        '{', '}', '(', ')', '<', '>', '[', ']', '=' => return null,
        else => {},
    };
    var parts = std.ArrayList([]const u8).empty;
    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |p| try parts.append(arena, std.mem.trim(u8, p, " "));
    if (parts.items.len <= 1) return null; // nothing to sort
    std.mem.sort([]const u8, parts.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return try std.mem.join(arena, sep, parts.items);
}

fn normalizeType(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, s, " \r");

    // Sort union members for order-independent comparison.
    if (std.mem.indexOf(u8, trimmed, " | ") != null) {
        if (try sortMembers(arena, trimmed, " | ")) |sorted| return sorted;
    }
    // Sort intersection members similarly.
    if (std.mem.indexOf(u8, trimmed, " & ") != null) {
        if (try sortMembers(arena, trimmed, " & ")) |sorted| return sorted;
    }
    // Handle `(A | B)SUFFIX` patterns like `(string | number)[]` or `(A | B)[][]`.
    // sortMembers above bails on `(`, so do it here with bracket-aware handling.
    if (std.mem.startsWith(u8, trimmed, "(")) {
        // Find matching close paren — must be a single balanced pair starting at 0.
        var depth: usize = 0;
        var close: ?usize = null;
        for (trimmed, 0..) |c, i| {
            if (c == '(') depth += 1
            else if (c == ')') {
                depth -= 1;
                if (depth == 0) { close = i; break; }
            }
        }
        if (close) |ci| {
            const inner = trimmed[1..ci];
            const suffix = trimmed[ci + 1 ..];
            // Only handle simple suffixes: [], [][], etc. (no further unions).
            var suffix_ok = true;
            for (suffix) |c| if (c != '[' and c != ']') { suffix_ok = false; break; };
            if (suffix_ok and std.mem.indexOf(u8, inner, " | ") != null) {
                if (try sortMembers(arena, inner, " | ")) |sorted_inner| {
                    return try std.fmt.allocPrint(arena, "({s}){s}", .{ sorted_inner, suffix });
                }
            }
        }
    }
    // Handle `Name<A | B>` patterns like `Promise<number | boolean>`.
    if (std.mem.indexOf(u8, trimmed, "<") != null) {
        const lt = std.mem.indexOf(u8, trimmed, "<").?;
        if (std.mem.endsWith(u8, trimmed, ">")) {
            const inner = trimmed[lt + 1 .. trimmed.len - 1];
            // Only sort if inner has no nested angles (keep it simple/safe).
            if (std.mem.indexOf(u8, inner, "<") == null and
                std.mem.indexOf(u8, inner, " | ") != null)
            {
                if (try sortMembers(arena, inner, " | ")) |sorted_inner| {
                    return try std.fmt.allocPrint(arena, "{s}<{s}>", .{ trimmed[0..lt], sorted_inner });
                }
            }
        }
    }
    return trimmed;
}

// ── exact node source span ──────────────────────────────────────────────────

fn leftmostStart(a: *const Ast, node: NodeIndex) u32 {
    if (node == .none) return std.math.maxInt(u32);
    const mtok = a.nodeMainToken(node);
    // JSX elements anchor on the tag-name token (`div` in `<div />`), but tsc
    // reports the expression text starting at the `<`.  Extend left to it so the
    // node text matches the baseline (`<div />`, not `div />`).
    switch (a.nodeTag(node)) {
        // jsx_element/jsx_self_closing anchor on the tag-name token; jsx_fragment
        // anchors on the first `>` of `<>`.  In both cases the `<` is one token left.
        .jsx_element, .jsx_self_closing, .jsx_fragment => {
            if (mtok > 0) return a.tokenStart(mtok - 1);
        },
        else => {},
    }
    const own = a.tokenStart(mtok);
    const recurse = switch (a.nodeTag(node)) {
        .add, .subtract, .multiply, .divide, .modulo, .exponentiate,
        .equal, .not_equal, .strict_equal, .strict_not_equal,
        .less_than, .greater_than, .less_equal, .greater_equal,
        .instanceof_expr, .in_expr,
        .bitwise_and, .bitwise_or, .bitwise_xor,
        .shift_left, .shift_right, .unsigned_shift_right,
        .logical_and, .logical_or, .nullish_coalesce,
        .assign, .add_assign, .sub_assign, .mul_assign, .div_assign,
        .mod_assign, .exp_assign, .and_assign, .or_assign, .xor_assign,
        .shl_assign, .shr_assign, .ushr_assign,
        .logical_and_assign, .logical_or_assign, .nullish_assign,
        .call_expr, .optional_call_expr, .new_expr,
        .member_expr, .computed_member_expr,
        .optional_member_expr, .optional_computed_member_expr,
        .conditional, .tagged_template,
        .postfix_inc, .postfix_dec,
        .ts_non_null_expr, .ts_as_expr, .ts_satisfies_expr,
        .ts_instantiation_expr,
        => true,
        else => false,
    };
    var start = own;
    if (recurse) {
        const child = a.nodeData(node).lhs;
        if (child != .none and child.toInt() < node.toInt()) {
            const cs = leftmostStart(a, child);
            if (cs < start) start = cs;
        }
    }
    // Statement-level sequence_expr: `a, b, c` stores children in extra_data (SubRange),
    // and uses the first comma as main_token.  The leftmost position is the first child,
    // not the comma itself.  Look up the first child via extra_data.
    if (a.nodeTag(node) == .sequence_expr and
        a.tokens.items(.tag)[mtok] == .comma)
    {
        const d = a.nodeData(node);
        const range_start = @intFromEnum(d.lhs);
        if (range_start < a.extra_data.len) {
            const first_child: NodeIndex = @enumFromInt(a.extra_data[range_start]);
            if (first_child != .none and first_child.toInt() < node.toInt()) {
                const cs = leftmostStart(a, first_child);
                if (cs < start) start = cs;
            }
        }
    }
    return start;
}

const Span = struct { start: u32, end: u32 };

fn nodeSpanFull(a: *const Ast, node: NodeIndex) Span {
    const start = leftmostStart(a, node);
    const i = node.toInt();
    var end: u32 = a.nodeSpan(node).end;
    if (i < a.node_end_toks.len) {
        const et = a.node_end_toks[i];
        end = a.tokenStart(et) + a.tokens.items(.len)[et];
    }
    return .{ .start = @min(start, end), .end = end };
}

// ── per-section evaluation ────────────────────────────────────────────────────

const Status = enum { ok, errored };

const SecResult = struct {
    depth_limit_hits: u64 = 0,
    status: Status = .ok,
    // All-types (primary metric)
    seen: u32 = 0,
    comparable: u32 = 0,
    ambiguous: u32 = 0,
    match: u32 = 0,
    wrong: u32 = 0,
    gap: u32 = 0,
    // Primitive sub-metric
    prim_seen: u32 = 0,
    prim_match: u32 = 0,
    prim_wrong: u32 = 0,
    prim_gap: u32 = 0,
    prim_nonode: u32 = 0,
    prim_ambiguous: u32 = 0,
    split_ambiguous: u32 = 0,
    split_unmatched: u32 = 0,
    split_ambiguous_match: u32 = 0,
    split_unmatched_match: u32 = 0,
};

fn isGapType(s: []const u8) bool {
    return std.mem.eql(u8, s, "error") or
        std.mem.eql(u8, s, "unknown") or
        std.mem.eql(u8, s, "any");
}

const AMBIG = "\x00AMBIG";

fn lineStarts(arena: std.mem.Allocator, src: []const u8) ![]u32 {
    var starts = std.ArrayList(u32).empty;
    try starts.append(arena, 0);
    for (src, 0..) |c, idx| {
        if (c == '\n') try starts.append(arena, @intCast(idx + 1));
    }
    return starts.toOwnedSlice(arena);
}

fn lineOf(starts: []const u32, offset: u32) u32 {
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (starts[mid] <= offset) lo = mid + 1 else hi = mid;
    }
    return @intCast(lo - 1);
}

// ── Cross-module resolver (#27) ──────────────────────────────────────────────
// Implements `ez.ModuleResolver` over a test's section sources: an isolated
// module's `import { X } from "./other"` resolves to `other`'s real exported
// type by parsing+checking the target section once (cached, cycle-guarded) and
// cloning the export's type into the importing module's store.  No-op in
// concatenation mode (imported names are already in scope, so the checker never
// calls the resolver).

const CheckedModule = struct {
    ast: Ast,
    sem: parser.semantic.SemanticResult,
    checker: Checker,
};

const ModuleCtx = struct {
    arena: std.mem.Allocator,
    sections: []const Section,
    module_files: []const ez.ModuleFile,
    package_jsons: []const ez.PackageJsonFile,
    base_opts: ez.CheckerOpts,
    cache: std.StringHashMapUnmanaged(?*CheckedModule) = .empty,
    in_progress: std.StringHashMapUnmanaged(void) = .empty,

    fn moduleResolver(self: *ModuleCtx) ez.ModuleResolver {
        return .{ .ctx = self, .resolve_fn = resolveExportType, .module_source_fn = resolveModuleSrc };
    }

    fn sectionByName(self: *ModuleCtx, name: []const u8) ?*const Section {
        for (self.sections) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    fn getOrCheck(self: *ModuleCtx, sec: *const Section) ?*CheckedModule {
        if (self.cache.get(sec.name)) |entry| return entry;
        if (self.in_progress.contains(sec.name)) return null; // import cycle
        self.in_progress.put(self.arena, sec.name, {}) catch return null;
        const cm = self.checkSection(sec);
        _ = self.in_progress.remove(sec.name);
        self.cache.put(self.arena, sec.name, cm) catch {};
        return cm;
    }

    fn checkSection(self: *ModuleCtx, sec: *const Section) ?*CheckedModule {
        const lang = Language.fromExtension(sec.name) orelse return null;
        if (sec.source.len > MAX_SECTION_SRC) return null;
        const cm = self.arena.create(CheckedModule) catch return null;
        var lex = parser.Lexer.tokenizeWithLanguage(self.arena, sec.source, lang) catch return null;
        cm.ast = parser.Parser.parseWithLanguage(self.arena, sec.source, lex.tokens.slice(), lang, true) catch return null;
        cm.sem = parser.semantic.SemanticAnalyzer.analyzeWithOptions(
            self.arena,
            &cm.ast,
            .{ .is_module = true, .build_parents = true },
        ) catch return null;
        var opts = self.base_opts;
        opts.is_js_file = (lang == .js or lang == .jsx);
        opts.module_files = self.module_files;
        opts.package_jsons = self.package_jsons;
        cm.checker = Checker.init(self.arena, &cm.ast, &cm.sem, opts) catch return null;
        cm.checker.file_path = sec.name;
        cm.checker.module_resolver = self.moduleResolver();
        return cm;
    }
};

fn resolveModuleSrc(ctx_ptr: *anyopaque, from_dir: []const u8, spec: []const u8) ?[]const u8 {
    const self: *ModuleCtx = @ptrCast(@alignCast(ctx_ptr));
    var fp_buf: [1024]u8 = undefined;
    const from_path = std.fmt.bufPrint(&fp_buf, "{s}/_", .{from_dir}) catch return null;
    const mf = ez.resolveRelativeSpec(from_path, spec, self.module_files) orelse return null;
    const sec = self.sectionByName(mf.name) orelse return null;
    return sec.source;
}

fn resolveExportType(
    ctx_ptr: *anyopaque,
    from_dir: []const u8,
    spec: []const u8,
    export_name: []const u8,
    local_store: *ez.types.TypeStore,
    gpa: std.mem.Allocator,
) ?ez.types.TypeId {
    _ = gpa;
    const self: *ModuleCtx = @ptrCast(@alignCast(ctx_ptr));
    // Synthesize an importer path whose dirname is `from_dir`, so the relative
    // resolver computes the target relative to the importing module.
    var fp_buf: [1024]u8 = undefined;
    const from_path = std.fmt.bufPrint(&fp_buf, "{s}/_", .{from_dir}) catch return null;
    const mf = ez.resolveRelativeSpec(from_path, spec, self.module_files) orelse return null;
    const sec = self.sectionByName(mf.name) orelse return null;
    const cm = self.getOrCheck(sec) orelse return null;
    const ty = cm.checker.exportedTypeOf(export_name) orelse return null;
    return local_store.cloneTypeInto(&cm.checker.store, ty, 0) catch null;
}

fn evalSection(arena: std.mem.Allocator, sec: Section, lang: Language, opts: CompilerOpts, coll: *Collector, module_names: []const []const u8) SecResult {
    return evalSectionFull(arena, sec, lang, opts, coll, module_names, null, "");
}

fn evalSectionFull(
    arena: std.mem.Allocator,
    sec: Section,
    lang: Language,
    opts: CompilerOpts,
    coll: *Collector,
    module_names: []const []const u8,
    module_ctx: ?*ModuleCtx,
    file_path: []const u8,
) SecResult {
    var copts = opts.toCheckerOpts();
    copts.available_modules = module_names;
    copts.module_files = sec.module_files;
    // package.json comes from the source case file (CompilerOpts), since the
    // .types baseline omits it.
    copts.package_jsons = opts.package_jsons;
    return evalSectionInner(arena, sec, lang, copts, coll, module_ctx, file_path) catch SecResult{ .status = .errored };
}

fn evalSectionInner(arena: std.mem.Allocator, sec: Section, lang: Language, checker_opts: ez.CheckerOpts, coll: *Collector, module_ctx: ?*ModuleCtx, file_path: []const u8) !SecResult {
    var res = SecResult{ .status = .ok };
    if (sec.entries.len == 0) return res;
    const source = sec.source;

    var lex = try parser.Lexer.tokenizeWithLanguage(arena, source, lang);
    var ast_result = try parser.Parser.parseWithLanguage(arena, source, lex.tokens.slice(), lang, true);
    var sem = try parser.semantic.SemanticAnalyzer.analyzeWithOptions(
        arena,
        &ast_result,
        .{ .is_module = true, .build_parents = true },
    );
    var opts_for_lang = checker_opts;
    opts_for_lang.is_js_file = (lang == .js or lang == .jsx);
    var checker = try Checker.init(arena, &ast_result, &sem, opts_for_lang);
    if (module_ctx) |mc| {
        checker.module_resolver = mc.moduleResolver();
        checker.file_path = file_path;
    }

    const starts = try lineStarts(arena, source);

    const Key = struct { line: u32, text: []const u8 };
    const Ctx = struct {
        pub fn hash(_: @This(), k: Key) u64 {
            var h = std.hash.Wyhash.init(k.line);
            h.update(k.text);
            return h.final();
        }
        pub fn eql(_: @This(), a: Key, b: Key) bool {
            return a.line == b.line and std.mem.eql(u8, a.text, b.text);
        }
    };
    // Occurrence-aware anchoring.  An identifier can appear several times on a
    // line with *different* types (e.g. evolving-any: `a = (a << 3)` has the
    // write-target `a : any` and read `a : number`).  Collapsing all
    // occurrences of a `(line, text)` to one value mis-scores these — the
    // non-gap read type would override the gap-typed target, so the target
    // entry (`any`) would mismatch.  Instead we record every ez occurrence in
    // source order and pair the k-th baseline entry with the k-th ez node.
    const Occ = struct { pos: u32, ty: []const u8 };
    var map = std.HashMap(Key, std.ArrayListUnmanaged(Occ), Ctx, 80).init(arena);

    const total_nodes: u32 = @intCast(ast_result.nodes.len);
    var n: u32 = 0;
    while (n < total_nodes) : (n += 1) {
        const ni: NodeIndex = @enumFromInt(n);
        const span = nodeSpanFull(&ast_result, ni);
        if (span.end <= span.start or span.end > source.len) continue;
        const raw_text = source[span.start..span.end];
        if (raw_text.len == 0) continue;
        // tsc's .types baseline writes a multi-line expression on one line by
        // deleting newlines (other whitespace preserved): the source arrow
        // `() => {\n        a;\n    }` becomes `() => {        a;    }`.  Mirror
        // that: for a multi-line node strip the newlines and anchor at its first
        // line, so multi-line arrows/functions/calls match instead of no-node.
        const text = if (std.mem.indexOfScalar(u8, raw_text, '\n') != null) blk: {
            const buf = arena.alloc(u8, raw_text.len) catch continue;
            var w: usize = 0;
            for (raw_text) |ch| {
                if (ch == '\n' or ch == '\r') continue;
                buf[w] = ch;
                w += 1;
            }
            break :blk buf[0..w];
        } else raw_text;
        const line = lineOf(starts, span.start);
        const ty = checker.typeOf(ni);
        // Render as seen from this expression node (tsc's enclosingDeclaration),
        // so named types qualify relative to where they're printed.
        const tystr = checker.typeToStringAt(ty, ni) catch continue;
        const key = Key{ .line = line, .text = text };
        const gop = try map.getOrPut(key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        // Dedup exact (pos, type) repeats (the same node can be visited via
        // multiple AST slots); keep distinct positions.
        var dup = false;
        for (gop.value_ptr.items) |o| {
            if (o.pos == span.start) {
                dup = true;
                break;
            }
        }
        if (!dup) try gop.value_ptr.append(arena, .{ .pos = span.start, .ty = tystr });

        // Annotated declaration names: for `var num: number` / `f(a: string)`
        // the identifier node's full subtree includes the annotation, so the
        // span text is "num: number" — but tsc's baseline anchors the bare
        // name "num".  Also record the main-token text at the token's span so
        // the name anchors.
        if (ast_result.nodeTag(ni) == .identifier) {
            const mt = ast_result.nodeMainToken(ni);
            const tok_start = ast_result.tokenStart(mt);
            const tok_len = ast_result.tokens.items(.len)[mt];
            if (tok_start >= span.start and tok_start + tok_len <= source.len) {
                const tok_text = source[tok_start .. tok_start + tok_len];
                if (tok_text.len > 0 and !std.mem.eql(u8, tok_text, text)) {
                    const tkey = Key{ .line = lineOf(starts, tok_start), .text = tok_text };
                    const tgop = try map.getOrPut(tkey);
                    if (!tgop.found_existing) tgop.value_ptr.* = .empty;
                    var tdup = false;
                    for (tgop.value_ptr.items) |o| {
                        if (o.pos == tok_start) {
                            tdup = true;
                            break;
                        }
                    }
                    if (!tdup) try tgop.value_ptr.append(arena, .{ .pos = tok_start, .ty = tystr });
                }
            }
        }

        // ts_enum_decl: the enum name lives in extra_data as a token, not as a
        // separate identifier node.  tsc anchors `>E : E` on the name token, so
        // record it separately (the full-decl text never matches the baseline entry).
        if (ast_result.nodeTag(ni) == .ts_enum_decl) {
            const ed_data = ast_result.nodeData(ni);
            if (ed_data.lhs != .none) {
                const ged = ast_result.extraData(ast.EnumData, @intFromEnum(ed_data.lhs));
                const name_tok = ged.name;
                const name_start = ast_result.tokenStart(name_tok);
                const name_tok_len = ast_result.tokens.items(.len)[name_tok];
                if (name_start + name_tok_len <= source.len) {
                    const name_text = source[name_start .. name_start + name_tok_len];
                    if (name_text.len > 0) {
                        const ekey = Key{ .line = lineOf(starts, name_start), .text = name_text };
                        const egop = try map.getOrPut(ekey);
                        if (!egop.found_existing) egop.value_ptr.* = .empty;
                        var edup = false;
                        for (egop.value_ptr.items) |o| {
                            if (o.pos == name_start) { edup = true; break; }
                        }
                        if (!edup) try egop.value_ptr.append(arena, .{ .pos = name_start, .ty = tystr });
                    }
                }
            }
        }

        // Computed member names: a `[Symbol.iterator]() {}` method or
        // `[k]: v` property is typed at the whole member, but tsc anchors the
        // type on the bracketed name `[Symbol.iterator]`.  The node's main_token
        // is the `[`; scan to the matching `]` and record the member type there.
        switch (ast_result.nodeTag(ni)) {
            .computed_method_def, .computed_property_def, .computed_property => {
                const mt = ast_result.nodeMainToken(ni);
                const tags = ast_result.tokens.items(.tag);
                if (mt < tags.len and tags[mt] == .l_bracket) {
                    var depth: u32 = 0;
                    var t: u32 = mt;
                    const close: ?u32 = while (t < tags.len) : (t += 1) {
                        if (tags[t] == .l_bracket) depth += 1;
                        if (tags[t] == .r_bracket) {
                            depth -= 1;
                            if (depth == 0) break t;
                        }
                    } else null;
                    if (close) |rb| {
                        const ns = ast_result.tokenStart(mt);
                        const ne = ast_result.tokenStart(rb) + ast_result.tokens.items(.len)[rb];
                        if (ne <= source.len and ne > ns and
                            std.mem.indexOfScalar(u8, source[ns..ne], '\n') == null)
                        {
                            const ckey = Key{ .line = lineOf(starts, ns), .text = source[ns..ne] };
                            const cgop = try map.getOrPut(ckey);
                            if (!cgop.found_existing) cgop.value_ptr.* = .empty;
                            var cdup = false;
                            for (cgop.value_ptr.items) |o| {
                                if (o.pos == ns) { cdup = true; break; }
                            }
                            if (!cdup) try cgop.value_ptr.append(arena, .{ .pos = ns, .ty = tystr });
                        }
                    }
                }
            },
            else => {},
        }
    }
    // Sort each occurrence list by source position.
    {
        var vit = map.valueIterator();
        while (vit.next()) |list| {
            std.sort.pdq(Occ, list.items, {}, struct {
                fn lt(_: void, x: Occ, y: Occ) bool {
                    return x.pos < y.pos;
                }
            }.lt);
        }
    }
    // Per-(line,text) consumption index: the i-th entry pairs with the i-th occ.
    var consumed = std.HashMap(Key, usize, Ctx, 80).init(arena);

    var keybuf: [128]u8 = undefined;
    for (sec.entries) |e| {
        res.seen += 1;
        switch (e.split) {
            .ambiguous => res.split_ambiguous += 1,
            .unmatched => res.split_unmatched += 1,
            else => {},
        }
        const want = try normalizeType(arena, e.type_str);
        const is_prim = isPrimitiveType(want);
        if (is_prim) res.prim_seen += 1;

        const ekey = Key{ .line = e.line, .text = e.expr };
        const ci = consumed.get(ekey) orelse 0;
        try consumed.put(ekey, ci + 1);
        const got_raw: ?[]const u8 = blk: {
            const list = map.get(ekey) orelse break :blk null;
            if (ci < list.items.len) break :blk list.items[ci].ty;
            // More baseline entries than ez occurrences: fall back to the last
            // occurrence's type (handles ez under-emitting duplicate nodes).
            if (list.items.len > 0) break :blk list.items[list.items.len - 1].ty;
            break :blk null;
        };
        const is_ambig = got_raw != null and std.mem.eql(u8, got_raw.?, AMBIG);
        if (got_raw == null or is_ambig) {
            // fix #4: track ambiguous anchors separately from no-node.
            if (is_ambig) {
                res.ambiguous += 1;
                if (is_prim) res.prim_ambiguous += 1;
            }
            if (is_prim and !is_ambig) {
                res.prim_nonode += 1;
                coll.record(coll.nonode, typeCategory(want), sec.name, e.expr, want, "<no node>");
            } else if (is_prim and is_ambig) {
                coll.record(coll.nonode, typeCategory(want), sec.name, e.expr, want, "<ambiguous>");
            }
            if (coll.snap) |sw| {
                const got_s: []const u8 = if (is_ambig) "<ambiguous>" else "<no-node>";
                const out_s: []const u8 = if (is_ambig) "ambiguous" else "no-node";
                sw.writeRow(coll.current_file, sec.name, e.line, e.expr, want, got_s, out_s);
            }
            continue;
        }
        res.comparable += 1;
        const got_norm = try normalizeType(arena, got_raw.?);
        if (std.mem.eql(u8, got_norm, want)) {
            // Correct.
            res.match += 1;
            if (is_prim) res.prim_match += 1;
            switch (e.split) {
                .ambiguous => res.split_ambiguous_match += 1,
                .unmatched => res.split_unmatched_match += 1,
                else => {},
            }
            if (coll.snap) |sw| sw.writeRow(coll.current_file, sec.name, e.line, e.expr, want, got_norm, "correct");
        } else if (isGapType(got_norm)) {
            // ez returned a gap type where tsc has a concrete type.
            res.gap += 1;
            if (is_prim) res.prim_gap += 1;
            coll.record(coll.gap, typeCategory(want), sec.name, e.expr, want, got_norm);
            if (coll.snap) |sw| sw.writeRow(coll.current_file, sec.name, e.line, e.expr, want, got_norm, "gap");
        } else {
            // ez returned a different concrete type — a real divergence.
            res.wrong += 1;
            if (is_prim) res.prim_wrong += 1;
            const label = std.fmt.bufPrint(&keybuf, "{s} → {s}", .{ typeCategory(want), typeCategory(got_norm) }) catch typeCategory(want);
            coll.record(coll.wrong, label, sec.name, e.expr, want, got_norm);
            if (coll.snap) |sw| sw.writeRow(coll.current_file, sec.name, e.line, e.expr, want, got_norm, "wrong");
        }
    }
    res.depth_limit_hits = checker.depthLimitStatus().hits;
    return res;
}

// ════════════════════════════════════════════════════════════════════════════
//  Reporting
// ════════════════════════════════════════════════════════════════════════════

fn printPatterns(title: []const u8, pats: []const Pattern, total: u64) void {
    std.debug.print("\n {s}\n", .{title});
    if (pats.len == 0) {
        std.debug.print("   (none)\n", .{});
        return;
    }
    var shown: usize = 0;
    for (pats) |p| {
        if (shown >= TOP_N) break;
        shown += 1;
        std.debug.print("   {d:>7} {d:>4.1}%  {s}\n", .{ p.count, pct(p.count, total), p.label });
        std.debug.print("            e.g. {s}:  `{s}`  want `{s}`  got `{s}`\n", .{ p.ex_file, ellipsis(p.ex_expr, 48), ellipsis(p.ex_want, 40), ellipsis(p.ex_got, 40) });
    }
    if (pats.len > shown) std.debug.print("   … {d} more categories\n", .{pats.len - shown});
}

fn ellipsis(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    return s[0..max];
}

pub fn printReport(res: Result) void {
    const s = res.stats;
    const all_nonode = s.seen - s.comparable - s.ambiguous;
    const all_denom = s.seen; // honest: includes no-node and ambiguous in denominator
    std.debug.print("\n", .{});
    std.debug.print("══════════════════════════════════════════════════════════════\n", .{});
    std.debug.print(" ez-checker × TypeScript corpus oracle\n", .{});
    std.debug.print("══════════════════════════════════════════════════════════════\n", .{});
    std.debug.print(" reference            : {s}\n", .{res.ref.name});
    std.debug.print(" metric               : normalised exact match (union members sorted on both sides)\n", .{});
    std.debug.print(" files                : {d}\n", .{s.files_seen});
    std.debug.print(" sections             : {d} total\n", .{s.sections_seen});
    std.debug.print("   ├─ evaluated       : {d}\n", .{s.sections_eval});
    std.debug.print("   ├─ strict opts     : {d}  (options ez-checker doesn't model yet)\n", .{s.sections_strict});
    std.debug.print("   ├─ non-code skip   : {d}  (.json / no extension)\n", .{s.sections_noncode});
    std.debug.print("   ├─ too-large skip  : {d}  (reconstructed source > 512 KiB)\n", .{s.sections_large});
    std.debug.print("   └─ pipeline errors : {d}\n", .{s.sections_errored});
    std.debug.print(" checker stack hits   : {d}\n", .{s.depth_limit_hits});
    std.debug.print("──────────────────────────────────────────────────────────────\n", .{});
    std.debug.print(" ALL-TYPES conformance (primary metric)\n", .{});
    std.debug.print("   baseline expressions : {d}\n", .{s.seen});
    std.debug.print("   ├─ correct          : {d:>7}  ({d:.1}%)  ← conformance\n", .{ s.match, pct(s.match, all_denom) });
    std.debug.print("   ├─ wrong concrete   : {d:>7}  (ez disagrees — divergence / bug)\n", .{s.wrong});
    std.debug.print("   ├─ coverage gap     : {d:>7}  (ez = error/unknown/any — unmodeled)\n", .{s.gap});
    std.debug.print("   ├─ no ez node       : {d:>7}  (no comparable node — anchoring gap)\n", .{all_nonode});
    std.debug.print("   └─ ambiguous anchor : {d:>7}  (conflicting ez nodes — excluded)\n", .{s.ambiguous});
    if (res.ref.format == .tsgo) {
        // tsgo baselines have no underline: report how many rows were split on
        // a best guess, and the rate with them removed from both sides.
        const ua_seen = s.seen - s.split_ambiguous - s.split_unmatched;
        const ua_match = s.match - s.split_ambiguous_match - s.split_unmatched_match;
        std.debug.print("   expr/type split (no underline in tsgo baselines):\n", .{});
        std.debug.print("   ├─ ambiguous split  : {d:>7}  (several splits fit — leftmost scored; {d} correct)\n", .{ s.split_ambiguous, s.split_ambiguous_match });
        std.debug.print("   ├─ unmatched split  : {d:>7}  (expr not found in source — best guess; {d} correct)\n", .{ s.split_unmatched, s.split_unmatched_match });
        std.debug.print("   └─ confirmed splits : {d:>7}/{d:<7} ({d:.1}%)  (rate without the two rows above)\n", .{ ua_match, ua_seen, pct(ua_match, ua_seen) });
    }
    std.debug.print("──────────────────────────────────────────────────────────────\n", .{});
    std.debug.print(" PRIMITIVE sub-metric  (string/number/boolean/literal/union-of-above)\n", .{});
    std.debug.print("   ├─ correct         : {d:>7}/{d:<7}  ({d:.1}%)\n", .{ s.prim_match, s.prim_seen, pct(s.prim_match, s.prim_seen) });
    std.debug.print("   ├─ wrong concrete  : {d:>7}\n", .{s.prim_wrong});
    std.debug.print("   ├─ coverage gap    : {d:>7}\n", .{s.prim_gap});
    std.debug.print("   ├─ no ez node      : {d:>7}\n", .{s.prim_nonode});
    std.debug.print("   └─ ambiguous       : {d:>7}\n", .{s.prim_ambiguous});

    if (res.ref.format == .tsc and s.split_check.total > 0) {
        // The tsgo splitter, re-run on tsc rows where the underline gives the
        // true boundary.
        const c = s.split_check;
        std.debug.print("──────────────────────────────────────────────────────────────\n", .{});
        std.debug.print(" tsgo splitter self-check (vs tsc underline, {d} rows):\n", .{c.total});
        std.debug.print("   ├─ unique    : {d:>7} agree  {d:>5} disagree\n", .{ c.unique_agree, c.unique_disagree });
        std.debug.print("   ├─ ambiguous : {d:>7} agree  {d:>5} disagree\n", .{ c.ambiguous_agree, c.ambiguous_disagree });
        std.debug.print("   ├─ unmatched : {d:>7} agree  {d:>5} disagree\n", .{ c.unmatched_agree, c.unmatched_disagree });
        std.debug.print("   └─ no split  : {d:>7}\n", .{c.none});
    }

    // Per-language conformance (primitive sub-metric).
    std.debug.print("──────────────────────────────────────────────────────────────\n", .{});
    std.debug.print(" primitive conformance by language:\n", .{});
    for (0..LANG_N) |li| {
        const seen = s.prim_seen_lang[li];
        if (seen == 0) continue;
        std.debug.print("   {s:<6}: {d:>7}/{d:<7}  ({d:.1}%)\n", .{ LANG_NAMES[li], s.prim_match_lang[li], seen, pct(s.prim_match_lang[li], seen) });
    }

    // Failure breakdowns — cover ALL types now (fix #1).
    std.debug.print("──────────────────────────────────────────────────────────────\n", .{});
    printPatterns("wrong concrete — tsc category → ez category:", res.wrong, s.wrong);
    printPatterns("coverage gap — tsc category ez returns error/unknown/any for:", res.gap, s.gap);
    printPatterns("no ez node — tsc category with no comparable ez node:", res.nonode, all_nonode);
    std.debug.print("══════════════════════════════════════════════════════════════\n", .{});
}

// ════════════════════════════════════════════════════════════════════════════
//  Executable entry point — `zig build run-oracle`
// ════════════════════════════════════════════════════════════════════════════

fn getEnv(name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
            if (std.mem.eql(u8, s[0..eq], name)) return s[eq + 1 ..];
        }
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    var save_baseline  = false;
    var refresh_baseline_snapshot = false;
    var snapshot_path: ?[]const u8 = null;
    var diff_before:   ?[]const u8 = null;
    var diff_after:    ?[]const u8 = null;
    var dump_filter:   ?[]const u8 = null;
    // New flags
    var filter_override: ?[]const u8 = null; // --filter pattern (overrides ORACLE_FILTER)
    var trace_expr:      ?[]const u8 = null; // --trace expr_text
    var diff_cat_before: ?[]const u8 = null; // --cat before after
    var diff_cat_after:  ?[]const u8 = null;
    var diff_got_filter: ?[]const u8 = null; // --got-contains str
    var do_diff_cat      = false;
    var do_trace         = false;
    var ref_name:        ?[]const u8 = null; // --ref tsgo|tsc (overrides ORACLE_REF)
    var ref_diff_a:      ?[]const u8 = null; // --ref-diff tsc.tsv tsgo.tsv
    var ref_diff_b:      ?[]const u8 = null;
    var print_ref_sha    = false;            // --reference-sha256

    var positionals = std.ArrayList([]const u8).empty;

    const args = init.minimal.args.vector;
    var ai: usize = 0;
    while (ai < args.len) : (ai += 1) {
        const a = std.mem.span(args[ai]);
        if (std.mem.eql(u8, a, "--save-baseline")) {
            save_baseline = true;
        } else if (std.mem.eql(u8, a, "--refresh-baseline-snapshot")) {
            refresh_baseline_snapshot = true;
        } else if (std.mem.eql(u8, a, "--snapshot")) {
            // --snapshot [path]: path is optional; skip if next arg is a flag.
            if (ai + 1 < args.len) {
                const nxt = std.mem.span(args[ai + 1]);
                if (!std.mem.startsWith(u8, nxt, "--")) {
                    ai += 1;
                    snapshot_path = nxt;
                }
            }
        } else if (std.mem.eql(u8, a, "--filter-snap")) {
            // --filter-snap pattern path — filtered snapshot in one step
            ai += 1; if (ai < args.len) filter_override = std.mem.span(args[ai]);
            ai += 1; if (ai < args.len) snapshot_path   = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--diff")) {
            ai += 1; if (ai < args.len) diff_before = std.mem.span(args[ai]);
            ai += 1; if (ai < args.len) diff_after  = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--diff-cat")) {
            // --diff-cat before after [--cat b a] [--got str]
            do_diff_cat = true;
            ai += 1; if (ai < args.len) diff_before = std.mem.span(args[ai]);
            ai += 1; if (ai < args.len) diff_after  = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--cat")) {
            ai += 1; if (ai < args.len) diff_cat_before = std.mem.span(args[ai]);
            ai += 1; if (ai < args.len) diff_cat_after  = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--got-contains")) {
            ai += 1; if (ai < args.len) diff_got_filter = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--dump")) {
            ai += 1; if (ai < args.len) dump_filter = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--ref")) {
            ai += 1; if (ai < args.len) ref_name = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--ref-diff")) {
            ai += 1; if (ai < args.len) ref_diff_a = std.mem.span(args[ai]);
            ai += 1; if (ai < args.len) ref_diff_b = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--reference-sha256")) {
            print_ref_sha = true;
        } else if (std.mem.eql(u8, a, "--filter")) {
            ai += 1; if (ai < args.len) filter_override = std.mem.span(args[ai]);
        } else if (std.mem.eql(u8, a, "--trace")) {
            do_trace = true;
            // Optionally consume next non-flag arg as expr pattern
            if (ai + 1 < args.len) {
                const nxt = std.mem.span(args[ai + 1]);
                if (!std.mem.startsWith(u8, nxt, "--")) {
                    ai += 1;
                    trace_expr = nxt;
                }
            }
        } else if (!std.mem.startsWith(u8, a, "--")) {
            // Collect positional args for commands that need them
            if (do_trace and trace_expr == null) {
                trace_expr = a;
            } else {
                positionals.append(init.gpa, a) catch {};
            }
        }
    }
    defer positionals.deinit(init.gpa);

    // --diff-cat mode: drilldown on a specific transition category.
    if (do_diff_cat and diff_before != null and diff_after != null) {
        return runDiffCat(init.io, init.gpa, diff_before.?, diff_after.?, .{
            .cat_before = diff_cat_before,
            .cat_after  = diff_cat_after,
            .got_filter = diff_got_filter,
        });
    }

    // --ref-diff mode: rows where the two references disagree on the type.
    if (ref_diff_a != null and ref_diff_b != null) {
        return runRefDiff(init.io, init.gpa, ref_diff_a.?, ref_diff_b.?);
    }

    // --diff mode: offline analysis of two snapshots, no sweep needed.
    if (diff_before != null and diff_after != null) {
        return runDiff(init.io, init.gpa, diff_before.?, diff_after.?);
    }

    var snap: ?SnapWriter = null;
    defer if (snap) |*sw| sw.deinit();

    // Trace and dump modes need a snap; snapshot mode optionally writes to disk.
    if (snapshot_path != null or dump_filter != null or do_trace) {
        snap = SnapWriter.init(init.gpa);
        snap.?.writeHeader();
    }

    split_debug = getEnv("ORACLE_SPLIT_DEBUG") != null;
    const ref: Reference = blk: {
        const sel = ref_name orelse getEnv("ORACLE_REF");
        const fmt: ?RefFormat = if (sel) |n| (std.meta.stringToEnum(RefFormat, n) orelse {
            std.debug.print("error: unknown reference '{s}' (expected tsgo or tsc)\n", .{n});
            return error.UnknownReference;
        }) else null;
        if (getEnv("ORACLE_DIR")) |d| {
            // Ad-hoc directory: the format defaults from its shape.
            const root = tsRoot(d);
            break :blk .{
                .name = d,
                .format = fmt orelse (if (root != null) RefFormat.tsc else RefFormat.tsgo),
                .dirs = try init.gpa.dupe([]const u8, &.{d}),
                .ts_root = root,
            };
        }
        break :blk if ((fmt orelse .tsgo) == .tsc) TSC_REF else TSGO_REF;
    };

    if (print_ref_sha) {
        const h = try referenceSha256(init.io, init.gpa, ref);
        std.debug.print("{s}\n", .{&h});
        return;
    }

    const opts = Options{
        .ref = ref,
        .filter = filter_override orelse dump_filter orelse getEnv("ORACLE_FILTER"),
        .skip = getEnv("ORACLE_SKIP"),
        .limit = blk: {
            if (getEnv("ORACLE_LIMIT")) |lv| {
                break :blk std.fmt.parseInt(usize, lv, 10) catch std.math.maxInt(usize);
            }
            break :blk std.math.maxInt(usize);
        },
        .progress = getEnv("ORACLE_PROGRESS") != null,
        .snap_writer = if (snap != null) &snap.? else null,
    };

    const full_tsgo_sweep = ref.format == .tsgo and ref.dirs.ptr == TSGO_REF.dirs.ptr and
        opts.filter == null and opts.skip == null and opts.limit == std.math.maxInt(usize);
    if (refresh_baseline_snapshot and (!full_tsgo_sweep or save_baseline)) {
        std.debug.print("error: --refresh-baseline-snapshot requires a full, unfiltered tsgo sweep and cannot be combined with --save-baseline\n", .{});
        return error.BaselineNeedsFullTsgoSweep;
    }

    var res = run(opts) catch |err| {
        std.debug.print("error: corpus sweep failed: {s}\n", .{@errorName(err)});
        std.debug.print("(run from the ez-checker repo root; tsgo: fetch the reference with oracle/fetch-tsgo.sh; tsc: check out the typescript/ submodule)\n", .{});
        return err;
    };
    defer res.deinit();

    if (do_trace) {
        if (trace_expr) |te| {
            try runTrace(init.gpa, &snap.?, te);
        } else {
            std.debug.print("usage: zig build oracle-trace -- \"expr_text\" [--filter file_pattern]\n", .{});
        }
    } else if (dump_filter != null) {
        printDump(&snap.?);
    } else {
        printReport(res);
    }

    if (snapshot_path) |sp| {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = sp, .data = snap.?.buf.items });
        std.debug.print("wrote {s}  ({d} rows)\n", .{ sp, std.mem.count(u8, snap.?.buf.items, "\n") - 1 });
    }

    if (save_baseline) {
        if (!full_tsgo_sweep) {
            std.debug.print("error: --save-baseline needs a full, unfiltered sweep of the tsgo reference\n", .{});
            return error.BaselineNeedsFullTsgoSweep;
        }
        try writeBaseline(init.io, init.gpa, res.stats);
    }
    if (refresh_baseline_snapshot) try refreshBaselineSnapshot(init.io, init.gpa, res.stats);
}

fn formatBaselineSnapshot(gpa: std.mem.Allocator, s: Stats) ![]u8 {
    const all_nonode = s.seen - s.comparable - s.ambiguous;
    return std.fmt.allocPrint(gpa,
        \\#   all-types correct = {d}/{d} ({d:.1}%)   wrong = {d}   gap = {d}   no-node = {d}   ambig = {d}
        \\#   primitive correct = {d}/{d} ({d:.1}%)   wrong = {d}   gap = {d}   no-node = {d}
        \\#   split: ambiguous = {d} ({d} correct)   unmatched = {d} ({d} correct)
    , .{
        s.match,      s.seen,      pct(s.match, s.seen),
        s.wrong,      s.gap,       all_nonode, s.ambiguous,
        s.prim_match, s.prim_seen, pct(s.prim_match, s.prim_seen),
        s.prim_wrong, s.prim_gap,  s.prim_nonode,
        s.split_ambiguous, s.split_ambiguous_match, s.split_unmatched, s.split_unmatched_match,
    });
}

fn replaceBaselineSnapshot(gpa: std.mem.Allocator, lock: []const u8, snapshot: []const u8) ![]u8 {
    const heading = "# Full corpus snapshot:\n";
    const marker = "\n" ++ heading;
    const start = (std.mem.indexOf(u8, lock, marker) orelse return error.InvalidBaselineSnapshot) + marker.len;
    var end = start;
    for ([_][]const u8{ "#   all-types correct = ", "#   primitive correct = ", "#   split: " }) |prefix| {
        if (!std.mem.startsWith(u8, lock[end..], prefix)) return error.InvalidBaselineSnapshot;
        end = std.mem.indexOfScalarPos(u8, lock, end, '\n') orelse return error.InvalidBaselineSnapshot;
        end += 1;
    }
    return std.mem.concat(gpa, u8, &.{ lock[0..start], snapshot, "\n", lock[end..] });
}

test "baseline snapshot refresh preserves comments, pins and ratchets and is idempotent" {
    const gpa = std.testing.allocator;
    const before =
        \\# Metric: preserve the local wording.
        \\# Full corpus snapshot:
        \\#   all-types correct = old
        \\#   primitive correct = old
        \\#   split: old
        \\# Keep this comment too.
        \\reference_tag v7.0.2
        \\reference_commit baselines
        \\reference_cases_commit cases
        \\reference_sha256 hash
        \\sections_eval_min 16070
        \\match_min 508086
        \\wrong_max 31200
        \\prim_match_min 306416
        \\prim_wrong_max 6673
    ;
    const snapshot =
        \\#   all-types correct = new
        \\#   primitive correct = new
        \\#   split: new
    ;
    const expected =
        \\# Metric: preserve the local wording.
        \\# Full corpus snapshot:
    ++ "\n" ++ snapshot ++ "\n" ++
        \\# Keep this comment too.
        \\reference_tag v7.0.2
        \\reference_commit baselines
        \\reference_cases_commit cases
        \\reference_sha256 hash
        \\sections_eval_min 16070
        \\match_min 508086
        \\wrong_max 31200
        \\prim_match_min 306416
        \\prim_wrong_max 6673
    ;
    const refreshed = try replaceBaselineSnapshot(gpa, before, snapshot);
    defer gpa.free(refreshed);
    try std.testing.expectEqualStrings(expected, refreshed);

    const repeated = try replaceBaselineSnapshot(gpa, refreshed, snapshot);
    defer gpa.free(repeated);
    try std.testing.expectEqualStrings(refreshed, repeated);
}

fn refreshBaselineSnapshot(io: std.Io, gpa: std.mem.Allocator, s: Stats) !void {
    const path = "oracle/baseline.lock";
    const dir = std.Io.Dir.cwd();
    const lock = try dir.readFileAlloc(io, path, gpa, std.Io.Limit.limited(64 * 1024));
    defer gpa.free(lock);

    const sha = try referenceSha256(io, gpa, TSGO_REF);
    const pinned_sha = try readLockString(lock, "reference_sha256");
    if (!std.mem.eql(u8, &sha, pinned_sha)) {
        std.debug.print("REFERENCE MISMATCH: tsgo/ baselines hash to {s}, oracle/baseline.lock pins {s}\n", .{ &sha, pinned_sha });
        return error.ReferenceMismatch;
    }
    if (s.sections_errored != 0) return error.ConformanceRegressed;

    const snapshot = try formatBaselineSnapshot(gpa, s);
    defer gpa.free(snapshot);
    const updated = try replaceBaselineSnapshot(gpa, lock, snapshot);
    defer gpa.free(updated);
    if (std.mem.eql(u8, lock, updated)) return;

    var file = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, updated);
    try file.replace(io);
    std.debug.print("refreshed {s} snapshot\n", .{path});
}

fn writeBaseline(io: std.Io, gpa: std.mem.Allocator, s: Stats) !void {
    const snapshot = try formatBaselineSnapshot(gpa, s);
    defer gpa.free(snapshot);
    // The pin (tag/commits) is carried over from the lock this binary embeds;
    // the hash is recomputed from the reference actually swept.
    const sha = try referenceSha256(io, gpa, TSGO_REF);
    const content = try std.fmt.allocPrint(gpa,
        \\# ez-checker × TypeScript corpus conformance ratchet.
        \\#
        \\# Generated by `zig build save-baseline` — DO NOT hand-edit (except the
        \\# reference_tag / reference_commit / reference_cases_commit lines when
        \\# moving the pin; see oracle/README.md). Enforced by `zig build test-oracle`;
        \\# the test FAILS if the reference differs from the pin or conformance regresses:
        \\#   * reference_sha256 differs from the swept tsgo baselines
        \\#   * match drops below match_min            (fewer correct answers — all types)
        \\#   * wrong rises above wrong_max            (more wrong concrete answers — all types)
        \\#   * prim_match drops below prim_match_min  (primitive sub-metric floor)
        \\#   * sections_eval drops below sections_eval_min
        \\#   * any section raises a pipeline error
        \\#
        \\# Reference: TypeScript 7 (tsgo) .types baselines, microsoft/TypeScript
        \\# tsc/testdata/baselines/reference/submodule/{{compiler,conformance}} at
        \\# reference_commit; test sources from tsc/_submodules/TypeScript at
        \\# reference_cases_commit. reference_sha256 = sha256 over the sorted
        \\# `<sha256>  <suite>/<file>.types` lines (see referenceSha256 in oracle.zig).
        \\#
        \\# Metric: normalised exact match (unions sorted) — union members are sorted on
        \\# both sides: top-level unions/intersections, `(A | B)[]`, `Name<A | B>`.
        \\# Full corpus snapshot:
        \\{s}
        \\reference_tag {s}
        \\reference_commit {s}
        \\reference_cases_commit {s}
        \\reference_sha256 {s}
        \\sections_eval_min {d}
        \\match_min {d}
        \\wrong_max {d}
        \\prim_match_min {d}
        \\prim_wrong_max {d}
        \\
    , .{
        snapshot,
        try lockString("reference_tag"), try lockString("reference_commit"),
        try lockString("reference_cases_commit"), &sha,
        s.sections_eval, s.match, s.wrong, s.prim_match, s.prim_wrong,
    });
    defer gpa.free(content);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "oracle/baseline.lock", .data = content });
    std.debug.print("\nwrote oracle/baseline.lock  (match_min={d} wrong_max={d} prim_match_min={d})\n", .{ s.match, s.wrong, s.prim_match });
}

// ════════════════════════════════════════════════════════════════════════════
//  Test suite — `zig build test-oracle`
// ════════════════════════════════════════════════════════════════════════════

const baseline_lock = @embedFile("oracle/baseline.lock");

fn lockString(key: []const u8) ![]const u8 {
    return readLockString(baseline_lock, key);
}

fn readLockString(lock: []const u8, key: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, lock, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or line[0] == '#') continue;
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, line[0..sp], key)) return std.mem.trim(u8, line[sp + 1 ..], " ");
    }
    return error.LockKeyMissing;
}

fn lockValue(key: []const u8) !u64 {
    var it = std.mem.splitScalar(u8, baseline_lock, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or line[0] == '#') continue;
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..sp], " "), key)) {
            return std.fmt.parseInt(u64, std.mem.trim(u8, line[sp + 1 ..], " "), 10);
        }
    }
    return error.LockKeyMissing;
}

test "oracle: TypeScript corpus conformance (ratchet)" {
    // The reference must be exactly the pinned one, or the floors mean nothing.
    {
        var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
        defer threaded.deinit();
        const got = referenceSha256(threaded.io(), std.testing.allocator, TSGO_REF) catch |err| {
            std.debug.print("cannot read the tsgo reference ({s}); fetch it with " ++
                "`oracle/fetch-tsgo.sh` and run `zig build test-oracle` from the repo root\n", .{@errorName(err)});
            return err;
        };
        const want = try lockString("reference_sha256");
        if (!std.mem.eql(u8, &got, want)) {
            std.debug.print("REFERENCE MISMATCH: tsgo/ baselines hash to {s}, oracle/baseline.lock pins {s}\n" ++
                "(re-run oracle/fetch-tsgo.sh)\n", .{ &got, want });
            return error.ReferenceMismatch;
        }
    }
    var res = run(.{}) catch |err| {
        std.debug.print("corpus sweep failed ({s}); fetch the tsgo reference with " ++
            "oracle/fetch-tsgo.sh and run `zig build test-oracle` from the repo root\n", .{@errorName(err)});
        return err;
    };
    defer res.deinit();
    printReport(res);
    const s = res.stats;

    const sections_eval_min = try lockValue("sections_eval_min");
    const match_min         = try lockValue("match_min");
    const wrong_max         = try lockValue("wrong_max");
    const prim_match_min    = try lockValue("prim_match_min");
    const prim_wrong_max    = try lockValue("prim_wrong_max");

    var failed = false;
    if (s.sections_errored != 0) {
        std.debug.print("REGRESSION: {d} section(s) raised pipeline errors (expected 0)\n", .{s.sections_errored});
        failed = true;
    }
    if (s.sections_eval < sections_eval_min) {
        std.debug.print("REGRESSION: sections_eval {d} < baseline {d}\n", .{ s.sections_eval, sections_eval_min });
        failed = true;
    }
    if (s.match < match_min) {
        std.debug.print("REGRESSION: match {d} < baseline {d} (fewer correct answers)\n", .{ s.match, match_min });
        failed = true;
    }
    if (s.wrong > wrong_max) {
        std.debug.print("REGRESSION: wrong {d} > baseline {d} (more wrong answers)\n", .{ s.wrong, wrong_max });
        failed = true;
    }
    if (s.prim_match < prim_match_min) {
        std.debug.print("REGRESSION: prim_match {d} < baseline {d}\n", .{ s.prim_match, prim_match_min });
        failed = true;
    }
    if (s.prim_wrong > prim_wrong_max) {
        std.debug.print("REGRESSION: prim_wrong {d} > baseline {d}\n", .{ s.prim_wrong, prim_wrong_max });
        failed = true;
    }
    if (failed) return error.ConformanceRegressed;

    if (s.match > match_min or s.wrong < wrong_max or s.sections_eval > sections_eval_min) {
        std.debug.print(
            "IMPROVED — bump oracle/baseline.lock: match_min={d} wrong_max={d} prim_match_min={d}\n",
            .{ s.match, s.wrong, s.prim_match },
        );
    }
}

test "oracle fails on oversized selected baselines and scores a readable baseline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // A sparse file exceeds the read limit without depending on permissions.
    for ([_][]const u8{ "oversized-a.types", "oversized-b.types" }) |name| {
        const oversized = try tmp.dir.createFile(io, name, .{});
        defer oversized.close(io);
        try oversized.setLength(io, MAX_FILE + 1);
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "readable.types",
        .data = "//// [tests/cases/compiler/t.ts] ////\n\n=== t.ts ===\nconst n = 1;\n>n : 1\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const ref = Reference{ .name = "test", .format = .tsgo, .dirs = &.{dir}, .ts_root = null };
    if (run(.{ .ref = ref })) |result| {
        var res = result;
        defer res.deinit();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.BaselineReadFailed, err);

    var res = try run(.{ .ref = ref, .skip = "oversized-" });
    defer res.deinit();
    try std.testing.expectEqual(1, res.stats.files_seen);
    try std.testing.expectEqual(1, res.stats.sections_eval);
    try std.testing.expectEqual(1, res.stats.seen);
    try std.testing.expectEqual(1, res.stats.match);
}

/// `run` on a 2 MiB thread, whose stack a 1,000-link declaration chain uses
/// up in Debug.
fn sweepOnSmallStack(opts: Options, out: *anyerror!Result) void {
    out.* = run(opts);
}

test "oracle counts stack cuts in checked sections and in imported modules" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var chain: std.ArrayList(u8) = .empty;
    try chain.appendSlice(a, "var x0 = 1;\n");
    for (1..1000) |i| try chain.print(a, "var x{d} = x{d};\n", .{ i, i - 1 });
    // The first file is cut in its own section.  The second types the chain
    // from its head there, and is cut only when `main.ts` imports it.
    const head = "//// [tests/cases/compiler/t.ts] ////\n\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "section.types", .data = try std.mem.concat(a, u8, &.{
        head, "=== a.ts ===\nx999;\n>x999 : number\n\n", chain.items,
    }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "module.types", .data = try std.mem.concat(a, u8, &.{
        head,
        "=== dep.ts ===\n",
        chain.items,
        "export class T { v = x999 }\n\n",
        "=== main.ts ===\nimport { T } from './dep';\ndeclare const t: T;\nt.v;\n>t.v : number\n",
    }) });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "section", "module" }) |name| {
        var result: anyerror!Result = error.NotRun;
        const th = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, sweepOnSmallStack, .{
            Options{ .ref = .{ .name = "test", .format = .tsgo, .dirs = &.{dir}, .ts_root = null }, .filter = name },
            &result,
        });
        th.join();
        var r = try result;
        defer r.deinit();
        try std.testing.expectEqual(1, r.stats.depth_limit_hits);
    }
}
