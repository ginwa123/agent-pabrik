const std = @import("std");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");
const clock_mod = @import("../clock.zig");
const store_mod = @import("../session/store.zig");

/// The largest note one call may store, so a memory stays a note rather than a document.
pub const max_memory_bytes: usize = 64 * 1024;

/// How much of a note a search returns when the caller did not ask for the whole thing.
pub const snippet_bytes: usize = 240;

/// `save_memory`: the note an agent wants to find again in a later session.
pub const SaveMemory = struct {
    store: *store_mod.Store,
    clock: clock_mod.Clock,

    pub const name = "save_memory";
    pub const description = "Save one note you want to recall later: a decision, a convention, a correction, a fact about this project. Notes live in this process's database and are shared by every chat under it. Use `tags` for labels (`||`-separated, e.g. `agent-pabrik||gotcha`) and `load_memory` to search them.";
    pub const parameters =
        \\{"type":"object","properties":{"content":{"type":"string","description":"The note itself, 1 byte to 64 KiB. Write it so a future session with no memory of this conversation can act on it."},"tags":{"type":"string","description":"Optional labels, separated by `||`; a load can filter on them."}},"required":["content"]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool(self: *const SaveMemory) tool.Tool {
        return .{ .ptr = @constCast(self), .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *const SaveMemory = @ptrCast(@alignCast(ptr));
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const content = json.fieldText(document, "content");
        if (content.len == 0) return tool.fail(ctx.allocator, "\"content\" is required: write the note to keep", .{});
        if (content.len > max_memory_bytes) return tool.fail(ctx.allocator, "that note is {d} bytes; keep it under {d}", .{ content.len, max_memory_bytes });
        const tags = std.mem.trim(u8, json.fieldText(document, "tags"), " \t\r\n");

        const id = self.store.saveMemory(content, tags, self.clock.nowMs()) catch
            return tool.fail(ctx.allocator, "the note could not be written to the database", .{});

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        try out.writer.print("{{\"id\":{d},\"bytes\":{d},\"tags\":", .{ id, content.len });
        try std.json.Stringify.value(tags, .{}, &out.writer);
        try out.writer.writeAll("}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `load_memory`: the search over those notes — by id, by words, or by tag.
pub const LoadMemory = struct {
    store: *store_mod.Store,

    pub const name = "load_memory";
    pub const description = "Search the notes save_memory stored. Every word in `query` must appear in a note; `tags` narrows by label; `id` fetches one note exactly. Newest first, 10 by default (at most 50), with `total_count` so a cut page is visible. Set `with_content` to false for a short snippet per note.";
    pub const parameters =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Words to look for; every word must appear in the note or its tags."},"tags":{"type":"string","description":"Labels a note must carry, separated by `||`, `,` or spaces."},"id":{"type":"integer","description":"Fetch exactly this note id, from save_memory or a previous load."},"limit":{"type":"integer","description":"Notes to return, 1 to 50; 10 by default."},"offset":{"type":"integer","description":"Skip this many matches, for paging."},"with_content":{"type":"boolean","description":"Return each note's whole body; false returns a snippet. True by default."}},"required":[]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool(self: *const LoadMemory) tool.Tool {
        return .{ .ptr = @constCast(self), .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *const LoadMemory = @ptrCast(@alignCast(ptr));
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const id = json.fieldUsize(document, "id", 0);
        const query: store_mod.MemoryQuery = .{
            .id = if (id > 0) @intCast(id) else null,
            .text = json.fieldText(document, "query"),
            .tags = json.fieldText(document, "tags"),
            .limit = @max(1, @min(json.fieldUsize(document, "limit", 10), store_mod.memory_limit_ceiling)),
            .offset = json.fieldUsize(document, "offset", 0),
        };
        const whole = json.fieldBool(document, "with_content", true);

        const found = self.store.memories(ctx.allocator, query) catch
            return tool.fail(ctx.allocator, "the notes could not be read from the database", .{});
        const total = self.store.memoryCount(query) catch found.len;

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"memories\":[");
        for (found, 0..) |memory, index| {
            if (index > 0) try writer.writeAll(",");
            try writer.print("{{\"id\":{d},\"created_at\":{d},\"tags\":", .{ memory.id, memory.created_at });
            try std.json.Stringify.value(memory.tags, .{}, writer);
            try writer.writeAll(if (whole) ",\"content\":" else ",\"snippet\":");
            if (whole) {
                try std.json.Stringify.value(memory.content, .{}, writer);
            } else {
                try std.json.Stringify.value(snippetOf(ctx.allocator, memory.content), .{}, writer);
            }
            try writer.writeAll("}");
        }
        try writer.print("],\"returned\":{d},\"total_count\":{d},\"offset\":{d}}}", .{ found.len, total, query.offset });
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// The first `snippet_bytes` of a note, cut on a character boundary and marked when there is more.
fn snippetOf(allocator: std.mem.Allocator, content: []const u8) []const u8 {
    if (content.len <= snippet_bytes) return content;
    var end = snippet_bytes;
    while (end > 0 and !std.unicode.utf8ValidateSlice(content[0..end])) end -= 1;
    return std.fmt.allocPrint(allocator, "{s}…", .{content[0..end]}) catch content[0..end];
}

const testing = std.testing;

/// A store on its own, heap-allocated so its `*database.Db` never points at a struct that moved.
const Workspace = struct {
    fixture: store_mod.Fixture,
    store: store_mod.Store,

    fn init(allocator: std.mem.Allocator) !*Workspace {
        const self = try allocator.create(Workspace);
        errdefer allocator.destroy(self);
        self.fixture = try store_mod.Fixture.init(allocator);
        errdefer self.fixture.deinit();
        self.store = self.fixture.store(allocator);
        try self.store.migrate();
        return self;
    }

    fn deinit(self: *Workspace) void {
        self.fixture.deinit();
    }

    fn context(_: *Workspace, allocator: std.mem.Allocator, arguments: []const u8) tool.Context {
        return .{ .allocator = allocator, .io = testing.io, .call = .{ .name = "test", .arguments = arguments } };
    }

    fn save(self: *Workspace) SaveMemory {
        return .{ .store = &self.store, .clock = .{ .io = testing.io } };
    }

    fn load(self: *Workspace) LoadMemory {
        return .{ .store = &self.store };
    }
};

test "save_memory keeps a note and load_memory finds it by a word from it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    const saved = try workspace.save().asTool().run(workspace.context(
        allocator,
        "{\"content\":\"the vendor answers 400 on a replayed reasoning_content\",\"tags\":\"agent-pabrik||gotcha\"}",
    ));
    try testing.expect(saved.ok);
    try testing.expect(std.mem.indexOf(u8, saved.output, "\"id\":1") != null);

    const found = try workspace.load().asTool().run(workspace.context(allocator, "{\"query\":\"replayed\"}"));
    try testing.expect(found.ok);
    const memories = (try json.parse(std.json.Value, allocator, found.output)).object.get("memories").?.array.items;
    try testing.expectEqual(@as(usize, 1), memories.len);
    try testing.expect(std.mem.indexOf(u8, memories[0].object.get("content").?.string, "replayed reasoning_content") != null);
    try testing.expectEqualStrings("agent-pabrik||gotcha", memories[0].object.get("tags").?.string);

    // A word no note carries finds nothing, instead of everything.
    const empty = try workspace.load().asTool().run(workspace.context(allocator, "{\"query\":\"kubernetes\"}"));
    try testing.expect(std.mem.indexOf(u8, empty.output, "\"returned\":0") != null);
}

test "an empty note is refused and nothing is stored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    const refused = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"\"}"));
    try testing.expect(!refused.ok);
    try testing.expect(std.mem.indexOf(u8, refused.output, "content") != null);

    const all = try workspace.load().asTool().run(workspace.context(allocator, "{}"));
    try testing.expect(std.mem.indexOf(u8, all.output, "\"returned\":0") != null);
    try testing.expectEqual(@as(usize, 0), try workspace.store.memoryCount(.{}));
}

test "tags narrow a load, and the limit and offset page through what is left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    _ = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"first note about the ui\",\"tags\":\"ui\"}"));
    _ = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"second note about the ui\",\"tags\":\"ui\"}"));
    _ = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"a note about the database\",\"tags\":\"store\"}"));

    const tagged = try workspace.load().asTool().run(workspace.context(allocator, "{\"tags\":\"ui\"}"));
    try testing.expect(std.mem.indexOf(u8, tagged.output, "\"total_count\":2") != null);

    const page = try workspace.load().asTool().run(workspace.context(allocator, "{\"limit\":2}"));
    const root = (try json.parse(std.json.Value, allocator, page.output)).object;
    try testing.expectEqual(@as(usize, 2), root.get("memories").?.array.items.len);
    try testing.expectEqual(@as(i64, 3), root.get("total_count").?.integer);
    // Newest first: the third note is at the top of the page.
    try testing.expect(std.mem.indexOf(u8, root.get("memories").?.array.items[0].object.get("content").?.string, "database") != null);

    const rest = try workspace.load().asTool().run(workspace.context(allocator, "{\"limit\":2,\"offset\":2}"));
    try testing.expect(std.mem.indexOf(u8, rest.output, "\"returned\":1") != null);
}

test "load_memory by id returns exactly that note, and a snippet when the whole body is not asked for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    _ = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"the first note\"}"));
    _ = try workspace.save().asTool().run(workspace.context(allocator, "{\"content\":\"the second note\"}"));

    const one = try workspace.load().asTool().run(workspace.context(allocator, "{\"id\":1}"));
    const rows = (try json.parse(std.json.Value, allocator, one.output)).object.get("memories").?.array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("the first note", rows[0].object.get("content").?.string);

    // A long note answers with its opening and a marker, not the whole body.
    const long = try std.fmt.allocPrint(allocator, "{s}", .{"x" ** 600});
    _ = try workspace.save().asTool().run(workspace.context(allocator, try std.fmt.allocPrint(allocator, "{{\"content\":{s}}}", .{try json.stringify(allocator, long)})));
    const snippet = try workspace.load().asTool().run(workspace.context(allocator, "{\"id\":3,\"with_content\":false}"));
    const kept = (try json.parse(std.json.Value, allocator, snippet.output)).object.get("memories").?.array.items[0].object;
    try testing.expect(kept.get("content") == null);
    const short = kept.get("snippet").?.string;
    try testing.expect(short.len < long.len);
    try testing.expect(std.mem.endsWith(u8, short, "…"));
}
