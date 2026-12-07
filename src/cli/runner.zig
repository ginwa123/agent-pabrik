const std = @import("std");
const kc = @import("kabelweb").client;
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
const mcp_pool = @import("../mcp/pool.zig");
const catalog_tools = @import("../tools/catalog_tools.zig");
const process_tool = @import("../tools/process_tool.zig");
const file_tools = @import("../tools/file_tools.zig");
const plan_tools = @import("../tools/plan_tools.zig");
const memory_tools = @import("../tools/memory_tools.zig");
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
        .tools => return listTools(allocator, io, environ, parsed, streams),
        .cancel => return cancelRun(allocator, io, environ, parsed, streams),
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
    // Everything that spawns inherits this process's environment, plus a call's own variables.
    app.useEnvironment(environ);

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
    // The same path is where a settings change lands, so a restart finds what the window saved.
    config.config_path = path;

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
    try out.writer.print("],\"running\":{s}}}", .{if (app.sessions.isRunning(parsed.session_id)) "true" else "false"});
    try streams.stdout.writeAll(out.written());
    try streams.stdout.writeAll("\n");
    return 0;
}

/// `cancel` asks a running server to stop one chat's run: the one intent a fresh CLI process cannot reach itself.
fn cancelRun(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, parsed: args_mod.Parsed, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    if (parsed.session_id.len == 0) {
        try streams.stderr.writeAll("agent-pabrik: cancel needs a session id\n");
        return 2;
    }
    const config = try resolveConfig(allocator, io, environ, parsed, streams);
    const base = if (parsed.server.len > 0)
        parsed.server
    else
        try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ config.host, config.port });
    const url = try std.fmt.allocPrint(allocator, "{s}/api/sessions/{s}/run", .{ base, parsed.session_id });

    var client = kc.Client.init(allocator);
    const response = kc.delete(&client, url, &.{}, .{ .timeout_ms = 10_000 }) catch {
        try streams.stderr.print("agent-pabrik: {s} could not be reached\n", .{base});
        return 1;
    };
    defer response.deinit(allocator);
    // The server's own answer, because stdout is the machine channel.
    try streams.stdout.writeAll(response.body);
    try streams.stdout.writeAll("\n");
    return if (response.status_code >= 200 and response.status_code < 300) 0 else 1;
}

/// `tools` prints the surface a run would expose: `command`, the catalog tools when there is a catalog, every MCP tool.
fn listTools(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, parsed: args_mod.Parsed, streams: Streams) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const config = try resolveConfig(allocator, io, environ, parsed, streams);
    // The same pool the server dials, so what this prints is what a run would really have.
    var pool = try mcp_pool.Pool.connect(allocator, io, config.mcp_servers);
    defer pool.deinit();
    var known = pool.catalog();
    var search: catalog_tools.Search = .{ .catalog = &known };
    var view: catalog_tools.View = .{ .catalog = &known };
    var call: catalog_tools.Call = .{ .catalog = &known };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"tools\":[");
    var written: usize = 0;
    var definitions: [app_mod.builtin_tools]tool.Definition = undefined;
    for (app_mod.builtinDefinitions(&definitions)) |definition| try writeTool(writer, definition, "builtin", "", &written);
    // The browsing tools are exposed only when there is something to browse, exactly as a run decides.
    if (!known.isEmpty()) {
        try writeTool(writer, search.asTool().definition, "builtin", "", &written);
        try writeTool(writer, view.asTool().definition, "builtin", "", &written);
        try writeTool(writer, call.asTool().definition, "builtin", "", &written);
        for (known.entries) |entry| try writeTool(writer, entry.tool.definition, "mcp", entry.server, &written);
    }
    try writer.writeAll("],\"failed_servers\":[");
    for (pool.failures.items, 0..) |failure, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(failure.server, .{}, writer);
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.value(failure.reason, .{}, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    try streams.stdout.writeAll(out.written());
    try streams.stdout.writeAll("\n");
    return 0;
}

fn writeTool(writer: *std.Io.Writer, definition: tool.Definition, kind: []const u8, server_name: []const u8, written: *usize) !void {
    if (written.* > 0) try writer.writeAll(",");
    written.* += 1;
    try writer.writeAll("{\"name\":");
    try std.json.Stringify.value(definition.name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.value(definition.description, .{}, writer);
    try writer.writeAll(",\"parameters\":");
    try writer.writeAll(definition.parameters);
    try writer.writeAll(",\"kind\":");
    try std.json.Stringify.value(kind, .{}, writer);
    try writer.writeAll(",\"server\":");
    try std.json.Stringify.value(server_name, .{}, writer);
    try writer.writeAll("}");
}

/// `mcp` is the stdio transport: newline-delimited JSON-RPC on stdin/stdout, the way an MCP client speaks.
fn serveMcp(gpa: std.mem.Allocator, io: std.Io, streams: Streams) !u8 {
    var runner = command.Runner.init(io, .{});
    // The stateless tools only: a stdio server has no session, so the plan and the notes have nowhere to go.
    const tools = [_]tool.Tool{ runner.asTool(), file_tools.ReadFile.asTool(), file_tools.WriteFile.asTool(), file_tools.TextReplace.asTool(), file_tools.RemoveFile.asTool() };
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

test "tools prints one JSON object naming every built-in a run carries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_buffer: [65536]u8 = undefined;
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
    const listed = parsed.object.get("tools").?.array.items;
    try std.testing.expectEqual(app_mod.builtin_tools, listed.len);
    try std.testing.expectEqualStrings("command", listed[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("process", listed[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("read_file", listed[2].object.get("name").?.string);
    try std.testing.expectEqualStrings("write_file", listed[3].object.get("name").?.string);
    try std.testing.expectEqualStrings("text_replace", listed[4].object.get("name").?.string);
    try std.testing.expectEqualStrings("remove_file", listed[5].object.get("name").?.string);
    try std.testing.expectEqualStrings("get_plan", listed[6].object.get("name").?.string);
    try std.testing.expectEqualStrings("update_plan", listed[7].object.get("name").?.string);
    try std.testing.expectEqualStrings("save_memory", listed[8].object.get("name").?.string);
    try std.testing.expectEqualStrings("load_memory", listed[9].object.get("name").?.string);
}

test "mcp answers one request from stdin on stdout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_buffer: [65536]u8 = undefined;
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
    // The stateless surface: the shell, and the four tools that only touch files.
    const listed = parsed.object.get("result").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), listed.len);
    try std.testing.expectEqualStrings("command", listed[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("read_file", listed[1].object.get("name").?.string);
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
