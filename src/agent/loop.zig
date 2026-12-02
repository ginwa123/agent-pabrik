const std = @import("std");
const message = @import("message.zig");
const tool = @import("tool.zig");
const provider = @import("../provider/provider.zig");
const clock_mod = @import("../clock.zig");

pub const Status = enum { finished, step_limit, failed };

pub const Event = union(enum) {
    run_started,
    message_added: message.Message,
    tool_started: struct {
        id: []const u8,
        name: []const u8,
        arguments: []const u8,
    },
    tool_finished: struct {
        id: []const u8,
        name: []const u8,
        ok: bool,
        output: []const u8,
    },
    run_finished: struct {
        status: Status,
        text: []const u8,
        steps: usize,
    },
};

pub const Sink = struct {
    ptr: *anyopaque,
    emit: *const fn (ptr: *anyopaque, event: Event) void,
};

/// The transcript the loop reads and writes: appending is the implementation's job to own the memory.
pub const Conversation = struct {
    ptr: *anyopaque,
    append: *const fn (ptr: *anyopaque, entry: message.Message) anyerror!void,
    messages: *const fn (ptr: *anyopaque) []const message.Message,
};

pub const Deps = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    model: provider.Provider,
    tools: tool.Registry,
    conversation: Conversation,
    clock: clock_mod.Clock,
    sink: ?Sink = null,
    max_steps: usize = 8,
    system_prompt: []const u8 = provider.system_prompt,
    /// The session's working directory, handed to every tool call that does not name one.
    cwd: []const u8 = "",
};

pub const Outcome = struct {
    status: Status,
    text: []const u8,
    steps: usize,
    tool_calls: usize,
};

/// One agent run: ask the model, run whatever tools it asked for, feed the results back, stop when it answers.
pub fn run(deps: Deps) !Outcome {
    var steps: usize = 0;
    var executed: usize = 0;
    emit(deps.sink, .run_started);

    while (steps < deps.max_steps) {
        steps += 1;
        var scratch = std.heap.ArenaAllocator.init(deps.allocator);
        defer scratch.deinit();

        const definitions = try deps.tools.definitions(scratch.allocator());
        const response = deps.model.ask(.{
            .allocator = scratch.allocator(),
            .io = deps.io,
            .system_prompt = deps.system_prompt,
            .messages = deps.conversation.messages(deps.conversation.ptr),
            .tools = definitions,
        }) catch |err| {
            emit(deps.sink, .{ .run_finished = .{ .status = .failed, .text = @errorName(err), .steps = steps } });
            return err;
        };

        if (response.tool_calls.len == 0) {
            try append(deps, .{ .role = .assistant, .content = response.text, .at_ms = deps.clock.nowMs() });
            const text = try deps.allocator.dupe(u8, response.text);
            emit(deps.sink, .{ .run_finished = .{ .status = .finished, .text = text, .steps = steps } });
            return .{ .status = .finished, .text = text, .steps = steps, .tool_calls = executed };
        }

        try append(deps, .{
            .role = .assistant,
            .content = response.text,
            .tool_calls = response.tool_calls,
            .at_ms = deps.clock.nowMs(),
        });

        for (response.tool_calls) |call| {
            emit(deps.sink, .{ .tool_started = .{ .id = call.id, .name = call.name, .arguments = call.arguments } });
            const outcome = deps.tools.execute(.{
                .allocator = scratch.allocator(),
                .io = deps.io,
                .call = .{ .id = call.id, .name = call.name, .arguments = call.arguments },
                .cwd = deps.cwd,
            });
            executed += 1;
            emit(deps.sink, .{ .tool_finished = .{ .id = call.id, .name = call.name, .ok = outcome.ok, .output = outcome.output } });
            try append(deps, .{
                .role = .tool,
                .content = outcome.output,
                .tool_call_id = call.id,
                .at_ms = deps.clock.nowMs(),
            });
        }
    }

    const text = try deps.allocator.dupe(u8, "the step limit was reached before the model answered");
    emit(deps.sink, .{ .run_finished = .{ .status = .step_limit, .text = text, .steps = steps } });
    return .{ .status = .step_limit, .text = text, .steps = steps, .tool_calls = executed };
}

fn append(deps: Deps, entry: message.Message) !void {
    try deps.conversation.append(deps.conversation.ptr, entry);
    emit(deps.sink, .{ .message_added = entry });
}

fn emit(sink: ?Sink, event: Event) void {
    const target = sink orelse return;
    target.emit(target.ptr, event);
}

const Transcript = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(message.Message) = .empty,

    fn init(allocator: std.mem.Allocator) Transcript {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *Transcript) void {
        self.arena.deinit();
    }

    fn conversation(self: *Transcript) Conversation {
        return .{ .ptr = self, .append = appendImpl, .messages = messagesImpl };
    }

    fn appendImpl(ptr: *anyopaque, entry: message.Message) anyerror!void {
        const self: *Transcript = @ptrCast(@alignCast(ptr));
        try self.entries.append(self.arena.allocator(), try message.dupe(self.arena.allocator(), entry));
    }

    fn messagesImpl(ptr: *anyopaque) []const message.Message {
        const self: *Transcript = @ptrCast(@alignCast(ptr));
        return self.entries.items;
    }

    fn roles(self: *Transcript, allocator: std.mem.Allocator) ![]message.Role {
        const list = try allocator.alloc(message.Role, self.entries.items.len);
        for (self.entries.items, 0..) |entry, index| list[index] = entry.role;
        return list;
    }
};

const Collector = struct {
    events: std.ArrayList(Event) = .empty,
    allocator: std.mem.Allocator,

    fn sink(self: *Collector) Sink {
        return .{ .ptr = self, .emit = collect };
    }

    fn collect(ptr: *anyopaque, event: Event) void {
        const self: *Collector = @ptrCast(@alignCast(ptr));
        self.events.append(self.allocator, event) catch {};
    }

    fn count(self: *Collector, tag: std.meta.Tag(Event)) usize {
        var total: usize = 0;
        for (self.events.items) |event| {
            if (std.meta.activeTag(event) == tag) total += 1;
        }
        return total;
    }
};

test "the loop runs the tool the model asked for and answers from its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "call_1", .name = "command", .arguments = "{\"command\":\"echo loop-ran-this\"}" }}) },
        .{ .text = "done" },
    };
    var scripted = @import("../provider/scripted.zig").Scripted.init(&steps);
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const registry: tool.Registry = .{ .tools = @constCast(&[_]tool.Tool{runner.asTool()}) };
    var transcript = Transcript.init(allocator);
    defer transcript.deinit();
    var collector = Collector{ .allocator = allocator };

    const outcome = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted.asProvider(),
        .tools = registry,
        .conversation = transcript.conversation(),
        .clock = .{ .io = std.testing.io },
        .sink = collector.sink(),
        .max_steps = 4,
    });

    try std.testing.expectEqual(Status.finished, outcome.status);
    try std.testing.expectEqualStrings("done", outcome.text);
    try std.testing.expectEqual(@as(usize, 2), outcome.steps);
    try std.testing.expectEqual(@as(usize, 1), outcome.tool_calls);
    try std.testing.expectEqual(@as(usize, 3), transcript.entries.items.len);
    try std.testing.expectEqual(message.Role.tool, transcript.entries.items[1].role);
    try std.testing.expect(std.mem.indexOf(u8, transcript.entries.items[1].content, "loop-ran-this") != null);
    try std.testing.expectEqualStrings("done", transcript.entries.items[2].content);
}

test "the transcript the model sees carries the tool result, so the next turn is informed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "command", .arguments = "{\"command\":\"echo visible-to-the-model\"}" }}) },
        .{ .text = "done" },
    };
    var scripted = @import("../provider/scripted.zig").Scripted.init(&steps);
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const registry: tool.Registry = .{ .tools = @constCast(&[_]tool.Tool{runner.asTool()}) };
    var transcript = Transcript.init(allocator);
    defer transcript.deinit();

    _ = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted.asProvider(),
        .tools = registry,
        .conversation = transcript.conversation(),
        .clock = .{ .io = std.testing.io },
        .max_steps = 4,
    });

    try std.testing.expectEqual(@as(usize, 2), scripted.requests);
    try std.testing.expectEqual(message.Role.tool, scripted.last_role.?);
    try std.testing.expect(std.mem.indexOf(u8, scripted.last_tool_output, "visible-to-the-model") != null);
}

test "the loop stops at the step limit and says so instead of running forever" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "command", .arguments = "{\"command\":\"echo again\"}" }}) },
    };
    var scripted = @import("../provider/scripted.zig").Scripted.init(&steps);
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const registry: tool.Registry = .{ .tools = @constCast(&[_]tool.Tool{runner.asTool()}) };
    var transcript = Transcript.init(allocator);
    defer transcript.deinit();
    var collector = Collector{ .allocator = allocator };

    const outcome = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted.asProvider(),
        .tools = registry,
        .conversation = transcript.conversation(),
        .clock = .{ .io = std.testing.io },
        .sink = collector.sink(),
        .max_steps = 2,
    });

    try std.testing.expectEqual(Status.step_limit, outcome.status);
    try std.testing.expectEqual(@as(usize, 2), outcome.steps);
    try std.testing.expectEqual(@as(usize, 2), outcome.tool_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.count(.run_finished));
}

test "a model failure ends the run as failed rather than as a silent success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var transcript = Transcript.init(allocator);
    defer transcript.deinit();
    var collector = Collector{ .allocator = allocator };
    var broken = Broken{};

    const result = run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = .{ .ptr = &broken, .complete = brokenComplete },
        .tools = .{ .tools = &.{} },
        .conversation = transcript.conversation(),
        .clock = .{ .io = std.testing.io },
        .sink = collector.sink(),
    });

    try std.testing.expectError(error.ModelUnavailable, result);
    try std.testing.expectEqual(@as(usize, 1), collector.count(.run_finished));
}

const Broken = struct {};

fn brokenComplete(_: *anyopaque, _: provider.Request) anyerror!provider.Response {
    return error.ModelUnavailable;
}

test "an unknown tool call is reported to the model as a failed tool, not as a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "teleport", .arguments = "{}" }}) },
        .{ .text = "giving up" },
    };
    var scripted = @import("../provider/scripted.zig").Scripted.init(&steps);
    var transcript = Transcript.init(allocator);
    defer transcript.deinit();

    const outcome = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted.asProvider(),
        .tools = .{ .tools = &.{} },
        .conversation = transcript.conversation(),
        .clock = .{ .io = std.testing.io },
        .max_steps = 3,
    });

    try std.testing.expectEqual(Status.finished, outcome.status);
    try std.testing.expect(std.mem.indexOf(u8, transcript.entries.items[1].content, "teleport") != null);
}
