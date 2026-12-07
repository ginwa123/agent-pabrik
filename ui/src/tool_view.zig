const std = @import("std");

/// What a tool line is saying: the report's own verdict, or nothing when the text is not a report.
pub const Status = enum { ok, failed, plain };

/// A tool line broken into what the pane draws: a head the eye can scan, and the body worth reading.
pub const Block = struct {
    status: Status = .plain,
    /// The one-line head: `command · pwd` for a call, `exit 0 · 12 bytes` for a report.
    headline: []const u8 = "",
    /// What is left to wrap under it: the command's own output, or a JSON document laid out.
    body: []const u8 = "",
};

/// How many argument fields a call's head may show before it stops listing them.
pub const max_fields: usize = 4;

/// The longest head a call gets: past this the argument values are cut, not the tool name.
pub const max_headline: usize = 160;

/// A call line as the pane shows it: `command {"command":"pwd"}` becomes `command · pwd`.
pub fn renderCall(allocator: std.mem.Allocator, raw: []const u8) Block {
    const split = std.mem.indexOfScalar(u8, raw, ' ') orelse return .{ .headline = raw };
    const name = raw[0..split];
    const arguments_text = std.mem.trim(u8, raw[split..], " \t\r\n");
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, arguments_text, .{ .allocate = .alloc_always }) catch
        return .{ .headline = raw };
    if (document != .object) return .{ .headline = raw };
    const map = document.object;
    if (map.count() == 0) return .{ .headline = name };

    var out: std.Io.Writer.Allocating = .init(allocator);
    const writer = &out.writer;
    writer.writeAll(name) catch return .{ .headline = raw };
    // A `command` argument is the whole point of the `command` tool: it goes on the head without its key.
    var shown: usize = 0;
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        if (shown == max_fields or writer.end >= max_headline) {
            writer.writeAll(" · …") catch break;
            break;
        }
        writer.writeAll(" · ") catch break;
        if (!std.mem.eql(u8, entry.key_ptr.*, "command")) {
            writer.writeAll(entry.key_ptr.*) catch break;
            writer.writeAll("=") catch break;
        }
        writeValue(writer, entry.value_ptr.*) catch break;
        shown += 1;
    }
    return .{ .headline = out.toOwnedSlice() catch raw };
}

/// A report as the pane shows it: the verdict and its numbers on the head, the output body underneath.
pub fn renderReport(allocator: std.mem.Allocator, raw: []const u8) Block {
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{ .allocate = .alloc_always }) catch
        return .{ .body = raw };
    if (document != .object) return .{ .body = raw };
    const map = document.object;

    const status: Status = if (map.get("ok")) |ok| switch (ok) {
        .bool => |value| if (value) .ok else .failed,
        else => .plain,
    } else .plain;

    var head: std.Io.Writer.Allocating = .init(allocator);
    var written = false;
    if (map.get("exit_code")) |code| {
        if (code == .integer) appendPart(&head, &written, "exit {d}", .{code.integer});
    }
    if (flagValue(map.get("timed_out"))) appendPart(&head, &written, "timed out", .{});
    if (flagValue(map.get("cancelled"))) appendPart(&head, &written, "cancelled", .{});
    if (flagValue(map.get("truncated"))) appendPart(&head, &written, "truncated", .{});
    if (map.get("output_bytes")) |bytes| {
        if (bytes == .integer) appendPart(&head, &written, "{d} bytes", .{bytes.integer});
    }
    if (map.get("job_id")) |id| {
        if (id == .string) appendPart(&head, &written, "job {s}", .{id.string});
    }

    // The `output` field is the part written for a person; the envelope around it is only numbers.
    const body = if (map.get("output")) |output| switch (output) {
        .string => |text| text,
        else => tryPretty(allocator, document) catch raw,
    } else tryPretty(allocator, document) catch raw;

    return .{ .status = status, .headline = head.toOwnedSlice() catch "", .body = body };
}

fn appendPart(head: *std.Io.Writer.Allocating, written: *bool, comptime format: []const u8, args: anytype) void {
    if (written.*) head.writer.writeAll(" · ") catch return;
    head.writer.print(format, args) catch return;
    written.* = true;
}

fn flagValue(value: ?std.json.Value) bool {
    const found = value orelse return false;
    return found == .bool and found.bool;
}

/// A document with no `output` field is structure, not prose: indented JSON reads down the pane.
fn tryPretty(allocator: std.mem.Allocator, document: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    try std.json.Stringify.value(document, .{ .whitespace = .indent_2 }, &out.writer);
    return out.toOwnedSlice();
}

fn writeValue(writer: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |text| {
            const line = text[0..(std.mem.indexOfScalar(u8, text, '\n') orelse text.len)];
            try writer.writeAll(line);
        },
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .number_string => |text| try writer.writeAll(text),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .null => try writer.writeAll("null"),
        else => try std.json.Stringify.value(value, .{}, writer),
    }
}

test "a command report keeps its verdict, its numbers and its output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\{"ok":true,"exit_code":0,"timed_out":false,"truncated":false,"output_bytes":148,"output":"$ pwd\n/tmp/demo-project\n[exit 0]\n"}
    ;

    const block = renderReport(arena.allocator(), raw);

    try std.testing.expectEqual(Status.ok, block.status);
    try std.testing.expectEqualStrings("exit 0 · 148 bytes", block.headline);
    try std.testing.expectEqualStrings("$ pwd\n/tmp/demo-project\n[exit 0]\n", block.body);
}

test "a report that failed says so in its verdict and keeps the failing exit code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\{"ok":false,"exit_code":1,"output_bytes":12,"output":"no such file"}
    ;

    const block = renderReport(arena.allocator(), raw);

    try std.testing.expectEqual(Status.failed, block.status);
    try std.testing.expectEqualStrings("exit 1 · 12 bytes", block.headline);
    try std.testing.expectEqualStrings("no such file", block.body);
}

test "a report that ran out of time says that instead of an exit code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\{"ok":false,"exit_code":null,"timed_out":true,"output_bytes":0,"output":"$ sleep 60\n[timed out]\n"}
    ;

    const block = renderReport(arena.allocator(), raw);

    try std.testing.expectEqual(Status.failed, block.status);
    try std.testing.expect(std.mem.indexOf(u8, block.headline, "timed out") != null);
    try std.testing.expect(std.mem.indexOf(u8, block.headline, "exit") == null);
}

test "a document with no output field is laid out as indented JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\{"jobs":[{"id":"job_1","running":true}]}
    ;

    const block = renderReport(arena.allocator(), raw);

    try std.testing.expectEqual(Status.plain, block.status);
    try std.testing.expect(std.mem.indexOf(u8, block.body, "\n  \"jobs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, block.body, "\n    {") != null);
}

test "text that is not JSON reaches the pane unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const block = renderReport(arena.allocator(), "there is no such tool");

    try std.testing.expectEqual(Status.plain, block.status);
    try std.testing.expectEqualStrings("", block.headline);
    try std.testing.expectEqualStrings("there is no such tool", block.body);
}

test "a call line reads as the tool and the command it was given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const block = renderCall(arena.allocator(), "command {\"command\":\"seq 1 5\"}");

    try std.testing.expectEqualStrings("command · seq 1 5", block.headline);
    try std.testing.expectEqualStrings("", block.body);
}

test "a call with several arguments lists them by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const block = renderCall(arena.allocator(), "process {\"op\":\"output\",\"id\":\"job_1\",\"max_output\":2048}");

    try std.testing.expectEqualStrings("process · op=output · id=job_1 · max_output=2048", block.headline);
}

test "a call whose arguments are not JSON still shows its tool name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const block = renderCall(arena.allocator(), "command rm -rf /tmp/x");

    try std.testing.expectEqualStrings("command rm -rf /tmp/x", block.headline);
}
