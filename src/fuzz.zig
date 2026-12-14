//! Fuzz harness for the full lex → parse → semantic → type-check pipeline.
//!
//! Three entry points, all backed by the same `checkBytes` core:
//!
//!   1. `test "fuzz smoke"` — runs each seed once under `zig build test`.
//!      No server, no instrumentation, just crash-free confirmation.
//!
//!   2. `pub fn main()` — reads stdin and analyses it.  Used with AFL++:
//!        afl-fuzz -i corpus/ -o findings/ -- ./fuzz-ez
//!      Build:  zig build fuzz
//!
//!   3. `LLVMFuzzerTestOneInput` export — libfuzzer entry point.
//!      Build:  zig build fuzz-libfuzzer
//!      Run:    ./fuzz-ez-libfuzzer corpus/

const std = @import("std");
const parser = @import("es_parser");
const Checker = @import("checker.zig").Checker;

// ── Seeds ──────────────────────────────────────────────────────────────
// Representative JS/TS snippets covering major type inference paths.
pub const seeds: []const []const u8 = &.{
    // Literals
    "42;",
    "'hello';",
    "true; false;",
    "null; undefined;",
    // Declarations
    "const x: number = 1; x;",
    "let s: string = 'hi'; s;",
    "var b: boolean = true; b;",
    // Functions
    "function f(x: number): number { return x + 1; }",
    "const arrow = (a: string, b: string) => a + b;",
    "function opt(x?: number) { return x; }",
    "function rest(...args: string[]) { return args; }",
    // Objects and classes
    "const obj = { a: 1, b: 'x' }; obj.a;",
    "class Foo { x: number = 0; get val() { return this.x; } }",
    "class Bar extends Foo { y: string = ''; }",
    // Generics
    "function id<T>(x: T): T { return x; }",
    "type Box<T> = { value: T };",
    // Unions and intersections
    "type U = string | number; const x: U = 1;",
    "type I = { a: number } & { b: string };",
    // Enums
    "enum Dir { Up = 0, Down = 1 } Dir.Up;",
    "const enum Color { Red, Green, Blue }",
    // Control flow
    "function f(x: string | number) { if (typeof x === 'string') { x; } }",
    "function g(x: number | null) { if (x !== null) { x; } }",
    // Pathological / error-recovery inputs
    "",
    "   \n\t  ",
    "this is not typescript at all !!!",
    "function f() { { { { { { {} } } } } } }",
    "const x = ;",
    "class {}",
    "=> =>",
    "<></>",
    // Long left-leaning chains, which used to overflow the checker's stack.
    binder_binary_expression_stress,
};

/// The body shared by the TypeScript corpus's
/// `binderBinaryExpressionStress.ts` and `binderBinaryExpressionStressJs.ts`:
/// a 1,500-term numeric `+` chain and a 4,954-term string concatenation.
const binder_binary_expression_stress: []const u8 = blk: {
    @setEvalBranchQuota(10_000_000);
    const caps_head = ";\n\nvar caps = \n";
    const caps_term = "'' +\n";
    const caps_tail = "'';\n";
    const caps_terms = 4953;
    var len: usize = 1; // "0"
    for (1..1500) |i| len += std.fmt.count(" + {d}", .{i});
    len += caps_head.len + caps_terms * caps_term.len + caps_tail.len;
    var buf: [len]u8 = undefined;
    buf[0] = '0';
    var w: usize = 1;
    for (1..1500) |i| w += (std.fmt.bufPrint(buf[w..], " + {d}", .{i}) catch unreachable).len;
    @memcpy(buf[w..][0..caps_head.len], caps_head);
    w += caps_head.len;
    for (0..caps_terms) |_| {
        @memcpy(buf[w..][0..caps_term.len], caps_term);
        w += caps_term.len;
    }
    @memcpy(buf[w..][0..caps_tail.len], caps_tail);
    const final = buf;
    break :blk &final;
};

// ── Core ───────────────────────────────────────────────────────────────
/// Run the full pipeline on `src` bytes.  Returns without reporting
/// findings — the caller only cares whether the pipeline crashes or leaks.
pub fn checkBytes(gpa: std.mem.Allocator, src: []const u8) !void {
    var lex_result = try parser.Lexer.tokenize(gpa, src);
    defer lex_result.deinit(gpa);
    var tokens = lex_result.tokens;

    var ast_result = try parser.Parser.parseWithLanguage(gpa, src, tokens.slice(), .ts, true);
    defer ast_result.deinit(gpa);

    var sem = try parser.semantic.SemanticAnalyzer.analyzeWithOptions(gpa, &ast_result, .{
        .is_module = true,
        .build_parents = true,
    });
    defer sem.deinit(gpa);

    // Drive type inference over every node so all code paths are exercised.
    // Twice, on fresh checkers: in node order, then in reverse.  A node's
    // operands usually have lower indices than the node, so the forward sweep
    // mostly types bottom-up; the reverse sweep queries outer expressions
    // first and makes them recurse into uncached operands, the way a lint
    // rule asking about one expression does.
    {
        var checker = try Checker.init(gpa, &ast_result, &sem, .{});
        defer checker.deinit();
        var i: u32 = 1;
        while (i < ast_result.nodes.len) : (i += 1) {
            _ = checker.typeOf(@enumFromInt(i));
        }
    }
    {
        var checker = try Checker.init(gpa, &ast_result, &sem, .{});
        defer checker.deinit();
        var i: u32 = @intCast(ast_result.nodes.len);
        while (i > 1) {
            i -= 1;
            _ = checker.typeOf(@enumFromInt(i));
        }
    }
}

// ── Entry point 1: smoke test ──────────────────────────────────────────
test "fuzz smoke: seeds do not crash the type-check pipeline" {
    const gpa = std.testing.allocator;
    // Still on an arena: es_parser 0.2.14 leaks diagnostics emitted during
    // speculative TS parses (`parseTsTypeAssertion`), which some seeds hit.
    // Checker leaks are caught by the #26 test below, on testing.allocator.
    for (seeds) |seed| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        checkBytes(arena.allocator(), seed) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
    }
}

test "checker frees every computed type name (#26)" {
    // Each source hit a gpa-allocated name the store borrowed and never freed.
    const cases = [_][]const u8{
        "class A { x = 1 } const a = new A(); a.x;",
        "const b = -0x1_0n; const c = 1_000n; const d = 0b101n;",
        "const t = `a${1 + 1}b${2}`; const u = `x${t}`;",
        "const e = '\\u{1F600}';",
        "type P = Partial<{ a: number }>; declare const p: P; p;",
        "function f<T>(x: T): T; function f<T, U>(x: T, y: U): U; function f(x: any, y?: any) { return x; } f(1);",
    };
    for (cases) |src| try checkBytes(std.testing.allocator, src);
}

// ── Entry point 2: stdin reader (AFL++ / honggfuzz / manual) ───────────
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var buf: [65536]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &buf);
    const raw = stdin_reader.interface.allocRemaining(gpa, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory, error.StreamTooLong => return,
        else => return err,
    };
    defer gpa.free(raw);

    checkBytes(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return,
        else => return err,
    };
}

// ── Entry point 3: libfuzzer ───────────────────────────────────────────
export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) i32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    checkBytes(arena.allocator(), data[0..size]) catch {};
    return 0;
}
