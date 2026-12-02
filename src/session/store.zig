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
const message_columns = "role, content, tool_calls, tool_call_id, at_ms";

const schema = [_][]const u8{
    "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, title TEXT NOT NULL, model TEXT NOT NULL, provider TEXT NOT NULL, cwd TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, tool_calls TEXT, tool_call_id TEXT, at_ms INTEGER NOT NULL)",
    "CREATE INDEX IF NOT EXISTS messages_by_session ON messages (session_id, id)",
};

/// Sessions and their transcript in one SQLite file: no server, no migrations directory, one schema.
pub const Store = struct {
    allocator: std.mem.Allocator,
    db: *database.Db,

    pub fn migrate(self: Store) Failure!void {
        for (schema) |statement| try self.db.exec(self.allocator, statement, &.{});
        try self.ensureCwd();
    }

    /// A database written before `cwd` existed gains the column instead of being refused.
    fn ensureCwd(self: Store) Failure!void {
        var present = false;
        {
            var rows = try self.db.query(self.allocator, "PRAGMA table_info(sessions)", &.{});
            defer rows.deinit();
            while (try rows.next()) |row| {
                defer row.deinit(self.allocator);
                if (row.values.len > 1 and std.mem.eql(u8, row.values[1], "cwd")) present = true;
            }
        }
        if (present) return;
        try self.db.exec(self.allocator, "ALTER TABLE sessions ADD COLUMN cwd TEXT", &.{});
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
            "INSERT INTO messages (session_id, " ++ message_columns ++ ") VALUES ($1, $2, $3, $4, $5, $6)",
            &.{ session_id, @tagName(sender.role), sender.content, calls.written(), sender.tool_call_id, try number(&at, sender.at_ms) },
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
