const std = @import("std");
const builtin = @import("builtin");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");

pub const name = "command";

pub const description = "Run a shell command and return its combined output.";

pub const parameters =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to run."},"cwd":{"type":"string","description":"Absolute directory to run it in; defaults to the session's working directory."},"timeout_sec":{"type":"integer","description":"Seconds before the command is killed."}},"required":["command"]}
;

pub const definition = tool.Definition{
    .name = name,
    .description = description,
    .parameters = parameters,
};

/// Ceiling on the deadline, so a model cannot pin a worker thread for an hour.
pub const max_timeout_sec: u32 = 600;

pub const Options = struct {
    timeout_sec: u32 = 30,
    max_output_bytes: usize = 16 * 1024,
};

pub const Request = struct {
    command: []const u8,
    cwd: []const u8 = "",
    timeout_sec: ?u32 = null,
};

pub const Report = struct {
    exit_code: ?u8 = null,
    timed_out: bool = false,
    truncated: bool = false,
    output: []const u8,

    pub fn succeeded(self: Report) bool {
        return !self.timed_out and self.exit_code == 0;
    }

    pub fn render(self: Report, allocator: std.mem.Allocator) ![]u8 {
        return json.stringify(allocator, .{
            .ok = self.succeeded(),
            .exit_code = self.exit_code,
            .timed_out = self.timed_out,
            .truncated = self.truncated,
            .output = self.output,
        });
    }
};

pub const Failure = error{ EmptyCommand, InvalidCwd, SpawnFailed, OutOfMemory };

/// The `command` tool: one shell, both output streams, a deadline, and a bounded transcript.
pub const Runner = struct {
    io: std.Io,
    options: Options,

    pub fn init(io: std.Io, options: Options) Runner {
        return .{ .io = io, .options = options };
    }

    pub fn asTool(self: *Runner) tool.Tool {
        return .{ .ptr = self, .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *Runner = @ptrCast(@alignCast(ptr));
        const arguments = json.parse(struct {
            command: ?[]const u8 = null,
            cwd: ?[]const u8 = null,
            timeout_sec: ?u32 = null,
        }, ctx.allocator, ctx.call.arguments) catch {
            return .{ .ok = false, .output = "the arguments are not valid JSON" };
        };
        const command = arguments.command orelse "";

        const report = self.run(ctx.allocator, .{
            .command = command,
            .cwd = arguments.cwd orelse ctx.cwd,
            .timeout_sec = arguments.timeout_sec,
        }) catch |err| switch (err) {
            error.EmptyCommand => return .{ .ok = false, .output = "the command tool needs a non-empty \"command\" argument" },
            error.InvalidCwd => return .{ .ok = false, .output = "the \"cwd\" argument must be an absolute path" },
            else => return .{ .ok = false, .output = "the command could not be started" },
        };
        return .{ .ok = report.succeeded(), .output = try report.render(ctx.allocator) };
    }

    pub fn run(self: Runner, allocator: std.mem.Allocator, request: Request) !Report {
        if (request.command.len == 0) return error.EmptyCommand;
        if (request.cwd.len > 0 and !std.fs.path.isAbsolute(request.cwd)) return error.InvalidCwd;

        const timeout_sec = @min(request.timeout_sec orelse self.options.timeout_sec, max_timeout_sec);
        const deadline_ms: u64 = @as(u64, timeout_sec) * std.time.ms_per_s;

        var argv_buffer: [3][]const u8 = undefined;
        const argv = shellArgv(&argv_buffer, request.command);
        const cwd: std.process.Child.Cwd = if (request.cwd.len == 0) .inherit else .{ .path = request.cwd };

        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = cwd,
            .stdin = .close,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
        }) catch return error.SpawnFailed;

        var stdout_bytes: std.ArrayList(u8) = .empty;
        defer stdout_bytes.deinit(allocator);
        var stderr_bytes: std.ArrayList(u8) = .empty;
        defer stderr_bytes.deinit(allocator);

        var stdout_drain = Drain{
            .file = child.stdout.?,
            .io = self.io,
            .allocator = allocator,
            .bytes = &stdout_bytes,
            .limit = self.options.max_output_bytes,
        };
        var stderr_drain = Drain{
            .file = child.stderr.?,
            .io = self.io,
            .allocator = allocator,
            .bytes = &stderr_bytes,
            .limit = self.options.max_output_bytes,
        };
        child.stdout = null;
        child.stderr = null;

        const stdout_thread = std.Thread.spawn(.{}, Drain.run, .{&stdout_drain}) catch return error.SpawnFailed;
        const stderr_thread = std.Thread.spawn(.{}, Drain.run, .{&stderr_drain}) catch return error.SpawnFailed;

        var finished = std.atomic.Value(bool).init(false);
        var killed = std.atomic.Value(bool).init(false);
        var reaped = std.atomic.Value(bool).init(false);
        var guard: std.Io.Mutex = .init;
        var watchdog = Watchdog{
            .child = &child,
            .io = self.io,
            .deadline_ms = deadline_ms,
            .finished = &finished,
            .killed = &killed,
            .reaped = &reaped,
            .guard = &guard,
        };
        const watchdog_thread = std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch return error.SpawnFailed;

        stdout_thread.join();
        stderr_thread.join();
        finished.store(true, .release);

        var exit_code: ?u8 = null;
        guard.lockUncancelable(self.io);
        if (!reaped.load(.acquire)) {
            if (child.id != null) {
                if (child.wait(self.io)) |term| {
                    exit_code = switch (term) {
                        .exited => |code| code,
                        else => null,
                    };
                } else |_| {}
            }
        }
        guard.unlock(self.io);
        watchdog_thread.join();

        return .{
            .exit_code = exit_code,
            .timed_out = killed.load(.acquire),
            .truncated = stdout_drain.truncated.load(.acquire) or stderr_drain.truncated.load(.acquire),
            .output = try compose(allocator, request.command, stdout_bytes.items, stderr_bytes.items, exit_code, timeout_sec, killed.load(.acquire)),
        };
    }
};

fn shellArgv(buffer: *[3][]const u8, command: []const u8) []const []const u8 {
    if (builtin.os.tag == .windows) {
        buffer.* = .{ "cmd.exe", "/C", command };
    } else {
        buffer.* = .{ "/bin/sh", "-c", command };
    }
    return buffer[0..3];
}

/// One output stream, read to EOF on its own thread, bounded so a chatty command cannot exhaust memory.
const Drain = struct {
    file: std.Io.File,
    io: std.Io,
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    limit: usize,
    truncated: std.atomic.Value(bool) = .init(false),

    fn run(self: *Drain) void {
        defer self.file.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = std.Io.File.readerStreaming(self.file, self.io, &read_buffer);
        std.Io.Reader.appendRemaining(&reader.interface, self.allocator, self.bytes, .limited(self.limit)) catch |err| {
            if (err == error.StreamTooLong) self.truncated.store(true, .release);
        };
    }
};

/// Kills the child once its deadline passes: the process group on POSIX, the handle on Windows.
const Watchdog = struct {
    child: *std.process.Child,
    io: std.Io,
    deadline_ms: u64,
    finished: *std.atomic.Value(bool),
    killed: *std.atomic.Value(bool),
    reaped: *std.atomic.Value(bool),
    guard: *std.Io.Mutex,

    fn run(self: *Watchdog) void {
        const slice_ms: u64 = 20;
        var waited_ms: u64 = 0;
        while (waited_ms < self.deadline_ms) {
            const step = @min(slice_ms, self.deadline_ms - waited_ms);
            std.Io.sleep(self.io, .fromMilliseconds(@intCast(step)), .awake) catch {};
            waited_ms += step;
            if (self.finished.load(.acquire)) return;
        }

        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        if (self.finished.load(.acquire)) return;
        self.killed.store(true, .release);
        if (builtin.os.tag == .windows) {
            self.child.kill(self.io);
            self.reaped.store(true, .release);
        } else {
            const pid: i32 = @intCast(self.child.id.?);
            _ = std.posix.kill(-pid, .KILL) catch {};
        }
    }
};

fn compose(
    allocator: std.mem.Allocator,
    command: []const u8,
    stdout_bytes: []const u8,
    stderr_bytes: []const u8,
    exit_code: ?u8,
    timeout_sec: u32,
    timed_out: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("$ {s}\n", .{command});
    if (stdout_bytes.len > 0) try out.writer.writeAll(stdout_bytes);
    if (stderr_bytes.len > 0) {
        if (stdout_bytes.len > 0 and !std.mem.endsWith(u8, stdout_bytes, "\n")) try out.writer.writeAll("\n");
        try out.writer.writeAll("stderr:\n");
        try out.writer.writeAll(stderr_bytes);
    }
    if (timed_out) {
        try out.writer.print("[killed after {d}s]\n", .{timeout_sec});
    } else if (exit_code) |code| {
        try out.writer.print("[exit {d}]\n", .{code});
    } else {
        try out.writer.writeAll("[ended without an exit code]\n");
    }
    return out.toOwnedSlice();
}

test "a command that succeeds reports its output and exit code zero" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = "echo hello-from-the-agent" });

    try std.testing.expect(report.succeeded());
    try std.testing.expectEqual(@as(?u8, 0), report.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, report.output, "hello-from-the-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.output, "[exit 0]") != null);
}

test "a command that fails reports the exit code the shell produced" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = "exit 3" });

    try std.testing.expect(!report.succeeded());
    try std.testing.expectEqual(@as(?u8, 3), report.exit_code);
}

test "stderr is captured separately from stdout" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = "echo oops 1>&2" });

    try std.testing.expect(report.succeeded());
    try std.testing.expect(std.mem.indexOf(u8, report.output, "stderr:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.output, "oops") != null);
}

test "output past the ceiling is cut and marked truncated" {
    const runner = Runner.init(std.testing.io, .{ .max_output_bytes = 8 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" });

    try std.testing.expect(report.truncated);
    try std.testing.expect(report.output.len < 200);
}

test "a command that outlives its deadline is killed" {
    const slow = if (@import("builtin").os.tag == .windows) "ping -n 8 127.0.0.1 > nul" else "sleep 8";
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = slow, .timeout_sec = 1 });

    try std.testing.expect(report.timed_out);
    try std.testing.expect(!report.succeeded());
    try std.testing.expect(std.mem.indexOf(u8, report.output, "killed after 1s") != null);
}

test "an empty command is refused before anything is spawned" {
    const runner = Runner.init(std.testing.io, .{});

    try std.testing.expectError(error.EmptyCommand, runner.run(std.testing.allocator, .{ .command = "" }));
}

test "a relative working directory is refused rather than resolved against the server's" {
    const runner = Runner.init(std.testing.io, .{});

    try std.testing.expectError(error.InvalidCwd, runner.run(std.testing.allocator, .{ .command = "echo hi", .cwd = "relative/path" }));
}

test "the tool outcome carries a JSON report a model can read" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var mutable_runner = runner;
    const outcome = try mutable_runner.asTool().run(.{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .call = .{ .id = "call_1", .name = name, .arguments = "{\"command\":\"echo json-report\"}" },
    });
    const parsed = try json.parse(std.json.Value, arena.allocator(), outcome.output);

    try std.testing.expect(outcome.ok);
    try std.testing.expect(json.fieldBool(parsed, "ok", false));
    try std.testing.expect(std.mem.indexOf(u8, json.fieldText(parsed, "output"), "json-report") != null);
}

test "a tool call with no command argument fails without spawning anything" {
    var runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const outcome = try runner.asTool().run(.{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .call = .{ .name = name, .arguments = "{}" },
    });

    try std.testing.expect(!outcome.ok);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "command") != null);
}

test "the session's working directory is used when the call names none" {
    const windows = builtin.os.tag == .windows;
    const folder = if (windows) "C:\\Windows" else "/usr";
    const probe = if (windows) "cd" else "pwd";
    var runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const outcome = try runner.asTool().run(.{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .cwd = folder,
        .call = .{ .name = name, .arguments = try std.fmt.allocPrint(arena.allocator(), "{{\"command\":\"{s}\"}}", .{probe}) },
    });

    try std.testing.expect(outcome.ok);
    const marker = if (windows) "Windows" else folder;
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, marker) != null);
}
