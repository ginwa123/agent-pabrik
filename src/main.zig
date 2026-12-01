const std = @import("std");
const agent_pabrik = @import("agent_pabrik");

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    var arguments = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer arguments.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    _ = arguments.next();
    while (arguments.next()) |argument| try argv.append(allocator, argument);

    var stdin_buffer: [8192]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &stdin_buffer);
    var stdout_buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    var stderr_buffer: [8192]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);

    const code = agent_pabrik.runner.run(allocator, io, init.environ_map, argv.items, .{
        .stdin = &stdin.interface,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    }) catch |err| blk: {
        stderr.interface.print("agent-pabrik: {s}\n", .{@errorName(err)}) catch {};
        break :blk @as(u8, 1);
    };

    stdout.interface.flush() catch {};
    stderr.interface.flush() catch {};
    return code;
}

test {
    _ = agent_pabrik;
}
