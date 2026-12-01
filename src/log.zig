const std = @import("std");

pub const Logger = struct {
    io: std.Io,
    quiet: bool = false,

    pub fn init(io: std.Io) Logger {
        return .{ .io = io };
    }

    pub fn silent(io: std.Io) Logger {
        return .{ .io = io, .quiet = true };
    }

    pub fn info(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.emit("info", fmt, args);
    }

    pub fn warn(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.emit("warn", fmt, args);
    }

    pub fn err(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.emit("error", fmt, args);
    }

    fn emit(self: Logger, level: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.quiet) return;
        var buffer: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(self.io, &buffer);
        stderr.interface.print("[agent-pabrik/{s}] ", .{level}) catch return;
        stderr.interface.print(fmt, args) catch return;
        stderr.interface.print("\n", .{}) catch return;
        stderr.interface.flush() catch return;
    }
};

test "a silent logger writes nothing to stderr" {
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(std.testing.io, &buffer);
    stderr.interface.flush() catch {};
    Logger.silent(std.testing.io).info("this line never reaches stderr", .{});
    try std.testing.expectEqual(@as(usize, 0), stderr.interface.end);
}
