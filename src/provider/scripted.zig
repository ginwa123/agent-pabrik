const std = @import("std");
const message = @import("../agent/message.zig");
const provider = @import("provider.zig");
const json = @import("../json.zig");

/// A provider with a fixed script that records what it was asked, so a test sees what the loop sent.
pub const Scripted = struct {
    steps: []const provider.Response,
    step: usize = 0,
    requests: usize = 0,
    last_message_count: usize = 0,
    last_role: ?message.Role = null,
    last_tool_output: []const u8 = "",
    last_system_prompt: []const u8 = "",

    pub fn init(steps: []const provider.Response) Scripted {
        return .{ .steps = steps };
    }

    pub fn asProvider(self: *Scripted) provider.Provider {
        return .{ .ptr = self, .complete = complete };
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *Scripted = @ptrCast(@alignCast(ptr));
        self.requests += 1;
        self.last_message_count = request.messages.len;
        self.last_system_prompt = request.system_prompt;
        if (request.messages.len > 0) {
            const last = request.messages[request.messages.len - 1];
            self.last_role = last.role;
            self.last_tool_output = last.content;
        }
        if (self.steps.len == 0) return .{ .text = "no script" };
        const index = @min(self.step, self.steps.len - 1);
        self.step += 1;
        return self.steps[index];
    }
};

/// The `--provider scripted` demo: the prompt becomes the shell command, so the whole loop runs offline.
pub const Demo = struct {
    max_output_bytes: usize = 2000,

    pub fn asProvider(self: *Demo) provider.Provider {
        return .{ .ptr = self, .complete = complete };
    }

    fn complete(ptr: *anyopaque, request: provider.Request) anyerror!provider.Response {
        const self: *Demo = @ptrCast(@alignCast(ptr));
        const last = if (request.messages.len > 0) request.messages[request.messages.len - 1] else return .{ .text = "Nothing to do." };

        if (last.role == .tool) {
            const text = if (last.content.len > self.max_output_bytes) last.content[0..self.max_output_bytes] else last.content;
            return .{ .text = try std.fmt.allocPrint(request.allocator, "The command finished.\n\n{s}", .{text}) };
        }
        if (last.role != .user) return .{ .text = "Nothing to do." };

        const escaped = try json.stringify(request.allocator, last.content);
        const arguments = try std.fmt.allocPrint(request.allocator, "{{\"command\":{s}}}", .{escaped});
        const calls = try request.allocator.alloc(message.ToolCall, 1);
        calls[0] = .{ .id = "call_1", .name = "command", .arguments = arguments };
        return .{ .text = "Running it.", .tool_calls = calls };
    }
};

test "the scripted provider returns its steps in order and counts the requests" {
    const steps = [_]provider.Response{
        .{ .text = "first" },
        .{ .text = "second" },
    };
    var scripted = Scripted.init(&steps);
    const model = scripted.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const one = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &.{} });
    const two = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &.{} });

    try std.testing.expectEqualStrings("first", one.text);
    try std.testing.expectEqualStrings("second", two.text);
    try std.testing.expectEqual(@as(usize, 2), scripted.requests);
}

test "the scripted provider reports the shape of the request it was handed" {
    const steps = [_]provider.Response{.{ .text = "ok" }};
    var scripted = Scripted.init(&steps);
    const model = scripted.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "hello" },
        .{ .role = .tool, .content = "tool says hi", .tool_call_id = "c1" },
    };

    _ = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &messages });

    try std.testing.expectEqual(@as(usize, 2), scripted.last_message_count);
    try std.testing.expectEqual(message.Role.tool, scripted.last_role.?);
    try std.testing.expectEqualStrings("tool says hi", scripted.last_tool_output);
}

test "the demo provider turns a prompt into a command tool call" {
    var demo = Demo{};
    const model = demo.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = [_]message.Message{.{ .role = .user, .content = "ls -1" }};

    const response = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &messages });

    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.len);
    try std.testing.expectEqualStrings("command", response.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls -1\"}", response.tool_calls[0].arguments);
}

test "the demo provider answers with the tool output instead of calling again" {
    var demo = Demo{};
    const model = demo.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = [_]message.Message{
        .{ .role = .user, .content = "ls -1" },
        .{ .role = .tool, .content = "$ ls -1\nREADME.md\n", .tool_call_id = "call_1" },
    };

    const response = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &messages });

    try std.testing.expectEqual(@as(usize, 0), response.tool_calls.len);
    try std.testing.expect(std.mem.indexOf(u8, response.text, "README.md") != null);
}

test "a prompt with quotes survives the round trip into tool arguments" {
    var demo = Demo{};
    const model = demo.asProvider();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = [_]message.Message{.{ .role = .user, .content = "echo \"quoted\"" }};

    const response = try model.ask(.{ .allocator = arena.allocator(), .io = std.testing.io, .messages = &messages });
    const parsed = try json.parse(struct { command: []const u8 }, arena.allocator(), response.tool_calls[0].arguments);

    try std.testing.expectEqualStrings("echo \"quoted\"", parsed.command);
}
