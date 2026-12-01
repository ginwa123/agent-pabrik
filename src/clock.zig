const std = @import("std");

pub const Clock = struct {
    io: std.Io,

    pub fn init(io: std.Io) Clock {
        return .{ .io = io };
    }

    pub fn nowMs(self: Clock) i64 {
        const nanoseconds: i128 = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        return @intCast(@divTrunc(nanoseconds, std.time.ns_per_ms));
    }
};

test "the clock moves forward between two reads" {
    const clock = Clock.init(std.testing.io);
    const first = clock.nowMs();
    const second = clock.nowMs();

    try std.testing.expect(second >= first);
    try std.testing.expect(first > 1_600_000_000_000);
}
