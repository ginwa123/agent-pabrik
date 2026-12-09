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
    patch_body: [4096]u8 = [_]u8{0} ** 4096,
    patch_len: usize = 0,
    model: [32]u8 = [_]u8{0} ** 32,
    model_len: usize = 0,
    /// The key the last settings change carried, kept write-only: the document never spells one out.
    key: [64]u8 = [_]u8{0} ** 64,
    key_len: usize = 0,
    /// The reasoning knobs the last settings change carried: a real backend hands them back in its document.
    effort: [16]u8 = [_]u8{0} ** 16,
    effort_len: usize = 0,
    thinking_mode: [8]u8 = [_]u8{0} ** 8,
    thinking_mode_len: usize = 0,
    budget: u32 = 0,
    /// The document an older config answered with: the default model names nothing the list carries.
    stray_default: bool = false,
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
    /// The backend says the run is over, even though the last thing in the chat is the person's own turn.
    open_turn: bool = false,
    /// The backend could not write its config file: a save is live, but not durable.
    unwritable: bool = false,
    /// The model refused the call: the stream carries the reason as an error turn, then a failed end.
    refused: bool = false,
    /// How many connection tests the pane asked for, and with which agent.
    tested: usize = 0,
    /// The agents a save last sent, echoed back like a real backend: what the pane reads after its own write.
    agents_body: [4096]u8 = [_]u8{0} ** 4096,
    agents_len: usize = 0,
    /// A run is still going when the script ends, so the window stays in its working state.
    still_running: bool = false,
    /// A second turn while the first runs is kept by the backend rather than started now.
    queued: bool = false,
    /// The transcript carries one line with no space in it: the case that used to widen the whole pane.
    long_line: bool = false,
    /// The chat's backlog is long and tall: the case that used to squeeze the composer off the bottom.
    tall: bool = false,
    /// The chat's last answer came with the model's thinking above it: the case the pane must show, dimmed.
    thought: bool = false,
    /// The agent's answer is markdown: a heading, bullets and a fenced block the pane must draw, not spell out.
    markdown: bool = false,
    /// The agent's answer is one long paragraph: the case where a pane too narrow has to wrap, not cut.
    long_text: bool = false,

    fn send(ctx: ?*anyopaque, arena: std.mem.Allocator, request: api.Request) api.Result {
        const self: *Stub = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, request.path, "/api/config")) {
            if (std.mem.eql(u8, request.method, "PATCH")) return self.patch(arena, request.body);
            return self.config(arena);
        }
        if (std.mem.eql(u8, request.path, "/api/config/test")) {
            self.tested += 1;
            return .{ .status = 200, .body = "{\"ok\":true,\"agent\":\"gpt-4o-mini\",\"message\":\"ok\"}" };
        }
        if (std.mem.eql(u8, request.path, "/api/tools")) {
            return .{ .status = 200, .body = "{\"tools\":[{\"name\":\"command\",\"description\":\"run one shell command\",\"parameters\":{}}]}" };
        }
        if (std.mem.eql(u8, request.path, "/api/sessions")) {
            if (std.mem.eql(u8, request.method, "POST")) return self.create(arena, request.body);
            return self.list(arena);
        }
        if (std.mem.startsWith(u8, request.path, "/api/sessions/")) {
            if (std.mem.endsWith(u8, request.path, "/run") and std.mem.eql(u8, request.method, "DELETE")) {
                self.stopped = true;
                return .{ .status = 200, .body = "{\"cancelled\":true}" };
            }
            if (std.mem.endsWith(u8, request.path, "/messages")) return self.post(arena, request.body);
            if (std.mem.eql(u8, request.method, "PATCH")) return self.switchModel(arena, request.body);
            return self.show(arena, request.path);
        }
        return .{ .status = 404, .body = "{\"detail\":\"no such route\"}" };
    }

    /// What the backend says about itself, before and after a change.
    fn config(self: *Stub, arena: std.mem.Allocator) api.Result {
        return .{ .status = 200, .body = self.settingsBody(arena, false) };
    }

    /// The document, plus whether the backend could write its file: a save that could not still answers 200.
    fn settingsBody(self: *Stub, arena: std.mem.Allocator, with_provider: bool) []const u8 {
        const document = self.documentJson(arena, with_provider);
        if (!self.unwritable) return document;
        return std.fmt.allocPrint(arena, "{s},\"persisted\":false}}", .{document[0 .. document.len - 1]}) catch document;
    }

    /// The settings document: the default model, every model a chat may pick, and the key each one holds.
    fn documentJson(self: *Stub, arena: std.mem.Allocator, with_provider: bool) []const u8 {
        // `stray_default` is what an older config answered: the default names a model the list does not carry.
        const entries = if (self.stray_default)
            std.fmt.allocPrint(
                arena,
                "\"researcher\":{{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30}},\"worker\":{{\"provider\":\"anthropic\",\"model\":\"claude-sonnet-4-5\",\"base_url\":\"https://api.anthropic.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30}}",
                .{},
            ) catch ""
        else
            std.fmt.allocPrint(
                arena,
                "\"gpt-4o-mini\":{{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\",\"api_key\":\"sk-stored\",\"max_steps\":8,\"shell_timeout_sec\":30,\"api_key_set\":true{s}}},\"gpt-5\":{{\"provider\":\"anthropic\",\"model\":\"claude-sonnet-4-5\",\"base_url\":\"https://api.anthropic.com/v1\",\"max_steps\":8,\"shell_timeout_sec\":30,\"api_key_set\":false}}",
                .{self.knobsJson(arena)},
            ) catch "";
        return std.fmt.allocPrint(
            arena,
            "{{{s}\"model\":\"{s}\",\"agents\":{{{s}}},\"data_dir\":\"/tmp/data\",\"mcp\":{{\"http\":\"http://127.0.0.1:8791/mcp\",\"stdio\":\"agent-pabrik mcp\"}}}}",
            .{ if (with_provider) "\"provider\":\"scripted\"," else "", self.modelText(), entries },
        ) catch "";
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
        const Asked = struct {
            model: []const u8 = "",
            api_key: []const u8 = "",
            agents: ?std.json.Value = null,
        };
        if (std.json.parseFromSliceLeaky(Asked, arena, body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true })) |asked| {
            if (asked.agents) |agents| {
                var written = std.Io.Writer.fixed(&self.agents_body);
                std.json.Stringify.value(agents, .{}, &written) catch {};
                self.agents_len = written.end;
            }
            self.model_len = @min(asked.model.len, self.model.len);
            @memcpy(self.model[0..self.model_len], asked.model[0..self.model_len]);
            // A key is write-only: the backend keeps it, and a change that names none keeps the one it has.
            if (asked.api_key.len > 0) self.keepKey(asked.api_key);
            // The form saves a whole document, so the key it typed sits under the model it was typed for.
            if (asked.agents) |agents| {
                if (agents == .object) {
                    var entries = agents.object.iterator();
                    while (entries.next()) |item| {
                        if (item.value_ptr.* != .object) continue;
                        // Only the entry the form edits carries the knobs this stub hands back.
                        if (std.mem.eql(u8, item.key_ptr.*, self.modelText())) self.keepKnobs(item.value_ptr.object);
                        const key = item.value_ptr.object.get("api_key") orelse continue;
                        if (key != .string or key.string.len == 0) continue;
                        self.keepKey(key.string);
                    }
                }
            }
        } else |_| {}
        return .{ .status = 200, .body = self.configJson(arena) };
    }

    fn keepKey(self: *Stub, text: []const u8) void {
        self.key_len = @min(text.len, self.key.len);
        @memcpy(self.key[0..self.key_len], text[0..self.key_len]);
    }

    /// The reasoning knobs the last save carried, kept the way a real backend keeps them per entry.
    fn keepKnobs(self: *Stub, entry: std.json.ObjectMap) void {
        const effort = entry.get("reasoning_effort") orelse std.json.Value{ .string = "" };
        self.effort_len = if (effort == .string) @min(effort.string.len, self.effort.len) else 0;
        if (effort == .string) @memcpy(self.effort[0..self.effort_len], effort.string[0..self.effort_len]);
        const thinking = entry.get("thinking") orelse std.json.Value{ .string = "" };
        self.thinking_mode_len = if (thinking == .string) @min(thinking.string.len, self.thinking_mode.len) else 0;
        if (thinking == .string) @memcpy(self.thinking_mode[0..self.thinking_mode_len], thinking.string[0..self.thinking_mode_len]);
        const budget = entry.get("thinking_budget") orelse std.json.Value{ .integer = 0 };
        self.budget = if (budget == .integer and budget.integer > 0) @intCast(budget.integer) else 0;
    }

    /// The knobs as a document spells them: each only when the entry names one.
    fn knobsJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        if (self.effort_len > 0) out.writer.print(",\"reasoning_effort\":\"{s}\"", .{self.effort[0..self.effort_len]}) catch return "";
        if (self.thinking_mode_len > 0) out.writer.print(",\"thinking\":\"{s}\"", .{self.thinking_mode[0..self.thinking_mode_len]}) catch return "";
        if (self.budget > 0) out.writer.print(",\"thinking_budget\":{d}", .{self.budget}) catch return "";
        return out.toOwnedSlice() catch "";
    }

    fn configJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        return self.settingsBody(arena, true);
    }

    /// The key the last settings change carried, so a test can say what the backend really received.
    fn keyText(self: *const Stub) []const u8 {
        return self.key[0..self.key_len];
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
        const status = if (self.queued and self.posts > 1) "queued" else "running";
        const answer = std.fmt.allocPrint(arena, "{{\"status\":\"{s}\"}}", .{status}) catch "{\"status\":\"running\"}";
        return .{ .status = 202, .body = answer };
    }

    /// A backlog of forty turns whose every line has nowhere to break: the pane behind this one was taller than the window.
    fn tallTranscript(self: *Stub, arena: std.mem.Allocator) []const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        out.writer.writeAll("{\"session\":") catch return "{}";
        out.writer.writeAll(self.sessionJson(arena)) catch return "{}";
        out.writer.writeAll(",\"messages\":[") catch return "{}";
        var index: usize = 0;
        while (index < 40) : (index += 1) {
            if (index > 0) out.writer.writeByte(',') catch return "{}";
            const role: []const u8 = if (index % 2 == 0) "user" else "assistant";
            out.writer.print("{{\"role\":\"{s}\",\"content\":\"{s}\",\"tool_calls\":[],\"tool_call_id\":\"\",\"at_ms\":{d}}}", .{ role, long_token, index + 1 }) catch return "{}";
        }
        out.writer.writeAll("]}") catch return "{}";
        return out.toOwnedSlice() catch "{}";
    }

    fn sessionJson(self: *Stub, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(
            arena,
            "{{\"id\":\"{s}\",\"title\":\"{s}\",\"model\":\"{s}\",\"provider\":\"scripted\",\"cwd\":\"{s}\",\"created_at\":1,\"updated_at\":{d},\"message_count\":0,\"running\":false}}",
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
        // The chat's own turn, with no answer after it: the transcript alone cannot say whether the run is over.
        if (self.open_turn) {
            const body = std.fmt.allocPrint(
                arena,
                "{{\"session\":{s},\"messages\":[" ++
                    "{{\"role\":\"user\",\"content\":\"haii\",\"tool_calls\":[],\"tool_call_id\":\"\",\"at_ms\":1}}" ++
                    "]}}",
                .{self.sessionJson(arena)},
            ) catch return .{ .status = 500 };
            return .{ .status = 200, .body = body };
        }
        if (self.thought) {
            const body = std.fmt.allocPrint(
                arena,
                "{{\"session\":{s},\"messages\":[" ++
                    "{{\"role\":\"user\",\"content\":\"where am I\",\"at_ms\":1}}," ++
                    "{{\"role\":\"assistant\",\"content\":\"pwd is /tmp/demo-project\",\"reasoning\":\"{s}\",\"at_ms\":2}}]}}",
                .{ self.sessionJson(arena), thought_text },
            ) catch return .{ .status = 500 };
            return .{ .status = 200, .body = body };
        }
        if (self.tall) return .{ .status = 200, .body = self.tallTranscript(arena) };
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
        if (self.refused) {
            self.events[count] = eventOf(.message, "user", self.promptText());
            count += 1;
            self.events[count] = eventOf(.message, "error", refused_reason);
            count += 1;
            self.events[count] = .{ .kind = .run_finished };
            self.events[count].status_len = copyText(&self.events[count].status, "failed");
            self.events[count].text_len = copyText(&self.events[count].text, refused_reason);
            count += 1;
            self.script_len = count;
            return;
        }
        self.events[count] = eventOf(.message, "user", self.promptText());
        count += 1;
        if (self.long_line) {
            self.events[count] = eventOf(.message, "assistant", long_token);
            count += 1;
        }
        var call = eventOf(.message, "assistant", "Running it.");
        call.has_calls = true;
        call.tool_len = copyText(call.tool[0..], "command");
        call.args_len = copyText(call.args[0..], "{\"command\":\"pwd\"}");
        call.call_id_len = copyText(call.call_id[0..], "call_1");
        self.events[count] = call;
        count += 1;
        self.events[count] = eventOf(.message, "tool", wire_report);
        self.events[count].call_id_len = copyText(self.events[count].call_id[0..], "call_1");
        count += 1;
        const answer: []const u8 = if (self.markdown) markdown_answer else if (self.long_text) long_answer else "done: pwd";
        self.events[count] = eventOf(.message, "assistant", answer);
        if (self.thought) self.events[count].reasoning_len = copyText(self.events[count].reasoning[0..], thought_text);
        count += 1;
        if (!self.still_running) {
            self.events[count] = .{ .kind = .run_finished };
            self.events[count].status_len = copyText(&self.events[count].status, "finished");
            count += 1;
        }
        self.script_len = count;
    }
};

/// One 1400-character run with no space in it: a JSON blob or a shell command as it really arrives.
const long_token = "abcdefghij" ** 140;

/// What the vendor said when it refused the call: the reason a chat has to show instead of silence.
const refused_reason = "the model call failed — 400: Model hulll isn't included in OpenCode Go";

/// What the model said to itself before answering: a reasoning model's own words, shown above the answer.
const thought_text = "I should check the folder first.";

/// What the backend's `command` tool answers with: the plain report the tool message carries.
const wire_report = "{\"ok\":true,\"exit_code\":0,\"output\":\"$ pwd\\n/tmp/demo-project\\n[exit 0]\\n\"}";

/// A model's answer as it really arrives: a heading, bullets and a fenced block, all still wearing their marks.
const markdown_answer = "## What changed\n\n- the tool line is flat\n- the answer is parsed\n\n```sh\nseq 1 3\n```\n\nDone.";

/// One paragraph with no line breaks: only the pane's own wrapping can keep it inside the window.
const long_answer = "This answer is one long paragraph of ordinary prose, with spaces in all the usual places, so that a narrow pane has to wrap it onto another line instead of running past its right edge and being cut.";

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

/// Run a fixed number of frames: a chat whose run never ends cannot wait for idle.
fn pump(driver: *Driver, frames: usize) void {
    var index: usize = 0;
    while (index < frames) : (index += 1) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        driver.frame();
    }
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

/// Run frames until the pane's auto-save has landed: the debounce is driven by the test, not waited out.
fn settleAutosave(app: *App, driver: *Driver) !void {
    var spent: usize = 0;
    while (app.vm.settingsAwaiting()) : (spent += 1) {
        if (spent > 20_000) return error.NeverSettled;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        driver.frame();
    }
    try settle(app, driver);
}

test "an empty backend leaves the window with an empty sidebar and a hint" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();

    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(ui.view_model.Status.idle, booted.app.vm.status);
    try std.testing.expectEqual(@as(usize, 0), booted.app.vm.chats.len);
    try std.testing.expect(booted.driver.hasText("No chat open"));
    // An empty sidebar still offers the two things a person needs there, and the pane says how to start.
    try std.testing.expect(booted.driver.exists("app.newchat"));
    try std.testing.expect(booted.driver.exists("app.settings"));
    try std.testing.expect(booted.driver.hasText("Press + in the sidebar to start a chat: it picks the folder the agent works in."));
}

test "a new chat and the settings are icon buttons at the top of the sidebar" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    const plus = booted.driver.box("app.newchat").?;
    const settings = booted.driver.box("app.settings").?;
    const sidebar = booted.driver.box("app.sidebar").?;

    // Two squares, side by side, with the app's name to their left — not two rows of a form.
    try std.testing.expect(plus.width <= 32 and plus.height <= 32);
    try std.testing.expect(settings.x >= plus.x + plus.width);
    try std.testing.expect(plus.y < sidebar.y + 60);
    try std.testing.expect(booted.driver.hasText("+"));
    try std.testing.expect(booted.driver.hasText("≡"));

    // The plus still opens a chat: the icon is a button, not decoration.
    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.created);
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
    // Four lines: the person, the turn that asked, the one tool line it produced, and the answer.
    try std.testing.expectEqual(@as(usize, 4), booted.app.vm.linesView().len);
    try std.testing.expectEqual(ui.view_model.Role.user, booted.app.vm.linesView()[0].role);
    try std.testing.expectEqual(ui.view_model.Role.assistant, booted.app.vm.linesView()[1].role);
    try std.testing.expectEqual(ui.view_model.Role.tool, booted.app.vm.linesView()[2].role);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.linesView()[2].text, "[exit 0]") != null);

    try std.testing.expect(booted.driver.hasText("done: pwd"));
    try std.testing.expect(booted.driver.hasText("tool"));
    // The run ended, so the field is usable again and the draft was taken.
    try std.testing.expect(!booted.app.vm.busy());
    try std.testing.expectEqualStrings("", booted.app.vm.draftText());
}

test "an answer wider than the pane wraps instead of being cut" {
    var stub = Stub{ .long_text = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("pwd");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);
    // The window a narrow screen would give it.
    try booted.driver.resize(560, 760);
    try settle(booted.app, &booted.driver);

    const lines = booted.app.vm.linesView();
    const answer = lines[lines.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, answer.text, long_answer[0..40]) != null);
    // The raw answer has no breaks of its own: whatever lines are drawn, the pane made them.
    try std.testing.expect(std.mem.indexOfScalar(u8, answer.text, '\n') == null);

    const block = booted.driver.box("app.line.block.3.0").?;
    const transcript = booted.driver.box("app.transcript").?;
    try std.testing.expect(block.height > 20);
    try std.testing.expect(block.x + block.width <= transcript.x + transcript.width);
}

test "a tool call and its report are one line the head folds" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("pwd");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    // One line carries both halves: the call it asked for and the report that came back, not two entries.
    const lines = booted.app.vm.linesView();
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    const tool_line = lines[2];
    try std.testing.expectEqual(ui.view_model.Role.tool, tool_line.role);
    try std.testing.expectEqual(ui.view_model.ToolStatus.ok, tool_line.status);
    try std.testing.expectEqualStrings("command · pwd", tool_line.headline);
    try std.testing.expectEqualStrings("exit 0", tool_line.note);
    try std.testing.expect(std.mem.indexOf(u8, tool_line.text, "[exit 0]") != null);
    try std.testing.expect(!tool_line.awaiting);

    // Folded by default: the head is the whole story, and the count says what a click would give back.
    try std.testing.expect(!tool_line.expanded);
    try std.testing.expect(!booted.driver.hasText("$ pwd"));
    try std.testing.expect(booted.driver.hasText("3 lines · show"));

    // The report is parsed, not dumped: the numbers are words, the envelope is gone.
    try std.testing.expect(booted.driver.hasText("exit 0"));
    try std.testing.expect(!booted.driver.hasText("exit_code"));
    try std.testing.expect(!booted.driver.hasText("output_bytes"));

    // A click on the head opens the output, and the head offers to hide it again.
    try booted.driver.click("app.line.tool.2");
    // Opening a fold keeps the reader where they were: it never asks the pane to jump to the bottom.
    try std.testing.expectEqual(@as(u8, 0), booted.app.vm.scroll_frames);
    try settle(booted.app, &booted.driver);
    try std.testing.expect(booted.app.vm.linesView()[2].expanded);
    try std.testing.expect(booted.driver.hasText("$ pwd"));
    try std.testing.expect(booted.driver.hasText("hide"));

    // And the same click folds it away.
    try booted.driver.click("app.line.tool.2");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.app.vm.linesView()[2].expanded);
    try std.testing.expect(!booted.driver.hasText("$ pwd"));
}

test "a markdown answer is drawn as blocks, not spelled out as marks" {
    var stub = Stub{ .markdown = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("pwd");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    const answer = booted.app.vm.linesView()[3];
    try std.testing.expectEqual(ui.view_model.Role.assistant, answer.role);
    // The raw turn is kept for tests; what the pane draws is the parsed blocks.
    try std.testing.expectEqualStrings(markdown_answer, answer.text);
    try std.testing.expect(answer.blocks.len >= 4);
    try std.testing.expectEqual(ui.markdown.Kind.heading, answer.blocks[0].kind);
    try std.testing.expectEqualStrings("What changed", answer.blocks[0].text);
    try std.testing.expectEqual(ui.markdown.Kind.bullet, answer.blocks[1].kind);
    try std.testing.expectEqualStrings("• the tool line is flat", answer.blocks[1].text);
    try std.testing.expectEqual(ui.markdown.Kind.code, answer.blocks[3].kind);
    try std.testing.expectEqualStrings("seq 1 3", answer.blocks[3].text);

    // What a person sees: the heading, the bullets and the code, with no fence and no hashes.
    try std.testing.expect(booted.driver.hasText("What changed"));
    try std.testing.expect(booted.driver.hasText("• the tool line is flat"));
    try std.testing.expect(booted.driver.hasText("seq 1 3"));
    try std.testing.expect(!booted.driver.hasText("##"));
    try std.testing.expect(!booted.driver.hasText("```"));
}

test "a run the model refused says why in the chat instead of going quiet" {
    var stub = Stub{ .refused = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("hai");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.posts);
    // The person's turn, then the reason: two lines, and the second one is the failure itself.
    try std.testing.expectEqual(@as(usize, 2), booted.app.vm.linesView().len);
    try std.testing.expectEqual(ui.view_model.Role.user, booted.app.vm.linesView()[0].role);
    try std.testing.expectEqual(ui.view_model.Role.@"error", booted.app.vm.linesView()[1].role);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.linesView()[1].text, "OpenCode Go") != null);
    try std.testing.expect(booted.driver.hasText(refused_reason));
    // The run is over, so the composer is usable again rather than waiting for an answer that never came.
    try std.testing.expect(!booted.app.vm.busy());
}

test "a reply that thought shows its reasoning above the answer" {
    var stub = Stub{ .thought = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.chat.0");
    try settle(booted.app, &booted.driver);

    // The thinking and the answer are one row, and the trace starts folded: it is context, not the answer.
    const lines = booted.app.vm.linesView();
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqual(ui.view_model.Role.assistant, lines[1].role);
    try std.testing.expectEqualStrings(thought_text, lines[1].reasoning);
    try std.testing.expectEqualStrings("pwd is /tmp/demo-project", lines[1].text);
    try std.testing.expect(!lines[1].show_thinking);
    try std.testing.expect(booted.driver.hasText("thinking"));
    try std.testing.expect(booted.driver.hasText("1 line · show"));
    try std.testing.expect(!booted.driver.hasText(thought_text));
    try std.testing.expect(booted.driver.hasText("pwd is /tmp/demo-project"));

    // One click opens it, and the head offers to put it away again.
    try booted.driver.click("app.line.thinking.1");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(booted.driver.hasText(thought_text));
    try std.testing.expect(booted.driver.hasText("hide"));
}

test "a run that thinks shows the reasoning the stream carried" {
    var stub = Stub{ .thought = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("pwd");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    const lines = booted.app.vm.linesView();
    const answer = lines[lines.len - 1];
    try std.testing.expectEqual(ui.view_model.Role.assistant, answer.role);
    try std.testing.expectEqualStrings("done: pwd", answer.text);
    try std.testing.expectEqualStrings(thought_text, answer.reasoning);
    // The stream's trace is kept, and folded: the chat shows the answer, not the monologue.
    try std.testing.expect(!booted.driver.hasText(thought_text));
    try std.testing.expect(booted.driver.hasText("thinking"));
}

test "a thinking trace opens and folds with one click, without moving the pane" {
    var stub = Stub{ .thought = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.chat.0");
    try settle(booted.app, &booted.driver);

    // It starts folded, and the head says how much it is holding in.
    try std.testing.expect(!booted.driver.hasText(thought_text));
    try std.testing.expect(booted.driver.hasText("1 line · show"));

    try booted.driver.click("app.line.thinking.1");
    try std.testing.expectEqual(@as(u8, 0), booted.app.vm.scroll_frames);
    try settle(booted.app, &booted.driver);
    try std.testing.expect(booted.driver.hasText(thought_text));
    try std.testing.expect(booted.driver.hasText("hide"));
    // Only the trace opens: the answer it belongs to stays on screen.
    try std.testing.expect(booted.driver.hasText("pwd is /tmp/demo-project"));

    try booted.driver.click("app.line.thinking.1");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.driver.hasText(thought_text));
}

test "typing while the agent works keeps the turn for the next run, with the button still there" {
    var stub = Stub{ .still_running = true, .queued = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);

    try booted.driver.typeText("one");
    _ = try booted.driver.key(key_enter);
    pump(&booted.driver, 60);
    try std.testing.expectEqual(@as(usize, 1), stub.posts);
    try std.testing.expect(booted.app.vm.running);
    // The button is disabled only while the field is empty — a working agent does not take the pen away.
    try std.testing.expectEqualStrings("", booted.app.vm.draftText());
    try std.testing.expect(!booted.app.vm.canSend());

    try booted.driver.typeText("two");
    try std.testing.expect(booted.app.vm.canSend());
    _ = try booted.driver.key(key_enter);
    pump(&booted.driver, 60);

    // The turn left the field, reached the backend, and the window says what happened to it.
    try std.testing.expectEqual(@as(usize, 2), stub.posts);
    try std.testing.expectEqualStrings("", booted.app.vm.draftText());
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.noticeText(), "queued") != null);
    const frame_box = booted.driver.box("app.root").?;
    const send = booted.driver.box("app.send").?;
    try std.testing.expect(send.x + send.width <= frame_box.x + frame_box.width);
}

test "a line with no space in it cannot push the Send button out of the window" {
    var stub = Stub{ .long_line = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("go");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);

    // The row stops at the pane's edge even when its text has nowhere to break.
    const line = booted.driver.box("app.line.0").?;
    try std.testing.expect(line.x + line.width <= 1080);
    // And the composer is whole: the field and the button both fit in the window.
    const frame_box = booted.driver.box("app.root").?;
    const send = booted.driver.box("app.send").?;
    try std.testing.expect(send.width > 0);
    try std.testing.expect(send.x + send.width <= frame_box.x + frame_box.width);
}

test "a long chat cannot squeeze the composer out of the window" {
    var stub = Stub{ .tall = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);

    const frame_box = booted.driver.box("app.root").?;
    const transcript = booted.driver.box("app.transcript").?;
    const composer = booted.driver.box("app.composer").?;
    const send = booted.driver.box("app.send").?;

    // The pane scrolls inside its own band, the composer keeps its height, and both stay in the window.
    try std.testing.expect(transcript.height > 100);
    try std.testing.expect(composer.height > 0);
    try std.testing.expect(composer.y >= transcript.y + transcript.height);
    try std.testing.expect(composer.y + composer.height <= frame_box.y + frame_box.height);
    try std.testing.expect(send.height > 0);
    try std.testing.expect(send.y + send.height <= frame_box.y + frame_box.height);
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

/// Click one settings field: the rail picks the card it lives on, then the click lands on the field itself.
fn clickField(booted: anytype, id: []const u8) !void {
    const card: usize = if (std.mem.startsWith(u8, id, "settings.api_key") or std.mem.startsWith(u8, id, "settings.base_url"))
        1
    else if (std.mem.startsWith(u8, id, "settings.max_steps") or std.mem.startsWith(u8, id, "settings.reasoning_effort"))
        2
    else if (std.mem.startsWith(u8, id, "settings.thinking"))
        3
    else
        0;
    var buffer: [40]u8 = undefined;
    const rail = std.fmt.bufPrint(&buffer, "app.settings.rail.{d}", .{card}) catch return;
    try booted.driver.click(rail);
    booted.driver.frame();
    try booted.driver.click(id);
}

test "settings shows what the backend uses, and an edit saves itself after the pause" {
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
    // There is no Save button: the head reports what the save is doing instead.
    try std.testing.expect(!booted.driver.exists("app.settings.save"));

    // The key field is write-only, so it starts empty; nothing leaves until the typing pauses.
    try booted.driver.click("app.settings.rail.1");
    booted.driver.frame();
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-test");
    try std.testing.expectEqual(@as(usize, 0), stub.patches);
    try std.testing.expectEqual(ui.view_model.SaveState.pending, booted.app.vm.settings.saveState());

    // The pause: the debounce elapsed, so the coalesced change leaves in one PATCH.
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "sk-test") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"provider\":\"openai\"") != null);
    try std.testing.expect(!booted.app.vm.settings.dirty);
    try std.testing.expectEqual(ui.view_model.SaveState.idle, booted.app.vm.settings.saveState());
}

test "the thinking knobs are set from the settings form and reach the backend" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The pane names the knobs, so a person can find them without reading the JSON face.
    try booted.driver.click("app.settings.rail.2");
    booted.driver.frame();
    try std.testing.expect(booted.driver.hasText("Reasoning effort"));
    try booted.driver.click("app.settings.rail.3");
    booted.driver.frame();
    try std.testing.expect(booted.driver.hasText("Thinking"));

    // The effort, typed where the pane says it goes, is what the backend is asked to save.
    booted.app.vm.settings.debounce_ms = 0;
    try clickField(&booted, "settings.reasoning_effort");
    try booted.driver.typeText("high");
    try std.testing.expectEqualStrings("high", booted.app.vm.settings.effortText());
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"reasoning_effort\":\"high\"") != null);

    // The switch and the budget are the Anthropic half: both ride in the same document.
    try booted.driver.click("app.settings.rail.3");
    booted.driver.frame();
    try clickField(&booted, "settings.thinking");
    try booted.driver.typeText("on");
    try std.testing.expectEqualStrings("on", booted.app.vm.settings.thinkingText());
    try clickField(&booted, "settings.thinking_budget");
    try booted.driver.typeText("8192");
    try std.testing.expectEqualStrings("8192", booted.app.vm.settings.budgetText());
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"thinking\":\"on\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"thinking_budget\":8192") != null);
}

test "the effort chips offer what the model publishes, and a typed value still wins" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.settings.rail.2");
    booted.driver.frame();

    // The entry is an ordinary chat-completions model, so the segments are the four every reasoning vendor takes.
    try std.testing.expect(booted.driver.exists("app.settings.effort.0"));
    try std.testing.expect(booted.driver.exists("app.settings.effort.2"));

    booted.app.vm.settings.debounce_ms = 0;
    try booted.driver.click("app.settings.effort.2");
    try std.testing.expectEqualStrings("high", booted.app.vm.settings.effortText());
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"reasoning_effort\":\"high\"") != null);

    // The chips are a shortcut, not a gate: a value no catalog lists is typed straight into the field and saved.
    try clickField(&booted, "settings.reasoning_effort");
    try booted.driver.typeText("x");
    try std.testing.expectEqualStrings("highx", booted.app.vm.settings.effortText());
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"reasoning_effort\":\"highx\"") != null);
}

test "an agent is named by its key and asks a model of its own" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The pane shows both halves: the name a chat picks, and the model that name asks.
    try std.testing.expect(booted.driver.hasText("Nama agent"));
    try std.testing.expect(booted.driver.hasText("Model"));
    try std.testing.expectEqualStrings("gpt-4o-mini", booted.app.vm.settings.vendorModelText());

    // Two agents may share one model, so the model is a field of its own: a save states it, and the name is untouched.
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.setSettingsValue(.vendor_model, "deepseek-v4.1-flash");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);

    const body = stub.patch_body[0..stub.patch_len];
    try std.testing.expect(std.mem.indexOf(u8, body, "\"gpt-4o-mini\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"provider\":\"openai\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"deepseek-v4.1-flash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-4o-mini\",\"agents\"") != null);
}

test "the settings JSON is a face of its own, and the agent picker switches this chat" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The head switches the pane between the form and the document the form is.
    try std.testing.expect(booted.driver.hasText("Form"));
    try booted.driver.click("app.settings.json_mode");
    booted.driver.frame();
    try std.testing.expectEqual(ui.view_model.SettingsMode.json, booted.app.vm.settings.mode);

    // The box holds the whole document, indented so it can be read — and pasted back.
    const document = booted.app.vm.settings.jsonText();
    try std.testing.expect(std.mem.indexOf(u8, document, "\"model\": \"gpt-4o-mini\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"gpt-5\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\n") != null);
    // Each model keeps its own vendor, endpoint and key in the document — and no view flag rides along.
    try std.testing.expect(std.mem.indexOf(u8, document, "\"provider\": \"anthropic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "claude-sonnet-4-5") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"api_key\": \"sk-stored\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "api_key_set") == null);

    // A document that is not JSON never leaves the window, and the head says so.
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.setJsonValue("{not json");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 0), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "not a JSON") != null);
    try std.testing.expectEqual(ui.view_model.SaveState.invalid, booted.app.vm.settings.saveState());
    try std.testing.expect(booted.driver.hasText("tidak tersimpan"));

    // One that is: the same pause sends what the document names.
    booted.app.vm.setJsonValue("{\"model\":\"gpt-5\"}");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "gpt-5") != null);

    // Closing the pane brings the conversation back, with the picker on the header.
    try booted.driver.click("app.settings.close");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(booted.driver.exists("app.picker"));
    try std.testing.expect(!booted.driver.exists("app.models"));

    // One click opens the card, and the row under the pointer is this chat's new model.
    try booted.driver.click("app.picker");
    booted.driver.frame();
    try std.testing.expect(booted.app.vm.picker_open);
    // Each row says which vendor it dials, so two models on two vendors are told apart.
    try std.testing.expect(booted.driver.hasText("openai"));
    try std.testing.expect(booted.driver.hasText("anthropic"));
    const row = booted.driver.box("app.picker.list.2").?;
    const frame_box = booted.driver.box("app.root").?;
    // The menu grows upward from the composer, so the row is inside the window rather than under its edge.
    try std.testing.expect(row.y + row.height <= frame_box.y + frame_box.height);
    try booted.driver.click("app.picker.list.2");
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.showingModel());
    try std.testing.expect(!booted.app.vm.picker_open);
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

test "clicking a chat row closes the settings pane, even the chat that is already open" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(booted.app.vm.settings.open);
    // Drawn, not merely remembered: the text commands are the current frame's.
    try std.testing.expect(booted.driver.hasText("Settings"));

    // The sidebar decides what the pane shows, so a click on a chat is also the way out of the settings.
    try booted.driver.click("app.chat.0");
    booted.driver.frame();
    try std.testing.expect(!booted.app.vm.settings.open);
    try std.testing.expect(!booted.driver.hasText("Settings"));
    try std.testing.expect(!booted.driver.hasText("JSON"));
    try std.testing.expect(booted.driver.exists("app.composer"));
}

test "a key typed into the form survives the save that it causes" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    booted.app.vm.settings.debounce_ms = 0;

    // Half a key, then the pause that saves it.
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-te");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "sk-te") != null);
    // The backend never sends a key back, so the box must still hold what the person typed.
    try std.testing.expectEqualStrings("sk-te", booted.app.vm.settings.keyText());

    // The rest of the key, typed after that save, reaches the backend as one whole key.
    try booted.driver.typeText("-rest");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "sk-te-rest") != null);
}

test "a draft the backend would refuse is never sent, and Reload brings the form back" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.app.vm.settings.dirty);

    // Something the backend would answer 422 to is caught here, and nothing is sent.
    booted.app.vm.settings.debounce_ms = 0;
    try clickField(&booted, "settings.max_steps");
    try booted.driver.typeText("x");
    try std.testing.expect(booted.app.vm.settings.dirty);
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 0), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "max steps") != null);
    try std.testing.expectEqual(ui.view_model.SaveState.invalid, booted.app.vm.settings.saveState());
    try std.testing.expect(booted.driver.exists("app.settings.reload"));

    // Reload throws the draft away and shows the backend's own value again.
    try booted.driver.click("app.settings.reload");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("8", booted.app.vm.settings.stepsText());
    try std.testing.expect(!booted.app.vm.settings.dirty);
    try std.testing.expectEqual(ui.view_model.SaveState.idle, booted.app.vm.settings.saveState());
}

test "a key stays stored in the backend and is never echoed when the settings are opened again" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    // Set the key on the model the form shows.
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-live");
    try std.testing.expectEqualStrings("sk-live", booted.app.vm.settings.keyText());
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("sk-live", stub.keyText());

    // Another chat: the pane goes away, and its second read must not lose what the backend holds.
    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try std.testing.expect(!booted.app.vm.settings.open);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The backend never sends a key back, so the pane shows the key it typed for this model instead of blinking empty.
    try std.testing.expect(booted.app.vm.settings.open);
    try std.testing.expectEqualStrings("sk-live", booted.app.vm.settings.keyText());
    try std.testing.expectEqualStrings("sk-live", stub.keyText());
    try std.testing.expect(booted.driver.hasText("sk-live"));
}

test "a settings read that lands while a key is being typed does not eat it" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    // Type half a key, then ask the pane to read the backend again before the pause saves anything.
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-li");
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The read that lands on top of the draft leaves the box exactly as the person left it.
    try std.testing.expectEqualStrings("sk-li", booted.app.vm.settings.keyText());
    try std.testing.expect(booted.app.vm.settings.dirty);
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("sk-li", stub.keyText());
}

test "the JSON face shows exactly what the form holds, key included" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    // A key typed in the form is the one thing the backend never echoes — so the JSON face must carry it itself.
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-live");
    try std.testing.expectEqualStrings("sk-live", booted.app.vm.settings.keyText());

    try booted.driver.click("app.settings.json_mode");
    booted.driver.frame();
    const document = booted.app.vm.settings.jsonText();
    try std.testing.expect(std.mem.indexOf(u8, document, "\"provider\": \"openai\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"base_url\": \"https://api.openai.com/v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"max_steps\": 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"api_key\": \"sk-live\"") != null);

    // And back: the form still holds the key and the values the document showed.
    try booted.driver.click("app.settings.form_mode");
    booted.driver.frame();
    try std.testing.expectEqualStrings("sk-live", booted.app.vm.settings.keyText());
    try std.testing.expectEqualStrings("8", booted.app.vm.settings.stepsText());

    // A key pasted into a document is what the form shows when the face switches back.
    try booted.driver.click("app.settings.json_mode");
    booted.driver.frame();
    booted.app.vm.setJsonValue("{\"model\":\"gpt-4o-mini\",\"agents\":{\"gpt-4o-mini\":{\"provider\":\"openai\",\"base_url\":\"https://api.openai.com/v1\",\"max_steps\":8,\"api_key\":\"sk-pasted\"}}}");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try booted.driver.click("app.settings.form_mode");
    booted.driver.frame();
    try std.testing.expectEqualStrings("sk-pasted", booted.app.vm.settings.keyText());
}

test "a config edit, a new chat, a picker pick and a send are the requests the agent needs" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    // The config edit a person makes first: this model's own key, saved with the model it belongs to.
    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-live");
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    const patch = stub.patch_body[0..stub.patch_len];
    try std.testing.expect(std.mem.indexOf(u8, patch, "\"model\":\"gpt-4o-mini\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, patch, "\"api_key\":\"sk-live\"") != null);

    // A new chat, and the picker choosing the model the send must go to.
    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.created);
    try std.testing.expect(booted.driver.exists("app.picker"));
    try booted.driver.click("app.picker");
    booted.driver.frame();
    try booted.driver.click("app.picker.list.2");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.showingModel());
    try std.testing.expectEqualStrings("gpt-5", stub.modelText());

    // The send reaches the backend as one message on that chat.
    try booted.driver.click("chat.input");
    try booted.driver.typeText("hello");
    _ = try booted.driver.key(key_enter);
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.posts);
    try std.testing.expectEqualStrings("hello", stub.promptText());
}

test "a key typed into the form reaches a document whose default model names no entry" {
    var stub = Stub{ .stray_default = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The document points at a model the list does not carry, so the form edits the first model it does list.
    try std.testing.expectEqualStrings("researcher", booted.app.vm.settings.modelText());
    try std.testing.expectEqualStrings("8", booted.app.vm.settings.stepsText());
    try std.testing.expectEqualStrings("https://api.openai.com/v1", booted.app.vm.settings.baseText());

    try clickField(&booted, "settings.api_key");
    // The box shows the stored key, so replacing it starts with the button that clears it — the flow a person takes.
    booted.app.vm.gantiKey();
    booted.driver.frame();
    try booted.driver.typeText("sk-live");
    try std.testing.expectEqualStrings("sk-live", booted.app.vm.settings.keyText());
    // The pause is what sends it; a test drives that pause instead of waiting it out.
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);

    // The key left the window and named the model the form was editing.
    try std.testing.expectEqual(@as(usize, 1), stub.patches);
    try std.testing.expectEqualStrings("sk-live", stub.keyText());
    try std.testing.expectEqualStrings("researcher", stub.modelText());
}

test "nothing answered: no picker, no send, and the pane names what to start" {
    const app = try App.init(std.heap.page_allocator, std.testing.io, .{
        .transport = .{ .send_fn = api.sendOffline },
        .dialogs = .{ .pick_fn = pickFixed },
    });
    app.start();
    var driver = try Driver.initOwned(std.heap.page_allocator, app, App.content);
    driver.host.theme = app.theme;
    try driver.start(.{ .width = 1080, .height = 760 });
    defer driver.deinit();
    defer app.deinit();
    try settle(app, &driver);

    // A window with nothing behind it must not look like one that works: no picker, no send, no chat.
    try std.testing.expectEqual(ui.view_model.Status.failed, app.vm.status);
    try std.testing.expect(!app.vm.canSend());
    try std.testing.expectEqual(@as(usize, 0), app.vm.settings.modelsView().len);
    try std.testing.expect(!driver.hasText("▾"));
    // The pane shows what the transport answered, so the emptiness has a reason on screen.
    try std.testing.expect(driver.hasText("the offline transport was asked for GET /api/sessions"));
    try std.testing.expect(std.mem.indexOf(u8, app.vm.noticeText(), "offline transport") != null);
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

test "a chat whose last turn is the user's still sends when the backend says the run is over" {
    // The transcript ends on the person's own turn and no answer followed: only the backend can say the run is done.
    var stub = Stub{ .open_turn = true, .created = 1 };
    stub.title_len = copyText(stub.title[0..], "demo-project");
    stub.cwd_len = copyText(stub.cwd[0..], picked_folder);
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try std.testing.expect(booted.driver.hasText("haii"));
    try std.testing.expect(!booted.app.vm.busy());
    try std.testing.expectEqual(ui.view_model.Status.idle, booted.app.vm.status);
    try std.testing.expect(!booted.driver.hasText("working…"));

    // So the composer takes a draft and the Send button is the one that sends it.
    try booted.driver.click("chat.input");
    try booted.driver.typeText("so, why?");
    booted.driver.frame();
    try std.testing.expect(booted.app.vm.canSend());
    try booted.driver.click("app.send");
    try settle(booted.app, &booted.driver);

    try std.testing.expectEqual(@as(usize, 1), stub.posts);
    try std.testing.expectEqualStrings("so, why?", stub.promptText());
}

test "the picker rows say the model names, and a row picks that model" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    // Only the picker names the second model, so the assertion below is about a row and nothing else.
    try std.testing.expect(!booted.driver.hasText("gpt-5"));

    try booted.driver.click("app.picker");
    booted.driver.frame();
    // The row keeps the model's own bytes: a slice into the loop's copy would have died before this frame.
    try std.testing.expect(booted.driver.hasText("gpt-5"));
    try std.testing.expect(booted.driver.hasText("gpt-4o-mini"));

    // The card is whole on the pane's side of the window, not cut off by the right edge.
    const card = booted.driver.box("app.picker.list").?;
    try std.testing.expect(card.width >= 180);
    try std.testing.expect(card.x + card.width <= 1080);

    // And a click on the row is the change: this chat asks that model.
    try booted.driver.click("app.picker.list.2");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.showingModel());
    try std.testing.expectEqualStrings("gpt-5", stub.modelText());
}

test "a save the backend could not write to its file says so in the pane" {
    var stub = Stub{ .unwritable = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The values are what the backend runs, but the file that outlives this process was not written.
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "could not write") != null);
    try std.testing.expect(booted.driver.hasText("tidak tersimpan"));
    try std.testing.expect(!booted.driver.hasText("saved — the next run uses it"));
}

test "the rail picks the card, and the pane speaks Indonesian or English" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The Agent card is the one a person lands on: its fields are there, another card's are not.
    try std.testing.expect(booted.driver.exists("settings.model"));
    try std.testing.expect(!booted.driver.exists("settings.api_key"));

    // One click on the rail swaps the card under it.
    try booted.driver.click("app.settings.rail.1");
    booted.driver.frame();
    try std.testing.expect(booted.driver.exists("settings.api_key"));
    try std.testing.expect(booted.driver.hasText("Koneksi"));

    // The language toggle rewrites every word the pane says, and back again.
    try booted.driver.click("app.settings.lang.en");
    booted.driver.frame();
    try std.testing.expect(booted.driver.hasText("Connection"));
    try std.testing.expect(booted.driver.hasText("Change key"));
    try std.testing.expect(!booted.driver.hasText("Koneksi"));

    try booted.driver.click("app.settings.lang.id");
    booted.driver.frame();
    try std.testing.expect(booted.driver.hasText("Koneksi"));
    try std.testing.expect(booted.driver.hasText("Ganti key"));
}

test "each agent's tools are turned off one by one, and the save says which are left" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // Every built-in is on until someone says otherwise.
    try std.testing.expect(booted.app.vm.settings.toolEnabled("command"));

    try booted.driver.click("app.settings.rail.4");
    booted.driver.frame();
    try std.testing.expect(booted.driver.exists("app.settings.tool.0"));
    // The row names the tool it turns off, and the name is the registry's own: not a box, not a blank.
    try booted.driver.expectText("command");

    // One click turns that tool off, and the save carries the list that is left.
    booted.app.vm.settings.debounce_ms = 0;
    try booted.driver.click("app.settings.tool.0");
    try std.testing.expect(!booted.app.vm.settings.toolEnabled("command"));
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(stub.patches >= 1);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"tools\":[]") != null);
}

test "the pane says a key is stored, tests the connection, and adds an agent" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);

    // The backend reports that this agent has a key stored, and the card shows it: the two faces agree on the value.
    try std.testing.expect(booted.app.vm.settings.keyExists());
    try booted.driver.click("app.settings.rail.1");
    booted.driver.frame();
    try std.testing.expectEqualStrings("sk-stored", booted.app.vm.settings.keyText());

    // Uji koneksi is a real call: one POST through the agent, and the answer is what the line repeats.
    try booted.driver.click("app.settings.test");
    try settle(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 1), stub.tested);
    try std.testing.expect(booted.driver.hasText("Tersambung"));

    // + Agent baru copies this agent under a new name, and the save names both.
    try booted.driver.click("app.settings.rail.0");
    booted.driver.frame();
    booted.app.vm.settings.debounce_ms = 0;
    try booted.driver.click("app.settings.agent_new");
    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expect(stub.patches >= 1);
    try std.testing.expect(std.mem.indexOf(u8, stub.patch_body[0..stub.patch_len], "\"agent-2\"") != null);
}

test "an agent that dials a vendor without a key is refused, and the notice says why" {
    var stub = Stub{};
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.settings");
    try settle(booted.app, &booted.driver);
    try booted.driver.click("app.settings.rail.1");
    booted.driver.frame();

    // `gpt-5` is a vendor agent with no key: the box is empty and the save is refused rather than sent.
    booted.app.vm.settings.debounce_ms = 0;
    booted.app.vm.pickModel(1);
    booted.driver.frame();
    try std.testing.expectEqualStrings("gpt-5", booted.app.vm.settings.modelText());
    try std.testing.expectEqualStrings("", booted.app.vm.settings.keyText());

    booted.app.vm.settings.auto_due_ms = wallNow();
    try settleAutosave(booted.app, &booted.driver);
    try std.testing.expectEqual(@as(usize, 0), stub.patches);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.settings.noticeText(), "api key") != null);
}

test "a run in flight can be stopped from the composer, and the backend hears it" {
    var stub = Stub{ .still_running = true };
    var booted = try boot(&stub);
    defer booted.driver.deinit();
    defer booted.app.deinit();
    try settle(booted.app, &booted.driver);

    try booted.driver.click("app.newchat");
    try settle(booted.app, &booted.driver);
    try booted.driver.typeText("go");
    _ = try booted.driver.key(key_enter);
    pump(&booted.driver, 60);
    try std.testing.expect(booted.app.vm.running);

    // The button only exists while there is something to stop.
    try booted.driver.click("app.stop");
    pump(&booted.driver, 60);

    try std.testing.expect(stub.stopped);
    try std.testing.expect(std.mem.indexOf(u8, booted.app.vm.noticeText(), "stopping") != null);
}
