const std = @import("std");

pub const ProviderKind = enum { scripted, openai };

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8099,
    data_dir: []const u8 = ".agent-pabrik",
    provider: ProviderKind = .scripted,
    model: []const u8 = "gpt-4o-mini",
    /// The models a chat may pick from; empty means "just `model`".
    models: []const []const u8 = &.{},
    api_key: []const u8 = "",
    base_url: []const u8 = "https://api.openai.com/v1",
    max_steps: usize = 8,
    shell_timeout_sec: u32 = 30,
    shell_max_output_bytes: usize = 16 * 1024,

    pub fn databasePath(self: Config, allocator: std.mem.Allocator) ![:0]u8 {
        const plain = try std.fmt.allocPrint(allocator, "{s}/agent.sqlite", .{self.data_dir});
        defer allocator.free(plain);
        return allocator.dupeZ(u8, plain);
    }

    pub fn applyFile(self: *Config, file: FileConfig) void {
        if (file.host) |value| self.host = value;
        if (file.port) |value| self.port = value;
        if (file.data_dir) |value| self.data_dir = value;
        if (file.provider) |value| {
            if (providerFromName(value)) |kind| self.provider = kind;
        }
        if (file.model) |value| self.model = value;
        if (file.models) |value| self.models = value;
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
        if (overrides.api_key) |value| self.api_key = value;
        if (overrides.base_url) |value| self.base_url = value;
        if (overrides.max_steps) |value| self.max_steps = value;
        if (overrides.shell_timeout_sec) |value| self.shell_timeout_sec = value;
    }
};

/// `agent-pabrik.json` — every field optional, so a file names only what it changes.
pub const FileConfig = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

pub fn parseFile(allocator: std.mem.Allocator, bytes: []const u8) !FileConfig {
    return std.json.parseFromSliceLeaky(FileConfig, allocator, bytes, .{ .ignore_unknown_fields = true });
}

pub const Overrides = struct {
    host: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    provider: ?ProviderKind = null,
    model: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
};

pub fn providerFromName(name: []const u8) ?ProviderKind {
    if (std.mem.eql(u8, name, "scripted")) return .scripted;
    if (std.mem.eql(u8, name, "openai")) return .openai;
    return null;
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

    try std.testing.expectEqual(@as(u16, 8099), config.port);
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
    const file = try parseFile(std.testing.allocator, "{\"provider\":\"openai\",\"model\":\"gpt-5\"}");
    var config: Config = .{};

    config.applyFile(file);

    try std.testing.expectEqual(ProviderKind.openai, config.provider);
    try std.testing.expectEqualStrings("gpt-5", config.model);
    try std.testing.expectEqual(@as(u16, 8099), config.port);
    try std.testing.expectEqual(@as(usize, 8), config.max_steps);
}

test "the sqlite file sits inside the data directory" {
    var config: Config = .{};
    config.data_dir = "/var/tmp/agent";

    const path = try config.databasePath(std.testing.allocator);
    defer std.testing.allocator.free(path);

    try std.testing.expectEqualStrings("/var/tmp/agent/agent.sqlite", path);
}
