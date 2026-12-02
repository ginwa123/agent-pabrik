// One repo, two apps: the server in `src/` is the default build, the desktop window in `ui/` is `zig build ui`.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Forwarded to kabelweb: true refuses its no-op stub libcurl, which links but cannot send.
    const require_real_curl = b.option(
        bool,
        "require-real-curl",
        "Fail instead of linking kabelweb's no-op stub libcurl (the window's CI uses this)",
    ) orelse false;

    const kabelweb_dep = b.dependency("kabelweb", .{
        .target = target,
        .optimize = optimize,
        .@"require-real-curl" = require_real_curl,
    });
    const kabelweb = kabelweb_dep.module("kabelweb");

    // `-Dsqlite-vendor=true` compiles the vendored amalgamation — the path Windows always takes.
    const sqlite_vendor = b.option(bool, "sqlite-vendor", "Compile the vendored sqlite3 amalgamation instead of linking system sqlite3") orelse false;
    const databases_dep = b.dependency("databases", .{
        .target = target,
        .optimize = optimize,
        .db_used = "sqlite",
        .@"sqlite-vendor" = sqlite_vendor,
    });

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring") orelse "";
    const test_filters: []const []const u8 = if (test_filter.len > 0) &.{test_filter} else &.{};

    const server = serverGraph(b, target, optimize, kabelweb, databases_dep, test_filters);
    const window = windowGraph(b, target, optimize, kabelweb, test_filters);

    // ---- steps: the server is the default, the window is one word more -----------------------------
    b.installArtifact(server.exe);
    const run_step = b.step("run", "Run the agent-pabrik CLI");
    const run_cmd = b.addRunArtifact(server.exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    const ui_step = b.step("ui", "Build the desktop window into zig-out/bin");
    ui_step.dependOn(&b.addInstallArtifact(window.exe, .{}).step);
    const run_ui = b.step("run:ui", "Run the desktop window");
    const run_ui_cmd = b.addRunArtifact(window.exe);
    if (b.args) |args| run_ui_cmd.addArgs(args);
    run_ui.dependOn(&run_ui_cmd.step);

    // One REST round trip with no window: what the smoke job runs against a live server.
    const smoke_step = b.step("smoke", "One REST round trip with no window (needs a backend on --base-url)");
    const smoke_cmd = b.addRunArtifact(window.exe);
    smoke_cmd.addArg("--smoke");
    if (b.args) |args| smoke_cmd.addArgs(args);
    smoke_step.dependOn(&smoke_cmd.step);

    // ---- steps: the suites, separately and together -----------------------------------------------
    const backend_step = b.step("test:backend", "The server's behaviour suite (no window toolchain)");
    backend_step.dependOn(&b.addRunArtifact(server.module_tests).step);
    backend_step.dependOn(&b.addRunArtifact(server.exe_tests).step);

    const ui_tests_step = b.step("test:ui", "The window's unit suite and headless E2E");
    ui_tests_step.dependOn(&b.addRunArtifact(window.unit_tests).step);
    ui_tests_step.dependOn(&b.addRunArtifact(window.e2e_tests).step);

    const test_step = b.step("test", "Both suites: the server and the window");
    test_step.dependOn(backend_step);
    test_step.dependOn(ui_tests_step);

    // ---- the lint gate, over both trees -----------------------------------------------------------
    const zginlint_dep = b.dependency("zginlint", .{ .target = target, .optimize = optimize });
    const zginlint_exe = zginlint_dep.artifact("zginlint");
    const zginlint_step = b.step("zginlint", "Install the pinned zginlint CLI into zig-out/bin");
    zginlint_step.dependOn(&b.addInstallArtifact(zginlint_exe, .{}).step);

    const lint = b.addRunArtifact(zginlint_exe);
    lint.setCwd(b.path("."));
    lint.addArgs(&.{ "--max-comment-lines", "1", "src", "ui", "build.zig" });
    lint.has_side_effects = true;
    const check_step = b.step("zginlint:check", "Lint src + ui + build.zig (zero findings)");
    check_step.dependOn(&lint.step);
}

const Server = struct {
    exe: *std.Build.Step.Compile,
    module_tests: *std.Build.Step.Compile,
    exe_tests: *std.Build.Step.Compile,
};

fn serverGraph(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    kabelweb: *std.Build.Module,
    databases_dep: *std.Build.Dependency,
    filters: []const []const u8,
) Server {
    const mod = b.addModule("agent_pabrik", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kabelweb", .module = kabelweb },
            .{ .name = "databases", .module = databases_dep.module("databases") },
        },
    });

    const exe = b.addExecutable(.{
        .name = "agent-pabrik",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "agent_pabrik", .module = mod }},
        }),
    });

    return .{
        .exe = exe,
        .module_tests = b.addTest(.{ .root_module = mod, .filters = filters }),
        .exe_tests = b.addTest(.{ .root_module = exe.root_module, .filters = filters }),
    };
}

const Window = struct {
    exe: *std.Build.Step.Compile,
    unit_tests: *std.Build.Step.Compile,
    e2e_tests: *std.Build.Step.Compile,
};

fn windowGraph(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    kabelweb: *std.Build.Module,
    filters: []const []const u8,
) Window {
    const glinlandui = b.dependency("glinlandui", .{ .target = target, .optimize = optimize }).module("glinlandui");

    const mod = b.addModule("agent_pabrik_ui", .{
        .root_source_file = b.path("ui/src/root.zig"),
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
            .root_source_file = b.path("ui/src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "glinlandui", .module = glinlandui },
                .{ .name = "agent_pabrik_ui", .module = mod },
            },
        }),
    });

    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("ui/src/e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "glinlandui", .module = glinlandui },
            .{ .name = "agent_pabrik_ui", .module = mod },
        },
    });

    return .{
        .exe = exe,
        .unit_tests = b.addTest(.{ .root_module = mod, .filters = filters }),
        .e2e_tests = b.addTest(.{ .root_module = e2e_mod, .filters = filters }),
    };
}
