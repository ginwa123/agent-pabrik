// The ViewModel: the only place the window's state is written. Every public function is an intent.
const std = @import("std");
const glinlandui = @import("glinlandui");
const input = glinlandui.components.input;
const api = @import("api.zig");
const job = @import("job.zig");
const sse = @import("sse.zig");
const wire = @import("wire.zig");
const tool_view = @import("tool_view.zig");
const markdown = @import("markdown.zig");
const catalog = @import("reasoning.zig");

pub const max_chats = 64;
pub const max_lines = 200;
pub const max_draft = 1024;
pub const max_notice = 240;
pub const max_id = 64;
pub const max_cwd = 1024;
/// A tool report is a transcript, not a screen: the card shows its head, not all 16 KiB of it.
pub const max_tool_chars = 900;

/// A reasoning trace is context, not the answer: the card shows where the model started, not every token it spent.
pub const max_reasoning_chars = 1200;

/// A run of characters with no space in it — a shell command, a path, a JSON blob — is cut this often.
pub const max_run_chars = 72;

pub const field_id = "chat.input";

pub const settingsInputs = enum { model, base_url, api_key, max_steps, reasoning_effort, thinking, thinking_budget, vendor_model };

pub const Role = enum { user, assistant, tool, @"error" };

/// A tool line's verdict, re-exported so the view never reaches past the model for it.
pub const ToolStatus = tool_view.Status;

/// One line of the conversation as the pane draws it.
pub const Line = struct {
    role: Role,
    text: []const u8,
    /// What the model thought before writing `text`, when the vendor says: drawn dimmed, above the answer.
    reasoning: []const u8 = "",
    /// A long trace is context, not the answer: it starts folded, and one click opens it.
    show_thinking: bool = false,
    /// A tool line's verdict, parsed from its report: the pane tints the head with it.
    status: tool_view.Status = .plain,
    /// A tool line's one-line head — `command · seq 1 5` — drawn above its body.
    headline: []const u8 = "",
    /// The report's own numbers (`exit 0 · 148 bytes`), drawn beside the head once the call comes back.
    note: []const u8 = "",
    /// The call this line reports on, so a report fills the line its call opened instead of adding a second one.
    call_id: []const u8 = "",
    /// True between the call and its report: the line is waiting for the answer it will carry.
    awaiting: bool = false,
    /// A tool line opens folded: the head already says what happened, and the output waits for a click.
    expanded: bool = false,
    /// The turn as the pane draws it: paragraphs, headings, bullets and code, parsed once so the view never parses.
    blocks: []const markdown.Block = &.{},
};

/// One row of the sidebar: what a person needs to pick the chat again.
pub const Chat = struct {
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    /// The model this chat asks, so its chip is right before the transcript has been read.
    model: []const u8,
    messages: usize,
    updated_at: i64,
};

pub const Status = enum { connecting, idle, running, failed };

/// What a settings message is telling the person: a hint, a confirmation, or something to fix.
pub const NoticeKind = enum { info, ok, err };

/// Which face the settings pane shows: the form, or the same settings as one JSON document.
pub const SettingsMode = enum { form, json };

/// The pane's rail: one card per decision, and the rail picks which one is on screen.
pub const Section = enum { agent, koneksi, perilaku, lanjutan, tools };

/// What the last connection test said, so the button's status line is never a decoration.
pub const TestState = enum { untested, stale, testing, ok, failed };

/// The language the pane speaks: Indonesian as the mock spells it, or English for the rest of the app.
pub const Language = enum { id, en };

/// What the head of the pane reports about the auto-save.
pub const SaveState = enum { idle, pending, saving, reading, invalid };

pub const Provider = enum { scripted, openai, anthropic };

pub const settings_fields = [_]struct { id: []const u8, label: []const u8 }{
    .{ .id = "settings.model", .label = "Nama agent" },
    .{ .id = "settings.base_url", .label = "Endpoint" },
    .{ .id = "settings.api_key", .label = "API key" },
    .{ .id = "settings.max_steps", .label = "Langkah maksimal" },
    .{ .id = "settings.reasoning_effort", .label = "Reasoning effort" },
    .{ .id = "settings.thinking", .label = "Thinking" },
    .{ .id = "settings.thinking_budget", .label = "Thinking budget (token)" },
    .{ .id = "settings.vendor_model", .label = "Model" },
};

/// What this window typed for one model. The backend never sends a key back, so the pane keeps its own draft.
pub const KeyDraft = struct {
    name: [64:0]u8 = [_:0]u8{0} ** 64,
    name_len: usize = 0,
    text: [256:0]u8 = [_:0]u8{0} ** 256,
    text_len: usize = 0,
};

/// What the settings pane holds: the values the backend reported, plus the draft the fields edit.
pub const Settings = struct {
    open: bool = false,
    /// A read is in flight: the pane says so instead of looking frozen.
    loading: bool = false,
    /// The form was edited since the last read, so it is not what the backend is running yet.
    dirty: bool = false,
    /// Which face the pane shows; the JSON face is the same settings as one document.
    mode: SettingsMode = .form,
    /// Which card the rail put on screen.
    section: Section = .agent,
    /// Which language the pane's copy is in; the toggle in the head switches it.
    language: Language = .id,
    /// The last connection test: "belum diuji" until the button proves the endpoint and the key.
    test_state: TestState = .untested,
    test_message: [160:0]u8 = [_:0]u8{0} ** 160,
    test_len: usize = 0,
    /// When the coalesced save is due, on the wall clock in ms; null means nothing is scheduled.
    auto_due_ms: ?i64 = null,
    /// A pause this long counts as done typing. Zero sends on the next frame, which is what a test drives.
    debounce_ms: i64 = 600,
    /// A PATCH is out: the head says so until the answer lands.
    saving: bool = false,
    /// The save in flight started in the JSON box, so that box is the draft and not the answer.
    save_from_json: bool = false,
    /// The ceiling and the timeout the backend reported, kept as numbers so a document can be written from the form.
    steps_backend: usize = 8,
    timeout_sec: u32 = 30,
    notice_kind: NoticeKind = .info,
    provider: Provider = .scripted,
    model: [128:0]u8 = [_:0]u8{0} ** 128,
    model_len: usize = 0,
    base_url: [256:0]u8 = [_:0]u8{0} ** 256,
    base_url_len: usize = 0,
    api_key: [256:0]u8 = [_:0]u8{0} ** 256,
    api_key_len: usize = 0,
    /// Set while the person is replacing a key: a read must not put the stored one back under the caret.
    key_replacing: bool = false,
    /// What was typed for each model here, so a read landing mid-typing cannot make the key look lost.
    key_drafts: [8]KeyDraft = [_]KeyDraft{.{}} ** 8,
    key_draft_count: usize = 0,
    max_steps: [16:0]u8 = [_:0]u8{0} ** 16,
    max_steps_len: usize = 0,
    /// The reasoning knobs as typed for this model: an empty one means the vendor is sent nothing.
    reasoning_effort: [16:0]u8 = [_:0]u8{0} ** 16,
    reasoning_effort_len: usize = 0,
    thinking: [8:0]u8 = [_:0]u8{0} ** 8,
    thinking_len: usize = 0,
    thinking_budget: [16:0]u8 = [_:0]u8{0} ** 16,
    thinking_budget_len: usize = 0,
    /// The model name this agent asks: agents may share one, and their names need not look like vendor ids.
    vendor_model: [128:0]u8 = [_:0]u8{0} ** 128,
    vendor_model_len: usize = 0,
    mcp_http: [160:0]u8 = [_:0]u8{0} ** 160,
    mcp_http_len: usize = 0,
    mcp_stdio: [64:0]u8 = [_:0]u8{0} ** 64,
    mcp_stdio_len: usize = 0,
    notice: [160:0]u8 = [_:0]u8{0} ** 160,
    notice_len: usize = 0,
    tools: [16]Tool = undefined,
    tool_count: usize = 0,
    /// The tools this agent may NOT use, by name; nothing off means every one, which is the default.
    tool_off: [16][48:0]u8 = [_][48:0]u8{[_:0]u8{0} ** 48} ** 16,
    tool_off_count: usize = 0,
    /// A list that names no tool at all: the agent runs with none, which a document spells `[]`.
    tool_off_all: bool = false,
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
        /// The vendor behind the name: what the picker row and the chips say beside it.
        vendor: [16:0]u8 = [_:0]u8{0} ** 16,
        vendor_len: usize = 0,
        model: [128:0]u8 = [_:0]u8{0} ** 128,
        model_len: usize = 0,
        /// Whether the backend has a key stored for this agent: a flag, never the key.
        key_set: bool = false,

        pub fn text(self: *const Model) []const u8 {
            return self.name[0..self.name_len];
        }

        pub fn vendorText(self: *const Model) []const u8 {
            return self.vendor[0..self.vendor_len];
        }

        /// The model this agent asks: two agents may share one, so the name alone never says which.
        pub fn modelText(self: *const Model) []const u8 {
            return self.model[0..self.model_len];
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

    fn rememberToolOff(self: *Settings, name: []const u8) void {
        if (self.tool_off_count >= self.tool_off.len or name.len == 0) return;
        if (!self.toolEnabled(name)) return;
        const slot = &self.tool_off[self.tool_off_count];
        const length = @min(name.len, slot.len - 1);
        @memcpy(slot[0..length], name[0..length]);
        slot[length] = 0;
        self.tool_off_count += 1;
    }

    pub fn baseText(self: *const Settings) []const u8 {
        return self.base_url[0..self.base_url_len];
    }

    pub fn keyText(self: *const Settings) []const u8 {
        return self.api_key[0..self.api_key_len];
    }

    /// Keep what was just typed under the model it was typed for, so a read cannot wipe the box under the caret.
    fn rememberKey(self: *Settings) void {
        self.rememberKeyFor(self.modelText(), self.keyText());
    }

    /// The same for a key that arrived in a document, or for one typed into the field.
    fn rememberKeyFor(self: *Settings, model: []const u8, text: []const u8) void {
        if (model.len == 0) return;
        for (self.key_drafts[0..self.key_draft_count]) |*draft| {
            if (!std.mem.eql(u8, draft.name[0..draft.name_len], model)) continue;
            draft.text_len = putInto(draft.text[0..], text);
            return;
        }
        if (self.key_draft_count >= self.key_drafts.len) return;
        const draft = &self.key_drafts[self.key_draft_count];
        draft.name_len = putInto(draft.name[0..], model);
        draft.text_len = putInto(draft.text[0..], text);
        self.key_draft_count += 1;
    }

    /// The key this window typed for a model, or an empty slice when it never typed one.
    fn draftedKey(self: *const Settings, model: []const u8) []const u8 {
        for (self.key_drafts[0..self.key_draft_count]) |draft| {
            if (std.mem.eql(u8, draft.name[0..draft.name_len], model)) return draft.text[0..draft.text_len];
        }
        return "";
    }

    pub fn stepsText(self: *const Settings) []const u8 {
        return self.max_steps[0..self.max_steps_len];
    }

    pub fn effortText(self: *const Settings) []const u8 {
        return self.reasoning_effort[0..self.reasoning_effort_len];
    }

    pub fn thinkingText(self: *const Settings) []const u8 {
        return self.thinking[0..self.thinking_len];
    }

    pub fn budgetText(self: *const Settings) []const u8 {
        return self.thinking_budget[0..self.thinking_budget_len];
    }

    pub fn vendorModelText(self: *const Settings) []const u8 {
        return self.vendor_model[0..self.vendor_model_len];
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

    /// Whether this agent may use one tool: everything is on until someone turns one off.
    pub fn toolEnabled(self: *const Settings, name: []const u8) bool {
        if (self.tool_off_all) return false;
        for (self.tool_off[0..self.tool_off_count]) |off| {
            if (std.mem.eql(u8, std.mem.sliceTo(&off, 0), name)) return false;
        }
        return true;
    }

    pub fn testText(self: *const Settings) []const u8 {
        return self.test_message[0..self.test_len];
    }

    /// Whether the agent the form is showing has a key stored, so the pane can say so without ever holding one.
    pub fn keyExists(self: *const Settings) bool {
        for (self.modelsView()) |model| {
            if (std.mem.eql(u8, model.text(), self.modelText())) return model.key_set;
        }
        return false;
    }

    pub fn toolsView(self: *const Settings) []const Tool {
        return self.tools[0..self.tool_count];
    }

    pub fn modelsView(self: *const Settings) []const Model {
        return self.models[0..self.model_count];
    }

    /// What the head of the pane can report about the auto-save, without naming any colour or wording.
    pub fn saveState(self: *const Settings) SaveState {
        if (self.loading) return .reading;
        if (self.saving) return .saving;
        if (self.notice_kind == .err) return .invalid;
        if (self.dirty) return .pending;
        return .idle;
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

    /// The models document as the backend last reported it, so the JSON face can keep what it did not edit.
    settings_arena: std.heap.ArenaAllocator,
    settings_models: std.json.Value = .{ .null = {} },
    /// The MCP servers the backend named, kept so a form save can carry them back unchanged.
    settings_servers: std.json.Value = .{ .null = {} },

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
    /// The transcript is being read: the pane names the chat it is opening instead of sitting blank.
    loading: bool = false,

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
    /// One click target per rail item, so a section is chosen without a closure.
    rail_ctxs: [5]ChoiceCtx = undefined,
    /// One click target per tool row in the pane's Tools card.
    tool_ctxs: [16]ChoiceCtx = undefined,
    settings_json: input.Field = undefined,
    /// The model the open chat asks, as the backend reports it.
    showing_model: [64:0]u8 = [_:0]u8{0} ** 64,
    showing_model_len: usize = 0,
    settings_model_ctxs: [8]ModelPickCtx = undefined,
    /// One context per effort and per switch chip under the reasoning fields.
    effort_ctxs: [8]ChoiceCtx = undefined,
    thinking_ctxs: [4]ChoiceCtx = undefined,
    /// The header's agent picker: open means the model card floats under its trigger.
    picker_open: bool = false,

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
    /// The same for a transcript line's fold: one context per line, so a click knows which trace it opens.
    line_ctxs: [max_lines]LineCtx = undefined,

    pub const RowCtx = struct {
        vm: *ViewModel,
        index: usize,
    };

    pub const LineCtx = struct {
        vm: *ViewModel,
        line: usize,
    };

    /// A quick pick under a reasoning field: the pane owns one context per chip, so a click knows which value.
    pub const ChoiceCtx = struct {
        vm: *ViewModel,
        index: usize,
    };

    /// Which field a settings edit belongs to: the callback gets one of these, never a closure.
    pub const SettingsCtx = struct {
        vm: *ViewModel,
        which: settingsInputs,
    };

    /// A model chip inside the settings pane: it fills the form instead of switching a chat.
    pub const ModelPickCtx = struct {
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
            .settings_arena = std.heap.ArenaAllocator.init(gpa),
            .lines_arena = std.heap.ArenaAllocator.init(gpa),
        };
        return self;
    }

    pub fn deinit(self: *ViewModel) void {
        self.closeStream();
        if (self.work) |pending| pending.destroy(self.gpa);
        self.work = null;
        self.chats_arena.deinit();
        self.settings_arena.deinit();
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
            .radius = glinlandui.props.Radius.all(10),
            .pad = glinlandui.props.Pad.axes(11, 12),
            .border = .{ .width = .{ .px = 1 }, .color = theme.colors.divider },
            .w = .grow,
            .h = .{ .fixed = 40 },
            .on_change = .{ .f = onDraft, .ctx = self },
            .on_submit = .{ .f = onSubmit, .ctx = self },
        };
        self.field.bind();
        for (&self.line_ctxs, 0..) |*ctx, index| ctx.* = .{ .vm = self, .line = index };
        for (&self.effort_ctxs, 0..) |*ctx, index| ctx.* = .{ .vm = self, .index = index };
        for (&self.rail_ctxs, 0..) |*ctx, index| ctx.* = .{ .vm = self, .index = index };
        for (&self.tool_ctxs, 0..) |*ctx, index| ctx.* = .{ .vm = self, .index = index };
        for (&self.thinking_ctxs, 0..) |*ctx, index| ctx.* = .{ .vm = self, .index = index };
        inline for (settings_fields, 0..) |entry, index| {
            self.settings_ctxs[index] = .{ .vm = self, .which = @enumFromInt(index) };
            self.settings_boxes[index] = settingsField(entry.id, theme, &self.settings_ctxs[index]);
        }
        self.settings_json = settingsField("settings.json", theme, &self.settings_ctxs[0]);
        self.settings_json.h = .{ .fixed = 180 };
        self.settings_json.multiline = true;
        // The caret's line is kept in view by the pane's own scroll container, not by the field.
        self.settings_json.scroll_id = "app.settings.form";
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

    /// The transcript is in flight: the pane says which chat it is opening rather than looking empty.
    pub fn isLoading(self: *const ViewModel) bool {
        return self.loading;
    }

    pub fn busy(self: *const ViewModel) bool {
        return self.running or (self.work != null);
    }

    pub fn canSend(self: *const ViewModel) bool {
        // A run in flight does not block the pen: the backend keeps the turn and spends it next.
        return self.hasChat() and self.draftText().len > 0;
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
        if (trimmed.len == 0 or self.showing_title.len == 0) return false;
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

    /// Ask the backend to stop the run in flight; the stream reports how it ended.
    pub fn stopRun(self: *ViewModel) void {
        if (!self.running or self.showing_title.len == 0) return;
        const pending = self.beginJob(.cancel) orelse return;
        const path = std.fmt.allocPrint(pending.arena(), "/api/sessions/{s}/run", .{self.wantedId()}) catch {
            self.abandon(pending);
            return;
        };
        pending.request = .{ .method = "DELETE", .path = path };
        pending.start(self.transport);
        self.pump.set(true);
        self.say("stopping the run…", .{});
    }

    /// "New chat": pick the folder the agent will work in, then ask the backend for a session bound to it.
    pub fn newChat(self: *ViewModel) void {
        if (self.busy()) return;
        // A new chat is what the pane shows next, so the settings pane is not what stays on screen.
        self.picker_open = false;
        self.settings.open = false;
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

    /// A click on a chat row: the sidebar decides what the pane shows, so the settings pane closes first.
    pub fn select(self: *ViewModel, index: usize) void {
        if (self.settings.open) {
            self.settings.open = false;
            glinlandui.frame.setFocus(field_id);
        }
        self.picker_open = false;
        // The chat already open is still a click that puts the pane back on the conversation.
        if (index >= self.chats.len or index == self.selected) return;
        const chat = self.chats[index];
        self.selected = index;
        self.remember(chat.id);
        self.running = false;
        // The row already knows the chat, so its header and model are on screen this frame, not after the read.
        self.resetLines();
        self.showing_title = chat.title;
        self.showing_cwd = chat.cwd;
        self.showing_model_len = putInto(self.showing_model[0..], chat.model);
        self.loading = true;
        self.status = .idle;
        self.openSession(chat.id);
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
        self.loading = true;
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
        self.flushSettings();
        const waiting = self.busy() or self.settingsAwaiting();
        self.pump.set(waiting);
        if (waiting) glinlandui.frame.requestFrame();
    }

    /// A save is scheduled or out: the loop keeps asking for frames until it lands, which is what a debounce needs.
    pub fn settingsAwaiting(self: *const ViewModel) bool {
        return self.settings.dirty and (self.settings.saving or self.settings.auto_due_ms != null);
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
        // An event borrows the stream's ring buffer, which the next event overwrites: the line owns its own bytes.
        const thought = event.reasoningText();
        const reasoning = if (thought.len == 0) thought else arena.dupe(u8, thought) catch return;
        if (event.has_calls) {
            if (event.textText().len > 0) {
                const said = arena.dupe(u8, event.textText()) catch return;
                self.pushLine(.assistant, said, reasoning);
            }
            const raw = std.fmt.allocPrint(arena, "{s} {s}", .{ event.toolText(), event.argsText() }) catch return;
            self.pushCall(tool_view.renderCall(arena, raw), event.callIdText());
            return;
        }
        const role = std.meta.stringToEnum(Role, event.roleText()) orelse .tool;
        if (role == .tool) {
            self.pushReport(tool_view.renderReport(arena, event.textText()), event.callIdText());
            return;
        }
        const text = arena.dupe(u8, event.textText()) catch return;
        self.pushLine(role, text, reasoning);
    }

    fn pushLine(self: *ViewModel, role: Role, text: []const u8, reasoning: []const u8) void {
        if (self.lines.items.len >= max_lines) _ = self.lines.orderedRemove(0);
        const arena = self.lines_arena.allocator();
        const broken = breakLongRuns(arena, text, max_run_chars) catch text;
        const head = reasoning[0..@min(reasoning.len, max_reasoning_chars)];
        const trace = if (head.len == 0) head else breakLongRuns(arena, head, max_run_chars) catch head;
        // An answer is markdown: the blocks the pane draws are read here, once, and the raw text stays for tests.
        const blocks = markdown.parse(arena, broken) catch &.{};
        self.lines.append(arena, .{ .role = role, .text = broken, .reasoning = trace, .blocks = blocks }) catch return;
        self.scroll_frames = 2;
    }

    /// The call: opens the one line this tool call and its report will share.
    fn pushCall(self: *ViewModel, block: tool_view.Block, call_id: []const u8) void {
        if (self.lines.items.len >= max_lines) _ = self.lines.orderedRemove(0);
        const arena = self.lines_arena.allocator();
        self.lines.append(arena, .{
            .role = .tool,
            .text = "",
            .status = block.status,
            .headline = breakLongRuns(arena, block.headline, max_run_chars) catch block.headline,
            .call_id = arena.dupe(u8, call_id) catch "",
            .awaiting = true,
        }) catch return;
        self.scroll_frames = 2;
    }

    /// The report: fills the line its call opened, so a call and its output are one entry a click can fold.
    fn pushReport(self: *ViewModel, block: tool_view.Block, call_id: []const u8) void {
        const arena = self.lines_arena.allocator();
        const body = block.body[0..@min(block.body.len, max_tool_chars)];
        if (self.awaitingLine(call_id)) |line| {
            line.status = block.status;
            line.note = breakLongRuns(arena, block.headline, max_run_chars) catch block.headline;
            line.text = breakLongRuns(arena, body, max_run_chars) catch body;
            line.awaiting = false;
            self.scroll_frames = 2;
            return;
        }
        // A transcript that opens on a report (or a call this window never saw) still gets a line of its own.
        if (self.lines.items.len >= max_lines) _ = self.lines.orderedRemove(0);
        self.lines.append(arena, .{
            .role = .tool,
            .text = breakLongRuns(arena, body, max_run_chars) catch body,
            .status = block.status,
            .headline = breakLongRuns(arena, block.headline, max_run_chars) catch block.headline,
        }) catch return;
        self.scroll_frames = 2;
    }

    /// The line a report belongs to: its own call when the ids match, otherwise the oldest call still waiting.
    fn awaitingLine(self: *ViewModel, call_id: []const u8) ?*Line {
        if (call_id.len > 0) {
            var index = self.lines.items.len;
            while (index > 0) {
                index -= 1;
                const line = &self.lines.items[index];
                if (line.awaiting and std.mem.eql(u8, line.call_id, call_id)) return line;
            }
        }
        for (self.lines.items) |*line| {
            if (line.awaiting and line.call_id.len == 0) return line;
        }
        for (self.lines.items) |*line| {
            if (line.awaiting) return line;
        }
        return null;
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
        // Whatever the answer says, the transcript is no longer in flight.
        if (kind == .show) self.loading = false;
        if (answer.failed) return self.fail(kind, answer);
        switch (kind) {
            .list => if (answer.ok()) self.readList(answer.body) else self.refuse(answer),
            .show => if (answer.ok()) self.readShow(answer.body) else self.refuse(answer),
            .create => if (answer.ok()) self.readCreated(answer.body) else self.refuse(answer),
            .settings => if (answer.ok()) {
                // A read that lands while someone is typing must not overwrite the draft they are typing in.
                const typing = self.settings.dirty;
                self.readSettings(answer.body, .{ .keep_form = typing, .keep_json = typing });
                // The registry is the other half of what this pane shows.
                const pending = self.beginJob(.tools) orelse return;
                pending.request = .{ .path = "/api/tools" };
                pending.start(self.transport);
            } else self.settingsRefused(),
            .tools => if (answer.ok()) self.readTools(answer.body) else {},
            .save => if (answer.ok()) self.settingsSaved(answer.body) else self.settingsRefused(),
            .switch_model => if (answer.ok()) self.readSwitched(answer.body) else self.refuse(answer),
            .test_agent => if (answer.ok()) self.readTest(answer.body) else {
                self.settings.test_state = .failed;
                self.settings.test_len = putInto(self.settings.test_message[0..], "the backend did not answer");
            },
            // The run ends when the stream says so; this answer only says the request was taken.
            .cancel => if (answer.ok()) self.say("stopping the run…", .{}) else self.refuse(answer),
            .send => if (answer.status == 202) {
                const queued = std.mem.indexOf(u8, answer.body, "\"status\":\"queued\"") != null;
                self.running = true;
                self.status = .running;
                if (queued) self.say("queued — it runs when this turn ends", .{}) else self.say("the agent is working…", .{});
            } else self.refuse(answer),
            .none => {},
        }
    }

    fn fail(self: *ViewModel, kind: job.Kind, answer: api.Result) void {
        self.running = false;
        if (isSettings(kind)) {
            self.settings.loading = false;
            if (kind == .save) {
                self.settings.saving = false;
                // A failure is not retried behind the person's back: the next edit is what tries again.
                self.settings.auto_due_ms = null;
            }
            self.saySettings(.err, "{s}", .{answer.error_message});
            return;
        }
        self.status = .failed;
        self.say("{s}", .{answer.error_message});
    }

    fn isSettings(kind: job.Kind) bool {
        return kind == .settings or kind == .tools or kind == .save;
    }

    fn settingsRefused(self: *ViewModel) void {
        self.settings.loading = false;
        self.settings.saving = false;
        self.settings.auto_due_ms = null;
        self.saySettings(.err, "the backend refused that change", .{});
    }

    /// The answer to a save: an edit that arrived while it was out is the next save, not something it overwrites.
    fn settingsSaved(self: *ViewModel, body: []const u8) void {
        const from_json = self.settings.save_from_json;
        self.settings.save_from_json = false;
        self.settings.saving = false;
        // The replacement is over: the answer's own document is what the key box shows from here.
        self.settings.key_replacing = false;
        const superseded = self.settings.auto_due_ms != null;
        self.settings.dirty = superseded;
        self.readSettings(body, .{
            .keep_form = superseded,
            .keep_json = from_json or superseded,
        });
        if (superseded) {
            self.saySettings(.info, "saving the rest of the draft…", .{});
            return;
        }
        self.saySettings(.ok, "saved — the next run uses it", .{});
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
                .model = session.model,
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
        self.loading = false;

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
        self.running = read.session.running;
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
            self.pushReport(tool_view.renderReport(arena, message.content), message.tool_call_id);
            return;
        }
        // The thinking rides on the turn it produced, even when that turn only asked for a tool.
        if (role == .assistant and message.reasoning.len > 0) {
            self.pushLine(.assistant, message.content, message.reasoning);
        } else if (message.content.len > 0) {
            self.pushLine(role, message.content, "");
        }
        for (message.tool_calls) |call| {
            const raw = std.fmt.allocPrint(arena, "{s} {s}", .{ call.name, call.arguments }) catch continue;
            self.pushCall(tool_view.renderCall(arena, raw), call.id);
        }
    }

    // ---- settings -----------------------------------------------------------------------------

    /// The sidebar's settings icon: show the pane at once, then fill it with what the backend says.
    pub fn openSettings(self: *ViewModel) void {
        self.picker_open = false;
        self.settings.open = true;
        self.settings.mode = .form;
        glinlandui.frame.setFocus(settings_fields[0].id);
        self.readBackendSettings();
    }

    pub fn closeSettings(self: *ViewModel) void {
        self.settings.open = false;
        glinlandui.frame.setFocus(field_id);
    }

    /// The segmented toggle in the pane's head: the form, or the same settings as one document.
    pub fn setMode(self: *ViewModel, mode: SettingsMode) void {
        if (self.settings.mode == mode) return;
        self.settings.mode = mode;
        // The document is written from the form as it stands, so the JSON face never shows a stale value.
        if (mode == .json) self.rebuildDocument();
        glinlandui.frame.setFocus(switch (mode) {
            .form => settings_fields[0].id,
            .json => "settings.json",
        });
    }

    /// One tool turned off, or back on: the list is the agent's, so it is saved like any other field.
    pub fn toggleAgentTool(self: *ViewModel, name: []const u8) void {
        // Everything was off: turning one on leaves exactly the others off, which is what the list has to say.
        if (self.settings.tool_off_all) {
            self.settings.tool_off_all = false;
            self.settings.tool_off_count = 0;
            for (self.settings.toolsView()) |tool| {
                const other = tool.name[0..tool.name_len];
                if (!std.mem.eql(u8, other, name)) self.settings.rememberToolOff(other);
            }
            self.markEdited(true);
            return;
        }
        if (self.settings.toolEnabled(name)) {
            self.settings.tool_off_all = false;
            self.settings.rememberToolOff(name);
        } else {
            var at: usize = 0;
            while (at < self.settings.tool_off_count) : (at += 1) {
                if (!std.mem.eql(u8, std.mem.sliceTo(&self.settings.tool_off[at], 0), name)) continue;
                var shift = at;
                while (shift + 1 < self.settings.tool_off_count) : (shift += 1) {
                    self.settings.tool_off[shift] = self.settings.tool_off[shift + 1];
                }
                self.settings.tool_off_count -= 1;
                if (self.settings.tool_off_count == 0) self.settings.tool_off_all = false;
                break;
            }
        }
        self.markEdited(true);
    }

    /// An edit to the draft: what the backend runs is stale now, and a pause is what commits it.
    fn markEdited(self: *ViewModel, immediate: bool) void {
        if (self.settings.notice_kind == .err) self.saySettings(.info, "the next pause saves it", .{});
        // The connection was proven against the old values: the status line says so again.
        if (self.settings.test_state == .ok or self.settings.test_state == .failed) self.settings.test_state = .stale;
        self.settings.dirty = true;
        self.settings.auto_due_ms = wallMs(self.io) + if (immediate) 0 else self.settings.debounce_ms;
    }

    /// The message under the form: a hint, a confirmation, or the one thing to fix.
    fn saySettings(self: *ViewModel, kind: NoticeKind, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.settings.notice, fmt, args) catch "";
        self.settings.notice_len = written.len;
        self.settings.notice_kind = kind;
    }

    /// The provider toggle is a change like any other: it leaves the moment it is clicked.
    pub fn chooseProvider(self: *ViewModel, provider: Provider) void {
        if (self.settings.provider == provider) return;
        self.settings.provider = provider;
        self.markEdited(true);
    }

    /// Throw the draft away and read the backend again: the way back from a value the backend would refuse.
    pub fn reloadSettings(self: *ViewModel) void {
        self.settings.dirty = false;
        self.settings.auto_due_ms = null;
        self.readBackendSettings();
    }

    /// The language toggle: one click switches every word the pane says.
    pub fn setLanguage(self: *ViewModel, language: Language) void {
        self.settings.language = language;
    }

    /// The rail, by the index of the item that was clicked.
    pub fn selectSectionIndex(self: *ViewModel, index: usize) void {
        if (index > @intFromEnum(Section.tools)) return;
        self.selectSection(@enumFromInt(index));
    }

    /// The rail: one card at a time, so a pane this tall never becomes a scavenger hunt.
    pub fn selectSection(self: *ViewModel, section: Section) void {
        self.settings.section = section;
        glinlandui.frame.setFocus(settings_fields[0].id);
    }

    /// `Ganti key` empties the draft and puts the caret in it; the key already stored stays until a save names another.
    pub fn gantiKey(self: *ViewModel) void {
        self.settings.api_key_len = 0;
        // A replacement starts now: a read landing mid-typing must leave this box alone, and an empty one keeps the stored key.
        self.settings.key_replacing = true;
        glinlandui.frame.setFocus(settings_fields[2].id);
    }

    /// `+ Agent baru`: one more entry that copies this form, saved the way every other edit is.
    pub fn addAgent(self: *ViewModel) void {
        if (self.work != null) return self.commitAgent();
        self.commitAgent();
    }

    fn commitAgent(self: *ViewModel) void {
        const models = self.settings.modelsView();
        if (models.len >= self.settings.models.len) return self.saySettings(.err, "paling banyak delapan agent", .{});
        const name = nextAgentName(models);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const form = self.formModel(arena.allocator());
        const grown = wire.withAgent(self.settings_arena.allocator(), self.settings_models, name, form) catch
            return self.saySettings(.err, "the new agent could not be prepared", .{});
        self.settings_models = grown;
        self.settings.model_len = putInto(self.settings.model[0..], name);
        self.settings.section = .agent;
        self.markEdited(true);
        self.saySettings(.info, "menambah agent {s}", .{name});
    }

    /// `Uji koneksi`: one tiny completion through this agent, answered by the backend.
    pub fn testConnection(self: *ViewModel) void {
        const pending = self.beginJob(.test_agent) orelse return;
        const arena = pending.arena();
        const quoted = quote(arena, self.settings.modelText()) catch {
            self.abandon(pending);
            return;
        };
        const body = std.fmt.allocPrint(arena, "{{\"agent\":{s}}}", .{quoted}) catch {
            self.abandon(pending);
            return;
        };
        pending.request = .{ .method = "POST", .path = "/api/config/test", .body = body };
        pending.start(self.transport);
        self.pump.set(true);
        self.settings.test_state = .testing;
        self.settings.test_len = putInto(self.settings.test_message[0..], "");
    }

    /// What the test said: the vendor's own words when it did not answer, and a plain ok when it did.
    fn readTest(self: *ViewModel, body: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const outcome = wire.testOutcome(arena.allocator(), body) catch {
            self.settings.test_state = .failed;
            self.settings.test_len = putInto(self.settings.test_message[0..], "the answer was not what this app expects");
            return;
        };
        self.settings.test_state = if (outcome.ok) .ok else .failed;
        self.settings.test_len = putInto(self.settings.test_message[0..], outcome.message);
    }

    /// A model chip inside the pane fills the field, and the fill is the change.
    pub fn fillModel(self: *ViewModel, name: []const u8) void {
        self.settings.model_len = putInto(self.settings.model[0..], name);
        // A key belongs to its agent, not to the box: the switch shows the key that agent really has.
        self.fillKeyFor(name);
        self.markEdited(true);
    }

    /// The key box shows one agent's key: the draft this window typed for it, else the value the file holds.
    fn fillKeyFor(self: *ViewModel, name: []const u8) void {
        const typed = self.settings.draftedKey(name);
        if (typed.len > 0) {
            self.settings.api_key_len = putInto(self.settings.api_key[0..], typed);
            return;
        }
        const stored = self.storedKeyNamed(name);
        self.settings.api_key_len = putInto(self.settings.api_key[0..], stored);
    }

    /// The key the backend's document carries for one agent, or an empty slice when it names none.
    fn storedKeyNamed(self: *const ViewModel, name: []const u8) []const u8 {
        if (name.len == 0 or self.settings_models != .object) return "";
        const entry = self.settings_models.object.get(name) orelse return "";
        if (entry != .object) return "";
        const key = entry.object.get("api_key") orelse return "";
        return if (key == .string) key.string else "";
    }

    /// The same, by index into the list the pane is showing.
    pub fn pickModel(self: *ViewModel, index: usize) void {
        const models = self.settings.modelsView();
        if (index >= models.len) return;
        self.fillModel(models[index].text());
    }

    fn readBackendSettings(self: *ViewModel) void {
        self.settings.loading = true;
        if (self.work != null) {
            self.settings.refresh_pending = true;
            return;
        }
        const pending = self.beginJob(.settings) orelse return;
        pending.request = .{ .path = "/api/config" };
        pending.start(self.transport);
        self.pump.set(true);
        self.saySettings(.info, "reading the backend's settings…", .{});
    }

    /// The step ceiling the form asks for, or null when it is not what the backend accepts.
    fn stepsOrNull(self: *const ViewModel) ?usize {
        const text = std.mem.trim(u8, self.settings.stepsText(), " \t");
        if (text.len == 0) return null;
        const steps = std.fmt.parseInt(usize, text, 10) catch return null;
        return if (steps >= 1 and steps <= 64) steps else null;
    }

    /// The tools this agent may use, by name; an empty list means all of them and is what the document carries.
    fn enabledTools(self: *const ViewModel, allocator: std.mem.Allocator) []const []const u8 {
        if (self.settings.tool_off_count == 0 and !self.settings.tool_off_all) return &.{};
        const names = allocator.alloc([]const u8, self.settings.tool_count) catch return &.{};
        var at: usize = 0;
        for (self.settings.tools[0..self.settings.tool_count]) |entry| {
            const name = entry.name[0..entry.name_len];
            if (!self.settings.toolEnabled(name)) continue;
            names[at] = name;
            at += 1;
        }
        return names[0..at];
    }

    /// What a provider name means to this window, and the one it shows when it is not one it knows.
    fn providerOf(name: []const u8) Provider {
        return std.meta.stringToEnum(Provider, name) orelse .scripted;
    }

    fn endpointOk(self: *const ViewModel) bool {
        // `scripted` answers offline and needs no endpoint at all; a real provider needs one to dial.
        if (self.settings.provider == .scripted) return true;
        const base = std.mem.trim(u8, self.settings.baseText(), " \t");
        return std.mem.startsWith(u8, base, "http://") or std.mem.startsWith(u8, base, "https://");
    }

    /// The auto-save: once the keyboard has been still for the debounce, the coalesced change leaves.
    fn flushSettings(self: *ViewModel) void {
        const due = self.settings.auto_due_ms orelse return;
        if (!self.settings.dirty or self.work != null) return;
        if (wallMs(self.io) < due) return;
        self.settings.auto_due_ms = null;
        self.commitSettings();
    }

    /// One PATCH from whichever face the pane shows; what the backend would refuse never leaves the window.
    fn commitSettings(self: *ViewModel) void {
        if (self.work != null) return;
        if (self.settings.mode == .json) return self.commitJson();
        // Nothing is written before the backend's own document is in hand: a save built from an unread list erases agents.
        if (self.settings_models == .null) {
            self.settings.auto_due_ms = wallMs(self.io) + 200;
            return;
        }
        const model = std.mem.trim(u8, self.settings.modelText(), " \t");
        if (model.len == 0) return self.saySettings(.err, "a model name is required", .{});
        if (self.stepsOrNull() == null) return self.saySettings(.err, "max steps is a whole number from 1 to 64", .{});
        if (!self.endpointOk()) return self.saySettings(.err, "the endpoint must start with http:// or https://", .{});
        // A vendor agent with no key cannot run, so the form refuses here instead of saving a run that will fail.
        if (self.settings.provider != .scripted and std.mem.trim(u8, self.settings.keyText(), " \t").len == 0 and !self.settings.keyExists()) {
            return self.saySettings(.err, "this provider needs an api key: fill the key field", .{});
        }
        // Both faces save the same thing: the form's entry laid over the backend's document, so nothing is lost between them.
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const form = self.formModel(arena.allocator());
        const text = wire.documentWithForm(arena.allocator(), form.name, self.settings_models, self.settings_servers, form, false) catch
            return self.saySettings(.err, "that change could not be written as a settings document", .{});
        const patch = wire.patch(arena.allocator(), text) catch
            return self.saySettings(.err, "that change could not be read back", .{});
        self.sendPatch(patch);
    }

    /// The other face: the document is parsed as it stands, so a pause after a paste is what commits it.
    fn commitJson(self: *ViewModel) void {
        const text = std.mem.trim(u8, self.settings.jsonText(), " \t\r\n");
        if (text.len == 0) return self.saySettings(.err, "the JSON box is empty", .{});
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const read = wire.patch(arena.allocator(), text) catch
            return self.saySettings(.err, "that is not a JSON settings object — nothing was sent", .{});
        if (read.model) |model| {
            if (std.mem.trim(u8, model, " \t").len == 0) return self.saySettings(.err, "the model in that document is empty", .{});
        }
        if (read.max_steps) |steps| {
            if (steps == 0 or steps > 64) return self.saySettings(.err, "max_steps in that document is 1 to 64", .{});
        }
        // A key pasted into the document is what the form must show afterwards, exactly like one typed there.
        if (read.agents) |agents| self.rememberDocumentKeys(agents);
        self.settings.save_from_json = true;
        self.sendPatch(read);
    }

    /// Keep every key a pasted document carries, so the form and the JSON agree after the save lands too.
    fn rememberDocumentKeys(self: *ViewModel, models: std.json.Value) void {
        if (models != .object) return;
        var iterator = models.object.iterator();
        while (iterator.next()) |item| {
            if (item.value_ptr.* != .object) continue;
            const key = item.value_ptr.object.get("api_key") orelse continue;
            if (key != .string) continue;
            self.settings.rememberKeyFor(item.key_ptr.*, key.string);
        }
    }

    /// The document the JSON face shows for the form as it stands, so switching never shows a different value.
    fn rebuildDocument(self: *ViewModel) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const form = self.formModel(arena.allocator());
        const written = wire.documentWithForm(arena.allocator(), form.name, self.settings_models, self.settings_servers, form, true) catch return;
        self.settings.json_len = putInto(self.settings.json[0..], written);
    }

    /// Pretty-print the document in the box, so a one-line paste becomes something a person can read.
    pub fn formatJson(self: *ViewModel) void {
        const text = std.mem.trim(u8, self.settings.jsonText(), " \t\r\n");
        if (text.len == 0) return self.saySettings(.err, "the JSON box is empty", .{});
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const read = wire.patch(arena.allocator(), text) catch
            return self.saySettings(.err, "that is not a JSON settings object", .{});
        const written = wire.patchText(arena.allocator(), read) catch
            return self.saySettings(.err, "the document could not be written back", .{});
        self.settings.json_len = putInto(self.settings.json[0..], written);
        self.saySettings(.ok, "formatted the document", .{});
    }

    /// Copy the document out, so it can be pasted into a file or another window.
    pub fn copyJson(self: *ViewModel) void {
        const text = self.settings.jsonText();
        if (text.len == 0) return;
        glinlandui.clipboard.write(text);
        self.saySettings(.ok, "copied the settings JSON", .{});
    }

    /// The MCP entry points are commands a person pastes into another client, so one click copies one.
    pub fn copyMcpHttp(self: *ViewModel) void {
        glinlandui.clipboard.write(self.settings.mcpHttpText());
        self.saySettings(.ok, "copied the HTTP endpoint", .{});
    }

    pub fn copyMcpStdio(self: *ViewModel) void {
        glinlandui.clipboard.write(self.settings.mcpStdioText());
        self.saySettings(.ok, "copied the stdio command", .{});
    }

    fn sendPatch(self: *ViewModel, patch: wire.Patch) void {
        const pending = self.beginJob(.save) orelse return;
        const body = patch.body(pending.arena()) catch {
            self.abandon(pending);
            return;
        };
        pending.request = .{ .method = "PATCH", .path = "/api/config", .body = body };
        pending.start(self.transport);
        self.settings.saving = true;
        self.pump.set(true);
        self.saySettings(.info, "saving…", .{});
    }

    /// This chat only: the next run asks the new model, every other chat keeps its own. The picker closes on a pick.
    pub fn chooseModel(self: *ViewModel, name: []const u8) void {
        self.picker_open = false;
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

    /// The header's agent picker: one click opens it under its trigger, another closes it again.
    pub fn togglePicker(self: *ViewModel) void {
        self.picker_open = !self.picker_open;
    }

    /// The effort values this model is known to take: the quick picks under the field, never a gate on what may be typed.
    pub fn effortChoices(self: *const ViewModel) []const []const u8 {
        return catalog.effortsFor(self.reasoningModelId());
    }

    pub fn thinkingChoices(_: *const ViewModel) []const []const u8 {
        return &catalog.thinking_choices;
    }

    /// Whether a switch chip is the one in force: nothing typed at all means "off", the state that sends no field.
    pub fn thinkingSelected(self: *const ViewModel, choice: []const u8) bool {
        const current = self.settings.thinkingText();
        if (std.mem.eql(u8, choice, "off")) return !catalog.isThinkingChoice(current);
        return std.mem.eql(u8, current, choice);
    }

    /// A click on an effort chip: it fills the field, and the pause after the click is what saves it.
    pub fn pickEffort(self: *ViewModel, index: usize) void {
        const choices = self.effortChoices();
        if (index >= choices.len) return;
        self.setSettingsValue(.reasoning_effort, choices[index]);
    }

    /// A click on a switch chip: "off" is the empty value, which is how the entry sends nothing at all.
    pub fn pickThinking(self: *ViewModel, index: usize) void {
        if (index >= catalog.thinking_choices.len) return;
        const value = catalog.thinking_choices[index];
        self.setSettingsValue(.thinking, if (std.mem.eql(u8, value, "off")) "" else value);
    }

    /// The vendor id the catalog is matched on: this entry's own `model`, else the name the picker shows.
    fn reasoningModelId(self: *const ViewModel) []const u8 {
        if (self.settings_models == .object) {
            if (self.settings_models.object.get(self.settings.modelText())) |entry| {
                if (entry != .object) return self.settings.modelText();
                const model = entry.object.get("model") orelse return self.settings.modelText();
                if (model != .string or model.string.len == 0) return self.settings.modelText();
                return model.string;
            }
        }
        return self.settings.modelText();
    }

    /// A transcript line's fold: the trace is context, so one click hides it and another brings it back.
    pub fn toggleThinking(self: *ViewModel, line: usize) void {
        if (line >= self.lines.items.len) return;
        if (self.lines.items[line].reasoning.len == 0) return;
        self.lines.items[line].show_thinking = !self.lines.items[line].show_thinking;
        // A fold is not a new turn: the pane keeps the reader where they were instead of following the bottom.
    }

    /// A click on a tool head: its output folds away or comes back, and a line with nothing under it does nothing.
    pub fn toggleTool(self: *ViewModel, line: usize) void {
        if (line >= self.lines.items.len) return;
        if (self.lines.items[line].text.len == 0) return;
        self.lines.items[line].expanded = !self.lines.items[line].expanded;
    }

    /// A row of the picker, by index into the list it is showing: the same change the chips raise.
    pub fn pickAgent(self: *ViewModel, index: usize) void {
        const models = self.settings.modelsView();
        if (index >= models.len) {
            self.picker_open = false;
            return;
        }
        self.chooseModel(models[index].text());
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

    /// A field edit: the value is the draft, and the pause after the last key is what sends it.
    pub fn setSettingsValue(self: *ViewModel, which: settingsInputs, text: []const u8) void {
        switch (which) {
            .model => self.settings.model_len = putInto(self.settings.model[0..], text),
            .base_url => self.settings.base_url_len = putInto(self.settings.base_url[0..], text),
            .api_key => {
                self.settings.api_key_len = putInto(self.settings.api_key[0..], text);
                // Typing a key is the replacement `Ganti key` promised: reads may fill this box again once it lands.
                self.settings.key_replacing = false;
                self.settings.rememberKey();
            },
            .max_steps => self.settings.max_steps_len = putInto(self.settings.max_steps[0..], text),
            .reasoning_effort => self.settings.reasoning_effort_len = putInto(self.settings.reasoning_effort[0..], text),
            .thinking => self.settings.thinking_len = putInto(self.settings.thinking[0..], text),
            .thinking_budget => self.settings.thinking_budget_len = putInto(self.settings.thinking_budget[0..], text),
            .vendor_model => self.settings.vendor_model_len = putInto(self.settings.vendor_model[0..], text),
        }
        self.markEdited(false);
    }

    /// A keystroke in the JSON box: the same draft, in the other face.
    pub fn setJsonValue(self: *ViewModel, text: []const u8) void {
        self.settings.json_len = putInto(self.settings.json[0..], text);
        self.markEdited(false);
    }

    /// What a read shows, and what of it the pane keeps because someone is already typing there.
    const Read = struct { keep_form: bool = false, keep_json: bool = false };

    /// Fill the pane from the backend. `Read.keep_*` is for a read that lands while someone is typing.
    fn readSettings(self: *ViewModel, body: []const u8, opts: Read) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const read = wire.settings(arena.allocator(), body) catch {
            self.settings.loading = false;
            self.saySettings(.err, "the settings came back in a shape this app does not know", .{});
            return;
        };
        const entries = wire.modelEntries(arena.allocator(), read.agents) catch &.{};
        // The models document outlives this call, so it is read again into the model's own arena.
        self.settings_arena.deinit();
        self.settings_arena = std.heap.ArenaAllocator.init(self.gpa);
        self.settings_models = wire.modelsValue(self.settings_arena.allocator(), body);
        self.settings_servers = read.mcp_servers;

        // A document whose default names nothing it lists (an older config, a pasted file) edits the first model it does list.
        const current = wire.modelNamed(entries, read.model) orelse if (entries.len > 0) entries[0] else null;
        if (!opts.keep_form) {
            self.settings.provider = if (current) |entry| providerOf(entry.provider) else .scripted;
            self.settings.model_len = putInto(self.settings.model[0..], if (current) |entry| entry.name else read.model);
            self.settings.base_url_len = putInto(self.settings.base_url[0..], if (current) |entry| entry.endpoint else "");
            var steps: [16]u8 = undefined;
            const written = std.fmt.bufPrint(&steps, "{d}", .{if (current) |entry| entry.max_steps else 0}) catch "";
            self.settings.max_steps_len = putInto(self.settings.max_steps[0..], written);
            self.settings.reasoning_effort_len = putInto(self.settings.reasoning_effort[0..], if (current) |entry| entry.reasoning_effort else "");
            self.settings.thinking_len = putInto(self.settings.thinking[0..], if (current) |entry| entry.thinking else "");
            self.settings.vendor_model_len = putInto(self.settings.vendor_model[0..], if (current) |entry| (if (entry.model.len > 0) entry.model else entry.name) else "");
            var budget: [16]u8 = undefined;
            const budget_text = std.fmt.bufPrint(&budget, "{d}", .{if (current) |entry| entry.thinking_budget else 0}) catch "";
            // A zero budget is what an entry that names none carries; the box says nothing rather than a misleading 0.
            self.settings.thinking_budget_len = if (std.mem.eql(u8, budget_text, "0")) 0 else putInto(self.settings.thinking_budget[0..], budget_text);
            self.settings.dirty = false;
        }
        self.settings.loading = false;
        self.settings.steps_backend = if (current) |entry| entry.max_steps else 0;
        self.settings.timeout_sec = if (current) |entry| (if (entry.shell_timeout_sec > 0) @intCast(entry.shell_timeout_sec) else 30) else 30;
        // The box shows the key the file holds for this agent, so Form and JSON say one thing; a draft typed here wins.
        if (!opts.keep_form and !self.settings.key_replacing) self.fillKeyFor(self.settings.modelText());
        self.settings.model_count = @min(entries.len, self.settings.models.len);
        for (entries[0..self.settings.model_count], 0..) |entry, index| {
            self.settings.models[index].name_len = putInto(self.settings.models[index].name[0..], entry.name);
            self.settings.models[index].vendor_len = putInto(self.settings.models[index].vendor[0..], entry.provider);
            self.settings.models[index].model_len = putInto(self.settings.models[index].model[0..], if (entry.model.len > 0) entry.model else entry.name);
            self.settings.models[index].key_set = entry.api_key_set or entry.api_key.len > 0;
            // A read that lands while someone is clicking must not undo the click: the form keeps its own list.
            if (!opts.keep_form and entry.name.len > 0 and std.mem.eql(u8, entry.name, if (current) |value| value.name else "")) {
                self.settings.tool_off_count = 0;
                self.settings.tool_off_all = false;
                if (entry.tools_set) {
                    if (entry.tools.len == 0) self.settings.tool_off_all = true;
                    for (entry.tools) |tool_name| self.settings.rememberToolOff(tool_name);
                }
            }
        }
        if (!opts.keep_json) self.settings.json_len = self.writeDocument(read);
        self.settings.mcp_http_len = putInto(self.settings.mcp_http[0..], read.mcp.http);
        self.settings.mcp_stdio_len = putInto(self.settings.mcp_stdio[0..], read.mcp.stdio);
        // A change the backend could not write to its config file is live but not saved: the head has to say so.
        if (!read.persisted) {
            self.saySettings(.err, "this is live, but the backend could not write its config file", .{});
            return;
        }
        if (self.settings.notice_kind != .err) self.saySettings(.info, "this is what the backend is running", .{});
    }

    /// The form as one entry of the document: what the JSON face shows, so the two faces cannot disagree.
    fn formModel(self: *const ViewModel, allocator: std.mem.Allocator) wire.FormModel {
        const budget = std.mem.trim(u8, self.settings.budgetText(), " \t");
        return .{
            .tools = self.enabledTools(allocator),
            .tools_set = self.settings.tool_off_count > 0 or self.settings.tool_off_all,
            .name = self.settings.modelText(),
            .model = std.mem.trim(u8, self.settings.vendorModelText(), " \t"),
            .provider = @tagName(self.settings.provider),
            .base_url = std.mem.trim(u8, self.settings.baseText(), " \t"),
            .max_steps = self.stepsOrNull() orelse self.settings.steps_backend,
            .shell_timeout_sec = self.settings.timeout_sec,
            .api_key = std.mem.trim(u8, self.settings.keyText(), " \t"),
            .stored_api_key = self.storedKey(),
            .reasoning_effort = std.mem.trim(u8, self.settings.effortText(), " \t"),
            .thinking = std.mem.trim(u8, self.settings.thinkingText(), " \t"),
            .thinking_budget = std.fmt.parseInt(u32, budget, 10) catch 0,
        };
    }

    /// The key the backend already holds for the agent the form shows: the JSON face shows the file's own value.
    fn storedKey(self: *const ViewModel) []const u8 {
        const name = self.settings.modelText();
        if (name.len == 0 or self.settings_models != .object) return "";
        const entry = self.settings_models.object.get(name) orelse return "";
        if (entry != .object) return "";
        const key = entry.object.get("api_key") orelse return "";
        return if (key == .string) key.string else "";
    }

    /// The JSON the box shows: the form's own entry laid over the backend's document, pretty when it fits.
    fn writeDocument(self: *ViewModel, read: wire.Settings) usize {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const form = self.formModel(arena.allocator());
        const default_model = if (form.name.len > 0) form.name else read.model;
        const pretty = wire.documentWithForm(arena.allocator(), default_model, self.settings_models, self.settings_servers, form, true) catch "";
        if (pretty.len > 0 and pretty.len < self.settings.json.len) return putInto(self.settings.json[0..], pretty);
        const one_line = wire.documentWithForm(arena.allocator(), default_model, self.settings_models, self.settings_servers, form, false) catch "";
        return putInto(self.settings.json[0..], one_line);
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

    /// Let go of the open chat's stream without waiting: a real socket's teardown can take as long as it likes.
    fn closeStream(self: *ViewModel) void {
        if (self.live) |live| {
            if (self.source.slow_close) {
                _ = live.retire();
            } else {
                live.close();
            }
        }
        self.live = null;
    }
};

/// Insert a line break inside a run of characters the pane cannot fit, so one long word cannot widen the column.
fn breakLongRuns(arena: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |byte| {
        if (byte == ' ' or byte == '\n' or byte == '\t') {
            run = 0;
            continue;
        }
        run += 1;
        if (run > longest) longest = run;
    }
    if (longest <= max) return text;

    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    run = 0;
    for (text) |byte| {
        if (byte == ' ' or byte == '\n' or byte == '\t') {
            run = 0;
        } else {
            run += 1;
            if (run > max) {
                try out.writer.writeByte('\n');
                run = 1;
            }
        }
        try out.writer.writeByte(byte);
    }
    return out.toOwnedSlice();
}

/// The comparator `std.mem.sort` wants: newest activity first.
fn byActivity(_: void, a: Chat, b: Chat) bool {
    return a.updated_at > b.updated_at;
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
    self.setJsonValue(text);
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

/// The name `+ Agent baru` gives the entry it copies: the first `agent-N` the document does not already carry.
fn nextAgentName(models: []const Settings.Model) []const u8 {
    const names = [_][]const u8{ "agent-2", "agent-3", "agent-4", "agent-5", "agent-6", "agent-7", "agent-8" };
    for (names) |candidate| {
        var taken = false;
        for (models) |model| {
            if (std.mem.eql(u8, model.text(), candidate)) taken = true;
        }
        if (!taken) return candidate;
    }
    return "agent-2";
}
