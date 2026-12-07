const std = @import("std");
const builtin = @import("builtin");
const client = @import("client.zig");
const child_io = @import("../child.zig");

/// How long a freshly started server gets to answer the handshake: a wedged server must not wedge startup.
pub const handshake_timeout_ms: u64 = 15_000;

/// The cap on one reply line, so a broken server cannot grow this process's memory without bound.
pub const max_reply_bytes: usize = 1024 * 1024;

pub const Options = struct {
    handshake_timeout_ms: u64 = handshake_timeout_ms,
};

/// One stdio MCP server: a child process spoken to in newline-delimited JSON-RPC, one line each way.
pub const Stdio = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    /// Bytes already read but not yet consumed: one read can carry several reply lines.
    pending: std.ArrayList(u8) = .empty,
    /// Requests are serialised: two runs may share this one server.
    guard: std.Io.Mutex = .init,
    /// The handshake watchdog, and the flag that tells it the handshake landed.
    watchdog: ?std.Thread = null,
    armed: std.atomic.Value(bool) = .init(true),
    timeout_ms: u64 = handshake_timeout_ms,

    /// Start the program and own its pipes; a program that cannot start is an error the pool reports and skips.
    pub fn spawn(allocator: std.mem.Allocator, io: std.Io, command: []const u8, args: []const []const u8, options: Options) !*Stdio {
        const filler = child_io.occupyStandardInput();
        defer if (filler) |file| file.close(io);
        const argv = try allocator.alloc([]const u8, args.len + 1);
        defer allocator.free(argv);
        argv[0] = command;
        for (args, 0..) |argument, index| argv[index + 1] = argument;

        const child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            // A chatty server must not fill a pipe nobody drains, and its diagnostics are its own.
            .stderr = .ignore,
            .pgid = if (builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
        });

        const self = try allocator.create(Stdio);
        self.* = .{ .allocator = allocator, .io = io, .child = child, .timeout_ms = options.handshake_timeout_ms };
        // Armed here, so no caller can forget it: a server that never answers is killed, never waited on.
        self.arm() catch |err| {
            self.child.kill(io);
            allocator.destroy(self);
            return err;
        };
        return self;
    }

    pub fn transport(self: *Stdio) client.Transport {
        return .{ .ptr = self, .request = request, .notify = notify, .deinit = close };
    }

    /// Tell the watchdog the handshake landed; safe to call once, from either outcome.
    pub fn disarm(self: *Stdio) void {
        self.armed.store(false, .release);
        if (self.watchdog) |thread| {
            thread.join();
            self.watchdog = null;
        }
    }

    /// One request, one reply: the line whose `id` is the one this request carried.
    fn request(ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror![]const u8 {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        const id = try idOf(self.allocator, body);

        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        try self.send(body);
        return self.readReply(allocator, id);
    }

    fn notify(ptr: *anyopaque, _: std.mem.Allocator, body: []const u8) anyerror!void {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        try self.send(body);
    }

    fn send(self: *Stdio, body: []const u8) !void {
        const stdin = self.child.stdin orelse return error.McpConnectionClosed;
        try stdin.writeStreamingAll(self.io, body);
        try stdin.writeStreamingAll(self.io, "\n");
    }

    fn readReply(self: *Stdio, allocator: std.mem.Allocator, wanted: i64) ![]const u8 {
        var buffer: [4096]u8 = undefined;
        while (true) {
            while (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |end| {
                const line = self.pending.items[0..end];
                const matched = self.isReply(line, wanted);
                // Copied out before the buffer shifts: the reply has to outlive the line's own bytes.
                const reply = if (matched) try allocator.dupe(u8, line) else "";
                // A line that is not this request's reply is a notification or a log: dropped, never confused.
                std.mem.copyForwards(u8, self.pending.items[0..], self.pending.items[end + 1 ..]);
                self.pending.shrinkRetainingCapacity(self.pending.items.len - (end + 1));
                if (matched) return reply;
            }
            if (self.pending.items.len > max_reply_bytes) return error.McpReplyTooLong;
            const stdout = self.child.stdout orelse return error.McpConnectionClosed;
            var slices: [1][]u8 = .{buffer[0..]};
            const got = stdout.readStreaming(self.io, slices[0..]) catch |err| switch (err) {
                // A pipe that reached its end is a closed connection, not a transport bug.
                error.EndOfStream => return error.McpConnectionClosed,
                else => return err,
            };
            // The server closed its side: a reply that never came is a closed connection, not an empty answer.
            if (got == 0) return error.McpConnectionClosed;
            try self.pending.appendSlice(self.allocator, buffer[0..got]);
        }
    }

    fn isReply(self: *Stdio, line: []const u8, wanted: i64) bool {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), line, .{ .allocate = .alloc_always }) catch return false;
        const id = switch (value) {
            .object => |map| map.get("id") orelse return false,
            else => return false,
        };
        return switch (id) {
            .integer => |number| number == wanted,
            else => false,
        };
    }

    /// Kill the child and free this transport's own memory; a server that already died is not an error.
    fn close(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        self.disarm();
        self.child.kill(self.io);
        self.pending.deinit(self.allocator);
        allocator.destroy(self);
    }

    /// The `id` this request carried, so the reply can be matched to it rather than to whichever came first.
    fn idOf(allocator: std.mem.Allocator, body: []const u8) !i64 {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const value = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), body, .{ .allocate = .alloc_always });
        return switch (value) {
            .object => |map| switch (map.get("id") orelse return error.McpReplyUnreadable) {
                .integer => |number| number,
                else => error.McpReplyUnreadable,
            },
            else => error.McpReplyUnreadable,
        };
    }

    /// Kill a server whose handshake never arrived, so one bad entry cannot hold the process at startup.
    fn watch(self: *Stdio) void {
        const slice_ms: u64 = 25;
        var waited_ms: u64 = 0;
        while (waited_ms < self.timeout_ms) {
            const step = @min(slice_ms, self.timeout_ms - waited_ms);
            std.Io.sleep(self.io, .fromMilliseconds(@intCast(step)), .awake) catch {};
            waited_ms += step;
            if (!self.armed.load(.acquire)) return;
        }
        if (!self.armed.load(.acquire)) return;
        // The reader holds the guard while it waits, so the kill takes the pid alone and never the lock.
        if (builtin.os.tag != .windows) {
            if (self.child.id) |id| _ = std.posix.kill(-@as(i32, @intCast(id)), .KILL) catch {};
        } else {
            self.child.kill(self.io);
        }
    }

    /// Arm the handshake watchdog: `Client.connect` disarms it once the server has answered.
    pub fn arm(self: *Stdio) !void {
        self.watchdog = try std.Thread.spawn(.{}, watch, .{self});
    }
};

/// A fake MCP server for the tests: a stand-in that answers `initialize`, `tools/list` and `tools/call` on stdin.
pub const fake_server =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  [ -z "$id" ] && continue
    \\  case "$line" in
    \\    *tools/call*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"pong"}],"isError":false}}\n' "$id" ;;
    \\    *tools/list*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"ping","description":"Ping the fake server.","inputSchema":{"type":"object","properties":{}}}]}}\n' "$id" ;;
    \\    *) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\  esac
    \\done
;

/// Write the fake server beside the test's own temporary files and hand back the path a shell can run.
pub fn fakeServerPath(allocator: std.mem.Allocator, temporary: *const std.testing.TmpDir) ![]const u8 {
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "fake-mcp.sh", .data = fake_server });
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/fake-mcp.sh", .{temporary.sub_path});
}

test "a stdio server is started, handshaken, listed and called over real pipes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try fakeServerPath(allocator, &temporary);

    const stdio = try Stdio.spawn(allocator, std.testing.io, "/bin/sh", &.{path}, .{});
    const link = try client.Client.connect(allocator, std.testing.io, "fake", stdio.transport());
    // The handshake is over, so the watchdog must not kill a server that is now answering normally.
    stdio.disarm();
    defer link.close();

    try std.testing.expectEqual(@as(usize, 1), link.tools.len);
    try std.testing.expectEqualStrings("ping", link.tools[0].name);

    const outcome = try link.call(allocator, "ping", "{}");
    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("pong", outcome.output);
}

test "a server that never answers the handshake is killed instead of holding startup" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // `sleep` reads nothing: the request is written, the reply never comes, and only the watchdog ends it.
    const stdio = try Stdio.spawn(allocator, std.testing.io, "/bin/sleep", &.{"30"}, .{ .handshake_timeout_ms = 200 });
    // A failed connect closes the transport it was given, so this call is the last thing to touch `stdio`.
    try std.testing.expectError(error.McpConnectionClosed, client.Client.connect(allocator, std.testing.io, "silent", stdio.transport()));
}
