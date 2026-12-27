//! `ez-checker` command-line tool: print the types ez-checker infers.
//!
//!   ez-checker types [options] <file>...           every expression, per file
//!   ez-checker type  [options] <file>:<line>:<col> the expression at one spot
//!
//! Each file is checked as its own module.  A relative import between files
//! (`import { x } from "./util"`) resolves to the other file's real exported
//! type, whether that file was named on the command line or is found on disk
//! next to the importer (`.ts`, `.tsx`, `.d.ts`, `.js`, `.jsx`, `/index.*`).
//!
//! Exit status: 0 on success, 1 when a file cannot be read or has syntax
//! errors (types are still printed for what parsed), 2 on a usage error.

const builtin = @import("builtin");
const std = @import("std");
const ez = @import("ez_checker");
const parser = @import("es_parser");
const build_options = @import("build_options");

const Checker = ez.Checker;
const ast = parser.ast;
const Ast = ast.Ast;
const NodeIndex = ast.NodeIndex;
const Tag = ast.Node.Tag;
const Language = parser.token.Language;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const version = build_options.version;

const usage =
    \\Usage:
    \\  ez-checker types [options] <file>...
    \\      Print every expression with its position and inferred type.
    \\  ez-checker type [options] <file>:<line>:<col>
    \\      Print the type of the expression at one position (1-based).
    \\
    \\Options:
    \\  --json             Machine-readable JSON output.
    \\  --baseline         (types) tsc `.types` layout: each source line followed
    \\                     by `>expr : type` for the expressions starting on it.
    \\  --root <dir>       Also read imported files under <dir> (repeatable).
    \\                     The working directory and the directories of the
    \\                     given files are always readable.
    \\  --max-file-size <MiB>
    \\                     Largest file read, given or imported (default: 8).
    \\  --max-total-size <MiB>
    \\                     Most bytes read across all files in a run (default:
    \\                     8).  Peak memory is up to about 200x the input
    \\                     size, depending on the input.
    \\  --target <es>      es5, es2015 … es2023, esnext (default: esnext).
    \\  --no-strict        Check as with `strict: false` (default: strict).
    \\  -h, --help         Show this help.
    \\  --version          Show the version.
    \\
    \\Exit status: 0 ok, 1 unreadable file, syntax errors, an import whose
    \\letter case differs from the file on disk, or a size limit exceeded;
    \\2 usage error.
    \\
;

// ── options ─────────────────────────────────────────────────────────────────

pub const Format = enum { list, baseline, json };

pub const Options = struct {
    format: Format = .list,
    strict: bool = true,
    target: ez.CheckerOpts.Target = .esnext,
    /// Largest single file read (bytes).
    max_file_size: usize = default_max_file_size,
    /// Most bytes read across every file in one run.
    max_total_size: usize = default_max_total_size,

    pub fn checkerOpts(self: Options) ez.CheckerOpts {
        return .{
            .strict_null_checks = self.strict,
            .no_implicit_any = self.strict,
            .strict_bind_call_apply = self.strict,
            .strict_explicitly_false = !self.strict,
            .strict_null_checks_explicit_off = !self.strict,
            .use_define_for_class_fields = targetAtLeast(self.target, .es2022),
            .jsx_react_mode = true,
            .target = self.target,
            .lib = self.target,
            .module = .esnext,
        };
    }
};

fn targetAtLeast(t: ez.CheckerOpts.Target, min: ez.CheckerOpts.Target) bool {
    return @backingInt(t) >= @backingInt(min);
}

fn parseTarget(s: []const u8) ?ez.CheckerOpts.Target {
    var buf: [16]u8 = undefined;
    if (s.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, s);
    if (std.mem.eql(u8, lower, "es6")) return .es2015;
    return std.meta.stringToEnum(ez.CheckerOpts.Target, lower);
}

// ── program: the files, their modules, and the cross-file resolver ─────────

/// One source file.  `name` is the canonical path used for module resolution
/// (absolute when loaded from disk); `display` is how the user wrote it.
pub const SourceFile = struct {
    display: []const u8,
    name: []const u8,
    source: []const u8,
    lang: Language,
    /// Stack-budget cuts while checking the file as a command-line argument.
    /// Its checker as an imported module counts separately.
    root_stack_hits: u64 = 0,
};

/// A parsed, analyzed, and (lazily) checked file.
pub const Unit = struct {
    file: *const SourceFile,
    ast: Ast,
    sem: parser.semantic.SemanticResult,
    checker: Checker,
    span: [1]ez.ModuleFile,
};

pub const Program = struct {
    arena: Allocator,
    /// For loading imported files that were not named on the command line.
    /// Null disables the disk fallback (tests use in-memory files only).
    io: ?std.Io,
    opts: Options,
    files: std.ArrayList(*SourceFile) = .empty,
    /// Names only — the relative-specifier resolver's view of `files`.
    module_files: std.ArrayList(ez.ModuleFile) = .empty,
    /// Units checked on behalf of an importer, keyed by canonical name; null
    /// caches a failure.  Kept apart from the units being reported on, as the
    /// oracle does, so an importer's queries never run inside a half-built
    /// report pass.
    deps: std.StringHashMapUnmanaged(?*Unit) = .empty,
    /// Every file, each after the files it references and imports, as tsc
    /// orders a program.  Empty until a global member is first looked for.
    order: std.ArrayList(*SourceFile) = .empty,
    /// The files of `order` that may declare global members: scripts, and
    /// modules with `declare global`, that have an interface.
    augmenting: std.AutoHashMapUnmanaged(*const SourceFile, void) = .empty,
    in_progress: std.StringHashMapUnmanaged(void) = .empty,
    /// Nesting of cross-file type queries in progress (a → b → c …): each
    /// level recurses through the checker, so a long import chain would
    /// overflow the stack.  Past `max_import_depth` an import is unresolved.
    query_depth: u32 = 0,
    /// Directories (real paths) the disk fallback may read imported files
    /// from.  An import resolving outside all of them stays unresolved, so a
    /// `../../…` specifier can't read and print files elsewhere on disk.
    roots: std.ArrayList([]const u8) = .empty,
    /// Bytes of source read so far, against `opts.max_total_size`.
    bytes_read: usize = 0,
    /// Imported files that were not read, by real path, so that each is read
    /// once however many specifiers name it.
    refused: std.StringHashMapUnmanaged(ReadError) = .empty,
    /// Set when a read was refused because it would exceed the total budget.
    budget_exceeded: bool = false,
    /// Problems found while resolving imports (letter-case mismatches), one
    /// message each; `run` prints them and exits 1.
    diags: std.ArrayList([]const u8) = .empty,
    /// Test seam: called with the checked real path after the root check
    /// and before the open, so a test can swap the path in between.
    after_root_check: ?*const fn (real: []const u8) void = null,

    pub fn init(arena: Allocator, io: ?std.Io, opts: Options) Program {
        return .{ .arena = arena, .io = io, .opts = opts };
    }

    /// Allow the disk fallback to read files under `dir` (resolved to its
    /// real path, so symlinks can't widen it).
    pub fn addRoot(self: *Program, dir: []const u8) !void {
        const io = self.io orelse return;
        const real = try std.Io.Dir.cwd().realPathFileAlloc(io, dir, self.arena);
        for (self.roots.items) |r| if (std.mem.eql(u8, r, real)) return;
        try self.roots.append(self.arena, real);
    }

    fn underRoot(self: *const Program, real: []const u8) bool {
        for (self.roots.items) |r| {
            if (!std.mem.startsWith(u8, real, r)) continue;
            if (real.len == r.len) return true;
            if (r.len > 0 and r[r.len - 1] == std.fs.path.sep) return true;
            if (real[r.len] == std.fs.path.sep) return true;
        }
        return false;
    }

    pub fn addFile(self: *Program, display: []const u8, name: []const u8, source: []const u8) !*SourceFile {
        for (self.files.items) |f| if (std.mem.eql(u8, f.name, name)) return f;
        const f = try self.arena.create(SourceFile);
        f.* = .{
            .display = display,
            .name = name,
            .source = source,
            .lang = Language.fromExtension(name) orelse .ts,
        };
        try self.files.append(self.arena, f);
        try self.module_files.append(self.arena, .{ .name = name, .start = 0, .end = 0 });
        return f;
    }

    fn fileByName(self: *Program, name: []const u8) ?*SourceFile {
        for (self.files.items) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    /// Parse, analyze, and set up a checker for `file`.
    pub fn analyze(self: *Program, file: *const SourceFile) !*Unit {
        const u = try self.arena.create(Unit);
        u.file = file;
        var lex = try parser.Lexer.tokenizeWithLanguage(self.arena, file.source, file.lang);
        u.ast = try parser.Parser.parseWithLanguage(self.arena, file.source, lex.tokens.slice(), file.lang, true);
        u.sem = try parser.semantic.SemanticAnalyzer.analyzeWithOptions(
            self.arena,
            &u.ast,
            .{ .is_module = true, .build_parents = true },
        );
        u.span = .{.{ .name = file.name, .start = 0, .end = @intCast(file.source.len) }};
        var opts = self.opts.checkerOpts();
        opts.is_js_file = file.lang == .js or file.lang == .jsx;
        opts.module_files = &u.span;
        u.checker = try Checker.init(self.arena, &u.ast, &u.sem, opts);
        u.checker.file_path = file.name;
        u.checker.module_resolver = .{
            .ctx = self,
            .resolve_fn = resolveExportType,
            .module_source_fn = resolveModuleSource,
            .resolve_value_fn = resolveExportValueType,
            .global_member_fn = resolveGlobalMember,
        };
        return u;
    }

    /// The file a relative specifier written in directory `from_dir` names:
    /// one already loaded, else (with disk access) one found next to it.
    fn resolveSpec(self: *Program, from_dir: []const u8, spec: []const u8) ?*SourceFile {
        if (!std.mem.startsWith(u8, spec, "./") and !std.mem.startsWith(u8, spec, "../")) return null;
        const from_path = std.fmt.allocPrint(self.arena, "{s}/_", .{from_dir}) catch return null;
        if (ez.resolveRelativeSpec(from_path, spec, self.module_files.items)) |mf|
            return self.fileByName(mf.name);
        const io = self.io orelse return null;
        const base = std.fs.path.join(self.arena, &.{ from_dir, spec }) catch return null;
        // `./util.js` written in TypeScript names `./util.ts` (and friends).
        const stem = for ([_][]const u8{ ".js", ".jsx", ".mjs", ".cjs" }) |e| {
            if (std.mem.endsWith(u8, base, e)) break base[0 .. base.len - e.len];
        } else base;
        const exts = [_][]const u8{ ".ts", ".tsx", ".d.ts", ".js", ".jsx", ".mts", ".cts", ".mjs", ".cjs" };
        var candidates: std.ArrayList([]const u8) = .empty;
        if (Language.fromExtension(base) != null) candidates.append(self.arena, base) catch return null;
        for (exts) |e| candidates.append(self.arena, std.mem.concat(self.arena, u8, &.{ stem, e }) catch return null) catch return null;
        for (exts) |e| candidates.append(self.arena, std.mem.concat(self.arena, u8, &.{ base, "/index", e }) catch return null) catch return null;
        const cwd = std.Io.Dir.cwd();
        for (candidates.items) |path| {
            // An existing file whose real path — symlinks followed — lies
            // under a root.  readSource checks it is a regular file (not a
            // FIFO or device that could block the read) on the open handle.
            // A directory (`./x.js/` holding index.ts) is not this candidate;
            // later ones (`<base>/index.ts`) still get their turn.
            const st = cwd.statFile(io, path, .{}) catch continue;
            if (st.kind == .directory) continue;
            const name = cwd.realPathFileAlloc(io, path, self.arena) catch continue;
            if (!self.underRoot(name)) return null;
            self.checkCase(io, spec, path, name);
            if (self.fileByName(name)) |f| return f;
            if (self.after_root_check) |hook| hook(name);
            // Open by the checked real path without following any symlink,
            // so a component swapped for a symlink after the check fails the
            // open instead of escaping the root.
            const src = self.readImported(io, name) catch |e| {
                // Report a file we found but refuse to read, rather than
                // letting the import silently become `any`.
                const why: []const u8 = switch (e) {
                    error.StreamTooLong => "larger than --max-file-size",
                    error.BinaryFile => "binary file",
                    error.TotalSizeExceeded => return null, // reported once at exit
                    error.NotRegularFile => "not a regular file",
                    else => @errorName(e),
                };
                self.addDiag("import \"{s}\" names {s}, which was not read: {s}", .{ spec, path, why });
                return null;
            };
            return self.addFile(path, name, src) catch null;
        }
        return null;
    }

    fn readImported(self: *Program, io: std.Io, real: []const u8) ReadError![]const u8 {
        if (self.refused.get(real)) |e| return e;
        return self.readSourceNoFollow(io, real) catch |e| {
            self.refused.put(self.arena, real, e) catch {};
            return e;
        };
    }

    pub const ReadError = error{ TotalSizeExceeded, BinaryFile, NotRegularFile } ||
        Allocator.Error || std.Io.Dir.ReadFileAllocError || std.Io.File.StatError || std.posix.OpenError;

    /// Read a source file within the per-file and total size limits.  A file
    /// with a NUL byte in its first 8 KiB is refused as binary.  The path is
    /// opened once (non-blocking, so a FIFO can't stall the open) and the
    /// handle itself is checked to be a regular file before it is read, so
    /// swapping a FIFO or device in after a stat can't block the read.
    pub fn readSource(self: *Program, io: std.Io, path: []const u8) ReadError![]const u8 {
        return self.readOpened(io, try openRegular(io, path));
    }

    /// `readSource` for an absolute real path (no symlinks in it): each
    /// component is opened relative to its parent's handle with O_NOFOLLOW,
    /// so the file read is the one at that path even if a directory on it
    /// is swapped for a symlink after the path was checked.
    fn readSourceNoFollow(self: *Program, io: std.Io, real: []const u8) ReadError![]const u8 {
        return self.readOpened(io, try openRegularNoFollow(io, real));
    }

    fn readOpened(self: *Program, io: std.Io, file: std.Io.File) ReadError![]const u8 {
        const left = self.opts.max_total_size -| self.bytes_read;
        const limit = @min(self.opts.max_file_size, left);
        defer file.close(io);
        var reader = file.reader(io, &.{});
        const src = reader.interface.allocRemaining(self.arena, .limited(limit)) catch |e| switch (e) {
            error.ReadFailed => return reader.err.?,
            error.OutOfMemory => return error.OutOfMemory,
            // Within the per-file cap but over what's left of the budget.
            error.StreamTooLong => if (limit < self.opts.max_file_size) {
                self.budget_exceeded = true;
                return error.TotalSizeExceeded;
            } else return error.StreamTooLong,
        };
        if (std.mem.indexOfScalar(u8, src[0..@min(src.len, 8192)], 0) != null) return error.BinaryFile;
        self.bytes_read += src.len;
        return src;
    }

    /// Record a diagnostic when the import `spec` names the
    /// file at `real` with different letter case, as a case-insensitive file
    /// system allows (tsc: forceConsistentCasingInFileNames).  The trailing
    /// path components the specifier wrote are compared against the real
    /// path's; ones that differ beyond case are left alone, and so is any
    /// path whose written components include a symlink (its target's name
    /// may legitimately differ in case).  The comparison is ASCII-only.
    fn checkCase(self: *Program, io: std.Io, spec: []const u8, path: []const u8, real: []const u8) void {
        var wi = std.mem.splitBackwardsScalar(u8, path, std.fs.path.sep);
        var ri = std.mem.splitBackwardsScalar(u8, real, std.fs.path.sep);
        // Only the components the specifier itself contributed.
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, spec, '/');
        while (it.next()) |c| {
            if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) continue;
            n += 1;
        }
        // `./dir` may resolve to `dir/index.ts`.
        if (std.mem.eql(u8, std.fs.path.stem(path), "index") and !std.mem.endsWith(u8, spec, "index")) n += 1;
        // Any written component that is a symlink: skip the check.
        {
            var prefix = path;
            var k: usize = 0;
            while (k < n) {
                const base = std.fs.path.basename(prefix);
                if (!std.mem.eql(u8, base, ".") and !std.mem.eql(u8, base, "..")) {
                    const st = std.Io.Dir.cwd().statFile(io, prefix, .{ .follow_symlinks = false }) catch return;
                    if (st.kind == .sym_link) return;
                    k += 1;
                }
                prefix = std.fs.path.dirname(prefix) orelse break;
            }
        }
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const w = wi.next() orelse return;
            const rc = ri.next() orelse return;
            if (std.mem.eql(u8, w, rc)) continue;
            if (!std.ascii.eqlIgnoreCase(w, rc)) return;
            self.addDiag("import \"{s}\" names {s} with different letter case (on disk: {s})", .{ spec, path, real });
            return;
        }
    }

    fn addDiag(self: *Program, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.arena, fmt, args) catch return;
        for (self.diags.items) |d| if (std.mem.eql(u8, d, msg)) return;
        self.diags.append(self.arena, msg) catch {};
    }

    /// Load every file the program's files name, so that an augmentation in
    /// one reached only through imports counts.  Reading stays within the
    /// same roots and size limits as any import.
    fn loadProgram(self: *Program) void {
        if (self.order.items.len > 0) return;
        const Visit = struct { file: *SourceFile, named: []const *SourceFile, next: usize = 0 };
        var seen: std.AutoHashMapUnmanaged(*SourceFile, void) = .empty;
        var stack: std.ArrayList(Visit) = .empty;
        // `files` grows while it is walked; a loop, not recursion, so a long
        // import chain costs no stack.
        var i: usize = 0;
        while (i < self.files.items.len) : (i += 1) {
            var file = self.files.items[i];
            while (true) {
                if ((seen.getOrPut(self.arena, file) catch return).found_existing == false)
                    stack.append(self.arena, .{ .file = file, .named = self.namedBy(file) }) catch return;
                if (stack.items.len == 0) break;
                const top = &stack.items[stack.items.len - 1];
                if (top.next < top.named.len) {
                    file = top.named[top.next];
                    top.next += 1;
                    continue;
                }
                self.order.append(self.arena, top.file) catch return;
                _ = stack.pop();
                if (stack.items.len == 0) break;
                file = stack.items[stack.items.len - 1].file;
            }
        }
    }

    /// The files `file` names: its `/// <reference path>`s, then its imports.
    fn namedBy(self: *Program, file: *const SourceFile) []const *SourceFile {
        var out: std.ArrayList(*SourceFile) = .empty;
        const dir = std.fs.path.dirname(file.name) orelse ".";
        var lines = std.mem.splitScalar(u8, file.source, '\n');
        const directive = "/// <reference path=";
        while (lines.next()) |line| {
            const rest = std.mem.trimStart(u8, line, " \t");
            if (!std.mem.startsWith(u8, rest, directive)) continue;
            const quoted = rest[directive.len..];
            if (quoted.len < 2 or (quoted[0] != '"' and quoted[0] != '\'')) continue;
            const end = std.mem.indexOfScalarPos(u8, quoted, 1, quoted[0]) orelse continue;
            const path = quoted[1..end];
            // Relative to this file even without a leading `./`.
            const spec = if (std.mem.startsWith(u8, path, "."))
                path
            else
                std.mem.concat(self.arena, u8, &.{ "./", path }) catch continue;
            if (self.resolveSpec(dir, spec)) |f| out.append(self.arena, f) catch break;
        }
        var lex = parser.Lexer.tokenizeWithLanguage(self.arena, file.source, file.lang) catch return out.toOwnedSlice(self.arena) catch &.{};
        const tokens = lex.tokens.slice();
        const starts = tokens.items(.start);
        const lens = tokens.items(.len);
        var interface = false;
        var global = false;
        var module = false;
        var specs: std.StringHashMapUnmanaged(void) = .empty;
        for (starts, lens, 0..) |start, len, i| {
            const text = file.source[start..][0..len];
            if (std.mem.eql(u8, text, "interface")) interface = true;
            if (std.mem.eql(u8, text, "global")) global = true;
            if (std.mem.eql(u8, text, "export")) module = true;
            // `import(…)` alone leaves a file a script.
            if (std.mem.eql(u8, text, "import") and i + 1 < starts.len and
                !std.mem.eql(u8, file.source[starts[i + 1]..][0..lens[i + 1]], "(")) module = true;
            if (i == 0 or text.len < 2 or (text[0] != '"' and text[0] != '\'')) continue;
            var before = file.source[starts[i - 1]..][0..lens[i - 1]];
            if (std.mem.eql(u8, before, "(") and i >= 2) before = file.source[starts[i - 2]..][0..lens[i - 2]];
            if (!std.mem.eql(u8, before, "from") and !std.mem.eql(u8, before, "import") and !std.mem.eql(u8, before, "require")) continue;
            const spec = text[1 .. text.len - 1];
            if ((specs.getOrPut(self.arena, spec) catch break).found_existing) continue;
            if (self.resolveSpec(dir, spec)) |f| out.append(self.arena, f) catch break;
        }
        if (interface and (global or !module)) self.augmenting.put(self.arena, file, {}) catch {};
        return out.toOwnedSlice(self.arena) catch &.{};
    }

    fn dependency(self: *Program, file: *const SourceFile) ?*Unit {
        if (self.deps.get(file.name)) |u| return u;
        if (self.in_progress.contains(file.name)) return null; // import cycle
        // Asked again by a later query, so not cached in `deps`.
        if (!Checker.canParseHere()) return null;
        self.in_progress.put(self.arena, file.name, {}) catch return null;
        const u: ?*Unit = self.analyze(file) catch null;
        _ = self.in_progress.remove(file.name);
        self.deps.put(self.arena, file.name, u) catch {};
        return u;
    }
};

fn resolveModuleSource(ctx: *anyopaque, from_dir: []const u8, spec: []const u8) ?[]const u8 {
    const self: *Program = @ptrCast(@alignCast(ctx));
    const f = self.resolveSpec(from_dir, spec) orelse return null;
    return f.source;
}

fn resolveExportType(
    ctx: *anyopaque,
    from_dir: []const u8,
    spec: []const u8,
    export_name: []const u8,
    local_store: *ez.types.TypeStore,
    gpa: Allocator,
) ?ez.types.TypeId {
    _ = gpa;
    const self: *Program = @ptrCast(@alignCast(ctx));
    if (self.query_depth >= max_import_depth) return null;
    self.query_depth += 1;
    defer self.query_depth -= 1;
    const f = self.resolveSpec(from_dir, spec) orelse return null;
    const u = self.dependency(f) orelse return null;
    const ty = u.checker.exportedTypeOf(export_name) orelse return null;
    return local_store.cloneTypeInto(&u.checker.store, ty, 0) catch null;
}

fn resolveExportValueType(
    ctx: *anyopaque,
    from_dir: []const u8,
    spec: []const u8,
    export_name: []const u8,
    local_store: *ez.types.TypeStore,
    gpa: Allocator,
) ?ez.types.TypeId {
    _ = gpa;
    const self: *Program = @ptrCast(@alignCast(ctx));
    if (self.query_depth >= max_import_depth) return null;
    self.query_depth += 1;
    defer self.query_depth -= 1;
    const f = self.resolveSpec(from_dir, spec) orelse return null;
    const u = self.dependency(f) orelse return null;
    const ty = u.checker.exportedValueTypeOf(export_name) orelse return null;
    return local_store.cloneTypeInto(&u.checker.store, ty, 0) catch null;
}

fn resolveGlobalMember(
    ctx: *anyopaque,
    from_path: []const u8,
    interface_name: []const u8,
    member_name: []const u8,
    index: u32,
    local_store: *ez.types.TypeStore,
    gpa: Allocator,
) ?ez.GlobalMember {
    _ = gpa;
    const self: *Program = @ptrCast(@alignCast(ctx));
    if (self.query_depth >= max_import_depth) return null;
    self.query_depth += 1;
    defer self.query_depth -= 1;
    self.loadProgram();
    var seen: u32 = 0;
    for (self.order.items) |f| {
        if (std.mem.eql(u8, f.name, from_path)) continue;
        // Spare the check of a file that cannot declare one.
        if (!self.augmenting.contains(f)) continue;
        const u = self.dependency(f) orelse continue;
        var m = u.checker.globalMemberOf(interface_name, member_name) orelse continue;
        if (seen < index) {
            seen += 1;
            continue;
        }
        m.type_id = local_store.cloneTypeInto(&u.checker.store, m.type_id, 0) catch return null;
        return m;
    }
    return null;
}

/// How many cross-file type queries may nest (see `Program.query_depth`).
pub const max_import_depth = 64;

/// Open `path` for reading and check, on the open handle, that it is a
/// regular file.  On POSIX the open is O_NONBLOCK so a FIFO with no writer
/// doesn't block it; O_NONBLOCK has no effect on reads of a regular file.
fn openRegular(io: std.Io, path: []const u8) Program.ReadError!std.Io.File {
    const file: std.Io.File = if (builtin.os.tag == .windows or builtin.os.tag == .wasi)
        try std.Io.Dir.cwd().openFile(io, path, .{})
    else
        .{
            .handle = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0) catch |e| return switch (e) {
                error.WouldBlock => error.NotRegularFile,
                else => |x| x,
            },
            .flags = .{ .nonblocking = false },
        };
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    return file;
}

/// `openRegular` for an absolute path, walked from `/` one component at a
/// time with O_NOFOLLOW so no symlink anywhere on it is followed.  Windows
/// and WASI fall back to `openRegular`.
fn openRegularNoFollow(io: std.Io, real: []const u8) Program.ReadError!std.Io.File {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return openRegular(io, real);
    if (!std.fs.path.isAbsolute(real)) return error.NotRegularFile;
    const posix = std.posix;
    var dir = try posix.openat(posix.AT.FDCWD, "/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer _ = posix.system.close(dir);
    var it = std.mem.tokenizeScalar(u8, real, '/');
    var name = it.next() orelse return error.NotRegularFile;
    while (it.next()) |next| : (name = next) {
        const sub = try posix.openat(dir, name, searchDirFlags(), 0);
        _ = posix.system.close(dir);
        dir = sub;
    }
    const file: std.Io.File = .{
        .handle = posix.openat(dir, name, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |e| return switch (e) {
            error.WouldBlock => error.NotRegularFile,
            else => |x| x,
        },
        .flags = .{ .nonblocking = false },
    };
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    return file;
}

/// Flags to open a directory only to look names up in it: O_PATH on Linux,
/// O_SEARCH on macOS/BSD, so a search-only (`--x`) directory still opens.
/// No symlink is followed.
fn searchDirFlags() std.posix.O {
    var o: std.posix.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    switch (builtin.os.tag) {
        .linux => o.PATH = true,
        // O_EXEC (0x40000000), which with O_DIRECTORY is O_SEARCH; Zig's
        // darwin O has no field for it.
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => o = @bitCast(@as(u32, @bitCast(o)) | 0x40000000),
        .freebsd => o.EXEC = true,
        else => {},
    }
    return o;
}

/// Defaults for `--max-file-size` and `--max-total-size`.  Peak memory is
/// up to about 200x the bytes read, depending on the input (6.6 MiB of
/// `let v=[1,2,3].map(x=>x+1);` peaked at 1.27 GB), so 8 MiB is ~1.6 GB.
pub const default_max_file_size = 8 * 1024 * 1024;
pub const default_max_total_size = 8 * 1024 * 1024;

// ── which nodes are expressions, and their source spans ─────────────────────

/// Expression nodes, plus the declaration names tsc's `.types` baselines list
/// (variables, parameters, functions, classes, members, enums).  Like tsc,
/// `null` is not listed.
fn isReportedTag(tag: Tag) bool {
    return switch (tag) {
        .identifier,
        .number_literal,
        .string_literal,
        .boolean_literal,
        .regex_literal,
        .bigint_literal,
        .template_literal,
        .tagged_template,
        .this_expr,
        .super_expr,
        .array_literal,
        .object_literal,
        .spread_element,
        .fn_expr,
        .async_fn_expr,
        .generator_fn_expr,
        .async_generator_fn_expr,
        .class_expr,
        .arrow_fn,
        .async_arrow_fn,
        .unary_plus,
        .unary_minus,
        .bitwise_not,
        .logical_not,
        .typeof_expr,
        .void_expr,
        .delete_expr,
        .prefix_inc,
        .prefix_dec,
        .postfix_inc,
        .postfix_dec,
        .await_expr,
        .yield_expr,
        .yield_delegate,
        .add,
        .subtract,
        .multiply,
        .divide,
        .modulo,
        .exponentiate,
        .equal,
        .not_equal,
        .strict_equal,
        .strict_not_equal,
        .less_than,
        .greater_than,
        .less_equal,
        .greater_equal,
        .instanceof_expr,
        .in_expr,
        .bitwise_and,
        .bitwise_or,
        .bitwise_xor,
        .shift_left,
        .shift_right,
        .unsigned_shift_right,
        .logical_and,
        .logical_or,
        .nullish_coalesce,
        .assign,
        .add_assign,
        .sub_assign,
        .mul_assign,
        .div_assign,
        .mod_assign,
        .exp_assign,
        .and_assign,
        .or_assign,
        .xor_assign,
        .shl_assign,
        .shr_assign,
        .ushr_assign,
        .logical_and_assign,
        .logical_or_assign,
        .nullish_assign,
        .conditional,
        .call_expr,
        .new_expr,
        .optional_call_expr,
        .member_expr,
        .computed_member_expr,
        .optional_member_expr,
        .optional_computed_member_expr,
        .sequence_expr,
        .grouping_expr,
        .import_expr,
        .import_meta,
        .new_target,
        .ts_as_expr,
        .ts_satisfies_expr,
        .ts_non_null_expr,
        .ts_type_assertion,
        .ts_instantiation_expr,
        .jsx_element,
        .jsx_self_closing,
        .jsx_fragment,
        .ts_enum_decl,
        => true,
        else => false,
    };
}

/// Type-level syntax: nothing beneath these is a value expression.
fn isTypeContext(tag: Tag) bool {
    return switch (tag) {
        .ts_interface_decl,
        .ts_type_alias_decl,
        .ts_type_annotation,
        .ts_type_reference,
        .ts_type_predicate,
        .ts_union_type,
        .ts_intersection_type,
        .ts_tuple_type,
        .ts_array_type,
        .ts_function_type,
        .ts_constructor_type,
        .ts_type_literal,
        .ts_mapped_type,
        .ts_conditional_type,
        .ts_infer_type,
        .ts_typeof_type,
        .ts_keyof_type,
        .ts_indexed_access_type,
        .ts_template_literal_type,
        .ts_type_query,
        .ts_parenthesized_type,
        .ts_call_signature,
        .ts_construct_signature,
        .ts_method_signature,
        .ts_property_signature,
        .ts_index_signature,
        .ts_type_parameter,
        .ts_import_type,
        .ts_named_tuple_member,
        // Labels name statements, not values.
        .break_label,
        .continue_label,
        => true,
        else => false,
    };
}

/// `"./m"` in `import … from "./m"` / `export … from "./m"` — not an expression.
fn isModuleSpecifier(parents: []const u32, a: *const Ast, node: NodeIndex) bool {
    if (node.toInt() >= parents.len) return false;
    const p = parents[node.toInt()];
    if (p >= a.nodes.len) return false;
    return switch (a.nodeTag(@fromBackingInt(@intCast(p)))) {
        .import_decl, .export_all, .export_named_from, .ts_module_decl => true,
        else => false,
    };
}

/// The `outer` in `outer: for (…)`.
fn isLabel(parents: []const u32, a: *const Ast, node: NodeIndex) bool {
    if (node.toInt() >= parents.len) return false;
    const p = parents[node.toInt()];
    if (p >= a.nodes.len) return false;
    const pn: NodeIndex = @fromBackingInt(@intCast(p));
    return a.nodeTag(pn) == .labeled_stmt and a.nodeData(pn).lhs == node;
}

/// The `constructor` keyword naming a class constructor.
fn isConstructorKeyword(parents: []const u32, a: *const Ast, node: NodeIndex) bool {
    if (node.toInt() >= parents.len) return false;
    const p = parents[node.toInt()];
    if (p >= a.nodes.len) return false;
    return a.nodeTag(@fromBackingInt(@intCast(p))) == .constructor_def and
        std.mem.eql(u8, a.tokenText(a.nodeMainToken(node)), "constructor");
}

const Span = struct { start: u32, end: u32 };

fn tokenSpan(a: *const Ast, tok: u32) Span {
    const s = a.tokenStart(tok);
    return .{ .start = s, .end = s + a.tokens.items(.len)[tok] };
}

/// Leftmost source offset of `node` (binary/call/member nodes anchor on the
/// operator token, so recurse into the left operand).  Same rules as the
/// oracle's anchoring, so `types` output lines up with tsc's baselines.
fn leftmostStart(a: *const Ast, start_node: NodeIndex) u32 {
    // A loop down the leftmost operand, not recursion: a left-leaning chain
    // (`o.a && o.a && …`, #53) can be arbitrarily deep.
    var node = start_node;
    var start: u32 = std.math.maxInt(u32);
    while (node != .none) {
        const mtok = a.nodeMainToken(node);
        switch (a.nodeTag(node)) {
            .jsx_element, .jsx_self_closing, .jsx_fragment => {
                if (mtok > 0) return @min(start, a.tokenStart(mtok - 1));
            },
            else => {},
        }
        start = @min(start, a.tokenStart(mtok));
        const recurse = switch (a.nodeTag(node)) {
            .add,
            .subtract,
            .multiply,
            .divide,
            .modulo,
            .exponentiate,
            .equal,
            .not_equal,
            .strict_equal,
            .strict_not_equal,
            .less_than,
            .greater_than,
            .less_equal,
            .greater_equal,
            .instanceof_expr,
            .in_expr,
            .bitwise_and,
            .bitwise_or,
            .bitwise_xor,
            .shift_left,
            .shift_right,
            .unsigned_shift_right,
            .logical_and,
            .logical_or,
            .nullish_coalesce,
            .assign,
            .add_assign,
            .sub_assign,
            .mul_assign,
            .div_assign,
            .mod_assign,
            .exp_assign,
            .and_assign,
            .or_assign,
            .xor_assign,
            .shl_assign,
            .shr_assign,
            .ushr_assign,
            .logical_and_assign,
            .logical_or_assign,
            .nullish_assign,
            .call_expr,
            .optional_call_expr,
            .new_expr,
            .member_expr,
            .computed_member_expr,
            .optional_member_expr,
            .optional_computed_member_expr,
            .conditional,
            .tagged_template,
            .postfix_inc,
            .postfix_dec,
            .ts_non_null_expr,
            .ts_as_expr,
            .ts_satisfies_expr,
            .ts_instantiation_expr,
            => true,
            else => false,
        };
        var next: NodeIndex = .none;
        if (recurse) {
            const child = a.nodeData(node).lhs;
            if (child != .none and child.toInt() < node.toInt()) next = child;
        } else if (a.nodeTag(node) == .sequence_expr and a.tokens.items(.tag)[mtok] == .comma) {
            const range_start = @backingInt(a.nodeData(node).lhs);
            if (range_start < a.extra_data.len) {
                const first: NodeIndex = @fromBackingInt(@intCast(a.extra_data[range_start]));
                if (first != .none and first.toInt() < node.toInt()) next = first;
            }
        }
        node = next;
    }
    return start;
}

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

/// The span reported for `node`: a declaration name is just its name token
/// (`x` in `let x: number = 1`, `E` in `enum E {}`).
fn reportedSpan(a: *const Ast, parents: []const u32, node: NodeIndex) Span {
    return switch (a.nodeTag(node)) {
        .identifier => blk: {
            const tok = a.nodeMainToken(node);
            // The parser anchors a private field name on the separate '#' token.
            if (a.tokenTag(tok) == .hash and node.toInt() < parents.len) {
                const p = parents[node.toInt()];
                if (p < a.nodes.len) {
                    const parent: NodeIndex = @fromBackingInt(@intCast(p));
                    if (a.nodeTag(parent) == .property_def and a.nodeData(parent).lhs == node)
                        break :blk nodeSpanFull(a, node);
                }
            }
            break :blk tokenSpan(a, tok);
        },
        .ts_enum_decl => blk: {
            const d = a.nodeData(node);
            if (d.lhs == .none) break :blk .{ .start = 0, .end = 0 };
            const ed = a.extraData(ast.EnumData, @backingInt(d.lhs));
            break :blk tokenSpan(a, ed.name);
        },
        else => nodeSpanFull(a, node),
    };
}

fn inTypeContext(parents: []const u32, a: *const Ast, node: NodeIndex) bool {
    var p: u32 = if (node.toInt() < parents.len) parents[node.toInt()] else return false;
    var guard: u32 = 0;
    while (p < parents.len and guard < 4096) : (guard += 1) {
        if (isTypeContext(a.nodeTag(@fromBackingInt(@intCast(p))))) return true;
        if (p == 0) break;
        p = parents[p];
    }
    return false;
}

// ── collecting typed expressions ────────────────────────────────────────────

pub const Pos = struct { line: u32, col: u32 };

pub const Entry = struct {
    start: u32,
    end: u32,
    pos: Pos,
    end_pos: Pos,
    /// Source text, newlines removed (as tsc's baselines print it).
    text: []const u8,
    type: []const u8,
};

pub const LineIndex = struct {
    source: []const u8,
    starts: []const u32,
    /// Per line: no multi-byte UTF-8 in it, so a column is a byte offset.
    /// Lets `pos` skip its per-call scan, which is O(line length) and made
    /// a long one-line expression quadratic to report (#53).
    ascii: []const bool,

    pub fn init(arena: Allocator, source: []const u8) !LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        var ascii: std.ArrayList(bool) = .empty;
        try starts.append(arena, 0);
        var line_ascii = true;
        for (source, 0..) |c, i| {
            if (c >= 0x80) line_ascii = false;
            if (c == '\n') {
                try starts.append(arena, @intCast(i + 1));
                try ascii.append(arena, line_ascii);
                line_ascii = true;
            }
        }
        try ascii.append(arena, line_ascii);
        return .{ .source = source, .starts = try starts.toOwnedSlice(arena), .ascii = try ascii.toOwnedSlice(arena) };
    }

    /// 0-based line index containing byte `offset`.
    fn lineIdx(self: LineIndex, off: u32) usize {
        var lo: usize = 0;
        var hi: usize = self.starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.starts[mid] <= off) lo = mid + 1 else hi = mid;
        }
        return lo - 1;
    }

    /// 1-based line and column; columns count code points, not bytes.
    pub fn pos(self: LineIndex, off: u32) Pos {
        const li = self.lineIdx(off);
        if (self.ascii[li]) {
            const end: u32 = @intCast(@min(off, self.source.len));
            return .{ .line = @intCast(li + 1), .col = end - self.starts[li] + 1 };
        }
        var col: u32 = 1;
        for (self.source[self.starts[li]..@min(off, self.source.len)]) |c| {
            if (c & 0xC0 != 0x80) col += 1;
        }
        return .{ .line = @intCast(li + 1), .col = col };
    }

    /// Byte offset of a 1-based line/column, or null when out of range.
    pub fn offset(self: LineIndex, p: Pos) ?u32 {
        if (p.line == 0 or p.line > self.starts.len or p.col == 0) return null;
        const ls = self.starts[p.line - 1];
        const le: u32 = if (p.line < self.starts.len) self.starts[p.line] - 1 else @intCast(self.source.len);
        var col: u32 = 1;
        var i = ls;
        while (i < le) : (i += 1) {
            if (self.source[i] & 0xC0 == 0x80) continue;
            if (col == p.col) return i;
            col += 1;
        }
        // One past the last character (end of line) is a valid position.
        return if (col == p.col) le else null;
    }

    /// Text of 0-based line `li`, without its line terminator.
    fn lineText(self: LineIndex, li: usize) []const u8 {
        const s = self.starts[li];
        var e: usize = if (li + 1 < self.starts.len) self.starts[li + 1] - 1 else self.source.len;
        if (e > s and self.source[e - 1] == '\r') e -= 1;
        return self.source[s..e];
    }
};

/// Every expression in `u`, in source order (outer before inner).
pub fn collect(arena: Allocator, u: *Unit, lines: LineIndex) ![]Entry {
    const a = &u.ast;
    const source = u.file.source;
    const parents = u.sem.parent_indices;
    var out: std.ArrayList(Entry) = .empty;
    const total: u32 = @intCast(a.nodes.len);
    var n: u32 = 1;
    while (n < total) : (n += 1) {
        const ni: NodeIndex = @fromBackingInt(@intCast(n));
        const tag = a.nodeTag(ni);
        if (!isReportedTag(tag)) continue;
        if (inTypeContext(parents, a, ni)) continue;
        if (tag == .string_literal and isModuleSpecifier(parents, a, ni)) continue;
        if (tag == .identifier and (isLabel(parents, a, ni) or isConstructorKeyword(parents, a, ni))) continue;
        const span = reportedSpan(a, parents, ni);
        if (span.end <= span.start or span.end > source.len) continue;
        const ty = u.checker.typeOf(ni);
        // Render as seen from this node, so named types qualify relative to it.
        const tystr = u.checker.typeToStringAt(ty, ni) catch continue;
        try out.append(arena, .{
            .start = span.start,
            .end = span.end,
            .pos = lines.pos(span.start),
            .end_pos = lines.pos(span.end),
            .text = try oneLine(arena, source[span.start..span.end]),
            .type = tystr,
        });
    }
    std.mem.sort(Entry, out.items, {}, entryLess);
    // The same span can be reached through more than one node (e.g. a
    // parenthesized-away wrapper); keep one row per distinct (span, type).
    var w: usize = 0;
    for (out.items) |e| {
        if (w > 0) {
            const prev = out.items[w - 1];
            if (prev.start == e.start and prev.end == e.end and std.mem.eql(u8, prev.type, e.type)) continue;
        }
        out.items[w] = e;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
    return out.toOwnedSlice(arena);
}

fn entryLess(_: void, x: Entry, y: Entry) bool {
    if (x.start != y.start) return x.start < y.start;
    return x.end > y.end;
}

/// tsc's baselines print a multi-line expression on one line, newlines deleted.
fn oneLine(arena: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, s, "\r\n") == null) return s;
    const buf = try arena.alloc(u8, s.len);
    var w: usize = 0;
    for (s) |c| {
        if (c == '\n' or c == '\r') continue;
        buf[w] = c;
        w += 1;
    }
    return buf[0..w];
}

/// The innermost expression covering `offset` (ties: the later-starting,
/// i.e. narrower, one).
pub fn entryAt(entries: []const Entry, offset: u32) ?Entry {
    var best: ?Entry = null;
    for (entries) |e| {
        const covers = e.start <= offset and (offset < e.end or (offset == e.end and e.end == e.start));
        if (!covers) continue;
        if (best == null or e.end - e.start <= best.?.end - best.?.start) best = e;
    }
    return best;
}

// ── output ──────────────────────────────────────────────────────────────────

fn writeJsonString(w: *Writer, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            // Copy a valid UTF-8 sequence; an invalid byte becomes U+FFFD so
            // the output stays valid JSON.
            const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
                try w.writeAll("\\ufffd");
                i += 1;
            } else {
                try w.writeAll(s[i .. i + n]);
                i += n;
            }
            continue;
        }
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
        i += 1;
    }
    try w.writeByte('"');
}

fn writeEntryText(w: *Writer, e: Entry) !void {
    try writeText(w, e.text);
    try w.writeAll(" : ");
    try writeText(w, e.type);
    try w.writeByte('\n');
}

/// Plain-text output of source-derived text: C0 controls (other than tab),
/// DEL, invalid UTF-8 bytes and code points that could steer the terminal
/// are escaped as `\xNN` / `\u{NNNN}`:
/// C1 controls (U+0080-U+009F), every General_Category=Cf format character
/// (Unicode 16: bidi marks/embeddings/isolates, zero-width characters, soft
/// hyphen, U+FEFF, the tag block, ...), the deprecated format characters
/// U+206A-U+206F, line/paragraph separators (U+2028/U+2029) and other
/// invisible characters (fillers, variation selectors including the
/// supplement U+E0100-U+E01EF), so a file can't send escape sequences to a
/// terminal or reorder what it shows.
fn escapedCodePoint(v: u21) bool {
    return (v >= 0x80 and v <= 0x9f) or v == 0x2028 or v == 0x2029 or
        // General_Category=Cf (Unicode 16) plus U+206A-U+206F.
        v == 0x00ad or (v >= 0x0600 and v <= 0x0605) or v == 0x061c or v == 0x06dd or
        v == 0x070f or v == 0x0890 or v == 0x0891 or v == 0x08e2 or v == 0x180e or
        (v >= 0x200b and v <= 0x200f) or (v >= 0x202a and v <= 0x202e) or
        (v >= 0x2060 and v <= 0x2064) or (v >= 0x2066 and v <= 0x206f) or v == 0xfeff or
        (v >= 0xfff9 and v <= 0xfffb) or v == 0x110bd or v == 0x110cd or
        (v >= 0x13430 and v <= 0x1343f) or (v >= 0x1bca0 and v <= 0x1bca3) or
        (v >= 0x1d173 and v <= 0x1d17a) or (v >= 0xe0000 and v <= 0xe007f) or
        // Invisible fillers and variation selectors (not Cf).
        v == 0x034f or v == 0x115f or v == 0x1160 or v == 0x3164 or
        (v >= 0xfe00 and v <= 0xfe0f) or (v >= 0xe0100 and v <= 0xe01ef);
}

fn writeText(w: *Writer, s: []const u8) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if ((c < 0x20 and c != '\t') or c == 0x7f) {
            try w.writeAll(s[start..i]);
            try w.print("\\x{x:0>2}", .{c});
            i += 1;
            start = i;
            continue;
        }
        if (c >= 0x80) {
            // A valid sequence is checked as one code point; any other byte
            // >= 0x80 (stray, truncated, overlong) is escaped on its own so
            // the bytes after it are still checked.
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            const cp: ?u21 = if (len > 1 and i + len <= s.len) std.unicode.utf8Decode(s[i .. i + len]) catch null else null;
            if (cp) |v| {
                if (escapedCodePoint(v)) {
                    try w.writeAll(s[start..i]);
                    try w.print("\\u{{{x:0>4}}}", .{v});
                    start = i + len;
                }
                i += len;
            } else {
                try w.writeAll(s[start..i]);
                try w.print("\\x{x:0>2}", .{c});
                i += 1;
                start = i;
            }
            continue;
        }
        i += 1;
    }
    try w.writeAll(s[start..]);
}

fn writeEntryJson(w: *Writer, e: Entry) !void {
    try w.print("{{\"line\":{d},\"column\":{d},\"endLine\":{d},\"endColumn\":{d},\"text\":", .{
        e.pos.line, e.pos.col, e.end_pos.line, e.end_pos.col,
    });
    try writeJsonString(w, e.text);
    try w.writeAll(",\"type\":");
    try writeJsonString(w, e.type);
    try w.writeByte('}');
}

pub const Diag = struct { pos: Pos, message: []const u8 };

pub const FileReport = struct {
    display: []const u8,
    lines: LineIndex,
    entries: []const Entry,
    errors: []const Diag,
};

pub fn writeTypes(w: *Writer, format: Format, reports: []const FileReport) !void {
    switch (format) {
        .json => {
            try w.writeAll("{\"files\":[");
            for (reports, 0..) |r, ri| {
                if (ri > 0) try w.writeByte(',');
                try w.writeAll("{\"file\":");
                try writeJsonString(w, r.display);
                try w.writeAll(",\"errors\":[");
                for (r.errors, 0..) |d, di| {
                    if (di > 0) try w.writeByte(',');
                    try w.print("{{\"line\":{d},\"column\":{d},\"message\":", .{ d.pos.line, d.pos.col });
                    try writeJsonString(w, d.message);
                    try w.writeByte('}');
                }
                try w.writeAll("],\"expressions\":[");
                for (r.entries, 0..) |e, ei| {
                    if (ei > 0) try w.writeByte(',');
                    try w.writeAll("\n");
                    try writeEntryJson(w, e);
                }
                try w.writeAll("]}");
            }
            try w.writeAll("]}\n");
        },
        .list => for (reports, 0..) |r, ri| {
            if (ri > 0) try w.writeByte('\n');
            try w.writeAll("=== ");
            try writeText(w, r.display);
            try w.writeAll(" ===\n");
            var width: usize = 0;
            for (r.entries) |e| width = @max(width, std.fmt.count("{d}:{d}", .{ e.pos.line, e.pos.col }));
            for (r.entries) |e| {
                const n = std.fmt.count("{d}:{d}", .{ e.pos.line, e.pos.col });
                try w.print("{d}:{d}", .{ e.pos.line, e.pos.col });
                try w.splatByteAll(' ', width - n + 2);
                try writeEntryText(w, e);
            }
        },
        .baseline => for (reports, 0..) |r, ri| {
            if (ri > 0) try w.writeByte('\n');
            try w.writeAll("=== ");
            try writeText(w, r.display);
            try w.writeAll(" ===\n");
            var ei: usize = 0;
            for (0..r.lines.starts.len) |li| {
                // A trailing newline leaves an empty final "line"; tsc omits it.
                if (li + 1 == r.lines.starts.len and r.lines.starts[li] == r.lines.source.len and li > 0) break;
                try writeText(w, r.lines.lineText(li));
                try w.writeByte('\n');
                while (ei < r.entries.len and r.entries[ei].pos.line == li + 1) : (ei += 1) {
                    try w.writeByte('>');
                    try writeEntryText(w, r.entries[ei]);
                }
            }
        },
    }
}

pub fn writeTypeAt(w: *Writer, format: Format, display: []const u8, at: Pos, e: ?Entry) !void {
    switch (format) {
        .json => {
            try w.writeAll("{\"file\":");
            try writeJsonString(w, display);
            try w.print(",\"line\":{d},\"column\":{d},\"expression\":", .{ at.line, at.col });
            if (e) |x| try writeEntryJson(w, x) else try w.writeAll("null");
            try w.writeAll("}\n");
        },
        .list, .baseline => if (e) |x| {
            try writeText(w, display);
            try w.print(":{d}:{d}  ", .{ x.pos.line, x.pos.col });
            try writeEntryText(w, x);
        } else {
            try writeText(w, display);
            try w.print(":{d}:{d}  (no expression)\n", .{ at.line, at.col });
        },
    }
}

// ── driver ──────────────────────────────────────────────────────────────────

pub const ExitCode = enum(u8) { ok = 0, failure = 1, usage = 2 };

const Command = enum { types, type };

/// Check each of `program.files` and build its report.  Syntax errors are
/// recorded (and set `had_errors`) but the file is still reported.
pub fn reportFiles(arena: Allocator, program: *Program, roots: []const *SourceFile, had_errors: *bool) ![]FileReport {
    var reports: std.ArrayList(FileReport) = .empty;
    for (roots) |f| {
        const u = try program.analyze(f);
        const lines = try LineIndex.init(arena, f.source);
        var errs: std.ArrayList(Diag) = .empty;
        for (u.ast.errors) |d| {
            if (d.severity != .@"error") continue;
            try errs.append(arena, .{ .pos = lines.pos(@min(d.span.start, @as(u32, @intCast(f.source.len)))), .message = d.message });
        }
        if (errs.items.len > 0) had_errors.* = true;
        const entries = try collect(arena, u, lines);
        f.root_stack_hits = u.checker.depthLimitStatus().hits;
        try reports.append(arena, .{
            .display = f.display,
            .lines = lines,
            .entries = entries,
            .errors = try errs.toOwnedSlice(arena),
        });
    }
    return reports.toOwnedSlice(arena);
}

/// Split `file:line:col` from the right, so a path may itself contain `:`.
pub fn parseLocation(arg: []const u8) ?struct { path: []const u8, pos: Pos } {
    const c2 = std.mem.lastIndexOfScalar(u8, arg, ':') orelse return null;
    const c1 = std.mem.lastIndexOfScalar(u8, arg[0..c2], ':') orelse return null;
    if (c1 == 0) return null;
    const line = std.fmt.parseInt(u32, arg[c1 + 1 .. c2], 10) catch return null;
    const col = std.fmt.parseInt(u32, arg[c2 + 1 ..], 10) catch return null;
    if (line == 0 or col == 0) return null;
    return .{ .path = arg[0..c1], .pos = .{ .line = line, .col = col } };
}

/// Run the CLI over `args` (without argv[0]).  Output goes to `out`,
/// diagnostics to `err`.
pub fn run(arena: Allocator, io: std.Io, args: []const []const u8, out: *Writer, err: *Writer) !ExitCode {
    var opts: Options = .{};
    var json = false;
    var baseline = false;
    var command: ?Command = null;
    var positionals: std.ArrayList([]const u8) = .empty;
    var root_dirs: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "help")) {
            try out.writeAll(usage);
            return .ok;
        } else if (std.mem.eql(u8, a, "--version")) {
            try out.print("ez-checker {s}\n", .{version});
            return .ok;
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--baseline")) {
            baseline = true;
        } else if (std.mem.eql(u8, a, "--no-strict")) {
            opts.strict = false;
        } else if (std.mem.eql(u8, a, "--strict")) {
            opts.strict = true;
        } else if (std.mem.eql(u8, a, "--root") or std.mem.startsWith(u8, a, "--root=")) {
            const val = if (std.mem.indexOfScalar(u8, a, '=')) |eq| a[eq + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return usageError(err, "--root needs a directory", .{});
                break :blk args[i];
            };
            try root_dirs.append(arena, val);
        } else if (std.mem.eql(u8, a, "--target") or std.mem.startsWith(u8, a, "--target=")) {
            const val = if (std.mem.indexOfScalar(u8, a, '=')) |eq| a[eq + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return usageError(err, "--target needs a value", .{});
                break :blk args[i];
            };
            opts.target = parseTarget(val) orelse return usageError(err, "unknown --target '{s}'", .{val});
        } else if (sizeFlag(a)) |flag| {
            const val = if (std.mem.indexOfScalar(u8, a, '=')) |eq| a[eq + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return usageError(err, "{s} needs a size in MiB", .{flag});
                break :blk args[i];
            };
            // Digits only: parseInt would also take `+5` and `1_0`.
            const digits = val.len > 0 and for (val) |ch| {
                if (!std.ascii.isDigit(ch)) break false;
            } else true;
            const mib = if (digits) std.fmt.parseInt(u32, val, 10) catch 0 else 0;
            const bytes = std.math.mul(usize, mib, 1024 * 1024) catch 0;
            if (mib == 0 or bytes == 0) return usageError(err, "{s}: expected a positive number of MiB, got '{s}'", .{ flag, val });
            if (std.mem.eql(u8, flag, "--max-file-size")) opts.max_file_size = bytes else opts.max_total_size = bytes;
        } else if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |rest| try positionals.append(arena, rest);
            break;
        } else if (a.len > 1 and a[0] == '-') {
            return usageError(err, "unknown option '{s}'", .{a});
        } else if (command == null) {
            command = std.meta.stringToEnum(Command, a) orelse
                return usageError(err, "unknown command '{s}'", .{a});
        } else {
            try positionals.append(arena, a);
        }
    }
    const cmd = command orelse return usageError(err, "missing command", .{});
    if (json and baseline) return usageError(err, "--json and --baseline are exclusive", .{});
    opts.format = if (json) .json else if (baseline) .baseline else .list;

    var program = Program.init(arena, io, opts);
    // Imports may be read from the working directory, the directories of the
    // given files (added as they load), and any --root.
    program.addRoot(".") catch {};
    for (root_dirs.items) |r| program.addRoot(r) catch
        return usageError(err, "--root '{s}' is not an accessible directory", .{r});
    var status: ExitCode = .ok;

    switch (cmd) {
        .types => {
            if (positionals.items.len == 0) return usageError(err, "types: no input files", .{});
            var roots: std.ArrayList(*SourceFile) = .empty;
            for (positionals.items) |path| {
                const f = loadFile(arena, io, &program, path, err) orelse {
                    status = .failure;
                    continue;
                };
                try roots.append(arena, f);
            }
            var had_errors = false;
            const reports = try reportFiles(arena, &program, roots.items, &had_errors);
            for (reports) |r| for (r.errors) |d| {
                try err.print("{s}:{d}:{d}: error: {s}\n", .{ r.display, d.pos.line, d.pos.col, d.message });
            };
            if (had_errors) status = .failure;
            try writeTypes(out, opts.format, reports);
        },
        .type => {
            if (positionals.items.len != 1) return usageError(err, "type: expected exactly one <file>:<line>:<col>", .{});
            const loc = parseLocation(positionals.items[0]) orelse
                return usageError(err, "type: expected <file>:<line>:<col>, got '{s}'", .{positionals.items[0]});
            const f = loadFile(arena, io, &program, loc.path, err) orelse return .failure;
            var had_errors = false;
            const reports = try reportFiles(arena, &program, &.{f}, &had_errors);
            const r = reports[0];
            for (r.errors) |d| try err.print("{s}:{d}:{d}: error: {s}\n", .{ r.display, d.pos.line, d.pos.col, d.message });
            if (had_errors) status = .failure;
            const off = r.lines.offset(loc.pos) orelse
                return usageError(err, "type: {s}:{d}:{d} is outside the file", .{ loc.path, loc.pos.line, loc.pos.col });
            try writeTypeAt(out, opts.format, f.display, loc.pos, entryAt(r.entries, off));
        },
    }
    // Specifiers come from source text: escape control bytes.
    for (program.diags.items) |d| {
        try err.writeAll("ez-checker: error: ");
        try writeText(err, d);
        try err.writeAll("\n");
    }
    if (program.diags.items.len > 0) status = .failure;
    if (program.budget_exceeded) {
        try err.print("ez-checker: error: input exceeds --max-total-size ({d} MiB); some files were not read\n", .{opts.max_total_size / (1024 * 1024)});
        status = .failure;
    }
    // Only informational: an unwritable stderr must not fail the run.
    writeDepthLimitNotes(&program, err) catch {};
    return status;
}

/// One note per incomplete file, whether it was named, imported or both.
fn writeDepthLimitNotes(program: *const Program, err: *Writer) !void {
    for (program.files.items) |file| {
        const dep = program.deps.get(file.name) orelse null;
        const hits = file.root_stack_hits + if (dep) |u| u.checker.depthLimitStatus().hits else 0;
        if (hits == 0) continue;
        try writeText(err, file.display);
        try err.print(": note: type results are incomplete (checker stack limit hit {d} {s})\n", .{
            hits, if (hits == 1) "time" else "times",
        });
    }
}

fn sizeFlag(a: []const u8) ?[]const u8 {
    for ([_][]const u8{ "--max-file-size", "--max-total-size" }) |f| {
        if (std.mem.eql(u8, a, f)) return f;
        if (std.mem.startsWith(u8, a, f) and a.len > f.len and a[f.len] == '=') return f;
    }
    return null;
}

fn usageError(err: *Writer, comptime fmt: []const u8, args: anytype) !ExitCode {
    try err.print("ez-checker: " ++ fmt ++ "\n\n", args);
    try err.writeAll(usage);
    return .usage;
}

fn loadFile(arena: Allocator, io: std.Io, program: *Program, path: []const u8, err: *Writer) ?*SourceFile {
    // Named twice (`types m.ts m.ts`): read and charge it once.
    if (std.Io.Dir.cwd().realPathFileAlloc(io, path, arena)) |real| {
        if (program.fileByName(real)) |f| return f;
    } else |_| {}
    const src = program.readSource(io, path) catch |e| {
        const why = switch (e) {
            error.StreamTooLong => "larger than --max-file-size",
            error.TotalSizeExceeded => "total input exceeds --max-total-size",
            error.BinaryFile => "binary file",
            error.NotRegularFile => "not a regular file",
            else => @errorName(e),
        };
        err.print("ez-checker: cannot read {s}: {s}\n", .{ path, why }) catch {};
        return null;
    };
    const name = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
    program.addRoot(std.fs.path.dirname(name) orelse ".") catch {};
    return program.addFile(path, name, src) catch null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const vec = init.minimal.args.vector;
    const argv = try arena.alloc([]const u8, vec.len);
    for (vec, argv) |a, *dst| dst.* = std.mem.span(a);
    var out_buf: [64 * 1024]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err_w = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const code = try run(arena, init.io, if (argv.len > 0) argv[1..] else argv, &out_w.interface, &err_w.interface);
    out_w.interface.flush() catch {};
    err_w.interface.flush() catch {};
    if (code != .ok) std.process.exit(@backingInt(code));
}
