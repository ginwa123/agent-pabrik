const std = @import("std");
const builtin = @import("builtin");
const child_io = @import("../child.zig");

/// One background command this process started: where its output goes, and how it ended.
pub const Job = struct {
    id: []const u8,
    command: []const u8,
    /// The child's pid; 0 on Windows, where the handle is what matters.
    pid: u32,
    log_path: []const u8,
    started_ms: i64,
    child: std.process.Child,
    /// Windows only: the job object its whole tree belongs to, so one kill ends every process it started.
    handle: child_io.Job = null,
    reaper: ?std.Thread = null,
    /// Written by the reaper before it flips this, so a reader that sees `done` also sees the code.
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: ?u8 = null,
    signalled: bool = false,

    fn reap(self: *Job, io: std.Io) void {
        const term = self.child.wait(io) catch null;
        if (term) |result| switch (result) {
            .exited => |code| self.exit_code = code,
            else => self.signalled = true,
        };
        self.done.store(true, .release);
    }
};

/// What a listing shows about one job: enough for a model to decide whether to read it or stop it.
pub const Info = struct {
    id: []const u8,
    command: []const u8,
    pid: u32,
    running: bool,
    exit_code: ?u8,
    signalled: bool,
    log_path: []const u8,
    log_bytes: u64,
    started_ms: i64,
};

/// One environment override for a child: a name and the value it must see.
pub const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

/// The child's environment: everything this process inherits, then the call's own overrides on top.
pub fn buildEnviron(allocator: std.mem.Allocator, inherited: ?*const std.process.Environ.Map, overrides: []const EnvVar) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    if (inherited) |source| {
        for (source.keys(), source.values()) |key, value| try map.put(key, value);
    }
    for (overrides) |entry| try map.put(entry.name, entry.value);
    return map;
}

/// The most jobs one process keeps: a runaway model cannot exhaust the machine with servers.
pub const max_jobs: usize = 16;

/// Every background command of this process, each writing to its own log file under the data directory.
pub const Jobs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    guard: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(*Job) = .empty,
    logs_dir: []const u8,
    next_id: u32 = 1,
    /// The environment this process inherits, so a job sees what a foreground call would.
    environ: ?*const std.process.Environ.Map = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8) !Jobs {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const dir = try std.fmt.allocPrint(arena.allocator(), "{s}/jobs", .{data_dir});
        try std.Io.Dir.cwd().createDirPath(io, dir);
        return .{ .allocator = allocator, .io = io, .arena = arena, .logs_dir = dir };
    }

    /// Start one command detached, its stdout and stderr going to the same log file in write order.
    pub fn start(self: *Jobs, command: []const u8, cwd: []const u8, env: []const EnvVar) !*Job {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        if (self.entries.items.len >= max_jobs) return error.TooManyJobs;

        const arena = self.arena.allocator();
        const id = try std.fmt.allocPrint(arena, "job_{d}", .{self.next_id});
        self.next_id += 1;
        const log_path = try std.fmt.allocPrint(arena, "{s}/{s}.log", .{ self.logs_dir, id });
        const log = try std.Io.Dir.cwd().createFile(self.io, log_path, .{ .truncate = true });
        errdefer log.close(self.io);

        var env_map = try buildEnviron(self.allocator, self.environ, env);
        defer env_map.deinit();

        var argv_buffer: [3][]const u8 = undefined;
        const argv = shellArgv(&argv_buffer, command);
        const handle = child_io.newJob();
        errdefer child_io.closeJob(handle);
        const child = try std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = if (cwd.len == 0) .inherit else .{ .path = cwd },
            .environ_map = if (env.len > 0) &env_map else null,
            // A detached job has nobody to type at it, and both streams land in one file in the order they happened.
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
            .pgid = if (builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
        });
        log.close(self.io);
        child_io.assignJob(handle, &child);

        const job = try self.allocator.create(Job);
        job.* = .{
            .id = id,
            .command = try arena.dupe(u8, command),
            .pid = if (builtin.os.tag == .windows) 0 else @intCast(child.id orelse 0),
            .log_path = log_path,
            .started_ms = nowMs(self.io),
            .child = child,
            .handle = handle,
        };
        self.entries.append(self.allocator, job) catch |err| {
            child_io.terminateJob(handle);
            job.child.kill(self.io);
            self.allocator.destroy(job);
            return err;
        };
        job.reaper = std.Thread.spawn(.{}, Job.reap, .{ job, self.io }) catch null;
        return job;
    }

    /// Every job, oldest first, with the log size a reader would find.
    pub fn list(self: *Jobs, allocator: std.mem.Allocator) ![]Info {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        const out = try allocator.alloc(Info, self.entries.items.len);
        for (self.entries.items, 0..) |job, index| out[index] = infoOf(job, self.io);
        return out;
    }

    pub fn find(self: *Jobs, id: []const u8) ?*Job {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        return self.findLocked(id);
    }

    fn findLocked(self: *Jobs, id: []const u8) ?*Job {
        for (self.entries.items) |job| {
            if (std.mem.eql(u8, job.id, id)) return job;
        }
        return null;
    }

    /// The last `max` bytes of a job's log: what a writer printed most recently is what a reader needs.
    pub fn output(self: *Jobs, allocator: std.mem.Allocator, id: []const u8, max: usize) ![]u8 {
        const job = self.find(id) orelse return error.NoSuchJob;
        return readTail(allocator, self.io, job.log_path, max);
    }

    /// Stop a running job by its process group; the reaper records how it ended.
    pub fn stop(self: *Jobs, id: []const u8) bool {
        const job = self.find(id) orelse return false;
        if (job.done.load(.acquire)) return false;
        killJob(job);
        return true;
    }

    /// Kill every job still running and join its reaper, so nothing outlives the process that started it.
    pub fn deinit(self: *Jobs) void {
        for (self.entries.items) |job| {
            if (!job.done.load(.acquire)) killJob(job);
            if (job.reaper) |thread| thread.join();
            child_io.closeJob(job.handle);
            self.allocator.destroy(job);
        }
        self.entries.deinit(self.allocator);
        self.arena.deinit();
    }
};

fn infoOf(job: *Job, io: std.Io) Info {
    const stat = std.Io.Dir.cwd().statFile(io, job.log_path, .{}) catch null;
    return .{
        .id = job.id,
        .command = job.command,
        .pid = job.pid,
        .running = !job.done.load(.acquire),
        .exit_code = if (job.done.load(.acquire)) job.exit_code else null,
        .signalled = job.signalled,
        .log_path = job.log_path,
        .log_bytes = if (stat) |value| @intCast(value.size) else 0,
        .started_ms = job.started_ms,
    };
}

fn killJob(job: *Job) void {
    if (builtin.os.tag == .windows) {
        // Terminating the job object ends the tree; the reaper's wait then collects the child.
        child_io.terminateJob(job.handle);
    } else {
        // The reaper is inside wait(); killing the group by pid is the only way in, and it needs no lock.
        if (job.pid != 0) _ = std.posix.kill(-@as(i32, @intCast(job.pid)), .KILL) catch {};
    }
}

fn shellArgv(buffer: *[3][]const u8, command: []const u8) []const []const u8 {
    if (builtin.os.tag == .windows) {
        buffer.* = .{ "cmd.exe", "/C", command };
    } else {
        buffer.* = .{ "/bin/sh", "-c", command };
    }
    return buffer[0..3];
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn readTail(allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        var slices: [1][]u8 = .{buffer[0..]};
        const got = file.readStreaming(io, slices[0..]) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (got == 0) break;
        try kept.appendSlice(allocator, buffer[0..got]);
        if (kept.items.len > max) {
            const drop = kept.items.len - max;
            std.mem.copyForwards(u8, kept.items[0..], kept.items[drop..]);
            kept.shrinkRetainingCapacity(kept.items.len - drop);
        }
    }
    return kept.toOwnedSlice(allocator);
}

test "a background job is started, listed with its log, read, and stopped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    var jobs = try Jobs.init(allocator, std.testing.io, dir);
    defer jobs.deinit();

    // It writes one line, then waits: exactly the shape of a server a sub-agent starts.
    const job = try jobs.start("echo job-says-hello; sleep 30", "", &.{});
    try std.testing.expectEqualStrings("job_1", job.id);
    try std.testing.expect(job.pid > 0);

    // Listing shows it running, and its log file already holds what it printed.
    var waited: usize = 0;
    var running = true;
    while (waited < 200 and running) : (waited += 1) {
        const listed = try jobs.list(allocator);
        running = listed[0].running and listed[0].log_bytes == 0;
        if (!running) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    const listed = try jobs.list(allocator);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expect(listed[0].running);
    try std.testing.expect(std.mem.indexOf(u8, listed[0].log_path, "jobs/job_1.log") != null);

    const written = try jobs.output(allocator, "job_1", 4096);
    try std.testing.expect(std.mem.indexOf(u8, written, "job-says-hello") != null);

    // Stopping it ends the child, and the reaper records that instead of leaving a zombie.
    try std.testing.expect(jobs.stop("job_1"));
    var ended: usize = 0;
    while (ended < 200 and (try jobs.list(allocator))[0].running) : (ended += 1) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(!(try jobs.list(allocator))[0].running);
    // A second stop is not a second kill: the job is already over.
    try std.testing.expect(!jobs.stop("job_1"));
}

test "an unknown job is an error, never a fabricated report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    var jobs = try Jobs.init(allocator, std.testing.io, dir);
    defer jobs.deinit();

    try std.testing.expectError(error.NoSuchJob, jobs.output(allocator, "job_9", 1024));
    try std.testing.expect(!jobs.stop("job_9"));
    try std.testing.expectEqual(@as(usize, 0), (try jobs.list(allocator)).len);
}
