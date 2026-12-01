const std = @import("std");

pub const Generator = struct {
    seed: u64,
    counter: std.atomic.Value(u64) = .init(0),

    pub fn init(seed: u64) Generator {
        return .{ .seed = seed };
    }

    pub fn next(self: *Generator, allocator: std.mem.Allocator, prefix: []const u8) ![]u8 {
        const serial = self.counter.fetchAdd(1, .monotonic);
        return std.fmt.allocPrint(allocator, "{s}_{x:0>8}{x:0>8}", .{ prefix, @as(u32, @truncate(self.seed)), @as(u32, @truncate(serial)) });
    }
};

pub fn seedFromClock(io: std.Io) u64 {
    const nanoseconds = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @truncate(@as(u128, @bitCast(@as(i128, nanoseconds))));
}

test "two ids from one generator differ" {
    var generator = Generator.init(7);
    const first = try generator.next(std.testing.allocator, "s");
    defer std.testing.allocator.free(first);
    const second = try generator.next(std.testing.allocator, "s");
    defer std.testing.allocator.free(second);

    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.startsWith(u8, second, "s_"));
}

test "a generator seeded the same way is reproducible" {
    var one = Generator.init(42);
    var two = Generator.init(42);
    const a = try one.next(std.testing.allocator, "m");
    defer std.testing.allocator.free(a);
    const b = try two.next(std.testing.allocator, "m");
    defer std.testing.allocator.free(b);

    try std.testing.expectEqualStrings(a, b);
}
