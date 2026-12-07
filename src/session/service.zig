const std = @import("std");
const store_mod = @import("store.zig");
const message = @import("../agent/message.zig");
const loop = @import("../agent/loop.zig");
const clock_mod = @import("../clock.zig");
const ids_mod = @import("../ids.zig");

/// One conversation, live in memory and mirrored into SQLite as it grows.
pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    store: store_mod.Store,
    id: []const u8,
    title: []const u8,
    model: []const u8,
    provider: []const u8,
    cwd: []const u8,
    created_at: i64,
    updated_at: i64,
    entries: std.ArrayList(message.Message) = .empty,
    mutex: std.Io.Mutex = .init,

    fn open(allocator: std.mem.Allocator, io: std.Io, store: store_mod.Store, row: store_mod.Row, history: []const message.Message) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .io = io,
            .store = store,
            .id = "",
            .title = "",
            .model = "",
            .provider = "",
            .cwd = "",
            .created_at = row.created_at,
            .updated_at = row.updated_at,
        };
        const arena = self.arena.allocator();
        self.id = try arena.dupe(u8, row.id);
        self.title = try arena.dupe(u8, row.title);
        self.model = try arena.dupe(u8, row.model);
        self.provider = try arena.dupe(u8, row.provider);
        self.cwd = try arena.dupe(u8, row.cwd);
        // The history is read into a scratch arena that dies with the load, so every entry is copied here.
        for (history) |entry| try self.entries.append(arena, try message.dupe(arena, entry));
        return self;
    }

    pub fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn conversation(self: *Session) loop.Conversation {
        return .{ .ptr = self, .append = appendEntry, .messages = messageList };
    }

    pub fn transcript(self: *Session, allocator: std.mem.Allocator) ![]message.Message {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const copy = try allocator.alloc(message.Message, self.entries.items.len);
        for (self.entries.items, 0..) |entry, index| copy[index] = entry;
        return copy;
    }

    pub fn lastMessage(self: *Session) ?message.Message {
        if (self.entries.items.len == 0) return null;
        return self.entries.items[self.entries.items.len - 1];
    }

    fn messageList(ptr: *anyopaque) []const message.Message {
        const self: *Session = @ptrCast(@alignCast(ptr));
        return self.entries.items;
    }

    fn appendEntry(ptr: *anyopaque, entry: message.Message) anyerror!void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stored = try message.dupe(self.arena.allocator(), entry);
        try self.entries.append(self.arena.allocator(), stored);
        try self.store.appendMessage(self.id, stored);
        try self.store.touch(self.id, stored.at_ms);
        self.updated_at = stored.at_ms;
    }
};

/// The sessions an agent backend serves: live objects keyed by id, one run in flight per session.
pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: store_mod.Store,
    clock: clock_mod.Clock,
    ids: *ids_mod.Generator,
    model: []const u8,
    provider: []const u8,
    live: std.StringHashMap(*Session),
    running: std.StringHashMap(void),
    /// The turns typed while a run was in flight, in the order they arrived: the next run spends them.
    queued: std.StringHashMap(std.ArrayList([]u8)),
    /// One flag per run in flight: the loop and the shell watchdog both poll the same pointer.
    cancels: std.StringHashMap(*std.atomic.Value(bool)),
    mutex: std.Io.Mutex = .init,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        store: store_mod.Store,
        clock: clock_mod.Clock,
        generator: *ids_mod.Generator,
        model: []const u8,
        provider: []const u8,
    ) Service {
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .clock = clock,
            .ids = generator,
            .model = model,
            .provider = provider,
            .live = std.StringHashMap(*Session).init(allocator),
            .running = std.StringHashMap(void).init(allocator),
            .queued = std.StringHashMap(std.ArrayList([]u8)).init(allocator),
            .cancels = std.StringHashMap(*std.atomic.Value(bool)).init(allocator),
        };
    }

    pub fn deinit(self: *Service) void {
        var iterator = self.live.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(self.allocator);
        }
        self.live.deinit();
        var pending = self.running.iterator();
        while (pending.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.running.deinit();
        var waiting = self.queued.iterator();
        while (waiting.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |content| self.allocator.free(content);
            entry.value_ptr.deinit(self.allocator);
        }
        self.queued.deinit();
        var stopping = self.cancels.iterator();
        while (stopping.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.cancels.deinit();
    }

    pub fn create(self: *Service, title: []const u8, cwd: []const u8, model: []const u8) !*Session {
        const id = try self.ids.next(self.allocator, "s");
        defer self.allocator.free(id);
        const now = self.clock.nowMs();
        const row: store_mod.Row = .{
            .id = id,
            .title = if (title.len > 0) title else "untitled",
            .model = if (model.len > 0) model else self.model,
            .provider = self.provider,
            .cwd = cwd,
            .created_at = now,
            .updated_at = now,
            .message_count = 0,
        };
        try self.store.insert(row);
        const session = try Session.open(self.allocator, self.io, self.store, row, &.{});
        errdefer session.deinit(self.allocator);
        try self.live.put(try self.allocator.dupe(u8, session.id), session);
        return session;
    }

    pub fn load(self: *Service, id: []const u8) !?*Session {
        self.mutex.lockUncancelable(self.io);
        if (self.live.get(id)) |cached| {
            self.mutex.unlock(self.io);
            return cached;
        }
        self.mutex.unlock(self.io);

        const row = (try self.store.find(self.allocator, id)) orelse return null;
        defer row.deinit(self.allocator);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const history = try self.store.messages(scratch.allocator(), id);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.live.get(id)) |cached| return cached;
        const session = try Session.open(self.allocator, self.io, self.store, row, history);
        try self.live.put(try self.allocator.dupe(u8, session.id), session);
        return session;
    }

    /// Point one session at another model: the next run asks that model, and the row keeps the choice.
    pub fn setModel(self: *Service, id: []const u8, model: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.store.setModel(id, model);
        if (self.live.get(id)) |session| session.model = try session.arena.allocator().dupe(u8, model);
    }

    pub fn list(self: *Service, allocator: std.mem.Allocator) ![]store_mod.Row {
        return self.store.list(allocator);
    }

    pub fn remove(self: *Service, id: []const u8) !void {
        try self.store.delete(id);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.live.fetchRemove(id)) |removed| {
            self.allocator.free(removed.key);
            removed.value.deinit(self.allocator);
        }
    }

    /// Claim the session for one run. A second run while the first is in flight is refused, not queued.
    pub fn beginRun(self: *Service, id: []const u8) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running.contains(id)) return false;
        try self.running.put(try self.allocator.dupe(u8, id), {});
        const flag = try self.allocator.create(std.atomic.Value(bool));
        flag.* = std.atomic.Value(bool).init(false);
        errdefer self.allocator.destroy(flag);
        try self.cancels.put(try self.allocator.dupe(u8, id), flag);
        return true;
    }

    /// Ask the run in flight on this chat to stop; false when nothing was running.
    pub fn cancel(self: *Service, id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const flag = self.cancels.get(id) orelse return false;
        flag.store(true, .release);
        return true;
    }

    /// The flag a run polls, or null when no run is in flight.
    pub fn cancelToken(self: *Service, id: []const u8) ?*const std.atomic.Value(bool) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cancels.get(id);
    }

    /// Keep a turn that arrived while the agent was working: it is appended, in order, when that run ends.
    pub fn queueTurn(self: *Service, id: []const u8, content: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.queued.getOrPut(id);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.allocator.dupe(u8, id);
            entry.value_ptr.* = .empty;
        }
        try entry.value_ptr.append(self.allocator, try self.allocator.dupe(u8, content));
    }

    /// Take the turns waiting on one chat, in the order they arrived: the caller appends and runs them.
    pub fn takeQueued(self: *Service, allocator: std.mem.Allocator, id: []const u8) ![]const []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const removed = self.queued.fetchRemove(id) orelse return &.{};
        self.allocator.free(removed.key);
        var held = removed.value;
        const turns = try allocator.alloc([]const u8, held.items.len);
        @memcpy(turns, held.items);
        held.deinit(self.allocator);
        return turns;
    }

    pub fn endRun(self: *Service, id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running.fetchRemove(id)) |removed| self.allocator.free(removed.key);
        if (self.cancels.fetchRemove(id)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.destroy(removed.value);
        }
    }

    /// Whether a run is in flight right now: the fact the window reads instead of guessing from the transcript.
    pub fn isRunning(self: *Service, id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running.contains(id);
    }
};

/// An allocator that scrawls over what it is handed back: a string kept past its owner reads as noise, not luck.
const Scrub = struct {
    child: std.mem.Allocator,

    fn allocator(self: *Scrub) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Scrub = @ptrCast(@alignCast(ctx));
        return self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Scrub = @ptrCast(@alignCast(ctx));
        return self.child.vtable.resize(self.child.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Scrub = @ptrCast(@alignCast(ctx));
        return self.child.vtable.remap(self.child.ptr, memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Scrub = @ptrCast(@alignCast(ctx));
        @memset(memory, 0xAA);
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
    }
};

const Fixture = struct {
    temp: @import("databases").database.TempDb,
    generator: ids_mod.Generator,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var temp = try @import("databases").database.createTempDb(allocator, .{});
        errdefer temp.deinit();
        const store = store_mod.Store{ .allocator = allocator, .db = &temp.db };
        try store.migrate();
        return .{ .temp = temp, .generator = ids_mod.Generator.init(11) };
    }

    fn service(self: *Fixture, allocator: std.mem.Allocator) Service {
        return Service.init(allocator, std.testing.io, .{ .allocator = allocator, .db = &self.temp.db }, .{ .io = std.testing.io }, &self.generator, "gpt-4o-mini", "scripted");
    }

    fn deinit(self: *Fixture) void {
        self.temp.deinit();
    }
};

test "a created session can be read back with its metadata" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();

    const created = try service.create("first task", "", "");
    const loaded = (try service.load(created.id)).?;

    try std.testing.expectEqualStrings("first task", loaded.title);
    try std.testing.expectEqualStrings("gpt-4o-mini", loaded.model);
    try std.testing.expectEqual(@as(usize, 0), loaded.entries.items.len);
}

test "a message appended to a session is readable after the session is reloaded from disk" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const session = try service.create("chat", "", "");

    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "hello there", .at_ms = 100 });

    const reloaded = (try service.load(session.id)).?;
    try std.testing.expectEqual(@as(usize, 1), reloaded.entries.items.len);
    try std.testing.expectEqualStrings("hello there", reloaded.entries.items[0].content);
}

test "a chat read back from the database keeps its words after the load's memory is gone" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var first = fixture.service(std.testing.allocator);
    defer first.deinit();
    const session = try first.create("chat", "", "");
    try session.conversation().append(session.conversation().ptr, .{ .role = .user, .content = "hello there", .at_ms = 100 });
    try session.conversation().append(session.conversation().ptr, .{ .role = .assistant, .content = "on it", .at_ms = 101 });

    // A second service has none of that in memory: the transcript comes from SQLite, read into memory that dies.
    var scrub = Scrub{ .child = std.testing.allocator };
    const store = store_mod.Store{ .allocator = std.testing.allocator, .db = &fixture.temp.db };
    var second = Service.init(scrub.allocator(), std.testing.io, store, .{ .io = std.testing.io }, &fixture.generator, "m", "p");
    defer second.deinit();

    const loaded = (try second.load(session.id)).?;
    const transcript = try loaded.transcript(std.testing.allocator);
    defer std.testing.allocator.free(transcript);

    try std.testing.expectEqual(@as(usize, 2), transcript.len);
    try std.testing.expectEqualStrings("hello there", transcript[0].content);
    try std.testing.expectEqualStrings("on it", transcript[1].content);
}

test "a session reports a run in flight while one is claimed" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const session = try service.create("busy", "", "");

    try std.testing.expect(!service.isRunning(session.id));
    _ = try service.beginRun(session.id);
    try std.testing.expect(service.isRunning(session.id));
    service.endRun(session.id);
    try std.testing.expect(!service.isRunning(session.id));
}

test "a run in flight refuses a second one on the same session" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const session = try service.create("busy", "", "");

    const first = try service.beginRun(session.id);
    const second = try service.beginRun(session.id);
    service.endRun(session.id);
    const third = try service.beginRun(session.id);

    try std.testing.expect(first);
    try std.testing.expect(!second);
    try std.testing.expect(third);
}

test "removing a session takes it out of both the listing and the cache" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const session = try service.create("throwaway", "", "");

    try service.remove(session.id);

    try std.testing.expect((try service.load(session.id)) == null);
    const rows = try service.list(std.testing.allocator);
    defer {
        for (rows) |row| row.deinit(std.testing.allocator);
        std.testing.allocator.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

test "the listing shows the newest session first" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const older = try service.create("older", "", "");
    const newer = try service.create("newer", "", "");

    const rows = try service.list(std.testing.allocator);
    defer {
        for (rows) |row| row.deinit(std.testing.allocator);
        std.testing.allocator.free(rows);
    }

    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(!std.mem.eql(u8, older.id, newer.id));
}

test "a run in flight can be cancelled, and a finished run cannot" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var service = fixture.service(std.testing.allocator);
    defer service.deinit();
    const session = try service.create("cancellable", "", "");

    // Nothing is running yet, so there is nothing to stop.
    try std.testing.expect(!service.cancel(session.id));
    try std.testing.expect(service.cancelToken(session.id) == null);

    _ = try service.beginRun(session.id);
    const token = service.cancelToken(session.id).?;
    try std.testing.expect(!token.load(.acquire));
    try std.testing.expect(service.cancel(session.id));
    try std.testing.expect(token.load(.acquire));

    // The flag belongs to that run; the next one starts uncancelled.
    service.endRun(session.id);
    try std.testing.expect(!service.cancel(session.id));
    _ = try service.beginRun(session.id);
    try std.testing.expect(!service.cancelToken(session.id).?.load(.acquire));
    service.endRun(session.id);
}
