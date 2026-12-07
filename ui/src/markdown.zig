const std = @import("std");

/// What one piece of a turn is, as far as the pane can draw it.
pub const Kind = enum { text, heading, bullet, code };

/// A drawable piece: a paragraph of prose, a heading, a bullet, or a fenced block that must stay verbatim.
pub const Block = struct {
    kind: Kind,
    text: []const u8,
};

/// How many pieces one turn may become: a runaway answer is cut, not allowed to own the frame.
pub const max_blocks: usize = 120;

/// Split one turn's markdown into what the pane draws: fences become code, `#` a heading, `-` a bullet, prose loses its marks.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) ![]Block {
    var blocks: std.ArrayList(Block) = .empty;
    errdefer blocks.deinit(allocator);
    var prose: std.ArrayList(u8) = .empty;
    defer prose.deinit(allocator);
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    var fence: []const u8 = "";
    var in_code = false;

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (blocks.items.len >= max_blocks) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (in_code) {
            if (std.mem.startsWith(u8, trimmed, fence)) {
                try blocks.append(allocator, .{ .kind = .code, .text = try allocator.dupe(u8, std.mem.trimEnd(u8, code.items, "\n")) });
                code.clearRetainingCapacity();
                in_code = false;
                continue;
            }
            try code.appendSlice(allocator, line);
            try code.append(allocator, '\n');
            continue;
        }
        if (fenceOf(trimmed)) |mark| {
            try flush(allocator, &blocks, &prose);
            fence = mark;
            in_code = true;
            continue;
        }
        if (trimmed.len == 0) {
            try flush(allocator, &blocks, &prose);
            continue;
        }
        if (headingOf(trimmed)) |title| {
            try flush(allocator, &blocks, &prose);
            try blocks.append(allocator, .{ .kind = .heading, .text = try plainText(allocator, title) });
            continue;
        }
        if (bulletOf(trimmed)) |item| {
            try flush(allocator, &blocks, &prose);
            try blocks.append(allocator, .{ .kind = .bullet, .text = try std.fmt.allocPrint(allocator, "• {s}", .{try plainText(allocator, item)}) });
            continue;
        }
        if (prose.items.len > 0) try prose.append(allocator, '\n');
        try prose.appendSlice(allocator, try plainText(allocator, trimmed));
    }
    // A fence nobody closed is still the model's code: show it rather than swallow it.
    if (in_code and code.items.len > 0) {
        try blocks.append(allocator, .{ .kind = .code, .text = try allocator.dupe(u8, std.mem.trimEnd(u8, code.items, "\n")) });
    }
    try flush(allocator, &blocks, &prose);
    return blocks.toOwnedSlice(allocator);
}

fn flush(allocator: std.mem.Allocator, blocks: *std.ArrayList(Block), prose: *std.ArrayList(u8)) !void {
    if (prose.items.len == 0) return;
    try blocks.append(allocator, .{ .kind = .text, .text = try allocator.dupe(u8, prose.items) });
    prose.clearRetainingCapacity();
}

fn fenceOf(trimmed: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, trimmed, "```")) return "```";
    if (std.mem.startsWith(u8, trimmed, "~~~")) return "~~~";
    return null;
}

fn headingOf(trimmed: []const u8) ?[]const u8 {
    var hashes: usize = 0;
    while (hashes < trimmed.len and trimmed[hashes] == '#') hashes += 1;
    if (hashes == 0 or hashes > 6 or hashes >= trimmed.len or trimmed[hashes] != ' ') return null;
    return std.mem.trim(u8, trimmed[hashes..], " \t#");
}

fn bulletOf(trimmed: []const u8) ?[]const u8 {
    if (trimmed.len < 3) return null;
    const mark = trimmed[0];
    if (mark != '-' and mark != '*' and mark != '+') return null;
    if (trimmed[1] != ' ') return null;
    return std.mem.trimStart(u8, trimmed[2..], " ");
}

/// Prose keeps its words and loses the marks: `**bold**`, `__bold__` and `` `code` `` read as text in a label.
fn plainText(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == '`') continue;
        if (index + 1 < text.len and (text[index + 1] == byte) and (byte == '*' or byte == '_' or byte == '~')) {
            index += 1;
            continue;
        }
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

test "a fenced block becomes one code block with its fences gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "here is the code:\n\n```sh\nseq 1 3\n```\n");

    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqual(Kind.text, blocks[0].kind);
    try std.testing.expectEqualStrings("here is the code:", blocks[0].text);
    try std.testing.expectEqual(Kind.code, blocks[1].kind);
    try std.testing.expectEqualStrings("seq 1 3", blocks[1].text);
}

test "prose around a fence stays prose, and the code keeps its own marks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "before\n\n```\nconst x = a ** b; // `raw`\n```\n\nafter");

    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqualStrings("const x = a ** b; // `raw`", blocks[1].text);
    try std.testing.expectEqualStrings("after", blocks[2].text);
}

test "a heading loses its hashes and keeps its words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "## What changed\n\nnothing yet");

    try std.testing.expectEqual(Kind.heading, blocks[0].kind);
    try std.testing.expectEqualStrings("What changed", blocks[0].text);
    try std.testing.expectEqualStrings("nothing yet", blocks[1].text);
}

test "each bullet becomes its own block with a mark the pane can draw" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "- first\n- second\n\nplain");

    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqual(Kind.bullet, blocks[0].kind);
    try std.testing.expectEqualStrings("• first", blocks[0].text);
    try std.testing.expectEqualStrings("• second", blocks[1].text);
}

test "emphasis and inline code lose their marks in prose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "it is **bold**, __too__, and `code` here");

    try std.testing.expectEqualStrings("it is bold, too, and code here", blocks[0].text);
}

test "a turn with no markdown is one paragraph, line breaks kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "first line\nsecond line");

    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("first line\nsecond line", blocks[0].text);
}

test "a fence nobody closed still shows the model's code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const blocks = try parse(arena.allocator(), "try this:\n```\nzig build test");

    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqual(Kind.code, blocks[1].kind);
    try std.testing.expectEqualStrings("zig build test", blocks[1].text);
}
