// End-to-end: the REAL App driven headlessly against a stub backend (REST from memory, the stream a script).
const std = @import("std");
const glinlandui = @import("glinlandui");
const ui = @import("agent_pabrik_ui");

const App = ui.app.App;
const Driver = glinlandui.testing.Driver;
const api = ui.api;
const sse = ui.sse;

// evdev Enter, the code the field's submit gesture answers.
const key_enter: u32 = 28;
const picked_folder = "/tmp/demo-project";

/// A backend that answers from memory: one session, and a stream that plays a whole run.
const Stub = struct {
    id: []const u8 = "s_1",
    title: [64]u8 = [_]u8{0} ** 64,
    title_len: usize = 0,
    cwd: [128]u8 = [_]u8{0} ** 128,
    cwd_len: usize = 0,
    prompt: [256]u8 = [_]u8{0} ** 256,
    prompt_len: usize = 0,
    created: usize = 0,
    posts: usize = 0,
    opens: usize = 0,
    patches: usize = 0,
    patch_body: [512]u8 = [_]u8{0} ** 512,
    patch_len: usize = 0,
    model: [32]u8 = [_]u8{0} ** 32,
    model_len: usize = 0,
    io: std.Io = std.testing.io,
    armed: bool = false,
    finished: bool = false,
    stopped: bool = false,
    index: usize = 0,
    script_len: usize = 0,
    waited: usize = 0,
    events: [8]sse.Event = undefined,
    /// A second chat, so a switch has somewhere to go: older, another folder, another model.
    two: bool = false,
    alt_id: []const u8 = "s_2",
    alt_title: []const u8 = "other-project",
    alt_cwd: []const u8 = "/tmp/other-project",

    fn send(ctx: ?*anyopaque, arena: std.mem.Allocator, request: api.Request) api.Result {
        const self: *Stub = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, request.path, "/api/config")) {
            if (std.mem.eql(u8, request.method, "PATCH")) return self.patch(arena, request.body);
            return self.config(arena);
        }
        if (std.mem.eql(u8, request.path, "/api/tools")) {
            return .{ .status = 200, .body = "{\"tools\":[{\"name\":\"command\",\"description\":\"run one shell command\",\"parameters\":{}}]}" };
        }
        if (std.mem.eql(u8, request.path, "/api/sessions")) {
            if (std.mem.eql(u8, request.method, "POST")) return self.create(arena, request.body);
            return self.list(arena);
        }
        if (std.mem.startsWith(u8, request.path, "/api/sessions/")) {
            if (std.mem.endsWith(u8, request.path, "/messages")) return self.post(arena, request.body);
            if (std.mem.eql(u8, request.method, "PATCH")) return self.switchModel(arena, request.body);
            return self.show(arena, request.path);
        }
        return .{ .status = 404, .body = "{\"detail\":\"no such route\"}" };
    }

    /// What the backend says about itself, before and after a change.
    fn config(self: *Stub, arena: std.mem.Allocator) api.Result {
        const model = if (self.model_len > 0) self.model[0..self.model_len] else "gpt-4o-mini";
        const body = std.fmt.allocPrint(
            arena,
            "{{\"provider\":\"scripted\",\"model\":\"{s}\",\"base_url\":\"https://api.openai.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30,\"api_key_set\":false,\"models\":[\"gpt-4o-mini\",\"gpt-5\"],\"data_dir\":\"/tmp/data\",\"mcp\":{{\"http\":\"http://127.0.0.1:8791/mcp\",\"stdio\":\"agent-pabrik mcp\"}}}}",
            .{model},
        ) catch return .{ .status = 500 };
        return .{ .status = 200, .body = body };
    }

    /// This chat only: the model changes, the transcript does not.
    fn switchModel(self: *Stub, arena: std.mem.Allocator, body: []const u8) api.Result {
        const Asked = struct { model: []const u8 = "" };
        const asked = std.json.parseFromSliceLeaky(Asked, arena, body, .{ .allocate = .alloc_always }) catch
            return .{ .status = 400 };
        self.model_len = @min(asked.model.len, self.model.len);
        @memcpy(self.model[0..self.model_len], asked.model[0..self.model_len]);
        return .{ .status = 200, .body = self.sessionJson(arena) };
    }

    /// A settings change is recorded, and the same JSON comes back — which is what the pane redraws.
    fn patch(self: *Stub, arena: std.mem.Allocator, body: []const u8) api.Result {
        self.patches += 1;
        self.patch_len = @min(body.len, self.patch_body.len);
        @memcpy(self.patch_body[0..self.patch_len], body[0..self.patch_len]);
        const Asked = struct { model: []const u8 = "" };
        if (std.json.parseFromSliceLeaky(Asked, arena, body, .{ .allocate = .alloc_always })) |asked| {
            self.model_len = @min(asked.model.len, self.model.len);
            @memcpy(self.model[0..self.model_len], asked.model[0..self.model_len]);
        } else |_| {}
        return .{ .status = 200, .body = self.configJson(arena) };
    }

    fn configJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        const model = if (self.model_len > 0) self.model[0..self.model_len] else "gpt-4o-mini";
        return std.fmt.allocPrint(
            arena,
            "{{\"provider\":\"scripted\",\"model\":\"{s}\",\"base_url\":\"https://api.openai.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30,\"api_key_set\":true,\"models\":[\"gpt-4o-mini\",\"gpt-5\"],\"data_dir\":\"/tmp/data\",\"mcp\":{{\"http\":\"http://127.0.0.1:8791/mcp\",\"stdio\":\"agent-pabrik mcp\"}}}}",
            .{model},
        ) catch "";
    }

    fn titleText(self: *const Stub) []const u8 {
        return self.title[0..self.title_len];
    }

    fn modelText(self: *const Stub) []const u8 {
        return if (self.model_len > 0) self.model[0..self.model_len] else "gpt-4o-mini";
    }

    fn cwdText(self: *const Stub) []const u8 {
        return self.cwd[0..self.cwd_len];
    }

    fn promptText(self: *const Stub) []const u8 {
        return self.prompt[0..self.prompt_len];
    }

    fn list(self: *Stub, arena: std.mem.Allocator) api.Result {
        if (self.created == 0) return .{ .status = 200, .body = "{\"sessions\":[]}" };
        if (self.two) {
            const body = std.fmt.allocPrint(
                arena,
                "{{\"sessions\":[" ++
                    "{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"gpt-4o-mini\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":{d}}}," ++
                    "{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"gpt-5\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":2}}" ++
                    "]}}",
                .{
                    self.id,     self.titleText(), self.cwdText(), wallNow(),          self.index,
                    self.alt_id, self.alt_title,   self.alt_cwd,   wallNow() - 60_000,
                },
            ) catch return .{ .status = 500 };
            return .{ .status = 200, .body = body };
        }
        const body = std.fmt.allocPrint(
            arena,
            "{{\"sessions\":[{{\"id\":\"{s}\",\"title\":\"{s}\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":{d}}}]}}",
            .{ self.id, self.titleText(), self.cwdText(), wallNow(), self.index },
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
        self.posts += 1;
        return .{ .status = 202, .body = "{\"status\":\"running\"}" };
    }

    fn sessionJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(
            arena,
            "{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"{s}\",\"provider\":\"scripted\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":0}}",
            .{ self.id, self.titleText(), self.modelText(), self.cwdText(), wallNow() },
        ) catch "";
    }

    /// A chat's own backlog: the first is empty (its turns arrive on the stream), the second has history.
    fn show(self: *Stub, arena: std.mem.Allocator, path: []const u8) api.Result {
        if (self.two and std.mem.indexOf(u8, path, self.alt_id) != null) {
            const body = std.fmt.allocPrint(
                arena,
                "{{\"session\":{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"gpt-5\",\"provider\":\"scripted\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":2}}," ++
                    "\"messages\":[" ++
                    "{{\"role\":\"user\",\"content\":\"what is here\",\"tool_calls\":[],\"tool_call_id\":\"\",\"at_ms\":1}}," ++
                    "{{\"role\":\"assistant\",\"content\":\"the other chat's answer\",\"tool_calls\":[],\"tool_call_id\":\"\",\"at_ms\":2}}" ++
                    "]}}",
                .{ self.alt_id, self.alt_title, self.alt_cwd, wallNow() },
            ) catch return .{ .status = 500 };
            return .{ .status = 200, .body = body };
        }
        const body = std.fmt.allocPrint(arena, "{{\"session\":{s},\"messages\":[]}}", .{self.sessionJson(arena)}) catch
            return .{ .status = 500 };
        return .{ .status = 200, .body = body };
    }

    /// The stream an open chat watches: quiet until a prompt is posted, then it plays the whole run.
    fn nextEvent(self: *Stub) ?sse.Event {
        if (self.finished or self.stopped) return null;
        while (self.posts == 0) {
            if (self.stopped) return null;
            self.waited += 1;
            if (self.waited > 5_000) {
                self.finished = true;
                return null;
            }
            std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
        }
        if (!self.armed) {
            self.buildScript();
            self.armed = true;
            return self.events[0];
        }
        self.index += 1;
        if (self.index >= self.script_len) {
            self.finished = true;
            return null;
        }
        return self.events[self.index];
    }

    /// The run as the backend pushes it: ready, the user's turn, the call, its output, the answer, the end.
    fn buildScript(self: *Stub) void {
        var count: usize = 0;
        self.events[count] = .{ .kind = .ready };
        count += 1;
        self.events[count] = eventOf(.message, "user", self.promptText());
        count += 1;
        var call = eventOf(.message, "assistant", "Running it.");
        call.has_calls = true;
        call.tool_len = copyText(call.tool[0..], "command");
        call.args_len = copyText(call.args[0..], "{\"command\":\"pwd\"}");
        self.events[count] = call;
        count += 1;
        self.events[count] = eventOf(.message, "tool", wire_report);
        count += 1;
        self.events[count] = eventOf(.message, "assistant", "done: pwd");
        count += 1;
        self.events[count] = .{ .kind = .run_finished };
        self.events[count].status_len = copyText(&self.events[count].status, "finished");
        count += 1;
        self.script_len = count;
    }
};

/// What the backend's `command` tool answers with: the plain report the tool message carries.
const wire_report = "{\"ok\":true,\"exit_code\":0,\"output\":\"$ pwd\\n/tmp/demo-project\\n[exit 0]\\n\"}";

fn eventOf(kind: sse.Kind, role: []const u8, text: []const u8) sse.Event {
    var event: sse.Event = .{ .kind = kind };
    event.role_len = copyText(event.role[0..], role);
    event.text_len = copyText(event.text[0..], text);
    return event;
}

fn copyText(dst: []u8, text: []const u8) usize {
    const take = @min(text.len, dst.len);
    @memcpy(dst[0..take], text[0..take]);
    return take;
}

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
        .source = .{ .ctx = stub, .open_fn = openStub },
    });
    app.start();
    // page_allocator, not testing.allocator: the Clay arena is intentionally leaked for the process's life.
    var driver = try Driver.initOwned(std.heap.page_allocator, app, App.content);
    driver.host.theme = app.theme;
    try driver.start(.{ .width = 1080, .height = 760 });
    return .{ .app = app, .driver = driver };
}

fn openStub(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8) ?sse.Reader {
    const stub: *Stub = @ptrCast(@alignCast(ctx.?));
    stub.opens += 1;
    return .{ .ptr = stub, .next_fn = stubNext, .cancel_fn = stubClose, .close_fn = quietClose };
}

fn quietClose(_: *anyopaque) void {}

fn stubNext(ptr: *anyopaque) ?sse.Event {
    const stub: *Stub = @ptrCast(@alignCast(ptr));
    return stub.nextEvent();
}

fn stubClose(ptr: *anyopaque) void {
    const stub: *Stub = @ptrCast(@alignCast(ptr));
    stub.stopped = true;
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

test "typing a prompt and pressing Enter runs the agent, and the stream fills the transcript" {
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
    // The window opened the chat's event stream exactly once, and every line came from it.
    try std.testing.expectEqual(@as(usize, 1), stub.opens);
    try std.testing.expectEqual(@as(usize, 5), booted.app.vm.linesView().len);
    try std.testing.expectEqual(ui.view_model.Role.user, booted.app.vm.linesView()[0].role);
    try std.testing.expectEqual(ui.view_model.Role.assistant, booted.app.vm.linesView()[1].role);
    try std.testing.expectEqual(ui.view_model.Role.tool, booted.app.vm.linesView()[2].role);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.linesView()[3].text, "[exit 0]") != null);

    try std.testing.expect(booted.driver.hasText("done: pwd"));
    try std.testing.expect(booted.driver.hasText("tool"));
    // The run ended, so the field is usable again and the draft was taken.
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

test "settings shows what the backend uses, and saving sends the change" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The pane reports the backend's own values, its MCP entry points and its tool registry.
    try std.testing.expect(booted.app.vm.settings.open);
    try std.testing.expect(booted.driver.hasText("gpt-4o-mini"));
    try std.testing.expect(booted.driver.hasText("HTTP   http://127.0.0.1:8791/mcp"));
    try std.testing.expect(booted.driver.hasText("stdio   agent-pabrik mcp"));
    try std.testing.expect(booted.driver.hasText("command — run one shell command"));

    // The key field is write-only, so it starts empty and what is typed there is what is sent.
    try booted.driver.click("settings.api_key");
    try booted.driver.typeText("sk-test");
    try booted.driver.click("app.settings.save");
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "sk-test") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"provider\":\"scripted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "saved") != null);
}

test "the settings JSON can be applied, and a model chip switches only this chat" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The box holds the whole document, indented so it can be read — and pasted back.
    const document = booted.app.vm.settings.jsonText();
    try std.testing.expect(std.mem.indexOf(u8, document, "\"provider\": \"scripted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"gpt-5\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\n") != null);

    // The JSON section lives at the bottom of the pane, so the form is scrolled to it first.
    glinlandui.components.scroll.scrollBy("app.settings.form", 0, 4_000);
    booted.driver.frame();
    try booted.driver.click("app.settings.apply_json");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.patches);
    try std.testing.expectEqual(@as(usize, 2), booted.app.vm.settings.modelsView().len);

    // Closing the pane brings the conversation back, with one chip per model.
    try booted.driver.click("app.settings.close");
    try settle(booted.app, &booted.driver);
    // One chip per model, and the second one is what switches this chat.
    try std.testing.expect(booted.driver.exists("app.models"));
    try std.testing.expect(booted.driver.box("app.model.1") != null);

    try booted.driver.click("app.model.1");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.showingModel());
}

test "picking another chat names it at once and swaps the transcript when it lands" {
    var stub = Stub{ .two = true };
    stub.title_len = copyText(stub.title[0..], "demo-project");
    stub.cwd_len = copyText(stub.cwd[0..], picked_folder);
    stub.created = 1;
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 2), booted.app.vm.chats.len);
    try std.testing.expectEqualStrings("demo-project", booted.app.vm.showing_title);

    // The row already knows the chat, so the header is right in the frame after the click, chip included.
    try booted.driver.click("app.chat.1");
    booted.driver.frame();
    try std.testing.expect(booted.driver.hasText("other-project"));
    try std.testing.expect(!booted.driver.hasText("No chat open"));
    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.showingModel());

    // The transcript follows when the read lands, and the event stream moved with the chat.
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.app.vm.isLoading());
    try std.testing.expect(booted.driver.hasText("the other chat's answer"));
    try std.testing.expectEqual(@as(usize, 2), stub.opens);
}

test "a settings form the backend would refuse is refused in the pane, and Revert undoes a draft" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.app.vm.settings.dirty);

    // Something the backend would answer 422 to is caught here, and nothing is sent.
    try booted.driver.click("settings.max_steps");
    try booted.driver.typeText("x");
    try std.testing.expect(booted.app.vm.settings.dirty);
    try booted.driver.click("app.settings.save");
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 0), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "max steps") != null);

    // Revert throws the draft away and shows the backend's own value again.
    try booted.driver.click("app.settings.reload");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("8", booted.app.vm.settings.stepsText());
    try std.testing.expect(!booted.app.vm.settings.dirty);
}

test "a backend that is not there says so, and the field is not stuck" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    // The first frames read the list and the settings; the swap below is what the test is about.
    try settle(booted.app, &booted.driver);

    // A transport that refuses every call, as a backend that never started would.
    booted.app.vm.transport = .{ .send_fn = api.sendOffline };
    booted.app.vm.reload();
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(ui.view_model.Status.failed, booted.app.vm.status);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.noticeText(), "offline transport") != null);
    try std.testing.expect(!booted.app.vm.busy());
}
