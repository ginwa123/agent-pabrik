const std = @import("std");
const tool = @import("../agent/tool.zig");
const catalog_mod = @import("../agent/catalog.zig");
const json = @import("../json.zig");

const catalog = catalog_mod.Catalog;

pub const search_name = "search_tool";
pub const view_name = "view_tool";
pub const call_name = "call_tool";

pub const search_description = "Search the tool catalog by name or description. These tools are not in your tool list: find one here, view its schema, then run it with call_tool.";
pub const view_description = "Show one catalog tool's description and full parameter schema, so call_tool can be given the right arguments.";
pub const call_description = "Run a catalog tool by name, with a JSON object of its arguments. The result is the tool's own output.";

pub const search_parameters =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Words matched against tool names and descriptions, case-insensitively: every word must appear; empty lists everything."},"server":{"type":"string","description":"Only tools from this MCP server."},"limit":{"type":"integer","description":"How many matches to return; 20 by default, 40 at most."}},"required":[]}
;

pub const view_parameters =
    \\{"type":"object","properties":{"name":{"type":"string","description":"The exact tool name from search_tool."}},"required":["name"]}
;

pub const call_parameters =
    \\{"type":"object","properties":{"name":{"type":"string","description":"The exact tool name from search_tool."},"arguments":{"type":"object","description":"The tool's arguments, as its own schema describes them."}},"required":["name"]}
;

/// The three definitions, so a listing (the CLI, `/api/tools`) can name them without building the tools.
pub const search_definition = tool.Definition{ .name = search_name, .description = search_description, .parameters = search_parameters };
pub const view_definition = tool.Definition{ .name = view_name, .description = view_description, .parameters = view_parameters };
pub const call_definition = tool.Definition{ .name = call_name, .description = call_description, .parameters = call_parameters };

/// `search_tool`: what could be done that is not already in the tool list.
pub const Search = struct {
    catalog: *const catalog,

    pub fn asTool(self: *Search) tool.Tool {
        return .{ .ptr = self, .definition = search_definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *Search = @ptrCast(@alignCast(ptr));
        const arguments = json.parse(Args, ctx.allocator, ctx.call.arguments) catch Args{};
        const matches = self.catalog.search(ctx.allocator, arguments.query orelse "", arguments.server orelse "", arguments.limit orelse 0) catch
            return .{ .ok = false, .output = "the catalog could not be searched" };

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.print("{{\"count\":{d},\"total\":{d},\"tools\":[", .{ matches.len, self.catalog.entries.len });
        for (matches, 0..) |entry, index| {
            if (index > 0) try writer.writeAll(",");
            try writer.writeAll("{\"name\":");
            try std.json.Stringify.value(entry.name(), .{}, writer);
            try writer.writeAll(",\"server\":");
            try std.json.Stringify.value(entry.server, .{}, writer);
            try writer.writeAll(",\"description\":");
            try std.json.Stringify.value(entry.description(), .{}, writer);
            try writer.writeAll("}");
        }
        try writer.writeAll("],\"hint\":");
        try std.json.Stringify.value("Call view_tool with a name to see its schema, then call_tool to run it. Tools you already have are not listed here.", .{}, writer);
        try writer.writeAll("}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `view_tool`: one entry's full description and schema, so the next call can be composed correctly.
pub const View = struct {
    catalog: *const catalog,

    pub fn asTool(self: *View) tool.Tool {
        return .{ .ptr = self, .definition = view_definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *View = @ptrCast(@alignCast(ptr));
        const arguments = json.parse(Args, ctx.allocator, ctx.call.arguments) catch Args{};
        const name = std.mem.trim(u8, arguments.query orelse arguments.name orelse "", " \t\r\n");
        const entry = self.catalog.find(name) orelse return notFound(self.catalog, ctx, name);

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(entry.name(), .{}, writer);
        try writer.writeAll(",\"server\":");
        try std.json.Stringify.value(entry.server, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(entry.description(), .{}, writer);
        try writer.writeAll(",\"parameters\":");
        try writer.writeAll(entry.tool.definition.parameters);
        try writer.writeAll("}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `call_tool`: run one entry with the arguments the model composed, and hand back exactly what it said.
pub const Call = struct {
    catalog: *const catalog,

    pub fn asTool(self: *Call) tool.Tool {
        return .{ .ptr = self, .definition = call_definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *Call = @ptrCast(@alignCast(ptr));
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return .{ .ok = false, .output = "the arguments are not valid JSON" };
        const name = std.mem.trim(u8, json.fieldText(document, "name"), " \t\r\n");
        const entry = self.catalog.find(name) orelse return notFound(self.catalog, ctx, name);
        const arguments = try renderArguments(ctx.allocator, document);

        const outcome = entry.tool.run(.{
            .allocator = ctx.allocator,
            .io = ctx.io,
            .cwd = ctx.cwd,
            .call = .{ .id = ctx.call.id, .name = entry.name(), .arguments = arguments },
        }) catch |err| {
            const said = try std.fmt.allocPrint(ctx.allocator, "the {s} tool failed: {s}", .{ entry.name(), @errorName(err) });
            return .{ .ok = false, .output = said };
        };
        return outcome;
    }
};

const Args = struct {
    query: ?[]const u8 = null,
    /// `view_tool` names its entry with `name`; the same field carries a query for `search_tool`.
    name: ?[]const u8 = null,
    server: ?[]const u8 = null,
    limit: ?usize = null,
};

/// The `arguments` field as the JSON text a tool expects: an object is re-rendered, a string is passed through.
fn renderArguments(allocator: std.mem.Allocator, document: std.json.Value) ![]const u8 {
    const object = switch (document) {
        .object => |map| map,
        else => return try allocator.dupe(u8, "{}"),
    };
    const value = object.get("arguments") orelse return try allocator.dupe(u8, "{}");
    return switch (value) {
        .string => |text| try allocator.dupe(u8, text),
        .null => try allocator.dupe(u8, "{}"),
        else => try json.stringify(allocator, value),
    };
}

fn notFound(catalog_value: *const catalog, ctx: tool.Context, name: []const u8) tool.Outcome {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    const writer = &out.writer;
    writer.print("there is no catalog tool named \"{s}\"", .{name}) catch return .{ .ok = false, .output = "there is no such tool" };
    if (catalog_value.suggest(ctx.allocator, name, 3)) |hits| {
        if (hits.len > 0) {
            writer.writeAll("; did you mean ") catch {};
            for (hits, 0..) |hit, index| {
                if (index > 0) writer.writeAll(", ") catch {};
                writer.writeAll(hit) catch {};
            }
            writer.writeAll("?") catch {};
        }
    } else |_| {}
    writer.writeAll(". Call search_tool to list what the catalog holds.") catch {};
    const rendered = out.toOwnedSlice() catch return .{ .ok = false, .output = "there is no such tool" };
    return .{ .ok = false, .output = rendered };
}

const TestEntry = struct {
    name: []const u8,
    description: []const u8,
    output: []const u8,

    fn asTool(self: *@This()) tool.Tool {
        return .{ .ptr = self, .definition = .{ .name = self.name, .description = self.description, .parameters = "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}" }, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *TestEntry = @ptrCast(@alignCast(ptr));
        // The echo proves the arguments reached the tool in the shape call_tool rendered them.
        const said = try std.fmt.allocPrint(ctx.allocator, "{s} {s}", .{ self.output, ctx.call.arguments });
        return .{ .ok = true, .output = said };
    }
};

test "search lists what the catalog holds and view hands back the schema a call needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var reader: TestEntry = .{ .name = "mcp_fs_read", .description = "Read a file.", .output = "read" };
    var writer: TestEntry = .{ .name = "mcp_fs_write", .description = "Write a file.", .output = "wrote" };
    const entries = [_]catalog_mod.Entry{
        .{ .tool = reader.asTool(), .server = "fs" },
        .{ .tool = writer.asTool(), .server = "fs" },
    };
    const known: catalog = .{ .entries = &entries };
    var search: Search = .{ .catalog = &known };
    var view: View = .{ .catalog = &known };

    const listed = try search.asTool().run(.{ .allocator = allocator, .io = std.testing.io, .call = .{ .name = search_name, .arguments = "{\"query\":\"read\"}" } });
    const listed_document = try std.json.parseFromSliceLeaky(std.json.Value, allocator, listed.output, .{ .allocate = .alloc_always });
    try std.testing.expectEqual(@as(i64, 1), listed_document.object.get("count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), listed_document.object.get("total").?.integer);
    try std.testing.expectEqualStrings("mcp_fs_read", listed_document.object.get("tools").?.array.items[0].object.get("name").?.string);

    const shown = try view.asTool().run(.{ .allocator = allocator, .io = std.testing.io, .call = .{ .name = view_name, .arguments = "{\"name\":\"mcp_fs_write\"}" } });
    const shown_document = try std.json.parseFromSliceLeaky(std.json.Value, allocator, shown.output, .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("Write a file.", shown_document.object.get("description").?.string);
    try std.testing.expectEqualStrings("object", shown_document.object.get("parameters").?.object.get("type").?.string);
}

test "call runs the named tool with the arguments object the model composed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var reader: TestEntry = .{ .name = "mcp_fs_read", .description = "Read a file.", .output = "read" };
    const entries = [_]catalog_mod.Entry{.{ .tool = reader.asTool(), .server = "fs" }};
    const known: catalog = .{ .entries = &entries };
    var call: Call = .{ .catalog = &known };

    const outcome = try call.asTool().run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .call = .{ .name = call_name, .arguments = "{\"name\":\"mcp_fs_read\",\"arguments\":{\"q\":\"/tmp\"}}" },
    });

    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("read {\"q\":\"/tmp\"}", outcome.output);
}

test "an unknown name comes back as a failure that names the near miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var reader: TestEntry = .{ .name = "mcp_fs_read_file", .description = "Read a file.", .output = "read" };
    const entries = [_]catalog_mod.Entry{.{ .tool = reader.asTool(), .server = "fs" }};
    const known: catalog = .{ .entries = &entries };
    var call: Call = .{ .catalog = &known };

    const outcome = try call.asTool().run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .call = .{ .name = call_name, .arguments = "{\"name\":\"mcp_fs_read\"}" },
    });

    try std.testing.expect(!outcome.ok);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "mcp_fs_read_file") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "search_tool") != null);
}
