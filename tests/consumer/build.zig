const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const checker = b.dependency("ez_checker", .{
        .target = target,
        .optimize = optimize,
    }).module("ez-checker");

    const smoke = b.createModule(.{
        .root_source_file = b.path("smoke.zig"),
        .target = target,
        .optimize = optimize,
    });
    smoke.addImport("ez_checker", checker);
    // Checker.init takes parser types, so use the checker's own parser module.
    smoke.addImport("es_parser", checker.import_table.get("es_parser").?);
    const tests = b.addTest(.{ .root_module = smoke });
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
}
