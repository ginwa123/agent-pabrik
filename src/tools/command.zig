const std = @import("std");
const builtin = @import("builtin");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");
const child_io = @import("../child.zig");
const jobs_mod = @import("jobs.zig");

pub const name = "command";

pub const description = "Run a non-interactive shell command. Each call is a fresh shell: cd does not carry over, so pass cwd. mode=background starts it detached with its output in a log file and returns a job id — read or stop it with the process tool. Output is kept from both ends with a marker where bytes were elided; pipe through head, tail or grep to choose. A foreground command that leaves a child on its pipes holds the call until its deadline, so use mode=background for servers.";

pub const parameters =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to run; it must not expect a terminal."},"cwd":{"type":"string","description":"Absolute directory to run it in; defaults to the session's working directory."},"timeout_sec":{"type":"integer","description":"Seconds before the command is killed, 1 to 600."},"stdin":{"type":"string","description":"Text written to the command's stdin, which is then closed; omit for no input."},"max_output":{"type":"integer","description":"Bytes of output kept per stream, 1024 to 65536; the default comes from the config."},"mode":{"type":"string","enum":["foreground","background"],"description":"foreground waits and returns the output; background starts it detached and returns a job id."},"env":{"type":"object","description":"Extra environment variables for this call, as name → value."}},"required":["command"]}
;

pub const definition = tool.Definition{
    .name = name,
    .description = description,
    .parameters = parameters,
};

/// Ceiling on the deadline, so a model cannot pin a worker thread for an hour.
pub const max_timeout_sec: u32 = 600;

/// Ceiling on one call's output, so a model cannot ask for a megabyte of context.
pub const max_output_ceiling: usize = 64 * 1024;

/// Floor on one call's output: below this a report is all marker and no evidence.
pub const min_output_bytes: usize = 1024;

pub const Options = struct {
    timeout_sec: u32 = 30,
    max_output_bytes: usize = 16 * 1024,
};

/// Whether a call waits for the command or leaves it running behind a log file.
pub const Mode = enum { foreground, background };

pub const Request = struct {
    command: []const u8,
    cwd: []const u8 = "",
    timeout_sec: ?u32 = null,
    /// Written to the child's stdin before it is closed; empty means the child gets a closed stdin.
    stdin: []const u8 = "",
    /// Bytes kept per stream for this call only, clamped to what a model may ask for.
    max_output: ?usize = null,
    /// Background calls return as soon as the child is running, with a job id for the `process` tool.
    mode: Mode = .foreground,
    /// Variables this call adds to the inherited environment.
    env: []const jobs_mod.EnvVar = &.{},
};

/// What one stream produced: its first part, its last part, and how many bytes really came out.
pub const Captured = struct {
    head: []const u8 = "",
    tail: []const u8 = "",
    total: usize = 0,

    pub fn elided(self: Captured) usize {
        return self.total - self.head.len - self.tail.len;
    }

    pub fn truncated(self: Captured) bool {
        return self.elided() > 0;
    }
};

pub const Report = struct {
    exit_code: ?u8 = null,
    timed_out: bool = false,
    truncated: bool = false,
    /// The run was stopped by the caller (a cancelled chat), not by the command itself.
    cancelled: bool = false,
    /// Every byte the command wrote, before any of it was elided — what tells a model to narrow its command.
    output_bytes: usize = 0,
    output: []const u8,
    /// Set when the call was a background one: the job the `process` tool reads and stops.
    job_id: []const u8 = "",
    pid: u32 = 0,
    log_path: []const u8 = "",

    pub fn succeeded(self: Report) bool {
        // A job that started is a success: its exit code belongs to a later `process output`.
        if (self.job_id.len > 0) return true;
        return !self.timed_out and !self.cancelled and self.exit_code == 0;
    }

    pub fn render(self: Report, allocator: std.mem.Allocator) ![]u8 {
        return json.stringifyLean(allocator, .{
            .ok = self.succeeded(),
            .exit_code = self.exit_code,
            .timed_out = self.timed_out,
            .truncated = self.truncated,
            .output_bytes = self.output_bytes,
            .output = self.output,
            .job_id = if (self.job_id.len > 0) self.job_id else null,
            .pid = if (self.pid > 0) self.pid else null,
            .log_path = if (self.log_path.len > 0) self.log_path else null,
            .cancelled = if (self.cancelled) true else null,
        });
    }
};

pub const Failure = error{ EmptyCommand, InvalidCwd, SpawnFailed, OutOfMemory, BackgroundUnsupported, TooManyJobs };

/// The `command` tool: one shell, both output streams, a deadline, and a bounded report.
pub const Runner = struct {
    io: std.Io,
    options: Options,
    /// The process's background jobs, when it has any: without them a background call is refused, never faked.
    jobs: ?*jobs_mod.Jobs = null,
    /// The environment this process inherits, so a call's own variables sit on top of it.
    environ: ?*const std.process.Environ.Map = null,
    /// Set while a chat is being cancelled: the watchdog kills the child instead of waiting for the deadline.
    cancel: ?*const std.atomic.Value(bool) = null,

    pub fn init(io: std.Io, options: Options) Runner {
        return .{ .io = io, .options = options };
    }

    pub fn asTool(self: *Runner) tool.Tool {
        return .{ .ptr = self, .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *Runner = @ptrCast(@alignCast(ptr));
        const arguments = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch {
            return .{ .ok = false, .output = "the arguments are not valid JSON" };
        };
        const command = json.fieldText(arguments, "command");
        // A call that names no directory runs where the session does.
        const cwd = json.fieldText(arguments, "cwd");
        const env = parseEnv(ctx.allocator, arguments) catch return .{ .ok = false, .output = "the \"env\" argument must be a map of name → value" };

        const report = self.run(ctx.allocator, .{
            .command = command,
            .cwd = if (cwd.len > 0) cwd else ctx.cwd,
            .timeout_sec = optionalInt(u32, arguments, "timeout_sec"),
            .stdin = json.fieldText(arguments, "stdin"),
            .max_output = optionalInt(usize, arguments, "max_output"),
            .mode = if (std.mem.eql(u8, json.fieldText(arguments, "mode"), "background")) .background else .foreground,
            .env = env,
        }) catch |err| switch (err) {
            error.EmptyCommand => return .{ .ok = false, .output = "the command tool needs a non-empty \"command\" argument" },
            error.InvalidCwd => return .{ .ok = false, .output = "the \"cwd\" argument must be an absolute path" },
            error.BackgroundUnsupported => return .{ .ok = false, .output = "this process cannot start a background job" },
            error.TooManyJobs => return .{ .ok = false, .output = "too many background jobs are running; stop one with the process tool" },
            else => return .{ .ok = false, .output = "the command could not be started" },
        };
        return .{ .ok = report.succeeded(), .output = try report.render(ctx.allocator) };
    }

    pub fn run(self: Runner, allocator: std.mem.Allocator, request: Request) !Report {
        if (request.command.len == 0) return error.EmptyCommand;
        if (request.cwd.len > 0 and !std.fs.path.isAbsolute(request.cwd)) return error.InvalidCwd;
        if (request.mode == .background) return self.startJob(allocator, request);

        const timeout_sec = @min(request.timeout_sec orelse self.options.timeout_sec, max_timeout_sec);
        const deadline_ms: u64 = @as(u64, timeout_sec) * std.time.ms_per_s;
        // A per-call limit is the model's to ask for, and only within what a context can carry; the config's is trusted.
        const limit = if (request.max_output) |asked|
            std.math.clamp(asked, min_output_bytes, max_output_ceiling)
        else
            self.options.max_output_bytes;

        var argv_buffer: [3][]const u8 = undefined;
        const argv = shellArgv(&argv_buffer, request.command);
        const cwd: std.process.Child.Cwd = if (request.cwd.len == 0) .inherit else .{ .path = request.cwd };

        // A stdin pipe is what spawn dup2s onto fd 0: claiming that fd first keeps the child's stdin alive.
        const filler = if (request.stdin.len > 0) child_io.occupyStandardInput() else null;
        defer if (filler) |file| file.close(self.io);
        // Windows has no process group: a job object is what makes one kill reach the whole tree.
        const job_handle = child_io.newJob();
        defer child_io.closeJob(job_handle);

        var env_map = try jobs_mod.buildEnviron(allocator, self.environ, request.env);
        defer env_map.deinit();

        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = cwd,
            .environ_map = if (request.env.len > 0) &env_map else null,
            .stdin = if (request.stdin.len > 0) .pipe else .close,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
        }) catch return error.SpawnFailed;
        child_io.assignJob(job_handle, &child);

        var stdout_head: std.ArrayList(u8) = .empty;
        defer stdout_head.deinit(allocator);
        var stdout_tail: std.ArrayList(u8) = .empty;
        defer stdout_tail.deinit(allocator);
        var stderr_head: std.ArrayList(u8) = .empty;
        defer stderr_head.deinit(allocator);
        var stderr_tail: std.ArrayList(u8) = .empty;
        defer stderr_tail.deinit(allocator);
        var stdout_total: usize = 0;
        var stderr_total: usize = 0;

        const head_limit = limit / 2;
        const tail_limit = limit - head_limit;

        var stdout_capture = Capture{
            .file = child.stdout.?,
            .io = self.io,
            .allocator = allocator,
            .head = &stdout_head,
            .tail = &stdout_tail,
            .head_limit = head_limit,
            .tail_limit = tail_limit,
            .total = &stdout_total,
        };
        var stderr_capture = Capture{
            .file = child.stderr.?,
            .io = self.io,
            .allocator = allocator,
            .head = &stderr_head,
            .tail = &stderr_tail,
            .head_limit = head_limit,
            .tail_limit = tail_limit,
            .total = &stderr_total,
        };
        child.stdout = null;
        child.stderr = null;

        var feeder: ?Feeder = null;
        if (request.stdin.len > 0) {
            feeder = .{ .file = child.stdin.?, .io = self.io, .data = request.stdin };
            child.stdin = null;
        }

        const stdout_thread = std.Thread.spawn(.{}, Capture.run, .{&stdout_capture}) catch return error.SpawnFailed;
        const stderr_thread = std.Thread.spawn(.{}, Capture.run, .{&stderr_capture}) catch return error.SpawnFailed;
        const feeder_thread = if (feeder) |*feed| std.Thread.spawn(.{}, Feeder.run, .{feed}) catch return error.SpawnFailed else null;

        var finished = std.atomic.Value(bool).init(false);
        var killed = std.atomic.Value(bool).init(false);
        var stopped = std.atomic.Value(bool).init(false);
        var reaped = std.atomic.Value(bool).init(false);
        var guard: std.Io.Mutex = .init;
        var watchdog = Watchdog{
            .child = &child,
            .io = self.io,
            .deadline_ms = deadline_ms,
            .finished = &finished,
            .killed = &killed,
            .cancelled = &stopped,
            .reaped = &reaped,
            .guard = &guard,
            .cancel = self.cancel,
            .job = job_handle,
        };
        const watchdog_thread = std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch return error.SpawnFailed;

        // A blocked write to a dead child is released by the kill, so the feeder is joined before the deadline ends.
        if (feeder_thread) |thread| thread.join();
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

        const stdout = Captured{ .head = stdout_head.items, .tail = stdout_tail.items, .total = stdout_total };
        const stderr = Captured{ .head = stderr_head.items, .tail = stderr_tail.items, .total = stderr_total };
        const cancelled = stopped.load(.acquire);
        return .{
            .exit_code = exit_code,
            .timed_out = killed.load(.acquire),
            .cancelled = cancelled,
            .truncated = stdout.truncated() or stderr.truncated(),
            .output_bytes = stdout_total + stderr_total,
            .output = try compose(allocator, request.command, stdout, stderr, exit_code, timeout_sec, killed.load(.acquire), cancelled),
        };
    }

    /// Hand the command to the job registry: it runs behind a log file, and the call returns at once.
    fn startJob(self: Runner, allocator: std.mem.Allocator, request: Request) !Report {
        const jobs = self.jobs orelse return error.BackgroundUnsupported;
        const job = try jobs.start(request.command, request.cwd, request.env);
        const said = try std.fmt.allocPrint(allocator, "started {s} (pid {d}) in the background; read it with the process tool: output {s}", .{ job.id, job.pid, job.id });
        return .{ .output = said, .job_id = job.id, .pid = job.pid, .log_path = job.log_path };
    }
};

/// One numeric argument, or null when it is absent, negative or not an integer.
fn optionalInt(comptime T: type, document: std.json.Value, key: []const u8) ?T {
    const object = switch (document) {
        .object => |map| map,
        else => return null,
    };
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| blk: {
            if (number <= 0) break :blk null;
            break :blk @as(T, @intCast(@min(@as(u64, @intCast(number)), std.math.maxInt(T))));
        },
        else => null,
    };
}

/// The `env` argument as name → value pairs; anything malformed is refused rather than silently dropped.
fn parseEnv(allocator: std.mem.Allocator, document: std.json.Value) ![]const jobs_mod.EnvVar {
    const object = switch (document) {
        .object => |map| map,
        else => return &.{},
    };
    const value = object.get("env") orelse return &.{};
    switch (value) {
        .object => {},
        .null => return &.{},
        else => return error.InvalidEnv,
    }
    const list = try allocator.alloc(jobs_mod.EnvVar, value.object.count());
    var iterator = value.object.iterator();
    var at: usize = 0;
    while (iterator.next()) |item| : (at += 1) {
        list[at] = .{
            .name = item.key_ptr.*,
            .value = switch (item.value_ptr.*) {
                .string => |text| text,
                else => return error.InvalidEnv,
            },
        };
    }
    return list;
}

fn shellArgv(buffer: *[3][]const u8, command: []const u8) []const []const u8 {
    if (builtin.os.tag == .windows) {
        buffer.* = .{ "cmd.exe", "/C", command };
    } else {
        buffer.* = .{ "/bin/sh", "-c", command };
    }
    return buffer[0..3];
}

/// One output stream: read to EOF on its own thread, keeping the first and the last part of it.
const Capture = struct {
    file: std.Io.File,
    io: std.Io,
    allocator: std.mem.Allocator,
    head: *std.ArrayList(u8),
    tail: *std.ArrayList(u8),
    head_limit: usize,
    tail_limit: usize,
    total: *usize,

    fn run(self: *Capture) void {
        defer self.file.close(self.io);
        var buffer: [4096]u8 = undefined;
        while (true) {
            var slices: [1][]u8 = .{buffer[0..]};
            const got = self.file.readStreaming(self.io, slices[0..]) catch |err| switch (err) {
                error.EndOfStream => return,
                else => return,
            };
            if (got == 0) return;
            // Every byte is counted, because the count is what tells a model its command was too chatty.
            self.total.* += got;
            var rest = buffer[0..got];
            const room = self.head_limit - self.head.items.len;
            if (room > 0) {
                const taken = @min(room, rest.len);
                self.head.appendSlice(self.allocator, rest[0..taken]) catch return;
                rest = rest[taken..];
            }
            if (rest.len == 0) continue;
            self.tail.appendSlice(self.allocator, rest) catch return;
            if (self.tail.items.len > self.tail_limit) {
                const drop = self.tail.items.len - self.tail_limit;
                std.mem.copyForwards(u8, self.tail.items[0..], self.tail.items[drop..]);
                self.tail.shrinkRetainingCapacity(self.tail.items.len - drop);
            }
        }
    }
};

/// The child's stdin, written on its own thread so a command that reads late cannot deadlock the drains.
const Feeder = struct {
    file: std.Io.File,
    io: std.Io,
    data: []const u8,

    fn run(self: *Feeder) void {
        defer self.file.close(self.io);
        self.file.writeStreamingAll(self.io, self.data) catch {};
    }
};

/// Kills the child once its deadline passes: the process group on POSIX, the handle on Windows.
const Watchdog = struct {
    child: *std.process.Child,
    io: std.Io,
    deadline_ms: u64,
    finished: *std.atomic.Value(bool),
    killed: *std.atomic.Value(bool),
    /// Set when the kill came from a cancelled chat rather than from the deadline.
    cancelled: *std.atomic.Value(bool),
    reaped: *std.atomic.Value(bool),
    guard: *std.Io.Mutex,
    cancel: ?*const std.atomic.Value(bool) = null,
    job: child_io.Job = null,

    fn run(self: *Watchdog) void {
        const slice_ms: u64 = 20;
        var waited_ms: u64 = 0;
        while (true) {
            if (self.cancelRequested()) {
                self.terminate(true);
                return;
            }
            if (waited_ms >= self.deadline_ms) {
                self.terminate(false);
                return;
            }
            const step = @min(slice_ms, self.deadline_ms - waited_ms);
            std.Io.sleep(self.io, .fromMilliseconds(@intCast(step)), .awake) catch {};
            waited_ms += step;
            if (self.finished.load(.acquire)) return;
        }
    }

    fn cancelRequested(self: *Watchdog) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }

    fn terminate(self: *Watchdog, by_request: bool) void {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        if (self.finished.load(.acquire)) return;
        if (by_request) {
            self.cancelled.store(true, .release);
        } else {
            self.killed.store(true, .release);
        }
        if (builtin.os.tag == .windows) {
            // The job object dies first, so a test runner's workers do not outlive their shell.
            child_io.terminateJob(self.job);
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
    stdout: Captured,
    stderr: Captured,
    exit_code: ?u8,
    timeout_sec: u32,
    timed_out: bool,
    cancelled: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("$ {s}\n", .{command});
    try writeStream(&out.writer, stdout);
    if (stderr.total > 0) {
        if (stdout.total > 0 and !std.mem.endsWith(u8, stdout.tail, "\n") and stdout.head.len + stdout.tail.len > 0) try out.writer.writeAll("\n");
        try out.writer.writeAll("stderr:\n");
        try writeStream(&out.writer, stderr);
    }
    if (cancelled) {
        try out.writer.writeAll("[cancelled]\n");
    } else if (timed_out) {
        try out.writer.print("[killed after {d}s]\n", .{timeout_sec});
    } else if (exit_code) |code| {
        try out.writer.print("[exit {d}]\n", .{code});
    } else {
        try out.writer.writeAll("[ended without an exit code]\n");
    }
    return out.toOwnedSlice();
}

/// One stream as the model reads it: the first part, how much was dropped, then the last part.
fn writeStream(writer: *std.Io.Writer, stream: Captured) !void {
    if (stream.total == 0) return;
    try writer.writeAll(stream.head);
    if (stream.elided() > 0) {
        try writer.print("\n[... {d} bytes elided ...]\n", .{stream.elided()});
    }
    try writer.writeAll(stream.tail);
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
    try std.testing.expect(!report.truncated);
    try std.testing.expect(report.output_bytes > 0);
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

test "output past the ceiling keeps its first and last part, and still reports the real exit code" {
    const runner = Runner.init(std.testing.io, .{ .max_output_bytes = 64 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // A command whose output is far past the cap: the tail is where a failing build says what went wrong.
    const report = try runner.run(arena.allocator(), .{ .command = "seq 1 5000" });

    try std.testing.expect(report.truncated);
    try std.testing.expectEqual(@as(?u8, 0), report.exit_code);
    try std.testing.expect(report.succeeded());
    // The first and the last numbers survive, the middle is marked, and the size is reported.
    try std.testing.expect(std.mem.indexOf(u8, report.output, "1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.output, "5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.output, "bytes elided") != null);
    try std.testing.expect(report.output_bytes > 10_000);
}

test "a per-call max_output is honoured, and a model cannot ask for more than the ceiling" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const small = try runner.run(arena.allocator(), .{ .command = "seq 1 20000", .max_output = 2048 });
    try std.testing.expect(small.truncated);
    try std.testing.expect(small.output.len < 4096);

    // Above the ceiling the call still succeeds, bounded — a runaway request is not an error.
    const huge = try runner.run(arena.allocator(), .{ .command = "seq 1 20000", .max_output = 8 * 1024 * 1024 });
    try std.testing.expect(huge.truncated);
    try std.testing.expect(huge.output.len < max_output_ceiling + 4096);
}

test "text handed to the command's stdin is what the command reads" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try runner.run(arena.allocator(), .{ .command = "cat", .stdin = "hello from stdin\n" });

    try std.testing.expect(report.succeeded());
    try std.testing.expect(std.mem.indexOf(u8, report.output, "hello from stdin") != null);
}

test "a call's own environment variables reach the shell" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Each shell expands a variable its own way: `$NAME` under sh, `%NAME%` under cmd.exe.
    const command_text = if (builtin.os.tag == .windows)
        "echo value-is-%PABRIK_TEST_VAR%"
    else
        "echo value-is-$PABRIK_TEST_VAR";

    const report = try runner.run(arena.allocator(), .{
        .command = command_text,
        .env = &.{.{ .name = "PABRIK_TEST_VAR", .value = "forty-two" }},
    });

    try std.testing.expect(report.succeeded());
    try std.testing.expect(std.mem.indexOf(u8, report.output, "value-is-forty-two") != null);
}

test "a background call without a job registry is refused, never faked" {
    const runner = Runner.init(std.testing.io, .{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.BackgroundUnsupported, runner.run(arena.allocator(), .{
        .command = "sleep 5",
        .mode = .background,
    }));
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
    try std.testing.expect(parsed.object.get("output_bytes").?.integer > 0);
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
