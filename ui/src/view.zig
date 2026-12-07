// The view: pure declaration from the model's state. A widget raises an intent; the next frame draws the answer.
const std = @import("std");
const glinlandui = @import("glinlandui");
const box = glinlandui.components.box.box;
const spacer = glinlandui.components.box.spacer;
const label = glinlandui.components.text.label;
const button = glinlandui.components.button.button;
const textField = glinlandui.components.input.textField;
const scroll = glinlandui.components.scroll.scroll;
const dropdown = glinlandui.components.dropdown.dropdown;
const frame = glinlandui.frame;
const props = glinlandui.props;
const theme_mod = glinlandui.theme;

const view_model = @import("view_model.zig");
const ViewModel = view_model.ViewModel;

const sidebar_w: props.Len = .{ .px = 268 };

/// The composer's own band: its hairline, its padding, and the field it holds.
const composer_h: f32 = 69;

/// The transcript takes what the header and the composer leave; the header's own height is measured, not assumed.
fn transcriptHeight(scope: *Scope) f32 {
    return @max(120, frame.viewport().h - headerHeight(scope) - composerHeight(scope.vm));
}

/// The composer's band this frame, plus the model menu while it is open: the transcript gives up the room.
fn composerHeight(vm: *ViewModel) f32 {
    if (!vm.picker_open) return composer_h;
    const models: f32 = @floatFromInt(vm.settings.modelsView().len);
    if (models == 0) return composer_h;
    // The card's padding and gaps, then one row per model.
    return composer_h + 6 + models * 30 + (models - 1) * 2 + 8;
}

/// What the header will be tall: its padding, the title's measured lines, the folder line and the hairline.
fn headerHeight(scope: *Scope) f32 {
    const vm = scope.vm;
    const title = if (vm.hasChat()) vm.showing_title else "No chat open";
    const size = vm.theme.type_scale.title.whole();
    const width = glinlandui.text.runWidth(title, size);
    const lines = @max(1, @ceil(width / @max(1, headerTextWidth())));
    const title_height: f32 = @as(f32, @floatFromInt(size)) * 1.22;
    return 14 + lines * title_height + 2 + @as(f32, @floatFromInt(vm.theme.type_scale.caption.whole())) * 1.2 + 1 + 12;
}

/// The one ink the theme does not name: what the pane says when something has to be fixed.
const danger = glinlandui.Color.hexC("#c4746e");

/// The other ink the theme does not name: a tool report that worked, tinted so a passing call is not read as a warning.
const okay = glinlandui.Color.hexC("#87a987");

/// What a composable reads: the theme and the model. The field and the click contexts belong to the model.
pub const Scope = struct {
    vm: *ViewModel,
    /// The row being declared, so a row's children can name it without a closure.
    row: usize = 0,
    line: usize = 0,
    /// The markdown block of the line being declared.
    block: usize = 0,
    /// What an icon button or a segment draws: the caller sets these just before it declares the box.
    glyph: []const u8 = "",
    glyph_fg: glinlandui.Color = glinlandui.Color.rgb(0, 0, 0),
    glyph_size: props.Len = .{ .px = 13 },
    /// A staged line's two other halves: the value beside its caption, and what its button raises.
    value: []const u8 = "",
    click: props.Click = .{},
    /// The id of the line being staged, so its spacer and its button get ids of their own.
    key: []const u8 = "",
};

pub fn ChatScreen(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.root" },
        .w = .grow,
        .h = .grow,
        .direction = .row,
        .bg = t.colors.background,
    }, scope, body);
}

fn body(scope: *Scope) void {
    sidebar(scope);
    edge(scope);
    conversation(scope);
}

// ---- sidebar -----------------------------------------------------------------------------------

fn sidebar(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.sidebar" },
        .direction = .column,
        .w = .{ .fixed = sidebar_w.px },
        .h = .grow,
        .bg = t.colors.surface,
        .pad = props.Pad.all(12),
        .gap = .{ .px = 8 },
    }, scope, sidebarChildren);
}

fn sidebarChildren(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.sidebar.head" },
        .direction = .row,
        .w = .grow,
        .child_align = .{ .y = .center },
        .gap = .{ .px = 6 },
    }, scope, sidebarHead);
    label(.{ .label = .{ .text = frame.formatText("recent · {d}", .{scope.vm.chats.len}), .size = t.type_scale.caption, .color = t.colors.text_done } });
    chats(scope);
    label(.{ .label = .{ .text = scope.vm.noticeText(), .size = t.type_scale.caption, .color = status_color(t, scope.vm.status) }, .wrap = true });
}

/// The header: the name of the app, then the two things a person reaches for — a new chat and the settings.
fn sidebarHead(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.sidebar.title" },
        .direction = .column,
        .w = .grow,
        .gap = .{ .px = 1 },
    }, scope, sidebarTitle);
    iconButton(scope, "app.newchat", "+", true, t.type_scale.title, .{ .f = onNewChat, .ctx = scope.vm });
    iconButton(scope, "app.settings", "≡", false, t.type_scale.title, .{ .f = onSettings, .ctx = scope.vm });
}

fn sidebarTitle(scope: *Scope) void {
    const t = scope.vm.theme;
    label(.{ .label = .{ .text = "agent-pabrik", .size = t.type_scale.title, .color = t.colors.text } });
    label(.{ .label = .{ .text = "a minimalist coding agent", .size = t.type_scale.caption, .color = t.colors.text_dim } });
}

/// An icon button: a square that raises one intent, with the glyph centred inside it and no label to widen it.
fn iconButton(scope: *Scope, id: []const u8, glyph: []const u8, accent: bool, size: props.Len, click: props.Click) void {
    const t = scope.vm.theme;
    scope.glyph = glyph;
    scope.glyph_fg = if (accent) t.colors.on_primary else t.colors.text;
    scope.glyph_size = size;
    box(.{
        .id = .{ .text = id },
        .w = .{ .fixed = 30 },
        .h = .{ .fixed = 30 },
        .bg = if (accent) t.colors.primary else t.colors.surface_variant,
        .hover_bg = if (accent) t.colors.primary_hover else t.colors.hover,
        .radius = props.Radius.all(8),
        .child_align = .{ .x = .center, .y = .center },
        .on_click = click,
    }, scope, glyphChild);
}

/// Whatever glyph the caller staged on the scope, drawn once: an icon button has no text of its own.
fn glyphChild(scope: *Scope) void {
    label(.{ .label = .{ .text = scope.glyph, .size = scope.glyph_size, .color = scope.glyph_fg } });
}

fn status_color(t: theme_mod.Theme, status: view_model.Status) glinlandui.Color {
    return switch (status) {
        .failed => t.colors.primary,
        .running => t.colors.text,
        else => t.colors.text_dim,
    };
}

fn chats(scope: *Scope) void {
    const t = scope.vm.theme;
    scroll(.{
        .id = .{ .text = "app.chats" },
        .direction = .vertical,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.surface,
        .thumb_bg = t.colors.surface_variant,
        .thumb_hover_bg = t.colors.primary,
        .gap = .{ .px = 2 },
        .pad = .{ .px = 2 },
    }, scope, chatRows);
}

fn chatRows(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    if (vm.chats.len == 0) {
        label(.{ .label = .{ .text = "No chats yet — + starts one in a folder.", .size = t.type_scale.caption, .color = t.colors.text_dim }, .wrap = true });
        return;
    }
    for (vm.chats, 0..) |_, index| {
        vm.row_ctxs[index] = .{ .vm = vm, .index = index };
        scope.row = index;
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.chat", .index = @intCast(index) } },
            .direction = .column,
            .w = .grow,
            .bg = if (index == vm.selected) t.colors.surface_variant else null,
            .hover_bg = t.colors.hover,
            .radius = props.Radius.all(6),
            .pad = props.Pad.axes(6, 8),
            .gap = .{ .px = 2 },
            .on_click = .{ .f = onPickChat, .ctx = &vm.row_ctxs[index] },
        }, scope, chatRowChildren);
    }
}

fn chatRowChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const chat = vm.chats[scope.row];
    // A chat's title wraps inside the row: the sidebar is narrow, and a cut title is a chat you cannot pick.
    wrapped(scope, frame.formatText("app.chat.title.{d}", .{scope.row}), chat.title, t.type_scale.label, t.colors.text, sidebar_w.px - 40);
    var age_buffer: [16]u8 = undefined;
    const age = view_model.ageLabel(view_model.wallMs(vm.io), chat.updated_at, &age_buffer);
    const caption = if (chat.model.len > 0)
        frame.formatText("{s} · {d} msg · {s}", .{ age, chat.messages, chat.model })
    else
        frame.formatText("{s} · {d} msg", .{ age, chat.messages });
    label(.{ .label = .{
        .text = caption,
        .size = t.type_scale.caption,
        .color = t.colors.text_dim,
    } });
}

fn onNewChat(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.newChat();
}

fn onPickChat(raw: ?*anyopaque) void {
    const row: *ViewModel.RowCtx = @ptrCast(@alignCast(raw.?));
    row.vm.select(row.index);
}

// ---- conversation ------------------------------------------------------------------------------

fn edge(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.edge" },
        .w = .{ .fixed = 1 },
        .h = .grow,
        .bg = scope.vm.theme.colors.divider,
    }, scope, quiet);
}

fn conversation(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.main" },
        .direction = .column,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
    }, scope, conversationChildren);
}

fn conversationChildren(scope: *Scope) void {
    if (scope.vm.settings.open) {
        settingsPane(scope);
        return;
    }
    header(scope);
    transcript(scope);
    composer(scope);
}

// ---- settings ----------------------------------------------------------------------------------

fn settingsPane(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.settings.pane" },
        .direction = .column,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
        .pad = props.Pad.all(16),
        .gap = .{ .px = 10 },
    }, scope, settingsChildren);
}

fn settingsChildren(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.settings.head" },
        .direction = .row,
        .w = .grow,
        .child_align = .{ .y = .center },
        .gap = .{ .px = 8 },
    }, scope, settingsHead);

    scroll(.{
        .id = .{ .text = "app.settings.form" },
        .direction = .vertical,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
        .thumb_bg = t.colors.surface_variant,
        .thumb_hover_bg = t.colors.primary,
        .gap = .{ .px = 6 },
    }, scope, settingsBody);
}

/// The head is the state of the pane: which face it shows, and whether the edit has landed yet.
fn settingsHead(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Settings", .size = t.type_scale.title, .color = t.colors.text } });
    label(.{ .label = .{
        .text = saveLabel(vm.settings.saveState()),
        .size = t.type_scale.caption,
        .color = saveColor(t, vm.settings.saveState()),
    } });
    spacer(.{ .text = "app.settings.head.space" });
    box(.{
        .id = .{ .text = "app.settings.modes" },
        .direction = .row,
        .bg = t.colors.surface_variant,
        .radius = props.Radius.all(8),
        .pad = props.Pad.all(2),
        .gap = .{ .px = 2 },
    }, scope, settingsSegments);
    if (vm.settings.dirty or vm.settings.saveState() == .invalid) {
        button(.{
            .id = .{ .text = "app.settings.reload" },
            .label = .{ .text = "Reload", .size = t.type_scale.label, .color = t.colors.text },
            .bg = t.colors.surface,
            .hover_bg = t.colors.hover,
            .radius = props.Radius.all(6),
            .pad = props.Pad.axes(5, 10),
            .on_click = .{ .f = onReloadSettings, .ctx = vm },
        });
    }
    iconButton(scope, "app.settings.close", "×", false, t.type_scale.title, .{ .f = onCloseSettings, .ctx = vm });
}

/// What the head says the auto-save is doing, in the one word that fits.
fn saveLabel(state: view_model.SaveState) []const u8 {
    return switch (state) {
        .reading => "reading…",
        .saving, .pending => "saving…",
        .invalid => "not saved",
        .idle => "saved",
    };
}

/// Where the words above have to be read: the accent while work is out, the warning ink when it could not land.
fn saveColor(t: theme_mod.Theme, state: view_model.SaveState) glinlandui.Color {
    return switch (state) {
        .invalid => danger,
        .saving, .pending, .reading => t.colors.primary,
        .idle => t.colors.text_dim,
    };
}

/// Form or JSON: one segmented control, so the pane says both what the settings are and how to change them.
fn settingsSegments(scope: *Scope) void {
    settingsSegment(scope, .form, "Form");
    settingsSegment(scope, .json, "JSON");
}

fn settingsSegment(scope: *Scope, mode: view_model.SettingsMode, text: []const u8) void {
    const t = scope.vm.theme;
    const active = scope.vm.settings.mode == mode;
    scope.glyph = text;
    scope.glyph_fg = if (active) t.colors.on_primary else t.colors.text_dim;
    scope.glyph_size = t.type_scale.label;
    box(.{
        .id = .{ .text = switch (mode) {
            .form => "app.settings.form_mode",
            .json => "app.settings.json_mode",
        } },
        .bg = if (active) t.colors.primary else null,
        .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(4, 10),
        .on_click = .{ .f = switch (mode) {
            .form => onFormMode,
            .json => onJsonMode,
        }, .ctx = scope.vm },
    }, scope, glyphChild);
}

fn settingsBody(scope: *Scope) void {
    switch (scope.vm.settings.mode) {
        .form => settingsForm(scope),
        .json => settingsJson(scope),
    }
}

/// The last thing the pane said: what it is running, what it saved, or what has to be fixed before it can.
fn settingsNotice(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    if (vm.settings.noticeText().len == 0) return;
    box(.{
        .id = .{ .text = "app.settings.notice" },
        .w = .grow,
        .bg = t.colors.surface,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 10),
        .border = .{ .width = .{ .px = 1 }, .color = if (vm.settings.notice_kind == .err) danger else t.colors.divider },
    }, scope, settingsNoticeText);
}

fn settingsNoticeText(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    wrapped(scope, "app.settings.notice.text", vm.settings.noticeText(), t.type_scale.caption, noticeColor(t, vm.settings.notice_kind), settingsTextWidth() - 20);
}

/// A section: its name, then one line saying what the fields under it decide.
fn sectionTitle(scope: *Scope, name: []const u8, hint: []const u8) void {
    const t = scope.vm.theme;
    label(.{ .label = .{ .text = name, .size = t.type_scale.label, .color = t.colors.text } });
    wrapped(scope, frame.formatText("app.settings.hint.{s}", .{name}), hint, t.type_scale.caption, t.colors.text_dim, settingsTextWidth());
}

/// One labelled field, by its index in `view_model.settings_fields`.
fn settingsField(scope: *Scope, index: usize) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = view_model.settings_fields[index].label, .size = t.type_scale.caption, .color = t.colors.text_dim } });
    const field = &vm.settings_boxes[index];
    field.value = settingsValue(vm, index);
    textField(field);
}

/// The form face: one section per decision, and every edit saves itself.
fn settingsForm(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;

    settingsNotice(scope);

    sectionTitle(scope, "Provider", "scripted answers offline — the prompt is the shell command. openai and anthropic need an endpoint and a key.");
    box(.{
        .id = .{ .text = "app.settings.provider" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
    }, scope, providerButtons);

    sectionTitle(scope, "Agents", "The agent a new chat starts on; the chips switch it. Every agent keeps its own vendor, model, endpoint and key.");
    settingsField(scope, 0);
    settingsField(scope, 7);
    if (vm.settings.modelsView().len > 0) {
        box(.{
            .id = .{ .text = "app.settings.agents" },
            .direction = .row,
            .w = .grow,
            .gap = .{ .px = 6 },
        }, scope, modelPickChips);
    } else {
        wrapped(scope, "app.settings.nomodels", "the backend reported no model list — Reload reads it again", t.type_scale.caption, t.colors.text_dim, settingsTextWidth());
    }

    sectionTitle(scope, "Endpoint and key", "This model's own endpoint and key. A key is write-only: it is never sent back, and a save that names no key keeps the one already stored.");
    settingsField(scope, 1);
    settingsField(scope, 2);

    sectionTitle(scope, "Limits", "Steps one run may take before it stops and reports back.");
    settingsField(scope, 3);

    sectionTitle(scope, "Reasoning", "A model that thinks says so first; the chat shows it dimmed above the answer. openai-compatible wires take the effort, Anthropic the switch and its budget. A chip fills the field; typing anything else is allowed.");
    settingsField(scope, 4);
    effortChips(scope);
    settingsField(scope, 5);
    thinkingChips(scope);
    settingsField(scope, 6);

    sectionTitle(scope, "MCP", "Two ways a client reaches this backend's tools. One click copies one, ready to paste.");
    mcpLine(scope, "app.settings.mcp.http", "HTTP", vm.settings.mcpHttpText(), .{ .f = onCopyMcpHttp, .ctx = vm });
    mcpLine(scope, "app.settings.mcp.stdio", "stdio", vm.settings.mcpStdioText(), .{ .f = onCopyMcpStdio, .ctx = vm });

    sectionTitle(scope, "Tools", "What the agent may call on this machine.");
    for (vm.settings.tools[0..vm.settings.tool_count], 0..) |tool, index| {
        wrapped(
            scope,
            frame.formatText("app.settings.tool.{d}", .{index}),
            frame.formatText("{s} — {s}", .{ tool.name[0..tool.name_len], tool.description[0..tool.description_len] }),
            t.type_scale.body,
            t.colors.text,
            settingsTextWidth(),
        );
    }
}

/// The JSON face: the same settings as one document, committed by a pause and never while it is unreadable.
fn settingsJson(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;

    settingsNotice(scope);
    wrapped(scope, "app.settings.json.hint", "The same settings as one document: both faces show the form's values. A pause after the last key saves it; a document that is not JSON is never sent.", t.type_scale.caption, t.colors.text_dim, settingsTextWidth());

    const json = &vm.settings_json;
    json.value = vm.settings.jsonText();
    // A multiline field draws every line it holds, so its height has to follow the document.
    json.h = .{ .fixed = @as(f32, @floatFromInt(22 * jsonLines(json.value) + 16)) };
    textField(json);
    box(.{
        .id = .{ .text = "app.settings.json.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
    }, scope, jsonButtons);
}

/// One MCP entry point: its name, the command a client pastes, and the button that copies it.
fn mcpLine(scope: *Scope, id: []const u8, name: []const u8, value: []const u8, click: props.Click) void {
    const t = scope.vm.theme;
    scope.key = id;
    scope.glyph = name;
    scope.glyph_fg = t.colors.text_dim;
    scope.glyph_size = t.type_scale.caption;
    scope.value = value;
    scope.click = click;
    box(.{
        .id = .{ .text = id },
        .direction = .row,
        .w = .grow,
        .child_align = .{ .y = .center },
        .gap = .{ .px = 8 },
        .bg = t.colors.surface,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 10),
    }, scope, mcpLineChildren);
}

fn mcpLineChildren(scope: *Scope) void {
    const t = scope.vm.theme;
    label(.{ .label = .{ .text = scope.glyph, .size = scope.glyph_size, .color = scope.glyph_fg } });
    label(.{ .label = .{ .text = scope.value, .size = t.type_scale.body, .color = t.colors.text } });
    // The spacer and the button carry the line's own id: two lines in one frame may not share one.
    spacer(.{ .text = frame.formatText("{s}.space", .{scope.key}) });
    button(.{
        .id = .{ .text = frame.formatText("{s}.copy", .{scope.key}) },
        .label = .{ .text = "Copy", .size = t.type_scale.caption, .color = t.colors.text },
        .bg = t.colors.surface_variant,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(3, 8),
        .on_click = scope.click,
    });
}

fn noticeColor(t: theme_mod.Theme, kind: view_model.NoticeKind) glinlandui.Color {
    return switch (kind) {
        .err => t.colors.primary,
        .ok => t.colors.text,
        .info => t.colors.text_dim,
    };
}

/// How many lines a document box has to be tall: one per line, up to a page's worth.
fn jsonLines(text: []const u8) usize {
    var lines: usize = 1;
    for (text) |byte| {
        if (byte == '\n') lines += 1;
    }
    return @min(lines, 40);
}

/// One chip per model in the pane's own list: it fills the field, so the pause after the click saves it.
fn modelPickChips(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // By pointer: the label's bytes must outlive the frame, and a loop copy on this stack dies first.
    for (vm.settings.modelsView(), 0..) |*model, index| {
        vm.settings_model_ctxs[index] = .{ .vm = vm, .index = index };
        const active = std.mem.eql(u8, model.text(), vm.settings.modelText());
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.agent", .index = @intCast(index) } },
            .label = .{
                .text = frame.formatText("{s} · {s}", .{ model.text(), model.modelText() }),
                .size = t.type_scale.caption,
                .color = if (active) t.colors.on_primary else t.colors.text,
            },
            .bg = if (active) t.colors.primary else t.colors.surface,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .radius = props.Radius.all(10),
            .pad = props.Pad.axes(3, 10),
            .on_click = .{ .f = onPickModel, .ctx = &vm.settings_model_ctxs[index] },
        });
    }
}

/// The JSON face keeps the two things that act on the document itself: pretty-print it, or take it away.
fn jsonButtons(scope: *Scope) void {
    const t = scope.vm.theme;
    button(.{
        .id = .{ .text = "app.settings.format_json" },
        .label = .{ .text = "Format", .size = t.type_scale.label, .color = t.colors.text },
        .bg = t.colors.surface,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(5, 12),
        .on_click = .{ .f = onFormatJson, .ctx = scope.vm },
    });
    button(.{
        .id = .{ .text = "app.settings.copy_json" },
        .label = .{ .text = "Copy", .size = t.type_scale.label, .color = t.colors.text },
        .bg = t.colors.surface,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(5, 12),
        .on_click = .{ .f = onCopyJson, .ctx = scope.vm },
    });
}

fn onFormatJson(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.formatJson();
}

fn onReloadSettings(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.reloadSettings();
}

fn onPickModel(raw: ?*anyopaque) void {
    const ctx: *ViewModel.ModelPickCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.pickModel(ctx.index);
}

fn onCopyJson(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.copyJson();
}

fn onCopyMcpHttp(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.copyMcpHttp();
}

fn onCopyMcpStdio(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.copyMcpStdio();
}

fn onFormMode(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setMode(.form);
}

fn onJsonMode(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setMode(.json);
}

fn providerButtons(scope: *Scope) void {
    providerButton(scope, .scripted, onScripted);
    providerButton(scope, .openai, onOpenai);
    providerButton(scope, .anthropic, onAnthropic);
}

/// One provider toggle: the active one is the accent, the other is a surface.
fn providerButton(scope: *Scope, kind: view_model.Provider, click: *const fn (?*anyopaque) void) void {
    const t = scope.vm.theme;
    const active = scope.vm.settings.provider == kind;
    button(.{
        .id = .{ .text = frame.formatText("app.settings.{s}", .{@tagName(kind)}) },
        .label = .{ .text = @tagName(kind), .size = t.type_scale.label, .color = if (active) t.colors.on_primary else t.colors.text },
        .bg = if (active) t.colors.primary else t.colors.surface,
        .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 14),
        .on_click = .{ .f = click, .ctx = scope.vm },
    });
}

fn onScripted(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.chooseProvider(.scripted);
}

fn onOpenai(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.chooseProvider(.openai);
}

fn onAnthropic(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.chooseProvider(.anthropic);
}

/// The setting a field at `index` edits, as the text it should show.
fn settingsValue(vm: *ViewModel, index: usize) []const u8 {
    return switch (index) {
        0 => vm.settings.modelText(),
        1 => vm.settings.baseText(),
        2 => vm.settings.keyText(),
        3 => vm.settings.stepsText(),
        4 => vm.settings.effortText(),
        5 => vm.settings.thinkingText(),
        6 => vm.settings.budgetText(),
        else => vm.settings.vendorModelText(),
    };
}

fn onSettings(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.openSettings();
}

fn onCloseSettings(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.closeSettings();
}

fn header(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    box(.{
        .id = .{ .text = "app.header" },
        .direction = .column,
        .w = .grow,
        .pad = props.Pad.sides(14, 18, 12, 18),
        .gap = .{ .px = 2 },
        .bg = t.colors.background,
    }, scope, headerChildren);
}

fn headerChildren(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.header.row" },
        .direction = .row,
        .w = .grow,
        .child_align = .{ .y = .center },
        .gap = .{ .px = 10 },
    }, scope, headerRow);
    // A hairline under the title: the transcript scrolls beneath it, and this is where one ends and the other begins.
    box(.{
        .id = .{ .text = "app.header.rule" },
        .w = .grow,
        .h = .{ .fixed = 1 },
        .bg = scope.vm.theme.colors.divider,
    }, scope, quiet);
}

fn headerRow(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.header.text" },
        .direction = .column,
        .w = .grow,
        .gap = .{ .px = 2 },
    }, scope, headerText);
}

fn headerText(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    wrapped(scope, "app.header.title", if (vm.hasChat()) vm.showing_title else "No chat open", t.type_scale.title, t.colors.text, headerTextWidth());
    wrapped(scope, "app.header.cwd", if (vm.showing_cwd.len > 0) vm.showing_cwd else "New chat picks the folder the agent works in", t.type_scale.caption, t.colors.text_dim, headerTextWidth());
    if (vm.busy()) label(.{ .label = .{ .text = "working…", .size = t.type_scale.caption, .color = t.colors.primary } });
}

/// The agent picker's trigger: the model this chat asks, and the caret that says it opens something.
fn pickerTriggerChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{
        .text = if (vm.showingModel().len > 0) vm.showingModel() else "pick a model",
        .size = t.type_scale.caption,
        .color = t.colors.text,
    } });
    label(.{ .label = .{
        .text = if (vm.picker_open) "▴" else "▾",
        .size = t.type_scale.caption,
        .color = t.colors.text_dim,
    } });
}

/// The picker beside Send: the model this chat asks, and the caret that says a menu opens above it.
fn composerPicker(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    if (vm.settings.modelsView().len == 0) return;
    box(.{
        .id = .{ .text = "app.picker" },
        .direction = .row,
        .h = .{ .fixed = 40 },
        .child_align = .{ .y = .center },
        .gap = .{ .px = 6 },
        .bg = if (vm.picker_open) t.colors.surface_variant else t.colors.surface,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(8),
        .pad = props.Pad.axes(0, 12),
        .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
        .on_click = .{ .f = onTogglePicker, .ctx = vm },
    }, scope, pickerTriggerChildren);
}

/// The menu itself: in the composer's own column, above its rule, so it can never open off the window.
fn pickerCard(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.picker.shelf" },
        .direction = .row,
        .w = .grow,
        .pad = props.Pad.sides(0, 24, 6, 24),
    }, scope, pickerShelf);
}

fn pickerShelf(scope: *Scope) void {
    const t = scope.vm.theme;
    spacer(.{ .text = "app.picker.shelf.space" });
    box(.{
        .id = .{ .text = "app.picker.list" },
        .direction = .column,
        .w = .{ .fixed = 260 },
        .bg = t.colors.surface,
        .radius = props.Radius.all(10),
        .pad = props.Pad.all(4),
        .gap = .{ .px = 2 },
        .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
    }, scope, pickerRows);
}

fn pickerRows(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    for (vm.settings.modelsView(), 0..) |_, index| {
        vm.settings_model_ctxs[index] = .{ .vm = vm, .index = index };
        scope.row = index;
        const active = std.mem.eql(u8, vm.settings.modelsView()[index].text(), vm.settings.modelText());
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.picker.list", .index = @intCast(index + 1) } },
            .direction = .row,
            .w = .grow,
            .h = .{ .fixed = 30 },
            .pad = props.Pad.axes(0, 10),
            .child_align = .{ .y = .center },
            .gap = .{ .px = 8 },
            .bg = if (active) t.colors.surface_variant else null,
            .hover_bg = t.colors.hover,
            .radius = props.Radius.all(6),
            .on_click = .{ .f = onPickModelRow, .ctx = &vm.settings_model_ctxs[index] },
        }, scope, pickerRow);
    }
}

fn pickerRow(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // By pointer: a copy's slices die with this stack frame, and Clay keeps the label's bytes until it draws.
    const model = &vm.settings.modelsView()[scope.row];
    label(.{ .label = .{ .text = model.text(), .size = t.type_scale.caption, .color = t.colors.text } });
    spacer(.{ .text = frame.formatText("app.picker.list.space.{d}", .{scope.row}) });
    const vendor = model.vendorText();
    if (vendor.len > 0) {
        label(.{ .label = .{ .text = vendor, .size = t.type_scale.caption, .color = t.colors.text_dim } });
    }
}

fn onTogglePicker(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.togglePicker();
}

fn onPickAgent(raw: ?*anyopaque, index: usize) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.pickAgent(index);
}

/// A row of the composer's model menu: the same intent a chip raises, through the row's own context.
fn onPickModelRow(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.ModelPickCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.pickAgent(ctx.index);
}

fn transcript(scope: *Scope) void {
    const t = scope.vm.theme;
    scroll(.{
        .id = .{ .text = "app.transcript" },
        .direction = .vertical,
        .w = .grow,
        .h = .{ .fixed = transcriptHeight(scope) },
        .bg = t.colors.background,
        .thumb_bg = t.colors.surface_variant,
        .thumb_hover_bg = t.colors.primary,
        .pad = .{ .px = 14 },
        .gap = .{ .px = 8 },
    }, scope, transcriptChildren);
    // A new turn lands below the fold, so the pane follows it — for two frames, because a frame lays out after it declares.
    if (scope.vm.scroll_frames > 0) {
        glinlandui.components.scroll.scrollBy("app.transcript", 0, 1_000_000);
        scope.vm.scroll_frames -= 1;
    }
}

fn transcriptChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    if (vm.isLoading() and vm.linesView().len == 0) {
        // The chat is known from its row and the transcript is on its way: say which one, not "empty".
        label(.{
            .label = .{
                .text = frame.formatText("opening {s}…", .{if (vm.hasChat()) vm.showing_title else "the chat"}),
                .size = t.type_scale.body,
                .color = t.colors.text_dim,
            },
            .wrap = true,
        });
        return;
    }
    if (vm.linesView().len == 0) {
        // With nothing to show, the pane says what to do next — or, when nothing answered, what to start.
        const stuck = vm.status == .failed;
        label(.{
            .label = .{
                .text = if (stuck)
                    vm.noticeText()
                else if (vm.hasChat())
                    "No messages yet — say what you want done."
                else
                    "Press + in the sidebar to start a chat: it picks the folder the agent works in.",
                .size = t.type_scale.body,
                .color = if (stuck) danger else t.colors.text_dim,
            },
            .wrap = true,
        });
        return;
    }
    const row_width = transcriptRowWidth();
    for (vm.linesView(), 0..) |_, index| {
        scope.line = index;
        const role = vm.linesView()[index].role;
        if (role == .tool) {
            // What the agent ran is a log entry on the page: a head and its output, never a card.
            box(.{
                .id = .{ .indexed = .{ .prefix = "app.line", .index = @intCast(index) } },
                .direction = .column,
                .w = .{ .fixed = row_width },
                .clip = .{ .horizontal = true },
                .pad = props.Pad.sides(6, 0, 6, 0),
                .gap = .{ .px = 3 },
            }, scope, toolChildren);
            continue;
        }
        // A person's turn is a message you can point at; what the agent answers sits on the page itself.
        const card = role == .user;
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.line", .index = @intCast(index) } },
            .direction = .column,
            .w = .{ .fixed = row_width },
            .clip = .{ .horizontal = true },
            .bg = if (card) t.colors.surface_variant else null,
            .radius = if (card) props.Radius.all(12) else props.Radius{},
            .pad = if (card) props.Pad.all(10) else props.Pad.sides(3, 0, 3, 0),
            .gap = .{ .px = 4 },
            .border = if (card) .{ .width = .{ .px = 1 }, .color = t.colors.divider } else .{},
        }, scope, lineChildren);
    }
}

/// The width one transcript row may take: the pane beside the sidebar, so a long line cannot widen the window.
fn transcriptRowWidth() f32 {
    const view = frame.viewport();
    return @max(200, view.w - sidebar_w.px - 1 - 32);
}

fn lineColor(t: theme_mod.Theme, role: view_model.Role) glinlandui.Color {
    return switch (role) {
        .tool => t.colors.text_dim,
        .@"error" => danger,
        else => t.colors.text,
    };
}

/// A wrapped label: Clay only breaks text along its parent's sizing axis, so the text sits in a fixed-width row.
fn wrapped(scope: *Scope, id: []const u8, text: []const u8, size: props.Len, color: glinlandui.Color, width: f32) void {
    scope.value = text;
    scope.glyph_size = size;
    scope.glyph_fg = color;
    box(.{ .id = .{ .text = id }, .direction = .row, .w = .{ .fixed = @max(40, width) } }, scope, wrappedChild);
}

fn wrappedChild(scope: *Scope) void {
    label(.{ .label = .{ .text = scope.value, .size = scope.glyph_size, .color = scope.glyph_fg }, .wrap = true });
}

/// The width a line's text has: the row, less the padding this line's container puts around it.
fn lineTextWidth(card: bool) f32 {
    const padding: f32 = if (card) 24 else 0;
    return transcriptRowWidth() - padding;
}

/// The width the settings pane's own text may take: the pane beside the sidebar, less its padding.
fn settingsTextWidth() f32 {
    // The pane, less its padding and the scrollbar's gutter: text that touches the bar is text about to be cut.
    return @max(160, frame.viewport().w - sidebar_w.px - 1 - 32 - 14);
}

/// The width the open chat's title may take: the header, less the picker and the header's own padding.
fn headerTextWidth() f32 {
    return @max(160, transcriptRowWidth() - 74);
}

fn lineChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const line = vm.linesView()[scope.line];
    // What the model thought before it answered is context, not the answer: a quiet line above it, folded on click.
    if (line.reasoning.len > 0) {
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.line.thinking", .index = @intCast(scope.line) } },
            .direction = .row,
            .gap = .{ .px = 6 },
            .pad = props.Pad.axes(2, 4),
            .radius = props.Radius.all(4),
            .hover_bg = t.colors.hover,
            .child_align = .{ .y = .center },
            .on_click = .{ .f = onToggleThinking, .ctx = &vm.line_ctxs[scope.line] },
        }, scope, thinkingHead);
        if (line.show_thinking) {
            wrapped(scope, frame.formatText("app.line.thinking.text.{d}", .{scope.line}), line.reasoning, t.type_scale.caption, t.colors.text_dim, lineTextWidth(false));
        }
    }
    if (line.blocks.len > 0) {
        for (line.blocks, 0..) |_, index| {
            scope.block = index;
            blockView(scope);
        }
        return;
    }
    if (line.text.len == 0) return;
    wrapped(scope, frame.formatText("app.line.text.{d}", .{scope.line}), line.text, t.type_scale.body, lineColor(t, line.role), lineTextWidth(line.role == .user));
}

/// One piece of a turn: prose, a heading, a bullet, or a fenced block drawn as the code it is.
fn blockView(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const block = vm.linesView()[scope.line].blocks[scope.block];
    switch (block.kind) {
        .code => box(.{
            .id = .{ .text = frame.formatText("app.line.code.{d}.{d}", .{ scope.line, scope.block }) },
            .direction = .column,
            .w = .grow,
            .bg = t.colors.surface,
            .radius = props.Radius.all(8),
            .pad = props.Pad.all(10),
            .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
        }, scope, codeBlock),
        .heading => label(.{ .label = .{ .text = block.text, .size = t.type_scale.title, .color = t.colors.text }, .wrap = true }),
        .bullet, .text => wrapped(scope, frame.formatText("app.line.block.{d}.{d}", .{ scope.line, scope.block }), block.text, t.type_scale.body, t.colors.text, lineTextWidth(false)),
    }
}

fn codeBlock(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const text = vm.linesView()[scope.line].blocks[scope.block].text;
    wrapped(scope, frame.formatText("app.line.code.text.{d}.{d}", .{ scope.line, scope.block }), text, t.type_scale.caption, t.colors.text, lineTextWidth(false) - 20);
}

/// A click on the thinking fold: that one line's trace opens or closes, and no other is touched.
fn onToggleThinking(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.LineCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.toggleThinking(ctx.line);
}

/// The thinking fold as a quiet line, not a chip: the word, then what the click would do.
fn thinkingHead(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const line = vm.linesView()[scope.line];
    label(.{ .label = .{ .text = "thinking", .size = t.type_scale.caption, .color = t.colors.text_done } });
    label(.{ .label = .{ .text = foldWords(textLines(line.reasoning), line.show_thinking), .size = t.type_scale.caption, .color = t.colors.text_dim } });
}

/// A click on a tool head: that one line's output folds away, and the head keeps its count.
fn onToggleTool(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.LineCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.toggleTool(ctx.line);
}

/// What a tool line draws: one head for the call and the report it brought, and the output under it on request.
fn toolChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const line = vm.linesView()[scope.line];
    // The head is the fold: one click on it hides the output, another brings it back.
    box(.{
        .id = .{ .indexed = .{ .prefix = "app.line.tool", .index = @intCast(scope.line) } },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 6 },
        .pad = props.Pad.axes(2, 4),
        .radius = props.Radius.all(4),
        .hover_bg = t.colors.hover,
        .child_align = .{ .y = .center },
        .on_click = .{ .f = onToggleTool, .ctx = &vm.line_ctxs[scope.line] },
    }, scope, toolHead);
    if (line.text.len == 0 or !line.expanded) return;
    box(.{
        .id = .{ .indexed = .{ .prefix = "app.line.tool.body", .index = @intCast(scope.line) } },
        .direction = .column,
        .w = .grow,
        .pad = props.Pad.sides(0, 0, 0, 12),
    }, scope, toolBody);
}

fn toolHead(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const line = vm.linesView()[scope.line];
    label(.{ .label = .{ .text = "tool", .size = t.type_scale.caption, .color = t.colors.text_done } });
    if (line.headline.len > 0) {
        label(.{ .label = .{ .text = line.headline, .size = t.type_scale.caption, .color = headlineInk(t, line.status) }, .wrap = true });
    }
    if (line.status != .plain) {
        label(.{ .label = .{ .text = statusName(line.status), .size = t.type_scale.caption, .color = statusInk(t, line.status) } });
    }
    if (line.note.len > 0) {
        label(.{ .label = .{ .text = line.note, .size = t.type_scale.caption, .color = t.colors.text_dim }, .wrap = true });
    }
    if (line.text.len > 0) {
        label(.{ .label = .{ .text = foldWords(textLines(line.text), line.expanded), .size = t.type_scale.caption, .color = t.colors.text_dim } });
    }
}

/// A fold's own words: `hide` while it is open, otherwise what a click would give back.
fn foldWords(count: usize, expanded: bool) []const u8 {
    if (expanded) return "hide";
    return if (count == 1) "1 line · show" else frame.formatText("{d} lines · show", .{count});
}

/// How many lines a folded body is hiding: what the head promises to give back.
fn textLines(text: []const u8) usize {
    var count: usize = if (text.len == 0) 0 else 1;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    return if (text.len > 0 and text[text.len - 1] == '\n') count - 1 else count;
}

fn toolBody(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const text = vm.linesView()[scope.line].text;
    wrapped(scope, frame.formatText("app.line.tool.text.{d}", .{scope.line}), text, t.type_scale.caption, t.colors.text_dim, lineTextWidth(false) - 12);
}

/// A tool report's verdict, in words: a colour alone would leave it unreadable to anyone who cannot see the tint.
fn statusName(status: view_model.ToolStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .failed => "failed",
        .plain => "",
    };
}

fn statusInk(t: theme_mod.Theme, status: view_model.ToolStatus) glinlandui.Color {
    return switch (status) {
        .ok => okay,
        .failed => danger,
        .plain => t.colors.text_dim,
    };
}

/// The head itself stays in ink: only a failed report tints its own line, because that is the one to notice.
fn headlineInk(t: theme_mod.Theme, status: view_model.ToolStatus) glinlandui.Color {
    return switch (status) {
        .failed => danger,
        else => t.colors.text,
    };
}

/// The effort values this model is known to take: a quick pick that fills the field, never a gate on what may be typed.
fn effortChips(scope: *Scope) void {
    const vm = scope.vm;
    if (vm.effortChoices().len == 0) return;
    box(.{
        .id = .{ .text = "app.settings.effort.choices" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 6 },
        .child_align = .{ .y = .center },
    }, scope, effortChipChildren);
}

fn effortChipChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const current = std.mem.trim(u8, vm.settings.effortText(), " \t");
    label(.{ .label = .{ .text = "known", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    for (vm.effortChoices(), 0..) |choice, index| {
        vm.effort_ctxs[index] = .{ .vm = vm, .index = index };
        const active = std.mem.eql(u8, choice, current);
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.effort", .index = @intCast(index) } },
            .label = .{ .text = choice, .size = t.type_scale.caption, .color = if (active) t.colors.on_primary else t.colors.text },
            .bg = if (active) t.colors.primary else t.colors.surface,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .radius = props.Radius.all(10),
            .pad = props.Pad.axes(3, 10),
            .on_click = .{ .f = onPickEffort, .ctx = &vm.effort_ctxs[index] },
        });
    }
}

fn onPickEffort(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.ChoiceCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.pickEffort(ctx.index);
}

/// The Anthropic switch as three chips: off sends no field at all, on takes the budget, auto lets the API pick.
fn thinkingChips(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.settings.thinking.choices" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 6 },
        .child_align = .{ .y = .center },
    }, scope, thinkingChipChildren);
}

fn thinkingChipChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    for (vm.thinkingChoices(), 0..) |choice, index| {
        vm.thinking_ctxs[index] = .{ .vm = vm, .index = index };
        const active = vm.thinkingSelected(choice);
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.thinking", .index = @intCast(index) } },
            .label = .{ .text = choice, .size = t.type_scale.caption, .color = if (active) t.colors.on_primary else t.colors.text },
            .bg = if (active) t.colors.primary else t.colors.surface,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .radius = props.Radius.all(10),
            .pad = props.Pad.axes(3, 10),
            .on_click = .{ .f = onPickThinking, .ctx = &vm.thinking_ctxs[index] },
        });
    }
}

fn onPickThinking(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.ChoiceCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.pickThinking(ctx.index);
}

fn roleName(role: view_model.Role) []const u8 {
    return switch (role) {
        .user => "you",
        .assistant => "agent",
        .tool => "tool",
        .@"error" => "error",
    };
}

fn composer(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.composer" },
        .direction = .column,
        .w = .grow,
        .bg = t.colors.background,
    }, scope, composerFrame);
}

fn composerFrame(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // The picker belongs to the composer: its card grows upward from the rule, and the transcript gives up the rows.
    if (vm.picker_open and vm.settings.modelsView().len > 0) pickerCard(scope);
    box(.{
        .id = .{ .text = "app.composer.rule" },
        .w = .grow,
        .h = .{ .fixed = 1 },
        .bg = t.colors.divider,
    }, scope, quiet);
    box(.{
        .id = .{ .text = "app.composer.row" },
        .direction = .row,
        .w = .grow,
        .pad = props.Pad.sides(14, 24, 14, 24),
        .gap = .{ .px = 10 },
        .child_align = .{ .y = .center },
    }, scope, composerChildren);
}

fn composerChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // The hint says why the field would do nothing, so an empty window is never a silent dead end.
    vm.field.placeholder = if (!vm.hasChat())
        "Open a chat first — + starts one"
    else if (vm.running)
        "the agent is working — type to queue the next turn"
    else
        "Ask the agent to do something…";
    vm.field.value = vm.draftText();
    textField(&vm.field);
    composerPicker(scope);
    // A run in flight can be stopped from here: the same window that started it ends it.
    if (vm.running) {
        button(.{
            .id = .{ .text = "app.stop" },
            .label = .{ .text = "Stop", .size = t.type_scale.label, .color = t.colors.text },
            .bg = t.colors.surface_variant,
            .hover_bg = t.colors.hover,
            .radius = props.Radius.all(8),
            .pad = props.Pad.axes(9, 14),
            .h = .{ .fixed = 40 },
            .on_click = .{ .f = onStop, .ctx = vm },
        });
    }
    button(.{
        .id = .{ .text = "app.send" },
        .label = .{ .text = "Send", .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .radius = props.Radius.all(8),
        .pad = props.Pad.axes(9, 18),
        .h = .{ .fixed = 40 },
        .disabled = !vm.canSend(),
        .on_click = .{ .f = onSend, .ctx = vm },
    });
}

fn onSend(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    _ = vm.field.submit();
}

fn onStop(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.stopRun();
}

fn quiet(_: *Scope) void {}
