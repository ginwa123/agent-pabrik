// The ViewModel: the only place the window's state is written. Every public function is an intent.
const std = @import("std");
const glinlandui = @import("glinlandui");
const input = glinlandui.components.input;
const api = @import("api.zig");
const job = @import("job.zig");
const sse = @import("sse.zig");
const wire = @import("wire.zig");

pub const max_chats = 64;
pub const max_lines = 200;
pub const max_draft = 1024;
pub const max_notice = 240;
pub const max_id = 64;
pub const max_cwd = 1024;
/// A tool report is a transcript, not a screen: the card shows its head, not all 16 KiB of it.
pub const max_tool_chars = 900;

pub const field_id = "chat.input";

pub const settingsInputs = enum { model, base_url, api_key, max_steps };

pub const Role = enum { user, assistant, tool };

/// One line of the conversation as the pane draws it.
pub const Line = struct {
    role: Role,
    text: []const u8,
};

/// One row of the sidebar: what a person needs to pick the chat again.
pub const Chat = struct {
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    messages: usize,
    updated_at: i64,
};

pub const Status = enum { connecting, idle, running, failed };

pub const Provider = enum { scripted, openai };

pub const settings_fields = [_]struct { id: []const u8, label: []const u8 }{
    .{ .id = "settings.model", .label = "Model" },
    .{ .id = "settings.base_url", .label = "Endpoint" },
    .{ .id = "settings.api_key", .label = "API key" },
    .{ .id = "settings.max_steps", .label = "Max steps" },
};

/// What the settings pane holds: the values the backend reported, plus the draft the fields edit.
pub const Settings = struct {
    open: bool = false,
    provider: Provider = .scripted,
    api_key_set: bool = false,
    model: [128:0]u8 = [_:0]u8{0} ** 128,
    model_len: usize = 0,
    base_url: [256:0]u8 = [_:0]u8{0} ** 256,
    base_url_len: usize = 0,
    api_key: [256:0]u8 = [_:0]u8{0} ** 256,
    api_key_len: usize = 0,
    max_steps: [16:0]u8 = [_:0]u8{0} ** 16,
    max_steps_len: usize = 0,
    mcp_http: [160:0]u8 = [_:0]u8{0} ** 160,
    mcp_http_len: usize = 0,
    mcp_stdio: [64:0]u8 = [_:0]u8{0} ** 64,
    mcp_stdio_len: usize = 0,
    notice: [160:0]u8 = [_:0]u8{0} ** 160,
    notice_len: usize = 0,
    tools: [8]Tool = undefined,
    tool_count: usize = 0,
    /// The same settings as one JSON document: paste a whole config, or copy this one out.
    json: [1536:0]u8 = [_:0]u8{0} ** 1536,
    json_len: usize = 0,
    /// The models a chat may pick from, as the backend lists them.
    models: [8]Model = undefined,
    model_count: usize = 0,
    /// Set when the pane is opened while another call is in flight: read it the moment the loop is free.
    refresh_pending: bool = false,

    pub const Model = struct {
        name: [64:0]u8 = [_:0]u8{0} ** 64,
        name_len: usize = 0,

        pub fn text(self: *const Model) []const u8 {
            return self.name[0..self.name_len];
        }
    };

    pub const Tool = struct {
        name: [48:0]u8 = [_:0]u8{0} ** 48,
        name_len: usize = 0,
        description: [96:0]u8 = [_:0]u8{0} ** 96,
        description_len: usize = 0,
    };

    pub fn modelText(self: *const Settings) []const u8 {
        return self.model[0..self.model_len];
    }

    pub fn baseText(self: *const Settings) []const u8 {
        return self.base_url[0..self.base_url_len];
    }

    pub fn keyText(self: *const Settings) []const u8 {
        return self.api_key[0..self.api_key_len];
    }

    pub fn stepsText(self: *const Settings) []const u8 {
        return self.max_steps[0..self.max_steps_len];
    }

    pub fn mcpHttpText(self: *const Settings) []const u8 {
        return self.mcp_http[0..self.mcp_http_len];
    }

    pub fn mcpStdioText(self: *const Settings) []const u8 {
        return self.mcp_stdio[0..self.mcp_stdio_len];
    }

    pub fn noticeText(self: *const Settings) []const u8 {
        return self.notice[0..self.notice_len];
    }

    pub fn jsonText(self: *const Settings) []const u8 {
        return self.json[0..self.json_len];
    }

    pub fn modelsView(self: *const Settings) []const Model {
        return self.models[0..self.model_count];
    }
};

pub const Pump = struct {
    ctx: ?*anyopaque = null,
    set_fn: *const fn (?*anyopaque, bool) void = noop,

    pub fn set(self: Pump, on: bool) void {
        self.set_fn(self.ctx, on);
    }

    fn noop(_: ?*anyopaque, _: bool) void {}
};

/// Where a new chat's working directory comes from: the system folder picker, or a test's answer.
pub const Dialogs = struct {
    ctx: ?*anyopaque = null,
    pick_fn: *const fn (?*anyopaque, std.mem.Allocator) ?[]const u8 = pickWithTheSystem,

    pub fn pickFolder(self: Dialogs, allocator: std.mem.Allocator) ?[]const u8 {
        return (self.pick_fn)(self.ctx, allocator);
    }
};

fn pickWithTheSystem(_: ?*anyopaque, allocator: std.mem.Allocator) ?[]const u8 {
    if (!glinlandui.file_dialog.available()) return null;
    const selection = glinlandui.file_dialog.openFolder(allocator, .{
        .kind = .open_folder,
        .title = "Pick the folder this chat works in",
        .accept_label = "Use this folder",
        .modal = true,
    }) catch return null;
    return selection.first();
}

pub const ViewModel = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: api.Transport,
    dialogs: Dialogs,
    pump: Pump = .{},
    theme: glinlandui.theme.Theme = glinlandui.theme.dark,

    // The sidebar is rebuilt from the backend on every refresh, so its strings live in their own arena.
    chats_arena: std.heap.ArenaAllocator,
    chats: []Chat = &.{},
    selected: usize = 0,

    // The conversation is rebuilt the same way, and its strings outlive a single frame.
    lines_arena: std.heap.ArenaAllocator,
    /// The transcript as it grows: the initial read fills it, the event stream appends to it.
    lines: std.ArrayList(Line) = .empty,
    showing_title: []const u8 = "",
    showing_cwd: []const u8 = "",

    draft: [max_draft:0]u8 = [_:0]u8{0} ** max_draft,
    draft_len: usize = 0,
    field: input.Field = .{},

    status: Status = .connecting,
    notice: [max_notice:0]u8 = [_:0]u8{0} ** max_notice,
    notice_len: usize = 0,

    /// The chat the user asked for, kept here because the sidebar is rebuilt under it.
    wanted_id: [max_id:0]u8 = [_:0]u8{0} ** max_id,
    wanted_len: usize = 0,

    /// A chat to open as soon as the call in flight lands, so a click never waits on a poll.
    open_pending: [max_id:0]u8 = [_:0]u8{0} ** max_id,
    open_pending_len: usize = 0,

    settings: Settings = .{},
    /// One field per editable setting, in the order of `settings_fields`.
    settings_boxes: [settings_fields.len]input.Field = undefined,
    settings_ctxs: [settings_fields.len]SettingsCtx = undefined,
    settings_json: input.Field = undefined,
    /// The model the open chat asks, as the backend reports it.
    showing_model: [64:0]u8 = [_:0]u8{0} ** 64,
    showing_model_len: usize = 0,
    model_ctxs: [8]ModelCtx = undefined,

    /// Where a folder the picker returned is kept until the create request is built.
    picked_cwd: [max_cwd:0]u8 = [_:0]u8{0} ** max_cwd,
    picked_len: usize = 0,

    work: ?*job.Job = null,
    /// The live event stream for the open chat, read on its own thread and drained here.
    live: ?*sse.Live = null,
    source: sse.Source = .{},
    /// Frames still to ask the transcript to show its newest line: the layout of one frame is only known after it.
    scroll_frames: u8 = 0,
    running: bool = false,
    started: bool = false,

    /// A row's click context: a callback runs AFTER the frame that declared it, so the context is owned here.
    row_ctxs: [max_chats]RowCtx = undefined,

    pub const RowCtx = struct {
        vm: *ViewModel,
        index: usize,
    };

    /// Which field a settings edit belongs to: the callback gets one of these, never a closure.
    pub const SettingsCtx = struct {
        vm: *ViewModel,
        which: settingsInputs,
    };

    /// A model chip's click, by index into the settings list.
    pub const ModelCtx = struct {
        vm: *ViewModel,
        index: usize,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, transport: api.Transport, dialogs: Dialogs, source: sse.Source) !*ViewModel {
        const self = try gpa.create(ViewModel);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .transport = transport,
            .dialogs = dialogs,
            .source = source,
            .chats_arena = std.heap.ArenaAllocator.init(gpa),
            .lines_arena = std.heap.ArenaAllocator.init(gpa),
        };
        return self;
    }

    pub fn deinit(self: *ViewModel) void {
        self.closeStream();
        if (self.work) |pending| pending.destroy(self.gpa);
        self.work = null;
        self.chats_arena.deinit();
        self.lines_arena.deinit();
        self.gpa.destroy(self);
    }

    /// `onCreate`: the field takes the keyboard and its callbacks are this model's own intents.
    pub fn start(self: *ViewModel, theme: glinlandui.theme.Theme) void {
        self.theme = theme;
        self.field = .{
            .id = .{ .text = field_id },
            .font_size = theme.type_scale.body,
            .bg = theme.colors.surface,
            .fg = theme.colors.text,
            .sel_bg = theme.colors.surface_variant,
            .sel_fg = theme.colors.text,
            .caret_fg = theme.colors.primary,
            .focus_ring = theme.colors.primary,
            .placeholder = "Ask the agent to do something…",
            .placeholder_fg = theme.colors.text_dim,
            .radius = glinlandui.props.Radius.all(8),
            .pad = glinlandui.props.Pad.axes(10, 10),
            .border = .{ .width = .{ .px = 1 }, .color = theme.colors.divider },
            .w = .grow,
            .h = .{ .fixed = 36 },
            .on_change = .{ .f = onDraft, .ctx = self },
            .on_submit = .{ .f = onSubmit, .ctx = self },
        };
        self.field.bind();
        inline for (settings_fields, 0..) |entry, index| {
            self.settings_ctxs[index] = .{ .vm = self, .which = @enumFromInt(index) };
            self.settings_boxes[index] = settingsField(entry.id, theme, &self.settings_ctxs[index]);
        }
        self.settings_json = settingsField("settings.json", theme, &self.settings_ctxs[0]);
        self.settings_json.h = .{ .fixed = 132 };
        self.settings_json.multiline = true;
        self.settings_json.on_change = .{ .f = jsonChanged, .ctx = self };
        self.started = true;
        self.say("looking for agent-pabrik…", .{});
        self.refreshList();
        // The model list is what the header offers, so it is read before any chat is opened.
        self.readBackendSettings();
        glinlandui.frame.setFocus(field_id);
    }

    // ---- what the view reads -------------------------------------------------------------------

    pub fn linesView(self: *const ViewModel) []const Line {
        return self.lines.items;
    }

    pub fn draftText(self: *const ViewModel) []const u8 {
        return self.draft[0..self.draft_len];
    }

    pub fn noticeText(self: *const ViewModel) []const u8 {
        return self.notice[0..self.notice_len];
    }

    pub fn hasChat(self: *const ViewModel) bool {
        return self.showing_title.len > 0;
    }

    pub fn busy(self: *const ViewModel) bool {
        return self.running or (self.work != null);
    }

    pub fn canSend(self: *const ViewModel) bool {
        return self.hasChat() and !self.busy() and self.draftText().len > 0;
    }

    // ---- intents the view raises ---------------------------------------------------------------

    fn onDraft(raw: ?*anyopaque, text: []const u8) void {
        const self: *ViewModel = @ptrCast(@alignCast(raw.?));
        self.setDraft(text);
    }

    fn onSubmit(raw: ?*anyopaque, text: []const u8) bool {
        const self: *ViewModel = @ptrCast(@alignCast(raw.?));
        return self.send(text);
    }

    pub fn setDraft(self: *ViewModel, text: []const u8) void {
        const length = @min(text.len, max_draft);
        @memcpy(self.draft[0..length], text[0..length]);
        self.draft[length] = 0;
        self.draft_len = length;
    }

    /// Enter in the field and the Send button are the same intent; true means the draft was taken.
    pub fn send(self: *ViewModel, text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0 or self.busy() or self.showing_title.len == 0) return false;
        const pending = self.beginJob(.send) orelse return false;
        const arena = pending.arena();
        const content = quote(arena, trimmed) catch {
            self.abandon(pending);
            return false;
        };
        const body = std.fmt.allocPrint(arena, "{{\"content\":{s}}}", .{content}) catch {
            self.abandon(pending);
            return false;
        };
        const path = std.fmt.allocPrint(arena, "/api/sessions/{s}/messages", .{self.wantedId()}) catch {
            self.abandon(pending);
            return false;
        };

        pending.request = .{ .method = "POST", .path = path, .body = body };
        pending.start(self.transport);
        self.pump.set(true);
        self.setDraft("");
        self.status = .running;
        self.say("the agent is working…", .{});
        return true;
    }

    /// "New chat": pick the folder the agent will work in, then ask the backend for a session bound to it.
    pub fn newChat(self: *ViewModel) void {
        if (self.busy()) return;
        const picked = self.dialogs.pickFolder(self.gpa) orelse {
            self.say("no folder picked — a chat needs a working directory", .{});
            return;
        };
        defer self.gpa.free(picked);
        if (picked.len == 0 or !std.fs.path.isAbsolute(picked)) {
            self.say("the picked path is not absolute", .{});
            return;
        }
        self.picked_len = @min(picked.len, max_cwd);
        @memcpy(self.picked_cwd[0..self.picked_len], picked[0..self.picked_len]);
        self.picked_cwd[self.picked_len] = 0;
        const cwd = self.picked_cwd[0..self.picked_len];

        const pending = self.beginJob(.create) orelse return;
        const arena = pending.arena();
        const title = quote(arena, wire.folderName(cwd)) catch return self.abandon(pending);
        const folder = quote(arena, cwd) catch return self.abandon(pending);
        const body = std.fmt.allocPrint(arena, "{{\"title\":{s},\"cwd\":{s}}}", .{ title, folder }) catch return self.abandon(pending);

        pending.request = .{ .method = "POST", .path = "/api/sessions", .body = body };
        pending.start(self.transport);
        self.pump.set(true);
        self.status = .connecting;
        self.say("opening a chat in {s}", .{cwd});
    }

    pub fn select(self: *ViewModel, index: usize) void {
        if (index >= self.chats.len or index == self.selected) return;
        self.selected = index;
        self.remember(self.chats[index].id);
        self.running = false;
        self.resetLines();
        self.openSession(self.chats[index].id);
    }

    pub fn reload(self: *ViewModel) void {
        if (self.work == null) self.refreshList();
    }

    // ---- the backend calls ---------------------------------------------------------------------

    fn beginJob(self: *ViewModel, kind: job.Kind) ?*job.Job {
        if (self.work != null) return null;
        const pending = job.Job.create(self.gpa, self.io, kind) catch return null;
        self.work = pending;
        return pending;
    }

    fn abandon(self: *ViewModel, pending: *job.Job) void {
        if (self.work == pending) self.work = null;
        pending.destroy(self.gpa);
        self.status = .failed;
        self.say("out of memory building the request", .{});
    }

    fn refreshList(self: *ViewModel) void {
        const pending = self.beginJob(.list) orelse return;
        pending.request = .{ .path = "/api/sessions" };
        pending.start(self.transport);
        self.pump.set(true);
    }

    /// A chat the user asked for while another call was in flight: opened as soon as the call lands.
    fn openSession(self: *ViewModel, id: []const u8) void {
        if (self.work != null) {
            self.open_pending_len = @min(id.len, max_id);
            @memcpy(self.open_pending[0..self.open_pending_len], id[0..self.open_pending_len]);
            self.open_pending[self.open_pending_len] = 0;
            glinlandui.frame.requestFrame();
            return;
        }
        self.startShow(id);
    }

    fn pendingOpen(self: *const ViewModel) []const u8 {
        return self.open_pending[0..self.open_pending_len];
    }

    fn startShow(self: *ViewModel, id: []const u8) void {
        const pending = self.beginJob(.show) orelse return;
        const path = std.fmt.allocPrint(pending.arena(), "/api/sessions/{s}", .{id}) catch {
            self.abandon(pending);
            return;
        };
        pending.request = .{ .path = path };
        pending.start(self.transport);
        self.pump.set(true);
        self.say("loading the chat…", .{});
    }

    // ---- the frame ----------------------------------------------------------------------------

    /// Called once per frame: collect a finished call, drain the event stream, and ask for the next frame.
    pub fn tick(self: *ViewModel) void {
        if (!self.started) return;
        self.collect();
        self.drain();
        if (self.work == null and self.settings.refresh_pending) {
            self.settings.refresh_pending = false;
            self.readBackendSettings();
        }
        if (self.work == null and self.pendingOpen().len > 0) {
            const wanted = self.pendingOpen();
            var buffer: [max_id:0]u8 = [_:0]u8{0} ** max_id;
            @memcpy(buffer[0..wanted.len], wanted);
            buffer[wanted.len] = 0;
            self.open_pending_len = 0;
            self.startShow(buffer[0..wanted.len]);
        }
        const waiting = self.busy();
        self.pump.set(waiting);
        if (waiting) glinlandui.frame.requestFrame();
    }

    /// Watch the open chat: the backend pushes every turn, tool call and run end as they happen.
    fn watch(self: *ViewModel, id: []const u8) void {
        self.closeStream();
        const path = std.fmt.allocPrint(self.gpa, "/api/sessions/{s}/events", .{id}) catch return;
        defer self.gpa.free(path);
        self.live = sse.Live.open(self.gpa, self.io, self.source, path) catch {
            self.say("the event stream could not be opened — select the chat again", .{});
            return;
        };
    }

    fn drain(self: *ViewModel) void {
        const live = self.live orelse return;
        var guard: usize = 0;
        while (live.next()) |event| {
            guard += 1;
            if (guard > 64) break;
            self.applyEvent(event);
        }
    }

    fn applyEvent(self: *ViewModel, event: sse.Event) void {
        switch (event.kind) {
            .ready => self.status = if (self.running) .running else .idle,
            .message => self.pushEventLine(event),
            .run_started => {
                self.running = true;
                self.status = .running;
                self.say("the agent is working…", .{});
            },
            .run_finished => {
                self.running = false;
                const finished = std.mem.eql(u8, event.statusText(), "finished");
                self.status = if (finished) .idle else .failed;
                if (!finished) self.say("the run ended: {s}", .{event.statusText()});
                self.refreshList();
            },
            .failed => {
                self.status = .failed;
                self.say("{s}", .{event.textText()});
            },
            .other => {},
        }
    }

    fn pushEventLine(self: *ViewModel, event: sse.Event) void {
        const arena = self.lines_arena.allocator();
        if (event.has_calls) {
            if (event.textText().len > 0) {
                const said = arena.dupe(u8, event.textText()) catch return;
                self.pushLine(.assistant, said);
            }
            const text = std.fmt.allocPrint(arena, "{s} {s}", .{ event.toolText(), event.argsText() }) catch return;
            self.pushLine(.tool, text);
            return;
        }
        const role = std.meta.stringToEnum(Role, event.roleText()) orelse .tool;
        if (role == .tool) {
            const output = wire.toolOutput(arena, event.textText());
            self.pushLine(.tool, output[0..@min(output.len, max_tool_chars)]);
            return;
        }
        const text = arena.dupe(u8, event.textText()) catch return;
        self.pushLine(role, text);
    }

    fn pushLine(self: *ViewModel, role: Role, text: []const u8) void {
        if (self.lines.items.len >= max_lines) _ = self.lines.orderedRemove(0);
        self.lines.append(self.lines_arena.allocator(), .{ .role = role, .text = text }) catch return;
        self.scroll_frames = 2;
    }

    fn collect(self: *ViewModel) void {
        const pending = self.work orelse return;
        if (!pending.poll()) return;
        const answer = pending.take();
        const kind = pending.kind;
        self.work = null;
        self.apply(kind, answer);
        pending.destroy(self.gpa);
    }

    fn apply(self: *ViewModel, kind: job.Kind, answer: api.Result) void {
        if (answer.failed) return self.fail(kind, answer);
        switch (kind) {
            .list => if (answer.ok()) self.readList(answer.body) else self.refuse(answer),
            .show => if (answer.ok()) self.readShow(answer.body) else self.refuse(answer),
            .create => if (answer.ok()) self.readCreated(answer.body) else self.refuse(answer),
            .settings => if (answer.ok()) {
                self.readSettings(answer.body);
                // The registry is the other half of what this pane shows.
                const pending = self.beginJob(.tools) orelse return;
                pending.request = .{ .path = "/api/tools" };
                pending.start(self.transport);
            } else self.settingsRefused(),
            .tools => if (answer.ok()) self.readTools(answer.body) else {},
            .save => if (answer.ok()) self.settingsSaved(answer.body) else self.settingsRefused(),
            .switch_model => if (answer.ok()) self.readSwitched(answer.body) else self.refuse(answer),
            .send => if (answer.status == 202) {
                self.running = true;
                self.status = .running;
                self.say("the agent is working…", .{});
            } else self.refuse(answer),
            .none => {},
        }
    }

    fn fail(self: *ViewModel, kind: job.Kind, answer: api.Result) void {
        self.running = false;
        if (isSettings(kind)) {
            self.settings.notice_len = putInto(self.settings.notice[0..], answer.error_message);
            return;
        }
        self.status = .failed;
        self.say("{s}", .{answer.error_message});
    }

    fn isSettings(kind: job.Kind) bool {
        return kind == .settings or kind == .tools or kind == .save;
    }

    fn settingsRefused(self: *ViewModel) void {
        self.settings.notice_len = putInto(self.settings.notice[0..], "the backend refused that change");
    }

    fn settingsSaved(self: *ViewModel, body: []const u8) void {
        self.readSettings(body);
        self.settings.notice_len = putInto(self.settings.notice[0..], "saved — the next run uses it");
    }

    fn refuse(self: *ViewModel, answer: api.Result) void {
        self.status = .failed;
        self.running = false;
        const detail = if (answer.body.len > 0) answer.body[0..@min(answer.body.len, 120)] else answer.statusLabel();
        if (answer.status == 409) {
            self.say("that chat is already running", .{});
            return;
        }
        self.say("{s}: {s}", .{ answer.statusLabel(), detail });
    }

    fn readList(self: *ViewModel, body: []const u8) void {
        self.resetChats();
        const arena = self.chats_arena.allocator();
        const read = wire.listing(arena, body) catch {
            self.status = .failed;
            self.say("the session list is not JSON this app understands", .{});
            return;
        };
        const count = @min(read.sessions.len, max_chats);
        const chats = arena.alloc(Chat, count) catch {
            self.status = .failed;
            self.say("out of memory listing the chats", .{});
            return;
        };
        for (read.sessions[0..count], 0..) |session, index| {
            chats[index] = .{
                .id = session.id,
                .title = if (session.title.len > 0) session.title else "untitled",
                .cwd = session.cwd,
                .messages = session.message_count,
                .updated_at = session.updated_at,
            };
        }
        self.chats = chats;
        // "Recent" is when a chat was last touched, which is not the order the backend stores them in.
        std.mem.sort(Chat, chats, {}, byActivity);
        self.selected = self.indexOfWanted();
        if (chats.len == 0) {
            self.status = .idle;
            self.say("no chats yet — press New chat", .{});
            return;
        }
        self.remember(chats[self.selected].id);
        if (self.showing_title.len == 0) {
            self.openSession(chats[self.selected].id);
        } else {
            self.status = .idle;
            self.say("{d} chat{s}", .{ chats.len, if (chats.len == 1) "" else "s" });
        }
    }

    fn readShow(self: *ViewModel, body: []const u8) void {
        var fresh = std.heap.ArenaAllocator.init(self.gpa);
        errdefer fresh.deinit();
        const arena = fresh.allocator();
        const read = wire.transcript(arena, body) catch {
            fresh.deinit();
            self.status = .failed;
            self.say("the transcript is not JSON this app understands", .{});
            return;
        };
        // A response for a chat the user has already clicked away from must not steal the pane.
        if (!std.mem.eql(u8, read.session.id, self.wantedId())) {
            fresh.deinit();
            return;
        }

        // The backlog replaces the transcript; the stream opened below appends whatever happens next.
        self.closeStream();
        self.lines_arena.deinit();
        self.lines_arena = fresh;
        self.lines = .empty;
        const count = @min(read.messages.len, max_lines);
        const first = read.messages.len - count;
        for (read.messages[first..]) |message| self.appendMessage(message);

        self.showing_title = read.session.title;
        self.showing_cwd = read.session.cwd;
        self.showing_model_len = putInto(self.showing_model[0..], read.session.model);
        if (read.session.id.len > 0) self.remember(read.session.id);
        self.running = !endedTurn(read.messages);
        self.status = if (self.running) .running else .idle;
        self.scroll_frames = 2;
        self.watch(read.session.id);
        if (!self.running) self.say("{s}{s}{d} message{s}", .{
            if (self.showing_title.len > 0) self.showing_title else "chat",
            if (self.showing_cwd.len > 0) " · " else "",
            read.messages.len,
            if (read.messages.len == 1) "" else "s",
        });
    }

    fn readCreated(self: *ViewModel, body: []const u8) void {
        const session = wire.session(self.gpa, body) catch {
            self.status = .failed;
            self.say("the new chat came back in a shape this app does not know", .{});
            return;
        };
        defer self.gpa.free(session.id);
        defer self.gpa.free(session.title);
        defer self.gpa.free(session.cwd);
        defer self.gpa.free(session.model);
        defer self.gpa.free(session.provider);
        self.remember(session.id);
        self.showing_title = "";
        self.resetLines();
        self.status = .idle;
        self.say("chat ready in {s}", .{session.cwd});
        self.refreshList();
    }

    fn appendMessage(self: *ViewModel, message: wire.Message) void {
        const arena = self.lines_arena.allocator();
        const role = std.meta.stringToEnum(Role, message.role) orelse .tool;
        if (role == .tool) {
            const output = wire.toolOutput(arena, message.content);
            self.pushLine(.tool, output[0..@min(output.len, max_tool_chars)]);
            return;
        }
        if (role == .assistant and message.tool_calls.len > 0) {
            if (message.content.len > 0) self.pushLine(.assistant, message.content);
            for (message.tool_calls) |call| {
                const text = std.fmt.allocPrint(arena, "{s} {s}", .{ call.name, call.arguments }) catch continue;
                self.pushLine(.tool, text);
            }
            return;
        }
        if (message.content.len == 0) return;
        self.pushLine(role, message.content);
    }

    // ---- settings -----------------------------------------------------------------------------

    /// The Settings button: read what the backend says, then show the pane that edits it.
    pub fn openSettings(self: *ViewModel) void {
        self.settings.open = true;
        self.settings.notice_len = putInto(self.settings.notice[0..], "reading the backend's settings…");
        glinlandui.frame.setFocus(settings_fields[0].id);
        self.readBackendSettings();
    }

    pub fn closeSettings(self: *ViewModel) void {
        self.settings.open = false;
        glinlandui.frame.setFocus(field_id);
    }

    pub fn chooseProvider(self: *ViewModel, provider: Provider) void {
        self.settings.provider = provider;
    }

    fn readBackendSettings(self: *ViewModel) void {
        if (self.work != null) {
            self.settings.refresh_pending = true;
            return;
        }
        const pending = self.beginJob(.settings) orelse return;
        pending.request = .{ .path = "/api/config" };
        pending.start(self.transport);
        self.pump.set(true);
    }

    /// Save is one PATCH built from the form: the backend installs it, and the pane shows what it accepted.
    pub fn saveSettings(self: *ViewModel) void {
        if (self.work != null) return;
        if (self.settings.modelText().len == 0) {
            self.settings.notice_len = putInto(self.settings.notice[0..], "a model name is required");
            return;
        }
        var patch: wire.Patch = .{
            .provider = @tagName(self.settings.provider),
            .model = self.settings.modelText(),
            .base_url = self.settings.baseText(),
            .max_steps = std.fmt.parseInt(usize, self.settings.stepsText(), 10) catch 8,
        };
        if (self.settings.keyText().len > 0) patch.api_key = self.settings.keyText();
        self.sendPatch(patch);
    }

    /// The other way in: the JSON box is parsed as it stands, so a pasted document is a change.
    pub fn applyJson(self: *ViewModel) void {
        if (self.work != null) return;
        const text = self.settings.jsonText();
        if (text.len == 0) {
            self.settings.notice_len = putInto(self.settings.notice[0..], "the JSON box is empty");
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const read = wire.patch(arena.allocator(), text) catch {
            self.settings.notice_len = putInto(self.settings.notice[0..], "that is not a JSON settings object");
            return;
        };
        self.sendPatch(read);
    }

    /// Copy the document out, so it can be pasted into a file or another window.
    pub fn copyJson(self: *ViewModel) void {
        const text = self.settings.jsonText();
        if (text.len == 0) return;
        glinlandui.clipboard.write(text);
        self.settings.notice_len = putInto(self.settings.notice[0..], "copied the settings JSON");
    }

    fn sendPatch(self: *ViewModel, patch: wire.Patch) void {
        const pending = self.beginJob(.save) orelse return;
        const body = patch.body(pending.arena()) catch {
            self.abandon(pending);
            return;
        };
        pending.request = .{ .method = "PATCH", .path = "/api/config", .body = body };
        pending.start(self.transport);
        self.pump.set(true);
        self.settings.notice_len = putInto(self.settings.notice[0..], "saving…");
    }

    /// This chat only: the next run asks the new model, every other chat keeps its own.
    pub fn chooseModel(self: *ViewModel, name: []const u8) void {
        if (self.work != null or name.len == 0 or self.wantedId().len == 0) return;
        if (std.mem.eql(u8, name, self.showingModel())) return;
        const pending = self.beginJob(.switch_model) orelse return;
        const arena = pending.arena();
        const quoted = quote(arena, name) catch return self.abandon(pending);
        const body = std.fmt.allocPrint(arena, "{{\"model\":{s}}}", .{quoted}) catch return self.abandon(pending);
        const path = std.fmt.allocPrint(arena, "/api/sessions/{s}", .{self.wantedId()}) catch return self.abandon(pending);
        pending.request = .{ .method = "PATCH", .path = path, .body = body };
        pending.start(self.transport);
        self.pump.set(true);
        self.say("this chat now asks {s}", .{name});
    }

    pub fn showingModel(self: *const ViewModel) []const u8 {
        return self.showing_model[0..self.showing_model_len];
    }

    fn readSwitched(self: *ViewModel, body: []const u8) void {
        const session = wire.session(self.gpa, body) catch return;
        defer self.gpa.free(session.id);
        defer self.gpa.free(session.title);
        defer self.gpa.free(session.cwd);
        defer self.gpa.free(session.model);
        defer self.gpa.free(session.provider);
        self.showing_model_len = putInto(self.showing_model[0..], session.model);
        self.say("this chat now asks {s}", .{self.showingModel()});
        self.refreshList();
    }

    pub fn setSettingsValue(self: *ViewModel, which: settingsInputs, text: []const u8) void {
        switch (which) {
            .model => self.settings.model_len = putInto(self.settings.model[0..], text),
            .base_url => self.settings.base_url_len = putInto(self.settings.base_url[0..], text),
            .api_key => self.settings.api_key_len = putInto(self.settings.api_key[0..], text),
            .max_steps => self.settings.max_steps_len = putInto(self.settings.max_steps[0..], text),
        }
    }

    fn readSettings(self: *ViewModel, body: []const u8) void {
        const read = wire.settings(self.gpa, body) catch {
            self.settings.notice_len = putInto(self.settings.notice[0..], "the settings came back in a shape this app does not know");
            return;
        };
        defer self.gpa.free(read.provider);
        defer self.gpa.free(read.model);
        defer self.gpa.free(read.base_url);
        defer self.gpa.free(read.mcp.http);
        defer self.gpa.free(read.mcp.stdio);
        defer {
            for (read.models) |name| self.gpa.free(name);
            self.gpa.free(read.models);
        }

        self.settings.provider = std.meta.stringToEnum(Provider, read.provider) orelse .scripted;
        self.settings.model_len = putInto(self.settings.model[0..], read.model);
        self.settings.base_url_len = putInto(self.settings.base_url[0..], read.base_url);
        self.settings.api_key_set = read.api_key_set;
        var steps: [16]u8 = undefined;
        const written = std.fmt.bufPrint(&steps, "{d}", .{read.max_steps}) catch "";
        self.settings.max_steps_len = putInto(self.settings.max_steps[0..], written);
        self.settings.model_count = @min(read.models.len, self.settings.models.len);
        for (read.models[0..self.settings.model_count], 0..) |name, index| {
            self.settings.models[index].name_len = putInto(self.settings.models[index].name[0..], name);
        }
        var document: [1536]u8 = undefined;
        self.settings.json_len = putInto(self.settings.json[0..], wire.settingsText(&document, read, read.models));
        self.settings.mcp_http_len = putInto(self.settings.mcp_http[0..], read.mcp.http);
        self.settings.mcp_stdio_len = putInto(self.settings.mcp_stdio[0..], read.mcp.stdio);
        self.settings.api_key_len = 0;
        self.settings.notice_len = putInto(self.settings.notice[0..], if (read.api_key_set) "the key is set (write a new one to replace it)" else "no key is set");
    }

    fn readTools(self: *ViewModel, body: []const u8) void {
        const read = wire.tools(self.gpa, body) catch return;
        defer {
            for (read.tools) |entry| {
                self.gpa.free(entry.name);
                self.gpa.free(entry.description);
            }
            self.gpa.free(read.tools);
        }
        self.settings.tool_count = @min(read.tools.len, self.settings.tools.len);
        for (read.tools[0..self.settings.tool_count], 0..) |entry, index| {
            self.settings.tools[index].name_len = putInto(self.settings.tools[index].name[0..], entry.name);
            self.settings.tools[index].description_len = putInto(self.settings.tools[index].description[0..], entry.description);
        }
    }

    // ---- small pieces -------------------------------------------------------------------------

    fn say(self: *ViewModel, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.notice, fmt, args) catch "";
        self.notice_len = written.len;
    }

    fn remember(self: *ViewModel, id: []const u8) void {
        self.wanted_len = @min(id.len, max_id);
        @memcpy(self.wanted_id[0..self.wanted_len], id[0..self.wanted_len]);
        self.wanted_id[self.wanted_len] = 0;
    }

    pub fn wantedId(self: *const ViewModel) []const u8 {
        return self.wanted_id[0..self.wanted_len];
    }

    fn indexOfWanted(self: *const ViewModel) usize {
        const wanted = self.wantedId();
        for (self.chats, 0..) |chat, index| {
            if (std.mem.eql(u8, chat.id, wanted)) return index;
        }
        return 0;
    }

    fn resetChats(self: *ViewModel) void {
        self.chats_arena.deinit();
        self.chats_arena = std.heap.ArenaAllocator.init(self.gpa);
        self.chats = &.{};
        self.selected = 0;
    }

    fn resetLines(self: *ViewModel) void {
        self.closeStream();
        self.lines = .empty;
        self.lines_arena.deinit();
        self.lines_arena = std.heap.ArenaAllocator.init(self.gpa);
        self.showing_title = "";
        self.showing_cwd = "";
    }

    fn closeStream(self: *ViewModel) void {
        if (self.live) |live| live.close();
        self.live = null;
    }
};

/// The comparator `std.mem.sort` wants: newest activity first.
fn byActivity(_: void, a: Chat, b: Chat) bool {
    return a.updated_at > b.updated_at;
}

/// A run ends when the model answers without asking for another tool.
fn endedTurn(messages: []const wire.Message) bool {
    if (messages.len == 0) return true;
    const last = messages[messages.len - 1];
    return std.mem.eql(u8, last.role, "assistant") and last.tool_calls.len == 0;
}

/// Copy settings text into a fixed buffer, truncating: a settings value is never worth an allocation.
fn putInto(destination: []u8, text: []const u8) usize {
    const take = @min(text.len, destination.len);
    @memcpy(destination[0..take], text[0..take]);
    return take;
}

fn settingsField(id: []const u8, theme: glinlandui.theme.Theme, ctx: *ViewModel.SettingsCtx) input.Field {
    return .{
        .id = .{ .text = id },
        .font_size = theme.type_scale.body,
        .bg = theme.colors.surface,
        .fg = theme.colors.text,
        .sel_bg = theme.colors.surface_variant,
        .sel_fg = theme.colors.text,
        .caret_fg = theme.colors.primary,
        .focus_ring = theme.colors.primary,
        .radius = glinlandui.props.Radius.all(6),
        .pad = glinlandui.props.Pad.axes(8, 10),
        .border = .{ .width = .{ .px = 1 }, .color = theme.colors.divider },
        .w = .grow,
        .h = .{ .fixed = 32 },
        .on_change = .{ .f = settingsChanged, .ctx = ctx },
    };
}

fn jsonChanged(raw: ?*anyopaque, text: []const u8) void {
    const self: *ViewModel = @ptrCast(@alignCast(raw.?));
    self.settings.json_len = putInto(self.settings.json[0..], text);
}

fn settingsChanged(raw: ?*anyopaque, text: []const u8) void {
    const ctx: *ViewModel.SettingsCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.setSettingsValue(ctx.which, text);
}

fn quote(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try std.json.Stringify.value(text, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// A sidebar caption: how long ago the chat was touched, in the one unit that reads at a glance.
pub fn wallMs(io: std.Io) i64 {
    const nanoseconds: i128 = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(@divTrunc(nanoseconds, std.time.ns_per_ms));
}

pub fn ageLabel(now_ms: i64, then_ms: i64, buffer: []u8) []const u8 {
    const seconds = @divTrunc(@max(now_ms - then_ms, 0), 1000);
    if (seconds < 60) return std.fmt.bufPrint(buffer, "now", .{}) catch "";
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d}m", .{@divTrunc(seconds, 60)}) catch "";
    if (seconds < 86_400) return std.fmt.bufPrint(buffer, "{d}h", .{@divTrunc(seconds, 3600)}) catch "";
    return std.fmt.bufPrint(buffer, "{d}d", .{@divTrunc(seconds, 86_400)}) catch "";
}

test "a run ends on the assistant's answer and not on its tool call" {
    const calling = [_]wire.Message{.{ .role = "assistant", .tool_calls = &.{.{ .name = "command" }} }};
    const answering = [_]wire.Message{.{ .role = "assistant", .content = "done" }};

    try std.testing.expect(!endedTurn(&calling));
    try std.testing.expect(endedTurn(&answering));
    try std.testing.expect(endedTurn(&.{}));
}

test "a caption says how long ago a chat was touched" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("now", ageLabel(1_000, 400, &buffer));
    try std.testing.expectEqualStrings("5m", ageLabel(300_000, 0, &buffer));
    try std.testing.expectEqualStrings("2h", ageLabel(7_200_000, 0, &buffer));
    try std.testing.expectEqualStrings("3d", ageLabel(259_200_000, 0, &buffer));
}

test "a draft is kept in the model, truncated at the field's own ceiling" {
    var vm = try ViewModel.init(std.testing.allocator, std.testing.io, .{ .send_fn = api.sendOffline }, .{}, .{});
    defer vm.deinit();

    vm.setDraft("run the tests");
    try std.testing.expectEqualStrings("run the tests", vm.draftText());

    const long = "x" ** (max_draft + 20);
    vm.setDraft(long);
    try std.testing.expectEqual(max_draft, vm.draftText().len);
}

test "a chat cannot send before it has a session, and a blank draft is refused" {
    var vm = try ViewModel.init(std.testing.allocator, std.testing.io, .{ .send_fn = api.sendOffline }, .{}, .{});
    defer vm.deinit();

    try std.testing.expect(!vm.send("hello"));
    vm.showing_title = "demo";
    try std.testing.expect(!vm.send("   "));
    try std.testing.expectEqualStrings("", vm.noticeText());
}

test "a chat is remembered across a sidebar refresh by its id" {
    var vm = try ViewModel.init(std.testing.allocator, std.testing.io, .{ .send_fn = api.sendOffline }, .{}, .{});
    defer vm.deinit();

    vm.remember("s_42");
    try std.testing.expectEqualStrings("s_42", vm.wantedId());
}
