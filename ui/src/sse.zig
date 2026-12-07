// The backend's event stream: one SSE connection per open chat, read on a thread of its own, drained by the frame.
const std = @import("std");
const kabelweb = @import("kabelweb");
const api = @import("api.zig");
const wire = @import("wire.zig");

pub const Kind = enum { ready, message, run_started, run_finished, failed, other };

/// One event, copied out of the socket into plain bytes: it crosses a thread boundary, so it owns its text.
pub const Event = struct {
    kind: Kind = .other,
    role_len: usize = 0,
    role: [16]u8 = undefined,
    text_len: usize = 0,
    text: [2048]u8 = undefined,
    /// What the model said to itself before this turn: the head of it, dimmed above the answer.
    reasoning_len: usize = 0,
    reasoning: [1024]u8 = undefined,
    tool_len: usize = 0,
    tool: [64]u8 = undefined,
    args_len: usize = 0,
    args: [384]u8 = undefined,
    status_len: usize = 0,
    status: [16]u8 = undefined,
    /// The call this message answers (or the id of the call the turn asked for), so the two halves meet on one line.
    call_id_len: usize = 0,
    call_id: [64]u8 = undefined,
    /// The turn asked for a tool, so its text is the call rather than an answer.
    has_calls: bool = false,

    pub fn roleText(self: *const Event) []const u8 {
        return self.role[0..self.role_len];
    }

    pub fn textText(self: *const Event) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn reasoningText(self: *const Event) []const u8 {
        return self.reasoning[0..self.reasoning_len];
    }

    pub fn toolText(self: *const Event) []const u8 {
        return self.tool[0..self.tool_len];
    }

    pub fn argsText(self: *const Event) []const u8 {
        return self.args[0..self.args_len];
    }

    pub fn statusText(self: *const Event) []const u8 {
        return self.status[0..self.status_len];
    }

    pub fn callIdText(self: *const Event) []const u8 {
        return self.call_id[0..self.call_id_len];
    }
};

/// A blocking line source: `next` returns null when the stream is over, for any reason.
pub const Reader = struct {
    ptr: *anyopaque,
    next_fn: *const fn (ptr: *anyopaque) ?Event,
    /// Never blocks: makes the pending `next` give up soon. A socket read is woken by it.
    cancel_fn: *const fn (ptr: *anyopaque) void,
    /// Blocking teardown: joins whatever the reader owns. Called on the pump thread, never on a frame.
    close_fn: *const fn (ptr: *anyopaque) void,

    pub fn next(self: Reader) ?Event {
        return self.next_fn(self.ptr);
    }

    pub fn cancel(self: Reader) void {
        self.cancel_fn(self.ptr);
    }

    pub fn close(self: Reader) void {
        self.close_fn(self.ptr);
    }
};

/// Where a stream comes from: the real client, or a test's script.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    open_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?Reader = openReal,
    /// True when close waits on a network worker (the real curl stream): the frame then retires, never closes.
    slow_close: bool = false,
};

/// One live stream: the reader thread, a small queue the frame drains, and the flag that stops it.
pub const Live = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    source: Source,
    path: [320]u8 = undefined,
    path_len: usize = 0,
    thread: ?std.Thread = null,
    reader: ?Reader = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// The frame and the pump thread hold one each; whoever lets go last frees the stream.
    owners: std.atomic.Value(u8) = .init(2),
    /// Set by the first departure, so a second one cannot release a reference twice.
    leaving: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    queue: [24]Event = undefined,
    head: usize = 0,
    tail: usize = 0,
    dropped: usize = 0,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, source: Source, path: []const u8) !*Live {
        const self = try gpa.create(Live);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .source = source };
        self.path_len = @min(path.len, self.path.len);
        @memcpy(self.path[0..self.path_len], path[0..self.path_len]);
        self.thread = std.Thread.spawn(.{}, pump, .{self}) catch |err| {
            self.* = undefined;
            gpa.destroy(self);
            return err;
        };
        return self;
    }

    /// The frame's way out: a flag and a wake, never a join; the handle lets a test wait for the teardown.
    pub fn retire(self: *Live) ?std.Thread {
        if (self.leaving.swap(true, .acq_rel)) return null;
        self.stop.store(true, .release);
        self.cancelReader();
        const handle = self.thread;
        self.release();
        return handle;
    }

    /// The blocking way out: for teardown, where waiting for the socket is what you want.
    pub fn close(self: *Live) void {
        if (self.leaving.swap(true, .acq_rel)) return;
        self.stop.store(true, .release);
        self.cancelReader();
        if (self.thread) |handle| handle.join();
        self.thread = null;
        self.release();
    }

    /// Under the lock, so the pump cannot clear and close the reader between the check and the call.
    fn cancelReader(self: *Live) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.reader) |reader| reader.cancel();
    }

    fn takeReader(self: *Live) ?Reader {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const reader = self.reader;
        self.reader = null;
        return reader;
    }

    fn release(self: *Live) void {
        if (self.owners.fetchSub(1, .acq_rel) == 1) self.gpa.destroy(self);
    }

    /// The next event, or null when the queue is empty. Never blocks: the frame loop calls it.
    pub fn next(self: *Live) ?Event {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.head == self.tail) return null;
        const event = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        return event;
    }

    pub fn droppedCount(self: *Live) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dropped;
    }

    fn push(self: *Live, event: Event) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const after = (self.tail + 1) % self.queue.len;
        if (after == self.head) {
            self.dropped += 1;
            return;
        }
        self.queue[self.tail] = event;
        self.tail = after;
    }

    fn pump(self: *Live) void {
        const reader = self.source.open_fn(self.source.ctx, self.gpa, self.io, self.path[0..self.path_len]) orelse {
            var failed: Event = .{ .kind = .failed };
            failed.text_len = copy(failed.text[0..], "the backend would not open an event stream");
            self.push(failed);
            self.release();
            return;
        };
        self.mutex.lockUncancelable(self.io);
        self.reader = reader;
        self.mutex.unlock(self.io);

        while (!self.stop.load(.acquire)) {
            const event = reader.next() orelse break;
            self.push(event);
        }
        // The slow half of a close (a join on the socket owner) happens here, off the frame loop.
        if (self.takeReader()) |spent| spent.close();
        self.release();
    }
};

// ---- the real client ---------------------------------------------------------------------------

const RealReader = struct {
    gpa: std.mem.Allocator,
    stream: kabelweb.client.ResponseStream,
    scanner: kabelweb.client.StreamScanner,
    arena: std.heap.ArenaAllocator,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    data: [6000]u8 = undefined,
    data_len: usize = 0,
    closed: bool = false,

    fn next(self: *RealReader) ?Event {
        while (!self.closed) {
            const line = self.scanner.next() catch return null;
            const text = line orelse return null;
            if (text.len == 0) {
                if (self.name_len == 0 and self.data_len == 0) continue;
                const frame_name = self.name[0..self.name_len];
                const payload = self.data[0..self.data_len];
                self.name_len = 0;
                self.data_len = 0;
                _ = self.arena.reset(.retain_capacity);
                if (parseFrame(self.arena.allocator(), frame_name, payload)) |event| return event;
                continue;
            }
            if (std.mem.startsWith(u8, text, "event:")) {
                const value = std.mem.trim(u8, text["event:".len..], " ");
                self.name_len = @min(value.len, self.name.len);
                @memcpy(self.name[0..self.name_len], value[0..self.name_len]);
            } else if (std.mem.startsWith(u8, text, "data:")) {
                const value = std.mem.trimStart(u8, text["data:".len..], " ");
                const room = self.data.len - self.data_len;
                const take = @min(value.len, room);
                @memcpy(self.data[self.data_len..][0..take], value[0..take]);
                self.data_len += take;
            }
        }
        return null;
    }

    /// A flag and a wake: a `next` that is parked gives up at once, and the socket is not waited on.
    fn cancel(self: *RealReader) void {
        self.closed = true;
        self.stream.cancel();
    }

    fn deinit(self: *RealReader) void {
        self.scanner.deinit();
        self.stream.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }
};

pub fn openReal(ctx: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?Reader {
    const client: *api.Client = @ptrCast(@alignCast(ctx orelse return null));
    const url = std.fmt.allocPrint(allocator, "{s}{s}", .{ client.base_url, path }) catch return null;
    defer allocator.free(url);

    const self = allocator.create(RealReader) catch return null;
    self.* = .{ .gpa = allocator, .stream = undefined, .scanner = undefined, .arena = std.heap.ArenaAllocator.init(allocator) };
    const headers = [_]kabelweb.client.Header{
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "cache-control", .value = "no-cache" },
    };
    self.stream = client.http.openStream(io, .{
        .method = .GET,
        .url = url,
        .headers = &headers,
    }, .{
        .timeout_ms = 3_600_000,
        .connect_timeout_ms = 2_000,
        .user_agent = "agent-pabrik-ui/0.1",
    }) catch {
        self.arena.deinit();
        allocator.destroy(self);
        return null;
    };
    self.scanner = kabelweb.client.StreamScanner.init(&self.stream, false);
    return .{ .ptr = self, .next_fn = nextOf, .cancel_fn = cancelOf, .close_fn = closeOf };
}

fn nextOf(ptr: *anyopaque) ?Event {
    const self: *RealReader = @ptrCast(@alignCast(ptr));
    return self.next();
}

fn cancelOf(ptr: *anyopaque) void {
    const self: *RealReader = @ptrCast(@alignCast(ptr));
    self.cancel();
}

fn closeOf(ptr: *anyopaque) void {
    const self: *RealReader = @ptrCast(@alignCast(ptr));
    self.deinit();
}

// ---- what a frame means ------------------------------------------------------------------------

/// One `event:`/`data:` pair, read into an Event. Unknown names are ignored rather than guessed at.
pub fn parseFrame(arena: std.mem.Allocator, name: []const u8, data: []const u8) ?Event {
    var event: Event = .{};
    if (std.mem.eql(u8, name, "stream.ready")) {
        event.kind = .ready;
        return event;
    }
    if (std.mem.eql(u8, name, "run.started")) {
        event.kind = .run_started;
        return event;
    }
    if (std.mem.eql(u8, name, "run.finished")) {
        const Finished = struct { status: []const u8 = "" };
        const finished = std.json.parseFromSliceLeaky(Finished, arena, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch return null;
        event.kind = .run_finished;
        event.status_len = copy(event.status[0..], finished.status);
        return event;
    }
    if (std.mem.eql(u8, name, "message.added")) {
        const Added = struct { message: ?wire.Message = null };
        const added = std.json.parseFromSliceLeaky(Added, arena, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch return null;
        const message = added.message orelse return null;
        event.kind = .message;
        event.role_len = copy(event.role[0..], message.role);
        event.text_len = copy(event.text[0..], message.content);
        event.reasoning_len = copy(event.reasoning[0..], message.reasoning);
        event.call_id_len = copy(event.call_id[0..], message.tool_call_id);
        if (message.tool_calls.len > 0) {
            event.has_calls = true;
            event.tool_len = copy(event.tool[0..], message.tool_calls[0].name);
            event.args_len = copy(event.args[0..], message.tool_calls[0].arguments);
            event.call_id_len = copy(event.call_id[0..], message.tool_calls[0].id);
        }
        return event;
    }
    event.kind = .other;
    return event;
}

fn copy(dst: []u8, text: []const u8) usize {
    const take = @min(text.len, dst.len);
    @memcpy(dst[0..take], text[0..take]);
    return take;
}

/// A test's stream: the script, then the end.
pub const Script = struct {
    events: []const Event,
    index: usize = 0,
    closed: bool = false,

    pub fn reader(self: *Script) Reader {
        return .{ .ptr = self, .next_fn = nextOfScript, .cancel_fn = cancelOfScript, .close_fn = closeOfScript };
    }

    fn nextOfScript(ptr: *anyopaque) ?Event {
        const self: *Script = @ptrCast(@alignCast(ptr));
        if (self.closed or self.index >= self.events.len) return null;
        defer self.index += 1;
        return self.events[self.index];
    }

    fn cancelOfScript(ptr: *anyopaque) void {
        const self: *Script = @ptrCast(@alignCast(ptr));
        self.closed = true;
    }

    fn closeOfScript(_: *anyopaque) void {}
};

/// A stream whose teardown is as slow as a socket's: `next` parks until cancelled, and closing waits.
const SlowClose = struct {
    parked: std.atomic.Value(bool) = .init(false),
    woken: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    close_ms: i64 = 200,
    io: std.Io = std.testing.io,

    fn reader(self: *SlowClose) Reader {
        return .{ .ptr = self, .next_fn = nextOfSlow, .cancel_fn = cancelOfSlow, .close_fn = closeOfSlow };
    }

    fn nextOfSlow(ptr: *anyopaque) ?Event {
        const self: *SlowClose = @ptrCast(@alignCast(ptr));
        self.parked.store(true, .release);
        while (!self.woken.load(.acquire)) std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
        return null;
    }

    fn cancelOfSlow(ptr: *anyopaque) void {
        const self: *SlowClose = @ptrCast(@alignCast(ptr));
        self.woken.store(true, .release);
    }

    fn closeOfSlow(ptr: *anyopaque) void {
        const self: *SlowClose = @ptrCast(@alignCast(ptr));
        std.Io.sleep(self.io, .fromMilliseconds(self.close_ms), .awake) catch {};
        self.released.store(true, .release);
    }
};

fn openSlow(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8) ?Reader {
    const slow: *SlowClose = @ptrCast(@alignCast(ctx.?));
    return slow.reader();
}

test "a message frame carries its role, its text and the tool it asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const data =
        \\{"type":"message.added","session_id":"s_1","message":{"role":"assistant","content":"on it","tool_calls":[{"id":"c1","name":"command","arguments":"{\"command\":\"pwd\"}"}],"tool_call_id":"","at_ms":2}}
    ;
    const event = parseFrame(arena.allocator(), "message.added", data).?;

    try std.testing.expectEqual(Kind.message, event.kind);
    try std.testing.expectEqualStrings("assistant", event.roleText());
    try std.testing.expectEqualStrings("on it", event.textText());
    try std.testing.expect(event.has_calls);
    try std.testing.expectEqualStrings("command", event.toolText());
    try std.testing.expect(std.mem.indexOf(u8, event.argsText(), "pwd") != null);
}

test "a finished run says whether it finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const event = parseFrame(arena.allocator(), "run.finished", "{\"status\":\"finished\",\"text\":\"done\",\"steps\":2}").?;

    try std.testing.expectEqual(Kind.run_finished, event.kind);
    try std.testing.expectEqualStrings("finished", event.statusText());
}

test "a frame this app does not know is ignored instead of guessed at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectEqual(Kind.other, parseFrame(arena.allocator(), "tool.started", "{\"tool\":\"command\"}").?.kind);
    try std.testing.expect(parseFrame(arena.allocator(), "message.added", "not json") == null);
}

test "a live stream drains what the script says, in order, and stops at its end" {
    const events = [_]Event{ .{ .kind = .ready }, .{ .kind = .message, .text_len = 0 } };
    var script = Script{ .events = &events };

    const source = Source{ .ctx = &script, .open_fn = openScript };
    const live = try Live.open(std.testing.allocator, std.testing.io, source, "/api/sessions/s_1/events");

    var seen: usize = 0;
    var spent: usize = 0;
    while (spent < 2_000) : (spent += 1) {
        if (live.next()) |_| seen += 1;
        if (seen == events.len) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    live.close();

    try std.testing.expectEqual(events.len, seen);
}

fn openScript(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8) ?Reader {
    const script: *Script = @ptrCast(@alignCast(ctx.?));
    return script.reader();
}

test "retiring a stream never waits for the socket its reader is closing" {
    var slow = SlowClose{};
    const source = Source{ .ctx = &slow, .open_fn = openSlow, .slow_close = true };
    const live = try Live.open(std.testing.allocator, std.testing.io, source, "/api/sessions/s_1/events");

    // The pump has to be parked in `next`, so the cancel is the only thing that can release it.
    var spent: usize = 0;
    while (!slow.parked.load(.acquire) and spent < 2_000) : (spent += 1) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(slow.parked.load(.acquire));

    const before = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    const handle = live.retire().?;
    const after = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;

    // Closing this reader takes 200 ms on the thread that owns the socket: the frame waited for none of it.
    try std.testing.expect(@divTrunc(after - before, std.time.ns_per_ms) < 50);
    handle.join();
    try std.testing.expect(slow.released.load(.acquire));
}
