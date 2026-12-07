const std = @import("std");
const w = std.os.windows;

// Declared here rather than taken from std.os.windows: 0.16 exposes only the Win32 calls its own files need.
extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn AssignProcessToJobObject(job: *anyopaque, process: *anyopaque) callconv(.winapi) w.BOOL;
extern "kernel32" fn TerminateJobObject(job: *anyopaque, exit_code: u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) w.BOOL;

/// A job object: every process the child starts joins it, so one call ends the whole tree.
pub fn create() ?*anyopaque {
    return CreateJobObjectW(null, null);
}

pub fn assign(job: ?*anyopaque, child: *const std.process.Child) void {
    const handle = job orelse return;
    const process = child.id orelse return;
    _ = AssignProcessToJobObject(handle, @ptrCast(process));
}

pub fn terminate(job: ?*anyopaque) void {
    const handle = job orelse return;
    _ = TerminateJobObject(handle, 1);
}

pub fn close(job: ?*anyopaque) void {
    const handle = job orelse return;
    _ = CloseHandle(handle);
}

test "every Win32 call compiles on a Windows target" {
    // Nothing here runs on the machine that compiles it; taking the addresses forces the signatures to be checked.
    _ = &assign;
    const job = create();
    if (job) |handle| {
        terminate(handle);
        close(handle);
    }
}
