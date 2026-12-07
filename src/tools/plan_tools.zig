const std = @import("std");
const tool = @import("../agent/tool.zig");
const json = @import("../json.zig");
const store_mod = @import("../session/store.zig");

/// The largest plan one call may write, so a plan cannot become a transcript of its own.
pub const max_plan_bytes: usize = 256 * 1024;

/// `get_plan`: the session's own checklist, for an agent that wants to read what it wrote.
pub const GetPlan = struct {
    store: *store_mod.Store,

    pub const name = "get_plan";
    pub const description = "Fetch this session's task plan as markdown. The plan is also re-injected into your system prompt before every step, so call this to verify it explicitly: before a text-replace edit with update_plan, after a compaction, or when you resume work you did not just do. Answers {\"empty\":true} when no plan exists yet — write one with update_plan when the task needs more than a couple of steps.";
    pub const parameters =
        \\{"type":"object","properties":{},"required":[]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool(self: *const GetPlan) tool.Tool {
        return .{ .ptr = @constCast(self), .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *const GetPlan = @ptrCast(@alignCast(ptr));
        if (ctx.session_id.len == 0) return tool.fail(ctx.allocator, "get_plan needs a session: run it inside a chat", .{});
        const plan = self.store.plan(ctx.allocator, ctx.session_id) catch
            return tool.fail(ctx.allocator, "the plan could not be read from the database", .{});
        if (plan.len == 0) return .{ .ok = true, .output = "{\"empty\":true}" };

        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        try out.writer.writeAll("{\"plan\":");
        try std.json.Stringify.value(plan, .{}, &out.writer);
        try out.writer.print(",\"bytes\":{d}}}", .{plan.len});
        return .{ .ok = true, .output = try out.toOwnedSlice() };
    }
};

/// `update_plan`: a full rewrite, or a surgical edit of one snippet — never an append behind the caller's back.
pub const UpdatePlan = struct {
    store: *store_mod.Store,

    pub const name = "update_plan";
    pub const description =
        \\`update_plan` writes this session's task plan — plain markdown with a `- [ ]` (todo) / `- [x]` (done) checklist. It has TWO modes; use ONE per call.
        \\
        \\Mode 1, full rewrite: pass `content`, the COMPLETE plan. It REPLACES the old one, so resend every finished item or that progress is lost.
        \\Mode 2, text replace: pass `old_text` and `new_text`. `old_text` must match the current plan exactly once; `replace_all` replaces every occurrence; an empty `new_text` deletes the match. Read the plan with get_plan first so the match is exact.
        \\
        \\## When to call
        \\- Before non-trivial work — three or more steps, more than one file, anything that may outlast this turn: write the full plan first.
        \\- Immediately after finishing each item: flip its checkbox with mode 2. Do not batch completions, and do not wait for the end of the task.
        \\- When something changes the approach — a discovery, a dead end, a new requirement: record it under Findings right away.
        \\- Before a long or risky step — a refactor, a migration, a wide test run: checkpoint the plan first.
        \\
        \\## Why it matters
        \\The plan is the SOURCE OF TRUTH for this session's progress. It is re-injected into your system prompt before every step, and it is kept when older transcript turns are dropped, so a resumed or compacted run reads the plan to know where it stands. If the plan and the conversation disagree, trust the plan. Write it as if the next reader has no memory of this conversation.
        \\
        \\## What a good plan holds
        \\- Goal: what done means, in one to three sentences, in the person's own words where they matter.
        \\- Constraints & Decisions: rules to follow and choices already made, with the reason, so they are not re-decided.
        \\- Steps: an ordered checklist; each item concrete — a file, a function, a command.
        \\- Current Focus: the one step in progress and the exact next action. This is what a resumed run reads first.
        \\- Findings & State: paths, ids, values, commands that work, dead ends and why they failed.
        \\- Files Touched: one line per file.
        \\- Blockers & Open Questions: anything unresolved.
        \\
        \\## Rules
        \\- Never delete or reword a `- [x]` item; it is the record of what is done. Add steps instead of renumbering.
        \\- Mark an item `[x]` only when it is verified — a build, a test, inspected output. Otherwise leave it open and say under Current Focus what remains.
        \\- A step that turned out wrong stays visible, struck through with the reason: `- [x] ~~step~~ (skipped: why)`.
        \\- Keep it dense: exact paths, names and commands, no filler, no pasted logs.
        \\- To close a finished plan, rewrite it with a final `# Plan complete` line and a two-sentence outcome.
        \\
        \\`content` is 1 byte to 256 KiB; an empty rewrite is rejected.
    ;
    pub const parameters =
        \\{"type":"object","properties":{"content":{"type":"string","description":"Mode 1: the complete markdown plan body, 1 byte to 256 KiB. Replaces the whole plan."},"old_text":{"type":"string","description":"Mode 2: the exact text to find in the current plan."},"new_text":{"type":"string","description":"Mode 2: the replacement text; empty deletes the match."},"replace_all":{"type":"boolean","description":"Mode 2: replace every occurrence instead of refusing an ambiguous match."}},"required":[]}
    ;
    pub const definition = tool.Definition{ .name = name, .description = description, .parameters = parameters };

    pub fn asTool(self: *const UpdatePlan) tool.Tool {
        return .{ .ptr = @constCast(self), .definition = definition, .invoke = invoke };
    }

    fn invoke(ptr: *anyopaque, ctx: tool.Context) anyerror!tool.Outcome {
        const self: *const UpdatePlan = @ptrCast(@alignCast(ptr));
        if (ctx.session_id.len == 0) return tool.fail(ctx.allocator, "update_plan needs a session: run it inside a chat", .{});
        const document = json.parse(std.json.Value, ctx.allocator, ctx.call.arguments) catch
            return tool.fail(ctx.allocator, "the arguments are not valid JSON", .{});
        const content = json.fieldText(document, "content");
        const old_text = json.fieldText(document, "old_text");
        const new_text = json.fieldText(document, "new_text");
        const replace_all = json.fieldBool(document, "replace_all", false);

        // A rewrite is the mode with a body; anything else is an edit of what is already stored.
        if (content.len > 0) {
            if (content.len > max_plan_bytes) return tool.fail(ctx.allocator, "that plan is {d} bytes; keep it under {d}", .{ content.len, max_plan_bytes });
            self.store.setPlan(ctx.session_id, content) catch
                return tool.fail(ctx.allocator, "the plan could not be written to the database", .{});
            return outcome(ctx.allocator, "rewrite", 1, content.len);
        }
        if (old_text.len == 0) return tool.fail(ctx.allocator, "send \"content\" for a full rewrite, or \"old_text\" plus \"new_text\" to edit one part of the plan", .{});

        const plan = self.store.plan(ctx.allocator, ctx.session_id) catch
            return tool.fail(ctx.allocator, "the plan could not be read from the database", .{});
        if (plan.len == 0) return tool.fail(ctx.allocator, "this session has no plan yet; write one with \"content\" first", .{});

        const matches = countMatches(plan, old_text);
        if (matches == 0) return tool.fail(ctx.allocator, "the plan does not contain that text; read it with get_plan and copy it exactly", .{});
        if (matches > 1 and !replace_all) return tool.fail(ctx.allocator, "that text appears {d} times in the plan; add surrounding context or pass replace_all", .{matches});

        var edited: std.ArrayList(u8) = .empty;
        errdefer edited.deinit(ctx.allocator);
        var at: usize = 0;
        while (at <= plan.len) {
            const found = std.mem.indexOfPos(u8, plan, at, old_text) orelse break;
            try edited.appendSlice(ctx.allocator, plan[at..found]);
            try edited.appendSlice(ctx.allocator, new_text);
            at = found + old_text.len;
            if (!replace_all) break;
        }
        try edited.appendSlice(ctx.allocator, plan[at..]);
        if (edited.items.len > max_plan_bytes) return tool.fail(ctx.allocator, "that edit makes the plan {d} bytes; keep it under {d}", .{ edited.items.len, max_plan_bytes });

        self.store.setPlan(ctx.session_id, edited.items) catch
            return tool.fail(ctx.allocator, "the plan could not be written to the database", .{});
        return outcome(ctx.allocator, "replace", if (replace_all) matches else 1, edited.items.len);
    }
};

fn outcome(allocator: std.mem.Allocator, mode: []const u8, replacements: usize, bytes: usize) !tool.Outcome {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"updated\":true,\"mode\":");
    try std.json.Stringify.value(mode, .{}, &out.writer);
    try out.writer.print(",\"replacements\":{d},\"bytes\":{d}}}", .{ replacements, bytes });
    return .{ .ok = true, .output = try out.toOwnedSlice() };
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

/// A store with one session in it, which is all the plan tools need to be told apart from the disk.
const Workspace = struct {
    fixture: store_mod.Fixture,
    store: store_mod.Store,

    // Heap-allocated so the store's `*database.Db` never points at a struct that moved.
    fn init(allocator: std.mem.Allocator) !*Workspace {
        const self = try allocator.create(Workspace);
        errdefer allocator.destroy(self);
        self.fixture = try store_mod.Fixture.init(allocator);
        errdefer self.fixture.deinit();
        self.store = self.fixture.store(allocator);
        try self.store.migrate();
        try self.store.insert(.{ .id = "s_1", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
        try self.store.insert(.{ .id = "s_2", .title = "t", .model = "m", .provider = "p", .created_at = 1, .updated_at = 1, .message_count = 0 });
        return self;
    }

    fn deinit(self: *Workspace) void {
        self.fixture.deinit();
    }

    fn context(_: *Workspace, allocator: std.mem.Allocator, session_id: []const u8, arguments: []const u8) tool.Context {
        return .{ .allocator = allocator, .io = testing.io, .call = .{ .name = "test", .arguments = arguments }, .session_id = session_id };
    }

    fn update(self: *Workspace) UpdatePlan {
        return .{ .store = &self.store };
    }

    fn get(self: *Workspace) GetPlan {
        return .{ .store = &self.store };
    }
};

test "update_plan stores a plan and get_plan reads the same bytes back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    // Nothing planned yet: an empty answer, not an error.
    const before = try workspace.get().asTool().run(workspace.context(allocator, "s_1", "{}"));
    try testing.expect(before.ok);
    try testing.expectEqualStrings("{\"empty\":true}", before.output);

    const written = try workspace.update().asTool().run(workspace.context(allocator, "s_1", "{\"content\":\"## Goal\\n- [ ] one\\n\"}"));
    try testing.expect(written.ok);
    try testing.expect(std.mem.indexOf(u8, written.output, "\"mode\":\"rewrite\"") != null);

    const read = try workspace.get().asTool().run(workspace.context(allocator, "s_1", "{}"));
    const plan = (try json.parse(std.json.Value, allocator, read.output)).object.get("plan").?.string;
    try testing.expectEqualStrings("## Goal\n- [ ] one\n", plan);

    // The plan belongs to that chat: the session beside it still has none.
    const other = try workspace.get().asTool().run(workspace.context(allocator, "s_2", "{}"));
    try testing.expectEqualStrings("{\"empty\":true}", other.output);
}

test "an update_plan edit flips one checkbox without resending the whole document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();
    const plan_text = "## Goal\n- [ ] step one\n- [ ] step two\n\n## Current Focus\nStep 1\n";
    _ = try workspace.update().asTool().run(workspace.context(allocator, "s_1", try std.fmt.allocPrint(allocator, "{{\"content\":{s}}}", .{try json.stringify(allocator, plan_text)})));

    const flipped = try workspace.update().asTool().run(workspace.context(
        allocator,
        "s_1",
        "{\"old_text\":\"- [ ] step one\",\"new_text\":\"- [x] step one\"}",
    ));
    try testing.expect(flipped.ok);
    try testing.expect(std.mem.indexOf(u8, flipped.output, "\"replacements\":1") != null);

    const read = (try json.parse(std.json.Value, allocator, (try workspace.get().asTool().run(workspace.context(allocator, "s_1", "{}"))).output)).object.get("plan").?.string;
    try testing.expect(std.mem.indexOf(u8, read, "- [x] step one") != null);
    // Everything the edit did not name is exactly as it was.
    try testing.expect(std.mem.indexOf(u8, read, "- [ ] step two") != null);
    try testing.expect(std.mem.indexOf(u8, read, "## Current Focus\nStep 1\n") != null);
}

test "an ambiguous or missing plan edit changes nothing and says why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();
    _ = try workspace.update().asTool().run(workspace.context(allocator, "s_1", "{\"content\":\"- [ ] same\\n- [ ] same\\n\"}"));

    const ambiguous = try workspace.update().asTool().run(workspace.context(allocator, "s_1", "{\"old_text\":\"same\",\"new_text\":\"done\"}"));
    try testing.expect(!ambiguous.ok);
    try testing.expect(std.mem.indexOf(u8, ambiguous.output, "replace_all") != null);

    const missing = try workspace.update().asTool().run(workspace.context(allocator, "s_1", "{\"old_text\":\"not in the plan\",\"new_text\":\"x\"}"));
    try testing.expect(!missing.ok);
    try testing.expect(std.mem.indexOf(u8, missing.output, "get_plan") != null);

    const unchanged = (try json.parse(std.json.Value, allocator, (try workspace.get().asTool().run(workspace.context(allocator, "s_1", "{}"))).output)).object.get("plan").?.string;
    try testing.expectEqualStrings("- [ ] same\n- [ ] same\n", unchanged);

    // Every occurrence at once, when the call says so.
    const every = try workspace.update().asTool().run(workspace.context(allocator, "s_1", "{\"old_text\":\"same\",\"new_text\":\"done\",\"replace_all\":true}"));
    try testing.expect(every.ok);
    try testing.expect(std.mem.indexOf(u8, every.output, "\"replacements\":2") != null);
}

test "the plan tools refuse a call that has no session to file the plan against" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = try Workspace.init(allocator);
    defer workspace.deinit();

    const unplanned = try workspace.update().asTool().run(workspace.context(allocator, "", "{\"content\":\"# Plan\"}"));
    try testing.expect(!unplanned.ok);
    try testing.expect(std.mem.indexOf(u8, unplanned.output, "session") != null);

    const unread = try workspace.get().asTool().run(workspace.context(allocator, "", "{}"));
    try testing.expect(!unread.ok);
    try testing.expect(std.mem.indexOf(u8, unread.output, "session") != null);
}
