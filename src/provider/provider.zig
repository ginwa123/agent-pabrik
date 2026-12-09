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

/// The vendor's own sentence about a refused call, behind its status, in a buffer that outlives the reply.
pub fn noteFailure(buffer: *[512]u8, length: *usize, status: u16, body: []const u8) void {
    var scratch: [4096]u8 = undefined;
    const said = std.mem.trim(u8, vendorMessage(body, &scratch), " \t\r\n");
    // The status is always readable: the words are cut rather than the sentence losing its head.
    const words = said[0..@min(said.len, buffer.len - 8)];
    const written = std.fmt.bufPrint(buffer, "{d}: {s}", .{ status, words }) catch "";
    length.* = written.len;
}

/// True for the opencode.ai gateway, whose routes ask for the conversation id in a header of its own.
pub fn isOpenCodeHost(base_url: []const u8) bool {
    return std.mem.indexOf(u8, base_url, "//opencode.ai/") != null;
}

// The text with every invalid sequence replaced by U+FFFD: `std.json.Stringify` would emit such a slice as numbers.
pub fn sanitizeUtf8(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return allocator.dupe(u8, text);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
        if (width > 0 and index + width <= text.len) {
            if (std.unicode.utf8Decode(text[index..][0..width])) |_| {
                try out.writer.writeAll(text[index..][0..width]);
                index += width;
                continue;
            } else |_| {}
        }
        try out.writer.writeAll("\u{FFFD}");
        index += 1;
    }
    return out.toOwnedSlice();
}

/// One JSON string on the wire, with the bytes a vendor cannot read already replaced.
pub fn writeJsonText(allocator: std.mem.Allocator, writer: *std.Io.Writer, text: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(text)) return std.json.Stringify.value(text, .{}, writer);
    const clean = try sanitizeUtf8(allocator, text);
    defer allocator.free(clean);
    try std.json.Stringify.value(clean, .{}, writer);
}

test "a binary tool result keeps its text and marks the bytes no reader can take" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const poison = "ls\n\x7fELF\x02\x01 \xff\xfe done\n";

    const clean = try sanitizeUtf8(allocator, poison);

    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
    try std.testing.expect(std.mem.indexOf(u8, clean, "\u{FFFD}") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "ls\n") == 0);
    try std.testing.expect(std.mem.endsWith(u8, clean, " done\n"));
    // A string that is already valid is handed back untouched, so a plain transcript pays no replacement.
    const same = try sanitizeUtf8(allocator, "héllo ✓");
    try std.testing.expectEqualStrings("héllo ✓", same);
}

test "a json string of invalid bytes is a string, never an array of numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(allocator);

    try writeJsonText(allocator, &out.writer, "hi \xff\xfe");

    const document = try std.json.parseFromSliceLeaky(std.json.Value, allocator, out.written(), .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("hi \u{FFFD}\u{FFFD}", document.string);
}

test "the default system prompt tells the model about the command tool" {
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "command") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "shell") != null);
}

test "the default system prompt asks for a plan on work that spans steps" {
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "update_plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_prompt, "outlives the transcript") != null);
}
