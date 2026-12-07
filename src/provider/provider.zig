const std = @import("std");
const message = @import("../agent/message.zig");
const tool = @import("../agent/tool.zig");

pub const system_prompt =
    "You are a coding agent running on a developer's machine. " ++
    "You can run shell commands with the command tool; read, write, edit and delete files with read_file, write_file, text_replace and remove_file; and keep a task plan with update_plan and get_plan. " ++
    "Work in small steps: act, read the result, then decide what to do next. " ++
    "For any task that needs more than a couple of steps, write a plan with update_plan before you start and keep it current after each finished step: the plan is shown to you again before every step and outlives the transcript, so it is where your progress is safe. " ++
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
    /// What the model said to itself before answering, when the vendor returns it.
    reasoning: []const u8 = "",
    /// Those thinking blocks as JSON, verbatim: only Anthropic demands them back, and only with their signatures.
    reasoning_raw: []const u8 = "",
    tool_calls: []const message.ToolCall = &.{},
};

/// A model, as the agent loop sees it: messages and tool definitions in, one turn out.
pub const Provider = struct {
    ptr: *anyopaque,
    complete: *const fn (ptr: *anyopaque, request: Request) anyerror!Response,
    /// What the last failure actually said, so a chat can show the vendor's words instead of an error name.
    detail: *const fn (ptr: *anyopaque) []const u8 = noDetail,

    pub fn ask(self: Provider, request: Request) !Response {
        return self.complete(self.ptr, request);
    }

    pub fn failure(self: Provider) []const u8 {
        return self.detail(self.ptr);
    }
};

fn noDetail(_: *anyopaque) []const u8 {
    return "";
}

/// The sentence inside a refused reply: `error.message`, `message`, or the body itself when it is not JSON.
pub fn vendorMessage(body: []const u8, scratch: []u8) []const u8 {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const document = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), body, .{}) catch return body;
    if (document != .object) return body;
    const error_value = document.object.get("error") orelse document.object.get("message") orelse return body;
    return switch (error_value) {
        .string => |text| text,
        .object => |map| switch (map.get("message") orelse return body) {
            .string => |text| text,
            else => body,
        },
        else => body,
    };
}

pub const Failure = error{NoApiKey} || std.Io.Writer.Error || anyerror;

test "the default system prompt tells the model about the command tool" {
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "command") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "shell") != null);
}

test "the default system prompt asks for a plan on work that spans steps" {
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "update_plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "outlives the transcript") != null);
}
