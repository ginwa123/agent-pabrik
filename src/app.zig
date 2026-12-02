const std = @import("std");
const kserver = @import("kabelweb").server;
const database = @import("databases").database;
const config_mod = @import("config.zig");
const json = @import("json.zig");
const log_mod = @import("log.zig");
const ids_mod = @import("ids.zig");
const clock_mod = @import("clock.zig");
const tool = @import("agent/tool.zig");
const loop = @import("agent/loop.zig");
const provider = @import("provider/provider.zig");
const scripted = @import("provider/scripted.zig");
const openai = @import("provider/openai.zig");
const command = @import("tools/command.zig");
const store_mod = @import("session/store.zig");
const service_mod = @import("session/service.zig");
const sse = @import("http/sse.zig");

/// Everything one process needs: the database, the sessions, the one tool, the model, and the SSE fan-out.
pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    db: database.Db = .{},
    db_path: [:0]const u8 = "",
    store: store_mod.Store = undefined,
    sessions: service_mod.Service = undefined,
    generator: ids_mod.Generator = undefined,
    clock: clock_mod.Clock = undefined,
    runner: command.Runner = undefined,
    tools: [1]tool.Tool = undefined,
    registry: tool.Registry = undefined,
    broker: sse.Broker = undefined,
    demo: scripted.Demo = .{},
    remote: openai.OpenAi = undefined,
    logger: log_mod.Logger = undefined,
    // The values a runtime settings change installs: the config points here, so nothing dangles.
    model_buf: [128]u8 = undefined,
    model_len: usize = 0,
    base_url_buf: [256]u8 = undefined,
    base_url_len: usize = 0,
    api_key_buf: [256]u8 = undefined,
    api_key_len: usize = 0,
    models_buf: [8][128]u8 = undefined,
    models_lens: [8]usize = [_]usize{0} ** 8,
    // The slice the config points at must outlive the call that installs it, so it lives here.
    models_ptrs: [8][]const u8 = undefined,
    models_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: config_mod.Config) !*App {
        try std.Io.Dir.cwd().createDirPath(io, config.data_dir);
        const path = try config.databasePath(allocator);
        errdefer allocator.free(path);

        const app = try allocator.create(App);
        errdefer allocator.destroy(app);
        app.* = .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .db_path = path,
        };
        try database.open(&app.db, io, .{ .sqlite_path = path });

        app.store = .{ .allocator = allocator, .db = &app.db };
        try app.store.migrate();
        app.generator = ids_mod.Generator.init(ids_mod.seedFromClock(io));
        app.clock = clock_mod.Clock.init(io);
        app.logger = log_mod.Logger.init(io);
        app.sessions = service_mod.Service.init(allocator, io, app.store, app.clock, &app.generator, config.model, @tagName(config.provider));
        app.runner = command.Runner.init(io, .{
            .timeout_sec = config.shell_timeout_sec,
            .max_output_bytes = config.shell_max_output_bytes,
        });
        app.tools = .{app.runner.asTool()};
        app.registry = .{ .tools = &app.tools };
        app.broker = sse.Broker.init(allocator, io);
        app.remote = .{
            .base_url = config.base_url,
            .api_key = config.api_key,
            .model = config.model,
        };
        return app;
    }

    pub fn deinit(self: *App) void {
        self.broker.deinit();
        self.sessions.deinit();
        self.db.deinit();
        self.allocator.free(self.db_path);
        self.allocator.destroy(self);
    }

    pub fn model(self: *App, scratch: std.mem.Allocator) !provider.Provider {
        _ = scratch;
        return switch (self.config.provider) {
            .scripted => self.demo.asProvider(),
            .openai => self.remote.asProvider(),
        };
    }

    /// The model this one session asks: its own, on the endpoint the config names. Built per run because
    /// two chats may be on two models at the same time, and neither may overwrite the other's.
    pub fn modelFor(self: *App, scratch: std.mem.Allocator, session: *service_mod.Session) !provider.Provider {
        return switch (self.config.provider) {
            .scripted => self.demo.asProvider(),
            .openai => blk: {
                const remote = try scratch.create(openai.OpenAi);
                remote.* = .{
                    .base_url = self.config.base_url,
                    .api_key = self.config.api_key,
                    .model = if (session.model.len > 0) session.model else self.config.model,
                };
                break :blk remote.asProvider();
            },
        };
    }

    /// Claim the session and let a detached thread run the loop. Events reach watchers over SSE as they happen.
    pub fn spawnRun(self: *App, session: *service_mod.Session) !bool {
        if (!try self.sessions.beginRun(session.id)) return false;
        const context = self.allocator.create(RunContext) catch |err| {
            self.sessions.endRun(session.id);
            return err;
        };
        context.* = .{ .app = self, .session = session };
        const thread = std.Thread.spawn(.{}, runInBackground, .{context}) catch |err| {
            self.sessions.endRun(session.id);
            self.allocator.destroy(context);
            return err;
        };
        thread.detach();
        return true;
    }

    /// The same loop, on the caller's thread: what the CLI uses, where waiting is the whole point.
    pub fn runNow(self: *App, allocator: std.mem.Allocator, session: *service_mod.Session, sink: ?loop.Sink) !loop.Outcome {
        return loop.run(.{
            .allocator = allocator,
            .io = self.io,
            .model = try self.modelFor(allocator, session),
            .tools = self.registry,
            .conversation = session.conversation(),
            .clock = self.clock,
            .sink = sink,
            .max_steps = self.config.max_steps,
            .cwd = session.cwd,
        });
    }

    /// What the window may change at runtime. Everything else is a process setting and stays on the command line.
    pub const Settings = struct {
        provider: ?config_mod.ProviderKind = null,
        /// The models a chat may pick from; a phrase per entry, at most eight.
        models: ?[]const []const u8 = null,
        model: ?[]const u8 = null,
        base_url: ?[]const u8 = null,
        api_key: ?[]const u8 = null,
        max_steps: ?usize = null,
        shell_timeout_sec: ?u32 = null,
    };

    pub const SettingsFailure = error{ ModelTooLong, BaseUrlTooLong, ApiKeyTooLong, InvalidBaseUrl, TooManyModels };

    /// Install a change now: the next run uses it, and so does every session created from here on.
    pub fn apply(self: *App, settings: Settings) SettingsFailure!void {
        if (settings.model) |name| {
            if (name.len > self.model_buf.len) return error.ModelTooLong;
            self.model_len = copySetting(self.model_buf[0..], name);
            self.config.model = self.model_buf[0..self.model_len];
        }
        if (settings.base_url) |base_url| {
            if (!std.mem.startsWith(u8, base_url, "http://") and !std.mem.startsWith(u8, base_url, "https://")) return error.InvalidBaseUrl;
            if (base_url.len > self.base_url_buf.len) return error.BaseUrlTooLong;
            self.base_url_len = copySetting(self.base_url_buf[0..], base_url);
            self.config.base_url = self.base_url_buf[0..self.base_url_len];
        }
        if (settings.api_key) |api_key| {
            if (api_key.len > self.api_key_buf.len) return error.ApiKeyTooLong;
            self.api_key_len = copySetting(self.api_key_buf[0..], api_key);
            self.config.api_key = self.api_key_buf[0..self.api_key_len];
        }
        if (settings.models) |models| {
            if (models.len > self.models_buf.len) return error.TooManyModels;
            self.models_count = models.len;
            for (models, 0..) |name, index| {
                if (name.len > self.models_buf[index].len) return error.ModelTooLong;
                self.models_lens[index] = copySetting(self.models_buf[index][0..], name);
            }
            for (0..self.models_count) |index| self.models_ptrs[index] = self.models_buf[index][0..self.models_lens[index]];
            self.config.models = self.models_ptrs[0..self.models_count];
        }
        if (settings.provider) |kind| self.config.provider = kind;
        if (settings.max_steps) |max_steps| self.config.max_steps = max_steps;
        if (settings.shell_timeout_sec) |timeout| self.config.shell_timeout_sec = timeout;

        self.remote = .{ .base_url = self.config.base_url, .api_key = self.config.api_key, .model = self.config.model };
        self.sessions.model = self.config.model;
        self.sessions.provider = @tagName(self.config.provider);
        self.runner = command.Runner.init(self.io, .{
            .timeout_sec = self.config.shell_timeout_sec,
            .max_output_bytes = self.config.shell_max_output_bytes,
        });
        self.tools = .{self.runner.asTool()};
        self.registry = .{ .tools = &self.tools };
    }

    /// The models a chat may pick from: what the config lists, or just its default.
    pub fn modelChoices(self: *App, allocator: std.mem.Allocator) ![]const []const u8 {
        if (self.config.models.len > 0) return self.config.models;
        const only = try allocator.alloc([]const u8, 1);
        only[0] = self.config.model;
        return only;
    }

    /// The settings as the window reads them: the API key is never sent back, only whether one is set.
    pub fn settingsJson(self: *App, allocator: std.mem.Allocator) ![]u8 {
        return json.stringify(allocator, .{
            .provider = @tagName(self.config.provider),
            .model = self.config.model,
            .base_url = self.config.base_url,
            .max_steps = self.config.max_steps,
            .shell_timeout_sec = self.config.shell_timeout_sec,
            .api_key_set = self.config.api_key.len > 0,
            .models = self.modelChoices(allocator) catch &.{},
            .data_dir = self.config.data_dir,
            .mcp = .{
                .http = try std.fmt.allocPrint(allocator, "http://{s}:{d}/mcp", .{ self.config.host, self.config.port }),
                .stdio = "agent-pabrik mcp",
            },
        });
    }
};

fn copySetting(buffer: []u8, text: []const u8) usize {
    @memcpy(buffer[0..text.len], text);
    return text.len;
}

const RunContext = struct {
    app: *App,
    session: *service_mod.Session,

    fn emit(ptr: *anyopaque, event: loop.Event) void {
        const self: *RunContext = @ptrCast(@alignCast(ptr));
        self.app.broker.publish(self.session.id, event);
    }
};

fn runInBackground(context: *RunContext) void {
    const app = context.app;
    const session = context.session;
    defer {
        app.sessions.endRun(session.id);
        app.allocator.destroy(context);
    }
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    _ = app.runNow(scratch.allocator(), session, .{ .ptr = context, .emit = RunContext.emit }) catch return;
}

test "an app opens its database, offers exactly one tool and keeps the sessions it wrote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 1), app.registry.tools.len);
    try std.testing.expectEqualStrings("command", app.registry.tools[0].definition.name);
    const session = try app.sessions.create("kept", "", "");
    try std.testing.expect((try app.sessions.load(session.id)) != null);
}

test "a settings change is what the next run and the next session use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    try app.apply(.{ .model = "gpt-5", .provider = .openai, .max_steps = 3 });

    try std.testing.expectEqualStrings("gpt-5", app.config.model);
    try std.testing.expectEqual(config_mod.ProviderKind.openai, app.config.provider);
    try std.testing.expectEqual(@as(usize, 3), app.config.max_steps);
    // The provider the loop asks, the sessions it creates and the tool registry all followed.
    try std.testing.expectEqualStrings("gpt-5", app.remote.model);
    try std.testing.expectEqualStrings("gpt-5", app.sessions.model);
    try std.testing.expectEqualStrings("openai", app.sessions.provider);
    const session = try app.sessions.create("after", "", "");
    try std.testing.expectEqualStrings("gpt-5", session.model);
}

test "an endpoint that is not a URL is refused instead of installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    try std.testing.expectError(error.InvalidBaseUrl, app.apply(.{ .base_url = "api.openai.com" }));
    try std.testing.expectEqualStrings("https://api.openai.com/v1", app.config.base_url);
}

test "the settings the window reads never carry the key itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .api_key = "sk-secret" });

    const body = try app.settingsJson(allocator);

    try std.testing.expect(std.mem.indexOf(u8, body, "sk-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key_set\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "/mcp") != null);
}

test "each chat keeps its own model, and a switch only touches that chat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .models = &.{ "gpt-4o-mini", "gpt-5" } });

    const first = try app.sessions.create("one", "", "");
    const second = try app.sessions.create("two", "", "");
    try app.sessions.setModel(second.id, "gpt-5");

    try std.testing.expectEqualStrings("gpt-4o-mini", first.model);
    try std.testing.expectEqualStrings("gpt-5", second.model);
    // The listing reads the choice back from the row, so a reopened chat keeps it.
    const reloaded = (try app.sessions.load(second.id)).?;
    try std.testing.expectEqualStrings("gpt-5", reloaded.model);
    const choices = try app.modelChoices(allocator);
    try std.testing.expectEqual(@as(usize, 2), choices.len);
}
