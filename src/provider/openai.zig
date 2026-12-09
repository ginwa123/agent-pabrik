const std = @import("std");
const kc = @import("kabelweb").client;
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");
const provider = @import("provider.zig");
const responses_mod = @import("responses.zig");
const routes_mod = @import("routes.zig");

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
    /// Set once this turn had to leave `/chat/completions`: every later call goes to the `/responses` sibling.
    responses_route: ?responses_mod.Responses = null,
    /// Which (model, endpoint) pairs this process has learned need that route, so a new run skips the refusal.
    routes: ?*routes_mod.Routes = null,
    /// The vendor's own answer to a refused call, kept so the chat can say it instead of "rejected".
    last_error: [512]u8 = [_]u8{0} ** 512,
    last_error_len: usize = 0,

    pub fn asProvider(self: *OpenAi) provider.Provider {
        return .{ .ptr = self, .complete = complete, .detail = detail };
    }

    fn detail(ptr: *anyopaque) []const u8 {
        const self: *OpenAi = @ptrCast(@alignCast(ptr));
        // Whichever route answered last is the one whose words the person needs to read.
        if (self.responses_route) |*route| {
            if (route.last_error_len > 0) return route.detail();
        }
        return self.last_error[0..self.last_error_len];
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *OpenAi = @ptrCast(@alignCast(ptr));
        if (self.api_key.len == 0) return error.NoApiKey;
        self.recallRoute(request.io);
        if (self.responses_route) |*route| return route.complete(request);

        const body = try renderBody(request.allocator, self.*, request);
        const url = try std.fmt.allocPrint(request.allocator, "{s}/chat/completions", .{self.base_url});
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
        const response = kc.post(&client, url, body, headers[0..count], .{ .timeout_ms = self.timeout_ms }) catch return error.ModelUnreachable;
        defer response.deinit(request.allocator);
        if (response.status_code < 200 or response.status_code > 299) {
            provider.noteFailure(&self.last_error, &self.last_error_len, response.status_code, response.body);
            return self.continueOnResponses(request);
        }
        return parseResponse(request.allocator, response.body) catch error.ModelReplyUnreadable;
    }

    // The chat route refused this call: try the endpoint's `/responses` sibling once, and remember the pair when it answers.
    fn continueOnResponses(self: *OpenAi, request: provider.Request) anyerror!provider.Response {
        self.responses_route = self.responsesConfig();
        if (self.responses_route) |*route| {
            const reply = route.complete(request) catch |err| {
                if (route.last_status == 404 or route.last_status == 405) {
                    // There is no such route here: the chat route's own refusal is the truth, and nothing is learned.
                    self.responses_route = null;
                    return error.ModelRejected;
                }
                if (route.last_error_len > 0) return error.ModelRejected;
                return err;
            };
            if (self.routes) |routes| routes.learn(request.io, self.model, self.base_url);
            return reply;
        }
        return error.ModelRejected;
    }

    fn responsesConfig(self: *OpenAi) responses_mod.Responses {
        return .{
            .base_url = self.base_url,
            .api_key = self.api_key,
            .model = self.model,
            .session_id = self.session_id,
            .timeout_ms = self.timeout_ms,
            .reasoning_effort = self.reasoning_effort,
        };
    }

    /// A pair an earlier turn already learned starts on `/responses`: the chat route would only refuse it again.
    fn recallRoute(self: *OpenAi, io: std.Io) void {
        if (self.responses_route != null) return;
        const routes = self.routes orelse return;
        if (routes.knows(io, self.model, self.base_url)) self.responses_route = self.responsesConfig();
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
    // The one reasoning knob a chat-completions body takes: `thinking`/`enable_thinking` are not part of this protocol.
    if (config.reasoning_effort.len > 0) {
        try writer.writeAll(",\"reasoning_effort\":");
        try std.json.Stringify.value(config.reasoning_effort, .{}, writer);
    }
    try writer.writeAll(",\"messages\":[");

    var written: usize = 0;
    if (request.system_prompt.len > 0) {
        try writer.writeAll("{\"role\":\"system\",\"content\":");
        try provider.writeJsonText(allocator, writer, request.system_prompt);
        try writer.writeAll("}");
        written += 1;
    }
    for (request.messages) |entry| {
        // A note about a failed run lives in the transcript for the person, never for the vendor.
        if (entry.role == .@"error") continue;
        // A tool result that cannot name its call has no pair to complete, and half a pair is a rejected request.
        if (entry.role == .tool and entry.tool_call_id.len == 0) continue;
        if (written > 0) try writer.writeAll(",");
        try writeMessage(allocator, writer, entry);
        written += 1;
    }
    try writer.writeAll("]");

    if (request.tools.len > 0) {
        try writer.writeAll(",\"tools\":[");
        for (request.tools, 0..) |entry, index| {
            if (index > 0) try writer.writeAll(",");
            try writeTool(allocator, writer, entry);
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
    return out.toOwnedSlice();
}

fn writeMessage(allocator: std.mem.Allocator, writer: *std.Io.Writer, entry: message.Message) !void {
    var calls: usize = 0;
    for (entry.tool_calls) |call| {
        if (call.id.len > 0) calls += 1;
    }
    try writer.writeAll("{\"role\":");
    try provider.writeJsonText(allocator, writer, @tagName(entry.role));
    // A tool result is a string on the wire even when the tool said nothing: a missing `content` reads as malformed.
    if (entry.content.len > 0 or entry.role == .tool or (entry.role == .assistant and calls == 0)) {
        try writer.writeAll(",\"content\":");
        try provider.writeJsonText(allocator, writer, entry.content);
    }
    if (entry.role == .tool) {
        try writer.writeAll(",\"tool_call_id\":");
        try provider.writeJsonText(allocator, writer, entry.tool_call_id);
        try writer.writeAll("}");
        return;
    }
    if (calls > 0) {
        try writer.writeAll(",\"tool_calls\":[");
        var emitted: usize = 0;
        for (entry.tool_calls) |call| {
            // A call with no id can never meet its result, and one half of a pair is a rejected request.
            if (call.id.len == 0) continue;
            if (emitted > 0) try writer.writeAll(",");
            emitted += 1;
            try writer.writeAll("{\"id\":");
            try provider.writeJsonText(allocator, writer, call.id);
            try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
            try provider.writeJsonText(allocator, writer, call.name);
            try writer.writeAll(",\"arguments\":");
            try provider.writeJsonText(allocator, writer, call.arguments);
            try writer.writeAll("}}");
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");
}

fn writeTool(allocator: std.mem.Allocator, writer: *std.Io.Writer, entry: tool.Definition) !void {
    try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
    try provider.writeJsonText(allocator, writer, entry.name);
    try writer.writeAll(",\"description\":");
    try provider.writeJsonText(allocator, writer, entry.description);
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

// A gateway stub: it refuses a tool result on `/chat/completions` and answers it on `/responses`, counting the routes.
const Stub = struct {
    io: std.Io,
    server: std.Io.net.Server,
    chat_hits: std.atomic.Value(usize) = .init(0),
    responses_hits: std.atomic.Value(usize) = .init(0),
    /// Set by `serveMissing`: this endpoint has no `/responses` route at all.
    refuse_responses: bool = false,

    const refusal = "{\"error\":{\"message\":\"Upstream request failed: [validation_error] Validation failed: input/2/output: must be string\",\"type\":\"server_error\"}}";
    const answer = "{\"id\":\"resp_1\",\"object\":\"response\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"the tool said hi\"}]}]}";

    fn start(io: std.Io) !Stub {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .io = io, .server = try address.listen(io, .{}) };
    }

    fn serve(self: *Stub, wanted: usize) void {
        var served: usize = 0;
        while (served < wanted) : (served += 1) {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var request: [16 * 1024]u8 = undefined;
            var used: usize = 0;
            var read_buffer: [1024]u8 = undefined;
            var reader = stream.reader(self.io, &read_buffer);
            while (used < request.len) {
                var slice: [1][]u8 = .{request[used..]};
                const got = reader.interface.readVec(&slice) catch break;
                if (got == 0) break;
                used += got;
                if (std.mem.indexOf(u8, request[0..used], "\r\n\r\n")) |end| {
                    const head = request[0 .. end + 4];
                    const body_len = contentLength(head);
                    while (used < head.len + body_len and used < request.len) {
                        var more: [1][]u8 = .{request[used..]};
                        const extra = reader.interface.readVec(&more) catch break;
                        if (extra == 0) break;
                        used += extra;
                    }
                    break;
                }
            }
            const head = request[0..used];
            const chat = std.mem.indexOf(u8, head, "/chat/completions") != null;
            if (chat) {
                _ = self.chat_hits.fetchAdd(1, .monotonic);
            } else {
                _ = self.responses_hits.fetchAdd(1, .monotonic);
            }
            const body = if (chat) refusal else if (self.refuse_responses) "" else answer;
            const status = if (chat) "400 Bad Request" else if (self.refuse_responses) "404 Not Found" else "200 OK";
            var write_buffer: [1024]u8 = undefined;
            var writer = stream.writer(self.io, &write_buffer);
            var reply: [512]u8 = undefined;
            const written = std.fmt.bufPrint(
                &reply,
                "HTTP/1.1 {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                .{ status, body.len, body },
            ) catch return;
            writer.interface.writeAll(written) catch return;
            writer.interface.flush() catch return;
            stream.shutdown(self.io, .send) catch {};
        }
    }

    /// The same stub with no `/responses` route: an endpoint of a vendor that never had one.
    fn serveMissing(self: *Stub, wanted: usize) void {
        self.refuse_responses = true;
        self.serve(wanted);
    }

    fn contentLength(head: []const u8) usize {
        var it = std.mem.splitSequence(u8, head, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
        }
        return 0;
    }
};

/// The transcript that broke: a tool call and the result it answers with.
const tool_turn = [_]message.Message{
    .{ .role = .user, .content = "list the files" },
    .{ .role = .assistant, .tool_calls = &.{.{ .id = "call_1", .name = "command", .arguments = "{\"command\":\"ls\"}" }} },
    .{ .role = .tool, .content = "README.md", .tool_call_id = "call_1" },
};

test "a refused tool turn continues on the endpoint's responses route" {
    var stub = try Stub.start(std.testing.io);
    defer stub.server.deinit(std.testing.io);
    const thread = try std.Thread.spawn(.{}, Stub.serve, .{ &stub, 2 });
    defer thread.join();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{stub.server.socket.address.getPort()});
    var routes = routes_mod.Routes{};
    var remote = OpenAi{ .base_url = base_url, .api_key = "k", .model = "m", .routes = &routes };

    const reply = try remote.asProvider().ask(.{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &tool_turn,
    });

    try std.testing.expectEqualStrings("the tool said hi", reply.text);
    try std.testing.expectEqual(@as(usize, 1), stub.chat_hits.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), stub.responses_hits.load(.monotonic));
    // The pair is remembered, so the next turn starts where this one landed.
    try std.testing.expect(routes.knows(std.testing.io, "m", base_url));
}

test "a route an earlier turn learned is the one the next run starts on" {
    var stub = try Stub.start(std.testing.io);
    defer stub.server.deinit(std.testing.io);
    const thread = try std.Thread.spawn(.{}, Stub.serve, .{ &stub, 1 });
    defer thread.join();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{stub.server.socket.address.getPort()});
    var routes = routes_mod.Routes{};
    routes.learn(std.testing.io, "m", base_url);
    var remote = OpenAi{ .base_url = base_url, .api_key = "k", .model = "m", .routes = &routes };

    const reply = try remote.asProvider().ask(.{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &tool_turn,
    });

    try std.testing.expectEqualStrings("the tool said hi", reply.text);
    try std.testing.expectEqual(@as(usize, 0), stub.chat_hits.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), stub.responses_hits.load(.monotonic));
}

test "an endpoint with no responses route keeps its chat refusal" {
    var stub = try Stub.start(std.testing.io);
    defer stub.server.deinit(std.testing.io);
    const thread = try std.Thread.spawn(.{}, Stub.serveMissing, .{ &stub, 2 });
    defer thread.join();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{stub.server.socket.address.getPort()});
    var routes = routes_mod.Routes{};
    var remote = OpenAi{ .base_url = base_url, .api_key = "k", .model = "m", .routes = &routes };
    const model = remote.asProvider();

    try std.testing.expectError(error.ModelRejected, model.ask(.{
        .allocator = allocator,
        .io = std.testing.io,
        .messages = &tool_turn,
    }));

    // The words are the chat route's own, and nothing was learned from an endpoint that has no sibling.
    try std.testing.expect(std.mem.indexOf(u8, model.failure(), "input/2/output") != null);
    try std.testing.expect(!routes.knows(std.testing.io, "m", base_url));
}

test "a tool result with no call id never reaches the chat wire" {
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

    try std.testing.expect(std.mem.indexOf(u8, body, "orphan") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "tool_call_id") == null);
}

test "a tool result that is not valid utf-8 still goes out as a string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "cat the binary" },
        .{ .role = .tool, .content = "ELF \xff\xfe done", .tool_call_id = "call_1" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .system_prompt = "",
        .messages = &messages,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const result = parsed.object.get("messages").?.array.items[1];

    // `std.json.Stringify` would have emitted an array of numbers here; the vendor reads `content` as a string.
    try std.testing.expectEqualStrings("ELF \u{FFFD}\u{FFFD} done", result.object.get("content").?.string);
    // Even an empty tool result keeps its `content`, so no vendor reads it as a missing output.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"\"") == null);
}

test "an empty tool result still carries a content string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "go" },
        .{ .role = .tool, .content = "", .tool_call_id = "call_1" },
    };

    const body = try renderBody(allocator, .{ .base_url = "http://x", .api_key = "k", .model = "m" }, .{
        .allocator = allocator,
        .io = std.testing.io,
        .system_prompt = "",
        .messages = &messages,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const result = parsed.object.get("messages").?.array.items[1];

    try std.testing.expectEqualStrings("", result.object.get("content").?.string);
    try std.testing.expectEqualStrings("call_1", result.object.get("tool_call_id").?.string);
}
