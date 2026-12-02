const std = @import("std");
const args_mod = @import("args.zig");
const config_mod = @import("../config.zig");
const app_mod = @import("../app.zig");
const server = @import("../http/server.zig");
const json = @import("../json.zig");
const loop = @import("../agent/loop.zig");
const tool = @import("../agent/tool.zig");
const command = @import("../tools/command.zig");
const mcp = @import("../mcp/server.zig");
const mcp_stdio = @import("../mcp/stdio.zig");
const log_mod = @import("../log.zig");

pub const Streams = struct {
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

/// The CLI: every feature the server has, reachable without a socket. stdout carries one JSON object, nothing else.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    argv: []const []const u8,
    streams: Streams,
) !u8 {
    const parsed = args_mod.parse(argv) catch |err| {
        try streams.stderr.print("agent-pabrik: {s}\n\n", .{@errorName(err)});
        try streams.stderr.writeAll(args_mod.usage);
        return 2;
    };

    switch (parsed.verb) {
        .help => {
            try streams.stderr.writeAll(args_mod.usage);
            return 0;
        },
        .tools => return listTools(allocator, io, streams),
        .mcp => return serveMcp(allocator, io, streams),
        else => {},
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const config = try resolveConfig(arena.allocator(), io, environ, parsed, streams);

    const app = app_mod.App.init(allocator, io, config) catch |err| {
        try streams.stderr.print("agent-pabrik: the app could not start: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer app.deinit();

    return switch (parsed.verb) {
        .serve => blk: {
            server.serve(app) catch |err| {
                try streams.stderr.print("agent-pabrik: the server stopped: {s}\n", .{@errorName(err)});
                break :blk @as(u8, 1);
            };
            break :blk 0;
        },
        .run => runOnce(allocator, app, parsed, streams),
        .sessions => listSessions(allocator, app, streams),
        .show => showSession(allocator, app, parsed, streams),
        else => 0,
    };
}

fn resolveConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    parsed: args_mod.Parsed,
    streams: Streams,
) !config_mod.Config {
    var config: config_mod.Config = .{};
    const path = if (parsed.config_path.len > 0)
        parsed.config_path
    else if (environ.get("AGENT_PABRIK_CONFIG")) |value|
        value
    else
        "agent-pabrik.json";

    if (std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024))) |bytes| {
        const file = config_mod.parseFile(allocator, bytes) catch {
            try streams.stderr.print("agent-pabrik: {s} is not valid JSON\n", .{path});
            return error.BadConfig;
        };
        config.applyFile(file);
    } else |_| {}

    config.fromEnvironment(environ);
    config.applyOverrides(parsed.overrides);
    return config;
}

fn runOnce(gpa: std.mem.Allocator, app: *app_mod.App, parsed: args_mod.Parsed, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const session = blk: {
        if (parsed.session_id.len > 0) {
            const existing = (try app.sessions.load(parsed.session_id)) orelse {
                try streams.stderr.print("agent-pabrik: there is no session {s}\n", .{parsed.session_id});
                return 1;
            };
            break :blk existing;
        }
        break :blk try app.sessions.create(parsed.prompt, parsed.cwd, app.config.model);
    };
    if (parsed.prompt.len > 0) {
        try session.conversation().append(session.conversation().ptr, .{
            .role = .user,
            .content = parsed.prompt,
            .at_ms = app.clock.nowMs(),
        });
    }

    var sink = CliSink{ .stderr = streams.stderr };
    const outcome = app.runNow(allocator, session, .{ .ptr = &sink, .emit = CliSink.emit }) catch |err| {
        try streams.stderr.print("agent-pabrik: the run failed: {s}\n", .{@errorName(err)});
        return 1;
    };

    const body = try json.stringify(allocator, .{
        .session_id = session.id,
        .status = @tagName(outcome.status),
        .text = outcome.text,
        .steps = outcome.steps,
        .tool_calls = outcome.tool_calls,
    });
    try streams.stdout.writeAll(body);
    try streams.stdout.writeAll("\n");
    return if (outcome.status == .failed) 1 else 0;
}

fn listSessions(gpa: std.mem.Allocator, app: *app_mod.App, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const rows = app.sessions.list(allocator) catch {
        try streams.stderr.writeAll("agent-pabrik: the sessions could not be read\n");
        return 1;
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"sessions\":[");
    for (rows, 0..) |row, index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.writeAll("{\"id\":");
        try std.json.Stringify.value(row.id, .{}, &out.writer);
        try out.writer.writeAll(",\"title\":");
        try std.json.Stringify.value(row.title, .{}, &out.writer);
        try out.writer.print(",\"message_count\":{d},\"updated_at\":{d}}}", .{ row.message_count, row.updated_at });
    }
    try out.writer.writeAll("]}");
    try streams.stdout.writeAll(out.written());
    try streams.stdout.writeAll("\n");
    return 0;
}

fn showSession(gpa: std.mem.Allocator, app: *app_mod.App, parsed: args_mod.Parsed, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    if (parsed.session_id.len == 0) {
        try streams.stderr.writeAll("agent-pabrik: show needs a session id\n");
        return 2;
    }
    const session = (try app.sessions.load(parsed.session_id)) orelse {
        try streams.stderr.print("agent-pabrik: there is no session {s}\n", .{parsed.session_id});
        return 1;
    };
    const transcript = try session.transcript(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"id\":");
    try std.json.Stringify.value(session.id, .{}, &out.writer);
    try out.writer.writeAll(",\"title\":");
    try std.json.Stringify.value(session.title, .{}, &out.writer);
    try out.writer.writeAll(",\"messages\":[");
    for (transcript, 0..) |entry, index| {
        if (index > 0) try out.writer.writeAll(",");
        try std.json.Stringify.value(entry, .{}, &out.writer);
    }
    try out.writer.writeAll("]}");
    try streams.stdout.writeAll(out.written());
    try streams.stdout.writeAll("\n");
    return 0;
}

fn listTools(gpa: std.mem.Allocator, io: std.Io, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runner = command.Runner.init(io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const registry: tool.Registry = .{ .tools = &tools };
    const definitions = try registry.definitions(allocator);

    const body = try json.stringify(allocator, .{ .tools = definitions });
    try streams.stdout.writeAll(body);
    try streams.stdout.writeAll("\n");
    return 0;
}

/// `mcp` is the stdio transport: newline-delimited JSON-RPC on stdin/stdout, the way an MCP client speaks.
fn serveMcp(gpa: std.mem.Allocator, io: std.Io, streams: Streams) !u8 {
    var runner = command.Runner.init(io, .{});
    const tools = [_]tool.Tool{runner.asTool()};
    const dispatcher = mcp.Dispatcher{ .tools = .{ .tools = &tools }, .io = io };
    return mcp_stdio.serve(dispatcher, gpa, streams.stdin, streams.stdout, streams.stderr);
}

const CliSink = struct {
    stderr: *std.Io.Writer,

    fn emit(ptr: *anyopaque, event: loop.Event) void {
        const self: *CliSink = @ptrCast(@alignCast(ptr));
        switch (event) {
            .run_started => self.stderr.writeAll("[run] started\n") catch {},
            .message_added => |entry| {
                if (entry.role != .assistant or entry.content.len == 0) return;
                self.stderr.print("[assistant] {s}\n", .{entry.content}) catch {};
            },
            .tool_started => |started| self.stderr.print("[tool] {s} {s}\n", .{ started.name, started.arguments }) catch {},
            .tool_finished => |finished| self.stderr.print("[tool] {s} {s}\n", .{ finished.name, if (finished.ok) "ok" else "failed" }) catch {},
            .run_finished => |finished| self.stderr.print("[run] {s} after {d} step(s)\n", .{ @tagName(finished.status), finished.steps }) catch {},
        }
    }
};

test "tools prints one JSON object naming the command tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [1024]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    var input_buffer: [64]u8 = undefined;
    var input = std.Io.Reader.fixed(input_buffer[0..0]);

    var env = std.process.Environ.Map.init(arena.allocator());
    defer env.deinit();
    const code = try run(arena.allocator(), std.testing.io, &env, &.{"tools"}, .{
        .stdin = &input,
        .stdout = &output,
        .stderr = &errors,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), output.buffered(), .{ .allocate = .alloc_always });

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("tools").?.array.items.len);
    try std.testing.expectEqualStrings("command", parsed.object.get("tools").?.array.items[0].object.get("name").?.string);
}

test "mcp answers one request from stdin on stdout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [1024]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    const request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n";
    var input = std.Io.Reader.fixed(request);

    var env = std.process.Environ.Map.init(arena.allocator());
    defer env.deinit();
    const code = try run(arena.allocator(), std.testing.io, &env, &.{"mcp"}, .{
        .stdin = &input,
        .stdout = &output,
        .stderr = &errors,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), output.buffered(), .{ .allocate = .alloc_always });

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("result").?.object.get("tools").?.array.items.len);
}

test "an unimplemented verb exits with the usage code rather than starting a server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_buffer: [512]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    var error_buffer: [2048]u8 = undefined;
    var errors = std.Io.Writer.fixed(&error_buffer);
    var input = std.Io.Reader.fixed("");

    var env = std.process.Environ.Map.init(arena.allocator());
    defer env.deinit();
    const code = try run(arena.allocator(), std.testing.io, &env, &.{"teleport"}, .{
        .stdin = &input,
        .stdout = &output,
        .stderr = &errors,
    });

    try std.testing.expectEqual(@as(u8, 2), code);
    try std.testing.expect(std.mem.indexOf(u8, errors.buffered(), "usage") != null);
}
