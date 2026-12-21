const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    // Human review decisions record the build that showed them.
    const options = b.addOptions();
    options.addOption([]const u8, "revision", b.option([]const u8, "revision", "Commit recorded with human review decisions") orelse gitRevision(b));
    module.addOptions("build_options", options);
    b.installArtifact(b.addExecutable(.{ .name = "talos", .root_module = module }));
    const tests = b.addTest(.{ .root_module = module });
    const run_tests = b.addRunArtifact(tests);
    // Tests exercise the host's Git, SQLite and subprocess behavior.
    run_tests.has_side_effects = true;
    b.step("test", "Run the Talos tests").dependOn(&run_tests.step);
}

fn gitRevision(b: *std.Build) []const u8 {
    // The configuration cache cannot track HEAD changes read through git.
    b.graph.poisonCache();
    return switch (b.runFallible(&.{ "git", "-C", b.root.toString(b.allocator) catch ".", "rev-parse", "HEAD" }, .{ .stderr_behavior = .ignore })) {
        .success => |output| std.mem.trim(u8, output, " \t\r\n"),
        else => "unknown",
    };
}
