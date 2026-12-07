const std = @import("std");
const tool = @import("tool.zig");

/// The most matches one search hands back, so a big catalog cannot flood the model's context in one call.
pub const max_results: usize = 40;
pub const default_limit: usize = 20;

/// One tool this process can reach beyond the ones already in the model's tool list, and where it came from.
pub const Entry = struct {
    tool: tool.Tool,
    /// The MCP server that offered it; empty for a built-in.
    server: []const u8 = "",

    pub fn name(self: Entry) []const u8 {
        return self.tool.definition.name;
    }

    pub fn description(self: Entry) []const u8 {
        return self.tool.definition.description;
    }
};

/// Everything the agent may discover: the tools that are not in the prompt, so the prompt stays small.
pub const Catalog = struct {
    entries: []const Entry = &.{},

    pub fn isEmpty(self: Catalog) bool {
        return self.entries.len == 0;
    }

    pub fn find(self: Catalog, name: []const u8) ?Entry {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name(), name)) return entry;
        }
        return null;
    }

    /// Names close to one that was not found: same letters once `_`/`-` are folded, or one contains the other.
    pub fn suggest(self: Catalog, allocator: std.mem.Allocator, name: []const u8, max: usize) ![]const []const u8 {
        var hits: std.ArrayList([]const u8) = .empty;
        const needle = try fold(allocator, name);
        if (needle.len >= 3) {
            for (self.entries) |entry| {
                if (hits.items.len >= max) break;
                const candidate = try fold(allocator, entry.name());
                if (std.mem.indexOf(u8, candidate, needle) == null and std.mem.indexOf(u8, needle, candidate) == null) continue;
                try hits.append(allocator, entry.name());
            }
        }
        return hits.toOwnedSlice(allocator);
    }

    /// A case-insensitive match over name and description: every word of the query must appear in one of them.
    pub fn search(self: Catalog, allocator: std.mem.Allocator, query: []const u8, server: []const u8, limit: usize) ![]Entry {
        const needle = std.mem.trim(u8, query, " \t\r\n");
        const wanted = @min(if (limit == 0) default_limit else limit, max_results);
        var found: std.ArrayList(Entry) = .empty;
        for (self.entries) |entry| {
            if (found.items.len >= wanted) break;
            if (server.len > 0 and !std.mem.eql(u8, entry.server, server)) continue;
            if (!matches(entry, needle)) continue;
            try found.append(allocator, entry);
        }
        return found.toOwnedSlice(allocator);
    }
};

fn fold(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, name.len);
    var written: usize = 0;
    for (name) |character| {
        if (character == '_' or character == '-') continue;
        out[written] = std.ascii.toLower(character);
        written += 1;
    }
    return out[0..written];
}

/// Whether every word of a query appears in the entry's name or its description; an empty query matches anything.
fn matches(entry: Entry, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (words.next()) |word| {
        if (!containsIgnoreCase(entry.name(), word) and !containsIgnoreCase(entry.description(), word)) return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var at: usize = 0;
    while (at + needle.len <= haystack.len) : (at += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[at .. at + needle.len], needle)) return true;
    }
    return false;
}

fn fakeTool(name: []const u8, description: []const u8) tool.Tool {
    return .{
        .ptr = undefined,
        .definition = .{ .name = name, .description = description, .parameters = "{\"type\":\"object\"}" },
        .invoke = fakeInvoke,
    };
}

fn fakeInvoke(_: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
    return .{ .ok = true, .output = ctx.call.arguments };
}

test "a search matches a name or a description, in any case, and can be narrowed to one server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const catalog: Catalog = .{ .entries = &.{
        .{ .tool = fakeTool("mcp_files_read_file", "Read a file from disk."), .server = "files" },
        .{ .tool = fakeTool("mcp_files_write_file", "Write a file to disk."), .server = "files" },
        .{ .tool = fakeTool("mcp_web_search", "Search the web for pages."), .server = "web" },
    } };

    // One call finds a capability under several spellings, because both fields are searched.
    try std.testing.expectEqual(@as(usize, 2), (try catalog.search(allocator, "FILE", "", 0)).len);
    try std.testing.expectEqual(@as(usize, 1), (try catalog.search(allocator, "web", "", 0)).len);
    // The server filter narrows a query that would otherwise span two of them.
    const only_web = try catalog.search(allocator, "search", "web", 0);
    try std.testing.expectEqual(@as(usize, 1), only_web.len);
    try std.testing.expectEqualStrings("mcp_web_search", only_web[0].name());
    // No query lists the catalog, and the limit is honoured.
    try std.testing.expectEqual(@as(usize, 3), (try catalog.search(allocator, "", "", 0)).len);
    try std.testing.expectEqual(@as(usize, 1), (try catalog.search(allocator, "", "", 1)).len);
    // A miss is an empty list, never an error.
    try std.testing.expectEqual(@as(usize, 0), (try catalog.search(allocator, "zzz", "", 0)).len);
}

test "a mistyped name is recovered by folding the separators and the case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const catalog: Catalog = .{ .entries = &.{
        .{ .tool = fakeTool("mcp_ctx_query-docs", "Query documentation."), .server = "ctx" },
        .{ .tool = fakeTool("mcp_files_read_file", "Read a file."), .server = "files" },
    } };

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const hits = try catalog.suggest(scratch.allocator(), "mcp_ctx_query_docs", 3);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("mcp_ctx_query-docs", hits[0]);
    try std.testing.expectEqual(@as(usize, 0), (try catalog.suggest(scratch.allocator(), "zzzzzz", 3)).len);
    _ = allocator;
}

test "an empty catalog finds nothing and lists nothing" {
    const catalog: Catalog = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expect(catalog.isEmpty());
    try std.testing.expect(catalog.find("anything") == null);
    try std.testing.expectEqual(@as(usize, 0), (try catalog.search(arena.allocator(), "", "", 0)).len);
}

test "a multi-word query asks for every word, so a phrasing the model uses really matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const catalog: Catalog = .{ .entries = &.{
        .{ .tool = fakeTool("mcp_files_list_directory", "List the contents of a directory."), .server = "files" },
        .{ .tool = fakeTool("mcp_files_read_file", "Read a file from disk."), .server = "files" },
    } };

    // The words need not be adjacent, or in the same field: a model's phrasing still lands.
    try std.testing.expectEqual(@as(usize, 1), (try catalog.search(allocator, "list directory", "", 0)).len);
    try std.testing.expectEqualStrings("mcp_files_list_directory", (try catalog.search(allocator, "list directory", "", 0))[0].name());
    // One word that is absent excludes the entry, so a two-concept query is not a loose OR.
    try std.testing.expectEqual(@as(usize, 0), (try catalog.search(allocator, "directory disk", "", 0)).len);
}
