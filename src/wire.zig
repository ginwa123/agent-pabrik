// What the backend answers with, read into owned values: no JSON slice outlives the call that read it.
const std = @import("std");

pub const Session = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    model: []const u8 = "",
    provider: []const u8 = "",
    cwd: []const u8 = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
    message_count: usize = 0,
};

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "",
};

pub const Message = struct {
    role: []const u8 = "user",
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_call_id: []const u8 = "",
    at_ms: i64 = 0,
};

pub const Listing = struct {
    sessions: []const Session = &.{},
};

pub const Transcript = struct {
    session: Session = .{},
    messages: []const Message = &.{},
};

pub const Posted = struct {
    status: []const u8 = "",
    message: Message = .{},
};

const options: std.json.ParseOptions = .{ .allocate = .alloc_always, .ignore_unknown_fields = true };

fn parse(comptime T: type, arena: std.mem.Allocator, body: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, body, options);
}

pub fn listing(arena: std.mem.Allocator, body: []const u8) !Listing {
    return parse(Listing, arena, body);
}

pub fn transcript(arena: std.mem.Allocator, body: []const u8) !Transcript {
    return parse(Transcript, arena, body);
}

pub fn session(arena: std.mem.Allocator, body: []const u8) !Session {
    return parse(Session, arena, body);
}

pub fn posted(arena: std.mem.Allocator, body: []const u8) !Posted {
    return parse(Posted, arena, body);
}

/// The human half of a tool's JSON report: its `output`, or the raw text when it is not one.
pub fn toolOutput(arena: std.mem.Allocator, body: []const u8) []const u8 {
    const Report = struct { output: []const u8 = "" };
    const report = std.json.parseFromSliceLeaky(Report, arena, body, options) catch return body;
    return if (report.output.len > 0) report.output else body;
}

/// The folder name a new chat is titled after: the last component of its working directory, on any OS.
pub fn folderName(cwd: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, cwd, "/\\");
    if (trimmed.len == 0) return cwd;
    var index = trimmed.len;
    while (index > 0) : (index -= 1) {
        const byte = trimmed[index - 1];
        if (byte == '/' or byte == '\\') return trimmed[index..];
    }
    return trimmed;
}

test "a listing is read into sessions with their working directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body =
        \\{"sessions":[{"id":"s_1","title":"demo","model":"m","provider":"scripted","cwd":"/tmp/project","created_at":7,"updated_at":9,"message_count":3}]}
    ;
    const read = try listing(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), read.sessions.len);
    try std.testing.expectEqualStrings("demo", read.sessions[0].title);
    try std.testing.expectEqualStrings("/tmp/project", read.sessions[0].cwd);
    try std.testing.expectEqual(@as(usize, 3), read.sessions[0].message_count);
}

test "a transcript keeps the tool calls a turn asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body =
        \\{"session":{"id":"s_1","title":"t"},"messages":[{"role":"assistant","content":"on it","tool_calls":[{"id":"c1","name":"command","arguments":"{\"command\":\"pwd\"}"}],"tool_call_id":"","at_ms":2}]}
    ;
    const read = try transcript(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), read.messages.len);
    try std.testing.expectEqualStrings("command", read.messages[0].tool_calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, read.messages[0].tool_calls[0].arguments, "pwd") != null);
}

test "a tool report is shown as the command's output, not as its JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = "{\"ok\":true,\"output\":\"$ pwd\\n/tmp\\n[exit 0]\\n\"}";

    try std.testing.expect(std.mem.indexOf(u8, toolOutput(arena.allocator(), report), "$ pwd") != null);
    try std.testing.expectEqualStrings("not a report", toolOutput(arena.allocator(), "not a report"));
}

test "a chat is titled after the folder it will work in" {
    try std.testing.expectEqualStrings("project", folderName("/Users/ginwa/project/"));
    try std.testing.expectEqualStrings("work", folderName("C:\\work"));
    try std.testing.expectEqualStrings("/", folderName("/"));
}
