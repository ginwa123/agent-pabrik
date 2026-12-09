const std = @import("std");

pub const ProviderKind = enum { scripted, openai, anthropic };

/// One model a chat may pick: the name a person sees, and every vendor detail its runs need.
pub const ModelConfig = struct {
    /// What the picker shows, and what a session stores as its `model`.
    name: []const u8,
    /// The vendor this entry talks to; null means the file's global `provider`.
    provider: ?ProviderKind = null,
    /// The vendor's own model id, when it differs from the name the picker shows.
    model: []const u8 = "",
    /// The endpoint; empty means the global `base_url`, or the provider's own default.
    base_url: []const u8 = "",
    /// The key; empty means the global `api_key`.
    api_key: []const u8 = "",
    /// This entry's own ceilings, when it needs them.
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
    /// How hard an OpenAI-compatible reasoning model thinks: sent verbatim as `reasoning_effort` ("low", "medium", "high").
    reasoning_effort: []const u8 = "",
    /// Anthropic extended thinking: "on" gives it a budget, "auto" lets the API pick one, "" or "off" leaves it out.
    thinking: []const u8 = "",
    /// The budget that thinking may spend, in tokens; 0 means half the reply ceiling.
    thinking_budget: u32 = 0,
    /// The built-in tools this agent may use, by name; null means every tool, an empty list means none.
    tools: ?[]const []const u8 = null,

    /// The id the vendor knows this model by: the entry's own, or its name.
    pub fn modelId(self: ModelConfig) []const u8 {
        return if (self.model.len > 0) self.model else self.name;
    }

    /// The provider this entry runs on: its own, or the process default.
    pub fn providerOr(self: ModelConfig, fallback: ProviderKind) ProviderKind {
        return self.provider orelse fallback;
    }
};

/// One MCP server this process dials at startup: a program it spawns and speaks stdio to, or an HTTP endpoint.
pub const McpServerConfig = struct {
    /// The name a catalog tool is filed under (`mcp_<name>_<tool>`) and the filter `search_tool` takes.
    name: []const u8,
    /// A stdio server: the program to start, and the arguments it starts with.
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    /// An HTTP server: the endpoint that answers JSON-RPC over POST.
    url: []const u8 = "",
    /// Extra request headers for an HTTP server, such as an Authorization token.
    headers: []const McpHeader = &.{},

    /// Which transport this entry names: exactly one of the two is set, and the parser enforces it.
    pub fn isStdio(self: McpServerConfig) bool {
        return self.command.len > 0;
    }
};

pub const McpHeader = struct { name: []const u8, value: []const u8 };

/// The most servers a config may name: each one is a live connection this process keeps open.
pub const max_mcp_servers: usize = 8;
pub const max_mcp_args: usize = 16;
pub const max_mcp_headers: usize = 8;

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    /// The one port: `ui/src/api.zig`'s `default_base_url` dials it, and every doc and CI leg names it.
    port: u16 = 8791,
    data_dir: []const u8 = ".agent-pabrik",
    provider: ProviderKind = .scripted,
    model: []const u8 = "gpt-4o-mini",
    /// The models a chat may pick from, each with its own provider and key; empty means "just `model`".
    models: []const ModelConfig = &.{},
    /// The MCP servers this process dials at startup; their tools reach the model through the catalog.
    mcp_servers: []const McpServerConfig = &.{},
    api_key: []const u8 = "",
    base_url: []const u8 = "https://api.openai.com/v1",
    max_steps: usize = 8,
    shell_timeout_sec: u32 = 30,
    shell_max_output_bytes: usize = 16 * 1024,
    /// The file a settings change writes back to; empty means this process never touches disk.
    config_path: []const u8 = "",

    pub fn databasePath(self: Config, allocator: std.mem.Allocator) ![:0]u8 {
        const plain = try std.fmt.allocPrint(allocator, "{s}/agent.sqlite", .{self.data_dir});
        defer allocator.free(plain);
        return allocator.dupeZ(u8, plain);
    }

    /// The model a chat picked, by the name the picker showed, or null when the config does not list it.
    pub fn modelNamed(self: Config, name: []const u8) ?ModelConfig {
        for (self.models) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    pub fn applyFile(self: *Config, file: FileConfig) void {
        if (file.host) |value| self.host = value;
        if (file.port) |value| self.port = value;
        if (file.data_dir) |value| self.data_dir = value;
        if (file.provider) |value| {
            if (providerFromName(value)) |kind| self.provider = kind;
        }
        if (file.model) |value| self.model = value;
        if (file.models) |value| {
            self.models = value;
            // A file that lists models and names no default model means the first one it lists.
            if (file.model == null and value.len > 0) self.model = value[0].name;
        }
        if (file.mcp_servers) |value| self.mcp_servers = value;
        if (file.api_key) |value| self.api_key = value;
        if (file.base_url) |value| self.base_url = value;
        if (file.max_steps) |value| self.max_steps = value;
        if (file.shell_timeout_sec) |value| self.shell_timeout_sec = value;
    }

    pub fn fromEnvironment(self: *Config, env: *const std.process.Environ.Map) void {
        if (env.get("AGENT_PABRIK_HOST")) |value| self.host = value;
        if (env.get("AGENT_PABRIK_PORT")) |value| self.port = std.fmt.parseInt(u16, value, 10) catch self.port;
        if (env.get("AGENT_PABRIK_DATA_DIR")) |value| self.data_dir = value;
        if (env.get("AGENT_PABRIK_PROVIDER")) |value| {
            if (providerFromName(value)) |kind| self.provider = kind;
        }
        if (env.get("AGENT_PABRIK_MODEL")) |value| self.model = value;
        if (env.get("AGENT_PABRIK_BASE_URL")) |value| self.base_url = value;
        if (env.get("AGENT_PABRIK_MAX_STEPS")) |value| self.max_steps = std.fmt.parseInt(usize, value, 10) catch self.max_steps;
        if (env.get("OPENAI_API_KEY")) |value| self.api_key = value;
        if (env.get("AGENT_PABRIK_API_KEY")) |value| self.api_key = value;
    }

    pub fn applyOverrides(self: *Config, overrides: Overrides) void {
        if (overrides.host) |value| self.host = value;
        if (overrides.port) |value| self.port = value;
        if (overrides.data_dir) |value| self.data_dir = value;
        if (overrides.provider) |value| self.provider = value;
        if (overrides.model) |value| self.model = value;
        if (overrides.models) |value| self.models = value;
        if (overrides.api_key) |value| self.api_key = value;
        if (overrides.base_url) |value| self.base_url = value;
        if (overrides.max_steps) |value| self.max_steps = value;
        if (overrides.shell_timeout_sec) |value| self.shell_timeout_sec = value;
    }

    /// One rule every reader keeps: the default model names a listed entry, so no run and no form names nothing.
    pub fn normalize(self: *Config) void {
        if (self.models.len == 0) return;
        if (self.modelNamed(self.model) != null) return;
        self.model = self.models[0].name;
    }
};

/// `agent-pabrik.json` — every field optional, so a file names only what it changes.
pub const FileConfig = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    models: ?[]const ModelConfig = null,
    mcp_servers: ?[]const McpServerConfig = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

/// The file as JSON sees it: `models` is read raw, because it is a map of profiles or a plain list of names.
pub const RawFile = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    agents: ?std.json.Value = null,
    /// The key `agents` replaced: an older file still loads, and nothing writes this one again.
    models: ?std.json.Value = null,
    /// The MCP servers to dial at startup, read raw because each entry is a small document of its own.
    mcp_servers: ?std.json.Value = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

/// The most tool names one agent may name: the built-ins it could pick from.
pub const max_agent_tools: usize = 16;

pub const ModelListFailure = error{ ModelListInvalid, UnknownProvider, InvalidThinkingMode, OutOfMemory };

pub fn parseFile(allocator: std.mem.Allocator, bytes: []const u8) !FileConfig {
    const raw = try std.json.parseFromSliceLeaky(RawFile, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{
        .host = raw.host,
        .port = raw.port,
        .data_dir = raw.data_dir,
        .provider = raw.provider,
        .model = raw.model,
        .models = if (raw.agents orelse raw.models) |value| try modelsFrom(allocator, value) else null,
        .mcp_servers = if (raw.mcp_servers) |value| try serversFrom(allocator, value) else null,
        .api_key = raw.api_key,
        .base_url = raw.base_url,
        .max_steps = raw.max_steps,
        .shell_timeout_sec = raw.shell_timeout_sec,
    };
}

/// Read a `models` value: a map of `name → {provider, model, base_url, api_key, max_steps, shell_timeout_sec}`.
pub fn modelsFrom(allocator: std.mem.Allocator, value: std.json.Value) ModelListFailure![]ModelConfig {
    switch (value) {
        .object => |map| {
            const entries = try allocator.alloc(ModelConfig, map.count());
            var iterator = map.iterator();
            var at: usize = 0;
            while (iterator.next()) |item| : (at += 1) {
                var entry = try entryFrom(allocator, item.value_ptr.*);
                entry.name = item.key_ptr.*;
                entries[at] = entry;
            }
            return entries;
        },
        .array => |list| {
            const entries = try allocator.alloc(ModelConfig, list.items.len);
            for (list.items, 0..) |item, index| {
                entries[index] = switch (item) {
                    .string => |name| .{ .name = name },
                    .object => try entryFrom(allocator, item),
                    else => return error.ModelListInvalid,
                };
            }
            return entries;
        },
        else => return error.ModelListInvalid,
    }
}

fn entryFrom(allocator: std.mem.Allocator, value: std.json.Value) ModelListFailure!ModelConfig {
    const map = switch (value) {
        .object => |object| object,
        else => return error.ModelListInvalid,
    };
    var entry: ModelConfig = .{ .name = textIn(map, "name") };
    if (map.get("provider")) |provider_value| {
        const name = switch (provider_value) {
            .string => |text| text,
            else => return error.ModelListInvalid,
        };
        if (name.len > 0) entry.provider = providerFromName(name) orelse return error.UnknownProvider;
    }
    entry.model = textIn(map, "model");
    entry.base_url = textIn(map, "base_url");
    entry.api_key = textIn(map, "api_key");
    if (positive(map, "max_steps")) |value_integer| entry.max_steps = @intCast(value_integer);
    if (positive(map, "shell_timeout_sec")) |value_integer| entry.shell_timeout_sec = @intCast(value_integer);
    entry.reasoning_effort = std.mem.trim(u8, textIn(map, "reasoning_effort"), " \t");
    entry.thinking = try thinkingMode(textIn(map, "thinking"));
    if (positive(map, "thinking_budget")) |value_integer| entry.thinking_budget = @intCast(@min(value_integer, max_thinking_budget));
    if (map.get("tools")) |tools| {
        entry.tools = stringsFrom(allocator, tools, max_agent_tools) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ModelListInvalid,
        };
    }
    return entry;
}

pub const McpListFailure = error{ McpListInvalid, TooManyMcpServers, McpServerTransport, InvalidMcpUrl, OutOfMemory };

/// Read `mcp_servers`: a map of `name → {command, args}` or `name → {url, headers}` — exactly one transport each.
pub fn serversFrom(allocator: std.mem.Allocator, value: std.json.Value) McpListFailure![]McpServerConfig {
    const map = switch (value) {
        .object => |object| object,
        else => return error.McpListInvalid,
    };
    if (map.count() > max_mcp_servers) return error.TooManyMcpServers;
    const entries = try allocator.alloc(McpServerConfig, map.count());
    var iterator = map.iterator();
    var at: usize = 0;
    while (iterator.next()) |item| : (at += 1) {
        entries[at] = try serverFrom(allocator, item.key_ptr.*, item.value_ptr.*);
    }
    return entries;
}

fn serverFrom(allocator: std.mem.Allocator, name: []const u8, value: std.json.Value) McpListFailure!McpServerConfig {
    const map = switch (value) {
        .object => |object| object,
        else => return error.McpListInvalid,
    };
    if (std.mem.trim(u8, name, " \t").len == 0) return error.McpListInvalid;
    var entry = McpServerConfig{ .name = name, .command = textIn(map, "command"), .url = textIn(map, "url") };
    // One server speaks one transport: a stdio program or an HTTP endpoint, never both and never neither.
    if (entry.command.len > 0 and entry.url.len > 0) return error.McpServerTransport;
    if (entry.command.len == 0 and entry.url.len == 0) return error.McpServerTransport;
    if (entry.url.len > 0 and !isHttpUrl(entry.url)) return error.InvalidMcpUrl;
    if (map.get("args")) |args| entry.args = try stringsFrom(allocator, args, max_mcp_args);
    if (map.get("headers")) |headers| entry.headers = try headersFrom(allocator, headers);
    return entry;
}

fn stringsFrom(allocator: std.mem.Allocator, value: std.json.Value, max: usize) McpListFailure![]const []const u8 {
    const list = switch (value) {
        .array => |array| array,
        else => return error.McpListInvalid,
    };
    if (list.items.len > max) return error.McpListInvalid;
    const entries = try allocator.alloc([]const u8, list.items.len);
    for (list.items, 0..) |item, index| {
        entries[index] = switch (item) {
            .string => |text| text,
            else => return error.McpListInvalid,
        };
    }
    return entries;
}

fn headersFrom(allocator: std.mem.Allocator, value: std.json.Value) McpListFailure![]const McpHeader {
    const map = switch (value) {
        .object => |object| object,
        else => return error.McpListInvalid,
    };
    if (map.count() > max_mcp_headers) return error.McpListInvalid;
    const entries = try allocator.alloc(McpHeader, map.count());
    var iterator = map.iterator();
    var at: usize = 0;
    while (iterator.next()) |item| : (at += 1) {
        entries[at] = .{ .name = item.key_ptr.*, .value = textIn(map, item.key_ptr.*) };
    }
    return entries;
}

pub fn isHttpUrl(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://");
}

/// The thinking modes this build can honour: a typo is a refused save, never a switch that silently does nothing.
pub fn thinkingMode(raw: []const u8) ModelListFailure![]const u8 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return "";
    if (std.mem.eql(u8, text, "off")) return "";
    if (std.mem.eql(u8, text, "on")) return "on";
    if (std.mem.eql(u8, text, "auto")) return "auto";
    return error.InvalidThinkingMode;
}

/// The largest budget a vendor takes, so one stray digit cannot turn a config into a rewrite the API refuses.
pub const max_thinking_budget: u64 = 2_000_000;

fn textIn(map: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = map.get(key) orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

fn positive(map: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = map.get(key) orelse return null;
    if (value != .integer or value.integer <= 0) return null;
    return @intCast(value.integer);
}

pub const Overrides = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    provider: ?ProviderKind = null,
    model: ?[]const u8 = null,
    models: ?[]const ModelConfig = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

pub fn providerFromName(name: []const u8) ?ProviderKind {
    if (std.mem.eql(u8, name, "scripted")) return .scripted;
    if (std.mem.eql(u8, name, "openai")) return .openai;
    if (std.mem.eql(u8, name, "anthropic")) return .anthropic;
    return null;
}

test "a model list may name its own vendor, id, endpoint and key" {
    const bytes =
        \\{"agents":{"researcher":{"provider":"openai","model":"gpt-4o-mini","base_url":"https://api.openai.com/v1","api_key":"sk-a"},
        \\"worker":{"provider":"anthropic","model":"claude-sonnet-4-5","base_url":"https://api.anthropic.com/v1","api_key":"sk-b","max_steps":4}}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), bytes);
    const models = file.models.?;

    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("researcher", models[0].name);
    try std.testing.expectEqual(ProviderKind.openai, models[0].provider.?);
    try std.testing.expectEqualStrings("gpt-4o-mini", models[0].modelId());
    try std.testing.expectEqualStrings("sk-a", models[0].api_key);
    try std.testing.expectEqualStrings("worker", models[1].name);
    try std.testing.expectEqual(ProviderKind.anthropic, models[1].provider.?);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", models[1].modelId());
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", models[1].base_url);
    try std.testing.expectEqual(@as(?usize, 4), models[1].max_steps);
}

test "a profile with no model id asks the vendor for the name the picker shows" {
    const bytes =
        \\{"agents":{"fast":{"base_url":"https://api.deepseek.com/v1","api_key":"sk-d"}}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), bytes);
    const entry = file.models.?[0];

    try std.testing.expectEqualStrings("fast", entry.modelId());
    try std.testing.expect(entry.provider == null);
    try std.testing.expectEqual(ProviderKind.scripted, entry.providerOr(.scripted));
}

test "a plain list of names still lists models, and the first one becomes the default" {
    const bytes =
        \\{"agents":["gpt-4o-mini","gpt-5"]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), bytes);
    var config: Config = .{};

    config.applyFile(file);

    try std.testing.expectEqual(@as(usize, 2), config.models.len);
    try std.testing.expectEqualStrings("gpt-5", config.models[1].name);
    try std.testing.expect(config.models[1].provider == null);
    try std.testing.expectEqualStrings("gpt-4o-mini", config.model);
    try std.testing.expect(config.modelNamed("gpt-5") != null);
}

test "a profile that names a provider this build does not have is refused" {
    const bytes =
        \\{"agents":{"odd":{"provider":"cohere"}}}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.UnknownProvider, parseFile(arena.allocator(), bytes));
}

test "a model entry carries its own reasoning effort and thinking budget" {
    const bytes =
        \\{"agents":{"deepseek":{"provider":"openai","reasoning_effort":"high"},
        \\"claude":{"provider":"anthropic","thinking":"on","thinking_budget":8192},
        \\"auto":{"provider":"anthropic","thinking":"auto"}}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const models = (try parseFile(arena.allocator(), bytes)).models.?;

    try std.testing.expectEqualStrings("high", models[0].reasoning_effort);
    try std.testing.expectEqualStrings("", models[0].thinking);
    try std.testing.expectEqualStrings("on", models[1].thinking);
    try std.testing.expectEqual(@as(u32, 8192), models[1].thinking_budget);
    try std.testing.expectEqualStrings("auto", models[2].thinking);
    try std.testing.expectEqual(@as(u32, 0), models[2].thinking_budget);
}

test "a thinking mode this build cannot honour is refused rather than ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.InvalidThinkingMode, parseFile(arena.allocator(), "{\"models\":{\"odd\":{\"thinking\":\"maybe\"}}}"));
    try std.testing.expectEqualStrings("", try thinkingMode("off"));
    try std.testing.expectEqualStrings("on", try thinkingMode(" on "));
}

test "a chat finds the model it picked by name, and an unlisted name finds nothing" {
    var config: Config = .{};
    config.models = &.{.{ .name = "researcher", .provider = .openai }};

    try std.testing.expectEqual(ProviderKind.openai, config.modelNamed("researcher").?.providerOr(.scripted));
    try std.testing.expect(config.modelNamed("nobody") == null);
}

test "a file whose default model is not one of its agents starts on the first it lists" {
    const bytes =
        \\{"model":"gpt-4o-mini","agents":{"researcher":{"provider":"openai"},"worker":{"provider":"anthropic"}}}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), bytes);
    var config: Config = .{};
    config.applyFile(file);

    // The name was not listed, so it could not be dialled: the first entry is what a chat and the form get.
    config.normalize();

    try std.testing.expectEqualStrings("researcher", config.model);
    try std.testing.expect(config.modelNamed(config.model) != null);
}

test "a file written before the rename still names its agents under the old key" {
    const bytes =
        \\{"model":"researcher","models":{"researcher":{"provider":"openai","base_url":"https://api.openai.com/v1"}}}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), bytes);
    var config: Config = .{};
    config.applyFile(file);

    // Nothing is lost on the first start after the rename: the old key still reads, and the next save writes `agents`.
    try std.testing.expectEqual(@as(usize, 1), config.models.len);
    try std.testing.expectEqualStrings("researcher", config.models[0].name);
}

test "a configured port is read from the environment" {
    var config: Config = .{};
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("AGENT_PABRIK_PORT", "9001");

    config.fromEnvironment(&env);

    try std.testing.expectEqual(@as(u16, 9001), config.port);
}

test "a nonsense port keeps the default so the server still starts" {
    var config: Config = .{};
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("AGENT_PABRIK_PORT", "not-a-port");

    config.fromEnvironment(&env);

    try std.testing.expectEqual(@as(u16, 8791), config.port);
}

test "an explicit key beats the ambient OpenAI key" {
    var config: Config = .{};
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-ambient");
    try env.put("AGENT_PABRIK_API_KEY", "sk-explicit");

    config.fromEnvironment(&env);

    try std.testing.expectEqualStrings("sk-explicit", config.api_key);
}

test "a command line flag wins over the environment and the defaults" {
    var config: Config = .{};
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("AGENT_PABRIK_MODEL", "from-environ");
    config.fromEnvironment(&env);

    config.applyOverrides(.{ .model = "from-flag", .port = 7000 });

    try std.testing.expectEqualStrings("from-flag", config.model);
    try std.testing.expectEqual(@as(u16, 7000), config.port);
}

test "a config file names only what it changes and the rest stays default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try parseFile(arena.allocator(), "{\"provider\":\"openai\",\"model\":\"gpt-5\"}");
    var config: Config = .{};

    config.applyFile(file);

    try std.testing.expectEqual(ProviderKind.openai, config.provider);
    try std.testing.expectEqualStrings("gpt-5", config.model);
    try std.testing.expectEqual(@as(u16, 8791), config.port);
    try std.testing.expectEqual(@as(usize, 8), config.max_steps);
}

test "a config names a stdio MCP server and an HTTP one, each with its own transport details" {
    const bytes =
        \\{"mcp_servers":{"files":{"command":"node","args":["server.js","/tmp"]},"docs":{"url":"https://mcp.example.com/mcp","headers":{"Authorization":"Bearer t"}}}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const servers = (try parseFile(arena.allocator(), bytes)).mcp_servers.?;

    try std.testing.expectEqual(@as(usize, 2), servers.len);
    try std.testing.expectEqualStrings("files", servers[0].name);
    try std.testing.expect(servers[0].isStdio());
    try std.testing.expectEqualStrings("node", servers[0].command);
    try std.testing.expectEqual(@as(usize, 2), servers[0].args.len);
    try std.testing.expectEqualStrings("/tmp", servers[0].args[1]);
    try std.testing.expectEqualStrings("", servers[0].url);

    try std.testing.expectEqualStrings("docs", servers[1].name);
    try std.testing.expect(!servers[1].isStdio());
    try std.testing.expectEqualStrings("https://mcp.example.com/mcp", servers[1].url);
    try std.testing.expectEqual(@as(usize, 1), servers[1].headers.len);
    try std.testing.expectEqualStrings("Authorization", servers[1].headers[0].name);
    try std.testing.expectEqualStrings("Bearer t", servers[1].headers[0].value);
}

test "a server that names both transports, or neither, is refused instead of dialled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Neither: there is nothing to connect to, so the file is wrong rather than the server unreachable.
    try std.testing.expectError(error.McpServerTransport, parseFile(arena.allocator(), "{\"mcp_servers\":{\"void\":{}}}"));
    // Both: the transport would have to guess, which is exactly what a silent fallback would do.
    try std.testing.expectError(error.McpServerTransport, parseFile(arena.allocator(), "{\"mcp_servers\":{\"both\":{\"command\":\"node\",\"url\":\"https://x/mcp\"}}}"));
    // An endpoint that is not http(s) is not one this process can dial.
    try std.testing.expectError(error.InvalidMcpUrl, parseFile(arena.allocator(), "{\"mcp_servers\":{\"odd\":{\"url\":\"wss://x/mcp\"}}}"));
}

test "the sqlite file sits inside the data directory" {
    var config: Config = .{};
    config.data_dir = "/var/tmp/agent";

    const path = try config.databasePath(std.testing.allocator);
    defer std.testing.allocator.free(path);

    try std.testing.expectEqualStrings("/var/tmp/agent/agent.sqlite", path);
}
