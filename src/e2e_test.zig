// End-to-end: the REAL App, driven headlessly against a stub backend, asserted on the frame it produced.
const std = @import("std");
const glinlandui = @import("glinlandui");
const ui = @import("agent_pabrik_ui");

const App = ui.app.App;
const Driver = glinlandui.testing.Driver;
const api = ui.api;

// evdev Enter, the code the field's submit gesture answers.
const key_enter: u32 = 28;
const picked_folder = "/tmp/demo-project";

/// A backend that answers from memory: one session, and a run whose transcript grows over four reads.
const Stub = struct {
    id: []const u8 = "s_1",
    title: [64]u8 = [_]u8{0} ** 64,
    title_len: usize = 0,
    cwd: [128]u8 = [_]u8{0} ** 128,
    cwd_len: usize = 0,
    prompt: [256]u8 = [_]u8{0} ** 256,
    prompt_len: usize = 0,
    created: usize = 0,
    reads: usize = 0,
    posts: usize = 0,

    fn send(ctx: ?*anyopaque, arena: std.mem.Allocator, request: api.Request) api.Result {
        const self: *Stub = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, request.path, "/api/sessions")) {
            if (std.mem.eql(u8, request.method, "POST")) return self.create(arena, request.body);
            return self.list(arena);
        }
        if (std.mem.startsWith(u8, request.path, "/api/sessions/")) {
            if (std.mem.endsWith(u8, request.path, "/messages")) return self.post(arena, request.body);
            return self.show(arena);
        }
        return .{ .status = 404, .body = "{\"detail\":\"no such route\"}" };
    }

    fn titleText(self: *const Stub) []const u8 {
        return self.title[0..self.title_len];
    }

    fn cwdText(self: *const Stub) []const u8 {
        return self.cwd[0..self.cwd_len];
    }

    fn promptText(self: *const Stub) []const u8 {
        return self.prompt[0..self.prompt_len];
    }

    fn list(self: *Stub, arena: std.mem.Allocator) api.Result {
        if (self.created == 0) return .{ .status = 200, .body = "{\"sessions\":[]}" };
        const body = std.fmt.allocPrint(
            arena,
            "{{\"sessions\":[{{\"id\":\"{s}\",\"title\":\"{s}\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":{d}}}]}}",
            .{ self.id, self.titleText(), self.cwdText(), wallNow(), self.reads },
        ) catch return .{ .status = 500 };
        return .{ .status = 200, .body = body };
    }

    fn create(self: *Stub, arena: std.mem.Allocator, body: []const u8) api.Result {
        const Asked = struct { title: []const u8 = "", cwd: []const u8 = "" };
        const asked = std.json.parseFromSliceLeaky(Asked, arena, body, .{ .allocate = .alloc_always }) catch
            return .{ .status = 400 };
        self.title_len = @min(asked.title.len, self.title.len);
        @memcpy(self.title[0..self.title_len], asked.title[0..self.title_len]);
        self.cwd_len = @min(asked.cwd.len, self.cwd.len);
        @memcpy(self.cwd[0..self.cwd_len], asked.cwd[0..self.cwd_len]);
        self.created += 1;
        return .{ .status = 201, .body = self.sessionJson(arena) };
    }

    fn post(self: *Stub, arena: std.mem.Allocator, body: []const u8) api.Result {
        const Asked = struct { content: []const u8 = "" };
        const asked = std.json.parseFromSliceLeaky(Asked, arena, body, .{ .allocate = .alloc_always }) catch
            return .{ .status = 400 };
        self.prompt_len = @min(asked.content.len, self.prompt.len);
        @memcpy(self.prompt[0..self.prompt_len], asked.content[0..self.prompt_len]);
        self.reads = 0;
        self.posts += 1;
        return .{ .status = 202, .body = "{\"status\":\"running\"}" };
    }

    fn sessionJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(
            arena,
            "{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"gpt-4o-mini\",\"provider\":\"scripted\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":{d}}}",
            .{ self.id, self.titleText(), self.cwdText(), wallNow(), self.reads },
        ) catch "";
    }

    /// The run as it arrives: the prompt, then the tool call, then its output, then the answer.
    fn show(self: *Stub, arena: std.mem.Allocator) api.Result {
        self.reads += 1;
        var body: std.Io.Writer.Allocating = .init(arena);
        const writer = &body.writer;
        write(writer, "{\"session\":") catch return .{ .status = 500 };
        write(writer, self.sessionJson(arena)) catch return .{ .status = 500 };
        write(writer, ",\"messages\":[{\"role\":\"user\",\"content\":\"") catch return .{ .status = 500 };
        write(writer, self.promptText()) catch return .{ .status = 500 };
        write(writer, "\",\"tool_calls\":[]}") catch return .{ .status = 500 };
        if (self.reads >= 2) {
            write(writer, ",{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"name\":\"command\",\"arguments\":\"{\\\"command\\\":\\\"") catch return .{ .status = 500 };
            write(writer, self.promptText()) catch return .{ .status = 500 };
            write(writer, "\\\"}\"}]}") catch return .{ .status = 500 };
        }
        if (self.reads >= 3) {
            write(writer, ",{\"role\":\"tool\",\"content\":\"") catch return .{ .status = 500 };
            write(writer, wire_report) catch return .{ .status = 500 };
            write(writer, "\",\"tool_call_id\":\"c1\",\"tool_calls\":[]}") catch return .{ .status = 500 };
        }
        if (self.reads >= 4) {
            write(writer, ",{\"role\":\"assistant\",\"content\":\"done: ") catch return .{ .status = 500 };
            write(writer, self.promptText()) catch return .{ .status = 500 };
            write(writer, "\",\"tool_calls\":[]}") catch return .{ .status = 500 };
        }
        write(writer, "]}") catch return .{ .status = 500 };
        return .{ .status = 200, .body = body.written() };
    }

    fn write(writer: *std.Io.Writer, text: []const u8) !void {
        try writer.writeAll(text);
    }
};

/// What the backend's `command` tool answers with, as JSON inside a JSON string.
const wire_report = "{\\\"ok\\\":true,\\\"exit_code\\\":0,\\\"output\\\":\\\"$ pwd\\\\n/tmp/demo-project\\\\n[exit 0]\\\\n\\\"}";

fn wallNow() i64 {
    return ui.view_model.wallMs(std.testing.io);
}

/// The folder a test's New chat picks, so the suite never opens a dialog.
fn pickFixed(_: ?*anyopaque, allocator: std.mem.Allocator) ?[]const u8 {
    return allocator.dupe(u8, picked_folder) catch null;
}

const Booted = struct {
    app: *App,
    driver: Driver,
};

fn boot(stub: *Stub) !Booted {
    const app = try App.init(std.heap.page_allocator, std.testing.io, .{
        .transport = .{ .ctx = stub, .send_fn = Stub.send },
        .dialogs = .{ .ctx = stub, .pick_fn = pickFixed },
    });
    app.start();
    // page_allocator, not testing.allocator: the Clay arena is intentionally leaked for the process's life.
    var driver = try Driver.initOwned(std.heap.page_allocator, app, App.content);
    driver.host.theme = app.theme;
    try driver.start(.{ .width = 1080, .height = 760 });
    return .{ .app = app, .driver = driver };
}

/// Run frames until no call is in flight, the way the window's pump does.
fn settle(app: *App, driver: *Driver) !void {
    var spent: usize = 0;
    while (app.vm.busy()) : (spent += 1) {
        if (spent > 20_000) return error.NeverSettled;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        driver.frame();
    }
    driver.frame();
}

test "an empty backend leaves the window with an empty sidebar and a hint" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();

    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(ui.view_model.Status.idle, booted.app.vm.status);
    try std.testing.expectEqual(@as(usize, 0), booted.app.vm.chats.len);
    try std.testing.expect(booted.driver.hasText("New chat"));
    try std.testing.expect(booted.driver.hasText("No chat open"));
}

test "new chat picks a folder, lists the chat, and opens it" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.created);
    try std.testing.expectEqualStrings(picked_folder, stub.cwdText());
    try std.testing.expectEqual(@as(usize, 1), booted.app.vm.chats.len);
    // The chat is titled after its folder, and the header shows the folder it works in.
    try std.testing.expect(booted.driver.hasText("demo-project"));
    try std.testing.expectEqualStrings(picked_folder, booted.app.vm.showing_cwd);
}

test "typing a prompt and pressing Enter runs the agent, and the transcript arrives by polling" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);

    try booted.driver.typeText("pwd");
    try std.testing.expectEqualStrings("pwd", booted.app.vm.draftText());
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.posts);
    try std.testing.expectEqualStrings("pwd", stub.promptText());
    // The poll saw the tool call, the tool's output and the answer, and stopped when the turn ended.
    try std.testing.expect(stub.reads >= 4);
    try std.testing.expectEqual(@as(usize, 4), booted.app.vm.lines.len);
    try std.testing.expectEqual(ui.view_model.Role.user, booted.app.vm.lines[0].role);
    try std.testing.expectEqual(ui.view_model.Role.tool, booted.app.vm.lines[2].role);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.lines[2].text, "[exit 0]") != null);

    try std.testing.expect(booted.driver.hasText("done: pwd"));
    try std.testing.expect(booted.driver.hasText("tool"));
    // The turn ended, so the field is usable again and the draft was taken.
    try std.testing.expect(!booted.app.vm.busy());
    try std.testing.expectEqualStrings("", booted.app.vm.draftText());
}

test "the window is a sidebar beside the conversation, with the composer underneath" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    const sidebar = booted.driver.box("app.sidebar").?;
    const main = booted.driver.box("app.main").?;
    const transcript = booted.driver.box("app.transcript").?;
    const composer = booted.driver.box("app.composer").?;

    // The sidebar takes its 268 points and the conversation takes the rest, left to right.
    try std.testing.expectApproxEqAbs(@as(f32, 268), sidebar.width, 1);
    try std.testing.expect(main.x >= sidebar.x + sidebar.width);
    try std.testing.expect(main.width > sidebar.width);
    // The composer sits under the transcript, and the transcript is the pane that grows.
    try std.testing.expect(composer.y >= transcript.y + transcript.height);
    try std.testing.expect(transcript.height > 200);
}

test "a backend that is not there says so, and the field is not stuck" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();

    // A transport that refuses every call, as a backend that never started would.
    booted.app.vm.transport = .{ .send_fn = api.sendOffline };
    booted.app.vm.reload();
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(ui.view_model.Status.failed, booted.app.vm.status);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.noticeText(), "offline transport") != null);
    try std.testing.expect(!booted.app.vm.busy());
}
