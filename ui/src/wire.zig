// What the backend answers with, read into owned values: no JSON slice outlives the call that read it.
const std = @import("std");

pub const Session = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    model: []const u8 = "",
    provider: []const u8 = "",
    cwd: []const u8 = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
    message_count: usize = 0,
    /// A run is in flight: the backend knows, so the window never infers it from the transcript.
    running: bool = false,
};

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "",
};

pub const Message = struct {
    role: []const u8 = "user",
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_call_id: []const u8 = "",
    at_ms: i64 = 0,
    /// What the model said to itself before answering: shown above the answer, dimmed.
    reasoning: []const u8 = "",
};

pub const Listing = struct {
    sessions: []const Session = &.{},
};

pub const Transcript = struct {
    session: Session = .{},
    messages: []const Message = &.{},
};

pub const Posted = struct {
    status: []const u8 = "",
    message: Message = .{},
};

/// What the backend says about itself: the agents it offers, and where MCP answers.
pub const Settings = struct {
    /// The model a new chat starts on: the name the document points at.
    model: []const u8 = "",
    /// Every agent a chat may pick, each with its own vendor and endpoint.
    agents: std.json.Value = .{ .null = {} },
    mcp: Mcp = .{},
    /// The MCP servers the backend dialled at startup, exactly as its config file spells them.
    mcp_servers: std.json.Value = .{ .null = {} },
    /// A save changed the server list; the running process only picks it up on its next start.
    restart_required: bool = false,
    /// The last change reached the config file; an older backend never sends it, and never wrote one either.
    persisted: bool = true,

    pub const Mcp = struct {
        http: []const u8 = "",
        stdio: []const u8 = "",
    };
};

/// One model as the picker shows it: the name, and the vendor behind it.
pub const ModelEntry = struct {
    name: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    endpoint: []const u8 = "",
    max_steps: usize = 0,
    shell_timeout_sec: usize = 0,
    /// What the settings form shows for this entry's reasoning: the vendor's own knobs, empty when it names none.
    reasoning_effort: []const u8 = "",
    thinking: []const u8 = "",
    thinking_budget: u32 = 0,
    /// The key this agent's entry carries: the document is the file, so the same value the file holds is shown.
    api_key: []const u8 = "",
    /// Whether this agent has a key at all (it also counts one the environment supplies), for the card's dot.
    api_key_set: bool = false,
    /// The tools this agent may use; `tools_set` false means it named none, which is every built-in.
    tools: []const []const u8 = &.{},
    tools_set: bool = false,
};

/// The agents in a settings body, in the order the document lists them.
pub fn modelEntries(arena: std.mem.Allocator, models: std.json.Value) ![]ModelEntry {
    const map = switch (models) {
        .object => |object| object,
        // An older backend answered with bare names; a name is still a model.
        .array => |list| {
            const entries = try arena.alloc(ModelEntry, list.items.len);
            for (list.items, 0..) |item, index| {
                entries[index] = .{ .name = switch (item) {
                    .string => |text| text,
                    else => "",
                } };
            }
            return entries;
        },
        else => return &.{},
    };
    const entries = try arena.alloc(ModelEntry, map.count());
    var iterator = map.iterator();
    var at: usize = 0;
    while (iterator.next()) |item| : (at += 1) {
        const detail = switch (item.value_ptr.*) {
            .object => |object| object,
            else => std.json.ObjectMap{},
        };
        entries[at] = .{
            .name = item.key_ptr.*,
            .provider = fieldText(detail, "provider"),
            .model = fieldText(detail, "model"),
            .endpoint = fieldText(detail, "base_url"),
            .max_steps = fieldCount(detail, "max_steps"),
            .shell_timeout_sec = fieldCount(detail, "shell_timeout_sec"),
            .reasoning_effort = fieldText(detail, "reasoning_effort"),
            .thinking = fieldText(detail, "thinking"),
            .thinking_budget = fieldBudget(detail, "thinking_budget"),
            .api_key = fieldText(detail, "api_key"),
            .api_key_set = fieldFlag(detail, "api_key_set"),
            .tools = fieldNames(arena, detail, "tools"),
            .tools_set = detail.get("tools") != null,
        };
    }
    return entries;
}

/// The entry a document points at, or null when it lists no such name.
pub fn modelNamed(entries: []const ModelEntry, name: []const u8) ?ModelEntry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn fieldText(map: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = map.get(key) orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

fn fieldCount(map: std.json.ObjectMap, key: []const u8) usize {
    const value = map.get(key) orelse return 0;
    if (value != .integer or value.integer <= 0) return 0;
    return @intCast(value.integer);
}

/// What one connection test answered: whether the agent's endpoint and key work, and what came back when they did not.
pub const TestOutcome = struct {
    ok: bool = false,
    message: []const u8 = "",
};

pub fn testOutcome(arena: std.mem.Allocator, body: []const u8) !TestOutcome {
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .allocate = .alloc_always });
    if (document != .object) return .{};
    return .{
        .ok = fieldFlag(document.object, "ok"),
        .message = fieldText(document.object, "message"),
    };
}

/// The agents a document lists, plus one more that copies `form`: what a save writes when a new agent is added.
pub fn withAgent(arena: std.mem.Allocator, models: std.json.Value, name: []const u8, form: FormModel) !std.json.Value {
    var map = try std.json.ObjectMap.init(arena, &.{}, &.{});
    if (models == .object) {
        var iterator = models.object.iterator();
        while (iterator.next()) |entry| try map.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    var agent = try std.json.ObjectMap.init(arena, &.{}, &.{});
    try agent.put(arena, "provider", .{ .string = try arena.dupe(u8, form.provider) });
    try agent.put(arena, "model", .{ .string = try arena.dupe(u8, form.model) });
    try agent.put(arena, "base_url", .{ .string = try arena.dupe(u8, form.base_url) });
    if (form.max_steps > 0) try agent.put(arena, "max_steps", .{ .integer = @intCast(form.max_steps) });
    if (form.shell_timeout_sec > 0) try agent.put(arena, "shell_timeout_sec", .{ .integer = @intCast(form.shell_timeout_sec) });
    if (form.reasoning_effort.len > 0) try agent.put(arena, "reasoning_effort", .{ .string = try arena.dupe(u8, form.reasoning_effort) });
    if (form.thinking.len > 0) try agent.put(arena, "thinking", .{ .string = try arena.dupe(u8, form.thinking) });
    if (form.thinking_budget > 0) try agent.put(arena, "thinking_budget", .{ .integer = @intCast(form.thinking_budget) });
    try map.put(arena, try arena.dupe(u8, name), .{ .object = agent });
    return .{ .object = map };
}

/// A list of names a document carries, empty when it names none.
fn fieldNames(arena: std.mem.Allocator, map: std.json.ObjectMap, key: []const u8) []const []const u8 {
    const value = map.get(key) orelse return &.{};
    const list = switch (value) {
        .array => |array| array,
        else => return &.{},
    };
    const names = arena.alloc([]const u8, list.items.len) catch return &.{};
    var at: usize = 0;
    for (list.items) |item| {
        if (item != .string or item.string.len == 0) continue;
        names[at] = item.string;
        at += 1;
    }
    return names[0..at];
}

/// A flag a backend sends as a boolean, false when it says nothing.
fn fieldFlag(map: std.json.ObjectMap, key: []const u8) bool {
    const value = map.get(key) orelse return false;
    return value == .bool and value.bool;
}

/// A token budget: a number a vendor takes, or zero when the entry names none.
fn fieldBudget(map: std.json.ObjectMap, key: []const u8) u32 {
    const value = map.get(key) orelse return 0;
    if (value != .integer or value.integer <= 0) return 0;
    return std.math.cast(u32, value.integer) orelse 0;
}

/// A settings change as both the form and the JSON box express it: absent fields are not sent.
pub const Patch = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,
    /// The agents a chat may pick, exactly as the document wrote them: a map of name → vendor details.
    agents: ?std.json.Value = null,

    /// The body `PATCH /api/config` takes: one object, only the fields that were named.
    pub fn body(self: Patch, arena: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        errdefer out.deinit();
        try std.json.Stringify.value(self, .{ .emit_null_optional_fields = false }, &out.writer);
        return out.toOwnedSlice();
    }
};

pub fn patch(arena: std.mem.Allocator, body: []const u8) !Patch {
    return parse(Patch, arena, body);
}

pub const Tool = struct {
    name: []const u8 = "",
    description: []const u8 = "",
};

pub const Tools = struct {
    tools: []const Tool = &.{},
};

const options: std.json.ParseOptions = .{ .allocate = .alloc_always, .ignore_unknown_fields = true };

fn parse(comptime T: type, arena: std.mem.Allocator, body: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, body, options);
}

pub fn listing(arena: std.mem.Allocator, body: []const u8) !Listing {
    return parse(Listing, arena, body);
}

pub fn transcript(arena: std.mem.Allocator, body: []const u8) !Transcript {
    return parse(Transcript, arena, body);
}

pub fn session(arena: std.mem.Allocator, body: []const u8) !Session {
    return parse(Session, arena, body);
}

pub fn posted(arena: std.mem.Allocator, body: []const u8) !Posted {
    return parse(Posted, arena, body);
}

pub fn settings(arena: std.mem.Allocator, body: []const u8) !Settings {
    return parse(Settings, arena, body);
}

pub fn tools(arena: std.mem.Allocator, body: []const u8) !Tools {
    return parse(Tools, arena, body);
}

/// The settings as one document a person can read and edit: the same values, indented when asked.
pub fn settingsDocument(arena: std.mem.Allocator, default_model: []const u8, models: std.json.Value, servers: std.json.Value, pretty: bool) ![]const u8 {
    const Document = struct {
        model: []const u8,
        agents: std.json.Value,
        /// Present only when the backend named a server, so a document without one says nothing about it.
        mcp_servers: ?std.json.Value = null,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try std.json.Stringify.value(Document{
        .model = default_model,
        .agents = models,
        .mcp_servers = if (servers == .null) null else servers,
    }, .{ .whitespace = if (pretty) .indent_2 else .minified, .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

/// One model as the window's form holds it: the values the JSON face must show so the two faces cannot disagree.
pub const FormModel = struct {
    /// The tools the agent may use; `tools_set` false leaves the list out, which means every tool.
    tools: []const []const u8 = &.{},
    tools_set: bool = false,
    name: []const u8 = "",
    provider: []const u8 = "",
    base_url: []const u8 = "",
    model: []const u8 = "",
    max_steps: usize = 0,
    shell_timeout_sec: u32 = 0,
    api_key: []const u8 = "",
    /// The key the backend already holds for the entry the form shows, so the document keeps the file's value.
    stored_api_key: []const u8 = "",
    /// The reasoning knobs: an empty one (or a zero budget) means the entry names none and the key is left out.
    reasoning_effort: []const u8 = "",
    thinking: []const u8 = "",
    thinking_budget: u32 = 0,
};

/// The agents map exactly as the config file spells it: the pane's own key flag is a view signal, not config.
fn withoutViewFlags(arena: std.mem.Allocator, models: std.json.Value) !std.json.Value {
    if (models != .object) return models;
    var agents: std.json.ObjectMap = .empty;
    var entries = models.object.iterator();
    while (entries.next()) |item| {
        switch (item.value_ptr.*) {
            .object => |fields| {
                var kept: std.json.ObjectMap = .empty;
                var iterator = fields.iterator();
                while (iterator.next()) |field| {
                    if (std.mem.eql(u8, field.key_ptr.*, "api_key_set")) continue;
                    try kept.put(arena, field.key_ptr.*, field.value_ptr.*);
                }
                try agents.put(arena, item.key_ptr.*, .{ .object = kept });
            },
            else => try agents.put(arena, item.key_ptr.*, item.value_ptr.*),
        }
    }
    return .{ .object = agents };
}

/// The backend's document with the entry the form edits replaced by the form's own values, so both faces say one thing.
pub fn documentWithForm(arena: std.mem.Allocator, default_model: []const u8, models: std.json.Value, servers: std.json.Value, form: FormModel, pretty: bool) ![]const u8 {
    // The document is config, never a view: the flag the card's dot reads has no place in it.
    const clean = try withoutViewFlags(arena, models);
    if (form.name.len == 0) return settingsDocument(arena, default_model, clean, servers, pretty);
    var map: std.json.ObjectMap = .empty;
    if (clean == .object) {
        var iterator = clean.object.iterator();
        while (iterator.next()) |item| try map.put(arena, item.key_ptr.*, item.value_ptr.*);
    }
    // Keep every field the form has no input for, then let the form own every field it does edit.
    var entry: std.json.ObjectMap = .empty;
    if (clean == .object) {
        if (clean.object.get(form.name)) |old| {
            if (old == .object) {
                var fields = old.object.iterator();
                while (fields.next()) |field| {
                    if (ownedByForm(field.key_ptr.*)) continue;
                    try entry.put(arena, field.key_ptr.*, field.value_ptr.*);
                }
            }
        }
    }
    // The order the backend's own document uses: the vendor, the model it asks, then where it dials.
    if (form.provider.len > 0) try entry.put(arena, "provider", .{ .string = form.provider });
    if (form.model.len > 0) try entry.put(arena, "model", .{ .string = form.model });
    try entry.put(arena, "base_url", .{ .string = form.base_url });
    if (form.max_steps > 0) try entry.put(arena, "max_steps", .{ .integer = @intCast(form.max_steps) });
    if (form.shell_timeout_sec > 0) try entry.put(arena, "shell_timeout_sec", .{ .integer = form.shell_timeout_sec });
    // What this window typed wins; otherwise the document shows the key the backend already holds for the entry.
    if (form.api_key.len > 0) {
        try entry.put(arena, "api_key", .{ .string = form.api_key });
    } else if (form.stored_api_key.len > 0) {
        try entry.put(arena, "api_key", .{ .string = form.stored_api_key });
    }
    // Every tool enabled is the default, so the document says nothing at all in that case.
    if (form.tools_set) {
        var picked = std.json.Array.init(arena);
        for (form.tools) |tool_name| try picked.append(.{ .string = tool_name });
        try entry.put(arena, "tools", .{ .array = picked });
    } else {
        _ = entry.orderedRemove("tools");
    }
    // The reasoning knobs: written while the form names one, dropped when the form leaves it empty.
    if (form.reasoning_effort.len > 0) try entry.put(arena, "reasoning_effort", .{ .string = form.reasoning_effort });
    if (form.thinking.len > 0) try entry.put(arena, "thinking", .{ .string = form.thinking });
    if (form.thinking_budget > 0) try entry.put(arena, "thinking_budget", .{ .integer = @intCast(form.thinking_budget) });
    try map.put(arena, form.name, .{ .object = entry });
    return settingsDocument(arena, form.name, .{ .object = map }, servers, pretty);
}

/// The keys the form writes itself: everything else in an entry is the JSON face's and must survive a save.
fn ownedByForm(key: []const u8) bool {
    for ([_][]const u8{ "model", "provider", "base_url", "max_steps", "shell_timeout_sec", "api_key", "reasoning_effort", "thinking", "thinking_budget" }) |owned| {
        if (std.mem.eql(u8, key, owned)) return true;
    }
    return false;
}

/// Just the `agents` field of a settings body, so the JSON face can keep the vendors it did not edit.
pub fn modelsValue(arena: std.mem.Allocator, body: []const u8) std.json.Value {
    const document = parse(std.json.Value, arena, body) catch return .{ .null = {} };
    return switch (document) {
        .object => |map| map.get("agents") orelse map.get("models") orelse .{ .null = {} },
        else => .{ .null = {} },
    };
}

/// The same for a change: what `Apply JSON` would send, written back as a document worth editing.
pub fn patchText(arena: std.mem.Allocator, patch_value: Patch) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try std.json.Stringify.value(patch_value, .{ .emit_null_optional_fields = false, .whitespace = .indent_2 }, &out.writer);
    return out.toOwnedSlice();
}

/// The human half of a tool's JSON report: its `output`, or the raw text when it is not one.
pub fn toolOutput(arena: std.mem.Allocator, body: []const u8) []const u8 {
    const Report = struct { output: []const u8 = "" };
    const report = std.json.parseFromSliceLeaky(Report, arena, body, options) catch return body;
    return if (report.output.len > 0) report.output else body;
}

/// The folder name a new chat is titled after: the last component of its working directory, on any OS.
pub fn folderName(cwd: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, cwd, "/\\");
    if (trimmed.len == 0) return cwd;
    var index = trimmed.len;
    while (index > 0) : (index -= 1) {
        const byte = trimmed[index - 1];
        if (byte == '/' or byte == '\\') return trimmed[index..];
    }
    return trimmed;
}

test "a listing is read into sessions with their working directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body =
        \\{"sessions":[{"id":"s_1","title":"demo","model":"m","provider":"scripted","cwd":"/tmp/project","created_at":7,"updated_at":9,"message_count":3}]}
    ;
    const read = try listing(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), read.sessions.len);
    try std.testing.expectEqualStrings("demo", read.sessions[0].title);
    try std.testing.expectEqualStrings("/tmp/project", read.sessions[0].cwd);
    try std.testing.expectEqual(@as(usize, 3), read.sessions[0].message_count);
}

test "a transcript keeps the tool calls a turn asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body =
        \\{"session":{"id":"s_1","title":"t"},"messages":[{"role":"assistant","content":"on it","tool_calls":[{"id":"c1","name":"command","arguments":"{\"command\":\"pwd\"}"}],"tool_call_id":"","at_ms":2}]}
    ;
    const read = try transcript(arena.allocator(), body);

    try std.testing.expectEqual(@as(usize, 1), read.messages.len);
    try std.testing.expectEqualStrings("command", read.messages[0].tool_calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, read.messages[0].tool_calls[0].arguments, "pwd") != null);
}

test "a tool report is shown as the command's output, not as its JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = "{\"ok\":true,\"output\":\"$ pwd\\n/tmp\\n[exit 0]\\n\"}";

    try std.testing.expect(std.mem.indexOf(u8, toolOutput(arena.allocator(), report), "$ pwd") != null);
    try std.testing.expectEqualStrings("not a report", toolOutput(arena.allocator(), "not a report"));
}

test "the backend's settings name the models, and each one carries its own vendor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body =
        \\{"model":"worker","agents":{"researcher":{"provider":"openai","base_url":"https://api.openai.com/v1","max_steps":8,"shell_timeout_sec":30},"worker":{"provider":"anthropic","model":"claude-sonnet-4-5","base_url":"https://api.anthropic.com/v1"}},"mcp":{"http":"http://127.0.0.1:8791/mcp","stdio":"agent-pabrik mcp"}}
    ;
    const read = try settings(allocator, body);
    const entries = try modelEntries(allocator, read.agents);

    try std.testing.expectEqualStrings("worker", read.model);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("researcher", entries[0].name);
    try std.testing.expectEqualStrings("openai", entries[0].provider);
    try std.testing.expectEqual(@as(usize, 8), entries[0].max_steps);
    const worker = modelNamed(entries, "worker").?;
    try std.testing.expectEqualStrings("anthropic", worker.provider);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", worker.model);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", worker.endpoint);
    try std.testing.expectEqualStrings("http://127.0.0.1:8791/mcp", read.mcp.http);
}

test "the document a form holds is written with the form's own values, key included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"researcher\":{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30},\"worker\":{\"provider\":\"anthropic\",\"model\":\"claude-sonnet-4-5\",\"base_url\":\"https://api.anthropic.com/v1\"}}");

    const body = try documentWithForm(allocator, "researcher", models, .{ .null = {} }, .{
        .name = "researcher",
        .provider = "openai",
        .base_url = "https://example.invalid/v1",
        .max_steps = 4,
        .shell_timeout_sec = 30,
        .api_key = "sk-live",
    }, false);

    // The entry the form edits is the form's, the key it typed is in the document, and the other model is untouched.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"base_url\":\"https://example.invalid/v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_steps\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key\":\"sk-live\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "claude-sonnet-4-5") != null);
}

test "the document carries the key the backend holds, and never the flag the pane reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"researcher\":{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\",\"api_key\":\"sk-kept\",\"api_key_set\":true}," ++
        "\"worker\":{\"provider\":\"anthropic\",\"base_url\":\"https://api.anthropic.com/v1\",\"api_key\":\"sk-other\",\"api_key_set\":true}}");

    // The form typed nothing, so the entry shows the key the backend already holds — the file's own value.
    const body = try documentWithForm(allocator, "researcher", models, .{ .null = {} }, .{
        .name = "researcher",
        .provider = "openai",
        .base_url = "https://api.openai.com/v1",
        .stored_api_key = "sk-kept",
    }, false);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key\":\"sk-kept\"") != null);
    // The agent the form is not editing keeps its own key, untouched.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"api_key\":\"sk-other\"") != null);
    // A view signal is not config: the document a person saves never names it.
    try std.testing.expect(std.mem.indexOf(u8, body, "api_key_set") == null);
}

test "a save from the form keeps the fields the form has no input for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"deepseek\":{\"provider\":\"openai\",\"base_url\":\"https://opencode.ai/v1\",\"temperature\":0.3}}");

    const body = try documentWithForm(allocator, "deepseek", models, .{ .null = {} }, .{
        .name = "deepseek",
        .provider = "openai",
        .base_url = "https://opencode.ai/v1",
        .max_steps = 6,
        .api_key = "sk-new",
    }, false);

    // A key with no input of its own is the JSON face's, so a form save must carry it through untouched.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_steps\":6") != null);
    // The reasoning knobs are the form's now, and a form that names none sends none — that is how one is switched off.
    try std.testing.expect(std.mem.indexOf(u8, body, "reasoning_effort") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\"") == null);
}

test "the reasoning knobs the form holds are the ones the document carries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"claude\":{\"provider\":\"anthropic\",\"base_url\":\"https://api.anthropic.com/v1\"}}");

    const body = try documentWithForm(allocator, "claude", models, .{ .null = {} }, .{
        .name = "claude",
        .provider = "anthropic",
        .base_url = "https://api.anthropic.com/v1",
        .max_steps = 8,
        .shell_timeout_sec = 30,
        .thinking = "on",
        .thinking_budget = 8192,
    }, false);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":\"on\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking_budget\":8192") != null);
}

test "a settings body names only the fields that changed, so a paste is a change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body = try (Patch{ .model = "gpt-5", .max_steps = 4 }).body(arena.allocator());

    try std.testing.expectEqualStrings("{\"model\":\"gpt-5\",\"max_steps\":4}", body);
}

test "a pasted settings document is read back as the change it describes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const read = try patch(arena.allocator(), "{\"provider\":\"openai\",\"model\":\"gpt-5\",\"api_key\":\"sk-x\"}");

    try std.testing.expectEqualStrings("openai", read.provider.?);
    try std.testing.expectEqualStrings("sk-x", read.api_key.?);
    try std.testing.expect(read.max_steps == null);
}

test "the tool registry is read as names and descriptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const read = try tools(arena.allocator(), "{\"tools\":[{\"name\":\"command\",\"description\":\"run one\",\"parameters\":{}}]}");

    try std.testing.expectEqual(@as(usize, 1), read.tools.len);
    try std.testing.expectEqualStrings("command", read.tools[0].name);
}

test "a chat is titled after the folder it will work in" {
    try std.testing.expectEqualStrings("project", folderName("/Users/ginwa/project/"));
    try std.testing.expectEqualStrings("work", folderName("C:\\work"));
    try std.testing.expectEqualStrings("/", folderName("/"));
}

test "a form save carries the MCP servers the backend named, untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"deepseek\":{\"provider\":\"openai\",\"base_url\":\"https://opencode.ai/v1\"}}");
    const servers = try parse(std.json.Value, allocator, "{\"files\":{\"command\":\"node\",\"args\":[\"server.js\"]}}");

    const body = try documentWithForm(allocator, "deepseek", models, servers, .{
        .name = "deepseek",
        .provider = "openai",
        .base_url = "https://opencode.ai/v1",
        .max_steps = 4,
        .api_key = "sk-new",
    }, false);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"mcp_servers\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"files\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "server.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_steps\":4") != null);

    // A backend that named no server writes no key at all, so an older process still reads the document.
    const plain = try documentWithForm(allocator, "deepseek", models, .{ .null = {} }, .{
        .name = "deepseek",
        .provider = "openai",
        .base_url = "https://opencode.ai/v1",
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, plain, "mcp_servers") == null);
}

test "the form's tool list reaches the document, and an unset list leaves the key out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const models = try parse(std.json.Value, allocator, "{\"solo\":{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\"}}");
    const servers: std.json.Value = .{ .null = {} };

    const picked = try documentWithForm(allocator, "solo", models, servers, .{
        .name = "solo",
        .provider = "openai",
        .base_url = "https://api.openai.com/v1",
        .model = "solo",
        .max_steps = 8,
        .tools = &.{ "read_file", "get_plan" },
        .tools_set = true,
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, picked, "\"tools\":[\"read_file\",\"get_plan\"]") != null);

    const none = try documentWithForm(allocator, "solo", models, servers, .{
        .name = "solo",
        .provider = "openai",
        .base_url = "https://api.openai.com/v1",
        .model = "solo",
        .tools_set = true,
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, none, "\"tools\":[]") != null);

    const all = try documentWithForm(allocator, "solo", models, servers, .{
        .name = "solo",
        .provider = "openai",
        .base_url = "https://api.openai.com/v1",
        .model = "solo",
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"tools\"") == null);
}
