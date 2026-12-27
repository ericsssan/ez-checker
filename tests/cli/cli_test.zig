//! Tests for the `ez-checker` CLI (src/cli.zig): golden output over the
//! fixtures in tests/cli/fixtures, run in-process on in-memory copies.
//! `zig build test-cli` also runs the installed binary end to end.

const builtin = @import("builtin");
const std = @import("std");
const cli = @import("cli");
const testing = std.testing;

const util_ts = @embedFile("fixtures/util.ts");
const main_ts = @embedFile("fixtures/main.ts");

const Run = struct {
    arena: std.heap.ArenaAllocator,
    out: []const u8,
    had_errors: bool,

    fn deinit(self: *Run) void {
        self.arena.deinit();
    }
};

const File = struct { name: []const u8, source: []const u8 };

/// Check `roots` (all of `files` are loaded) and render them as `format`.
fn render(files: []const File, roots: []const usize, format: cli.Format) !Run {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var program = cli.Program.init(a, null, .{});
    var srcs: std.ArrayList(*cli.SourceFile) = .empty;
    for (files) |f| {
        const display = std.fs.path.basename(f.name);
        try srcs.append(a, try program.addFile(display, f.name, f.source));
    }
    var picked: std.ArrayList(*cli.SourceFile) = .empty;
    for (roots) |r| try picked.append(a, srcs.items[r]);
    var had_errors = false;
    const reports = try cli.reportFiles(a, &program, picked.items, &had_errors);
    var aw: std.Io.Writer.Allocating = .init(a);
    try cli.writeTypes(&aw.writer, format, reports);
    return .{ .arena = arena, .out = aw.written(), .had_errors = had_errors };
}

const project = [_]File{
    .{ .name = "/proj/main.ts", .source = main_ts },
    .{ .name = "/proj/util.ts", .source = util_ts },
};

test "types: list format, cross-file imports resolve" {
    var r = try render(&project, &.{0}, .list);
    defer r.deinit();
    try testing.expect(!r.had_errors);
    try testing.expectEqualStrings(
        \\=== main.ts ===
        \\1:10  greet : (name: string) => string
        \\1:17  users : User[]
        \\1:24  User : any
        \\3:7   message : string
        \\3:17  greet("world") : string
        \\3:17  greet : (name: string) => string
        \\3:23  "world" : "world"
        \\4:7   first : User
        \\4:15  users[0] : User
        \\4:15  users : User[]
        \\4:21  0 : 0
        \\5:7   adults : string[]
        \\5:16  users.filter(u => u.age >= 18).map(u => u.name) : string[]
        \\5:16  users.filter(u => u.age >= 18).map : <U>(callbackfn: (value: User, index: number, array: User[]) => U, thisArg?: any) => U[]
        \\5:16  users.filter(u => u.age >= 18) : User[]
        \\5:16  users.filter : { <S extends User>(predicate: (value: User, index: number, array: User[]) => value is S, thisArg?: any): S[]; (predicate: (value: User, index: number, array: User[]) => unknown, thisArg?: any): User[]; }
        \\5:16  users : User[]
        \\5:29  u => u.age >= 18 : (u: User) => boolean
        \\5:29  u : User
        \\5:34  u.age >= 18 : boolean
        \\5:34  u.age : number
        \\5:34  u : User
        \\5:43  18 : 18
        \\5:51  u => u.name : (u: User) => string
        \\5:51  u : User
        \\5:56  u.name : string
        \\5:56  u : User
        \\7:10  describe : (u: User | undefined) => string
        \\7:19  u : User | undefined
        \\8:9   u === undefined : boolean
        \\8:9   u : User | undefined
        \\8:15  undefined : undefined
        \\8:33  "nobody" : "nobody"
        \\9:12  `${u.name} (${u.age})` : string
        \\9:15  u.name : string
        \\9:15  u : User
        \\9:26  u.age : number
        \\9:26  u : User
        \\
    , r.out);
}

test "types: baseline format interleaves source lines" {
    var r = try render(&project, &.{1}, .baseline);
    defer r.deinit();
    try testing.expectEqualStrings(
        \\=== util.ts ===
        \\export interface User {
        \\    name: string;
        \\    age: number;
        \\}
        \\
        \\export function greet(name: string): string {
        \\>greet : (name: string) => string
        \\>name : string
        \\    return `Hello, ${name}!`;
        \\>`Hello, ${name}!` : string
        \\>name : string
        \\}
        \\
        \\export const users: User[] = [{ name: "Ada", age: 36 }];
        \\>users : User[]
        \\>[{ name: "Ada", age: 36 }] : { name: string; age: number; }[]
        \\>{ name: "Ada", age: 36 } : { name: string; age: number; }
        \\>name : string
        \\>"Ada" : "Ada"
        \\>age : number
        \\>36 : 36
        \\
    , r.out);
}

test "types: exported var widens, exported const keeps its literal" {
    const files = [_]File{
        .{ .name = "/p/a.ts", .source = "import { v, c } from \"./b\";\nconst x = v;\nconst y = c;\n" },
        .{ .name = "/p/b.ts", .source = "export var v = 10;\nexport const c = 10;\n" },
    };
    var r = try render(&files, &.{0}, .list);
    defer r.deinit();
    try testing.expectEqualStrings(
        \\=== a.ts ===
        \\1:10  v : number
        \\1:13  c : 10
        \\2:7   x : number
        \\2:11  v : number
        \\3:7   y : 10
        \\3:11  c : 10
        \\
    , r.out);
}

test "types: import cycle terminates" {
    const files = [_]File{
        .{ .name = "/p/a.ts", .source = "import { b } from \"./b\";\nexport const a = 1;\nconst x = b;\n" },
        .{ .name = "/p/b.ts", .source = "import { a } from \"./a\";\nexport const b = a;\n" },
    };
    var r = try render(&files, &.{ 0, 1 }, .list);
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.out, "3:7   x : 1\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "2:14  b : 1\n") != null);
}

test "types: json output is valid and carries positions" {
    var r = try render(&project, &.{1}, .json);
    defer r.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.out, .{});
    defer parsed.deinit();
    const file = parsed.value.object.get("files").?.array.items[0].object;
    try testing.expectEqualStrings("util.ts", file.get("file").?.string);
    const first = file.get("expressions").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 6), first.get("line").?.integer);
    try testing.expectEqual(@as(i64, 17), first.get("column").?.integer);
    try testing.expectEqual(@as(i64, 22), first.get("endColumn").?.integer);
    try testing.expectEqualStrings("greet", first.get("text").?.string);
    try testing.expectEqualStrings("(name: string) => string", first.get("type").?.string);
}

test "types: syntax errors are reported, types still printed" {
    const files = [_]File{.{ .name = "/p/bad.ts", .source = "const a = 1;\nconst = ;\n" }};
    var r = try render(&files, &.{0}, .list);
    defer r.deinit();
    try testing.expect(r.had_errors);
    try testing.expect(std.mem.indexOf(u8, r.out, "1:7   a : 1\n") != null);
}

test "type: innermost expression at a position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var program = cli.Program.init(a, null, .{});
    const main = try program.addFile("main.ts", "/proj/main.ts", main_ts);
    _ = try program.addFile("util.ts", "/proj/util.ts", util_ts);
    var had_errors = false;
    const reports = try cli.reportFiles(a, &program, &.{main}, &had_errors);
    const lines = reports[0].lines;
    const Case = struct { line: u32, col: u32, text: []const u8, type: []const u8 };
    const cases = [_]Case{
        .{ .line = 4, .col = 7, .text = "first", .type = "User" },
        .{ .line = 4, .col = 18, .text = "users", .type = "User[]" },
        .{ .line = 4, .col = 20, .text = "users[0]", .type = "User" },
        .{ .line = 5, .col = 58, .text = "u.name", .type = "string" },
        .{ .line = 9, .col = 15, .text = "u", .type = "User" },
    };
    for (cases) |c| {
        const off = lines.offset(.{ .line = c.line, .col = c.col }).?;
        const e = cli.entryAt(reports[0].entries, off).?;
        try testing.expectEqualStrings(c.text, e.text);
        try testing.expectEqualStrings(c.type, e.type);
    }
    // Whitespace between expressions: nothing there.
    try testing.expect(cli.entryAt(reports[0].entries, lines.offset(.{ .line = 2, .col = 1 }).?) == null);
}

test "type: a private field declaration covers its full name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var program = cli.Program.init(a, null, .{});
    const source =
        \\class Counter {
        \\    #value: number = 1;
        \\    read(): number { return this.#value; }
        \\}
    ;
    const main = try program.addFile("counter.ts", "/proj/counter.ts", source);
    var had_errors = false;
    const reports = try cli.reportFiles(a, &program, &.{main}, &had_errors);
    try testing.expect(!had_errors);
    const report = reports[0];
    for (5..11) |col| {
        const off = report.lines.offset(.{ .line = 2, .col = @intCast(col) }).?;
        const field = cli.entryAt(report.entries, off).?;
        try testing.expectEqualStrings("#value", field.text);
        try testing.expectEqualStrings("number", field.type);
        try testing.expectEqual(@as(u32, 5), field.pos.col);
        try testing.expectEqual(@as(u32, 11), field.end_pos.col);
    }
    const colon = report.lines.offset(.{ .line = 2, .col = 11 }).?;
    try testing.expect(cli.entryAt(report.entries, colon) == null);
    const use = report.lines.offset(.{ .line = 3, .col = 34 }).?;
    const access = cli.entryAt(report.entries, use).?;
    try testing.expectEqualStrings("this.#value", access.text);
    try testing.expectEqualStrings("number", access.type);
}

test "positions count code points; locations parse from the right" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const li = try cli.LineIndex.init(arena.allocator(), "const é = 1;\nx\n");
    // "=" is byte 9 but column 9 too: the 2-byte "é" is one column.
    try testing.expectEqual(cli.Pos{ .line = 1, .col = 9 }, li.pos(9));
    try testing.expectEqual(@as(?u32, 9), li.offset(.{ .line = 1, .col = 9 }));
    try testing.expectEqual(cli.Pos{ .line = 2, .col = 1 }, li.pos(14));
    try testing.expectEqual(@as(?u32, null), li.offset(.{ .line = 9, .col = 1 }));
    try testing.expectEqual(@as(?u32, null), li.offset(.{ .line = 2, .col = 5 }));

    const loc = cli.parseLocation("C:/dir/a.ts:3:14").?;
    try testing.expectEqualStrings("C:/dir/a.ts", loc.path);
    try testing.expectEqual(cli.Pos{ .line = 3, .col = 14 }, loc.pos);
    try testing.expect(cli.parseLocation("a.ts:3") == null);
    try testing.expect(cli.parseLocation("a.ts:0:1") == null);
}

fn runCli(args: []const []const u8) !struct { code: cli.ExitCode, out: []const u8, err: []const u8, arena: std.heap.ArenaAllocator } {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const code = try cli.run(a, testing.io, args, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written(), .arena = arena };
}

test "run: usage errors exit 2, unreadable files exit 1" {
    const Case = struct { args: []const []const u8, code: cli.ExitCode };
    const cases = [_]Case{
        .{ .args = &.{}, .code = .usage },
        .{ .args = &.{"frobnicate"}, .code = .usage },
        .{ .args = &.{"types"}, .code = .usage },
        .{ .args = &.{ "types", "--bogus", "a.ts" }, .code = .usage },
        .{ .args = &.{ "types", "--json", "--baseline", "a.ts" }, .code = .usage },
        .{ .args = &.{ "types", "--target", "es1999", "a.ts" }, .code = .usage },
        .{ .args = &.{ "type", "a.ts" }, .code = .usage },
        .{ .args = &.{ "types", "/nonexistent/ez-checker-test/a.ts" }, .code = .failure },
        .{ .args = &.{"--help"}, .code = .ok },
        .{ .args = &.{"--version"}, .code = .ok },
    };
    for (cases) |c| {
        var r = try runCli(c.args);
        defer r.arena.deinit();
        try testing.expectEqual(c.code, r.code);
    }
}

test "types: an import chain past max_import_depth is unresolved, not a stack overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 300;
    var files: std.ArrayList(File) = .empty;
    for (0..n) |i| {
        const name = try std.fmt.allocPrint(a, "/chain/m{d}.ts", .{i});
        const src = if (i + 1 == n)
            "export const v = 1;\n"
        else
            try std.fmt.allocPrint(a, "import {{ v as u }} from \"./m{d}\";\nexport const v = u;\n", .{i + 1});
        try files.append(a, .{ .name = name, .source = src });
    }
    // Deep enough to hit the cap: the head of the chain can't see the `1`.
    var r = try render(files.items, &.{0}, .list);
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.out, "2:14  v : any\n") != null);
    // Within the cap the chain resolves.
    var short = try render(files.items[n - 10 ..], &.{0}, .list);
    defer short.deinit();
    try testing.expect(std.mem.indexOf(u8, short.out, "2:14  v : 1\n") != null);
}

test "types: the disk fallback only reads files under a root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.ts", .data = "export const s = \"secret\";\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/near.ts", .data = "export const n = \"near\";\n" });
    // A symlink inside the project pointing outside it doesn't count.
    try tmp.dir.symLink(io, "../outside/secret.ts", "proj/link.ts", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/main.ts", .data =
        \\import { s } from "../outside/secret";
        \\import { s as t } from "./link";
        \\import { n } from "./near";
        \\
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const proj = try tmp.dir.realPathFileAlloc(io, "proj", a);
    var program = cli.Program.init(a, io, .{});
    try program.addRoot(proj);
    const main_path = try std.fs.path.join(a, &.{ proj, "main.ts" });
    const src = try std.Io.Dir.cwd().readFileAlloc(io, main_path, a, .limited(1 << 20));
    const main = try program.addFile("main.ts", main_path, src);
    var had_errors = false;
    const reports = try cli.reportFiles(a, &program, &.{main}, &had_errors);
    var aw: std.Io.Writer.Allocating = .init(a);
    try cli.writeTypes(&aw.writer, .list, reports);
    try testing.expectEqualStrings(
        \\=== main.ts ===
        \\1:10  s : any
        \\2:15  t : any
        \\3:10  n : "near"
        \\
    , aw.written());
    // Nothing outside the root was even read.
    for (program.files.items) |f| try testing.expect(std.mem.indexOf(u8, f.source, "\"secret\"") == null);
    try testing.expectEqual(@as(usize, 2), program.files.items.len); // main.ts, near.ts
}

var swap_dir: ?std.Io.Dir = null;

fn swapSubForSymlink(real: []const u8) void {
    _ = real;
    const io = testing.io;
    const d = swap_dir.?;
    d.rename("proj/sub", d, "proj/old", io) catch unreachable;
    d.symLink(io, "../outside", "proj/sub", .{}) catch unreachable;
}

/// Types for `proj/main.ts` under `tmp`, with `proj` as the only root.
fn checkProj(a: std.mem.Allocator, tmp: *testing.TmpDir, program: *cli.Program) ![]const u8 {
    const io = testing.io;
    const proj = try tmp.dir.realPathFileAlloc(io, "proj", a);
    try program.addRoot(proj);
    const main_path = try std.fs.path.join(a, &.{ proj, "main.ts" });
    const src = try std.Io.Dir.cwd().readFileAlloc(io, main_path, a, .limited(1 << 20));
    const main = try program.addFile("main.ts", main_path, src);
    var had_errors = false;
    const reports = try cli.reportFiles(a, program, &.{main}, &had_errors);
    var aw: std.Io.Writer.Allocating = .init(a);
    try cli.writeTypes(&aw.writer, .list, reports);
    return aw.written();
}

test "types: a directory swapped for a symlink after the root check is not followed" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/sub");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/sub/a.ts", .data = "export const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/a.ts", .data = "export const a = \"secret\";\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/main.ts", .data = "import { a } from \"./sub/a\";\n" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var program = cli.Program.init(a, io, .{});
    swap_dir = tmp.dir;
    defer swap_dir = null;
    program.after_root_check = swapSubForSymlink;
    const out = try checkProj(a, &tmp, &program);
    try testing.expectEqualStrings("=== main.ts ===\n1:10  a : any\n", out);
    for (program.files.items) |f| try testing.expect(std.mem.indexOf(u8, f.source, "\"secret\"") == null);
}

test "types: imports resolve through a search-only (0311) directory" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/mid");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/mid/a.ts", .data = "export const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/main.ts", .data = "import { a } from \"./mid/a\";\n" });
    // By path: a Dir handle may be O_PATH on Linux, which fchmod rejects.
    try tmp.dir.setFilePermissions(io, "proj/mid", .fromMode(0o311), .{});
    defer tmp.dir.setFilePermissions(io, "proj/mid", .fromMode(0o755), .{}) catch {};

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var program = cli.Program.init(a, io, .{});
    const out = try checkProj(a, &tmp, &program);
    try testing.expectEqualStrings("=== main.ts ===\n1:10  a : 1\n", out);
}

test "output: control bytes are escaped in text, invalid UTF-8 replaced in JSON" {
    const files = [_]File{.{ .name = "/p/c.ts", .source = "const s = \"\x1b[31m\xff\";\n" }};
    var text = try render(&files, &.{0}, .baseline);
    defer text.deinit();
    try testing.expect(std.mem.indexOfScalar(u8, text.out, 0x1b) == null);
    try testing.expect(std.mem.indexOf(u8, text.out, "\\x1b[31m") != null);
    var json = try render(&files, &.{0}, .json);
    defer json.deinit();
    try testing.expect(std.unicode.utf8ValidateSlice(json.out));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json.out, .{});
    defer parsed.deinit();
}

/// Write `files` under a fresh temp dir; returns its real path.
fn tmpProject(tmp: *testing.TmpDir, a: std.mem.Allocator, files: []const File) ![]const u8 {
    const io = testing.io;
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f.name, .data = f.source });
    return tmp.dir.realPathFileAlloc(io, ".", a);
}

test "run: error paths (bad location, bad --root, binary file, size limits)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two ~0.7 MiB files: each fits in 1 MiB, both together don't.
    const big = try a.alloc(u8, 700 * 1024);
    for (big, 0..) |*c, i| c.* = if (i % 64 == 63) '\n' else '/';
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "ok.ts", .source = "const x = 1;\n" },
        .{ .name = "bin.ts", .source = "\x7fELF\x00\x00\x01" },
        .{ .name = "big1.ts", .source = big },
        .{ .name = "big2.ts", .source = big },
    });
    const ok = try std.fs.path.join(a, &.{ dir, "ok.ts" });
    const Case = struct { args: []const []const u8, code: cli.ExitCode, err: []const u8 };
    const cases = [_]Case{
        .{ .args = &.{ "type", try std.fmt.allocPrint(a, "{s}:99:1", .{ok}) }, .code = .usage, .err = "is outside the file" },
        .{ .args = &.{ "type", try std.fmt.allocPrint(a, "{s}:1:999", .{ok}) }, .code = .usage, .err = "is outside the file" },
        .{ .args = &.{ "type", try std.fmt.allocPrint(a, "{s}:x:1", .{ok}) }, .code = .usage, .err = "expected <file>:<line>:<col>" },
        .{ .args = &.{ "type", try std.fmt.allocPrint(a, "{s}:0:1", .{ok}) }, .code = .usage, .err = "expected <file>:<line>:<col>" },
        .{ .args = &.{ "type", ok }, .code = .usage, .err = "expected <file>:<line>:<col>" },
        .{ .args = &.{ "types", "--root", "/nonexistent/ez-checker-test", ok }, .code = .usage, .err = "is not an accessible directory" },
        .{ .args = &.{ "types", "--root" }, .code = .usage, .err = "--root needs a directory" },
        .{ .args = &.{ "types", try std.fs.path.join(a, &.{ dir, "bin.ts" }) }, .code = .failure, .err = "binary file" },
        .{ .args = &.{ "types", "--max-file-size=0", ok }, .code = .usage, .err = "expected a positive number" },
        .{ .args = &.{ "types", "--max-total-size", "lots", ok }, .code = .usage, .err = "expected a positive number" },
        .{ .args = &.{ "types", "--max-file-size", "1", try std.fs.path.join(a, &.{ dir, "big1.ts" }) }, .code = .ok, .err = "" },
        .{ .args = &.{ "types", "--max-total-size=1", try std.fs.path.join(a, &.{ dir, "big1.ts" }), try std.fs.path.join(a, &.{ dir, "big2.ts" }) }, .code = .failure, .err = "total input exceeds --max-total-size" },
    };
    for (cases) |c| {
        var r = try runCli(c.args);
        defer r.arena.deinit();
        testing.expectEqual(c.code, r.code) catch |e| {
            std.debug.print("args {s}: stderr {s}\n", .{ c.args[c.args.len - 1], r.err });
            return e;
        };
        try testing.expect(std.mem.indexOf(u8, r.err, c.err) != null);
    }
}

test "run: --max-file-size refuses a larger file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 1024 * 1024 + 1);
    @memset(big, '\n');
    const dir = try tmpProject(&tmp, a, &.{.{ .name = "big.ts", .source = big }});
    var r = try runCli(&.{ "types", "--max-file-size", "1", try std.fs.path.join(a, &.{ dir, "big.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "larger than --max-file-size") != null);
}

test "run: an import whose letter case differs from the file on disk is an error" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "util.ts", .source = "export const u = 1;\n" },
        .{ .name = "main.ts", .source = "import { u } from \"./Util\";\nimport { u as v } from \"./util\";\n" },
        .{ .name = "good.ts", .source = "import { u } from \"./util\";\n" },
    });
    // Only a case-insensitive file system resolves `./Util` at all.
    _ = tmp.dir.statFile(io, "UTIL.TS", .{}) catch return error.SkipZigTest;
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "main.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "import \"./Util\"") != null);
    try testing.expect(std.mem.indexOf(u8, r.err, "import \"./util\"") == null);
    var g = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "good.ts" }) });
    defer g.arena.deinit();
    try testing.expectEqual(cli.ExitCode.ok, g.code);
}

test "run: an import of an oversize or binary file is reported, exit 1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 1024 * 1024 + 1);
    @memset(big, '\n');
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "big.ts", .source = big },
        .{ .name = "bin.ts", .source = "\x7fELF\x00\x00\x01" },
        .{ .name = "a.ts", .source = "import { x } from \"./big\";\n" },
        .{ .name = "b.ts", .source = "import { x } from \"./bin\";\n" },
    });
    var r1 = try runCli(&.{ "types", "--max-file-size", "1", try std.fs.path.join(a, &.{ dir, "a.ts" }) });
    defer r1.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r1.code);
    try testing.expect(std.mem.indexOf(u8, r1.err, "larger than --max-file-size") != null);
    var r2 = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "b.ts" }) });
    defer r2.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r2.code);
    try testing.expect(std.mem.indexOf(u8, r2.err, "binary file") != null);
}

test "run: an import through a symlink with a differently-cased target is not a case error" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "d");
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "d/X.ts", .source = "export const u = 1;\n" },
        .{ .name = "main.ts", .source = "import { u } from \"./x\";\n" },
    });
    tmp.dir.symLink(io, "d/X.ts", "x.ts", .{}) catch return error.SkipZigTest;
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "main.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.ok, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "letter case") == null);
}

test "run: size flags take plain digits only; an entry named twice is read once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 700 * 1024);
    for (big, 0..) |*c, i| c.* = if (i % 64 == 63) '\n' else '/';
    const dir = try tmpProject(&tmp, a, &.{.{ .name = "m.ts", .source = big }});
    const m = try std.fs.path.join(a, &.{ dir, "m.ts" });
    for ([_][]const u8{ "--max-file-size=+5", "--max-total-size=1_0", "--max-total-size=99999999999" }) |flag| {
        var r = try runCli(&.{ "types", flag, m });
        defer r.arena.deinit();
        try testing.expectEqual(cli.ExitCode.usage, r.code);
    }
    var r = try runCli(&.{ "types", "--max-total-size=1", m, m });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.ok, r.code);
}

test "run: an entry file that is not a regular file is refused" {
    var r = try runCli(&.{ "types", "/dev/null" });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "not a regular file") != null);
}

fn makeFifo(a: std.mem.Allocator, path: []const u8) !void {
    const z = try a.dupeSentinel(u8, path, 0);
    switch (builtin.os.tag) {
        .linux => {
            const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, z, std.os.linux.S.IFIFO | 0o600, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
        },
        .macos => if (darwin_mkfifo(z, 0o600) != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const darwin_mkfifo = if (builtin.os.tag == .macos) mkfifo else undefined;

test "run: an import of a FIFO is reported without blocking, exit 1 (#62)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpProject(&tmp, a, &.{.{ .name = "a.ts", .source = "import { x } from \"./p\";\n" }});
    try makeFifo(a, try std.fs.path.join(a, &.{ dir, "p.ts" }));
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "a.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "not a regular file") != null);
    // An entry FIFO with no writer: the open must not block either.
    var r2 = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "p.ts" }) });
    defer r2.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r2.code);
    try testing.expect(std.mem.indexOf(u8, r2.err, "not a regular file") != null);
}

test "run: an import of an unreadable file is reported with its error, exit 1 (#62)" {
    const root = switch (builtin.os.tag) {
        .linux => std.os.linux.geteuid() == 0,
        .macos => std.c.geteuid() == 0,
        else => return error.SkipZigTest,
    };
    if (root) return error.SkipZigTest; // root reads a mode-000 file
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "u.ts", .source = "export const a = 1;\n" },
        .{ .name = "m.ts", .source = "import { a } from \"./u\";\nconst b = a;\n" },
    });
    try tmp.dir.setFilePermissions(testing.io, "u.ts", .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(testing.io, "u.ts", .fromMode(0o644), .{}) catch {};
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "m.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.failure, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "u.ts, which was not read: AccessDenied") != null);
}

test "output: bidi marks, zero-width characters and line separators are escaped in text (#62)" {
    const files = [_]File{.{ .name = "/p/z.ts", .source = "const s = \"a\u{200e}\u{200f}\u{061c}\u{200b}\u{200c}\u{200d}\u{2028}\u{2029}\u{feff}b\";\n" }};
    var text = try render(&files, &.{0}, .baseline);
    defer text.deinit();
    for ([_][]const u8{ "200e", "200f", "061c", "200b", "200c", "200d", "2028", "2029", "feff" }) |hex| {
        var buf: [16]u8 = undefined;
        const esc = try std.fmt.bufPrint(&buf, "\\u{{{s}}}", .{hex});
        try testing.expect(std.mem.indexOf(u8, text.out, esc) != null);
        const cp = try std.fmt.parseInt(u21, hex, 16);
        var raw: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, &raw);
        try testing.expect(std.mem.indexOf(u8, text.out, raw[0..n]) == null);
    }
}

test "run: an import naming a directory falls through to its index file (#69)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "x.js");
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "x.js/index.ts", .source = "export const n = 1;\n" },
        .{ .name = "m.ts", .source = "import { n } from \"./x.js\";\nconst k = n;\n" },
    });
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "m.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.ok, r.code);
    try testing.expect(std.mem.indexOf(u8, r.err, "not a regular file") == null);
    try testing.expect(std.mem.indexOf(u8, r.out, "k : 1") != null);
}

test "output: other invisible format characters and tags are escaped in text (#69)" {
    const cps = [_]u21{ 0x00ad, 0x034f, 0x115f, 0x1160, 0x180e, 0x2060, 0x2064, 0x3164, 0xfe00, 0xfe0f, 0xfff9, 0xfffb, 0xe0000, 0xe0041, 0xe007f, 0x0600, 0x06dd, 0x070f, 0x0890, 0x08e2, 0x206a, 0x206f, 0x110bd, 0x13430, 0x1bca0, 0x1d173, 0x1d17a, 0xe0100, 0xe01ef };
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator, "const s = \"a");
    for (cps) |cp| {
        var raw: [4]u8 = undefined;
        try src.appendSlice(testing.allocator, raw[0..try std.unicode.utf8Encode(cp, &raw)]);
    }
    try src.appendSlice(testing.allocator, "b\";\n");
    const files = [_]File{.{ .name = "/p/f.ts", .source = src.items }};
    var text = try render(&files, &.{0}, .baseline);
    defer text.deinit();
    for (cps) |cp| {
        var buf: [16]u8 = undefined;
        const esc = try std.fmt.bufPrint(&buf, "\\u{{{x:0>4}}}", .{cp});
        try testing.expect(std.mem.indexOf(u8, text.out, esc) != null);
    }
}

test "output: a plain non-ASCII letter is not escaped in text" {
    const files = [_]File{.{ .name = "/p/e.ts", .source = "const s = \"caf\u{00e9}\";\n" }};
    var text = try render(&files, &.{0}, .baseline);
    defer text.deinit();
    try testing.expect(std.mem.indexOf(u8, text.out, "caf\u{00e9}") != null);
    try testing.expect(std.mem.indexOf(u8, text.out, "\\u{00e9}") == null);
}

test "output: C1 controls and bidi overrides are escaped in text" {
    const files = [_]File{.{ .name = "/p/c.ts", .source = "const s = \"a\u{202e}b\u{0085}c\u{2066}\";\n" }};
    var text = try render(&files, &.{0}, .baseline);
    defer text.deinit();
    try testing.expect(std.mem.indexOf(u8, text.out, "\u{202e}") == null);
    try testing.expect(std.mem.indexOf(u8, text.out, "\u{0085}") == null);
    try testing.expect(std.mem.indexOf(u8, text.out, "\\u{202e}") != null);
    // An invalid lead byte must not swallow an ESC after it.
    const bad = [_]File{.{ .name = "/p/d.ts", .source = "const s = \"\xe2\x1b[31m\x9b\";\n" }};
    var t2 = try render(&bad, &.{0}, .baseline);
    defer t2.deinit();
    try testing.expect(std.mem.indexOfScalar(u8, t2.out, 0x1b) == null);
    try testing.expect(std.mem.indexOfScalar(u8, t2.out, 0x9b) == null);
}

/// `cli.run` on a 2 MiB thread, whose stack a 1,000-link declaration chain
/// uses up in Debug.  A null `err` is a stderr that fails every write.
fn runOnSmallStack(a: std.mem.Allocator, args: []const []const u8, err: ?*std.Io.Writer.Allocating) ![]const u8 {
    const Job = struct {
        fn go(gpa: std.mem.Allocator, argv: []const []const u8, o: *std.Io.Writer, e: *std.Io.Writer, res: *anyerror!cli.ExitCode) void {
            res.* = cli.run(gpa, testing.io, argv, o, e);
        }
    };
    var out: std.Io.Writer.Allocating = .init(a);
    var failing: std.Io.Writer = .failing;
    var res: anyerror!cli.ExitCode = .failure;
    const th = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, Job.go, .{
        a, args, &out.writer, if (err) |e| &e.writer else &failing, &res,
    });
    th.join();
    try testing.expectEqual(.ok, try res);
    return out.written();
}

test "run: one stack note per file, and a failed stderr write loses nothing" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dep_src: std.ArrayList(u8) = .empty;
    try dep_src.appendSlice(a, "x999;\nvar x0 = 1;\n");
    for (1..1000) |i| try dep_src.print(a, "var x{d} = x{d};\n", .{ i, i - 1 });
    try dep_src.appendSlice(a, "export class T { v = x999 }\n");
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "dep.ts", .source = dep_src.items },
        .{ .name = "main.ts", .source = "import { T } from './dep'; declare const t: T; t.v;" },
    });
    const dep = try std.fs.path.join(a, &.{ dir, "dep.ts" });
    const main_file = try std.fs.path.join(a, &.{ dir, "main.ts" });
    const at_dep = try std.fmt.allocPrint(a, "{s}:1:1", .{dep});

    // Named, imported, and both (checked once each way): always one note.
    const cases = [_]struct { args: []const []const u8, count: []const u8 }{
        .{ .args = &.{ "types", "--json", dep }, .count = "1 time" },
        .{ .args = &.{ "type", "--json", at_dep }, .count = "1 time" },
        .{ .args = &.{ "types", "--json", main_file }, .count = "1 time" },
        .{ .args = &.{ "types", "--json", main_file, dep }, .count = "2 times" },
    };
    for (cases) |case| {
        var err: std.Io.Writer.Allocating = .init(a);
        const out = try runOnSmallStack(a, case.args, &err);
        const note = try std.fmt.allocPrint(a, "dep.ts: note: type results are incomplete (checker stack limit hit {s})\n", .{case.count});
        try testing.expect(std.mem.endsWith(u8, err.written(), note));
        try testing.expectEqual(1, std.mem.count(u8, err.written(), "\n"));
        try testing.expect(out.len > 0);
        try testing.expectEqualStrings(out, try runOnSmallStack(a, case.args, null));
    }
}

test "a dependency is parsed only while enough of the budget is left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Typing the last link first cuts the chain at its deep end, and only
    // then, still deep, asks for the first `t.v`.
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "import { T } from './dep';\ndeclare const t: T;\nt.v;\nvar x0 = [1];\n");
    for (1..1200) |i| try src.print(a, "var x{d} = [x{d}, t.v];\n", .{ i, i - 1 });
    var program = cli.Program.init(a, null, .{});
    const main_file = try program.addFile("main.ts", "/p/main.ts", src.items);
    _ = try program.addFile("dep.ts", "/p/dep.ts", "export interface T { v: number }");
    const u = try program.analyze(main_file);
    u.checker.checker_opts.max_stack_bytes = 512 * 1024;
    var first: ?u32 = null;
    var last: ?u32 = null;
    for (0..@intCast(u.ast.nodes.len)) |i| {
        const tag = u.ast.nodeTag(@fromBackingInt(@intCast(i)));
        if (tag == .member_expr and first == null) first = @intCast(i);
        if (tag == .array_literal) last = @intCast(i);
    }

    _ = u.checker.typeOf(@fromBackingInt(last.?));
    try testing.expectEqual(0, program.deps.count());
    const cut = u.checker.depthLimitStatus();
    try testing.expect(cut.incomplete());

    // A query with room loads it, and adds no cut.
    const ty = u.checker.typeOf(@fromBackingInt(first.?));
    try testing.expectEqualStrings("number", try u.checker.typeToString(ty));
    try testing.expectEqual(1, program.deps.count());
    try testing.expectEqual(cut, u.checker.depthLimitStatus());
}

test "run: a cut in an import cycle is not kept by the files waiting on it" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `p` is first asked for at the deep end of the chain, where `c.ts` is not
    // parsed for `a.ts`'s `u`; `s` is asked for again with room.
    var main_src: std.ArrayList(u8) = .empty;
    try main_src.appendSlice(a, "w;\nx15;\ns;\nvar x0 = p;\n");
    for (1..16) |i| try main_src.print(a, "var x{d} = [x{d}];\n", .{ i, i - 1 });
    try main_src.appendSlice(a, "import { p, s, w } from './a';\n");
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "c.ts", .source = "export interface T { v: number }\n" },
        .{ .name = "a.ts", .source = "import { q, one } from './b'; import { T } from './c'; declare const u: T;\n" ++
            "export const w = one; export const r = u.v; export const p = q; export const s = u.v;\n" },
        .{ .name = "b.ts", .source = "import { r } from './a'; export const one = 1; export const q = r;\n" },
        .{ .name = "main.ts", .source = main_src.items },
    });
    var err: std.Io.Writer.Allocating = .init(a);
    const out = try runOnSmallStack(a, &.{ "types", try std.fs.path.join(a, &.{ dir, "main.ts" }) }, &err);
    // The chain did reach the dependencies with too little room.
    try testing.expect(err.written().len > 0);
    try testing.expect(std.mem.indexOf(u8, out, "s : number") != null);
    try testing.expect(std.mem.indexOf(u8, out, "s : any") == null);
}

test "a cut in a dependency of a dependency is not kept by the importer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // At some depths the chain's deep end asks for `v` with room enough for
    // `a.ts` but not for `b.ts` behind it.
    for (1..160) |depth| {
        var run = std.heap.ArenaAllocator.init(testing.allocator);
        defer run.deinit();
        const a = run.allocator();
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "import { v } from './a';\nvar x0 = [v];\n");
        for (1..depth + 1) |i| try src.print(a, "var x{d} = [x{d}, v];\n", .{ i, i - 1 });
        var program = cli.Program.init(a, null, .{});
        const main_file = try program.addFile("main.ts", "/p/main.ts", src.items);
        _ = try program.addFile("a.ts", "/p/a.ts", "import { w } from './b';\nexport const v = { n: w, k: 1 };");
        _ = try program.addFile("b.ts", "/p/b.ts", "export const w = [1];");
        const u = try program.analyze(main_file);
        u.checker.checker_opts.max_stack_bytes = 512 * 1024;
        var first: ?u32 = null;
        var last: ?u32 = null;
        for (0..@intCast(u.ast.nodes.len)) |i| {
            if (u.ast.nodeTag(@fromBackingInt(@intCast(i))) != .array_literal) continue;
            if (first == null) first = @intCast(i);
            last = @intCast(i);
        }
        _ = u.checker.typeOf(@fromBackingInt(last.?));
        const ty = u.checker.typeOf(@fromBackingInt(first.?));
        testing.expectEqualStrings("{ n: number[]; k: number; }[]", try u.checker.typeToString(ty)) catch |e| {
            std.debug.print("depth {d}, hits {d}\n", .{ depth, u.checker.depthLimitStatus().hits });
            return e;
        };
    }
}

test "a dependency first asked after a cut does not keep what it reads from it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `d` is cut in `b.ts`, which only then asks `c.ts` for `y`; `c.ts` asks
    // back for that same `d`.
    var b_src: std.ArrayList(u8) = .empty;
    try b_src.appendSlice(a, "import { y } from './c';\nvar x0 = [1];\n");
    for (1..30) |i| try b_src.print(a, "var x{d} = [x{d}];\n", .{ i, i - 1 });
    try b_src.appendSlice(a, "export const d = x29;\nexport const x = [d, y];\n");
    var program = cli.Program.init(a, null, .{});
    const main_file = try program.addFile("main.ts", "/p/main.ts", "import { x } from './b';\nimport { y } from './c';\n[x];\n[y];\n");
    _ = try program.addFile("b.ts", "/p/b.ts", b_src.items);
    _ = try program.addFile("c.ts", "/p/c.ts", "import { d } from './b';\nexport const y = d;");
    const u = try program.analyze(main_file);
    u.checker.checker_opts.max_stack_bytes = 512 * 1024;
    var arrays: [2]u32 = undefined;
    var n: usize = 0;
    for (0..@intCast(u.ast.nodes.len)) |i| {
        if (u.ast.nodeTag(@fromBackingInt(@intCast(i))) != .array_literal) continue;
        arrays[n] = @intCast(i);
        n += 1;
    }
    _ = u.checker.typeOf(@fromBackingInt(arrays[0]));
    try testing.expect(program.deps.get("/p/b.ts").?.?.checker.depthLimitStatus().incomplete());
    try testing.expect(program.deps.get("/p/c.ts") != null);

    u.checker.checker_opts.max_stack_bytes = null;
    const ty = u.checker.typeOf(@fromBackingInt(arrays[1]));
    // 30 arrays around `number`, inside `[y]`.
    var elem = ty;
    var levels: usize = 0;
    while (u.checker.store.get(elem).kind == .array_t) : (levels += 1) elem = u.checker.store.idsOf(u.checker.store.get(elem).list_data)[0];
    try testing.expectEqualStrings("number", try u.checker.typeToString(elem));
    try testing.expectEqual(31, levels);
}

fn expectRows(out: []const u8, rows: []const []const u8) !void {
    for (rows) |row| {
        const want = try std.fmt.allocPrint(testing.allocator, "  {s}\n", .{row});
        defer testing.allocator.free(want);
        testing.expect(std.mem.indexOf(u8, out, want) != null) catch |e| {
            std.debug.print("missing row `{s}` in:\n{s}", .{ row, out });
            return e;
        };
    }
}

test "types: global augmentations in other files merge into the global interfaces" {
    const files = [_]File{
        .{ .name = "/proj/main.ts", .source =
        \\declare const n: number, a: string[], d: Date, m: Map<string, number>, g: Shared;
        \\const r1 = n.zz();
        \\const r2 = a.second();
        \\const r3 = d.dz();
        \\const r4 = m.mz();
        \\const r5 = g.a;
        \\const r6 = g.b;
        \\const r7 = n.both;
        \\const r8 = n.nope;
        \\const r9 = a.nope;
        \\
        },
        .{ .name = "/proj/aug.ts", .source =
        \\export {};
        \\declare global {
        \\    interface Number { zz(): boolean; both(x: number): number }
        \\    interface Array<T> { second(): T }
        \\    interface Date { dz(): number }
        \\    interface Map<K, V> { mz(): V }
        \\    interface Shared { b: string }
        \\}
        \\
        },
        .{ .name = "/proj/script.d.ts", .source =
        \\interface Number { both(x: string): string }
        \\interface Shared { a: number }
        \\
        },
    };
    var r = try render(&files, &.{0}, .list);
    defer r.deinit();
    try expectRows(r.out, &.{
        "r1 : boolean",
        "r2 : string",
        "r3 : number",
        "r4 : number",
        "r5 : number",
        "r6 : string",
        "r7 : { (x: number): number; (x: string): string; }",
        "r8 : any",
        "r9 : any",
    });
}

test "types: a module's interface in another file augments nothing" {
    const files = [_]File{
        .{ .name = "/proj/main.ts", .source = "declare const n: number;\nconst r1 = n.zz;\n" },
        .{ .name = "/proj/other.ts", .source = "export {};\ninterface Number { zz: 1 }\n" },
    };
    var r = try render(&files, &.{0}, .list);
    defer r.deinit();
    try expectRows(r.out, &.{"r1 : any"});
}

test "run: augmentations reached only through imports and references count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpProject(&tmp, a, &.{
        .{ .name = "main.ts", .source = "/// <reference path=\"ref.d.ts\" />\nimport \"./mid\";\ndeclare const n: number;\nconst r1 = n.viaImport;\nconst r2 = n.viaRef;\n" },
        .{ .name = "mid.ts", .source = "import \"./aug\";\n" },
        .{ .name = "aug.ts", .source = "export {};\ndeclare global { interface Number { viaImport: 1 } }\n" },
        .{ .name = "ref.d.ts", .source = "interface Number { viaRef: 2 }\n" },
    });
    var r = try runCli(&.{ "types", try std.fs.path.join(a, &.{ dir, "main.ts" }) });
    defer r.arena.deinit();
    try testing.expectEqual(cli.ExitCode.ok, r.code);
    try expectRows(r.out, &.{ "r1 : 1", "r2 : 2" });
}

test "types: a generic method augmented in another file keeps its signature" {
    const files = [_]File{
        .{ .name = "/proj/main.ts", .source = "declare const s: string;\nconst r1 = s.g;\nconst r2 = s.g(\"hm\");\n" },
        .{ .name = "/proj/aug.ts", .source = "export {};\ndeclare global { interface String { g<T>(x: T): T } }\n" },
    };
    var r = try render(&files, &.{0}, .list);
    defer r.deinit();
    // The call's type argument isn't inferred across files: a gap, not `T`.
    try expectRows(r.out, &.{ "r1 : <T>(x: T) => T", "r2 : any" });
}
