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
    /// The conversation this run belongs to: opencode.ai routes and caches on it.
    session_id: []const u8 = "",
    timeout_ms: u32 = 120_000,
    temperature: ?f32 = null,
    /// How hard a reasoning model thinks ("low", "medium", "high"): sent verbatim, and only when the entry names one.
    reasoning_effort: []const u8 = "",
    /// The vendor's own answer to a refused call, kept so the chat can say it instead of "rejected".
    last_error: [512]u8 = [_]u8{0} ** 512,
    last_error_len: usize = 0,

    pub fn asProvider(self: *OpenAi) provider.Provider {
        return .{ .ptr = self, .complete = complete, .detail = detail };
    }

    fn detail(ptr: *anyopaque) []const u8 {
        const self: *OpenAi = @ptrCast(@alignCast(ptr));
        return self.last_error[0..self.last_error_len];
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *OpenAi = @ptrCast(@alignCast(ptr));
        if (self.api_key.len == 0) return error.NoApiKey;

        const body = try renderBody(request.allocator, self.*, request);
        const url = try std.fmt.allocPrint(request.allocator, "{s}/chat/completions", .{self.base_url});
        const authorization = try std.fmt.allocPrint(request.allocator, "Bearer {s}", .{self.api_key});
        var headers: [3]kc.Header = undefined;
        var count: usize = 0;
        headers[count] = .{ .name = "Content-Type", .value = "application/json" };
        count += 1;
        headers[count] = .{ .name = "Authorization", .value = authorization };
        count += 1;
        if (self.session_id.len > 0 and isOpenCodeHost(self.base_url)) {
            headers[count] = .{ .name = "x-opencode-session", .value = self.session_id };
            count += 1;
        }

        var client = kc.Client.init(request.allocator);
        const response = kc.post(&client, url, body, headers[0..count], .{ .timeout_ms = self.timeout_ms }) catch return error.ModelUnreachable;
        defer response.deinit(request.allocator);
        if (response.status_code < 200 or response.status_code > 299) {
            self.noteFailure(response.status_code, response.body);
            return error.ModelRejected;
        }
        return parseResponse(request.allocator, response.body) catch error.ModelReplyUnreadable;
    }

    fn noteFailure(self: *OpenAi, status: u16, body: []const u8) void {
        var scratch: [4096]u8 = undefined;
        const said = std.mem.trim(u8, provider.vendorMessage(body, &scratch), " \t\r\n");
        // The status is always readable: the words are cut rather than the sentence losing its head.
        const words = said[0..@min(said.len, self.last_error.len - 8)];
        const written = std.fmt.bufPrint(&self.last_error, "{d}: {s}", .{ status, words }) catch "";
        self.last_error_len = written.len;
    }
};

/// Their Go gateway refuses a request that carries no session, so the header goes to that host and no other.
fn isOpenCodeHost(base_url: []const u8) bool {
    return std.mem.indexOf(u8, base_url, "//opencode.ai/") != null;
}

/// The request body a `/chat/completions` endpoint expects, built from the transcript the agent keeps.
pub fn renderBody(allocator: std.mem.Allocator, config: OpenAi, request: provider.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(config.model, .{}, writer);
    if (config.temperature) |value| try writer.print(",\"temperature\":{d}", .{value});
    // The one reasoning knob a chat-completions body takes: `thinking`/`enable_thinking` are not part of this protocol.
    if (config.reasoning_effort.len > 0) {
        try writer.writeAll(",\"reasoning_effort\":");
        try std.json.Stringify.value(config.reasoning_effort, .{}, writer);
    }
    try writer.writeAll(",\"messages\":[");

    var written: usize = 0;
    if (request.system_prompt.len > 0) {
        try writer.writeAll("{\"role\":\"system\",\"content\":");
        try std.json.Stringify.value(request.system_prompt, .{}, writer);
        try writer.writeAll("}");
        written += 1;
    }
    for (request.messages) |entry| {
        // A note about a failed run lives in the transcript for the person, never for the vendor.
        if (entry.role == .@"error") continue;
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
    // A reasoning model says what it is doing in a field of its own: `reasoning_content` on most, `reasoning` on the rest.
    const reasoning: []const u8 = blk: {
        const said = textOf(reply.get("reasoning_content"));
        if (said.len > 0) break :blk said;
        break :blk textOf(reply.get("reasoning"));
    };
    const calls_value = reply.get("tool_calls") orelse return .{ .text = text, .reasoning = reasoning };
    const call_items = switch (calls_value) {
        .array => |list| list.items,
        else => return .{ .text = text, .reasoning = reasoning },
    };
    const calls = try allocator.alloc(message.ToolCall, call_items.len);
    for (call_items, 0..) |item, index| {
        const object = switch (item) {
            .object => |map| map,
            else => return .{ .text = text, .reasoning = reasoning },
        };
        const function = switch (object.get("function") orelse std.json.Value{ .null = {} }) {
            .object => |map| map,
            else => return .{ .text = text, .reasoning = reasoning },
        };
        calls[index] = .{
            .id = textOf(object.get("id")),
            .name = textOf(function.get("name")),
            .arguments = textOf(function.get("arguments")),
        };
    }
    return .{ .text = text, .reasoning = reasoning, .tool_calls = calls };
}

fn textOf(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => "",
    };
}

test "a reply that thinks comes back with its reasoning beside its text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"2 + 2 equals 4.\",\"reasoning_content\":\"We need one short sentence.\"}}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqualStrings("2 + 2 equals 4.", response.text);
    try std.testing.expectEqualStrings("We need one short sentence.", response.reasoning);
}

test "the effort a model entry asks for is the one on the wire" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const asked = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m", .reasoning_effort = "high" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, asked, "\"reasoning_effort\":\"high\"") != null);

    // A model that names no effort gets no field at all, so a plain vendor is never handed a knob it does not know.
    const quiet = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, quiet, "reasoning") == null);
}

test "a reply's reasoning is for the chat, never for the vendor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "what is 2+2" },
        .{ .role = .assistant, .content = "4", .reasoning = "the person wants the number alone" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
    });

    // DeepSeek's own API 400s on a replayed `reasoning_content`; the answer is all the vendor needs.
    try std.testing.expect(std.mem.indexOf(u8, body, "reasoning_content") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "the person wants the number alone") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"4\"") != null);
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

test "a refused call keeps the vendor's own sentence, not just its status" {
    var scratch: [4096]u8 = undefined;
    const body = "{\"type\":\"error\",\"error\":{\"type\":\"MissingSessionID\",\"message\":\"Request is missing x-opencode-session\"}}";

    try std.testing.expectEqualStrings("Request is missing x-opencode-session", provider.vendorMessage(body, &scratch));
    try std.testing.expectEqualStrings("words without json", provider.vendorMessage("words without json", &scratch));
}

test "a note about a failed run never reaches the vendor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "list the files" },
        .{ .role = .@"error", .content = "the model call failed — 400: nope" },
        .{ .role = .user, .content = "try again" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const wire_messages = parsed.object.get("messages").?.array.items;

    try std.testing.expectEqual(@as(usize, 3), wire_messages.len);
    try std.testing.expect(std.mem.indexOf(u8, body, "the model call failed") == null);
}

test "a provider with no api key says so instead of calling an endpoint" {
    var config = OpenAi{ .base_url = "http://127.0.0.1:1", .api_key = "", .model = "m" };
    const model = config.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.NoApiKey, model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &.{} }));
}
