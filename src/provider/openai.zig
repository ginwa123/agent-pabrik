const std = @import("std");
const kc = @import("kabelweb").client;
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");
const provider = @import("provider.zig");

/// Any OpenAI-compatible `/chat/completions` endpoint: OpenAI, a local llama.cpp, vLLM, Ollama's compat mode.
pub const OpenAi = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    timeout_ms: u32 = 120_000,
    temperature: ?f32 = null,

    pub fn asProvider(self: *OpenAi) provider.Provider {
        return .{ .ptr = self, .complete = complete };
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *OpenAi = @ptrCast(@alignCast(ptr));
        if (self.api_key.len == 0) return error.NoApiKey;

        const body = try renderBody(request.allocator, self.*, request);
        const url = try std.fmt.allocPrint(request.allocator, "{s}/chat/completions", .{self.base_url});
        const authorization = try std.fmt.allocPrint(request.allocator, "Bearer {s}", .{self.api_key});
        const headers = [_]kc.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = authorization },
        };

        var client = kc.Client.init(request.allocator);
        const response = kc.post(&client, url, body, &headers, .{ .timeout_ms = self.timeout_ms }) catch return error.ModelUnreachable;
        defer response.deinit(request.allocator);
        if (response.status_code < 200 or response.status_code > 299) return error.ModelRejected;
        return parseResponse(request.allocator, response.body) catch error.ModelReplyUnreadable;
    }
};

/// The request body a `/chat/completions` endpoint expects, built from the transcript the agent keeps.
pub fn renderBody(allocator: std.mem.Allocator, config: OpenAi, request: provider.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(config.model, .{}, writer);
    if (config.temperature) |value| try writer.print(",\"temperature\":{d}", .{value});
    try writer.writeAll(",\"messages\":[");

    var written: usize = 0;
    if (request.system_prompt.len > 0) {
        try writer.writeAll("{\"role\":\"system\",\"content\":");
        try std.json.Stringify.value(request.system_prompt, .{}, writer);
        try writer.writeAll("}");
        written += 1;
    }
    for (request.messages) |entry| {
        if (written > 0) try writer.writeAll(",");
        try writeMessage(writer, entry);
        written += 1;
    }
    try writer.writeAll("]");

    if (request.tools.len > 0) {
        try writer.writeAll(",\"tools\":[");
        for (request.tools, 0..) |entry, index| {
            if (index > 0) try writer.writeAll(",");
            try writeTool(writer, entry);
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
    return out.toOwnedSlice();
}

fn writeMessage(writer: *std.Io.Writer, entry: message.Message) !void {
    try writer.writeAll("{\"role\":");
    try std.json.Stringify.value(@tagName(entry.role), .{}, writer);
    if (entry.content.len > 0) {
        try writer.writeAll(",\"content\":");
        try std.json.Stringify.value(entry.content, .{}, writer);
    }
    if (entry.role == .tool) {
        try writer.writeAll(",\"tool_call_id\":");
        try std.json.Stringify.value(entry.tool_call_id, .{}, writer);
    } else if (entry.role == .assistant and entry.tool_calls.len > 0) {
        try writer.writeAll(",\"tool_calls\":[");
        for (entry.tool_calls, 0..) |call, index| {
            if (index > 0) try writer.writeAll(",");
            try writer.writeAll("{\"id\":");
            try std.json.Stringify.value(call.id, .{}, writer);
            try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.value(call.name, .{}, writer);
            try writer.writeAll(",\"arguments\":");
            try std.json.Stringify.value(call.arguments, .{}, writer);
            try writer.writeAll("}}");
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
}

fn writeTool(writer: *std.Io.Writer, entry: tool.Definition) !void {
    try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
    try std.json.Stringify.value(entry.name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.value(entry.description, .{}, writer);
    try writer.writeAll(",\"parameters\":");
    try writer.writeAll(entry.parameters);
    try writer.writeAll("}}");
}

/// Pull one assistant turn out of a `/chat/completions` reply: its text, and any tool calls it asked for.
pub fn parseResponse(allocator: std.mem.Allocator, bytes: []const u8) !provider.Response {
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch return error.ModelReplyUnreadable;
    const choice = switch (document) {
        .object => |root| blk: {
            const choices = root.get("choices") orelse return error.ModelReplyUnreadable;
            break :blk switch (choices) {
                .array => |list| if (list.items.len > 0) list.items[0] else return error.ModelReplyUnreadable,
                else => return error.ModelReplyUnreadable,
            };
        },
        else => return error.ModelReplyUnreadable,
    };
    const container = switch (choice) {
        .object => |object| object,
        else => return error.ModelReplyUnreadable,
    };
    const reply = switch (container.get("message") orelse return error.ModelReplyUnreadable) {
        .object => |object| object,
        else => return error.ModelReplyUnreadable,
    };

    const text: []const u8 = switch (reply.get("content") orelse std.json.Value{ .null = {} }) {
        .string => |value| value,
        else => "",
    };
    const calls_value = reply.get("tool_calls") orelse return .{ .text = text };
    const call_items = switch (calls_value) {
        .array => |list| list.items,
        else => return .{ .text = text },
    };
    const calls = try allocator.alloc(message.ToolCall, call_items.len);
    for (call_items, 0..) |item, index| {
        const object = switch (item) {
            .object => |map| map,
            else => return .{ .text = text },
        };
        const function = switch (object.get("function") orelse std.json.Value{ .null = {} }) {
            .object => |map| map,
            else => return .{ .text = text },
        };
        calls[index] = .{
            .id = textOf(object.get("id")),
            .name = textOf(function.get("name")),
            .arguments = textOf(function.get("arguments")),
        };
    }
    return .{ .text = text, .tool_calls = calls };
}

fn textOf(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => "",
    };
}

test "a reply that only speaks comes back as text with no tool calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"all done\"}}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqualStrings("all done", response.text);
    try std.testing.expectEqual(@as(usize, 0), response.tool_calls.len);
}

test "a reply that asks for a command comes back as a callable tool call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"choices\":[{\"message\":{\"content\":null,\"tool_calls\":[{\"id\":\"call_9\",\"type\":\"function\",\"function\":{\"name\":\"command\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("command", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", response.tool_calls[0].arguments);
}

test "a reply with no choices is an error rather than an empty answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ModelReplyUnreadable, parseResponse(arena.allocator(), "{\"choices\":[]}"));
    try std.testing.expectError(error.ModelReplyUnreadable, parseResponse(arena.allocator(), "not json"));
}

test "the body sent to the model opens with the system prompt and repeats the tool result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const calls = [_]message.ToolCall{.{ .id = "c1", .name = "command", .arguments = "{\"command\":\"ls\"}" }};
    const messages = [_]message.Message{
        .{ .role = .user, .content = "list the files" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "README.md", .tool_call_id = "c1" },
    };
    const tools = [_]tool.Definition{.{ .name = "command", .description = "run it", .parameters = "{\"type\":\"object\"}" }};

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
        .tools = &tools,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const wire_messages = parsed.object.get("messages").?.array.items;

    try std.testing.expectEqual(@as(usize, 4), wire_messages.len);
    try std.testing.expectEqualStrings("system", wire_messages[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("list the files", wire_messages[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("c1", wire_messages[2].object.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("README.md", wire_messages[3].object.get("content").?.string);
}

test "the tool schema reaches the model as JSON it can read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const tools = [_]tool.Definition{.{ .name = "command", .description = "run it", .parameters = "{\"type\":\"object\"}" }};

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
        .tools = &tools,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const definition = parsed.object.get("tools").?.array.items[0].object.get("function").?.object;

    try std.testing.expectEqualStrings("command", definition.get("name").?.string);
    try std.testing.expectEqualStrings("object", definition.get("parameters").?.object.get("type").?.string);
}

test "a provider with no api key says so instead of calling an endpoint" {
    var config = OpenAi{ .base_url = "http://127.0.0.1:1", .api_key = "", .model = "m" };
    const model = config.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.NoApiKey, model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &.{} }));
}
