// The backend's REST surface, behind one injectable transport: a real kabelweb client, and a fake for tests.
const std = @import("std");
const kabelweb = @import("kabelweb");

pub const Request = struct {
    method: []const u8 = "GET",
    path: []const u8 = "",
    body: []const u8 = "",
};

pub const Result = struct {
    status: u16 = 0,
    body: []const u8 = "",
    failed: bool = false,
    /// One sentence a person can act on, when the request never reached the backend.
    error_message: []const u8 = "",

    pub fn ok(self: Result) bool {
        return !self.failed and self.status >= 200 and self.status < 300;
    }

    pub fn statusLabel(self: Result) []const u8 {
        return switch (self.status) {
            200 => "200 OK",
            201 => "201 Created",
            202 => "202 Accepted",
            204 => "204 No Content",
            400 => "400 Bad Request",
            404 => "404 Not Found",
            409 => "409 Conflict",
            422 => "422 Unprocessable",
            500 => "500 Server Error",
            503 => "503 Unavailable",
            else => "no answer",
        };
    }
};

pub const Transport = struct {
    ctx: ?*anyopaque = null,
    /// Replaced per job with that job's arena; the default only serves a transport that is never called.
    arena: std.mem.Allocator = std.heap.smp_allocator,
    send_fn: *const fn (?*anyopaque, std.mem.Allocator, Request) Result,

    pub fn perform(self: Transport, request: Request) Result {
        return self.send_fn(self.ctx, self.arena, request);
    }

    /// The same transport with the arena this call may write into: one per job, so nothing outlives it.
    pub fn withArena(self: Transport, arena: std.mem.Allocator) Transport {
        return .{ .ctx = self.ctx, .arena = arena, .send_fn = self.send_fn };
    }
};

/// Where the backend answers when nothing says otherwise: `src/config.zig`'s own default port, so two bare commands meet.
pub const default_base_url = "http://127.0.0.1:8791";

/// A real HTTP client for one backend: the base URL is the only thing the app configures.
pub const Client = struct {
    allocator: std.mem.Allocator,
    http: kabelweb.client.Client,
    base_url: []const u8,
    timeout_ms: u32 = 10_000,

    pub fn init(allocator: std.mem.Allocator, base_url: []const u8) Client {
        return .{ .allocator = allocator, .http = kabelweb.client.Client.init(allocator), .base_url = base_url };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
    }

    pub fn transport(self: *Client) Transport {
        return .{ .ctx = self, .arena = self.allocator, .send_fn = sendReal };
    }

    fn sendReal(ctx: ?*anyopaque, arena: std.mem.Allocator, request: Request) Result {
        const self: *Client = @ptrCast(@alignCast(ctx.?));
        const url = std.fmt.allocPrint(arena, "{s}{s}", .{ self.base_url, request.path }) catch return offline(arena, "the URL could not be built");
        const method = kabelweb.client.Method.parse(request.method) orelse .GET;
        const headers = [_]kabelweb.client.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "accept", .value = "application/json" },
        };

        var response = self.http.perform(.{
            .method = method,
            .url = url,
            .headers = &headers,
            .body = if (request.body.len > 0) request.body else null,
        }, .{
            .timeout_ms = self.timeout_ms,
            .connect_timeout_ms = 2_000,
            .user_agent = "agent-pabrik-ui/0.1",
            .max_body_bytes = null,
        }) catch |err| return offlineFor(arena, err, self.base_url);
        defer response.deinit(self.allocator);

        return .{
            .status = response.status_code,
            .body = arena.dupe(u8, response.body) catch "",
        };
    }
};

fn offline(arena: std.mem.Allocator, message: []const u8) Result {
    return .{ .failed = true, .error_message = arena.dupe(u8, message) catch "" };
}

/// Every transport failure becomes one sentence that names what to fix, never a bare error name.
fn offlineFor(arena: std.mem.Allocator, err: anyerror, base_url: []const u8) Result {
    const name = @errorName(err);
    const message = if (std.mem.eql(u8, name, "ConnectionRefused") or std.mem.eql(u8, name, "HostNotFound"))
        std.fmt.allocPrint(arena, "nothing is listening on {s} — start agent-pabrik there", .{base_url}) catch ""
    else if (std.mem.eql(u8, name, "OperationTimedOut") or std.mem.eql(u8, name, "ConnectionTimeout"))
        std.fmt.allocPrint(arena, "{s} did not answer in time", .{base_url}) catch ""
    else
        std.fmt.allocPrint(arena, "{s} failed: {s}", .{ base_url, name }) catch "";
    return .{ .failed = true, .error_message = message };
}

/// The transport a test installs when it wants no socket at all.
pub fn sendOffline(_: ?*anyopaque, arena: std.mem.Allocator, request: Request) Result {
    const message = std.fmt.allocPrint(arena, "the offline transport was asked for {s} {s}", .{ request.method, request.path }) catch "";
    return .{ .failed = true, .error_message = message };
}

const Stub = struct {
    arena: std.mem.Allocator,
    status: u16 = 200,
    body: []const u8 = "{}",
    sends: usize = 0,
    last_path: []const u8 = "",
    last_body: []const u8 = "",

    fn send(ctx: ?*anyopaque, arena: std.mem.Allocator, request: Request) Result {
        const self: *Stub = @ptrCast(@alignCast(ctx.?));
        self.sends += 1;
        self.last_path = arena.dupe(u8, request.path) catch "";
        self.last_body = arena.dupe(u8, request.body) catch "";
        return .{ .status = self.status, .body = arena.dupe(u8, self.body) catch "" };
    }
};

test "a transport answers with the body the stub recorded and counts the send" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var stub = Stub{ .arena = arena.allocator(), .status = 201, .body = "{\"id\":\"s_1\"}" };
    const transport = Transport{ .ctx = &stub, .arena = arena.allocator(), .send_fn = Stub.send };

    const answer = transport.perform(.{ .method = "POST", .path = "/api/sessions", .body = "{\"title\":\"x\"}" });

    try std.testing.expect(answer.ok());
    try std.testing.expectEqual(@as(u16, 201), answer.status);
    try std.testing.expectEqual(@as(usize, 1), stub.sends);
    try std.testing.expectEqualStrings("/api/sessions", stub.last_path);
    try std.testing.expectEqualStrings("{\"title\":\"x\"}", stub.last_body);
}

test "a failure carries a sentence rather than an error name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const answer = transportFailure(arena.allocator(), error.ConnectionRefused, "http://127.0.0.1:8791");

    try std.testing.expect(!answer.ok());
    try std.testing.expect(std.mem.indexOf(u8, answer.error_message, "start agent-pabrik") != null);
}

test "a 409 is not an ok answer, so a second run is reported instead of silently accepted" {
    try std.testing.expect(!(Result{ .status = 409 }).ok());
    try std.testing.expectEqualStrings("409 Conflict", (Result{ .status = 409 }).statusLabel());
}

fn transportFailure(arena: std.mem.Allocator, err: anyerror, base_url: []const u8) Result {
    return offlineFor(arena, err, base_url);
}
