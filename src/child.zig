const std = @import("std");
const builtin = @import("builtin");

/// The platform's answer to "one kill, the whole tree": a job object on Windows, the process group elsewhere.
const jobs = if (builtin.os.tag == .windows) @import("windows_job.zig") else struct {
    pub fn create() ?*anyopaque {
        return null;
    }
    pub fn assign(_: ?*anyopaque, _: *const std.process.Child) void {}
    pub fn terminate(_: ?*anyopaque) void {}
    pub fn close(_: ?*anyopaque) void {}
};

/// An opaque handle: a Windows job object, or null where the process group already does the job.
pub const Job = ?*anyopaque;

pub fn newJob() Job {
    return jobs.create();
}

pub fn assignJob(job: Job, child: *const std.process.Child) void {
    jobs.assign(job, child);
}

pub fn terminateJob(job: Job) void {
    jobs.terminate(job);
}

pub fn closeJob(job: Job) void {
    jobs.close(job);
}

/// The platform's answer to "claim fd 0 before a spawn": a /dev/null handle, and nothing at all on Windows.
const standard_input = if (builtin.os.tag == .windows) struct {
    pub fn occupy() ?std.Io.File {
        return null;
    }
} else struct {
    pub fn occupy() ?std.Io.File {
        const fd = std.posix.openat(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch return null;
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }
};

/// spawn dup2s a stdin pipe onto fd 0, and a no-op dup2 keeps CLOEXEC: an open /dev/null claims that fd first.
pub fn occupyStandardInput() ?std.Io.File {
    return standard_input.occupy();
}

test "the tree-kill handle is created and closed, and its calls exist on every target" {
    // Address-of keeps `assignJob` analysed on the target that has it, and it is a no-op where the process group wins.
    _ = &assignJob;
    const job = newJob();
    if (job) |handle| {
        terminateJob(handle);
        closeJob(handle);
    }
}
