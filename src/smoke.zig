// One real REST round trip with no window: what a build (and CI) runs to prove the client talks to a backend.
const std = @import("std");
const api = @import("api.zig");
const wire = @import("wire.zig");

pub const Options = struct {
    base_url: []const u8,
    /// The folder the smoke chat works in; the command runs there, so its output names the folder.
    cwd: []const u8,
    prompt: []const u8 = "pwd",
};

const attempt_ms: usize = 250;
const attempts: usize = 60;

/// Create a session bound to `cwd`, post one message, and wait for the agent's answer.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var client = api.Client.init(gpa, options.base_url);
    defer client.deinit();
    const transport = client.transport().withArena(arena.allocator());
    const stdout = std.Io.File.stdout();

    const health = transport.perform(.{ .path = "/health" });
    if (!health.ok()) return refuse(io, stdout, "health", health);

    const created = transport.perform(.{
        .method = "POST",
        .path = "/api/sessions",
        .body = try std.fmt.allocPrint(arena.allocator(), "{{\"title\":{s},\"cwd\":{s}}}", .{
            try quote(arena.allocator(), wire.folderName(options.cwd)),
            try quote(arena.allocator(), options.cwd),
        }),
    });
    if (created.status != 201) return refuse(io, stdout, "create", created);
    const session = try wire.session(arena.allocator(), created.body);

    const path = try std.fmt.allocPrint(arena.allocator(), "/api/sessions/{s}/messages", .{session.id});
    const posted = transport.perform(.{
        .method = "POST",
        .path = path,
        .body = try std.fmt.allocPrint(arena.allocator(), "{{\"content\":{s}}}", .{try quote(arena.allocator(), options.prompt)}),
    });
    if (posted.status != 202) return refuse(io, stdout, "post", posted);

    var read: wire.Transcript = .{};
    var round: usize = 0;
    while (round < attempts) : (round += 1) {
        std.Io.sleep(io, .fromMilliseconds(attempt_ms), .awake) catch {};
        const shown = transport.perform(.{ .path = try std.fmt.allocPrint(arena.allocator(), "/api/sessions/{s}", .{session.id}) });
        if (!shown.ok()) return refuse(io, stdout, "show", shown);
        read = try wire.transcript(arena.allocator(), shown.body);
        if (ended(read.messages)) break;
    }

    for (read.messages) |message| try say(io, stdout, message);
    const summary = try std.fmt.allocPrint(arena.allocator(), "{{\"ok\":true,\"session_id\":{s},\"cwd\":{s},\"messages\":{d}}}\n", .{
        try quote(arena.allocator(), session.id),
        try quote(arena.allocator(), session.cwd),
        read.messages.len,
    });
    try stdout.writeStreamingAll(io, summary);
    return if (read.messages.len > 0) 0 else 1;
}

fn ended(messages: []const wire.Message) bool {
    if (messages.len == 0) return false;
    const last = messages[messages.len - 1];
    return std.mem.eql(u8, last.role, "assistant") and last.tool_calls.len == 0;
}

fn say(io: std.Io, stdout: std.Io.File, message: wire.Message) !void {
    var line: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer line.deinit();
    try line.writer.print("[{s}] ", .{message.role});
    try line.writer.writeAll(if (std.mem.eql(u8, message.role, "tool")) short(message.content) else message.content);
    try line.writer.writeAll("\n");
    try stdout.writeStreamingAll(io, line.written());
}

/// A tool report is JSON inside the transcript: the sentence it carries is what a reader wants.
fn short(content: []const u8) []const u8 {
    return wire.toolOutput(std.heap.page_allocator, content);
}

fn refuse(io: std.Io, stdout: std.Io.File, step: []const u8, answer: api.Result) !u8 {
    var line: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer line.deinit();
    if (answer.failed) {
        line.writer.print("{{\"ok\":false,\"step\":\"{s}\",\"error\":\"{s}\"}}\n", .{ step, answer.error_message }) catch {};
    } else {
        line.writer.print("{{\"ok\":false,\"step\":\"{s}\",\"status\":{d},\"body\":\"{s}\"}}\n", .{ step, answer.status, answer.body }) catch {};
    }
    try stdout.writeStreamingAll(io, line.written());
    return 1;
}

fn quote(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try std.json.Stringify.value(text, .{}, &out.writer);
    return out.toOwnedSlice();
}
