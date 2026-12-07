const std = @import("std");
const tool = @import("../agent/tool.zig");
const mcp_client = @import("../mcp/client.zig");

/// One MCP tool as a tool this process can run: the catalog's name, the server's own schema, and a call through it.
pub const McpTool = struct {
    client: *mcp_client.Client,
    /// The tool's name as its server knows it, which is what `tools/call` expects.
    remote: []const u8,
    definition: tool.Definition,

    pub fn asTool(self: *McpTool) tool.Tool {
        return .{ .ptr = self, .definition = self.definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *McpTool = @ptrCast(@alignCast(ptr));
        const outcome = self.client.call(ctx.allocator, self.remote, ctx.call.arguments) catch |err| {
            const said = try std.fmt.allocPrint(ctx.allocator, "the {s} tool could not be called: {s}", .{ self.definition.name, @errorName(err) });
            return .{ .ok = false, .output = said };
        };
        return .{ .ok = outcome.ok, .output = outcome.output };
    }
};

/// The catalog name of a server's tool: `mcp_<server>_<tool>`, the shape the toolbox and its clients already know.
pub fn nameFor(allocator: std.mem.Allocator, server: []const u8, tool_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "mcp_{s}_{s}", .{ server, tool_name });
}

test "a catalog tool forwards the call to its server and keeps its own name in the report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var scripted = mcp_client.Scripted.init(allocator, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"serverInfo\":{\"name\":\"fake\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo.\",\"inputSchema\":{\"type\":\"object\"}}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"echoed\"}],\"isError\":false}}",
    });
    const link = try mcp_client.Client.connect(allocator, std.testing.io, "fake", scripted.transport());
    defer link.close();

    const name = try nameFor(allocator, "fake", "echo");
    var entry: McpTool = .{
        .client = link,
        .remote = link.tools[0].name,
        .definition = .{ .name = name, .description = "Echo.", .parameters = link.tools[0].schema },
    };

    const outcome = try entry.asTool().run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .call = .{ .name = name, .arguments = "{\"words\":\"hi\"}" },
    });

    try std.testing.expectEqualStrings("mcp_fake_echo", name);
    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("echoed", outcome.output);
}
