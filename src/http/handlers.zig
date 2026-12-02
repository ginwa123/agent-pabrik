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
    try out.writer.writeAll("{\"tools\":[");
    for (app.registry.tools, 0..) |entry, index| {
        if (index > 0) try out.writer.writeAll(",");
        const definition = entry.definition;
        try out.writer.writeAll("{\"name\":");
        try std.json.Stringify.value(definition.name, .{}, &out.writer);
        try out.writer.writeAll(",\"description\":");
        try std.json.Stringify.value(definition.description, .{}, &out.writer);
        try out.writer.writeAll(",\"parameters\":");
        try out.writer.writeAll(definition.parameters);
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("]}");
    return problem.json(res.allocator, try out.toOwnedSlice());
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
    return problem.created(res.allocator, try sessionJson(res.allocator, session));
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
    const rendered = try sessionJson(res.allocator, session);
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
    return problem.json(res.allocator, try sessionJson(res.allocator, (app.sessions.load(id) catch null) orelse session));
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
    try session.conversation().append(session.conversation().ptr, entry);
    app.broker.publish(session.id, .{ .message_added = entry });

    const wants_run = json.fieldBool(document, "run", true);
    var started = false;
    if (wants_run) {
        started = app.spawnRun(session) catch
            return problem.respond(res.allocator, 500, "Internal Server Error", "the run could not be started");
        if (!started) return problem.respond(res.allocator, 409, "Conflict", "this session is already running");
    }

    const body = try json.stringify(res.allocator, PostedMessage{
        .status = if (started) "running" else "idle",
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
    models: ?[]const []const u8 = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

pub fn getConfig(_: Context, _: Request, res: Response) !Response {
    const app = attached orelse return problem.respond(res.allocator, 503, "Service Unavailable", "the app is not running");
    return problem.json(res.allocator, try app.settingsJson(res.allocator));
}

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
    if (body.models) |models| {
        if (models.len > 8) return problem.respond(res.allocator, 422, "Unprocessable Content", "at most eight models");
        for (models) |name| {
            if (std.mem.trim(u8, name, " \t").len == 0) return problem.respond(res.allocator, 422, "Unprocessable Content", "a model name must not be empty");
        }
        settings.models = models;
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
        error.InvalidBaseUrl => "the endpoint must start with http:// or https://",
        error.ModelTooLong => "the model name is too long",
        error.BaseUrlTooLong => "the endpoint is too long",
        error.ApiKeyTooLong => "the key is too long",
        error.TooManyModels => "at most eight models",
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
};

const PostedMessage = struct {
    status: []const u8,
    message: message.Message,
};

fn sessionJson(allocator: std.mem.Allocator, session: *service_mod.Session) ![]u8 {
    return json.stringify(allocator, SessionBody{
        .id = session.id,
        .title = session.title,
        .model = session.model,
        .provider = session.provider,
        .cwd = session.cwd,
        .created_at = session.created_at,
        .updated_at = session.updated_at,
        .message_count = session.entries.items.len,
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
