const std = @import("std");
const kc = @import("kabelweb").client;
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");
const provider = @import("provider.zig");

// One turn on an OpenAI `/responses` endpoint: the route a gateway keeps for models that refuse tool results.
pub const Responses = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    /// The conversation this run belongs to: opencode.ai routes and caches on it.
    session_id: []const u8 = "",
    timeout_ms: u32 = 120_000,
    /// How hard a reasoning model thinks ("low", "medium", "high"): sent verbatim, and only when the entry names one.
    reasoning_effort: []const u8 = "",
    /// The status of the last attempt, so a caller can tell "this endpoint has no such route" from a refusal.
    last_status: u16 = 0,
    /// The vendor's own answer to a refused call, kept so the chat can say it instead of "rejected".
    last_error: [512]u8 = [_]u8{0} ** 512,
    last_error_len: usize = 0,

    pub fn detail(self: *Responses) []const u8 {
        return self.last_error[0..self.last_error_len];
    }

    pub fn complete(self: *Responses, request: provider.Request) anyerror!provider.Response {
        if (self.api_key.len == 0) return error.NoApiKey;

        const body = try renderBody(request.allocator, self.*, request);
        const url = try std.fmt.allocPrint(request.allocator, "{s}/responses", .{self.base_url});
        const authorization = try std.fmt.allocPrint(request.allocator, "Bearer {s}", .{self.api_key});
        var headers: [3]kc.Header = undefined;
        var count: usize = 0;
        headers[count] = .{ .name = "Content-Type", .value = "application/json" };
        count += 1;
        headers[count] = .{ .name = "Authorization", .value = authorization };
        count += 1;
        if (self.session_id.len > 0 and provider.isOpenCodeHost(self.base_url)) {
            headers[count] = .{ .name = "x-opencode-session", .value = self.session_id };
            count += 1;
        }

        var client = kc.Client.init(request.allocator);
        const response = kc.post(&client, url, body, headers[0..count], .{ .timeout_ms = self.timeout_ms }) catch {
            self.last_status = 0;
            return error.ModelUnreachable;
        };
        defer response.deinit(request.allocator);
        self.last_status = response.status_code;
        if (response.status_code < 200 or response.status_code > 299) {
            provider.noteFailure(&self.last_error, &self.last_error_len, response.status_code, response.body);
            return error.ModelRejected;
        }
        return parseResponse(request.allocator, response.body) catch error.ModelReplyUnreadable;
    }
};

/// The request body a `/responses` endpoint expects, built from the transcript the agent keeps.
pub fn renderBody(allocator: std.mem.Allocator, config: Responses, request: provider.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"model\":");
    try provider.writeJsonText(allocator, writer, config.model);
    // Nothing is kept on the vendor's side: the transcript in our own store is the only history.
    try writer.writeAll(",\"store\":false");
    if (config.reasoning_effort.len > 0) {
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try provider.writeJsonText(allocator, writer, config.reasoning_effort);
        try writer.writeAll("}");
    }
    if (request.system_prompt.len > 0) {
        try writer.writeAll(",\"instructions\":");
        try provider.writeJsonText(allocator, writer, request.system_prompt);
    }
    try writer.writeAll(",\"input\":[");
    var written: usize = 0;
    for (request.messages) |entry| {
        // A note about a failed run lives in the transcript for the person, never for the vendor.
        if (entry.role == .@"error") continue;
        try writeItem(allocator, writer, entry, &written);
    }
    try writer.writeAll("]");

    if (request.tools.len > 0) {
        try writer.writeAll(",\"tools\":[");
        for (request.tools, 0..) |entry, index| {
            if (index > 0) try writer.writeAll(",");
            try writer.writeAll("{\"type\":\"function\",\"name\":");
            try provider.writeJsonText(allocator, writer, entry.name);
            try writer.writeAll(",\"description\":");
            try provider.writeJsonText(allocator, writer, entry.description);
            try writer.writeAll(",\"parameters\":");
            try writer.writeAll(entry.parameters);
            try writer.writeAll("}");
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
    return out.toOwnedSlice();
}

/// One transcript entry as the 0..N `input` items the route's schema knows: a turn with two tool calls is three.
fn writeItem(allocator: std.mem.Allocator, writer: *std.Io.Writer, entry: message.Message, written: *usize) !void {
    switch (entry.role) {
        .system => try writeMessageItem(allocator, writer, written, "system", "input_text", entry.content),
        .user => try writeMessageItem(allocator, writer, written, "user", "input_text", entry.content),
        .assistant => {
            if (entry.content.len > 0) try writeMessageItem(allocator, writer, written, "assistant", "output_text", entry.content);
            for (entry.tool_calls) |call| {
                // A call with no id can never meet its result, and one half of a pair is a rejected request.
                if (call.id.len == 0) continue;
                try startItem(writer, written, "{\"type\":\"function_call\",\"call_id\":");
                try provider.writeJsonText(allocator, writer, call.id);
                try writer.writeAll(",\"name\":");
                try provider.writeJsonText(allocator, writer, call.name);
                try writer.writeAll(",\"arguments\":");
                try provider.writeJsonText(allocator, writer, call.arguments);
                try writer.writeAll("}");
            }
        },
        .tool => {
            // `output` is a string here and nothing else: the words go out sanitized, and a result with no call id is left out.
            if (entry.tool_call_id.len == 0) return;
            try startItem(writer, written, "{\"type\":\"function_call_output\",\"call_id\":");
            try provider.writeJsonText(allocator, writer, entry.tool_call_id);
            try writer.writeAll(",\"output\":");
            try provider.writeJsonText(allocator, writer, entry.content);
            try writer.writeAll("}");
        },
        .@"error" => {},
    }
}

fn writeMessageItem(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    written: *usize,
    role: []const u8,
    part: []const u8,
    text: []const u8,
) !void {
    try startItem(writer, written, "{\"type\":\"message\",\"role\":");
    try provider.writeJsonText(allocator, writer, role);
    try writer.writeAll(",\"content\":[{\"type\":");
    try provider.writeJsonText(allocator, writer, part);
    try writer.writeAll(",\"text\":");
    try provider.writeJsonText(allocator, writer, text);
    try writer.writeAll("}]}");
}

fn startItem(writer: *std.Io.Writer, written: *usize, prefix: []const u8) !void {
    if (written.* > 0) try writer.writeAll(",");
    try writer.writeAll(prefix);
    written.* += 1;
}

// Pull one assistant turn out of a `/responses` reply: its text, the calls it asked for, and its reasoning.
pub fn parseResponse(allocator: std.mem.Allocator, bytes: []const u8) !provider.Response {
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch return error.ModelReplyUnreadable;
    const root = switch (document) {
        .object => |object| object,
        else => return error.ModelReplyUnreadable,
    };
    const output = switch (root.get("output") orelse return error.ModelReplyUnreadable) {
        .array => |list| if (list.items.len > 0) list.items else return error.ModelReplyUnreadable,
        else => return error.ModelReplyUnreadable,
    };

    var text: std.Io.Writer.Allocating = .init(allocator);
    var reasoning: std.Io.Writer.Allocating = .init(allocator);
    var calls: std.ArrayList(message.ToolCall) = .empty;
    for (output) |item| {
        const object = switch (item) {
            .object => |map| map,
            else => continue,
        };
        const kind = textOf(object.get("type"));
        if (std.mem.eql(u8, kind, "message")) {
            try appendTexts(&text, object.get("content"), "output_text");
        } else if (std.mem.eql(u8, kind, "function_call")) {
            try calls.append(allocator, .{
                .id = textOf(object.get("call_id")),
                .name = textOf(object.get("name")),
                .arguments = textOf(object.get("arguments")),
            });
        } else if (std.mem.eql(u8, kind, "reasoning")) {
            // The trace arrives as `summary` parts on most vendors and as `reasoning_text` parts on this gateway.
            try appendTexts(&reasoning, object.get("summary"), "summary_text");
            try appendTexts(&reasoning, object.get("content"), "reasoning_text");
        }
    }
    return .{
        .text = try text.toOwnedSlice(),
        .reasoning = try reasoning.toOwnedSlice(),
        .tool_calls = try calls.toOwnedSlice(allocator),
    };
}

/// Join the `text` of every part of the wanted type, one per line; a part with no type is taken as the wanted one.
fn appendTexts(out: *std.Io.Writer.Allocating, value: ?std.json.Value, wanted: []const u8) !void {
    const parts = switch (value orelse return) {
        .array => |list| list.items,
        else => return,
    };
    for (parts) |part| {
        const object = switch (part) {
            .object => |map| map,
            else => continue,
        };
        const kind = textOf(object.get("type"));
        if (kind.len > 0 and !std.mem.eql(u8, kind, wanted)) continue;
        const said = textOf(object.get("text"));
        if (said.len == 0) continue;
        if (out.written().len > 0) try out.writer.writeAll("\n");
        try out.writer.writeAll(said);
    }
}

fn textOf(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |text| text,
        else => "",
    };
}

test "a tool result reaches the responses route as a string, even when its bytes are binary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const calls = [_]message.ToolCall{.{ .id = "call_7", .name = "command", .arguments = "{\"command\":\"cat bin\"}" }};
    const messages = [_]message.Message{
        .{ .role = .user, .content = "read the binary" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "\x7fELF\x02\x01 \xff\xfe done", .tool_call_id = "call_7" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
    });

    // The gateway parses this body as JSON, so invalid bytes would reject the whole turn before it is read.
    try std.testing.expect(std.unicode.utf8ValidateSlice(body));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const items = parsed.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("user", items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("function_call", items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call_output", items[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("call_7", items[2].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("\x7fELF\x02\x01 \u{FFFD}\u{FFFD} done", items[2].object.get("output").?.string);
}

test "a tool result with no call id is left out rather than poisoning the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "go" },
        .{ .role = .tool, .content = "orphan", .tool_call_id = "" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &messages,
    });

    try std.testing.expect(std.mem.indexOf(u8, body, "function_call_output") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "orphan") == null);
}

test "the tools an agent carries are named flat, as the responses schema asks" {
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
    const definition = parsed.object.get("tools").?.array.items[0].object;

    try std.testing.expectEqualStrings("function", definition.get("type").?.string);
    try std.testing.expectEqualStrings("command", definition.get("name").?.string);
    try std.testing.expectEqualStrings("object", definition.get("parameters").?.object.get("type").?.string);
    // `store:false` keeps the transcript on our side, where the next turn renders it whole.
    try std.testing.expect(!parsed.object.get("store").?.bool);
}

test "a reply's message and its function call come back as one callable turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body =
        "{\"id\":\"resp_1\",\"object\":\"response\",\"status\":\"completed\",\"output\":[" ++
        "{\"id\":\"rs_1\",\"type\":\"reasoning\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"read the tree first\"}],\"summary\":[]}," ++
        "{\"id\":\"fc_1\",\"type\":\"function_call\",\"status\":\"completed\",\"name\":\"command\",\"call_id\":\"call_9\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}" ++
        "]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", response.tool_calls[0].id);
    try std.testing.expectEqualStrings("command", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", response.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("read the tree first", response.reasoning);
    try std.testing.expectEqualStrings("", response.text);
}

test "a reply that only answers comes back as the text of its message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body =
        "{\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"12 files, all green\"}]}," ++
        "{\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"counted them\"}]}]}";

    const response = try parseResponse(arena.allocator(), body);

    try std.testing.expectEqualStrings("12 files, all green", response.text);
    try std.testing.expectEqualStrings("counted them", response.reasoning);
    try std.testing.expectEqual(@as(usize, 0), response.tool_calls.len);
}

test "a reply with no output is an error rather than an empty answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ModelReplyUnreadable, parseResponse(arena.allocator(), "{\"output\":[]}"));
}
