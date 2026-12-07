const std = @import("std");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");
const jobs_mod = @import("jobs.zig");

pub const name = "process";

pub const description = "Read or stop the background jobs this agent started with command mode=background: op=list shows them, op=output returns the tail of one job's log, op=stop kills one.";

pub const parameters =
    \\{"type":"object","properties":{"op":{"type":"string","enum":["list","output","stop"],"description":"What to do: list every job, read one job's output, or stop one."},"id":{"type":"string","description":"The job id from a background command or from op=list, for output and stop."},"max_output":{"type":"integer","description":"Bytes of the log tail to return for op=output, 1024 to 65536; 8192 by default."}},"required":["op"]}
;

pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

pub const max_output_ceiling: usize = 64 * 1024;
pub const default_output: usize = 8 * 1024;

/// The `process` tool: the control surface a background command needs, and nothing more.
pub const Tool = struct {
    jobs: *jobs_mod.Jobs,

    pub fn asTool(self: *Tool) tool.Tool {
        return .{ .ptr = self, .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *Tool = @ptrCast(@alignCast(ptr));
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return .{ .ok = false, .output = "the arguments are not valid JSON" };
        const op = std.mem.trim(u8, json.fieldText(document, "op"), " \t\r\n");
        const id = std.mem.trim(u8, json.fieldText(document, "id"), " \t\r\n");

        if (std.mem.eql(u8, op, "list")) return self.list(ctx);
        if (std.mem.eql(u8, op, "output")) return self.output(ctx, id, limitOf(document));
        if (std.mem.eql(u8, op, "stop")) return self.stop(ctx, id);
        return .{ .ok = false, .output = "\"op\" is \"list\", \"output\" or \"stop\"" };
    }

    fn list(self: *Tool, ctx: tool.Context) !tool.Outcome {
        const listed = try self.jobs.list(ctx.allocator);
        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"jobs\":[");
        for (listed, 0..) |info, index| {
            if (index > 0) try writer.writeAll(",");
            try writeJob(writer, info);
        }
        try writer.writeAll("],\"hint\":");
        try std.json.Stringify.value(if (listed.len == 0) "no background job is running; start one with command mode=background" else "op=output reads a job's log, op=stop ends it", .{}, writer);
        try writer.writeAll("}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }

    fn output(self: *Tool, ctx: tool.Context, id: []const u8, limit: usize) !tool.Outcome {
        if (id.len == 0) return .{ .ok = false, .output = "op=output needs the \"id\" of a job" };
        const job = self.jobs.find(id) orelse return .{ .ok = false, .output = "there is no job with that id; op=list shows the ones that exist" };
        const tail = self.jobs.output(ctx.allocator, id, limit) catch return .{ .ok = false, .output = "that job's log could not be read" };
        const info = infoOf(job);

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"job\":");
        try writeJob(writer, info);
        try writer.print(",\"log_bytes\":{d},\"returned_bytes\":{d},\"output\":", .{ info.log_bytes, tail.len });
        try std.json.Stringify.value(tail, .{}, writer);
        try writer.writeAll("}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }

    fn stop(self: *Tool, ctx: tool.Context, id: []const u8) !tool.Outcome {
        if (id.len == 0) return .{ .ok = false, .output = "op=stop needs the \"id\" of a job" };
        const stopped = self.jobs.stop(id);
        const job = self.jobs.find(id) orelse return .{ .ok = false, .output = "there is no job with that id; op=list shows the ones that exist" };

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"job\":");
        try writeJob(writer, infoOf(job));
        try writer.print(",\"stopped\":{s}}}", .{if (stopped) "true" else "false"});
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// The clamped `max_output` a read asked for.
fn limitOf(document: std.json.Value) usize {
    const object = switch (document) {
        .object => |map| map,
        else => return default_output,
    };
    const value = object.get("max_output") orelse return default_output;
    return switch (value) {
        .integer => |number| if (number <= 0) default_output else @intCast(@min(@as(u64, @intCast(number)), max_output_ceiling)),
        else => default_output,
    };
}

fn infoOf(job: *jobs_mod.Job) jobs_mod.Info {
    return .{
        .id = job.id,
        .command = job.command,
        .pid = job.pid,
        .running = !job.done.load(.acquire),
        .exit_code = if (job.done.load(.acquire)) job.exit_code else null,
        .signalled = job.signalled,
        .log_path = job.log_path,
        .log_bytes = 0,
        .started_ms = job.started_ms,
    };
}

fn writeJob(writer: *std.Io.Writer, info: jobs_mod.Info) !void {
    try writer.writeAll("{\"id\":");
    try std.json.Stringify.value(info.id, .{}, writer);
    try writer.writeAll(",\"command\":");
    try std.json.Stringify.value(info.command, .{}, writer);
    try writer.print(",\"pid\":{d},\"running\":{s},\"exit_code\":", .{ info.pid, if (info.running) "true" else "false" });
    if (info.exit_code) |code| try writer.print("{d}", .{code}) else try writer.writeAll("null");
    try writer.print(",\"signalled\":{s},\"log_path\":", .{if (info.signalled) "true" else "false"});
    try std.json.Stringify.value(info.log_path, .{}, writer);
    try writer.print(",\"started_ms\":{d}", .{info.started_ms});
    try writer.writeAll("}");
}

const testing = std.testing;

test "the process tool lists a job, reads its log tail, and stops it" {
    if (@import("builtin").os.tag == .windows) return testing.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    var jobs = try jobs_mod.Jobs.init(allocator, testing.io, dir);
    defer jobs.deinit();
    const job = try jobs.start("echo ready-for-the-tool; sleep 30", "", &.{});
    var process: Tool = .{ .jobs = &jobs };
    var tool_context: tool.Context = .{ .allocator = allocator, .io = testing.io, .call = .{ .name = name } };

    // Wait until the job's first line is in its log, so the read has something to find.
    var spent: usize = 0;
    while (spent < 200) : (spent += 1) {
        const tail = try jobs.output(allocator, job.id, 4096);
        if (std.mem.indexOf(u8, tail, "ready-for-the-tool") != null) break;
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }

    tool_context.call.arguments = "{\"op\":\"list\"}";
    const listed = try process.asTool().run(tool_context);
    try testing.expect(listed.ok);
    try testing.expect(std.mem.indexOf(u8, listed.output, job.id) != null);
    try testing.expect(std.mem.indexOf(u8, listed.output, "\"running\":true") != null);

    tool_context.call.arguments = try std.fmt.allocPrint(allocator, "{{\"op\":\"output\",\"id\":\"{s}\"}}", .{job.id});
    const read = try process.asTool().run(tool_context);
    try testing.expect(read.ok);
    try testing.expect(std.mem.indexOf(u8, read.output, "ready-for-the-tool") != null);

    tool_context.call.arguments = try std.fmt.allocPrint(allocator, "{{\"op\":\"stop\",\"id\":\"{s}\"}}", .{job.id});
    const stopped = try process.asTool().run(tool_context);
    try testing.expect(stopped.ok);
    try testing.expect(std.mem.indexOf(u8, stopped.output, "\"stopped\":true") != null);
}

test "an unknown op or job is a failure that says what to do instead" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    var jobs = try jobs_mod.Jobs.init(allocator, testing.io, dir);
    defer jobs.deinit();
    var process: Tool = .{ .jobs = &jobs };
    var tool_context: tool.Context = .{ .allocator = allocator, .io = testing.io, .call = .{ .name = name } };

    tool_context.call.arguments = "{\"op\":\"teleport\"}";
    const unknown = try process.asTool().run(tool_context);
    try testing.expect(!unknown.ok);
    try testing.expect(std.mem.indexOf(u8, unknown.output, "list") != null);

    tool_context.call.arguments = "{\"op\":\"output\",\"id\":\"job_9\"}";
    const missing = try process.asTool().run(tool_context);
    try testing.expect(!missing.ok);
    try testing.expect(std.mem.indexOf(u8, missing.output, "op=list") != null);
}
