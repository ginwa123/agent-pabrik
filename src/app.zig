const std = @import("std");
const kserver = @import("kabelweb").server;
const database = @import("databases").database;
const config_mod = @import("config.zig");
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
            .model = try self.model(allocator),
            .tools = self.registry,
            .conversation = session.conversation(),
            .clock = self.clock,
            .sink = sink,
            .max_steps = self.config.max_steps,
            .cwd = session.cwd,
        });
    }
};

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
    const session = try app.sessions.create("kept", "");
    try std.testing.expect((try app.sessions.load(session.id)) != null);
}
