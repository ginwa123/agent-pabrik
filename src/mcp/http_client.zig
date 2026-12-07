const std = @import("std");
const kc = @import("kabelweb").client;
const client = @import("client.zig");

/// One request header an HTTP MCP server may need, such as an Authorization token.
pub const Header = struct { name: []const u8, value: []const u8 };

pub const Options = struct {
    headers: []const Header = &.{},
    timeout_ms: u32 = 120_000,
};

/// An MCP server reached over HTTP: one POST per JSON-RPC message, JSON or an SSE `data:` line answering it.
pub const Http = struct {
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const Header = &.{},
    timeout_ms: u32 = 120_000,
    /// The session the server handed back on `initialize`, echoed on every later request, as the spec asks.
    session_id: [128]u8 = undefined,
    session_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, url: []const u8, options: Options) Http {
        return .{ .allocator = allocator, .url = url, .headers = options.headers, .timeout_ms = options.timeout_ms };
    }

    pub fn transport(self: *Http) client.Transport {
        return .{ .ptr = self, .request = request, .notify = notify, .deinit = close };
    }

    fn request(ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror![]const u8 {
        const self: *Http = @ptrCast(@alignCast(ptr));
        const raw = try self.post(allocator, body);
        defer allocator.free(raw);
        return decodeReply(allocator, raw);
    }

    fn notify(ptr: *anyopaque, allocator: std.mem.Allocator, body: []const u8) anyerror!void {
        const self: *Http = @ptrCast(@alignCast(ptr));
        const raw = try self.post(allocator, body);
        allocator.free(raw);
    }

    /// One POST, one body back: the session header is remembered here, so every later request can echo it.
    fn post(self: *Http, allocator: std.mem.Allocator, body: []const u8) ![]u8 {
        var headers: [12]kc.Header = undefined;
        var count: usize = 0;
        headers[count] = .{ .name = "Content-Type", .value = "application/json" };
        count += 1;
        headers[count] = .{ .name = "Accept", .value = "application/json, text/event-stream" };
        count += 1;
        for (self.headers) |header| {
            if (count == headers.len) break;
            headers[count] = .{ .name = header.name, .value = header.value };
            count += 1;
        }
        if (self.session_len > 0) {
            headers[count] = .{ .name = "Mcp-Session-Id", .value = self.session_id[0..self.session_len] };
            count += 1;
        }

        var http = kc.Client.init(self.allocator);
        const response = kc.post(&http, self.url, body, headers[0..count], .{ .timeout_ms = self.timeout_ms }) catch
            return error.McpUnreachable;
        defer response.deinit(self.allocator);

        if (response.status_code < 200 or response.status_code > 299) {
            return error.McpRejected;
        }
        for (response.headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "Mcp-Session-Id")) continue;
            self.rememberSession(header.value);
        }
        return allocator.dupe(u8, response.body);
    }

    fn rememberSession(self: *Http, value: []const u8) void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > self.session_id.len) return;
        @memcpy(self.session_id[0..trimmed.len], trimmed);
        self.session_len = trimmed.len;
    }

    fn close(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Http = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }
};

/// The JSON-RPC answer in a body: the body itself when it is JSON, otherwise the first SSE `data:` line that parses.
pub fn decodeReply(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return error.McpReplyUnreadable;
    // A streaming server may answer with an event stream whose payloads are the replies.
    if (trimmed[0] == '{') return allocator.dupe(u8, trimmed);
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        const rest = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, rest, "data:")) continue;
        const payload = std.mem.trim(u8, rest["data:".len..], " \t\r");
        if (payload.len == 0 or payload[0] != '{') continue;
        return allocator.dupe(u8, payload);
    }
    return error.McpReplyUnreadable;
}

test "a JSON body is the reply, and an SSE stream yields the data line, not the framing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        try decodeReply(allocator, " {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n"),
    );
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}",
        try decodeReply(allocator, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}\n\n"),
    );
    try std.testing.expectError(error.McpReplyUnreadable, decodeReply(allocator, ""));
    try std.testing.expectError(error.McpReplyUnreadable, decodeReply(allocator, "event: ping\n"));
}

/// Whether a request's headers and the body its `content-length` promises have all arrived.
fn requestComplete(bytes: []const u8) bool {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
    var body: usize = 0;
    var lines = std.mem.splitSequence(u8, bytes[0..end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
        body = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
    }
    return bytes.len >= end + 4 + body;
}

/// A fake HTTP MCP server: it answers by the method named in the body, over one connection per request.
const FakeServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    served: usize = 0,

    fn start(io: std.Io) !FakeServer {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .io = io, .server = try address.listen(io, .{}) };
    }

    fn serve(self: *FakeServer, wanted: usize) void {
        while (self.served < wanted) : (self.served += 1) {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var request: [4096]u8 = undefined;
            var used: usize = 0;
            var read_buffer: [1024]u8 = undefined;
            var reader = stream.reader(self.io, &read_buffer);
            while (used < request.len) {
                var slice: [1][]u8 = .{request[used..]};
                const got = reader.interface.readVec(&slice) catch break;
                if (got == 0) break;
                used += got;
                if (requestComplete(request[0..used])) break;
            }
            const answer = if (std.mem.indexOf(u8, request[0..used], "initialize") != null)
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fake-http\",\"version\":\"1\"}}}"
            else if (std.mem.indexOf(u8, request[0..used], "tools/list") != null)
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"lookup\",\"description\":\"Look something up.\",\"inputSchema\":{\"type\":\"object\"}}]}}"
            else
                "";
            var write_buffer: [1024]u8 = undefined;
            var writer = stream.writer(self.io, &write_buffer);
            var head: [256]u8 = undefined;
            const written = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nmcp-session-id: fake-session\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{answer.len}) catch return;
            writer.interface.writeAll(written) catch return;
            writer.interface.writeAll(answer) catch return;
            writer.interface.flush() catch return;
            stream.shutdown(self.io, .send) catch {};
        }
    }
};

test "an HTTP server is handshaken, its session id echoed, and its tools listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var fake = try FakeServer.start(std.testing.io);
    defer fake.server.deinit(std.testing.io);
    const thread = try std.Thread.spawn(.{}, FakeServer.serve, .{ &fake, 3 });
    defer thread.join();

    var http = Http.init(allocator, "", .{});
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{fake.server.socket.address.getPort()});
    http.url = url;

    const link = try client.Client.connect(allocator, std.testing.io, "fake-http", http.transport());
    defer link.close();

    try std.testing.expectEqual(@as(usize, 1), link.tools.len);
    try std.testing.expectEqualStrings("lookup", link.tools[0].name);
    // The header the server handed back on initialize is what made the later requests part of one session.
    try std.testing.expectEqualStrings("fake-session", http.session_id[0..http.session_len]);
}
