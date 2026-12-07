const std = @import("std");
const kserver = @import("kabelweb").server;
const loop = @import("../agent/loop.zig");

pub const Subscription = struct {
    client: [16]u8,
    session_id: []const u8,
};

/// Fans agent events out to the browsers watching one session. The run thread publishes; the SSE writer sends.
pub const Broker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    manager: ?*kserver.SseManager = null,
    subscriptions: std.ArrayList(Subscription) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Broker {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Broker) void {
        for (self.subscriptions.items) |entry| self.allocator.free(entry.session_id);
        self.subscriptions.deinit(self.allocator);
    }

    pub fn attach(self: *Broker, manager: *kserver.SseManager) void {
        self.manager = manager;
    }

    pub fn detach(self: *Broker) void {
        self.manager = null;
    }

    pub fn subscribe(self: *Broker, client: [16]u8, session_id: []const u8) !void {
        const owned = try self.allocator.dupe(u8, session_id);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.subscriptions.append(self.allocator, .{ .client = client, .session_id = owned });
    }

    pub fn unsubscribe(self: *Broker, client: [16]u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var index: usize = 0;
        while (index < self.subscriptions.items.len) {
            if (std.mem.eql(u8, &self.subscriptions.items[index].client, &client)) {
                const removed = self.subscriptions.orderedRemove(index);
                self.allocator.free(removed.session_id);
                continue;
            }
            index += 1;
        }
    }

    pub fn publish(self: *Broker, session_id: []const u8, event: loop.Event) void {
        const payload = renderEvent(self.allocator, session_id, event) catch return;
        defer self.allocator.free(payload);
        self.send(session_id, eventName(event), payload);
    }

    /// Send to the watchers of one session. `payload` is borrowed for the duration of the call.
    pub fn send(self: *Broker, session_id: []const u8, name: []const u8, payload: []const u8) void {
        const manager = self.manager orelse return;
        const wire = frame(self.allocator, name, payload) catch return;
        defer self.allocator.free(wire);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.subscriptions.items) |entry| {
            if (!std.mem.eql(u8, entry.session_id, session_id)) continue;
            manager.sendToClient(entry.client, wire) catch {};
        }
    }

    pub fn watchers(self: *Broker, session_id: []const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var total: usize = 0;
        for (self.subscriptions.items) |entry| {
            if (std.mem.eql(u8, entry.session_id, session_id)) total += 1;
        }
        return total;
    }
};

pub fn frame(allocator: std.mem.Allocator, name: []const u8, payload: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "event: {s}\ndata: {s}\n\n", .{ name, payload });
}

pub fn eventName(event: loop.Event) []const u8 {
    return switch (event) {
        .run_started => "run.started",
        .message_added => "message.added",
        .tool_started => "tool.started",
        .tool_finished => "tool.finished",
        .run_finished => "run.finished",
    };
}

/// A tool result can be hundreds of kilobytes; the stream is a notification, and the transcript keeps the record.
pub const max_stream_text = 4000;

/// Cut a text to the stream's ceiling on a character boundary, so a pane never receives half a glyph.
fn cutText(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

pub fn renderEvent(allocator: std.mem.Allocator, session_id: []const u8, event: loop.Event) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"type\":");
    try std.json.Stringify.value(eventName(event), .{}, &out.writer);
    try out.writer.writeAll(",\"session_id\":");
    try std.json.Stringify.value(session_id, .{}, &out.writer);
    switch (event) {
        .run_started => {},
        .message_added => |entry| {
            const said = if (entry.role == .tool) cutText(entry.content, max_stream_text) else entry.content;
            try out.writer.writeAll(",\"message\":");
            if (said.ptr == entry.content.ptr and said.len == entry.content.len) {
                var trimmed = entry;
                // A reasoning trace can be longer than any answer: the stream carries its head, the chat keeps the rest.
                trimmed.reasoning = cutText(entry.reasoning, max_stream_text);
                try std.json.Stringify.value(trimmed, .{}, &out.writer);
            } else {
                var trimmed = entry;
                trimmed.content = said;
                trimmed.reasoning = cutText(entry.reasoning, max_stream_text);
                try std.json.Stringify.value(trimmed, .{}, &out.writer);
            }
        },
        .tool_started => |started| {
            try out.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.value(started.id, .{}, &out.writer);
            try out.writer.writeAll(",\"tool\":");
            try std.json.Stringify.value(started.name, .{}, &out.writer);
            try out.writer.writeAll(",\"arguments\":");
            try std.json.Stringify.value(started.arguments, .{}, &out.writer);
        },
        .tool_finished => |finished| {
            try out.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.value(finished.id, .{}, &out.writer);
            try out.writer.writeAll(",\"tool\":");
            try std.json.Stringify.value(finished.name, .{}, &out.writer);
            try out.writer.writeAll(",\"ok\":");
            try out.writer.print("{s}", .{if (finished.ok) "true" else "false"});
            try out.writer.writeAll(",\"output\":");
            try std.json.Stringify.value(cutText(finished.output, max_stream_text), .{}, &out.writer);
        },
        .run_finished => |finished| {
            try out.writer.writeAll(",\"status\":");
            try std.json.Stringify.value(@tagName(finished.status), .{}, &out.writer);
            try out.writer.writeAll(",\"text\":");
            try std.json.Stringify.value(finished.text, .{}, &out.writer);
            try out.writer.print(",\"steps\":{d}", .{finished.steps});
        },
    }
    try out.writer.writeAll("}");
    return out.toOwnedSlice();
}

var active: ?*Broker = null;

pub fn setActive(broker: ?*Broker) void {
    active = broker;
}

pub fn dropClient(client: [16]u8) void {
    if (active) |broker| broker.unsubscribe(client);
}

test "a frame puts the event name on its own line so EventSource can dispatch it" {
    const wire = try frame(std.testing.allocator, "tool.finished", "{\"ok\":true}");
    defer std.testing.allocator.free(wire);

    try std.testing.expect(std.mem.startsWith(u8, wire, "event: tool.finished\n"));
    try std.testing.expect(std.mem.indexOf(u8, wire, "data: {\"ok\":true}") != null);
    try std.testing.expect(std.mem.endsWith(u8, wire, "\n\n"));
}

test "a tool result event carries the output and the session it belongs to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const payload = try renderEvent(arena.allocator(), "s_7", .{ .tool_finished = .{ .id = "c1", .name = "command", .ok = true, .output = "$ ls\nREADME.md" } });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), payload, .{ .allocate = .alloc_always });

    try std.testing.expectEqualStrings("tool.finished", parsed.object.get("type").?.string);
    try std.testing.expectEqualStrings("s_7", parsed.object.get("session_id").?.string);
    try std.testing.expect(std.mem.indexOf(u8, parsed.object.get("output").?.string, "README.md") != null);
    try std.testing.expect(parsed.object.get("ok").?.bool);
}

test "a browser watching one session is not sent another session's events" {
    var broker = Broker.init(std.testing.allocator, std.testing.io);
    defer broker.deinit();
    const client: [16]u8 = @splat(1);
    try broker.subscribe(client, "s_1");
    try broker.subscribe(client, "s_2");

    try std.testing.expectEqual(@as(usize, 1), broker.watchers("s_1"));
    broker.unsubscribe(client);
    try std.testing.expectEqual(@as(usize, 0), broker.watchers("s_1"));
    try std.testing.expectEqual(@as(usize, 0), broker.watchers("s_2"));
}
