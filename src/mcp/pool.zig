const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");
const catalog_mod = @import("../agent/catalog.zig");
const mcp_tool = @import("../tools/mcp_tool.zig");
const client = @import("client.zig");
const stdio = @import("stdio_client.zig");
const http = @import("http_client.zig");

/// One server that would not answer: named, with the reason as this process saw it — data the caller can report.
pub const Failure = struct {
    server: []const u8,
    reason: []const u8,
};

/// Every MCP server one process dialled, the tools they offered, and the ones that stayed silent.
pub const Pool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Names and reasons live here, so one deinit frees the whole report.
    arena: std.heap.ArenaAllocator,
    clients: std.ArrayList(*client.Client) = .empty,
    tools: std.ArrayList(*mcp_tool.McpTool) = .empty,
    entries: std.ArrayList(catalog_mod.Entry) = .empty,
    failures: std.ArrayList(Failure) = .empty,

    /// Dial every configured server; a server that fails is recorded and skipped, never fatal.
    pub fn connect(allocator: std.mem.Allocator, io: std.Io, servers: []const config.McpServerConfig) !Pool {
        var self: Pool = .{ .allocator = allocator, .io = io, .arena = std.heap.ArenaAllocator.init(allocator) };
        for (servers) |server| {
            self.dial(server) catch |err| self.note(server.name, err);
        }
        return self;
    }

    pub fn catalog(self: *const Pool) catalog_mod.Catalog {
        return .{ .entries = self.entries.items };
    }

    fn note(self: *Pool, server: []const u8, err: anyerror) void {
        const name = self.arena.allocator().dupe(u8, server) catch return;
        const reason = self.arena.allocator().dupe(u8, @errorName(err)) catch return;
        self.failures.append(self.allocator, .{ .server = name, .reason = reason }) catch {};
    }

    fn dial(self: *Pool, server: config.McpServerConfig) !void {
        const link = if (server.isStdio()) blk: {
            const child = try stdio.Stdio.spawn(self.allocator, self.io, server.command, server.args, .{});
            // A failed connect closes the transport it was handed, so nothing here owns the child afterwards.
            const connected = try client.Client.connect(self.allocator, self.io, server.name, child.transport());
            child.disarm();
            break :blk connected;
        } else blk: {
            const list = try self.headers(server.headers);
            const remote = try self.allocator.create(http.Http);
            remote.* = http.Http.init(self.allocator, server.url, .{ .headers = list });
            break :blk try client.Client.connect(self.allocator, self.io, server.name, remote.transport());
        };

        self.clients.append(self.allocator, link) catch |err| {
            link.close();
            return err;
        };
        for (link.tools) |remote_tool| {
            const name = try mcp_tool.nameFor(self.arena.allocator(), server.name, remote_tool.name);
            const entry = try self.allocator.create(mcp_tool.McpTool);
            entry.* = .{
                .client = link,
                .remote = remote_tool.name,
                .definition = .{ .name = name, .description = remote_tool.description, .parameters = remote_tool.schema },
            };
            try self.tools.append(self.allocator, entry);
            try self.entries.append(self.allocator, .{ .tool = entry.asTool(), .server = server.name });
        }
    }

    fn headers(self: *Pool, from: []const config.McpHeader) ![]const http.Header {
        if (from.len == 0) return &.{};
        const list = try self.arena.allocator().alloc(http.Header, from.len);
        for (from, 0..) |header, index| list[index] = .{ .name = header.name, .value = header.value };
        return list;
    }

    /// Close every connection and free everything this pool owns; servers die with the process that started them.
    pub fn deinit(self: *Pool) void {
        for (self.clients.items) |link| link.close();
        for (self.tools.items) |entry| self.allocator.destroy(entry);
        self.clients.deinit(self.allocator);
        self.tools.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.failures.deinit(self.allocator);
        self.arena.deinit();
    }
};

test "a configured server's tools become catalog entries, and a server that cannot start is reported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try stdio.fakeServerPath(allocator, &temporary);

    const servers = [_]config.McpServerConfig{
        .{ .name = "fake", .command = "/bin/sh", .args = &.{path} },
        .{ .name = "missing", .command = "/definitely/not/a/program" },
    };
    var pool = try Pool.connect(allocator, std.testing.io, &servers);
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 1), pool.entries.items.len);
    try std.testing.expectEqualStrings("mcp_fake_ping", pool.entries.items[0].tool.definition.name);
    try std.testing.expectEqualStrings("fake", pool.entries.items[0].server);
    // One dead server is a line in the report, not a process that refused to start.
    try std.testing.expectEqual(@as(usize, 1), pool.failures.items.len);
    try std.testing.expectEqualStrings("missing", pool.failures.items[0].server);

    // The catalog entry really reaches the server: the tool runs where the model would call it.
    const entry = pool.catalog().find("mcp_fake_ping").?;
    const outcome = try entry.tool.run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .call = .{ .name = entry.name(), .arguments = "{}" },
    });
    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("pong", outcome.output);
}

test "no configured server is an empty pool, not a failure" {
    var pool = try Pool.connect(std.testing.allocator, std.testing.io, &.{});
    defer pool.deinit();

    try std.testing.expect(pool.catalog().isEmpty());
    try std.testing.expectEqual(@as(usize, 0), pool.failures.items.len);
}
