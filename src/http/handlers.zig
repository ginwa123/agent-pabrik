const std = @import("std");
const kserver = @import("kabelweb").server;
const app_mod = @import("../app.zig");
const problem = @import("problem.zig");
const json = @import("../json.zig");
const message = @import("../agent/message.zig");
const store_mod = @import("../session/store.zig");
const service_mod = @import("../session/service.zig");
const mcp = @import("../mcp/server.zig");
const config_mod = @import("../config.zig");
const tool_mod = @import("../tools/command.zig");
const tool_kind = @import("../agent/tool.zig");
const catalog_tools = @import("../tools/catalog_tools.zig");

const Context = kserver.HttpContext;
const Request = kserver.HttpRequest;
const Response = kserver.HttpResponse;

var attached: ?*app_mod.App = null;

pub fn attach(app: *app_mod.App) void {
    attached = app;
}

pub fn detach() void {
    attached = null;
}

pub fn health(_: Context, _: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const body = try json.stringify(res.allocator, .{
        .status = "ok",
        .service = "agent-pabrik",
        .provider = @tagName(app.config.provider),
        .model = app.config.model,
    });
    return problem.json(res.allocator, body);
}

pub fn listTools(_: Context, _: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    var out: std.Io.Writer.Allocating = .init(res.allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"tools\":[");
    var written: usize = 0;
    // The built-ins a run really carries: the shell, its process companion, the file, plan and memory tools.
    var definitions: [app_mod.builtin_tools]tool_kind.Definition = undefined;
    for (app_mod.builtinDefinitions(&definitions)) |definition| {
        if (written > 0) try writer.writeAll(",");
        try writeToolRow(writer, definition, "builtin", "");
        written += 1;
    }
    // With a catalog the browsing tools are exposed too, so this listing is the surface a run really has.
    if (!app.catalog.isEmpty()) {
        for ([_]tool_kind.Definition{ catalog_tools.search_definition, catalog_tools.view_definition, catalog_tools.call_definition }) |definition| {
            if (written > 0) try writer.writeAll(",");
            try writeToolRow(writer, definition, "builtin", "");
            written += 1;
        }
    }
    // The catalog is what the agent may discover: every MCP tool this process could run, with its server.
    for (app.catalog.entries) |entry| {
        if (written > 0) try writer.writeAll(",");
        try writeToolRow(writer, entry.tool.definition, "mcp", entry.server);
        written += 1;
    }
    try writer.writeAll("],\"failed_servers\":[");
    for (app.pool.failures.items, 0..) |failure, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(failure.server, .{}, writer);
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.value(failure.reason, .{}, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    return problem.json(res.allocator, try out.toOwnedSlice());
}

fn writeToolRow(writer: *std.Io.Writer, definition: tool_kind.Definition, kind: []const u8, server: []const u8) !void {
    try writer.writeAll("{\"name\":");
    try std.json.Stringify.value(definition.name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.value(definition.description, .{}, writer);
    try writer.writeAll(",\"parameters\":");
    try writer.writeAll(definition.parameters);
    try writer.writeAll(",\"kind\":");
    try std.json.Stringify.value(kind, .{}, writer);
    try writer.writeAll(",\"server\":");
    try std.json.Stringify.value(server, .{}, writer);
    try writer.writeAll("}");
}

pub fn createSession(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const document = if (req.body.len == 0) null else json.parse(std.json.Value, ctx.allocator, req.body) catch
        return problem.respond(res.allocator, 400, "Bad Request", "the body is not valid JSON");
    const title = if (document) |value| json.fieldText(value, "title") else "";
    const cwd = if (document) |value| json.fieldText(value, "cwd") else "";
    if (cwd.len > 0 and !std.fs.path.isAbsolute(cwd)) return problem.respond(res.allocator, 422, "Unprocessable Content", "the \"cwd\" must be an absolute directory");
    const model = if (document) |value| json.fieldText(value, "model") else "";
    const session = app.sessions.create(title, cwd, model) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the session could not be stored");
    return problem.created(res.allocator, try sessionJson(res.allocator, session, false));
}

pub fn listSessions(_: Context, _: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const rows = app.sessions.list(res.allocator) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the sessions could not be read");
    var out: std.Io.Writer.Allocating = .init(res.allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"sessions\":[");
    for (rows, 0..) |row, index| {
        if (index > 0) try out.writer.writeAll(",");
        try writeRow(&out.writer, row);
    }
    try out.writer.writeAll("]}");
    return problem.json(res.allocator, try out.toOwnedSlice());
}

pub fn showSession(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    const session = (app.sessions.load(id) catch null) orelse
        return problem.respond(res.allocator, 404, "Not Found", "there is no such session");
    const transcript = session.transcript(ctx.allocator) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the transcript could not be read");

    var out: std.Io.Writer.Allocating = .init(res.allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"session\":");
    const rendered = try sessionJson(res.allocator, session, app.sessions.isRunning(id));
    try out.writer.writeAll(rendered);
    try out.writer.writeAll(",\"messages\":[");
    for (transcript, 0..) |entry, index| {
        if (index > 0) try out.writer.writeAll(",");
        try std.json.Stringify.value(entry, .{}, &out.writer);
    }
    try out.writer.writeAll("]}");
    return problem.json(res.allocator, try out.toOwnedSlice());
}

/// One chat, one model: the next run of this session asks it, and no other chat is touched.
pub fn patchSession(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    const session = (app.sessions.load(id) catch null) orelse
        return problem.respond(res.allocator, 404, "Not Found", "there is no such session");
    const body = json.parse(SettingsBody, ctx.allocator, req.body) catch
        return problem.respond(res.allocator, 400, "Bad Request", "the body is not valid JSON");
    const model = body.model orelse return problem.respond(res.allocator, 400, "Bad Request", "a session change names a \"model\"");
    const trimmed = std.mem.trim(u8, model, " \t");
    if (trimmed.len == 0) return problem.respond(res.allocator, 422, "Unprocessable Content", "the model must not be empty");
    app.sessions.setModel(id, trimmed) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the session could not be updated");
    return problem.json(res.allocator, try sessionJson(res.allocator, (app.sessions.load(id) catch null) orelse session, app.sessions.isRunning(id)));
}

pub fn deleteSession(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    _ = ctx;
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    if ((app.sessions.load(id) catch null) == null) return problem.respond(res.allocator, 404, "Not Found", "there is no such session");
    app.sessions.remove(id) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the session could not be removed");
    return problem.noContent(res.allocator);
}

/// Stop the run in flight: the loop ends at the next step, and the command it waits on is killed.
pub fn cancelRun(_: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    if ((app.sessions.load(id) catch null) == null) return problem.respond(res.allocator, 404, "Not Found", "there is no such session");
    const stopped = app.cancelRun(id);
    const body = try json.stringify(res.allocator, .{
        .cancelled = stopped,
        .reason = if (stopped) "" else "no run is in flight on this chat",
    });
    return problem.json(res.allocator, body);
}

pub fn postMessage(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    const session = (app.sessions.load(id) catch null) orelse
        return problem.respond(res.allocator, 404, "Not Found", "there is no such session");

    const document = json.parse(std.json.Value, ctx.allocator, req.body) catch
        return problem.respond(res.allocator, 400, "Bad Request", "the body is not valid JSON");
    const content = json.fieldText(document, "content");
    if (content.len == 0) return problem.respond(res.allocator, 422, "Unprocessable Content", "a message needs a non-empty \"content\"");

    const entry: message.Message = .{ .role = .user, .content = content, .at_ms = app.clock.nowMs() };
    const wants_run = json.fieldBool(document, "run", true);
    var started = false;
    if (wants_run) {
        // A second message while the agent works is a queued turn: kept in order, and run when this one ends.
        started = app.postTurn(session, content) catch
            return problem.respond(res.allocator, 500, "Internal Server Error", "the message could not be kept");
    } else {
        try session.conversation().append(session.conversation().ptr, entry);
        app.broker.publish(session.id, .{ .message_added = entry });
    }

    const body = try json.stringify(res.allocator, PostedMessage{
        .status = if (started) "running" else if (wants_run) "queued" else "idle",
        .message = entry,
    });
    return problem.accepted(res.allocator, body);
}

pub fn eventStream(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const id = req.params.get("id") orelse return problem.respond(res.allocator, 400, "Bad Request", "the route needs a session id");
    const session = (app.sessions.load(id) catch null) orelse
        return problem.respond(res.allocator, 404, "Not Found", "there is no such session");
    const client = ctx.client_id orelse
        return problem.respond(res.allocator, 500, "Internal Server Error", "this route is not an event stream");

    app.broker.subscribe(client, session.id) catch
        return problem.respond(res.allocator, 500, "Internal Server Error", "the stream could not subscribe");
    const ready = try json.stringify(res.allocator, .{ .type = "stream.ready", .session_id = session.id });
    app.broker.send(session.id, "stream.ready", ready);
    return error.WouldBlock;
}

/// What the window may change at runtime: provider, model, endpoint, key, and the two ceilings.
pub const SettingsBody = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// The agents a chat may pick: a map of name → vendor details, or a plain list of names.
    agents: ?std.json.Value = null,
    /// The key `agents` replaced: a window or a script written before the rename still works.
    models: ?std.json.Value = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
    /// The MCP servers a save names: a map of name → {command, args} or {url, headers}, dialled on the next start.
    mcp_servers: ?std.json.Value = null,
};

pub fn getConfig(_: Context, _: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    return problem.json(res.allocator, try app.settingsJson(res.allocator));
}

/// POST /api/config/test — one tiny completion through the agent the pane names, so "uji koneksi" proves something.
pub fn testConfig(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const body = if (req.body.len == 0) TestBody{} else json.parse(TestBody, ctx.allocator, req.body) catch
        return problem.respond(res.allocator, 400, "Bad Request", "the body is not valid JSON");
    const named = std.mem.trim(u8, body.agent orelse "", " \t\r\n");
    const name = if (named.len > 0) named else app.config.model;
    const result = app.testAgent(ctx.allocator, name);

    var out: std.Io.Writer.Allocating = .init(res.allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"ok\":");
    try out.writer.writeAll(if (result.ok) "true" else "false");
    try out.writer.writeAll(",\"agent\":");
    try std.json.Stringify.value(name, .{}, &out.writer);
    try out.writer.writeAll(",\"message\":");
    try std.json.Stringify.value(result.message, .{}, &out.writer);
    try out.writer.writeAll("}");
    return problem.json(res.allocator, try out.toOwnedSlice());
}

/// The one field a connection test reads: which agent to dial. Empty means the one a new chat starts on.
const TestBody = struct {
    agent: ?[]const u8 = null,
};

pub fn patchConfig(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    if (req.body.len == 0) return problem.respond(res.allocator, 400, "Bad Request", "a settings change needs a JSON body");
    const body = json.parse(SettingsBody, ctx.allocator, req.body) catch
        return problem.respond(res.allocator, 400, "Bad Request", "the body is not valid JSON");

    var settings: app_mod.App.Settings = .{};
    if (body.provider) |name| {
        settings.provider = config_mod.providerFromName(name) orelse
            return problem.respond(res.allocator, 422, "Unprocessable Content", "the provider is \"scripted\" or \"openai\"");
    }
    if (body.model) |model| {
        const trimmed = std.mem.trim(u8, model, " \t");
        if (trimmed.len == 0) return problem.respond(res.allocator, 422, "Unprocessable Content", "the model must not be empty");
        settings.model = trimmed;
    }
    if (body.agents orelse body.models) |value| {
        const agents = config_mod.modelsFrom(ctx.allocator, value) catch
            return problem.respond(res.allocator, 422, "Unprocessable Content", "agents is a map of name → provider details, or a list of names");
        if (agents.len > app_mod.max_models) return problem.respond(res.allocator, 422, "Unprocessable Content", "at most eight agents");
        settings.models = agents;
    }
    if (body.mcp_servers) |value| {
        settings.mcp_servers = config_mod.serversFrom(ctx.allocator, value) catch
            return problem.respond(res.allocator, 422, "Unprocessable Content", "mcp_servers is a map of name → {command, args} or {url, headers}");
    }
    if (body.base_url) |base_url| settings.base_url = std.mem.trim(u8, base_url, " \t");
    if (body.api_key) |api_key| settings.api_key = std.mem.trim(u8, api_key, " \t");
    if (body.max_steps) |max_steps| {
        if (max_steps == 0 or max_steps > 64) return problem.respond(res.allocator, 422, "Unprocessable Content", "max_steps is 1 to 64");
        settings.max_steps = max_steps;
    }
    if (body.shell_timeout_sec) |timeout| {
        if (timeout == 0 or timeout > tool_mod.max_timeout_sec) return problem.respond(res.allocator, 422, "Unprocessable Content", "shell_timeout_sec is 1 to 600");
        settings.shell_timeout_sec = timeout;
    }

    app.apply(settings) catch |err| return problem.respond(res.allocator, 422, "Unprocessable Content", switch (err) {
        error.InvalidBaseUrl => "an endpoint must start with http:// or https://",
        error.ModelNameEmpty => "a model name must not be empty",
        error.ModelTooLong => "the model name is too long",
        error.BaseUrlTooLong => "the endpoint is too long",
        error.ApiKeyTooLong => "the key is too long",
        error.TooManyModels => "at most eight models",
        error.TooManyMcpServers => "at most eight MCP servers",
        error.McpServerNameEmpty => "an MCP server needs a name",
        error.McpServerTooLong => "an MCP server value is too long",
        error.InvalidMcpUrl => "an MCP server url must start with http:// or https://",
        error.McpServerTransport => "an MCP server names either a command or a url, never both",
        error.UnknownTool => "a tool name is not one of this process's built-ins",
    });
    return problem.json(res.allocator, try app.settingsJson(res.allocator));
}

pub fn mcpPost(ctx: Context, req: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    const dispatcher = mcp.Dispatcher{ .tools = app.registry, .io = app.io };
    const reply = dispatcher.handle(ctx.allocator, req.body);
    if (reply.body.len == 0) return problem.noContent(res.allocator);
    return kserver.HttpResponse.init(reply.status, if (reply.status == 202) "Accepted" else "OK", res.allocator)
        .withJson(reply.body);
}

const SessionBody = struct {
    id: []const u8,
    title: []const u8,
    model: []const u8,
    provider: []const u8,
    cwd: []const u8,
    created_at: i64,
    updated_at: i64,
    message_count: usize,
    /// A run is in flight: the one fact a window needs to know whether Send would be refused.
    running: bool,
};

const PostedMessage = struct {
    status: []const u8,
    message: message.Message,
};

fn sessionJson(allocator: std.mem.Allocator, session: *service_mod.Session, running: bool) ![]u8 {
    return json.stringify(allocator, SessionBody{
        .id = session.id,
        .title = session.title,
        .model = session.model,
        .provider = session.provider,
        .cwd = session.cwd,
        .created_at = session.created_at,
        .updated_at = session.updated_at,
        .message_count = session.entries.items.len,
        .running = running,
    });
}

fn writeRow(writer: *std.Io.Writer, row: store_mod.Row) !void {
    try writer.writeAll("{\"id\":");
    try std.json.Stringify.value(row.id, .{}, writer);
    try writer.writeAll(",\"title\":");
    try std.json.Stringify.value(row.title, .{}, writer);
    try writer.writeAll(",\"model\":");
    try std.json.Stringify.value(row.model, .{}, writer);
    try writer.writeAll(",\"provider\":");
    try std.json.Stringify.value(row.provider, .{}, writer);
    try writer.writeAll(",\"cwd\":");
    try std.json.Stringify.value(row.cwd, .{}, writer);
    try writer.print(",\"created_at\":{d},\"updated_at\":{d},\"message_count\":{d}}}", .{ row.created_at, row.updated_at, row.message_count });
}
