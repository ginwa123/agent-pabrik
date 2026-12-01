const std = @import("std");
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");

pub const system_prompt =
    "You are a coding agent running on a developer's machine. " ++
    "You can run shell commands with the command tool. " ++
    "Work in small steps: run one command, read its output, then decide what to do next. " ++
    "When the task is finished, answer in plain prose with no tool call.";

pub const Request = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    system_prompt: []const u8 = system_prompt,
    messages: []const message.Message,
    tools: []const tool.Definition = &.{},
};

pub const Response = struct {
    text: []const u8 = "",
    tool_calls: []const message.ToolCall = &.{},
};

/// A model, as the agent loop sees it: messages and tool definitions in, one turn out.
pub const Provider = struct {
    ptr: *anyopaque,
    complete: *const fn (ptr: *anyopaque, request: Request) anyerror!Response,

    pub fn ask(self: Provider, request: Request) !Response {
        return self.complete(self.ptr, request);
    }
};

pub const Failure = error{NoApiKey} || std.Io.Writer.Error || anyerror;

test "the default system prompt tells the model about the command tool" {
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "command") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "shell") != null);
}
