const std = @import("std");
const mcp = @import("server.zig");

/// Messages are newline-delimited JSON-RPC. The cap keeps a hostile or broken client from growing one line without bound.
pub const max_line_bytes: usize = 64 * 1024;

/// MCP stdio transport: newline-delimited JSON-RPC on stdin/stdout; diagnostics only on stderr.
pub fn serve(
    dispatcher: mcp.Dispatcher,
    allocator: std.mem.Allocator,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const buffer = allocator.alloc(u8, max_line_bytes) catch return 1;
    defer allocator.free(buffer);

    var used: usize = 0;
    while (true) {
        const read = stdin.readSliceShort(buffer[used..]) catch |err| {
            stderr.print("agent-pabrik mcp: stdin could not be read: {s}\n", .{@errorName(err)}) catch {};
            return 1;
        };
        if (read == 0) {
            if (used > 0) try answer(dispatcher, allocator, stdout, buffer[0..used]);
            return 0;
        }
        used += read;

        while (std.mem.indexOfScalar(u8, buffer[0..used], '\n')) |end| {
            try answer(dispatcher, allocator, stdout, buffer[0..end]);
            std.mem.copyForwards(u8, buffer[0..], buffer[end + 1 .. used]);
            used -= end + 1;
        }
        if (used == buffer.len) {
            stderr.writeAll("agent-pabrik mcp: one request line is longer than 64 KiB\n") catch {};
            return 1;
        }
    }
}

fn answer(
    dispatcher: mcp.Dispatcher,
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    line: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const reply = dispatcher.handle(arena.allocator(), trimmed);
    if (reply.body.len == 0) return;
    try stdout.writeAll(reply.body);
    try stdout.writeAll("\n");
    try stdout.flush();
}

test "a request on stdin becomes one reply line on stdout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const tools = [_]@import("../agent/tool.zig").Tool{runner.asTool()};
    const dispatcher = mcp.Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [512]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    var input = std.Io.Reader.fixed("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n");

    const code = try serve(dispatcher, arena.allocator(), &input, &output, &errors);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), std.mem.trim(u8, output.buffered(), "\n"), .{ .allocate = .alloc_always });

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("id").?.integer);
}

test "several messages arriving in one read are answered in order, one line each" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const tools = [_]@import("../agent/tool.zig").Tool{runner.asTool()};
    const dispatcher = mcp.Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    var output_buffer: [8192]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [512]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    var input = std.Io.Reader.fixed(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"command\",\"arguments\":{\"command\":\"echo stdio-works\"}}}\n",
    );

    const code = try serve(dispatcher, arena.allocator(), &input, &output, &errors);
    const written = output.buffered();

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, written, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, written, "\"tools\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "stdio-works") != null);
    const first = std.mem.indexOf(u8, written, "\"id\":1") orelse return error.MissingFirstReply;
    const second = std.mem.indexOf(u8, written, "\"id\":2") orelse return error.MissingSecondReply;
    try std.testing.expect(first < second);
}

test "a last line with no trailing newline is still answered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = @import("../tools/command.zig").Runner.init(std.testing.io, .{});
    const tools = [_]@import("../agent/tool.zig").Tool{runner.asTool()};
    const dispatcher = mcp.Dispatcher{ .tools = .{ .tools = &tools }, .io = std.testing.io };

    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [512]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    var input = std.Io.Reader.fixed("{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"ping\"}");

    const code = try serve(dispatcher, arena.allocator(), &input, &output, &errors);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), std.mem.trim(u8, output.buffered(), "\n"), .{ .allocate = .alloc_always });

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(i64, 42), parsed.object.get("id").?.integer);
}
