// One REST call off the frame loop: the Io pool runs it, and the app collects the answer when it lands.
const std = @import("std");
const api = @import("api.zig");

pub const Kind = enum { none, list, show, create, send, cancel, settings, tools, save, switch_model, test_agent };

pub const Job = struct {
    io: std.Io,
    // Everything the worker allocates — the request, the URL, the body, the answer — lives here.
    arena_state: std.heap.ArenaAllocator,
    kind: Kind = .none,
    request: api.Request = .{},
    result: api.Result = .{},
    // The worker stores this LAST, so the frame loop can read `result` without a lock.
    finished: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(api.Result) = null,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, kind: Kind) !*Job {
        const job = try gpa.create(Job);
        job.* = .{ .io = io, .arena_state = std.heap.ArenaAllocator.init(gpa), .kind = kind };
        return job;
    }

    pub fn arena(self: *Job) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// Hand the call to the pool; a build with no concurrency runs it here, which is still correct.
    pub fn start(self: *Job, transport: api.Transport) void {
        self.future = std.Io.concurrent(self.io, work, .{ self, transport }) catch null;
        if (self.future == null) {
            self.finished.store(false, .release);
            _ = work(self, transport);
        }
    }

    fn work(job: *Job, transport: api.Transport) api.Result {
        const result = transport.withArena(job.arena()).perform(job.request);
        job.result = result;
        job.finished.store(true, .release);
        return result;
    }

    /// Safe to call from the frame loop: an acquire load, no lock and no waiting.
    pub fn poll(self: *Job) bool {
        return self.finished.load(.acquire);
    }

    /// Only called once `poll` is true, so awaiting a finished task returns at once.
    pub fn take(self: *Job) api.Result {
        if (self.future) |*future| return future.await(self.io);
        return self.result;
    }

    /// Joins the task before freeing it, so a quit during a call cannot free the arena the worker writes.
    pub fn destroy(self: *Job, gpa: std.mem.Allocator) void {
        if (self.future) |*future| _ = future.await(self.io);
        self.future = null;
        self.arena_state.deinit();
        gpa.destroy(self);
    }
};

const Slow = struct {
    const state = struct {
        var calls: usize = 0;
    };

    fn send(_: ?*anyopaque, arena: std.mem.Allocator, request: api.Request) api.Result {
        _ = request;
        std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
        state.calls += 1;
        return .{ .status = 200, .body = arena.dupe(u8, "{\"sessions\":[]}") catch "" };
    }
};

fn waitFor(job: *Job, budget_ms: usize) bool {
    var spent: usize = 0;
    while (spent < budget_ms) : (spent += 1) {
        if (job.poll()) return true;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return job.poll();
}

test "a job runs off the calling thread and poll reports the answer when it lands" {
    const job = try Job.create(std.testing.allocator, std.testing.io, .list);
    defer job.destroy(std.testing.allocator);
    job.request = .{ .path = "/api/sessions" };

    job.start(.{ .send_fn = Slow.send });

    try std.testing.expect(waitFor(job, 2_000));
    try std.testing.expectEqual(@as(u16, 200), job.take().status);
}

test "destroying a job that is still running waits for it instead of freeing under it" {
    const job = try Job.create(std.testing.allocator, std.testing.io, .show);
    job.request = .{ .path = "/api/sessions/s_1" };
    job.start(.{ .send_fn = Slow.send });
    job.destroy(std.testing.allocator);
}
