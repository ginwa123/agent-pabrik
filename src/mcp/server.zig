const std = @import("std");
const tool = @import("../agent/tool.zig");
const command = @import("../tools/command.zig");

pub const protocol_version = "2025-06-18";
pub const server_name = "agent-pabrik";

pub const Reply = struct {
    status: u16,
    body: []const u8 = "",

    pub fn deinit(self: Reply, allocator: std.mem.Allocator) void {
        if (self.body.len > 0) allocator.free(self.body);
    }
};

pub const error_parse: i32 = -32700;
pub const error_invalid_request: i32 = -32600;
pub const error_method_not_found: i32 = -32601;
pub const error_invalid_params: i32 = -32602;

/// MCP over JSON-RPC 2.0: initialize, ping, tools/list, tools/call — the same tools the agent runs.
pub const Dispatcher = struct {
    tools: tool.Registry,
    io: std.Io,
    version: []const u8 = "0.1.0",

    pub fn handle(self: Dispatcher, allocator: std.mem.Allocator, body: []const u8) Reply {
        const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always }) catch
            return failure(allocator, null, error_parse, "the request body is not valid JSON");
        const object = switch (document) {
            .object => |map| map,
            else => return failure(allocator, null, error_invalid_request, "a JSON-RPC request must be an object"),
        };
        const method = switch (object.get("method") orelse std.json.Value{ .null = {} }) {
            .string => |text| text,
            else => return failure(allocator, object.get("id"), error_invalid_request, "the request has no method"),
        };
        const id = object.get("id");
        const params = object.get("params") orelse std.json.Value{ .null = {} };

        if (std.mem.startsWith(u8, method, "notifications/")) return .{ .status = 202 };
        if (id == null) return .{ .status = 202 };

        const payload = if (std.mem.eql(u8, method, "initialize"))
            self.initialize(allocator) catch return failure(allocator, id, error_invalid_params, "the server could not answer")
        else if (std.mem.eql(u8, method, "ping"))
            allocator.dupe(u8, "{}") catch return failure(allocator, id, error_invalid_params, "the server could not answer")
        else if (std.mem.eql(u8, method, "tools/list"))
            self.listTools(allocator) catch return failure(allocator, id, error_invalid_params, "the tools could not be listed")
        else if (std.mem.eql(u8, method, "tools/call"))
            self.callTool(allocator, params) catch return failure(allocator, id, error_invalid_params, "the parameters are not what tools/call expects")
        else
            return failure(allocator, id, error_method_not_found, "no such method");

        var out: std.Io.Writer.Allocating = .init(allocator);
        out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":") catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        if (id) |value| {
            std.json.Stringify.value(value, .{}, &out.writer) catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        } else {
            out.writer.writeAll("null") catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        }
        out.writer.writeAll(",\"result\":") catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        out.writer.writeAll(payload) catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        out.writer.writeAll("}") catch return failure(allocator, id, error_invalid_request, "the server could not answer");
        return .{ .status = 200, .body = out.toOwnedSlice() catch return failure(allocator, id, error_invalid_request, "the server could not answer") };
    }

    fn initialize(self: Dispatcher, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{\"listChanged\":false}}}},\"serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}}}}", .{ protocol_version, server_name, self.version });
    }

    fn listTools(self: Dispatcher, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.writeAll("{\"tools\":[");
        for (self.tools.tools, 0..) |entry, index| {
            if (index > 0) try out.writer.writeAll(",");
            const definition = entry.definition;
            try out.writer.writeAll("{\"name\":");
            try std.json.Stringify.value(definition.name, .{}, &out.writer);
            try out.writer.writeAll(",\"description\":");
            try std.json.Stringify.value(definition.description, .{}, &out.writer);
            try out.writer.writeAll(",\"inputSchema\":");
            try out.writer.writeAll(definition.parameters);
            try out.writer.writeAll("}");
        }
        try out.writer.writeAll("]}");
        return out.toOwnedSlice();
    }

    fn callTool(self: Dispatcher, allocator: std.mem.Allocator, params: std.json.Value) ![]u8 {
        const object = switch (params) {
            .object => |map| map,
            else => return error.InvalidParams,
        };
        const name = switch (object.get("name") orelse std.json.Value{ .null = {} }) {
            .string => |text| text,
            else => return error.InvalidParams,
        };
        var arguments: std.Io.Writer.Allocating = .init(allocator);
        defer arguments.deinit();
        if (object.get("arguments")) |value| {
            try std.json.Stringify.value(value, .{}, &arguments.writer);
        } else {
            try arguments.writer.writeAll("{}");
        }

        const outcome = self.tools.execute(.{
            .allocator = allocator,
            .io = self.io,
            .call = .{ .id = "mcp", .name = name, .arguments = arguments.written() },
        });
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.writeAll("{\"content\":[{\"type\":\"text\",\"text\":");
        try std.json.Stringify.value(outcome.output, .{}, &out.writer);
        try out.writer.print("}}],\"isError\":{s}}}", .{if (outcome.ok) "false" else "true"});
        return out.toOwnedSlice();
    }
};

fn failure(allocator: std.mem.Allocator, id: ?std.json.Value, code: i32, message: []const u8) Reply {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":") catch return .{ .status = 400 };
    if (id) |value| {
        std.json.Stringify.value(value, .{}, &out.writer) catch return .{ .status = 400 };
    } else {
        out.writer.writeAll("null") catch return .{ .status = 400 };
    }
    out.writer.print(",\"error\":{{\"code\":{d},\"message\":", .{code}) catch return .{ .status = 400 };
    std.json.Stringify.value(message, .{}, &out.writer) catch return .{ .status = 400 };
    out.writer.writeAll("}}") catch return .{ .status = 400 };
    const body = out.toOwnedSlice() catch return .{ .status = 400 };
    return .{ .status = 200, .body = body };
}

fn parse(arena: std.mem.Allocator, body: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .allocate = .alloc_always });
}

test "initialize tells the client which protocol version this server speaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}");
    const parsed = try parse(arena.allocator(), reply.body);

    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings(protocol_version, parsed.object.get("result").?.object.get("protocolVersion").?.string);
    try std.testing.expectEqualStrings(server_name, parsed.object.get("result").?.object.get("serverInfo").?.object.get("name").?.string);
    try std.testing.expect(!parsed.object.get("result").?.object.get("capabilities").?.object.get("tools").?.object.get("listChanged").?.bool);
}

test "tools/list offers the command tool with the schema the model would see" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"}");
    const listed = (try parse(arena.allocator(), reply.body)).object.get("result").?.object.get("tools").?.array.items;

    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("command", listed[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("object", listed[0].object.get("inputSchema").?.object.get("type").?.string);
}

test "tools/call runs the command and hands the result back as text content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"command\",\"arguments\":{\"command\":\"echo from-mcp\"}}}");
    const result = (try parse(arena.allocator(), reply.body)).object.get("result").?.object;
    const content = result.get("content").?.array.items[0].object;

    try std.testing.expectEqualStrings("text", content.get("type").?.string);
    try std.testing.expect(std.mem.indexOf(u8, content.get("text").?.string, "from-mcp") != null);
    try std.testing.expect(!result.get("isError").?.bool);
}

test "calling a tool that does not exist is reported as an error result, not as a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}");
    const result = (try parse(arena.allocator(), reply.body)).object.get("result").?.object;

    try std.testing.expect(result.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, result.get("content").?.array.items[0].object.get("text").?.string, "nope") != null);
}

test "an unknown method answers with the JSON-RPC method-not-found code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/list\"}");
    const error_object = (try parse(arena.allocator(), reply.body)).object.get("error").?.object;

    try std.testing.expectEqual(@as(i64, error_method_not_found), error_object.get("code").?.integer);
}

test "a notification is acknowledged with no body, as JSON-RPC requires" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

    try std.testing.expectEqual(@as(u16, 202), reply.status);
    try std.testing.expectEqual(@as(usize, 0), reply.body.len);
}

test "ping keeps a client's session alive with an empty result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\"}");
    const parsed = try parse(arena.allocator(), reply.body);

    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expect(parsed.object.get("result") != null);
}

test "a body that is not JSON is rejected without taking the server down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = command.Runner.init(std.testing.io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    const reply = dispatcher.handle(arena.allocator(), "not json at all");

    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expect(std.mem.indexOf(u8, reply.body, "-32700") != null);
}
