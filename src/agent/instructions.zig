const std = @import("std");
const provider = @import("../provider/provider.zig");

/// The project instruction files a run reads, in the order ginwaaitoolbox reads them.
pub const file_names = [_][]const u8{ "PABRIK.md", "CLAUDE.md", "AGENTS.md" };

/// The most bytes one run takes from those files, so a huge document cannot swallow the context window.
pub const max_bytes: usize = 64 * 1024;

/// What a cut body leaves behind, so a truncated rule file is visible instead of silently short.
pub const cut_marker = "\n\n[... the rest of these instructions was cut to stay inside the prompt budget ...]\n";

/// The system prompt for one run: who the agent is, the directory it works in, and that directory's rules.
pub fn prompt(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8) ![]u8 {
    const directory = try workingDirectory(allocator, io, cwd);
    defer allocator.free(directory);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, provider.system_prompt);
    if (directory.len > 0) {
        try out.appendSlice(allocator, "\n\n**Current working directory:** ");
        try out.appendSlice(allocator, directory);
    }
    const rules = try loadRules(allocator, io, directory);
    defer allocator.free(rules);
    if (rules.len > 0) {
        try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, rules);
    }
    return out.toOwnedSlice(allocator);
}

/// The directory a run really works in: what the session named, or the process directory when it named none.
pub fn workingDirectory(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8) ![]u8 {
    const requested = if (cwd.len == 0) "." else cwd;
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, requested, allocator) catch return allocator.dupe(u8, cwd);
    defer allocator.free(resolved);
    return allocator.dupe(u8, resolved);
}

/// The prompt with the session's plan under it, so the model reads its own checklist before every step.
pub fn withPlan(allocator: std.mem.Allocator, base: []const u8, plan: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, plan, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, base);
    return std.fmt.allocPrint(
        allocator,
        "{s}\n\n## Current Plan\n\n{s}\n\nKeep this plan current with update_plan as you finish each step: it is what a resumed or compacted run reads.\n",
        .{ base, trimmed },
    );
}

/// The rule files found in `directory`, concatenated in `file_names` order under one budget; empty when there is none.
pub fn loadRules(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (directory.len == 0) return out.toOwnedSlice(allocator);
    var remaining = max_bytes;
    for (file_names) |name| {
        if (remaining == 0) break;
        const path = std.fs.path.join(allocator, &.{ directory, name }) catch continue;
        defer allocator.free(path);
        var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        defer file.close(io);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        var cut = false;
        reader.interface.appendRemaining(allocator, &body, .limited(remaining)) catch |err| switch (err) {
            error.StreamTooLong => cut = true,
            else => continue,
        };
        if (body.items.len == 0 and !cut) continue;
        try out.appendSlice(allocator, body.items);
        if (cut) try out.appendSlice(allocator, cut_marker);
        if (body.items.len < remaining) remaining -= body.items.len else remaining = 0;
        if (body.items.len > 0 and body.items[body.items.len - 1] != '\n') try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

const RuleDir = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init(buffer: []u8) !RuleDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const length = try tmp.dir.realPath(std.testing.io, buffer);
        return .{ .tmp = tmp, .path = buffer[0..length] };
    }

    fn write(self: *RuleDir, name: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    }

    fn deinit(self: *RuleDir) void {
        self.tmp.cleanup();
    }
};

test "a run's prompt carries the AGENTS.md of its working directory" {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var rules_dir = try RuleDir.init(&buffer);
    defer rules_dir.deinit();
    try rules_dir.write("AGENTS.md", "# House rules\nNever delete a user's file.\n");

    const prompt_text = try prompt(std.testing.allocator, std.testing.io, rules_dir.path);
    defer std.testing.allocator.free(prompt_text);

    try std.testing.expect(std.mem.indexOf(u8, prompt_text, "Never delete a user's file.") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_text, "**Current working directory:** ") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_text, rules_dir.path) != null);
}

test "a directory without a rule file adds nothing but the working directory" {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var rules_dir = try RuleDir.init(&buffer);
    defer rules_dir.deinit();

    const prompt_text = try prompt(std.testing.allocator, std.testing.io, rules_dir.path);
    defer std.testing.allocator.free(prompt_text);

    const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}\n\n**Current working directory:** {s}", .{ provider.system_prompt, rules_dir.path });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, prompt_text);
}

test "PABRIK.md and AGENTS.md are concatenated in that order" {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var rules_dir = try RuleDir.init(&buffer);
    defer rules_dir.deinit();
    try rules_dir.write("AGENTS.md", "agents says hello\n");
    try rules_dir.write("PABRIK.md", "pabrik says hello\n");

    const rules = try loadRules(std.testing.allocator, std.testing.io, rules_dir.path);
    defer std.testing.allocator.free(rules);

    try std.testing.expectEqualStrings("pabrik says hello\nagents says hello\n", rules);
}

test "a file without a trailing newline is separated from the next one" {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var rules_dir = try RuleDir.init(&buffer);
    defer rules_dir.deinit();
    try rules_dir.write("PABRIK.md", "no-newline");
    try rules_dir.write("AGENTS.md", "block\n");

    const rules = try loadRules(std.testing.allocator, std.testing.io, rules_dir.path);
    defer std.testing.allocator.free(rules);

    try std.testing.expectEqualStrings("no-newline\nblock\n", rules);
}

test "a rule file over the budget is cut, and the prompt says so" {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var rules_dir = try RuleDir.init(&buffer);
    defer rules_dir.deinit();
    const huge = try std.testing.allocator.alloc(u8, max_bytes * 2);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'x');
    try rules_dir.write("AGENTS.md", huge);

    const rules = try loadRules(std.testing.allocator, std.testing.io, rules_dir.path);
    defer std.testing.allocator.free(rules);

    try std.testing.expect(std.mem.indexOf(u8, rules, cut_marker) != null);
    try std.testing.expect(rules.len < max_bytes + cut_marker.len + 64);
}

test "a working directory that does not exist still yields a prompt" {
    const prompt_text = try prompt(std.testing.allocator, std.testing.io, "/no/such/project/for-agent-pabrik");
    defer std.testing.allocator.free(prompt_text);

    try std.testing.expect(std.mem.indexOf(u8, prompt_text, provider.system_prompt) != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_text, "/no/such/project/for-agent-pabrik") != null);
}

test "an empty working directory is read as the process directory" {
    const directory = try workingDirectory(std.testing.allocator, std.testing.io, "");
    defer std.testing.allocator.free(directory);

    try std.testing.expect(std.fs.path.isAbsolute(directory));
}

test "a plan is appended under the prompt, and no plan leaves the prompt alone" {
    const base = "you are pabrik";
    const bare = try withPlan(std.testing.allocator, base, "  \n\t ");
    defer std.testing.allocator.free(bare);
    try std.testing.expectEqualStrings(base, bare);

    const planned = try withPlan(std.testing.allocator, base, "\n## Goal\n- [ ] ship it\n");
    defer std.testing.allocator.free(planned);
    try std.testing.expect(std.mem.startsWith(u8, planned, base));
    try std.testing.expect(std.mem.indexOf(u8, planned, "## Current Plan") != null);
    // The plan keeps its own bytes, and the block says what to do with it.
    try std.testing.expect(std.mem.indexOf(u8, planned, "- [ ] ship it") != null);
    try std.testing.expect(std.mem.indexOf(u8, planned, "update_plan as you finish each step") != null);
    try std.testing.expect(std.mem.indexOf(u8, planned, "compacted run reads") != null);
}
