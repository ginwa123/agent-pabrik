const std = @import("std");
const database = @import("databases").database;
const message = @import("../agent/message.zig");
const json = @import("../json.zig");

pub const Failure = database.Error;

pub const Row = struct {
    id: []const u8,
    title: []const u8,
    model: []const u8,
    provider: []const u8,
    cwd: []const u8 = "",
    created_at: i64,
    updated_at: i64,
    message_count: usize,

    pub fn deinit(self: Row, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.model);
        allocator.free(self.provider);
        allocator.free(self.cwd);
    }
};

const session_columns = "id, title, model, provider, cwd, created_at, updated_at";
const message_columns = "role, content, tool_calls, tool_call_id, at_ms, reasoning, reasoning_raw";

const schema = [_][]const u8{
    "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, title TEXT NOT NULL, model TEXT NOT NULL, provider TEXT NOT NULL, cwd TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, tool_calls TEXT, tool_call_id TEXT, at_ms INTEGER NOT NULL, reasoning TEXT, reasoning_raw TEXT)",
    "CREATE INDEX IF NOT EXISTS messages_by_session ON messages (session_id, id)",
    // A note the agent may recall later: `content` and `tags` are nullable because ruangsql binds an empty slice as NULL.
    "CREATE TABLE IF NOT EXISTS memories (id INTEGER PRIMARY KEY AUTOINCREMENT, content TEXT, tags TEXT, created_at INTEGER NOT NULL)",
};

/// One remembered note, with its own storage: what `load_memory` hands back.
pub const Memory = struct {
    id: i64,
    content: []u8,
    tags: []u8,
    created_at: i64,

    pub fn deinit(self: Memory, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
        allocator.free(self.tags);
    }
};

/// What `load_memory` asks for: one id, or words that must all appear, tags that must all be present, and a window.
pub const MemoryQuery = struct {
    id: ?i64 = null,
    text: []const u8 = "",
    tags: []const u8 = "",
    limit: usize = 10,
    offset: usize = 0,
};

/// Sessions and their transcript in one SQLite file: no server, no migrations directory, one schema.
pub const Store = struct {
    allocator: std.mem.Allocator,
    db: *database.Db,

    pub fn migrate(self: Store) Failure!void {
        for (schema) |statement| try self.db.exec(self.allocator, statement, &.{});
        try self.ensureSessionColumn("cwd");
        try self.ensureSessionColumn("plan");
        try self.ensureMessageColumns();
    }

    /// A database written before reasoning was kept gains the two columns instead of losing the chat.
    fn ensureMessageColumns(self: Store) Failure!void {
        for ([_][]const u8{ "reasoning", "reasoning_raw" }) |wanted| {
            var present = false;
            {
                var rows = try self.db.query(self.allocator, "PRAGMA table_info(messages)", &.{});
                defer rows.deinit();
                while (try rows.next()) |row| {
                    defer row.deinit(self.allocator);
                    if (row.values.len > 1 and std.mem.eql(u8, row.values[1], wanted)) present = true;
                }
            }
            if (present) continue;
            var statement: [64]u8 = undefined;
            const sql = std.fmt.bufPrint(&statement, "ALTER TABLE messages ADD COLUMN {s} TEXT", .{wanted}) catch return Failure.OutOfMemory;
            try self.db.exec(self.allocator, sql, &.{});
        }
    }

    /// A database written before `cwd` or `plan` existed gains the column instead of being refused.
    fn ensureSessionColumn(self: Store, wanted: []const u8) Failure!void {
        var present = false;
        {
            var rows = try self.db.query(self.allocator, "PRAGMA table_info(sessions)", &.{});
            defer rows.deinit();
            while (try rows.next()) |row| {
                defer row.deinit(self.allocator);
                if (row.values.len > 1 and std.mem.eql(u8, row.values[1], wanted)) present = true;
            }
        }
        if (present) return;
        var statement: [96]u8 = undefined;
        const sql = std.fmt.bufPrint(&statement, "ALTER TABLE sessions ADD COLUMN {s} TEXT", .{wanted}) catch return Failure.OutOfMemory;
        try self.db.exec(self.allocator, sql, &.{});
    }

    /// The session's plan as markdown, or an empty slice when it has none yet.
    pub fn plan(self: Store, allocator: std.mem.Allocator, session_id: []const u8) Failure![]u8 {
        var rows = try self.db.query(self.allocator, "SELECT plan FROM sessions WHERE id = $1", &.{session_id});
        defer rows.deinit();
        const row = (try rows.next()) orelse return allocator.alloc(u8, 0);
        defer row.deinit(self.allocator);
        return allocator.dupe(u8, row.values[0]);
    }

    /// Replace the session's plan. An unknown id is not an error the caller can act on here; it stores nothing.
    pub fn setPlan(self: Store, session_id: []const u8, text: []const u8) Failure!void {
        try self.db.exec(self.allocator, "UPDATE sessions SET plan = $1 WHERE id = $2", &.{ text, session_id });
    }

    /// Remember one note and answer the id it landed under, so the caller can name it later.
    pub fn saveMemory(self: Store, content: []const u8, tags: []const u8, at_ms: i64) Failure!i64 {
        var at: [24]u8 = undefined;
        try self.db.exec(
            self.allocator,
            "INSERT INTO memories (content, tags, created_at) VALUES ($1, $2, $3)",
            &.{ content, tags, try number(&at, at_ms) },
        );
        const row = try self.db.queryRow(self.allocator, "SELECT last_insert_rowid()", &.{});
        defer row.deinit(self.allocator);
        return parseInt(row.values[0]);
    }

    /// The notes that carry every word and every tag asked for, newest first.
    pub fn memories(self: Store, allocator: std.mem.Allocator, query: MemoryQuery) Failure![]Memory {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList([]const u8) = .empty;
        const where = try memoryFilter(scratch, &args, query);
        const sql = try std.fmt.allocPrint(
            scratch,
            "SELECT id, content, tags, created_at FROM memories{s} ORDER BY id DESC LIMIT {d} OFFSET {d}",
            .{ where, @min(query.limit, memory_limit_ceiling), query.offset },
        );

        var rows = try self.db.query(self.allocator, sql, args.items);
        defer rows.deinit();
        var found: std.ArrayList(Memory) = .empty;
        errdefer {
            for (found.items) |memory| memory.deinit(allocator);
            found.deinit(allocator);
        }
        while (try rows.next()) |row| {
            defer row.deinit(self.allocator);
            try found.append(allocator, .{
                .id = parseInt(row.values[0]),
                .content = try allocator.dupe(u8, row.values[1]),
                .tags = try allocator.dupe(u8, row.values[2]),
                .created_at = parseInt(row.values[3]),
            });
        }
        return found.toOwnedSlice(allocator);
    }

    /// How many notes the same filter matches, so a page can say what it left out.
    pub fn memoryCount(self: Store, query: MemoryQuery) Failure!usize {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList([]const u8) = .empty;
        const where = try memoryFilter(scratch, &args, query);
        const sql = try std.fmt.allocPrint(scratch, "SELECT COUNT(*) FROM memories{s}", .{where});
        const row = try self.db.queryRow(self.allocator, sql, args.items);
        defer row.deinit(self.allocator);
        return @intCast(parseInt(row.values[0]));
    }

    pub fn insert(self: Store, row: Row) Failure!void {
        var created: [24]u8 = undefined;
        var updated: [24]u8 = undefined;
        try self.db.exec(
            self.allocator,
            "INSERT INTO sessions (" ++ session_columns ++ ") VALUES ($1, $2, $3, $4, $5, $6, $7)",
            &.{ row.id, row.title, row.model, row.provider, row.cwd, try number(&created, row.created_at), try number(&updated, row.updated_at) },
        );
    }

    pub fn list(self: Store, allocator: std.mem.Allocator) Failure![]Row {
        var rows = try self.db.query(
            self.allocator,
            "SELECT s.id, s.title, s.model, s.provider, s.cwd, s.created_at, s.updated_at, (SELECT COUNT(*) FROM messages m WHERE m.session_id = s.id) FROM sessions s ORDER BY s.created_at DESC, s.id",
            &.{},
        );
        defer rows.deinit();

        var found: std.ArrayList(Row) = .empty;
        errdefer {
            for (found.items) |row| row.deinit(allocator);
            found.deinit(allocator);
        }
        while (try rows.next()) |row| {
            defer row.deinit(self.allocator);
            try found.append(allocator, try copy(allocator, row.values));
        }
        return found.toOwnedSlice(allocator);
    }

    pub fn find(self: Store, allocator: std.mem.Allocator, id: []const u8) Failure!?Row {
        var rows = try self.db.query(
            self.allocator,
            "SELECT s.id, s.title, s.model, s.provider, s.cwd, s.created_at, s.updated_at, (SELECT COUNT(*) FROM messages m WHERE m.session_id = s.id) FROM sessions s WHERE s.id = $1",
            &.{id},
        );
        defer rows.deinit();
        const row = (try rows.next()) orelse return null;
        defer row.deinit(self.allocator);
        return try copy(allocator, row.values);
    }

    pub fn appendMessage(self: Store, session_id: []const u8, sender: message.Message) Failure!void {
        var at: [24]u8 = undefined;
        var calls: std.Io.Writer.Allocating = .init(self.allocator);
        defer calls.deinit();
        if (sender.tool_calls.len > 0) {
            std.json.Stringify.value(sender.tool_calls, .{}, &calls.writer) catch return Failure.OutOfMemory;
        } else {
            calls.writer.writeAll("[]") catch return Failure.OutOfMemory;
        }
        try self.db.exec(
            self.allocator,
            "INSERT INTO messages (session_id, " ++ message_columns ++ ") VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
            &.{
                session_id,
                @tagName(sender.role),
                sender.content,
                calls.written(),
                sender.tool_call_id,
                try number(&at, sender.at_ms),
                sender.reasoning,
                sender.reasoning_raw,
            },
        );
    }

    pub fn setModel(self: Store, id: []const u8, model: []const u8) Failure!void {
        try self.db.exec(self.allocator, "UPDATE sessions SET model = $1 WHERE id = $2", &.{ model, id });
    }

    pub fn touch(self: Store, id: []const u8, updated_at: i64) Failure!void {
        var updated: [24]u8 = undefined;
        try self.db.exec(
            self.allocator,
            "UPDATE sessions SET updated_at = $1 WHERE id = $2",
            &.{ try number(&updated, updated_at), id },
        );
    }

    pub fn messages(self: Store, allocator: std.mem.Allocator, session_id: []const u8) Failure![]message.Message {
        var rows = try self.db.query(
            self.allocator,
            "SELECT " ++ message_columns ++ " FROM messages WHERE session_id = $1 ORDER BY id",
            &.{session_id},
        );
        defer rows.deinit();

        var found: std.ArrayList(message.Message) = .empty;
        errdefer found.deinit(allocator);
        while (try rows.next()) |row| {
            defer row.deinit(self.allocator);
            try found.append(allocator, try toMessage(allocator, row.values));
        }
        return found.toOwnedSlice(allocator);
    }

    pub fn delete(self: Store, id: []const u8) Failure!void {
        try self.db.exec(self.allocator, "DELETE FROM messages WHERE session_id = $1", &.{id});
        try self.db.exec(self.allocator, "DELETE FROM sessions WHERE id = $1", &.{id});
    }
};

fn number(buffer: *[24]u8, value: i64) Failure![]const u8 {
    return std.fmt.bufPrint(buffer, "{d}", .{value}) catch Failure.OutOfMemory;
}

/// The most notes one search may return, so a tool call cannot pull the whole table into a prompt.
pub const memory_limit_ceiling: usize = 50;

/// The WHERE clause a memory search asks for: every word and every tag must appear, wildcards taken literally.
fn memoryFilter(scratch: std.mem.Allocator, args: *std.ArrayList([]const u8), query: MemoryQuery) ![]const u8 {
    var clause: std.ArrayList(u8) = .empty;
    var written: usize = 0;
    if (query.id) |id| {
        try clause.appendSlice(scratch, "id = ?");
        try args.append(scratch, try std.fmt.allocPrint(scratch, "{d}", .{id}));
        written += 1;
    }
    var words = std.mem.tokenizeAny(u8, query.text, " \t\r\n");
    while (words.next()) |word| try appendMemoryTerm(scratch, &clause, args, word, &written);
    // Tags arrive `||`-separated from a tool call and space-separated from a person; both mean the same.
    var tags = std.mem.tokenizeAny(u8, query.tags, "|, \t\r\n");
    while (tags.next()) |tag| try appendMemoryTerm(scratch, &clause, args, tag, &written);
    if (written == 0) return "";
    return std.fmt.allocPrint(scratch, " WHERE {s}", .{clause.items});
}

fn appendMemoryTerm(scratch: std.mem.Allocator, clause: *std.ArrayList(u8), args: *std.ArrayList([]const u8), term: []const u8, written: *usize) !void {
    const pattern = try likePattern(scratch, term);
    if (written.* > 0) try clause.appendSlice(scratch, " AND ");
    try clause.appendSlice(scratch, "(content LIKE ? ESCAPE '\\' OR tags LIKE ? ESCAPE '\\')");
    try args.append(scratch, pattern);
    try args.append(scratch, pattern);
    written.* += 1;
}

/// `%term%` with the term's own `%`, `_` and `\` escaped, so a search for `100%` is a search for those four bytes.
fn likePattern(scratch: std.mem.Allocator, term: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(scratch, '%');
    for (term) |byte| {
        if (byte == '\\' or byte == '%' or byte == '_') try out.append(scratch, '\\');
        try out.append(scratch, byte);
    }
    try out.append(scratch, '%');
    return out.items;
}

fn parseInt(raw: []const u8) i64 {
    return std.fmt.parseInt(i64, raw, 10) catch 0;
}

fn copy(allocator: std.mem.Allocator, values: [][]u8) Failure!Row {
    return .{
        .id = try allocator.dupe(u8, values[0]),
        .title = try allocator.dupe(u8, values[1]),
        .model = try allocator.dupe(u8, values[2]),
        .provider = try allocator.dupe(u8, values[3]),
        .cwd = try allocator.dupe(u8, values[4]),
        .created_at = parseInt(values[5]),
        .updated_at = parseInt(values[6]),
        .message_count = @intCast(parseInt(values[7])),
    };
}

fn toMessage(allocator: std.mem.Allocator, values: [][]u8) Failure!message.Message {
    const role = std.meta.stringToEnum(message.Role, values[0]) orelse .user;
    const calls: []message.ToolCall = if (values[2].len == 0)
        &.{}
    else
        std.json.parseFromSliceLeaky([]message.ToolCall, allocator, values[2], .{ .allocate = .alloc_always }) catch &.{};
    return .{
        .role = role,
        .content = try allocator.dupe(u8, values[1]),
        .tool_calls = calls,
        .tool_call_id = try allocator.dupe(u8, values[3]),
        .at_ms = parseInt(values[4]),
        .reasoning = try allocator.dupe(u8, values[5]),
        .reasoning_raw = try allocator.dupe(u8, values[6]),
    };
}

pub const Fixture = struct {
    temp: database.TempDb,

    pub fn init(allocator: std.mem.Allocator) !Fixture {
        var temp = try database.createTempDb(allocator, .{});
        errdefer temp.deinit();
        return .{ .temp = temp };
    }

    pub fn store(self: *Fixture, allocator: std.mem.Allocator) Store {
        return .{ .allocator = allocator, .db = &self.temp.db };
    }

    pub fn deinit(self: *Fixture) void {
        self.temp.deinit();
    }
};

test "a created session shows up in the listing with its metadata" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();

    try store.insert(.{ .id = "s_1", .title = "first", .model = "gpt-4o-mini", .provider = "scripted", .created_at = 10, .updated_at = 10, .message_count = 0 });

    const rows = try store.list(std.testing.allocator);
    defer {
        for (rows) |row| row.deinit(std.testing.allocator);
        std.testing.allocator.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("first", rows[0].title);
    try std.testing.expectEqual(@as(usize, 0), rows[0].message_count);
}

test "the transcript comes back in the order it was written" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });

    try store.appendMessage("s_1", .{ .role = .user, .content = "run the tests", .at_ms = 2 });
    try store.appendMessage("s_1", .{ .role = .assistant, .content = "on it", .at_ms = 3 });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = try store.messages(arena.allocator(), "s_1");

    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqualStrings("run the tests", messages[0].content);
    try std.testing.expectEqual(message.Role.assistant, messages[1].role);
    try std.testing.expectEqual(@as(i64, 3), messages[1].at_ms);
}

test "a turn with tool calls keeps them across the round trip" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
    const calls = [_]message.ToolCall{.{ .id = "c1", .name = "command", .arguments = "{\"command\":\"ls\"}" }};

    try store.appendMessage("s_1", .{ .role = .assistant, .tool_calls = &calls, .at_ms = 5 });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = try store.messages(arena.allocator(), "s_1");

    try std.testing.expectEqual(@as(usize, 1), messages[0].tool_calls.len);
    try std.testing.expectEqualStrings("command", messages[0].tool_calls[0].name);
    try std.testing.expectEqualStrings("c1", messages[0].tool_calls[0].id);
}

test "a reply's reasoning is read back with the answer it belongs to" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });

    try store.appendMessage("s_1", .{
        .role = .assistant,
        .content = "4",
        .reasoning = "the person wants the number alone",
        .reasoning_raw = "[{\"type\":\"thinking\",\"thinking\":\"the person wants the number alone\",\"signature\":\"sig_1\"}]",
        .at_ms = 2,
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = try store.messages(arena.allocator(), "s_1");

    try std.testing.expectEqualStrings("4", messages[0].content);
    try std.testing.expectEqualStrings("the person wants the number alone", messages[0].reasoning);
    try std.testing.expect(std.mem.indexOf(u8, messages[0].reasoning_raw, "sig_1") != null);
}

test "the listing counts the messages actually stored" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
    try store.appendMessage("s_1", .{ .role = .user, .content = "one", .at_ms = 1 });
    try store.appendMessage("s_1", .{ .role = .user, .content = "two", .at_ms = 2 });

    const rows = try store.list(std.testing.allocator);
    defer {
        for (rows) |row| row.deinit(std.testing.allocator);
        std.testing.allocator.free(rows);
    }

    try std.testing.expectEqual(@as(usize, 2), rows[0].message_count);
}

test "deleting a session takes its transcript with it" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
    try store.appendMessage("s_1", .{ .role = .user, .content = "bye", .at_ms = 1 });

    try store.delete("s_1");

    try std.testing.expect((try store.find(std.testing.allocator, "s_1")) == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = try store.messages(arena.allocator(), "s_1");
    try std.testing.expectEqual(@as(usize, 0), messages.len);
}

test "the session's working directory is read back with the session" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();

    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .cwd = "/tmp/project", .created_at = 1, .updated_at = 1, .message_count = 0 });

    const found = (try store.find(std.testing.allocator, "s_1")).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/tmp/project", found.cwd);
}

test "an unknown session reads back as absent rather than as an error" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();

    try std.testing.expect((try store.find(std.testing.allocator, "s_missing")) == null);
}

test "a plan is kept per session, rewritten in place, and absent until written" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    try store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
    try store.insert(.{ .id = "s_2", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // A session nobody planned for has no plan: the tool can say "empty" instead of inventing one.
    try std.testing.expectEqual(@as(usize, 0), (try store.plan(arena.allocator(), "s_1")).len);

    try store.setPlan("s_1", "## Goal\n- [ ] one\n- [ ] two\n");
    try std.testing.expectEqualStrings("## Goal\n- [ ] one\n- [ ] two\n", try store.plan(arena.allocator(), "s_1"));
    // The plan belongs to that chat alone.
    try std.testing.expectEqual(@as(usize, 0), (try store.plan(arena.allocator(), "s_2")).len);

    // A rewritten plan replaces the old one; nothing is appended behind the caller's back.
    try store.setPlan("s_1", "## Goal\n- [x] one\n- [ ] two\n");
    try std.testing.expectEqualStrings("## Goal\n- [x] one\n- [ ] two\n", try store.plan(arena.allocator(), "s_1"));
}

test "a memory is found by its words and narrowed by its tags" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const first = try store.saveMemory("the vendor answers 400 on a replayed reasoning_content", "agent-pabrik||gotcha", 10);
    _ = try store.saveMemory("the window remembers the key this person typed", "agent-pabrik||ui", 11);

    const by_word = try store.memories(arena.allocator(), .{ .text = "replayed" });
    try std.testing.expectEqual(@as(usize, 1), by_word.len);
    try std.testing.expectEqual(first, by_word[0].id);
    try std.testing.expectEqualStrings("agent-pabrik||gotcha", by_word[0].tags);

    const by_tag = try store.memories(arena.allocator(), .{ .tags = "ui" });
    try std.testing.expectEqual(@as(usize, 1), by_tag.len);
    try std.testing.expect(std.mem.indexOf(u8, by_tag[0].content, "key this person typed") != null);

    // Two words mean both of them: a note that has only one is not a hit.
    try std.testing.expectEqual(@as(usize, 0), (try store.memories(arena.allocator(), .{ .text = "vendor window" })).len);
    try std.testing.expectEqual(@as(usize, 2), try store.memoryCount(.{}));
    try std.testing.expectEqual(@as(usize, 1), try store.memoryCount(.{ .tags = "gotcha" }));
}

test "memories come back newest first, one page at a time" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    _ = try store.saveMemory("one", "n", 1);
    _ = try store.saveMemory("two", "n", 2);
    const newest = try store.saveMemory("three", "n", 3);

    const page = try store.memories(arena.allocator(), .{ .limit = 2 });
    try std.testing.expectEqual(@as(usize, 2), page.len);
    try std.testing.expectEqual(newest, page[0].id);
    try std.testing.expectEqualStrings("two", page[1].content);

    const rest = try store.memories(arena.allocator(), .{ .limit = 2, .offset = 2 });
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings("one", rest[0].content);
}

test "a wildcard inside a search is the character the person typed, not a pattern" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = fixture.store(std.testing.allocator);
    try store.migrate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    _ = try store.saveMemory("coverage went from 10% to 100%", "tests", 1);
    _ = try store.saveMemory("coverage went from 1000 to 2000", "tests", 2);

    const percent = try store.memories(arena.allocator(), .{ .text = "100%" });
    try std.testing.expectEqual(@as(usize, 1), percent.len);
    try std.testing.expect(std.mem.indexOf(u8, percent[0].content, "to 100%") != null);
}
