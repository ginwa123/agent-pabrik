const std = @import("std");

pub const Role = enum { system, user, assistant, tool };

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "",
};

pub const Message = struct {
    role: Role,
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_call_id: []const u8 = "",
    at_ms: i64 = 0,

    pub fn isAssistantToolCall(self: Message) bool {
        return self.role == .assistant and self.tool_calls.len > 0;
    }
};

/// Copy a message and everything it points at into `allocator`, so it outlives the caller's buffer.
pub fn dupe(allocator: std.mem.Allocator, message: Message) !Message {
    const calls = try allocator.alloc(ToolCall, message.tool_calls.len);
    for (message.tool_calls, 0..) |call, index| {
        calls[index] = .{
            .id = try allocator.dupe(u8, call.id),
            .name = try allocator.dupe(u8, call.name),
            .arguments = try allocator.dupe(u8, call.arguments),
        };
    }
    return .{
        .role = message.role,
        .content = try allocator.dupe(u8, message.content),
        .tool_calls = calls,
        .tool_call_id = try allocator.dupe(u8, message.tool_call_id),
        .at_ms = message.at_ms,
    };
}

test "a duplicated message keeps its content after the original buffer is gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var borrowed: [16]u8 = undefined;
    @memcpy(borrowed[0..5], "hello");
    const original: Message = .{ .role = .user, .content = borrowed[0..5] };

    const copy = try dupe(arena.allocator(), original);
    @memset(&borrowed, 'x');

    try std.testing.expectEqualStrings("hello", copy.content);
    try std.testing.expectEqual(Role.user, copy.role);
}

test "an assistant turn carrying tool calls is recognisable without looking at content" {
    const calls = [_]ToolCall{.{ .id = "c1", .name = "command", .arguments = "{}" }};

    try std.testing.expect((Message{ .role = .assistant, .tool_calls = &calls }).isAssistantToolCall());
    try std.testing.expect(!(Message{ .role = .assistant, .content = "done" }).isAssistantToolCall());
    try std.testing.expect(!(Message{ .role = .tool, .tool_call_id = "c1" }).isAssistantToolCall());
}
