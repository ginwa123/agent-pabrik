const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const kabelweb_dep = b.dependency("kabelweb", .{
        .target = target,
        .optimize = optimize,
    });

    // `-Dsqlite-vendor=true` compiles ruangsql's vendored amalgamation instead of
    // linking a system libsqlite3 — the path Windows always takes, and the one CI
    // exercises so the amalgamation is proven to compile here too.
    const sqlite_vendor = b.option(bool, "sqlite-vendor", "Compile the vendored sqlite3 amalgamation instead of linking system sqlite3") orelse false;

    const databases_dep = b.dependency("databases", .{
        .target = target,
        .optimize = optimize,
        .db_used = "sqlite",
        .@"sqlite-vendor" = sqlite_vendor,
    });

    const mod = b.addModule("agent_pabrik", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kabelweb", .module = kabelweb_dep.module("kabelweb") },
            .{ .name = "databases", .module = databases_dep.module("databases") },
        },
    });

    const exe = b.addExecutable(.{
        .name = "agent-pabrik",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "agent_pabrik", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the agent-pabrik CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring") orelse "";
    const test_filters: []const []const u8 = if (test_filter.len > 0) &.{test_filter} else &.{};
    const mod_tests = b.addTest(.{ .root_module = mod, .filters = test_filters });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module, .filters = test_filters });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run the behaviour test suite");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const zginlint_dep = b.dependency("zginlint", .{ .target = target, .optimize = optimize });
    const zginlint_exe = zginlint_dep.artifact("zginlint");

    const zginlint_step = b.step("zginlint", "Install the pinned zginlint CLI into zig-out/bin");
    const install_zginlint = b.addInstallArtifact(zginlint_exe, .{});
    zginlint_step.dependOn(&install_zginlint.step);

    const lint = b.addRunArtifact(zginlint_exe);
    lint.setCwd(b.path("."));
    lint.addArgs(&.{ "--max-comment-lines", "1", "src", "build.zig" });
    lint.has_side_effects = true;
    const check_step = b.step("zginlint:check", "Lint src + build.zig (zero findings)");
    check_step.dependOn(&lint.step);
}
