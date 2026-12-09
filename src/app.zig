const std = @import("std");
const kserver = @import("kabelweb").server;
const database = @import("databases").database;
const config_mod = @import("config.zig");
const log_mod = @import("log.zig");
const ids_mod = @import("ids.zig");
const clock_mod = @import("clock.zig");
const tool = @import("agent/tool.zig");
const message = @import("agent/message.zig");
const loop = @import("agent/loop.zig");
const instructions = @import("agent/instructions.zig");
const provider = @import("provider/provider.zig");
const scripted = @import("provider/scripted.zig");
const openai = @import("provider/openai.zig");
const anthropic = @import("provider/anthropic.zig");
const provider_routes = @import("provider/routes.zig");
const command = @import("tools/command.zig");
const catalog_mod = @import("agent/catalog.zig");
const catalog_tools = @import("tools/catalog_tools.zig");
const mcp_pool = @import("mcp/pool.zig");
const jobs_mod = @import("tools/jobs.zig");
const process_tool = @import("tools/process_tool.zig");
const file_tools = @import("tools/file_tools.zig");
const plan_tools = @import("tools/plan_tools.zig");
const memory_tools = @import("tools/memory_tools.zig");
const store_mod = @import("session/store.zig");
const service_mod = @import("session/service.zig");
const sse = @import("http/sse.zig");

/// A file that may hold an API key: readable by its owner alone, on every platform.
const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    std.Io.File.Permissions.fromMode(0o600)
else
    .default_file;

/// The most models a config may list, which is what the HTTP layer validates against.
pub const max_models = 8;

/// The tools every run carries: command, process, four for files, two for the plan, two for memory.
pub const builtin_tools: usize = 10;

/// Everything a run may see, including the three that browse an MCP catalog when one is configured.
pub const max_exposed_tools: usize = builtin_tools + 3;

/// The built-ins by name, in the order a run exposes them: the bit an agent's `tools` list selects.
pub const tool_names = [builtin_tools][]const u8{
    "command",     "process",  "read_file",   "write_file",  "text_replace",
    "remove_file", "get_plan", "update_plan", "save_memory", "load_memory",
};

/// Every built-in: what an agent that names no tools gets.
pub const all_tools: u16 = (@as(u16, 1) << builtin_tools) - 1;

/// The ten built-ins every run carries, in the order a run exposes them, as definitions alone.
pub fn builtinDefinitions(buffer: *[builtin_tools]tool.Definition) []tool.Definition {
    buffer.* = .{
        command.definition,                 process_tool.definition,
        file_tools.ReadFile.definition,     file_tools.WriteFile.definition,
        file_tools.TextReplace.definition,  file_tools.RemoveFile.definition,
        plan_tools.GetPlan.definition,      plan_tools.UpdatePlan.definition,
        memory_tools.SaveMemory.definition, memory_tools.LoadMemory.definition,
    };
    return buffer[0..];
}

/// Where the loop reads the session's plan from before each step: the id lives here, because the loop knows only the tool.
const PlanBinder = struct {
    store: *store_mod.Store,
    session_id: []const u8,

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror![]const u8 {
        const self: *PlanBinder = @ptrCast(@alignCast(ptr));
        return self.store.plan(allocator, self.session_id);
    }
};

/// One entry's own storage: the buffers its `ModelConfig` slice points at.
pub const ModelRow = struct {
    name: [64]u8 = undefined,
    model: [128]u8 = undefined,
    base_url: [256]u8 = undefined,
    api_key: [256]u8 = undefined,
    reasoning_effort: [16]u8 = undefined,
    thinking: [8]u8 = undefined,
    /// The built-ins this agent may use, one bit per name in `tool_names`; `all_tools` means every one.
    tools_mask: u16 = all_tools,
    name_len: usize = 0,
    model_len: usize = 0,
    base_url_len: usize = 0,
    api_key_len: usize = 0,
    reasoning_effort_len: usize = 0,
    thinking_len: usize = 0,
};

/// One MCP server's own storage: the buffers its `McpServerConfig` points at, so a save cannot leave it dangling.
pub const McpServerRow = struct {
    name: [64]u8 = undefined,
    name_len: usize = 0,
    command: [256]u8 = undefined,
    command_len: usize = 0,
    url: [256]u8 = undefined,
    url_len: usize = 0,
    args: [config_mod.max_mcp_args][128]u8 = undefined,
    arg_lens: [config_mod.max_mcp_args]usize = [_]usize{0} ** config_mod.max_mcp_args,
    args_count: usize = 0,
    header_names: [config_mod.max_mcp_headers][64]u8 = undefined,
    header_name_lens: [config_mod.max_mcp_headers]usize = [_]usize{0} ** config_mod.max_mcp_headers,
    header_values: [config_mod.max_mcp_headers][256]u8 = undefined,
    header_value_lens: [config_mod.max_mcp_headers]usize = [_]usize{0} ** config_mod.max_mcp_headers,
    headers_count: usize = 0,
};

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
    /// `command` and the `process` that reads and stops the jobs it starts: one capability, two verbs.
    tools: [2]tool.Tool = undefined,
    registry: tool.Registry = undefined,
    /// Every background command this process started, and the tool that reports them.
    jobs: jobs_mod.Jobs = undefined,
    process: process_tool.Tool = undefined,
    /// The four file tools: stateless, so one copy serves every run.
    file_tools: [4]tool.Tool = undefined,
    /// The plan and the notes an agent keeps are filed against its session, so these hold the store.
    get_plan_tool: plan_tools.GetPlan = undefined,
    update_plan_tool: plan_tools.UpdatePlan = undefined,
    save_memory_tool: memory_tools.SaveMemory = undefined,
    load_memory_tool: memory_tools.LoadMemory = undefined,
    /// The environment this process inherits, so a call's own variables sit on top of it.
    environ: ?*const std.process.Environ.Map = null,
    broker: sse.Broker = undefined,
    demo: scripted.Demo = .{},
    logger: log_mod.Logger = undefined,
    // The values a runtime settings change installs: the config points here, so nothing dangles.
    model_buf: [128]u8 = undefined,
    model_len: usize = 0,
    base_url_buf: [256]u8 = undefined,
    base_url_len: usize = 0,
    api_key_buf: [256]u8 = undefined,
    api_key_len: usize = 0,
    /// The models a chat may pick from, one fixed row per entry, installed by a settings change.
    model_rows: [max_models]ModelRow = undefined,
    model_slices: [max_models]config_mod.ModelConfig = undefined,
    model_rows_count: usize = 0,
    /// The file a change writes back to: empty means this process keeps its settings in memory only.
    config_path_buf: [1024]u8 = undefined,
    config_path_len: usize = 0,
    /// A key given to this process from the outside is not copied to disk; one handed to a save is.
    api_key_explicit: bool = false,
    /// Whether the last settings change reached the file — what the pane reads before saying "saved".
    persisted: bool = true,
    /// The MCP servers this process dialled at startup, and the tools they offered.
    pool: mcp_pool.Pool = undefined,
    /// Everything the agent may discover but does not carry in its prompt: the MCP catalog.
    catalog: catalog_mod.Catalog = .{},
    /// A settings change's servers live here, so the config never points at a request that has ended.
    mcp_rows: [config_mod.max_mcp_servers]McpServerRow = undefined,
    mcp_arg_slices: [config_mod.max_mcp_servers][config_mod.max_mcp_args][]const u8 = undefined,
    mcp_header_slices: [config_mod.max_mcp_servers][config_mod.max_mcp_headers]config_mod.McpHeader = undefined,
    mcp_slices: [config_mod.max_mcp_servers]config_mod.McpServerConfig = undefined,
    /// A server list handed to a save takes effect on the next start: connections are made once, at startup.
    restart_required: bool = false,
    /// The three tools that browse the catalog; they point at `catalog`, so their address must stay fixed.
    search_tool: catalog_tools.Search = undefined,
    view_tool: catalog_tools.View = undefined,
    call_tool: catalog_tools.Call = undefined,
    /// Which (model, endpoint) pairs learned that tool results only travel on `/responses`, one memo per process.
    routes: provider_routes.Routes = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: config_mod.Config) !*App {
        // The default model names a listed entry before anything reads it: a form or a chat must never name nothing.
        var settled = config;
        settled.normalize();
        try std.Io.Dir.cwd().createDirPath(io, settled.data_dir);
        const path = try settled.databasePath(allocator);
        errdefer allocator.free(path);

        const app = try allocator.create(App);
        errdefer allocator.destroy(app);
        if (settled.config_path.len > 1024) return error.ConfigPathTooLong;
        app.* = .{
            .allocator = allocator,
            .io = io,
            .config = settled,
            .db_path = path,
            .config_path_len = copySetting(app.config_path_buf[0..], settled.config_path),
        };
        try database.open(&app.db, io, .{ .sqlite_path = path });

        app.store = .{ .allocator = allocator, .db = &app.db };
        try app.store.migrate();
        app.generator = ids_mod.Generator.init(ids_mod.seedFromClock(io));
        app.clock = clock_mod.Clock.init(io);
        app.logger = log_mod.Logger.init(io);
        app.sessions = service_mod.Service.init(allocator, io, app.store, app.clock, &app.generator, settled.model, @tagName(settled.provider));
        app.runner = command.Runner.init(io, .{
            .timeout_sec = settled.shell_timeout_sec,
            .max_output_bytes = settled.shell_max_output_bytes,
        });
        app.jobs = try jobs_mod.Jobs.init(allocator, io, settled.data_dir);
        app.process = .{ .jobs = &app.jobs };
        app.file_tools = file_tools.all;
        app.get_plan_tool = .{ .store = &app.store };
        app.update_plan_tool = .{ .store = &app.store };
        app.save_memory_tool = .{ .store = &app.store, .clock = app.clock };
        app.load_memory_tool = .{ .store = &app.store };
        app.tools = .{ app.runner.asTool(), app.process.asTool() };
        app.registry = .{ .tools = &app.tools };
        app.broker = sse.Broker.init(allocator, io);
        // A server that will not answer is logged and left out: startup must not depend on the network.
        app.pool = try mcp_pool.Pool.connect(allocator, io, settled.mcp_servers);
        app.catalog = app.pool.catalog();
        app.search_tool = .{ .catalog = &app.catalog };
        app.view_tool = .{ .catalog = &app.catalog };
        app.call_tool = .{ .catalog = &app.catalog };
        for (app.pool.failures.items) |failure| {
            app.logger.warn("the MCP server {s} did not answer ({s}); its tools are not in the catalog", .{ failure.server, failure.reason });
        }
        return app;
    }

    pub fn deinit(self: *App) void {
        // A job never outlives the process that started it.
        self.jobs.deinit();
        self.pool.deinit();
        self.broker.deinit();
        self.sessions.deinit();
        self.db.deinit();
        self.allocator.free(self.db_path);
        self.allocator.destroy(self);
    }

    /// Stop the run in flight on this chat: the loop ends at the next step and its command is killed.
    pub fn cancelRun(self: *App, id: []const u8) bool {
        return self.sessions.cancel(id);
    }

    /// The process default model: what anything that is not a chat works with.
    pub fn model(self: *App, scratch: std.mem.Allocator) !provider.Provider {
        return self.providerNamed(scratch, self.config.model, "");
    }

    /// The model this one session asks: its own entry's provider, endpoint, key and id, built per run.
    pub fn modelFor(self: *App, scratch: std.mem.Allocator, session: *service_mod.Session) !provider.Provider {
        return self.providerNamed(scratch, if (session.model.len > 0) session.model else self.config.model, session.id);
    }

    /// Where one model name dials and what it asks: its entry's own settings, the process defaults otherwise.
    pub const Resolution = struct {
        provider: config_mod.ProviderKind,
        base_url: []const u8,
        api_key: []const u8,
        model: []const u8,
        reasoning_effort: []const u8 = "",
        thinking: []const u8 = "",
        thinking_budget: u32 = 0,
    };

    pub fn resolve(self: *App, name: []const u8) Resolution {
        const entry = self.config.modelNamed(name);
        const kind = if (entry) |value| value.providerOr(self.config.provider) else self.config.provider;
        const model_id = if (entry) |value| value.modelId() else if (name.len > 0) name else self.config.model;
        const api_key = if (entry) |value| (if (value.api_key.len > 0) value.api_key else self.config.api_key) else self.config.api_key;
        return .{
            .provider = kind,
            .base_url = self.baseUrlFor(entry, kind),
            .api_key = api_key,
            .model = model_id,
            .reasoning_effort = if (entry) |value| value.reasoning_effort else "",
            .thinking = if (entry) |value| value.thinking else "",
            .thinking_budget = if (entry) |value| value.thinking_budget else 0,
        };
    }

    /// One provider for one model name, so two chats on two vendors cannot overwrite each other's settings.
    fn providerNamed(self: *App, scratch: std.mem.Allocator, name: []const u8, session_id: []const u8) !provider.Provider {
        const settings = self.resolve(name);
        return switch (settings.provider) {
            .scripted => self.demo.asProvider(),
            .openai => blk: {
                const remote = try scratch.create(openai.OpenAi);
                remote.* = .{
                    .base_url = settings.base_url,
                    .api_key = settings.api_key,
                    .model = settings.model,
                    .session_id = session_id,
                    .reasoning_effort = settings.reasoning_effort,
                    .routes = &self.routes,
                };
                break :blk remote.asProvider();
            },
            .anthropic => blk: {
                const remote = try scratch.create(anthropic.Anthropic);
                remote.* = .{
                    .base_url = settings.base_url,
                    .api_key = settings.api_key,
                    .model = settings.model,
                    .thinking = settings.thinking,
                    .thinking_budget = settings.thinking_budget,
                };
                break :blk remote.asProvider();
            },
        };
    }

    /// Where one model dials: its entry's endpoint, its provider's own, or the process endpoint.
    fn baseUrlFor(self: *App, entry: ?config_mod.ModelConfig, kind: config_mod.ProviderKind) []const u8 {
        if (entry) |value| {
            if (value.base_url.len > 0) return value.base_url;
            if (value.provider != null) {
                if (defaultBaseUrl(kind)) |fallback| return fallback;
            }
            return self.config.base_url;
        }
        // A Claude model must never dial OpenAI's endpoint just because that is the process default.
        if (kind == .anthropic and std.mem.eql(u8, self.config.base_url, openai_default_base_url)) return anthropic.default_base_url;
        return self.config.base_url;
    }

    /// The ceiling and the shell timeout this chat's model asks, falling back to the process settings.
    fn limitsFor(self: *App, name: []const u8) struct { max_steps: usize, shell_timeout_sec: u32 } {
        const entry = self.config.modelNamed(name) orelse return .{
            .max_steps = self.config.max_steps,
            .shell_timeout_sec = self.config.shell_timeout_sec,
        };
        return .{
            .max_steps = entry.max_steps orelse self.config.max_steps,
            .shell_timeout_sec = entry.shell_timeout_sec orelse self.config.shell_timeout_sec,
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

    /// One turn from the person: appended and run now, or kept in order until the run in flight ends.
    pub fn postTurn(self: *App, session: *service_mod.Session, content: []const u8) !bool {
        if (self.sessions.isRunning(session.id)) {
            try self.sessions.queueTurn(session.id, content);
            // The run may have ended between that look and this queue: then it is this call that spends it.
            if (!self.sessions.isRunning(session.id)) self.drainQueue(session);
            return false;
        }
        const entry: message.Message = .{ .role = .user, .content = content, .at_ms = self.clock.nowMs() };
        try session.conversation().append(session.conversation().ptr, entry);
        self.broker.publish(session.id, .{ .message_added = entry });
        return self.spawnRun(session);
    }

    /// The turns kept while the agent worked: appended in the order they arrived, then run as one next turn.
    pub fn drainQueue(self: *App, session: *service_mod.Session) void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const turns = self.sessions.takeQueued(scratch.allocator(), session.id) catch return;
        if (turns.len == 0) return;
        for (turns) |content| {
            const entry: message.Message = .{ .role = .user, .content = content, .at_ms = self.clock.nowMs() };
            session.conversation().append(session.conversation().ptr, entry) catch continue;
            self.broker.publish(session.id, .{ .message_added = entry });
        }
        _ = self.spawnRun(session) catch false;
    }

    /// The same loop, on the caller's thread: what the CLI uses, where waiting is the whole point.
    pub fn runNow(self: *App, allocator: std.mem.Allocator, session: *service_mod.Session, sink: ?loop.Sink) !loop.Outcome {
        // The model this chat picked may bring its own ceilings and its own shell timeout.
        const limits = self.limitsFor(session.model);
        var runner = command.Runner.init(self.io, .{
            .timeout_sec = limits.shell_timeout_sec,
            .max_output_bytes = self.config.shell_max_output_bytes,
        });
        runner.jobs = &self.jobs;
        runner.environ = self.environ;
        // A cancelled chat also kills the command it is waiting on, not just the next step.
        const cancel = self.sessions.cancelToken(session.id);
        runner.cancel = cancel;
        var tools: [max_exposed_tools]tool.Tool = undefined;
        // The project's own rules, read from the directory this run works in, so a chat opened in a repo gets them.
        const system_prompt = try instructions.prompt(allocator, self.io, session.cwd);
        // The plan is re-read before every step, so an update_plan mid-run reaches the model immediately.
        var plan_binder: PlanBinder = .{ .store = &self.store, .session_id = session.id };
        return loop.run(.{
            .allocator = allocator,
            .io = self.io,
            .model = try self.modelFor(allocator, session),
            .system_prompt = system_prompt,
            .tools = self.exposedFor(&runner, &tools, session.model),
            .conversation = session.conversation(),
            .cancel = cancel,
            .clock = self.clock,
            .sink = sink,
            .max_steps = limits.max_steps,
            .cwd = session.cwd,
            .session_id = session.id,
            .plan = .{ .ptr = &plan_binder, .read = PlanBinder.read },
        });
    }

    /// The mask of built-ins one agent may use: every one when it names none, and every one for an unknown name.
    pub fn toolsFor(self: *const App, name: []const u8) u16 {
        for (self.model_slices[0..self.model_rows_count], 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) return self.model_rows[index].tools_mask;
        }
        return all_tools;
    }

    /// The run's surface for one agent: the built-ins it may use, and the catalog browsers when there is a catalog.
    pub fn exposedFor(self: *App, runner: *command.Runner, buffer: *[max_exposed_tools]tool.Tool, agent: []const u8) tool.Registry {
        const all = self.exposedTools(runner, buffer);
        const mask = self.toolsFor(agent);
        if (mask == all_tools) return all;
        var kept: usize = 0;
        for (all.tools, 0..) |entry, index| {
            // The catalog browsers sit past the built-ins: an agent that picked tools still reaches them.
            const wanted = if (index < builtin_tools) (mask & (@as(u16, 1) << @intCast(index))) != 0 else true;
            if (!wanted) continue;
            buffer[kept] = entry;
            kept += 1;
        }
        return .{ .tools = buffer[0..kept] };
    }

    /// The tools one run exposes: the built-ins, plus the three that browse a catalog when there is one.
    pub fn exposedTools(self: *App, runner: *command.Runner, buffer: *[max_exposed_tools]tool.Tool) tool.Registry {
        buffer.* = .{
            runner.asTool(),                self.process.asTool(),
            self.file_tools[0],             self.file_tools[1],
            self.file_tools[2],             self.file_tools[3],
            self.get_plan_tool.asTool(),    self.update_plan_tool.asTool(),
            self.save_memory_tool.asTool(), self.load_memory_tool.asTool(),
            self.search_tool.asTool(),      self.view_tool.asTool(),
            self.call_tool.asTool(),
        };
        const exposed: usize = if (self.catalog.isEmpty()) builtin_tools else buffer.len;
        return .{ .tools = buffer[0..exposed] };
    }

    /// Hand this process's environment to everything that spawns: the shell tool and its background jobs.
    pub fn useEnvironment(self: *App, environ: *const std.process.Environ.Map) void {
        self.environ = environ;
        self.jobs.environ = environ;
        self.runner.environ = environ;
    }

    /// What the window may change at runtime. Everything else is a process setting and stays on the command line.
    pub const Settings = struct {
        provider: ?config_mod.ProviderKind = null,
        /// The models a chat may pick from, each with its own provider and key, at most eight.
        models: ?[]const config_mod.ModelConfig = null,
        model: ?[]const u8 = null,
        base_url: ?[]const u8 = null,
        api_key: ?[]const u8 = null,
        max_steps: ?usize = null,
        shell_timeout_sec: ?u32 = null,
        /// The MCP servers a save names: stored and written back, dialled on the next start.
        mcp_servers: ?[]const config_mod.McpServerConfig = null,
    };

    pub const SettingsFailure = error{ ModelTooLong, BaseUrlTooLong, ApiKeyTooLong, InvalidBaseUrl, TooManyModels, ModelNameEmpty, TooManyMcpServers, McpServerNameEmpty, McpServerTooLong, InvalidMcpUrl, McpServerTransport, UnknownTool };

    /// Install a change now: the next run uses it, and so does every session created from here on.
    pub fn apply(self: *App, settings: Settings) SettingsFailure!void {
        if (settings.model) |name| {
            if (name.len > self.model_buf.len) return error.ModelTooLong;
            self.model_len = copySetting(self.model_buf[0..], name);
            self.config.model = self.model_buf[0..self.model_len];
        }
        // A change that names a model edits that one entry; only a change that names none moves the process defaults.
        const for_one_model = settings.model != null;
        if (!for_one_model) {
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
        }
        if (!for_one_model and settings.api_key != null) self.api_key_explicit = true;
        if (settings.models) |models| try self.installModels(models);
        if (settings.mcp_servers) |servers| {
            // Connections are made once at startup, so a save stores the list and says a restart is needed.
            if (!sameServers(self.config.mcp_servers, servers)) self.restart_required = true;
            try self.installServers(servers);
        }
        // A patch that names no models still changes the one the default points at.
        if (settings.provider != null or settings.base_url != null or settings.api_key != null or
            settings.max_steps != null or settings.shell_timeout_sec != null) try self.editModel(settings);
        if (!for_one_model) {
            if (settings.max_steps) |max_steps| self.config.max_steps = max_steps;
            if (settings.shell_timeout_sec) |timeout| self.config.shell_timeout_sec = timeout;
        }

        self.sessions.model = self.config.model;
        self.sessions.provider = @tagName(self.config.provider);
        self.runner = command.Runner.init(self.io, .{
            .timeout_sec = self.config.shell_timeout_sec,
            .max_output_bytes = self.config.shell_max_output_bytes,
        });
        self.runner.jobs = &self.jobs;
        self.runner.environ = self.environ;
        self.tools = .{ self.runner.asTool(), self.process.asTool() };
        self.registry = .{ .tools = &self.tools };
        // The change is what the next restart should find, so it goes to the file this process read.
        self.persist();
    }

    /// Write the effective settings to the config file, so a restart brings back the models and their keys.
    fn persist(self: *App) void {
        if (self.config_path_len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const document = self.configDocument(arena.allocator()) catch {
            self.persisted = false;
            return;
        };
        self.writeConfigFile(document) catch |err| {
            self.persisted = false;
            self.logger.warn("the settings could not be written to {s} ({s}); this process still uses them", .{ self.savedPath(), @errorName(err) });
            return;
        };
        self.persisted = true;
    }

    /// The file the process was started from: `--config`, `AGENT_PABRIK_CONFIG`, or `./agent-pabrik.json`.
    pub fn savedPath(self: *const App) []const u8 {
        return self.config_path_buf[0..self.config_path_len];
    }

    /// The file's shape: `model` and every entry exactly as a run would dial it — this file is 0600 because of the keys.
    fn configDocument(self: *App, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"model\":");
        try std.json.Stringify.value(self.config.model, .{}, writer);
        try writer.writeAll(",\"provider\":");
        try std.json.Stringify.value(@tagName(self.config.provider), .{}, writer);
        try writer.writeAll(",\"base_url\":");
        try std.json.Stringify.value(self.config.base_url, .{}, writer);
        try writer.print(",\"max_steps\":{d},\"shell_timeout_sec\":{d}", .{ self.config.max_steps, self.config.shell_timeout_sec });
        // A key the environment supplied belongs to the environment; only one handed to a save is written.
        if (self.api_key_explicit and self.config.api_key.len > 0) {
            try writer.writeAll(",\"api_key\":");
            try std.json.Stringify.value(self.config.api_key, .{}, writer);
        }
        try writer.writeAll(",\"agents\":{");
        if (self.config.models.len == 0) {
            const only = config_mod.ModelConfig{ .name = self.config.model, .api_key = if (self.api_key_explicit) self.config.api_key else "" };
            try self.writeConfigModel(writer, only);
        } else {
            for (self.config.models, 0..) |entry, index| {
                if (index > 0) try writer.writeAll(",");
                try self.writeConfigModel(writer, entry);
            }
        }
        try writer.writeAll("}");
        // The servers are the file's too: a save from the window must never erase a list the person typed.
        if (self.config.mcp_servers.len > 0) {
            try writer.writeAll(",\"mcp_servers\":");
            try writeServers(writer, self.config.mcp_servers);
        }
        try writer.writeAll("}");
        return out.toOwnedSlice();
    }

    /// One model as the file stores it: its vendor, its own id, its endpoint, its key, and the ceilings a run uses.
    fn writeConfigModel(self: *App, writer: *std.Io.Writer, entry: config_mod.ModelConfig) !void {
        const kind = entry.providerOr(self.config.provider);
        try std.json.Stringify.value(entry.name, .{}, writer);
        try writer.writeAll(":{\"provider\":");
        try std.json.Stringify.value(@tagName(kind), .{}, writer);
        // An entry states the model it asks, so a name like `ai_worker` never has to look like a vendor id.
        try writer.writeAll(",\"model\":");
        try std.json.Stringify.value(entry.modelId(), .{}, writer);
        try writer.writeAll(",\"base_url\":");
        try std.json.Stringify.value(self.baseUrlFor(entry, kind), .{}, writer);
        if (entry.api_key.len > 0) {
            try writer.writeAll(",\"api_key\":");
            try std.json.Stringify.value(entry.api_key, .{}, writer);
        }
        const limits = self.limitsFor(entry.name);
        try writer.print(",\"max_steps\":{d},\"shell_timeout_sec\":{d}", .{ limits.max_steps, limits.shell_timeout_sec });
        try writeReasoningKnobs(writer, entry);
        try writer.writeAll("}");
    }

    /// Create or replace the config file atomically, at 0600: it may hold a key, and a save never widens it.
    fn writeConfigFile(self: *App, text: []const u8) !void {
        var atomic = try std.Io.Dir.cwd().createFileAtomic(self.io, self.savedPath(), .{
            .permissions = private_file,
            .make_path = true,
            .replace = true,
        });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, text);
        try atomic.replace(self.io);
    }

    /// Write the whole list of models into the app's own storage, keeping the keys a change left out.
    fn installModels(self: *App, models: []const config_mod.ModelConfig) SettingsFailure!void {
        {
            if (models.len > max_models) return error.TooManyModels;
            // A key is write-only, so an entry that names none keeps the key already stored for that name.
            var kept: [max_models][256]u8 = undefined;
            var kept_lens: [max_models]usize = [_]usize{0} ** max_models;
            for (models, 0..) |entry, index| {
                const key = if (entry.api_key.len > 0)
                    entry.api_key
                else if (self.config.modelNamed(entry.name)) |previous| previous.api_key else "";
                if (key.len > kept[index].len) return error.ApiKeyTooLong;
                kept_lens[index] = copySetting(kept[index][0..], key);
            }
            // Only now are the rows written, so a rename cannot overwrite a key this pass still has to read.
            for (models, 0..) |entry, index| {
                if (std.mem.trim(u8, entry.name, " \t").len == 0) return error.ModelNameEmpty;
                if (entry.base_url.len > 0 and !isEndpoint(entry.base_url)) return error.InvalidBaseUrl;
                const row = &self.model_rows[index];
                if (entry.name.len > row.name.len or entry.model.len > row.model.len) return error.ModelTooLong;
                if (entry.base_url.len > row.base_url.len) return error.BaseUrlTooLong;
                if (entry.reasoning_effort.len > row.reasoning_effort.len or entry.thinking.len > row.thinking.len) return error.ModelTooLong;
                row.name_len = copySetting(row.name[0..], entry.name);
                row.model_len = copySetting(row.model[0..], entry.model);
                row.base_url_len = copySetting(row.base_url[0..], entry.base_url);
                row.api_key_len = copySetting(row.api_key[0..], kept[index][0..kept_lens[index]]);
                row.reasoning_effort_len = copySetting(row.reasoning_effort[0..], entry.reasoning_effort);
                row.thinking_len = copySetting(row.thinking[0..], entry.thinking);
                row.tools_mask = if (entry.tools) |names| (maskFromNames(names) orelse return error.UnknownTool) else all_tools;
                self.model_slices[index] = .{
                    .name = row.name[0..row.name_len],
                    .provider = entry.provider,
                    .model = row.model[0..row.model_len],
                    .base_url = row.base_url[0..row.base_url_len],
                    .api_key = row.api_key[0..row.api_key_len],
                    .max_steps = entry.max_steps,
                    .shell_timeout_sec = entry.shell_timeout_sec,
                    .reasoning_effort = row.reasoning_effort[0..row.reasoning_effort_len],
                    .thinking = row.thinking[0..row.thinking_len],
                    .thinking_budget = entry.thinking_budget,
                };
            }
            self.model_rows_count = models.len;
            self.config.models = self.model_slices[0..self.model_rows_count];
            // The default model has to name one of the entries, or a new chat would pick nothing.
            if (self.config.modelNamed(self.config.model) == null and models.len > 0) self.config.model = self.model_slices[0].name;
        }
    }

    /// Write a server list into the app's own storage, so a save's slices never point at a request that has ended.
    fn installServers(self: *App, servers: []const config_mod.McpServerConfig) SettingsFailure!void {
        if (servers.len > config_mod.max_mcp_servers) return error.TooManyMcpServers;
        for (servers, 0..) |server, index| {
            if (std.mem.trim(u8, server.name, " \t").len == 0) return error.McpServerNameEmpty;
            // One server speaks one transport; anything else is a save this process could not dial later.
            if ((server.command.len > 0) == (server.url.len > 0)) return error.McpServerTransport;
            if (server.url.len > 0 and !config_mod.isHttpUrl(server.url)) return error.InvalidMcpUrl;
            if (server.args.len > config_mod.max_mcp_args or server.headers.len > config_mod.max_mcp_headers) return error.TooManyMcpServers;
            const row = &self.mcp_rows[index];
            if (server.name.len > row.name.len or server.command.len > row.command.len or server.url.len > row.url.len) return error.McpServerTooLong;
            row.name_len = copySetting(row.name[0..], server.name);
            row.command_len = copySetting(row.command[0..], server.command);
            row.url_len = copySetting(row.url[0..], server.url);
            row.args_count = server.args.len;
            for (server.args, 0..) |argument, at| {
                if (argument.len > row.args[at].len) return error.McpServerTooLong;
                row.arg_lens[at] = copySetting(row.args[at][0..], argument);
                self.mcp_arg_slices[index][at] = row.args[at][0..row.arg_lens[at]];
            }
            row.headers_count = server.headers.len;
            for (server.headers, 0..) |header, at| {
                if (header.name.len > row.header_names[at].len or header.value.len > row.header_values[at].len) return error.McpServerTooLong;
                row.header_name_lens[at] = copySetting(row.header_names[at][0..], header.name);
                row.header_value_lens[at] = copySetting(row.header_values[at][0..], header.value);
                self.mcp_header_slices[index][at] = .{
                    .name = row.header_names[at][0..row.header_name_lens[at]],
                    .value = row.header_values[at][0..row.header_value_lens[at]],
                };
            }
            self.mcp_slices[index] = .{
                .name = row.name[0..row.name_len],
                .command = row.command[0..row.command_len],
                .args = self.mcp_arg_slices[index][0..row.args_count],
                .url = row.url[0..row.url_len],
                .headers = self.mcp_header_slices[index][0..row.headers_count],
            };
        }
        self.config.mcp_servers = self.mcp_slices[0..servers.len];
    }

    /// Change the model the default points at, creating it when the config lists no such name.
    fn editModel(self: *App, settings: Settings) SettingsFailure!void {
        const name = self.config.model;
        var entry = self.config.modelNamed(name) orelse config_mod.ModelConfig{ .name = name };
        if (settings.provider) |kind| entry.provider = kind;
        if (settings.base_url) |base_url| {
            if (!isEndpoint(base_url)) return error.InvalidBaseUrl;
            entry.base_url = base_url;
        }
        if (settings.api_key) |api_key| entry.api_key = api_key;
        if (settings.max_steps) |steps| entry.max_steps = steps;
        if (settings.shell_timeout_sec) |seconds| entry.shell_timeout_sec = seconds;
        var list: [max_models]config_mod.ModelConfig = undefined;
        var count: usize = 0;
        for (self.config.models) |existing| {
            list[count] = existing;
            count += 1;
        }
        var replaced = false;
        for (list[0..count]) |*existing| {
            if (!std.mem.eql(u8, existing.name, name)) continue;
            existing.* = entry;
            replaced = true;
        }
        if (!replaced and count < max_models) {
            list[count] = entry;
            count += 1;
        }
        try self.installModels(list[0..count]);
    }

    /// The names a chat may pick from: what the config lists, or just its default.
    pub fn modelChoices(self: *App, allocator: std.mem.Allocator) ![]const []const u8 {
        if (self.config.models.len == 0) {
            const only = try allocator.alloc([]const u8, 1);
            only[0] = self.config.model;
            return only;
        }
        const names = try allocator.alloc([]const u8, self.config.models.len);
        for (self.config.models, 0..) |entry, index| names[index] = entry.name;
        return names;
    }

    /// The settings as the window reads them: one place — the models, each with its own vendor and key.
    pub fn settingsJson(self: *App, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        const mcp = try std.fmt.allocPrint(allocator, "http://{s}:{d}/mcp", .{ self.config.host, self.config.port });

        try writer.writeAll("{\"model\":");
        try std.json.Stringify.value(self.config.model, .{}, writer);
        // Every model the document lists carries the values a run would really use, and never a key.
        try writer.writeAll(",\"agents\":{");
        if (self.config.models.len == 0) {
            try self.writeModel(writer, .{ .name = self.config.model });
        } else {
            for (self.config.models, 0..) |entry, index| {
                if (index > 0) try writer.writeAll(",");
                try self.writeModel(writer, entry);
            }
        }
        try writer.writeAll("},\"mcp\":{\"http\":");
        try std.json.Stringify.value(mcp, .{}, writer);
        try writer.writeAll(",\"stdio\":\"agent-pabrik mcp\"},\"mcp_servers\":");
        try writeServers(writer, self.config.mcp_servers);
        try writer.writeAll(",\"restart_required\":");
        try writer.writeAll(if (self.restart_required) "true" else "false");
        try writer.writeAll(",\"persisted\":");
        try writer.writeAll(if (self.persisted) "true" else "false");
        try writer.writeAll("}");
        return out.toOwnedSlice();
    }

    /// One model as the document shows it: what it dials and what it asks — never a key, only whether one is stored.
    fn writeModel(self: *App, writer: *std.Io.Writer, entry: config_mod.ModelConfig) !void {
        const kind = entry.providerOr(self.config.provider);
        try std.json.Stringify.value(entry.name, .{}, writer);
        try writer.writeAll(":{\"provider\":");
        try std.json.Stringify.value(@tagName(kind), .{}, writer);
        // The agent's name is its key; the model it asks is always a field of its own, even when it repeats the key.
        try writer.writeAll(",\"model\":");
        try std.json.Stringify.value(entry.modelId(), .{}, writer);
        try writer.writeAll(",\"base_url\":");
        try std.json.Stringify.value(self.baseUrlFor(entry, kind), .{}, writer);
        // The document is the file, so the key the file carries is shown beside the endpoint it belongs to.
        if (entry.api_key.len > 0) {
            try writer.writeAll(",\"api_key\":");
            try std.json.Stringify.value(entry.api_key, .{}, writer);
        }
        const limits = self.limitsFor(entry.name);
        try writer.print(",\"max_steps\":{d},\"shell_timeout_sec\":{d}", .{ limits.max_steps, limits.shell_timeout_sec });
        // The card's dot, and the only key signal that is also true for one the environment supplies.
        try writer.print(",\"api_key_set\":{s}", .{if (self.resolve(entry.name).api_key.len > 0) "true" else "false"});
        try self.writeTools(writer, entry.name);
        try writeReasoningKnobs(writer, entry);
        try writer.writeAll("}");
    }

    /// The tools an agent may use, as the documents spell them: only when it picked a subset of the built-ins.
    fn writeTools(self: *App, writer: *std.Io.Writer, name: []const u8) !void {
        const mask = self.toolsFor(name);
        if (mask == all_tools) return;
        try writer.writeAll(",\"tools\":[");
        var written: usize = 0;
        for (tool_names, 0..) |tool_name, index| {
            if (mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
            if (written > 0) try writer.writeAll(",");
            try std.json.Stringify.value(tool_name, .{}, writer);
            written += 1;
        }
        try writer.writeAll("]");
    }

    /// The result of one connection test: what the vendor said, in its own words, and whether it answered at all.
    pub const TestResult = struct {
        ok: bool,
        message: []const u8,
    };

    /// One tiny completion through the named agent, so the pane's "uji koneksi" proves the endpoint and the key.
    pub fn testAgent(self: *App, scratch: std.mem.Allocator, name: []const u8) TestResult {
        const dialled = self.providerNamed(scratch, name, "") catch |err| return .{ .ok = false, .message = @errorName(err) };
        const messages = [_]message.Message{.{ .role = .user, .content = "ping", .at_ms = self.clock.nowMs() }};
        _ = dialled.ask(.{
            .allocator = scratch,
            .io = self.io,
            .system_prompt = "Answer with the single word ok.",
            .messages = &messages,
        }) catch |err| {
            const detail = dialled.failure();
            return .{ .ok = false, .message = if (detail.len > 0) detail else @errorName(err) };
        };
        return .{ .ok = true, .message = "ok" };
    }
};

/// The bits a list of tool names means: none for an empty list, and null for a name that is not a built-in.
fn maskFromNames(names: []const []const u8) ?u16 {
    if (names.len == 0) return 0;
    var mask: u16 = 0;
    for (names) |name| {
        const trimmed = std.mem.trim(u8, name, " \t");
        var found = false;
        for (tool_names, 0..) |known, index| {
            if (!std.mem.eql(u8, known, trimmed)) continue;
            mask |= @as(u16, 1) << @intCast(index);
            found = true;
        }
        if (!found) return null;
    }
    return mask;
}

/// The servers as both documents spell them, so the JSON face and the file can never disagree about a transport.
fn writeServers(writer: *std.Io.Writer, servers: []const config_mod.McpServerConfig) !void {
    try writer.writeAll("{");
    for (servers, 0..) |server, index| {
        if (index > 0) try writer.writeAll(",");
        try std.json.Stringify.value(server.name, .{}, writer);
        try writer.writeAll(":{");
        var written: usize = 0;
        if (server.command.len > 0) {
            try writer.writeAll("\"command\":");
            try std.json.Stringify.value(server.command, .{}, writer);
            written += 1;
        }
        if (server.args.len > 0) {
            if (written > 0) try writer.writeAll(",");
            try writer.writeAll("\"args\":[");
            for (server.args, 0..) |argument, at| {
                if (at > 0) try writer.writeAll(",");
                try std.json.Stringify.value(argument, .{}, writer);
            }
            try writer.writeAll("]");
            written += 1;
        }
        if (server.url.len > 0) {
            if (written > 0) try writer.writeAll(",");
            try writer.writeAll("\"url\":");
            try std.json.Stringify.value(server.url, .{}, writer);
            written += 1;
        }
        if (server.headers.len > 0) {
            if (written > 0) try writer.writeAll(",");
            try writer.writeAll("\"headers\":{");
            for (server.headers, 0..) |header, at| {
                if (at > 0) try writer.writeAll(",");
                try std.json.Stringify.value(header.name, .{}, writer);
                try writer.writeAll(":");
                try std.json.Stringify.value(header.value, .{}, writer);
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("}");
}

/// Whether two server lists say the same thing: the answer decides whether a save needs a restart.
fn sameServers(left: []const config_mod.McpServerConfig, right: []const config_mod.McpServerConfig) bool {
    if (left.len != right.len) return false;
    for (left, right) |one, other| {
        if (!std.mem.eql(u8, one.name, other.name)) return false;
        if (!std.mem.eql(u8, one.command, other.command)) return false;
        if (!std.mem.eql(u8, one.url, other.url)) return false;
        if (one.args.len != other.args.len or one.headers.len != other.headers.len) return false;
        for (one.args, other.args) |argument, theirs| {
            if (!std.mem.eql(u8, argument, theirs)) return false;
        }
        for (one.headers, other.headers) |header, theirs| {
            if (!std.mem.eql(u8, header.name, theirs.name) or !std.mem.eql(u8, header.value, theirs.value)) return false;
        }
    }
    return true;
}

/// The reasoning knobs an entry names, written only when it names one: both documents stay lean and say the same thing.
fn writeReasoningKnobs(writer: *std.Io.Writer, entry: config_mod.ModelConfig) !void {
    if (entry.reasoning_effort.len > 0) {
        try writer.writeAll(",\"reasoning_effort\":");
        try std.json.Stringify.value(entry.reasoning_effort, .{}, writer);
    }
    if (entry.thinking.len > 0) {
        try writer.writeAll(",\"thinking\":");
        try std.json.Stringify.value(entry.thinking, .{}, writer);
    }
    if (entry.thinking_budget > 0) try writer.print(",\"thinking_budget\":{d}", .{entry.thinking_budget});
}

/// Whether a string is an endpoint this process may dial.
fn isEndpoint(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://");
}

/// Copy a setting into the app's own storage: a value that is already there is left where it is.
fn copySetting(buffer: []u8, text: []const u8) usize {
    // The second patch of the same model hands back the very bytes this row holds; `@memcpy` aborts on that.
    if (@intFromPtr(text.ptr) == @intFromPtr(buffer.ptr)) return text.len;
    @memcpy(buffer[0..text.len], text);
    return text.len;
}

/// The endpoint the OpenAI-compatible provider dials when the config names none.
const openai_default_base_url = "https://api.openai.com/v1";

/// The endpoint a provider is known by, or null when it has none of its own.
fn defaultBaseUrl(kind: config_mod.ProviderKind) ?[]const u8 {
    return switch (kind) {
        .scripted => null,
        .openai => openai_default_base_url,
        .anthropic => anthropic.default_base_url,
    };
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
        // A turn typed while this one ran is the next run, not a message that waits for the person to retry.
        app.drainQueue(session);
    }
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    _ = app.runNow(scratch.allocator(), session, .{ .ptr = context, .emit = RunContext.emit }) catch return;
}

test "an app opens its database, offers the command and its process companion, and keeps the sessions it wrote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 2), app.registry.tools.len);
    try std.testing.expectEqualStrings("command", app.registry.tools[0].definition.name);
    try std.testing.expectEqualStrings("process", app.registry.tools[1].definition.name);
    const session = try app.sessions.create("kept", "", "");
    try std.testing.expect((try app.sessions.load(session.id)) != null);
}

test "a turn typed while the agent works is answered when the run ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    var seen = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer seen.deinit();

    const session = try app.sessions.create("queued", "", "");
    try std.testing.expect(try app.postTurn(session, "echo first"));

    // The person types again while that run is still going: kept, not refused, and not inside that run's prompt.
    try std.testing.expect(!(try app.postTurn(session, "echo second")));
    var waiting_for = try session.transcript(seen.allocator());
    for (waiting_for) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.content, "echo second"));
    }

    // Two runs, so two reports: the queued turn was spent, not dropped on the floor.
    const reports = try waitForReports(session, 2);
    try std.testing.expectEqual(@as(usize, 2), reports);

    // The queued turn landed AFTER the first answer, where a turn belongs.
    _ = seen.reset(.retain_capacity);
    waiting_for = try session.transcript(seen.allocator());
    var queued_at: ?usize = null;
    var answered_at: ?usize = null;
    for (waiting_for, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.content, "echo second")) queued_at = index;
        if (answered_at == null and std.mem.indexOf(u8, entry.content, "The command finished") != null) answered_at = index;
    }
    try std.testing.expect(queued_at != null and answered_at != null);
    try std.testing.expect(queued_at.? > answered_at.?);
}

/// Wait for the demo's final reports: every answered turn leaves one, and a run owns a thread of its own.
fn waitForReports(session: *service_mod.Session, wanted: usize) !usize {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var spent: usize = 0;
    var total: usize = 0;
    while (spent < 4000) : (spent += 1) {
        _ = scratch.reset(.retain_capacity);
        const entries = try session.transcript(scratch.allocator());
        total = 0;
        for (entries) |entry| {
            if (std.mem.indexOf(u8, entry.content, "The command finished") != null) total += 1;
        }
        if (total >= wanted) return total;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return error.NotAnswered;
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

    // The name is the model a new chat gets, and the change landed on THAT model's entry.
    try std.testing.expectEqualStrings("gpt-5", app.config.model);
    try std.testing.expectEqualStrings("gpt-5", app.sessions.model);
    const entry = app.config.modelNamed("gpt-5").?;
    try std.testing.expectEqual(config_mod.ProviderKind.openai, entry.provider.?);
    try std.testing.expectEqual(@as(?usize, 3), entry.max_steps);
    const resolved = app.resolve("gpt-5");
    try std.testing.expectEqual(config_mod.ProviderKind.openai, resolved.provider);
    try std.testing.expectEqual(@as(usize, 3), app.limitsFor("gpt-5").max_steps);
    const session = try app.sessions.create("after", "", "");
    try std.testing.expectEqualStrings("gpt-5", session.model);
}

test "a settings change is written to the config file, key and all, at 0600" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const file = try std.fmt.allocPrint(allocator, "{s}/agent-pabrik.json", .{dir});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .config_path = file });
    defer app.deinit();

    try app.apply(.{ .model = "hulll", .provider = .openai, .base_url = "https://opencode.ai/inference/go/openai/v1", .api_key = "sk-live" });

    // A restart reads the very values the window saved, key included.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, allocator, .limited(64 * 1024));
    const parsed = try config_mod.parseFile(allocator, bytes);
    const entry = parsed.models.?[0];
    try std.testing.expectEqualStrings("hulll", parsed.model.?);
    try std.testing.expectEqualStrings("hulll", entry.name);
    try std.testing.expectEqual(config_mod.ProviderKind.openai, entry.provider.?);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1", entry.base_url);
    try std.testing.expectEqualStrings("sk-live", entry.api_key);
    try std.testing.expect(app.persisted);

    // The file holds a secret, so it is its owner's to read and nobody else's.
    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, file, .{});
    if (@hasDecl(std.Io.File.Permissions, "toMode")) {
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}

test "a key the environment supplied is never copied into the config file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const file = try std.fmt.allocPrint(allocator, "{s}/agent-pabrik.json", .{dir});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .config_path = file, .api_key = "sk-ambient" });
    defer app.deinit();

    try app.apply(.{ .model = "gpt-5" });

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, allocator, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "sk-ambient") == null);
    const parsed = try config_mod.parseFile(allocator, bytes);
    try std.testing.expectEqualStrings("", parsed.models.?[0].api_key);
}

test "a config file that cannot be written leaves the change live and says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    // A regular file where a directory has to be: the save cannot land, and the process must not die on it.
    const blocked = try std.fmt.allocPrint(allocator, "{s}/blocked", .{dir});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = blocked, .data = "not a directory" });
    const file = try std.fmt.allocPrint(allocator, "{s}/agent-pabrik.json", .{blocked});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .config_path = file });
    defer app.deinit();

    try app.apply(.{ .model = "gpt-5", .provider = .openai });

    // The change is real for this process; only the file is missing, and the document says so.
    try std.testing.expectEqualStrings("gpt-5", app.config.model);
    try std.testing.expect(!app.persisted);
    const document = try app.settingsJson(allocator);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"persisted\":false") != null);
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

test "the settings the window reads carry the key the file holds" {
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

    // The document is the file, and the file holds this key: a person editing the JSON face sees it.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key\":\"sk-secret\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key_set\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "/mcp") != null);
}

test "a second change to the same model keeps the key the first one stored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .model = "researcher" });
    defer app.deinit();

    // The key first, then another field: the second patch hands this app the very bytes its own row holds.
    try app.apply(.{ .model = "researcher", .provider = .openai, .base_url = "https://api.openai.com/v1", .api_key = "sk-typed" });
    try std.testing.expectEqualStrings("sk-typed", app.resolve("researcher").api_key);
    try app.apply(.{ .model = "researcher", .max_steps = 4 });
    try app.apply(.{ .model = "researcher", .base_url = "https://example.invalid/v1" });

    const entry = app.config.modelNamed("researcher").?;
    try std.testing.expectEqualStrings("sk-typed", entry.api_key);
    try std.testing.expectEqualStrings("https://example.invalid/v1", entry.base_url);
    try std.testing.expectEqual(@as(?usize, 4), entry.max_steps);
    try std.testing.expectEqualStrings("sk-typed", app.resolve("researcher").api_key);
    // And the document spells out the key the entry holds, exactly as the file beside it does.
    const body = try app.settingsJson(allocator);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key\":\"sk-typed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key_set\":true") != null);
}

test "a key saved for one model is not handed to the model beside it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .models = &.{
        .{ .name = "researcher", .provider = .openai, .base_url = "https://api.openai.com/v1" },
        .{ .name = "worker", .provider = .anthropic, .base_url = "https://api.anthropic.com/v1" },
    } });

    // A form save names its model, so the key belongs to that entry and to no other vendor's run.
    try app.apply(.{ .model = "researcher", .provider = .openai, .base_url = "https://api.openai.com/v1", .max_steps = 8, .api_key = "sk-one" });

    try std.testing.expectEqualStrings("sk-one", app.resolve("researcher").api_key);
    try std.testing.expectEqualStrings("", app.resolve("worker").api_key);
    // The document carries the key under the agent that owns it, and the agent beside it stays without one.
    const body = try app.settingsJson(allocator);
    const document = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always })).object;
    const agents = document.get("agents").?.object;
    try std.testing.expectEqualStrings("sk-one", agents.get("researcher").?.object.get("api_key").?.string);
    try std.testing.expect(agents.get("worker").?.object.get("api_key") == null);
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
    try app.apply(.{ .models = &.{
        .{ .name = "gpt-4o-mini", .provider = .openai },
        .{ .name = "gpt-5", .provider = .anthropic, .model = "claude-sonnet-4-5" },
    } });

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
    try std.testing.expectEqualStrings("gpt-5", choices[1]);
}

test "each model dials its own vendor with its own key, and an unlisted name keeps the defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{
        .data_dir = dir,
        .provider = .openai,
        .model = "gpt-4o-mini",
        .base_url = "https://api.openai.com/v1",
        .api_key = "sk-global",
    });
    defer app.deinit();
    try app.apply(.{ .models = &.{
        .{ .name = "researcher", .provider = .openai, .model = "gpt-4o-mini", .base_url = "https://api.openai.com/v1", .api_key = "sk-openai" },
        .{ .name = "worker", .provider = .anthropic, .model = "claude-sonnet-4-5", .api_key = "sk-ant", .max_steps = 3 },
    } });

    // The same chat name is enough: the entry decides the vendor, the endpoint and the key.
    const researcher = app.resolve("researcher");
    try std.testing.expectEqual(config_mod.ProviderKind.openai, researcher.provider);
    try std.testing.expectEqualStrings("sk-openai", researcher.api_key);
    try std.testing.expectEqualStrings("gpt-4o-mini", researcher.model);

    const worker = app.resolve("worker");
    try std.testing.expectEqual(config_mod.ProviderKind.anthropic, worker.provider);
    try std.testing.expectEqualStrings("sk-ant", worker.api_key);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", worker.model);
    // No endpoint named, but the provider's own is what it dials — never OpenAI's.
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", worker.base_url);

    // A chat on a name the config does not list keeps the process defaults.
    const unlisted = app.resolve("something-else");
    try std.testing.expectEqual(config_mod.ProviderKind.openai, unlisted.provider);
    try std.testing.expectEqualStrings("sk-global", unlisted.api_key);
    try std.testing.expectEqualStrings("something-else", unlisted.model);
}

test "a model's own ceilings reach the run that asks it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .max_steps = 8, .shell_timeout_sec = 30 });
    defer app.deinit();
    try app.apply(.{ .models = &.{
        .{ .name = "quick", .max_steps = 2, .shell_timeout_sec = 5 },
        .{ .name = "patient" },
    } });

    const quick = app.limitsFor("quick");
    try std.testing.expectEqual(@as(usize, 2), quick.max_steps);
    try std.testing.expectEqual(@as(u32, 5), quick.shell_timeout_sec);
    // An entry that asks for nothing keeps the process ceilings.
    const patient = app.limitsFor("patient");
    try std.testing.expectEqual(@as(usize, 8), patient.max_steps);
    try std.testing.expectEqual(@as(u32, 30), patient.shell_timeout_sec);
}

test "the settings document lists each model with its vendor, and never its key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .models = &.{
        .{ .name = "researcher", .provider = .openai, .api_key = "sk-openai", .reasoning_effort = "high" },
        .{ .name = "worker", .provider = .anthropic, .model = "claude-sonnet-4-5", .api_key = "sk-ant", .thinking = "on", .thinking_budget = 8192 },
    } });

    const body = try app.settingsJson(allocator);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    const root = parsed.object;
    const models = root.get("agents").?.object;

    // Everything lives under `models`: the name the document points at, and one object per model.
    try std.testing.expectEqualStrings("researcher", root.get("model").?.string);
    try std.testing.expect(root.get("provider") == null);
    try std.testing.expect(root.get("base_url") == null);
    try std.testing.expectEqual(@as(usize, 2), models.count());
    const researcher = models.get("researcher").?.object;
    try std.testing.expectEqualStrings("openai", researcher.get("provider").?.string);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", researcher.get("base_url").?.string);
    // The key rides in the document with the entry that owns it, and the flag stays for the pane's dot.
    try std.testing.expectEqualStrings("sk-openai", researcher.get("api_key").?.string);
    try std.testing.expect(researcher.get("api_key_set").?.bool);
    try std.testing.expectEqualStrings("researcher", researcher.get("model").?.string);
    const worker = models.get("worker").?.object;
    try std.testing.expectEqualStrings("anthropic", worker.get("provider").?.string);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", worker.get("model").?.string);
    // The reasoning knobs a save named come back, so the JSON face and the run agree on them.
    try std.testing.expectEqualStrings("high", researcher.get("reasoning_effort").?.string);
    try std.testing.expectEqualStrings("on", worker.get("thinking").?.string);
    try std.testing.expectEqual(@as(i64, 8192), worker.get("thinking_budget").?.integer);
    // Each entry carries its own key, so one agent's secret is never shown under the other's name.
    try std.testing.expectEqualStrings("sk-ant", worker.get("api_key").?.string);

    // A config that lists nothing still shows the model a chat would get.
    const bare = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .model = "solo" });
    defer bare.deinit();
    const bare_body = try bare.settingsJson(allocator);
    const bare_root = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, bare_body, .{ .allocate = .alloc_always })).object;
    try std.testing.expectEqual(@as(usize, 1), bare_root.get("agents").?.object.count());
    const solo = bare_root.get("agents").?.object.get("solo").?.object;
    try std.testing.expect(!solo.get("api_key_set").?.bool);
}

/// A fake vendor: one request, recorded, answered with an OpenAI-shaped reply — no network, no real key.
const FakeVendor = struct {
    io: std.Io,
    server: std.Io.net.Server,
    port: u16,
    request: [4096]u8 = undefined,
    request_len: usize = 0,

    fn start(io: std.Io) !FakeVendor {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try address.listen(io, .{});
        return .{ .io = io, .server = server, .port = server.socket.address.getPort() };
    }

    /// Serve exactly one request: record what arrived, then answer with the fake assistant turn.
    fn serve(self: *FakeVendor) void {
        const stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        while (self.request_len < self.request.len) {
            // `readVec` is one read: `readSliceShort` would wait for the whole buffer on a keep-alive socket.
            var slice: [1][]u8 = .{self.request[self.request_len..]};
            const got = reader.interface.readVec(&slice) catch break;
            if (got == 0) break;
            self.request_len += got;
            if (requestComplete(self.request[0..self.request_len])) break;
        }
        const reply = "{\"id\":\"fake\",\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"answered by the fake vendor\"},\"finish_reason\":\"stop\"}]}";
        var write_buffer: [512]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var head: [160]u8 = undefined;
        const written = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{reply.len}) catch return;
        writer.interface.writeAll(written) catch return;
        writer.interface.writeAll(reply) catch return;
        writer.interface.flush() catch return;
        // A clean end of stream: the client reads the whole body instead of racing a close.
        stream.shutdown(self.io, .send) catch {};
        std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
    }
};

/// Whether a request's headers and the body its `content-length` promises have all arrived.
fn requestComplete(bytes: []const u8) bool {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
    var body: usize = 0;
    var lines = std.mem.splitSequence(u8, bytes[0..end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        body = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
    }
    return bytes.len >= end + 4 + body;
}

test "a config edit, a new chat and a picker pick send to that model's own vendor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    var vendor = try FakeVendor.start(std.testing.io);
    const thread = try std.Thread.spawn(.{}, FakeVendor.serve, .{&vendor});
    // Closing the socket is what lets an accept that never saw a client give up, so a failing run cannot hang the suite.
    defer {
        vendor.server.deinit(std.testing.io);
        thread.join();
    }

    const base = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{vendor.port});
    const app = try App.init(allocator, std.testing.io, .{
        .data_dir = dir,
        .models = &.{
            .{ .name = "offline", .provider = .scripted },
            .{ .name = "researcher", .provider = .openai, .model = "gpt-4o-mini", .base_url = base },
        },
        .model = "offline",
    });
    defer app.deinit();

    // What the settings form saves: that model's own endpoint and key.
    try app.apply(.{ .model = "researcher", .provider = .openai, .base_url = base, .api_key = "sk-fake", .max_steps = 2 });

    // A new chat starts on the default model; the picker then moves this one to the model that dials the vendor.
    const created = try app.sessions.create("picked", "/tmp", "");
    try app.sessions.setModel(created.id, "researcher");
    const session = (try app.sessions.load(created.id)).?;
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "hello", .at_ms = 1 });

    // The send, through the same loop the server runs for a background run.
    const outcome = try app.runNow(allocator, session, null);
    try std.testing.expectEqualStrings("answered by the fake vendor", outcome.text);

    // What the vendor really received: its endpoint, this model's key, and this entry's vendor id.
    const request = vendor.request[0..vendor.request_len];
    try std.testing.expect(std.mem.startsWith(u8, request, "POST /v1/chat/completions "));
    try std.testing.expect(std.mem.indexOf(u8, request, "Bearer sk-fake") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"model\":\"gpt-4o-mini\"") != null);
    // And the answer is in the chat, where the window would read it.
    const kept = (try app.sessions.load(created.id)).?;
    try std.testing.expectEqualStrings("answered by the fake vendor", kept.entries.items[kept.entries.items.len - 1].content);
}

test "a chat's working directory rules reach the model's system prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &path_buf);
    const project = try allocator.dupe(u8, path_buf[0..length]);
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = "# House rules\nnever touch the vendor's fixtures\n" });

    var vendor = try FakeVendor.start(std.testing.io);
    const thread = try std.Thread.spawn(.{}, FakeVendor.serve, .{&vendor});
    defer {
        vendor.server.deinit(std.testing.io);
        thread.join();
    }

    const base = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{vendor.port});
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/data", .{temporary.sub_path});
    const app = try App.init(allocator, std.testing.io, .{
        .data_dir = dir,
        .models = &.{.{ .name = "fake", .provider = .openai, .model = "gpt-4o-mini", .base_url = base, .api_key = "sk-fake" }},
        .model = "fake",
    });
    defer app.deinit();

    // A chat opened in that project: the session's cwd is the whole input the loader gets.
    const created = try app.sessions.create("rules", project, "");
    const session = (try app.sessions.load(created.id)).?;
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "hello", .at_ms = 1 });
    _ = try app.runNow(allocator, session, null);

    const request = vendor.request[0..vendor.request_len];
    try std.testing.expect(std.mem.indexOf(u8, request, "never touch the vendor's fixtures") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "**Current working directory:** ") != null);
}

test "an MCP server's tool reaches the model through the catalog, and the browsing tools appear only with it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const script = try @import("mcp/stdio_client.zig").fakeServerPath(allocator, &temporary);

    const app = try App.init(allocator, std.testing.io, .{
        .data_dir = dir,
        .mcp_servers = &.{.{ .name = "fake", .command = "/bin/sh", .args = &.{script} }},
    });
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 1), app.catalog.entries.len);
    try std.testing.expectEqualStrings("mcp_fake_ping", app.catalog.entries[0].tool.definition.name);

    var runner = command.Runner.init(std.testing.io, .{});
    var buffer: [max_exposed_tools]tool.Tool = undefined;
    const registry = app.exposedTools(&runner, &buffer);
    try std.testing.expectEqual(max_exposed_tools, registry.tools.len);
    try std.testing.expectEqualStrings("command", registry.tools[0].definition.name);
    try std.testing.expectEqualStrings("process", registry.tools[1].definition.name);
    try std.testing.expectEqualStrings("read_file", registry.tools[2].definition.name);
    try std.testing.expectEqualStrings("load_memory", registry.tools[9].definition.name);
    try std.testing.expectEqualStrings("search_tool", registry.tools[10].definition.name);
    try std.testing.expectEqualStrings("call_tool", registry.tools[12].definition.name);

    // The model asks for a catalog tool by name; the loop runs it on the server and keeps what it said.
    var steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "call_tool", .arguments = "{\"name\":\"mcp_fake_ping\",\"arguments\":{\"q\":\"x\"}}" }}) },
        .{ .text = "answered" },
    };
    var scripted_model = scripted.Scripted.init(&steps);
    const session = try app.sessions.create("catalog", "", "");
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "ping it", .at_ms = 1 });

    const outcome = try loop.run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted_model.asProvider(),
        .tools = registry,
        .conversation = session.conversation(),
        .clock = .{ .io = std.testing.io },
        .max_steps = 4,
    });
    try std.testing.expectEqual(loop.Status.finished, outcome.status);
    const transcript = try session.transcript(allocator);
    var saw_pong = false;
    for (transcript) |entry| {
        if (std.mem.indexOf(u8, entry.content, "pong") != null) saw_pong = true;
    }
    try std.testing.expect(saw_pong);

    // A process with no server configured keeps exactly one tool: MCP is an addition, never a cost.
    const bare = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .model = "solo" });
    defer bare.deinit();
    var bare_runner = command.Runner.init(std.testing.io, .{});
    var bare_buffer: [max_exposed_tools]tool.Tool = undefined;
    try std.testing.expectEqual(builtin_tools, bare.exposedTools(&bare_runner, &bare_buffer).tools.len);
}

test "the servers a save names are written back, and only a change asks for a restart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const file = try std.fmt.allocPrint(allocator, "{s}/agent-pabrik.json", .{dir});
    // A program that cannot start: the pool records the failure, which is what a save must survive too.
    const servers = [_]config_mod.McpServerConfig{
        .{ .name = "files", .command = "/definitely/not/a/program", .args = &.{ "serve", "/tmp" } },
    };

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .config_path = file, .mcp_servers = &servers });
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), app.pool.failures.items.len);

    // The same list again is not a change, so the pane is not told to restart for nothing.
    try app.apply(.{ .models = &.{.{ .name = "gpt-4o-mini" }}, .model = "gpt-4o-mini", .mcp_servers = &servers });
    try std.testing.expect(!app.restart_required);
    const settings = try app.settingsJson(allocator);
    try std.testing.expect(std.mem.indexOf(u8, settings, "\"mcp_servers\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "\"restart_required\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "\"files\"") != null);

    // A model save rewrites the file; the server list must come back with it, args and all.
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, allocator, .limited(64 * 1024));
    const read_back = try config_mod.parseFile(allocator, written);
    try std.testing.expectEqual(@as(usize, 1), read_back.mcp_servers.?.len);
    try std.testing.expectEqualStrings("files", read_back.mcp_servers.?[0].name);
    try std.testing.expectEqualStrings("/definitely/not/a/program", read_back.mcp_servers.?[0].command);
    try std.testing.expectEqualStrings("/tmp", read_back.mcp_servers.?[0].args[1]);

    // A different list is stored, and the answer says the running process needs a restart to dial it.
    try app.apply(.{ .mcp_servers = &.{.{ .name = "docs", .url = "https://mcp.example.com/mcp" }} });
    try std.testing.expect(app.restart_required);
    try std.testing.expectEqualStrings("docs", app.config.mcp_servers[0].name);
    try std.testing.expectEqualStrings("https://mcp.example.com/mcp", app.config.mcp_servers[0].url);
    const after = try app.settingsJson(allocator);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"restart_required\":true") != null);
    // A server that names both transports is refused rather than half-dialled later.
    try std.testing.expectError(error.McpServerTransport, app.apply(.{ .mcp_servers = &.{.{ .name = "odd", .command = "node", .url = "https://x/mcp" }} }));
}

test "a background command started in a run is readable and stoppable through the process tool" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    var runner = command.Runner.init(std.testing.io, .{});
    runner.jobs = &app.jobs;
    var buffer: [max_exposed_tools]tool.Tool = undefined;
    const registry = app.exposedTools(&runner, &buffer);

    // The model starts a server, reads its log, then stops it — three steps of one run.
    var steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "command", .arguments = "{\"command\":\"echo bg-hello; sleep 30\",\"mode\":\"background\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c2", .name = "process", .arguments = "{\"op\":\"output\",\"id\":\"job_1\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c3", .name = "process", .arguments = "{\"op\":\"stop\",\"id\":\"job_1\"}" }}) },
        .{ .text = "server handled" },
    };
    var scripted_model = scripted.Scripted.init(&steps);
    const session = try app.sessions.create("jobs", "", "");
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "start it", .at_ms = 1 });

    const outcome = try loop.run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted_model.asProvider(),
        .tools = registry,
        .conversation = session.conversation(),
        .clock = .{ .io = std.testing.io },
        .max_steps = 6,
    });
    try std.testing.expectEqual(loop.Status.finished, outcome.status);

    const transcript = try session.transcript(allocator);
    var started = false;
    var read = false;
    var stopped = false;
    for (transcript) |entry| {
        if (entry.role != .tool) continue;
        if (std.mem.indexOf(u8, entry.content, "\"job_id\":\"job_1\"") != null) started = true;
        if (std.mem.indexOf(u8, entry.content, "bg-hello") != null) read = true;
        if (std.mem.indexOf(u8, entry.content, "\"stopped\":true") != null) stopped = true;
    }
    try std.testing.expect(started);
    try std.testing.expect(read);
    try std.testing.expect(stopped);
}

test "one run reads, edits, writes and deletes a file, keeps a plan, and remembers a note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &path_buf);
    const project = try allocator.dupe(u8, path_buf[0..length]);
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "greeting.txt", .data = "hello world\n" });

    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/data", .{temporary.sub_path});
    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir, .model = "solo" });
    defer app.deinit();

    // One run doing the work a person would: read, write, edit, delete, plan, remember, recall.
    var steps = [_]provider.Response{
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c1", .name = "read_file", .arguments = "{\"path\":\"greeting.txt\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c2", .name = "write_file", .arguments = "{\"path\":\"notes.md\",\"content\":\"# notes\\n\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c3", .name = "text_replace", .arguments = "{\"path\":\"notes.md\",\"old_str\":\"# notes\",\"new_str\":\"# Notes\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c4", .name = "remove_file", .arguments = "{\"path\":\"greeting.txt\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c5", .name = "update_plan", .arguments = "{\"content\":\"## Goal\\n- [ ] ship it\\n\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c6", .name = "get_plan", .arguments = "{}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c7", .name = "save_memory", .arguments = "{\"content\":\"the greeting file was deleted in the tidy-up\",\"tags\":\"usecase||files\"}" }}) },
        .{ .tool_calls = @constCast(&[_]message.ToolCall{.{ .id = "c8", .name = "load_memory", .arguments = "{\"query\":\"greeting\"}" }}) },
        .{ .text = "tidy" },
    };
    var scripted_model = scripted.Scripted.init(&steps);
    const session = try app.sessions.create("usecase", project, "");
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "tidy this up", .at_ms = 1 });

    var runner = command.Runner.init(std.testing.io, .{});
    var buffer: [max_exposed_tools]tool.Tool = undefined;
    var binder: PlanBinder = .{ .store = &app.store, .session_id = session.id };
    const outcome = try loop.run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .model = scripted_model.asProvider(),
        .tools = app.exposedTools(&runner, &buffer),
        .conversation = session.conversation(),
        .clock = .{ .io = std.testing.io },
        .cwd = project,
        .session_id = session.id,
        .plan = .{ .ptr = &binder, .read = PlanBinder.read },
        .max_steps = 12,
    });

    try std.testing.expectEqual(loop.Status.finished, outcome.status);
    try std.testing.expectEqual(@as(usize, 8), outcome.tool_calls);

    // The disk really changed: the note exists with the edited line, and the greeting is gone.
    const notes = try temporary.dir.readFileAlloc(std.testing.io, "notes.md", allocator, .limited(4096));
    try std.testing.expectEqualStrings("# Notes\n", notes);
    try std.testing.expect((temporary.dir.statFile(std.testing.io, "greeting.txt", .{}) catch null) == null);

    // The plan landed on the session, and the memory is searchable by a word from it.
    const plan = try app.store.plan(allocator, session.id);
    try std.testing.expectEqualStrings("## Goal\n- [ ] ship it\n", plan);
    const remembered = try app.store.memories(allocator, .{ .text = "tidy-up" });
    try std.testing.expectEqual(@as(usize, 1), remembered.len);
    try std.testing.expectEqualStrings("usecase||files", remembered[0].tags);

    // And the plan written mid-run reached the very next prompt: that is what makes it survive a compaction.
    try std.testing.expect(std.mem.indexOf(u8, scripted_model.last_system_prompt, "## Current Plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted_model.last_system_prompt, "- [ ] ship it") != null);
}

test "a connection test through an agent that answers reports ok" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .models = &.{.{ .name = "solo", .provider = .scripted }} });

    const result = app.testAgent(allocator, "solo");

    try std.testing.expect(result.ok);
    try std.testing.expectEqualStrings("ok", result.message);
}

test "a connection test through an agent with no key says so without opening a socket" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    // An endpoint nothing listens on: if the failure were the socket, the test would be slow and say ConnectionRefused.
    try app.apply(.{ .models = &.{.{ .name = "bare", .provider = .openai, .base_url = "https://127.0.0.1:9/v1" }} });

    const result = app.testAgent(allocator, "bare");

    try std.testing.expect(!result.ok);
    try std.testing.expect(std.mem.indexOf(u8, result.message, "NoApiKey") != null);
}

test "an agent that names its tools runs with those tools, and one that names none keeps them all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();
    try app.apply(.{ .models = &.{
        .{ .name = "reader", .provider = .scripted, .tools = &.{ "read_file", "get_plan" } },
        .{ .name = "open", .provider = .scripted },
    } });

    var runner = command.Runner.init(std.testing.io, .{});
    var buffer: [max_exposed_tools]tool.Tool = undefined;

    // The list is the surface: no command, no write, no memory — only what the agent may use.
    const reader = app.exposedFor(&runner, &buffer, "reader");
    try std.testing.expectEqual(@as(usize, 2), reader.tools.len);
    try std.testing.expectEqualStrings("read_file", reader.tools[0].definition.name);
    try std.testing.expectEqualStrings("get_plan", reader.tools[1].definition.name);

    // An agent that names no tools carries every built-in, which is the default.
    var all_buffer: [max_exposed_tools]tool.Tool = undefined;
    try std.testing.expectEqual(builtin_tools, app.exposedFor(&runner, &all_buffer, "open").tools.len);

    // The document says what the agent may use, and says nothing when it may use everything.
    const body = try app.settingsJson(allocator);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[\"read_file\",\"get_plan\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[\"command\"") == null);
}

test "a tool name this process does not have is refused rather than silently dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    const app = try App.init(allocator, std.testing.io, .{ .data_dir = dir });
    defer app.deinit();

    try std.testing.expectError(error.UnknownTool, app.apply(.{ .models = &.{
        .{ .name = "odd", .provider = .scripted, .tools = &.{"teleport"} },
    } }));
}
