// agent-pabrik-ui: a desktop chat window for the agent-pabrik backend. One binary, one test step, one lint gate.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const glinlandui_dep = b.dependency("glinlandui", .{ .target = target, .optimize = optimize });
    // Forwarded to kabelweb: true refuses its no-op stub libcurl, which links but cannot send.
    const require_real_curl = b.option(
        bool,
        "require-real-curl",
        "Fail instead of linking kabelweb's no-op stub libcurl (CI uses this)",
    ) orelse false;
    const kabelweb_dep = b.dependency("kabelweb", .{
        .target = target,
        .optimize = optimize,
        .@"require-real-curl" = require_real_curl,
    });
    const glinlandui = glinlandui_dep.module("glinlandui");
    const kabelweb = kabelweb_dep.module("kabelweb");

    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "glinlandui", .module = glinlandui },
            .{ .name = "kabelweb", .module = kabelweb },
        },
    });

    const exe = b.addExecutable(.{
        .name = "agent-pabrik-ui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "glinlandui", .module = glinlandui },
                .{ .name = "agent_pabrik_ui", .module = app_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the desktop UI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    // The module's own tests: every file's `test` blocks, reached through src/root.zig.
    const unit_tests = b.addTest(.{ .root_module = app_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // The E2E suite drives the real App headlessly against a stub backend, so it is its own binary.
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("src/e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "glinlandui", .module = glinlandui },
            .{ .name = "agent_pabrik_ui", .module = app_mod },
        },
    });
    const e2e_tests = b.addTest(.{ .root_module = e2e_mod });
    const run_e2e_tests = b.addRunArtifact(e2e_tests);

    const test_step = b.step("test", "Run the unit suite and the headless E2E suite");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_e2e_tests.step);

    // The repo gate: zginlint's style rules, zero findings.
    const zginlint_dep = b.dependency("zginlint", .{ .target = target, .optimize = optimize });
    const zginlint_exe = zginlint_dep.artifact("zginlint");
    b.step("zginlint", "Build the zginlint CLI into zig-out/bin/zginlint")
        .dependOn(&b.addInstallArtifact(zginlint_exe, .{}).step);

    const zginlint_check = b.step("zginlint:check", "Enforce the zginlint rules on the tree (zero findings)");
    const run_zginlint = b.addRunArtifact(zginlint_exe);
    run_zginlint.setCwd(b.path("."));
    run_zginlint.addArgs(&.{ "--max-comment-lines", "1", "src", "build.zig" });
    run_zginlint.has_side_effects = true;
    zginlint_check.dependOn(&run_zginlint.step);
}
