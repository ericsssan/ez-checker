const std = @import("std");
const ez = @import("ez_checker");
const parser = @import("es_parser");

test "consume ez-checker and infer an expression type" {
    const gpa = std.testing.allocator;
    const src = "const x: number = 1; x;";
    var lex = try parser.Lexer.tokenize(gpa, src);
    defer lex.deinit(gpa);
    var tokens = lex.tokens;
    var ast = try parser.Parser.parseWithLanguage(gpa, src, tokens.slice(), .ts, true);
    defer ast.deinit(gpa);
    var sem = try parser.semantic.SemanticAnalyzer.analyzeWithOptions(gpa, &ast, .{
        .is_module = true,
        .build_parents = true,
    });
    defer sem.deinit(gpa);
    var checker = try ez.Checker.init(gpa, &ast, &sem, .{});
    defer checker.deinit();

    for (1..ast.nodes.len) |i| {
        const node: parser.ast.NodeIndex = @fromBackingInt(@intCast(i));
        if (ast.nodeTag(node) == .identifier and ast.nodeSpan(node).start == src.len - 2) {
            try std.testing.expectEqual(ez.types.ID_NUMBER, checker.typeOf(node));
            return;
        }
    }
    return error.ExpressionIdentifierMissing;
}
