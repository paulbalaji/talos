const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    b.installArtifact(b.addExecutable(.{ .name = "talos", .root_module = module }));
    const tests = b.addTest(.{ .root_module = module });
    const run_tests = b.addRunArtifact(tests);
    // Tests exercise the host's Git, SQLite and subprocess behavior.
    run_tests.has_side_effects = true;
    b.step("test", "Run the Talos tests").dependOn(&run_tests.step);
}
