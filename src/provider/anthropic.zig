// Anthropic's Messages API: a second protocol behind the same Provider seam, so a chat can ask Claude.
const std = @import("std");
const kc = @import("kabelweb").client;
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");
const provider = @import("provider.zig");

pub const default_base_url = "https://api.anthropic.com/v1";

/// One Claude endpoint: `/v1/messages`, an `x-api-key` header, and `tool_use` blocks instead of `tool_calls`.
pub const Anthropic = struct {
    base_url: []const u8 = default_base_url,
    api_key: []const u8,
    model: []const u8,
    /// The API answers nothing without a ceiling on the reply, so one is always sent.
    max_tokens: u32 = 4096,
    /// The API is versioned by header, not by path.
    version: []const u8 = "2023-06-01",
    timeout_ms: u32 = 120_000,
    /// "on" gives thinking a budget, "auto" lets the API choose one, "" leaves the field out entirely.
    thinking: []const u8 = "",
    /// That budget in tokens; 0 means half the reply ceiling.
    thinking_budget: u32 = 0,
    /// The vendor's own answer to a refused call, kept so the chat can say it instead of "rejected".
    last_error: [512]u8 = [_]u8{0} ** 512,
    last_error_len: usize = 0,

    pub fn asProvider(self: *Anthropic) provider.Provider {
        return .{ .ptr = self, .complete = complete, .detail = detail };
    }

    fn detail(ptr: *anyopaque) []const u8 {
        const self: *Anthropic = @ptrCast(@alignCast(ptr));
        return self.last_error[0..self.last_error_len];
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *Anthropic = @ptrCast(@alignCast(ptr));
        if (self.api_key.len == 0) return error.NoApiKey;

        const body = try renderBody(request.allocator, self.*, request);
        const base = if (self.base_url.len > 0) self.base_url else default_base_url;
        const url = try std.fmt.allocPrint(request.allocator, "{s}/messages", .{base});
        const headers = [_]kc.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "x-api-key", .value = self.api_key },
            .{ .name = "anthropic-version", .value = self.version },
        };

        var client = kc.Client.init(request.allocator);
        const response = kc.post(&client, url, body, &headers, .{ .timeout_ms = self.timeout_ms }) catch return error.ModelUnreachable;
        defer response.deinit(request.allocator);
        if (response.status_code < 200 or response.status_code > 299) {
            self.noteFailure(response.status_code, response.body);
            return error.ModelRejected;
        }
        return parseResponse(request.allocator, response.body) catch error.ModelReplyUnreadable;
    }

    fn noteFailure(self: *Anthropic, status: u16, body: []const u8) void {
        var scratch: [4096]u8 = undefined;
        const said = std.mem.trim(u8, provider.vendorMessage(body, &scratch), " \t\r\n");
        // The status is always readable: the words are cut rather than the sentence losing its head.
        const words = said[0..@min(said.len, self.last_error.len - 8)];
        const written = std.fmt.bufPrint(&self.last_error, "{d}: {s}", .{ status, words }) catch "";
        self.last_error_len = written.len;
    }
};

/// The thinking block this entry asks for, or null when it asks for none: a budget is at least 1024 and below the ceiling.
fn thinkingFor(config: Anthropic) ?struct { kind: []const u8, budget: ?u32 } {
    if (std.mem.eql(u8, config.thinking, "auto")) return .{ .kind = "adaptive", .budget = null };
    if (!std.mem.eql(u8, config.thinking, "on")) return null;
    // The API refuses a budget it has no room for, so a ceiling this small turns thinking off rather than failing the run.
    if (config.max_tokens < 1025) return null;
    const wanted: u32 = if (config.thinking_budget > 0) config.thinking_budget else config.max_tokens / 2;
    return .{ .kind = "enabled", .budget = @min(@max(wanted, 1024), config.max_tokens - 1) };
}

/// The request body a Messages endpoint expects, built from the transcript the agent keeps.
pub fn renderBody(allocator: std.mem.Allocator, config: Anthropic, request: provider.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(config.model, .{}, writer);
    try writer.print(",\"max_tokens\":{d}", .{config.max_tokens});
    if (thinkingFor(config)) |thinking| {
        try writer.writeAll(",\"thinking\":{\"type\":");
        try std.json.Stringify.value(thinking.kind, .{}, writer);
        if (thinking.budget) |budget| try writer.print(",\"budget_tokens\":{d}", .{budget});
        try writer.writeAll("}");
    }
    // The system prompt is a top-level field here, not a message with a role.
    if (request.system_prompt.len > 0) {
        try writer.writeAll(",\"system\":");
        try std.json.Stringify.value(request.system_prompt, .{}, writer);
    }
    try writer.writeAll(",\"messages\":[");

    var written: usize = 0;
    var index: usize = 0;
    while (index < request.messages.len) {
        // A note about a failed run lives in the transcript for the person, never for the vendor.
        if (request.messages[index].role == .@"error") {
            index += 1;
            continue;
        }
        // The roles must alternate, so a run of tool results is ONE user turn with a block each.
        if (request.messages[index].role == .tool) {
            if (written > 0) try writer.writeAll(",");
            try writer.writeAll("{\"role\":\"user\",\"content\":[");
            var first = true;
            while (index < request.messages.len and request.messages[index].role == .tool) : (index += 1) {
                if (!first) try writer.writeAll(",");
                first = false;
                try writeToolResult(writer, request.messages[index]);
            }
            try writer.writeAll("]}");
            written += 1;
            continue;
        }
        if (written > 0) try writer.writeAll(",");
        try writeMessage(writer, request.messages[index]);
        written += 1;
        index += 1;
    }
    try writer.writeAll("]");

    if (request.tools.len > 0) {
        try writer.writeAll(",\"tools\":[");
        for (request.tools, 0..) |entry, at| {
            if (at > 0) try writer.writeAll(",");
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
    try writer.writeAll(",\"content\":[");
    var blocks: usize = 0;
    // Anthropic checks the signatures on the thinking it gave this turn, so those blocks go back before anything else.
    if (thinkingBlocks(entry.reasoning_raw)) |raw| {
        try writer.writeAll(raw);
        blocks += 1;
    }
    if (entry.content.len > 0) {
        if (blocks > 0) try writer.writeAll(",");
        try writer.writeAll("{\"type\":\"text\",\"text\":");
        try std.json.Stringify.value(entry.content, .{}, writer);
        try writer.writeAll("}");
        blocks += 1;
    }
    for (entry.tool_calls) |call| {
        if (blocks > 0) try writer.writeAll(",");
        try writer.writeAll("{\"type\":\"tool_use\",\"id\":");
        try std.json.Stringify.value(call.id, .{}, writer);
        try writer.writeAll(",\"name\":");
        try std.json.Stringify.value(call.name, .{}, writer);
        try writer.writeAll(",\"input\":");
        try writeArguments(writer, call.arguments);
        try writer.writeAll("}");
        blocks += 1;
    }
    try writer.writeAll("]}");
}

/// The transcript keeps a call's arguments as a JSON string; this API wants the object itself.
fn writeArguments(writer: *std.Io.Writer, arguments: []const u8) !void {
    const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') return writer.writeAll(trimmed);
    try writer.writeAll("{}");
}

fn writeToolResult(writer: *std.Io.Writer, entry: message.Message) !void {
    try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
    try std.json.Stringify.value(entry.tool_call_id, .{}, writer);
    try writer.writeAll(",\"content\":");
    try std.json.Stringify.value(entry.content, .{}, writer);
    try writer.writeAll("}");
}

fn writeTool(writer: *std.Io.Writer, entry: tool.Definition) !void {
    try writer.writeAll("{\"name\":");
    try std.json.Stringify.value(entry.name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.value(entry.description, .{}, writer);
    try writer.writeAll(",\"input_schema\":");
    try writer.writeAll(entry.parameters);
    try writer.writeAll("}");
}

/// The inside of a stored `[...]` of thinking blocks, or null when the message carries none.
fn thinkingBlocks(raw: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len < 2 or text[0] != '[' or text[text.len - 1] != ']') return null;
    const inside = std.mem.trim(u8, text[1 .. text.len - 1], " \t\r\n");
    return if (inside.len == 0) null else inside;
}

/// Pull one assistant turn out of a Messages reply: its text blocks, and any `tool_use` it asked for.
pub fn parseResponse(allocator: std.mem.Allocator, bytes: []const u8) !provider.Response {
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch
        return error.ModelReplyUnreadable;
    const root = switch (document) {
        .object => |map| map,
        else => return error.ModelReplyUnreadable,
    };
    const content = switch (root.get("content") orelse return error.ModelReplyUnreadable) {
        .array => |list| list.items,
        else => return error.ModelReplyUnreadable,
    };

    var text: []const u8 = "";
    var reasoning: []const u8 = "";
    var kept: std.ArrayList([]const u8) = .empty;
    var calls: std.ArrayList(message.ToolCall) = .empty;
    for (content) |block| {
        const object = switch (block) {
            .object => |map| map,
            else => continue,
        };
        const kind = textOf(object.get("type"));
        if (std.mem.eql(u8, kind, "text")) {
            const piece = textOf(object.get("text"));
            text = if (text.len == 0) piece else try std.fmt.allocPrint(allocator, "{s}{s}", .{ text, piece });
        } else if (std.mem.eql(u8, kind, "tool_use")) {
            try calls.append(allocator, .{
                .id = textOf(object.get("id")),
                .name = textOf(object.get("name")),
                .arguments = try renderValue(allocator, object.get("input")),
            });
        } else if (std.mem.eql(u8, kind, "thinking") or std.mem.eql(u8, kind, "redacted_thinking")) {
            // The block is kept as it arrived: the signature is what lets the next turn prove it came from here.
            try kept.append(allocator, try renderValue(allocator, block));
            if (std.mem.eql(u8, kind, "thinking")) {
                const said = textOf(object.get("thinking"));
                reasoning = if (reasoning.len == 0) said else try std.fmt.allocPrint(allocator, "{s}{s}", .{ reasoning, said });
            }
        }
    }
    if (text.len == 0 and calls.items.len == 0) return error.ModelReplyUnreadable;
    return .{
        .text = text,
        .reasoning = reasoning,
        .reasoning_raw = if (kept.items.len == 0) "" else try renderArray(allocator, kept.items),
        .tool_calls = calls.items,
    };
}

/// The kept blocks as one JSON array, ready to be spliced back into the next request.
fn renderArray(allocator: std.mem.Allocator, blocks: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeByte('[');
    for (blocks, 0..) |block, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(block);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

/// A tool result reaches the loop as the JSON text it would have arrived as over the other protocol.
fn renderValue(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value orelse std.json.Value{ .null = {} }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn textOf(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => "",
    };
}

test "a reply that only speaks comes back as its text blocks joined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"content\":[{\"type\":\"text\",\"text\":\"all \"},{\"type\":\"text\",\"text\":\"done\"}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqualStrings("all done", response.text);
    try std.testing.expectEqual(@as(usize, 0), response.tool_calls.len);
}

test "a tool_use block becomes a callable tool call with its input as JSON text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"content\":[{\"type\":\"text\",\"text\":\"running it\"},{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"command\",\"input\":{\"command\":\"pwd\"}}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqualStrings("running it", response.text);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("toolu_1", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("command", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"pwd\"}", response.tool_calls[0].arguments);
}

test "a reply with no content block is an error rather than an empty answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ModelReplyUnreadable, parseResponse(arena.allocator(), "{\"content\":[]}"));
    try std.testing.expectError(error.ModelReplyUnreadable, parseResponse(arena.allocator(), "not json"));
}

test "the body puts the system prompt at the top, the tools as input_schema and a result as a user turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const calls = [_]message.ToolCall{.{ .id = "toolu_1", .name = "command", .arguments = "{\"command\":\"ls\"}" }};
    const messages = [_]message.Message{
        .{ .role = .user, .content = "list the files" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "README.md", .tool_call_id = "toolu_1" },
    };
    const tools = [_]tool.Definition{.{ .name = "command", .description = "run it", .parameters = "{\"type\":\"object\"}" }};

    const body = try renderBody(allocator, .{ .api_key = "k", .model = "claude" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
        .tools = &tools,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const root = parsed.object;

    try std.testing.expectEqualStrings("claude", root.get("model").?.string);
    // The system prompt is a field of its own, not the first message.
    try std.testing.expect(std.mem.indexOf(u8, root.get("system").?.string, "command") != null);
    const wire_messages = root.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), wire_messages.len);
    try std.testing.expectEqualStrings("user", wire_messages[0].object.get("role").?.string);
    // The call travels as a tool_use block whose input is an object, not a string.
    const block = wire_messages[1].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("tool_use", block.get("type").?.string);
    try std.testing.expectEqualStrings("ls", block.get("input").?.object.get("command").?.string);
    // The result is a user turn that names the call it answers.
    const result = wire_messages[2].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("tool_result", result.get("type").?.string);
    try std.testing.expectEqualStrings("toolu_1", result.get("tool_use_id").?.string);
    try std.testing.expectEqualStrings("README.md", result.get("content").?.string);
    const definition = root.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("object", definition.get("input_schema").?.object.get("type").?.string);
}

test "thinking on asks for a budget the reply ceiling can hold" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Half of a 4096 ceiling, which is inside the window the API accepts.
    const body = try renderBody(allocator, .{ .api_key = "k", .model = "claude", .thinking = "on" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":2048}") != null);
}

test "a thinking budget above the ceiling is cut to one token below it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try renderBody(allocator, .{ .api_key = "k", .model = "claude", .thinking = "on", .thinking_budget = 9000 }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, body, "\"budget_tokens\":4095") != null);
}

test "thinking auto asks the API to pick the budget, and a ceiling with no room asks for none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const adaptive = try renderBody(allocator, .{ .api_key = "k", .model = "claude", .thinking = "auto" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, adaptive, "\"thinking\":{\"type\":\"adaptive\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, adaptive, "budget_tokens") == null);

    const cramped = try renderBody(allocator, .{ .api_key = "k", .model = "claude", .thinking = "on", .max_tokens = 1000 }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, cramped, "thinking") == null);

    const quiet = try renderBody(allocator, .{ .api_key = "k", .model = "claude" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &.{},
    });
    try std.testing.expect(std.mem.indexOf(u8, quiet, "thinking") == null);
}

test "a thinking block comes back signed, and the next turn hands it back untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const body = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"List the files first.\",\"signature\":\"sig_abc\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"command\",\"input\":{\"command\":\"ls\"}}]}";

    const response = try parseResponse(allocator, body);
    try std.testing.expectEqualStrings("List the files first.", response.reasoning);
    try std.testing.expect(std.mem.indexOf(u8, response.reasoning_raw, "\"signature\":\"sig_abc\"") != null);

    const message_with_call = [_]message.Message{.{
        .role = .assistant,
        .reasoning = response.reasoning,
        .reasoning_raw = response.reasoning_raw,
        .tool_calls = response.tool_calls,
    }};
    const request = try renderBody(allocator, .{ .api_key = "k", .model = "claude" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &message_with_call,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, request, .{ .allocate = .alloc_always });
    const blocks = parsed.object.get("messages").?.array.items[0].object.get("content").?.array.items;

    // The signature goes first, then the call: the API refuses a tool answer whose thinking it cannot verify.
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqualStrings("thinking", blocks[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("sig_abc", blocks[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("tool_use", blocks[1].object.get("type").?.string);
}

test "a provider with no api key says so instead of calling an endpoint" {
    var config = Anthropic{ .api_key = "", .model = "claude" };
    const model = config.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.NoApiKey, model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &.{} }));
}
