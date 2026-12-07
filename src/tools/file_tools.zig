const std = @import("std");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");

/// The most bytes one read may answer with, so a huge file cannot swallow the context window.
pub const max_read_bytes: usize = 512 * 1024;

/// The most lines one read may answer with, and the ceiling `limit` is clamped to.
pub const max_lines: usize = 2000;

/// `read_file`: the file's text, one line window at a time, without leaving the agent's own process.
pub const ReadFile = struct {
    pub const name = "read_file";
    pub const description = "Read a file and return its text. `path` is resolved against the working directory; an absolute path is taken as it is. Use `offset` (0-indexed start line) and `limit` (max lines, 2000 default) to page through a long file: the answer says `total_lines`, so a cut read is never a mystery.";
    pub const parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"The file to read, relative to the working directory or absolute."},"offset":{"type":"integer","description":"The 0-indexed line to start from; 0 by default."},"limit":{"type":"integer","description":"The most lines to return, 1 to 2000; 2000 by default."}},"required":["path"]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool() tool.Tool {
        return .{ .ptr = undefined, .definition = definition, .invoke = invoke };
    }

    fn invoke(_: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const named = json.fieldText(document, "path");
        if (named.len == 0) return tool.fail(ctx.allocator, "\"path\" is required: name the file to read", .{});
        const path = try resolve(ctx.allocator, ctx, named);

        const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch
            return tool.fail(ctx.allocator, "there is no file at {s}; list the directory with the command tool first", .{path});
        if (stat.kind == .directory) return tool.fail(ctx.allocator, "{s} is a directory; name a file inside it", .{path});

        const body = readCapped(ctx, path) catch |err| switch (err) {
            error.ReadFailed => return tool.fail(ctx.allocator, "{s} could not be read", .{path}),
            error.OutOfMemory => return error.OutOfMemory,
        };

        const offset = json.fieldUsize(document, "offset", 0);
        const limit = @min(json.fieldUsize(document, "limit", max_lines), max_lines);
        const content = lineRange(body.bytes, offset, limit);
        const total = lineCount(body.bytes);
        const returned = lineCount(content);

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, writer);
        try writer.writeAll(",\"content\":");
        try std.json.Stringify.value(content, .{}, writer);
        try writer.print(
            ",\"total_lines\":{d},\"start_line\":{d},\"end_line\":{d},\"truncated\":{s},\"bytes\":{d}}}",
            .{ total, offset, offset + returned, if (body.cut) "true" else "false", body.bytes.len },
        );
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `write_file`: create or overwrite one file with the text the model wrote.
pub const WriteFile = struct {
    pub const name = "write_file";
    pub const description = "Create a file or replace its whole content. `path` is resolved against the working directory. A missing parent directory is an error unless `create_with_dir` is true. Use `text_replace` for a small edit instead of rewriting a whole file.";
    pub const parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"The file to write, relative to the working directory or absolute."},"content":{"type":"string","description":"The complete text the file should hold; an empty string truncates it."},"create_with_dir":{"type":"boolean","description":"Create missing parent directories first; false by default."}},"required":["path","content"]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool() tool.Tool {
        return .{ .ptr = undefined, .definition = definition, .invoke = invoke };
    }

    fn invoke(_: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const named = json.fieldText(document, "path");
        if (named.len == 0) return tool.fail(ctx.allocator, "\"path\" is required: name the file to write", .{});
        if (!json.hasField(document, "content")) return tool.fail(ctx.allocator, "\"content\" is required: send the text the file should hold (an empty string empties it)", .{});
        const content = json.fieldText(document, "content");
        const path = try resolve(ctx.allocator, ctx, named);

        const existed = blk: {
            _ = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch break :blk false;
            break :blk true;
        };
        if (json.fieldBool(document, "create_with_dir", false)) {
            if (std.fs.path.dirname(path)) |parent| {
                if (parent.len > 0) std.Io.Dir.cwd().createDirPath(ctx.io, parent) catch
                    return tool.fail(ctx.allocator, "the directory {s} could not be created", .{parent});
            }
        }
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = content }) catch |err|
            return tool.fail(ctx.allocator, "{s} could not be written ({s}); a missing directory needs create_with_dir", .{ path, @errorName(err) });

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, writer);
        try writer.print(",\"bytes\":{d},\"created\":{s}}}", .{ content.len, if (existed) "false" else "true" });
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `text_replace`: the surgical edit — one exact string for another, never a whole-file rewrite.
pub const TextReplace = struct {
    pub const name = "text_replace";
    pub const description = "Replace an exact string in one file. `old_str` must match the file byte for byte, including indentation; when it matches more than once the call is refused unless `replace_all` is true. Read the file first so the text is exactly what is on disk.";
    pub const parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"The file to edit, relative to the working directory or absolute."},"old_str":{"type":"string","description":"The exact text to find; it must appear byte for byte."},"new_str":{"type":"string","description":"The replacement text; an empty string deletes the match."},"replace_all":{"type":"boolean","description":"Replace every occurrence instead of refusing an ambiguous match; false by default."}},"required":["path","old_str","new_str"]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool() tool.Tool {
        return .{ .ptr = undefined, .definition = definition, .invoke = invoke };
    }

    fn invoke(_: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const named = json.fieldText(document, "path");
        if (named.len == 0) return tool.fail(ctx.allocator, "\"path\" is required: name the file to edit", .{});
        const old_str = json.fieldText(document, "old_str");
        if (old_str.len == 0) return tool.fail(ctx.allocator, "\"old_str\" is required: send the exact text to replace", .{});
        const new_str = json.fieldText(document, "new_str");
        const replace_all = json.fieldBool(document, "replace_all", false);
        const path = try resolve(ctx.allocator, ctx, named);

        const body = readCapped(ctx, path) catch |err| switch (err) {
            error.ReadFailed => return tool.fail(ctx.allocator, "{s} could not be read; check the path with read_file", .{path}),
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (body.cut) return tool.fail(ctx.allocator, "{s} is larger than {d} bytes; edit it with the command tool instead", .{ path, max_read_bytes });

        const matches = countMatches(body.bytes, old_str);
        if (matches == 0) return tool.fail(ctx.allocator, "{s} does not contain that text; read the file first and copy it exactly", .{path});
        if (matches > 1 and !replace_all) return tool.fail(ctx.allocator, "that text appears {d} times in {s}; add surrounding context or pass replace_all", .{ matches, path });

        var edited: std.ArrayList(u8) = .empty;
        errdefer edited.deinit(ctx.allocator);
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, body.bytes, at, old_str)) |found| {
            try edited.appendSlice(ctx.allocator, body.bytes[at..found]);
            try edited.appendSlice(ctx.allocator, new_str);
            at = found + old_str.len;
            if (!replace_all) break;
        }
        try edited.appendSlice(ctx.allocator, body.bytes[at..]);

        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = edited.items }) catch |err|
            return tool.fail(ctx.allocator, "{s} could not be written ({s})", .{ path, @errorName(err) });

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, writer);
        try writer.print(",\"replacements\":{d},\"bytes\":{d}}}", .{ if (replace_all) matches else 1, edited.items.len });
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `remove_file`: delete one file, or a directory only when the call says so.
pub const RemoveFile = struct {
    pub const name = "remove_file";
    pub const description = "Delete a file. A directory is refused unless `recursive` is true, which deletes everything inside it. The directory the run works in cannot be removed.";
    pub const parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"The file or directory to delete, relative to the working directory or absolute."},"recursive":{"type":"boolean","description":"Delete a directory and its contents; false by default, so a non-empty directory is refused."}},"required":["path"]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool() tool.Tool {
        return .{ .ptr = undefined, .definition = definition, .invoke = invoke };
    }

    fn invoke(_: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const named = json.fieldText(document, "path");
        if (named.len == 0) return tool.fail(ctx.allocator, "\"path\" is required: name what to delete", .{});
        // A model asking for "." means "clean up", and the answer to that is always no.
        if (std.mem.eql(u8, named, ".") or std.mem.eql(u8, named, "/") or (ctx.cwd.len > 0 and std.mem.eql(u8, named, ctx.cwd)))
            return tool.fail(ctx.allocator, "{s} is the directory the run works in; name the files inside it instead", .{named});
        const path = try resolve(ctx.allocator, ctx, named);

        const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch
            return tool.fail(ctx.allocator, "there is nothing at {s} to delete", .{path});
        const recursive = json.fieldBool(document, "recursive", false);
        switch (stat.kind) {
            .directory => {
                if (recursive) {
                    std.Io.Dir.cwd().deleteTree(ctx.io, path) catch |err|
                        return tool.fail(ctx.allocator, "{s} could not be deleted ({s})", .{ path, @errorName(err) });
                } else {
                    std.Io.Dir.cwd().deleteDir(ctx.io, path) catch |err|
                        return tool.fail(ctx.allocator, "{s} could not be deleted ({s}); a non-empty directory needs recursive", .{ path, @errorName(err) });
                }
            },
            else => std.Io.Dir.cwd().deleteFile(ctx.io, path) catch |err|
                return tool.fail(ctx.allocator, "{s} could not be deleted ({s})", .{ path, @errorName(err) }),
        }

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, writer);
        try writer.writeAll(",\"deleted\":true}");
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// The four tools a run exposes for working on files: read, write, replace inside, remove.
pub const all = [_]tool.Tool{ ReadFile.asTool(), WriteFile.asTool(), TextReplace.asTool(), RemoveFile.asTool() };

const Body = struct {
    bytes: []u8,
    cut: bool,
};

const ReadError = error{ ReadFailed, OutOfMemory };

/// A file's bytes, capped: a cut read keeps the prefix and says so instead of failing at the ceiling.
fn readCapped(ctx: tool.Context, path: []const u8) ReadError!Body {
    var file = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return error.ReadFailed;
    defer file.close(ctx.io);
    var bytes: std.ArrayList(u8) = .empty;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(ctx.io, &buffer);
    var cut = false;
    reader.interface.appendRemaining(ctx.allocator, &bytes, .limited(max_read_bytes)) catch |err| switch (err) {
        error.StreamTooLong => cut = true,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    return .{ .bytes = try bytes.toOwnedSlice(ctx.allocator), .cut = cut };
}

/// The file a call names: a relative path starts at the run's directory, an absolute one is taken as it is.
fn resolve(allocator: std.mem.Allocator, ctx: tool.Context, named: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(named) or ctx.cwd.len == 0) return named;
    return std.fs.path.join(allocator, &.{ ctx.cwd, named });
}

/// How many lines a body really holds: a trailing newline closes the last line instead of opening an empty one.
fn lineCount(body: []const u8) usize {
    if (body.len == 0) return 0;
    var count = std.mem.count(u8, body, "\n");
    if (body[body.len - 1] != '\n') count += 1;
    return count;
}

/// The bytes from line `offset` for at most `limit` lines, newline included, so a page is the file's own text.
fn lineRange(body: []const u8, offset: usize, limit: usize) []const u8 {
    var start: usize = 0;
    var skipped: usize = 0;
    while (skipped < offset) : (skipped += 1) {
        const next = std.mem.indexOfScalarPos(u8, body, start, '\n') orelse return body[body.len..];
        start = next + 1;
    }
    var end = start;
    var taken: usize = 0;
    while (taken < limit and end < body.len) : (taken += 1) {
        const next = std.mem.indexOfScalarPos(u8, body, end, '\n') orelse {
            end = body.len;
            break;
        };
        end = next + 1;
    }
    return body[start..end];
}

fn countMatches(body: []const u8, needle: []const u8) usize {
    var total: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, body, at, needle)) |found| {
        total += 1;
        at = found + needle.len;
    }
    return total;
}

const testing = std.testing;

const Workspace = struct {
    temporary: std.testing.TmpDir,
    dir: []u8,

    fn init(allocator: std.mem.Allocator) !Workspace {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        return .{ .temporary = temporary, .dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path}) };
    }

    fn deinit(self: *Workspace) void {
        self.temporary.cleanup();
    }

    fn context(self: Workspace, allocator: std.mem.Allocator, arguments: []const u8) tool.Context {
        return .{ .allocator = allocator, .io = testing.io, .call = .{ .name = "test", .arguments = arguments }, .cwd = self.dir };
    }

    fn write(self: Workspace, allocator: std.mem.Allocator, name: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.dir, name });
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(testing.io, parent);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
    }

    fn read(self: Workspace, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.dir, name });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(64 * 1024));
    }
};

test "read_file answers the line window a call asked for, and the whole file's line count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();
    try workspace.write(allocator, "notes.md", "alpha\nbeta\ngamma\ndelta\nepsilon\n");

    const page = try ReadFile.asTool().run(workspace.context(allocator, "{\"path\":\"notes.md\",\"offset\":1,\"limit\":2}"));
    try testing.expect(page.ok);
    const parsed = try json.parse(std.json.Value, allocator, page.output);
    const root = parsed.object;
    try testing.expectEqualStrings("beta\ngamma\n", root.get("content").?.string);
    // Five lines in the file, and the window really is lines 1..3.
    try testing.expectEqual(@as(i64, 5), root.get("total_lines").?.integer);
    try testing.expectEqual(@as(i64, 1), root.get("start_line").?.integer);
    try testing.expectEqual(@as(i64, 3), root.get("end_line").?.integer);
    try testing.expect(!root.get("truncated").?.bool);

    // A window past the end is empty, not an error: a paging agent stops when it reads nothing.
    const past = try ReadFile.asTool().run(workspace.context(allocator, "{\"path\":\"notes.md\",\"offset\":40}"));
    try testing.expect(past.ok);
    try testing.expectEqualStrings("", (try json.parse(std.json.Value, allocator, past.output)).object.get("content").?.string);
}

test "read_file says which path is missing and refuses a directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    const missing = try ReadFile.asTool().run(workspace.context(allocator, "{\"path\":\"nope.txt\"}"));
    try testing.expect(!missing.ok);
    try testing.expect(std.mem.indexOf(u8, missing.output, "nope.txt") != null);
    try testing.expect(std.mem.indexOf(u8, missing.output, "command") != null);

    const directory = try ReadFile.asTool().run(workspace.context(allocator, "{\"path\":\".\"}"));
    try testing.expect(!directory.ok);
    try testing.expect(std.mem.indexOf(u8, directory.output, "directory") != null);
}

test "write_file creates the file, then reports that it replaced one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    const first = try WriteFile.asTool().run(workspace.context(allocator, "{\"path\":\"hello.txt\",\"content\":\"first\\n\"}"));
    try testing.expect(first.ok);
    try testing.expect(std.mem.indexOf(u8, first.output, "\"created\":true") != null);
    try testing.expectEqualStrings("first\n", try workspace.read(allocator, "hello.txt"));

    const second = try WriteFile.asTool().run(workspace.context(allocator, "{\"path\":\"hello.txt\",\"content\":\"second\\n\"}"));
    try testing.expect(second.ok);
    try testing.expect(std.mem.indexOf(u8, second.output, "\"created\":false") != null);
    try testing.expectEqualStrings("second\n", try workspace.read(allocator, "hello.txt"));

    // A missing directory is the caller's to ask for, not a silent success or a crash.
    const nested = try WriteFile.asTool().run(workspace.context(allocator, "{\"path\":\"deep/dir/note.txt\",\"content\":\"x\"}"));
    try testing.expect(!nested.ok);
    try testing.expect(std.mem.indexOf(u8, nested.output, "create_with_dir") != null);

    const made = try WriteFile.asTool().run(workspace.context(allocator, "{\"path\":\"deep/dir/note.txt\",\"content\":\"x\",\"create_with_dir\":true}"));
    try testing.expect(made.ok);
    try testing.expectEqualStrings("x", try workspace.read(allocator, "deep/dir/note.txt"));

    // A call that forgets the text is refused rather than quietly emptying the file.
    const blank = try WriteFile.asTool().run(workspace.context(allocator, "{\"path\":\"hello.txt\"}"));
    try testing.expect(!blank.ok);
    try testing.expect(std.mem.indexOf(u8, blank.output, "content") != null);
}

test "text_replace edits one match, and refuses the ambiguous one until replace_all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();
    try workspace.write(allocator, "code.zig", "let a = 1;\nlet b = 2;\n");

    const one = try TextReplace.asTool().run(workspace.context(allocator, "{\"path\":\"code.zig\",\"old_str\":\"let b = 2;\",\"new_str\":\"let b = 3;\"}"));
    try testing.expect(one.ok);
    try testing.expect(std.mem.indexOf(u8, one.output, "\"replacements\":1") != null);
    try testing.expectEqualStrings("let a = 1;\nlet b = 3;\n", try workspace.read(allocator, "code.zig"));

    // The same text twice: the call is told why nothing changed, and the file is untouched.
    try workspace.write(allocator, "twice.txt", "same\nsame\n");
    const ambiguous = try TextReplace.asTool().run(workspace.context(allocator, "{\"path\":\"twice.txt\",\"old_str\":\"same\",\"new_str\":\"other\"}"));
    try testing.expect(!ambiguous.ok);
    try testing.expect(std.mem.indexOf(u8, ambiguous.output, "replace_all") != null);
    try testing.expectEqualStrings("same\nsame\n", try workspace.read(allocator, "twice.txt"));

    const every = try TextReplace.asTool().run(workspace.context(allocator, "{\"path\":\"twice.txt\",\"old_str\":\"same\",\"new_str\":\"other\",\"replace_all\":true}"));
    try testing.expect(every.ok);
    try testing.expectEqualStrings("other\nother\n", try workspace.read(allocator, "twice.txt"));

    const absent = try TextReplace.asTool().run(workspace.context(allocator, "{\"path\":\"twice.txt\",\"old_str\":\"not there\",\"new_str\":\"x\"}"));
    try testing.expect(!absent.ok);
    try testing.expect(std.mem.indexOf(u8, absent.output, "read the file first") != null);
}

test "remove_file deletes a file, and a directory only when the call says recursive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();
    try workspace.write(allocator, "gone.txt", "bye\n");
    try workspace.write(allocator, "keep/inside.txt", "kept\n");

    const file = try RemoveFile.asTool().run(workspace.context(allocator, "{\"path\":\"gone.txt\"}"));
    try testing.expect(file.ok);
    try testing.expect((std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(allocator, &.{ workspace.dir, "gone.txt" }), .{}) catch null) == null);

    // A directory with a file inside is not something a plain delete may throw away.
    const refused = try RemoveFile.asTool().run(workspace.context(allocator, "{\"path\":\"keep\"}"));
    try testing.expect(!refused.ok);
    try testing.expect(std.mem.indexOf(u8, refused.output, "recursive") != null);
    try testing.expectEqualStrings("kept\n", try workspace.read(allocator, "keep/inside.txt"));

    const cleared = try RemoveFile.asTool().run(workspace.context(allocator, "{\"path\":\"keep\",\"recursive\":true}"));
    try testing.expect(cleared.ok);
    try testing.expect((std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(allocator, &.{ workspace.dir, "keep" }), .{}) catch null) == null);

    // And the working directory itself is never a delete target.
    const here = try RemoveFile.asTool().run(workspace.context(allocator, "{\"path\":\".\"}"));
    try testing.expect(!here.ok);
    try testing.expect(std.mem.indexOf(u8, here.output, "works in") != null);
}
