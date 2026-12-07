const std = @import("std");

/// What an MCP client speaks to one server: one JSON-RPC request out, one reply back, and nothing else.
pub const Transport = struct {
    ptr: *anyopaque,
    /// Send one request and hand back the bytes that answer it; the caller frees them.
    request: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror![]const u8,
    /// Send one notification: JSON-RPC expects no reply, so there is nothing to read.
    notify: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror!void,
    /// Close the connection and free whatever only the transport knows about.
    deinit: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
};

/// One tool a server offers, as `tools/list` described it.
pub const RemoteTool = struct {
    name: []const u8,
    description: []const u8,
    /// The tool's JSON Schema as text, so it can be handed on without re-serialising it.
    schema: []const u8,
};

/// What `orelse` hands back when a field is absent: a JSON null, typed so it coerces.
const nothing: std.json.Value = .{ .null = {} };

/// The schema a tool that described none is listed with, so a model still knows it takes an object.
const empty_schema = "{\"type\":\"object\"}";

/// What one `tools/call` produced: the server's own text, and whether it said the call failed.
pub const ToolCall = struct {
    ok: bool,
    output: []const u8,
};

/// A JSON-RPC answer: a result to read, or the server's own words about why there is none.
pub const Reply = struct {
    value: std.json.Value = .{ .null = {} },
    failure: []const u8 = "",

    pub fn ok(self: Reply) bool {
        return self.failure.len == 0;
    }
};

pub const Failure = error{ McpInitializeFailed, McpToolsListFailed, McpReplyUnreadable, InvalidArguments, OutOfMemory };

pub const protocol_version = "2025-06-18";
pub const client_version = "0.1.0";

/// One connection to one MCP server: the handshake, the tool list, and the calls the agent makes through it.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The configured name of the server, used in messages and in catalog tool names.
    name: []const u8,
    transport: Transport,
    /// Calls are serialised: a worker-pool request and a background run share this one connection.
    guard: std.Io.Mutex = .init,
    next_id: u64 = 1,
    /// Everything this client keeps lives here, so one deinit frees all of it.
    arena: std.heap.ArenaAllocator,
    tools: []RemoteTool = &.{},

    /// Handshake, then read the tool list: a client is usable only after both answered.
    pub fn connect(allocator: std.mem.Allocator, io: std.Io, name: []const u8, transport: Transport) !*Client {
        const self = try allocator.create(Client);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .name = name,
            .transport = transport,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.close();

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const initialize = try std.fmt.allocPrint(
            scratch.allocator(),
            "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"agent-pabrik\",\"version\":\"{s}\"}}}}",
            .{ protocol_version, client_version },
        );
        if (!(try self.exchange(scratch.allocator(), "initialize", initialize)).ok()) return error.McpInitializeFailed;
        // The spec asks for it before any other request, and a server that enforces that answers nothing useful without it.
        try self.sendNotification(scratch.allocator(), "notifications/initialized", null);
        try self.readToolList(scratch.allocator());
        return self;
    }

    fn readToolList(self: *Client, scratch: std.mem.Allocator) !void {
        const reply = try self.exchange(scratch, "tools/list", null);
        if (!reply.ok()) return error.McpToolsListFailed;
        self.tools = try self.parseTools(scratch, reply.value);
    }

    /// One tool call: the model's arguments object goes to the server verbatim, and its text comes back.
    pub fn call(self: *Client, scratch: std.mem.Allocator, tool_name: []const u8, arguments: []const u8) !ToolCall {
        const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
        const body = if (trimmed.len == 0) "{}" else trimmed;
        _ = std.json.parseFromSliceLeaky(std.json.Value, scratch, body, .{ .allocate = .alloc_always }) catch
            return error.InvalidArguments;

        var out: std.Io.Writer.Allocating = .init(scratch);
        errdefer out.deinit();
        try out.writer.writeAll("{\"name\":");
        try std.json.Stringify.value(tool_name, .{}, &out.writer);
        try out.writer.writeAll(",\"arguments\":");
        try out.writer.writeAll(body);
        try out.writer.writeAll("}");

        const reply = try self.exchange(scratch, "tools/call", out.written());
        if (!reply.ok()) return .{ .ok = false, .output = reply.failure };
        return self.readCallResult(scratch, reply.value);
    }

    fn readCallResult(_: *Client, scratch: std.mem.Allocator, value: std.json.Value) !ToolCall {
        const result = field(value, "result") orelse return .{ .ok = false, .output = "the server answered tools/call with no result" };
        var texts: std.ArrayList(u8) = .empty;
        var found = false;
        if (field(result, "content")) |content| {
            if (content == .array) {
                for (content.array.items) |block| {
                    if (!std.mem.eql(u8, text(field(block, "type") orelse nothing), "text")) continue;
                    const chunk = text(field(block, "text") orelse nothing);
                    if (chunk.len == 0) continue;
                    if (found) try texts.append(scratch, '\n');
                    try texts.appendSlice(scratch, chunk);
                    found = true;
                }
            }
        }
        if (!found) {
            var rendered: std.Io.Writer.Allocating = .init(scratch);
            try std.json.Stringify.value(result, .{}, &rendered.writer);
            return .{ .ok = true, .output = try rendered.toOwnedSlice() };
        }
        const failed = switch (field(result, "isError") orelse nothing) {
            .bool => |flag| flag,
            else => false,
        };
        return .{ .ok = !failed, .output = try texts.toOwnedSlice(scratch) };
    }

    fn parseTools(self: *Client, scratch: std.mem.Allocator, value: std.json.Value) ![]RemoteTool {
        const result = field(value, "result") orelse return error.McpReplyUnreadable;
        const listed = field(result, "tools") orelse return &.{};
        if (listed != .array) return &.{};
        const tools = try self.arena.allocator().alloc(RemoteTool, listed.array.items.len);
        var kept: usize = 0;
        for (listed.array.items) |item| {
            const name = text(field(item, "name") orelse nothing);
            // A tool with no name cannot be called, and cannot be listed either.
            if (name.len == 0) continue;
            const schema = field(item, "inputSchema") orelse nothing;
            var rendered: std.Io.Writer.Allocating = .init(scratch);
            // A server that names no schema still offers a callable tool: an empty object is the honest default.
            if (schema == .null) {
                try rendered.writer.writeAll(empty_schema);
            } else {
                try std.json.Stringify.value(schema, .{}, &rendered.writer);
            }
            tools[kept] = .{
                .name = try self.arena.allocator().dupe(u8, name),
                .description = try self.arena.allocator().dupe(u8, text(field(item, "description") orelse nothing)),
                .schema = try self.arena.allocator().dupe(u8, rendered.written()),
            };
            kept += 1;
        }
        return tools[0..kept];
    }

    /// One request/response pair under the lock, so two runs sharing this server cannot read each other's replies.
    fn exchange(self: *Client, scratch: std.mem.Allocator, method: []const u8, params: ?[]const u8) !Reply {
        const body = try self.render(scratch, method, params);
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        const bytes = try self.transport.request(self.transport.ptr, scratch, body);
        defer scratch.free(bytes);
        return readReply(scratch, bytes);
    }

    fn sendNotification(self: *Client, scratch: std.mem.Allocator, method: []const u8, params: ?[]const u8) !void {
        var out: std.Io.Writer.Allocating = .init(scratch);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":");
        try std.json.Stringify.value(method, .{}, &out.writer);
        if (params) |value| {
            try out.writer.writeAll(",\"params\":");
            try out.writer.writeAll(value);
        }
        try out.writer.writeAll("}");
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        try self.transport.notify(self.transport.ptr, scratch, out.written());
    }

    fn render(self: *Client, scratch: std.mem.Allocator, method: []const u8, params: ?[]const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(scratch);
        errdefer out.deinit();
        try out.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{self.next_id});
        try std.json.Stringify.value(method, .{}, &out.writer);
        if (params) |value| {
            try out.writer.writeAll(",\"params\":");
            try out.writer.writeAll(value);
        }
        try out.writer.writeAll("}");
        self.next_id += 1;
        return out.toOwnedSlice();
    }

    /// Close the connection and free everything this client owns; safe to call once, from any error path.
    pub fn close(self: *Client) void {
        self.transport.deinit(self.transport.ptr, self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

/// The reply a JSON-RPC request produced: a result, or the server's own error message kept as a value.
pub fn readReply(scratch: std.mem.Allocator, bytes: []const u8) Reply {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{ .allocate = .alloc_always }) catch return .{ .failure = "the server answered with something that is not JSON" };
    if (field(value, "error")) |failure| {
        const words = text(field(failure, "message") orelse nothing);
        return .{ .value = value, .failure = if (words.len > 0) words else "the server reported an error" };
    }
    if (field(value, "result") == null) return .{ .value = value, .failure = "the server answered without a result" };
    return .{ .value = value };
}

fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    const object = switch (value) {
        .object => |map| map,
        else => return null,
    };
    return object.get(key);
}

fn text(value: std.json.Value) []const u8 {
    return switch (value) {
        .string => |words| words,
        else => "",
    };
}

/// A transport that answers from a script: the protocol is proven without a server, a pipe or a socket.
pub const Scripted = struct {
    allocator: std.mem.Allocator,
    replies: []const []const u8,
    /// Every request body this transport was handed, in order.
    requests: std.ArrayList([]const u8) = .empty,
    notifications: std.ArrayList([]const u8) = .empty,
    at: usize = 0,

    pub fn init(allocator: std.mem.Allocator, replies: []const []const u8) Scripted {
        return .{ .allocator = allocator, .replies = replies };
    }

    pub fn transport(self: *Scripted) Transport {
        return .{ .ptr = self, .request = request, .notify = notify, .deinit = deinit };
    }

    fn request(ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror![]const u8 {
        const self: *Scripted = @ptrCast(@alignCast(ptr));
        try self.requests.append(self.allocator, try self.allocator.dupe(u8, body));
        if (self.at >= self.replies.len) return error.ScriptExhausted;
        const reply = self.replies[self.at];
        self.at += 1;
        return allocator.dupe(u8, reply);
    }

    fn notify(ptr: *anyopaque, _: std.mem.Allocator, body: []const u8) anyerror!void {
        const self: *Scripted = @ptrCast(@alignCast(ptr));
        try self.notifications.append(self.allocator, try self.allocator.dupe(u8, body));
    }

    fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}
};

const initialize_reply =
    \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}
;

const tools_reply =
    \\{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo the words back.","inputSchema":{"type":"object","properties":{"words":{"type":"string"}},"required":["words"]}}]}}
;

test "a client handshakes, lists the server's tools, and calls one by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scripted = Scripted.init(allocator, &.{
        initialize_reply,
        tools_reply,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello back\"}],\"isError\":false}}",
    });

    const client = try Client.connect(allocator, std.testing.io, "fake", scripted.transport());
    defer client.close();

    try std.testing.expectEqual(@as(usize, 1), client.tools.len);
    try std.testing.expectEqualStrings("echo", client.tools[0].name);
    try std.testing.expectEqualStrings("Echo the words back.", client.tools[0].description);
    try std.testing.expect(std.mem.indexOf(u8, client.tools[0].schema, "\"words\"") != null);
    // The handshake is what a real server requires before it answers anything else.
    try std.testing.expect(std.mem.indexOf(u8, scripted.requests.items[0], "\"method\":\"initialize\"") != null);
    try std.testing.expectEqual(@as(usize, 1), scripted.notifications.items.len);
    try std.testing.expect(std.mem.indexOf(u8, scripted.notifications.items[0], "notifications/initialized") != null);

    const outcome = try client.call(allocator, "echo", "{\"words\":\"hi\"}");
    // The arguments go to the server as the model wrote them, under the tool's own name.
    try std.testing.expect(std.mem.indexOf(u8, scripted.requests.items[2], "\"name\":\"echo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.requests.items[2], "\"words\":\"hi\"") != null);
    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("hello back", outcome.output);
}

test "a failed call is a value the model can read, not a broken connection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scripted = Scripted.init(allocator, &.{
        initialize_reply,
        tools_reply,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"no such file\"}],\"isError\":true}}",
    });

    const client = try Client.connect(allocator, std.testing.io, "fake", scripted.transport());
    defer client.close();
    const outcome = try client.call(allocator, "echo", "{}");

    try std.testing.expect(!outcome.ok);
    try std.testing.expectEqualStrings("no such file", outcome.output);
}

test "a server that answers with a JSON-RPC error is reported in its own words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scripted = Scripted.init(allocator, &.{
        initialize_reply,
        tools_reply,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"arguments did not match the schema\"}}",
    });

    const client = try Client.connect(allocator, std.testing.io, "fake", scripted.transport());
    defer client.close();
    const outcome = try client.call(allocator, "echo", "{}");

    try std.testing.expect(!outcome.ok);
    try std.testing.expectEqualStrings("arguments did not match the schema", outcome.output);
}

test "a handshake the server refuses stops the connection instead of pretending it started" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scripted = Scripted.init(allocator, &.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"unsupported protocol version\"}}"});

    try std.testing.expectError(error.McpInitializeFailed, Client.connect(allocator, std.testing.io, "fake", scripted.transport()));
}

test "arguments that are not JSON are refused before anything leaves the process" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scripted = Scripted.init(allocator, &.{ initialize_reply, tools_reply });

    const client = try Client.connect(allocator, std.testing.io, "fake", scripted.transport());
    defer client.close();

    try std.testing.expectError(error.InvalidArguments, client.call(allocator, "echo", "not json"));
    // No request for the call was sent: a malformed body never reaches the vendor's server.
    try std.testing.expectEqual(@as(usize, 2), scripted.requests.items.len);
}
