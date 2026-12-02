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

/// What the backend says about itself: what a run will use, and where MCP answers.
pub const Settings = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    base_url: []const u8 = "",
    max_steps: usize = 8,
    shell_timeout_sec: u32 = 30,
    api_key_set: bool = false,
    /// The models a chat may pick from.
    models: []const []const u8 = &.{},
    mcp: Mcp = .{},

    pub const Mcp = struct {
        http: []const u8 = "",
        stdio: []const u8 = "",
    };
};

/// A settings change as both the form and the JSON box express it: absent fields are not sent.
pub const Patch = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    max_steps: ?usize = null,
    shell_timeout_sec: ?u32 = null,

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

/// The document the JSON box shows and accepts: what a run uses and the models it may pick, no key.
pub fn settingsText(buffer: []u8, values: Settings, models: []const []const u8) []const u8 {
    var list: [512]u8 = undefined;
    var length: usize = 0;
    length += add(&list, length, ",\"models\":[");
    for (models, 0..) |name, index| {
        if (index > 0) length += add(&list, length, ",");
        length += (std.fmt.bufPrint(list[length..], "\"{s}\"", .{name}) catch return "").len;
    }
    length += add(&list, length, "]");
    return std.fmt.bufPrint(
        buffer,
        "{{\"provider\":\"{s}\",\"model\":\"{s}\",\"base_url\":\"{s}\",\"max_steps\":{d},\"shell_timeout_sec\":{d}{s}}}",
        .{ values.provider, values.model, values.base_url, values.max_steps, values.shell_timeout_sec, list[0..length] },
    ) catch "";
}

fn add(buffer: []u8, at: usize, text: []const u8) usize {
    if (at + text.len > buffer.len) return 0;
    @memcpy(buffer[at..][0..text.len], text);
    return text.len;
}

/// The settings as one document a person can read and edit: the same values, indented when asked.
pub fn settingsDocument(arena: std.mem.Allocator, values: Settings, models: []const []const u8, pretty: bool) ![]const u8 {
    const Document = struct {
        provider: []const u8,
        model: []const u8,
        base_url: []const u8,
        max_steps: usize,
        shell_timeout_sec: u32,
        models: []const []const u8,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try std.json.Stringify.value(Document{
        .provider = values.provider,
        .model = values.model,
        .base_url = values.base_url,
        .max_steps = values.max_steps,
        .shell_timeout_sec = values.shell_timeout_sec,
        .models = models,
    }, .{ .whitespace = if (pretty) .indent_2 else .minified }, &out.writer);
    return out.toOwnedSlice();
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

test "the backend's settings are read with the MCP entry points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body =
        \\{"provider":"openai","model":"gpt-5","base_url":"https://api.openai.com/v1","max_steps":4,"shell_timeout_sec":30,"api_key_set":true,"data_dir":"/tmp/x","mcp":{"http":"http://127.0.0.1:8791/mcp","stdio":"agent-pabrik mcp"}}
    ;
    const read = try settings(arena.allocator(), body);

    try std.testing.expectEqualStrings("openai", read.provider);
    try std.testing.expectEqualStrings("gpt-5", read.model);
    try std.testing.expectEqual(@as(usize, 4), read.max_steps);
    try std.testing.expect(read.api_key_set);
    try std.testing.expectEqualStrings("http://127.0.0.1:8791/mcp", read.mcp.http);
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
