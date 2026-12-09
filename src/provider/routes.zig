const std = @import("std");

// Which (model, endpoint) pairs learned that a tool result only travels on `/responses`, so the next turn skips the refusal.
pub const Routes = struct {
    /// One pair is `Wyhash(model, base_url)`: a small, fixed table is enough for a process's working set.
    pub const capacity: usize = 32;
    mutex: std.Io.Mutex = .init,
    known: [capacity]u64 = undefined,
    len: usize = 0,

    /// Whether an earlier turn already learned that this pair needs the `/responses` route.
    pub fn knows(self: *Routes, io: std.Io, model: []const u8, base_url: []const u8) bool {
        const key = keyOf(model, base_url);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.known[0..self.len]) |known| {
            if (known == key) return true;
        }
        return false;
    }

    /// Remember that this pair answered only on `/responses`, so a later run skips the refusal it has already paid for.
    pub fn learn(self: *Routes, io: std.Io, model: []const u8, base_url: []const u8) void {
        const key = keyOf(model, base_url);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.known[0..self.len]) |known| {
            if (known == key) return;
        }
        // A full table keeps what it learned first: a wrong route is never dropped for a newer one.
        if (self.len == capacity) return;
        self.known[self.len] = key;
        self.len += 1;
    }
};

fn keyOf(model: []const u8, base_url: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(model);
    hasher.update("\x00");
    hasher.update(base_url);
    return hasher.final();
}

test "a refusal learned for one model on one endpoint is remembered there and nowhere else" {
    var routes = Routes{};
    const model = "subq-savant-1.4-free";
    const chat_url = "https://opencode.ai/inference/go/openai/v1";

    try std.testing.expect(!routes.knows(std.testing.io, model, chat_url));

    routes.learn(std.testing.io, model, chat_url);

    try std.testing.expect(routes.knows(std.testing.io, model, chat_url));
    try std.testing.expect(!routes.knows(std.testing.io, "deepseek-v4.1-flash", chat_url));
    try std.testing.expect(!routes.knows(std.testing.io, model, "https://api.openai.com/v1"));
}

test "learning the same pair twice keeps one entry, and a full table keeps what it had" {
    var routes = Routes{};
    routes.learn(std.testing.io, "m", "http://x");
    routes.learn(std.testing.io, "m", "http://x");
    try std.testing.expectEqual(@as(usize, 1), routes.len);

    var index: usize = 0;
    while (index < Routes.capacity) : (index += 1) {
        var name: [16]u8 = undefined;
        const written = std.fmt.bufPrint(&name, "model-{d}", .{index}) catch "";
        routes.learn(std.testing.io, written, "http://y");
    }

    try std.testing.expectEqual(Routes.capacity, routes.len);
    try std.testing.expect(routes.knows(std.testing.io, "m", "http://x"));
}
