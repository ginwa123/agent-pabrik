const std = @import("std");
const config_mod = @import("../config.zig");

pub const Verb = enum { serve, run, sessions, show, cancel, tools, mcp, help };

pub const Parsed = struct {
    verb: Verb = .help,
    prompt: []const u8 = "",
    session_id: []const u8 = "",
    cwd: []const u8 = "",
    config_path: []const u8 = "",
    /// The backend `cancel` talks to, when it is not this config's own host and port.
    server: []const u8 = "",
    overrides: config_mod.Overrides = .{},
};

pub const Failure = error{ UnknownVerb, MissingValue, UnknownFlag };

/// argv parsing, with no I/O and no state: what the CLI does with the result is the runner's business.
pub fn parse(argv: []const []const u8) Failure!Parsed {
    var parsed: Parsed = .{};
    if (argv.len == 0) return parsed;
    parsed.verb = verbOf(argv[0]) orelse return error.UnknownVerb;

    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const argument = argv[index];
        if (!std.mem.startsWith(u8, argument, "--")) {
            if (parsed.verb == .show or parsed.verb == .cancel) {
                parsed.session_id = argument;
                continue;
            }
            if (parsed.verb == .run and parsed.prompt.len == 0) {
                parsed.prompt = argument;
                continue;
            }
            return error.UnknownFlag;
        }
        const value = blk: {
            if (index + 1 >= argv.len) return error.MissingValue;
            index += 1;
            break :blk argv[index];
        };
        if (std.mem.eql(u8, argument, "--host")) {
            parsed.overrides.host = value;
        } else if (std.mem.eql(u8, argument, "--port")) {
            parsed.overrides.port = std.fmt.parseInt(u16, value, 10) catch return error.MissingValue;
        } else if (std.mem.eql(u8, argument, "--data-dir")) {
            parsed.overrides.data_dir = value;
        } else if (std.mem.eql(u8, argument, "--provider")) {
            parsed.overrides.provider = config_mod.providerFromName(value) orelse return error.UnknownFlag;
        } else if (std.mem.eql(u8, argument, "--model")) {
            parsed.overrides.model = value;
        } else if (std.mem.eql(u8, argument, "--api-key")) {
            parsed.overrides.api_key = value;
        } else if (std.mem.eql(u8, argument, "--base-url")) {
            parsed.overrides.base_url = value;
        } else if (std.mem.eql(u8, argument, "--max-steps")) {
            parsed.overrides.max_steps = std.fmt.parseInt(usize, value, 10) catch return error.MissingValue;
        } else if (std.mem.eql(u8, argument, "--config")) {
            parsed.config_path = value;
        } else if (std.mem.eql(u8, argument, "--prompt")) {
            parsed.prompt = value;
        } else if (std.mem.eql(u8, argument, "--session")) {
            parsed.session_id = value;
        } else if (std.mem.eql(u8, argument, "--server")) {
            parsed.server = value;
        } else if (std.mem.eql(u8, argument, "--cwd")) {
            parsed.cwd = value;
        } else {
            return error.UnknownFlag;
        }
    }
    return parsed;
}

fn verbOf(name: []const u8) ?Verb {
    const table = .{
        .{ "serve", Verb.serve },
        .{ "run", Verb.run },
        .{ "sessions", Verb.sessions },
        .{ "show", Verb.show },
        .{ "cancel", Verb.cancel },
        .{ "tools", Verb.tools },
        .{ "mcp", Verb.mcp },
        .{ "help", Verb.help },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

pub const usage =
    \\agent-pabrik — a minimalist AI coding agent backend
    \\
    \\usage:
    \\  agent-pabrik serve [--host H] [--port P] [--data-dir DIR] [--provider scripted|openai]
    \\  agent-pabrik run --prompt "…" [--cwd DIR] [--session ID] [--max-steps N]
    \\  agent-pabrik sessions
    \\  agent-pabrik show <session-id>
    \\  agent-pabrik cancel <session-id> [--server URL]   (stop the run a server has in flight)
    \\  agent-pabrik tools
    \\  agent-pabrik mcp            (MCP over stdio: newline-delimited JSON-RPC on stdin/stdout)
    \\  agent-pabrik help
    \\
    \\flags: --config FILE, --model M, --api-key K, --base-url URL, --server URL
    \\serve also answers MCP on POST /mcp; run/sessions/show/tools work without a server
    \\env:   AGENT_PABRIK_HOST, AGENT_PABRIK_PORT, AGENT_PABRIK_DATA_DIR,
    \\       AGENT_PABRIK_PROVIDER, AGENT_PABRIK_MODEL, AGENT_PABRIK_API_KEY,
    \\       AGENT_PABRIK_BASE_URL, AGENT_PABRIK_MAX_STEPS, OPENAI_API_KEY
    \\
;

test "a bare verb parses and carries no overrides" {
    const parsed = try parse(&.{"sessions"});

    try std.testing.expectEqual(Verb.sessions, parsed.verb);
    try std.testing.expect(parsed.overrides.port == null);
}

test "flags become config overrides" {
    const parsed = try parse(&.{ "serve", "--port", "9100", "--provider", "openai", "--data-dir", "/tmp/x" });

    try std.testing.expectEqual(Verb.serve, parsed.verb);
    try std.testing.expectEqual(@as(u16, 9100), parsed.overrides.port.?);
    try std.testing.expectEqual(config_mod.ProviderKind.openai, parsed.overrides.provider.?);
    try std.testing.expectEqualStrings("/tmp/x", parsed.overrides.data_dir.?);
}

test "the prompt can be positional or a flag" {
    const positional = try parse(&.{ "run", "echo hi" });
    const flagged = try parse(&.{ "run", "--prompt", "echo hi" });

    try std.testing.expectEqualStrings("echo hi", positional.prompt);
    try std.testing.expectEqualStrings("echo hi", flagged.prompt);
}

test "show takes the session id positionally" {
    const parsed = try parse(&.{ "show", "s_abc123" });

    try std.testing.expectEqual(Verb.show, parsed.verb);
    try std.testing.expectEqualStrings("s_abc123", parsed.session_id);
}

test "a verb nobody implements is refused instead of guessed" {
    try std.testing.expectError(error.UnknownVerb, parse(&.{"teleport"}));
}

test "a flag with no value is refused instead of silently ignored" {
    try std.testing.expectError(error.MissingValue, parse(&.{ "serve", "--port" }));
}

test "cancel takes the session id positionally and a server to ask" {
    const parsed = try parse(&.{ "cancel", "s_abc", "--server", "http://127.0.0.1:9000" });

    try std.testing.expectEqual(Verb.cancel, parsed.verb);
    try std.testing.expectEqualStrings("s_abc", parsed.session_id);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", parsed.server);
}
