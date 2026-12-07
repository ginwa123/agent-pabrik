const std = @import("std");

/// One tool's signature, in the two shapes a caller needs: an id for the model, a JSON Schema for its arguments.
pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
};

pub const Call = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "{}",
};

pub const Outcome = struct {
    ok: bool,
    output: []const u8,
};

/// A refused outcome carrying a formatted sentence, so a tool's refusal is something the model can act on.
pub fn fail(allocator: std.mem.Allocator, comptime format: []const u8, args: anytype) Outcome {
    const text = std.fmt.allocPrint(allocator, format, args) catch return .{ .ok = false, .output = "the tool ran out of memory" };
    return .{ .ok = false, .output = text };
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    call: Call,
    /// The session's working directory: what a tool that runs somewhere starts from.
    cwd: []const u8 = "",
    /// The chat this call belongs to, for a tool whose subject is the session rather than the disk.
    session_id: []const u8 = "",
};

pub const Tool = struct {
    ptr: *anyopaque,
    definition: Definition,
    invoke: *const fn (ptr: *anyopaque, ctx: Context) anyerror!Outcome,

    pub fn run(self: Tool, ctx: Context) !Outcome {
        return self.invoke(self.ptr, ctx);
    }
};

/// The tools an agent run may reach. A name that is not in it comes back as a failed outcome, never as a crash.
pub const Registry = struct {
    tools: []const Tool,

    pub fn find(self: Registry, name: []const u8) ?Tool {
        for (self.tools) |entry| {
            if (std.mem.eql(u8, entry.definition.name, name)) return entry;
        }
        return null;
    }

    pub fn definitions(self: Registry, allocator: std.mem.Allocator) ![]Definition {
        const list = try allocator.alloc(Definition, self.tools.len);
        for (self.tools, 0..) |entry, index| list[index] = entry.definition;
        return list;
    }

    pub fn execute(self: Registry, ctx: Context) Outcome {
        const found = self.find(ctx.call.name) orelse {
            return .{ .ok = false, .output = unknownMessage(self, ctx.allocator, ctx.call.name) };
        };
        return found.run(ctx) catch |err| {
            const message = std.fmt.allocPrint(ctx.allocator, "the {s} tool failed: {s}", .{ ctx.call.name, @errorName(err) }) catch "the tool failed";
            return .{ .ok = false, .output = message };
        };
    }

    fn unknownMessage(self: Registry, allocator: std.mem.Allocator, name: []const u8) []const u8 {
        return self.renderUnknown(allocator, name) catch "there is no such tool";
    }

    fn renderUnknown(self: Registry, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.print("there is no tool named \"{s}\"; the available ones are ", .{name});
        if (self.tools.len == 0) {
            try out.writer.writeAll("none");
        } else {
            for (self.tools, 0..) |entry, index| {
                if (index > 0) try out.writer.writeAll(", ");
                try out.writer.writeAll(entry.definition.name);
            }
        }
        return out.toOwnedSlice();
    }
};

const echo_tool = struct {
    fn invoke(_: *anyopaque, ctx: Context) anyerror!Outcome {
        return .{ .ok = true, .output = ctx.call.arguments };
    }
};

fn echoTool() Tool {
    return .{
        .ptr = undefined,
        .definition = .{ .name = "echo", .description = "returns its arguments", .parameters = "{}" },
        .invoke = echo_tool.invoke,
    };
}

test "a registered tool runs and reports what it produced" {
    const registry: Registry = .{ .tools = &.{echoTool()} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const outcome = registry.execute(.{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .call = .{ .name = "echo", .arguments = "{\"a\":1}" },
    });

    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("{\"a\":1}", outcome.output);
}

test "an unknown tool name fails with a message that lists what does exist" {
    const registry: Registry = .{ .tools = &.{echoTool()} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const outcome = registry.execute(.{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .call = .{ .name = "rm_rf", .arguments = "{}" },
    });

    try std.testing.expect(!outcome.ok);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "rm_rf") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "echo") != null);
}

test "the definitions handed to a model come back in registration order" {
    const registry: Registry = .{ .tools = &.{echoTool()} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const definitions = try registry.definitions(arena.allocator());

    try std.testing.expectEqual(@as(usize, 1), definitions.len);
    try std.testing.expectEqualStrings("echo", definitions[0].name);
}
