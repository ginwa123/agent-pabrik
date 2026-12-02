// The view: pure declaration from the model's state. A widget raises an intent; the next frame draws the answer.
const std = @import("std");
const glinlandui = @import("glinlandui");
const box = glinlandui.components.box.box;
const spacer = glinlandui.components.box.spacer;
const label = glinlandui.components.text.label;
const button = glinlandui.components.button.button;
const textField = glinlandui.components.input.textField;
const scroll = glinlandui.components.scroll.scroll;
const frame = glinlandui.frame;
const props = glinlandui.props;
const theme_mod = glinlandui.theme;

const view_model = @import("view_model.zig");
const ViewModel = view_model.ViewModel;

const sidebar_w: props.Len = .{ .px = 268 };

/// What a composable reads: the theme and the model. The field and the click contexts belong to the model.
pub const Scope = struct {
    vm: *ViewModel,
    /// The row being declared, so a row's children can name it without a closure.
    row: usize = 0,
    line: usize = 0,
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
    label(.{ .label = .{ .text = "agent-pabrik", .size = t.type_scale.title, .color = t.colors.text } });
    label(.{ .label = .{ .text = "a minimalist coding agent", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    button(.{
        .id = .{ .text = "app.newchat" },
        .label = .{ .text = "New chat", .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .w = .grow,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(8, 12),
        .disabled = scope.vm.busy(),
        .on_click = .{ .f = onNewChat, .ctx = scope.vm },
    });
    button(.{
        .id = .{ .text = "app.settings" },
        .label = .{ .text = "Settings", .size = t.type_scale.label, .color = t.colors.text },
        .bg = t.colors.surface_variant,
        .hover_bg = t.colors.hover,
        .w = .grow,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 12),
        .on_click = .{ .f = onSettings, .ctx = scope.vm },
    });
    chats(scope);
    label(.{ .label = .{ .text = scope.vm.noticeText(), .size = t.type_scale.caption, .color = status_color(t, scope.vm.status) }, .wrap = true });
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
        label(.{ .label = .{ .text = "No chats yet — New chat picks a folder.", .size = t.type_scale.caption, .color = t.colors.text_dim }, .wrap = true });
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
    label(.{ .label = .{ .text = chat.title, .size = t.type_scale.label, .color = t.colors.text } });
    var age_buffer: [16]u8 = undefined;
    const age = view_model.ageLabel(view_model.wallMs(vm.io), chat.updated_at, &age_buffer);
    label(.{ .label = .{
        .text = frame.formatText("{s} · {d} msg", .{ age, chat.messages }),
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
    }, scope, settingsForm);
}

fn settingsHead(scope: *Scope) void {
    const t = scope.vm.theme;
    label(.{ .label = .{ .text = "Settings", .size = t.type_scale.title, .color = t.colors.text } });
    spacer(.{ .text = "app.settings.head.space" });
    button(.{
        .id = .{ .text = "app.settings.close" },
        .label = .{ .text = "Close", .size = t.type_scale.label, .color = t.colors.text },
        .bg = t.colors.surface,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 14),
        .on_click = .{ .f = onCloseSettings, .ctx = scope.vm },
    });
    button(.{
        .id = .{ .text = "app.settings.save" },
        .label = .{ .text = "Save", .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(6, 14),
        .disabled = scope.vm.busy(),
        .on_click = .{ .f = onSaveSettings, .ctx = scope.vm },
    });
}

fn settingsForm(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Provider", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    box(.{
        .id = .{ .text = "app.settings.provider" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
    }, scope, providerButtons);

    inline for (view_model.settings_fields, 0..) |entry, index| {
        label(.{ .label = .{ .text = entry.label, .size = t.type_scale.caption, .color = t.colors.text_dim } });
        const field = &vm.settings_boxes[index];
        field.value = settingsValue(vm, index);
        textField(field);
    }

    label(.{
        .label = .{ .text = vm.settings.noticeText(), .size = t.type_scale.caption, .color = if (vm.busy()) t.colors.text else t.colors.text_dim },
        .wrap = true,
    });

    label(.{ .label = .{ .text = "Settings JSON — paste a document, or copy this one", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    const json = &vm.settings_json;
    json.value = vm.settings.jsonText();
    textField(json);
    box(.{
        .id = .{ .text = "app.settings.json.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
    }, scope, jsonButtons);

    label(.{ .label = .{ .text = "MCP", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    label(.{ .label = .{ .text = vm.settings.mcpHttpText(), .size = t.type_scale.body, .color = t.colors.text } });
    label(.{ .label = .{ .text = vm.settings.mcpStdioText(), .size = t.type_scale.body, .color = t.colors.text } });

    label(.{ .label = .{ .text = "Tools", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    for (vm.settings.tools[0..vm.settings.tool_count]) |tool| {
        label(.{
            .label = .{ .text = frame.formatText("{s} — {s}", .{ tool.name[0..tool.name_len], tool.description[0..tool.description_len] }), .size = t.type_scale.body, .color = t.colors.text },
            .wrap = true,
        });
    }
}

fn jsonButtons(scope: *Scope) void {
    const t = scope.vm.theme;
    button(.{
        .id = .{ .text = "app.settings.apply_json" },
        .label = .{ .text = "Apply JSON", .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(5, 12),
        .disabled = scope.vm.busy(),
        .on_click = .{ .f = onApplyJson, .ctx = scope.vm },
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

fn onApplyJson(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.applyJson();
}

fn onCopyJson(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.copyJson();
}

fn providerButtons(scope: *Scope) void {
    providerButton(scope, .scripted, onScripted);
    providerButton(scope, .openai, onOpenai);
}

/// One provider toggle: the active one is the accent, the other is a surface.
fn providerButton(scope: *Scope, kind: view_model.Provider, click: *const fn (?*anyopaque) void) void {
    const t = scope.vm.theme;
    const active = scope.vm.settings.provider == kind;
    button(.{
        .id = .{ .text = @tagName(kind) },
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

/// The setting a field at `index` edits, as the text it should show.
fn settingsValue(vm: *ViewModel, index: usize) []const u8 {
    return switch (index) {
        0 => vm.settings.modelText(),
        1 => vm.settings.baseText(),
        2 => vm.settings.keyText(),
        else => vm.settings.stepsText(),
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

fn onSaveSettings(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.saveSettings();
}

fn header(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    box(.{
        .id = .{ .text = "app.header" },
        .direction = .column,
        .w = .grow,
        .pad = props.Pad.axes(12, 16),
        .gap = .{ .px = 2 },
        .bg = t.colors.background,
    }, scope, headerChildren);
}

fn headerChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{
        .text = if (vm.hasChat()) vm.showing_title else "No chat open",
        .size = t.type_scale.title,
        .color = t.colors.text,
    } });
    label(.{ .label = .{
        .text = if (vm.showing_cwd.len > 0) vm.showing_cwd else "New chat picks the folder the agent works in",
        .size = t.type_scale.caption,
        .color = t.colors.text_dim,
    } });
    if (vm.busy()) label(.{ .label = .{ .text = "working…", .size = t.type_scale.caption, .color = t.colors.primary } });
    if (vm.settings.modelsView().len > 0) {
        modelChips(scope);
        return;
    }
    if (vm.showingModel().len > 0) {
        label(.{ .label = .{ .text = frame.formatText("model {s}", .{vm.showingModel()}), .size = t.type_scale.caption, .color = t.colors.text_dim } });
    }
}

/// One chip per model the backend offers: the active one is the accent, and the others switch this chat.
fn modelChips(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.models" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 6 },
        .pad = props.Pad.axes(4, 0),
    }, scope, modelChipButtons);
}

fn modelChipButtons(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // By pointer: the label's bytes must still be alive when the frame renders, and a copy on this
    // stack dies first — which draws the chip as garbage.
    for (vm.settings.modelsView(), 0..) |*model, index| {
        vm.model_ctxs[index] = .{ .vm = vm, .index = index };
        const active = std.mem.eql(u8, model.text(), vm.showingModel());
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.model", .index = @intCast(index) } },
            .label = .{
                .text = model.text(),
                .size = t.type_scale.caption,
                .color = if (active) t.colors.on_primary else t.colors.text,
            },
            .bg = if (active) t.colors.primary else t.colors.surface,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .radius = props.Radius.all(10),
            .pad = props.Pad.axes(3, 10),
            .disabled = vm.busy(),
            .on_click = .{ .f = onModel, .ctx = &vm.model_ctxs[index] },
        });
    }
}

fn onModel(raw: ?*anyopaque) void {
    const ctx: *ViewModel.ModelCtx = @ptrCast(@alignCast(raw.?));
    const models = ctx.vm.settings.modelsView();
    if (ctx.index >= models.len) return;
    ctx.vm.chooseModel(models[ctx.index].text());
}

fn transcript(scope: *Scope) void {
    const t = scope.vm.theme;
    scroll(.{
        .id = .{ .text = "app.transcript" },
        .direction = .vertical,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
        .thumb_bg = t.colors.surface_variant,
        .thumb_hover_bg = t.colors.primary,
        .pad = .{ .px = 16 },
        .gap = .{ .px = 10 },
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
    if (vm.linesView().len == 0) {
        label(.{ .label = .{
            .text = if (vm.hasChat()) "No messages yet — say what you want done." else "Press New chat and pick the folder this chat works in.",
            .size = t.type_scale.body,
            .color = t.colors.text_dim,
        }, .wrap = true });
        return;
    }
    for (vm.linesView(), 0..) |_, index| {
        scope.line = index;
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.line", .index = @intCast(index) } },
            .direction = .column,
            .w = .grow,
            .bg = line_bg(t, vm.linesView()[index].role),
            .radius = props.Radius.all(8),
            .pad = props.Pad.all(10),
            .gap = .{ .px = 4 },
            .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
        }, scope, lineChildren);
    }
}

fn line_bg(t: theme_mod.Theme, role: view_model.Role) glinlandui.Color {
    return switch (role) {
        .user => t.colors.surface_variant,
        .assistant => t.colors.surface,
        .tool => t.colors.background,
    };
}

fn lineChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const line = vm.linesView()[scope.line];
    label(.{ .label = .{ .text = roleName(line.role), .size = t.type_scale.caption, .color = t.colors.text_dim } });
    label(.{
        .label = .{ .text = line.text, .size = t.type_scale.body, .color = if (line.role == .tool) t.colors.text_dim else t.colors.text },
        .wrap = true,
    });
}

fn roleName(role: view_model.Role) []const u8 {
    return switch (role) {
        .user => "you",
        .assistant => "agent",
        .tool => "tool",
    };
}

fn composer(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.composer" },
        .direction = .row,
        .w = .grow,
        .pad = props.Pad.all(12),
        .gap = .{ .px = 8 },
        .bg = t.colors.background,
        .child_align = .{ .y = .center },
    }, scope, composerChildren);
}

fn composerChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    vm.field.value = vm.draftText();
    textField(&vm.field);
    button(.{
        .id = .{ .text = "app.send" },
        .label = .{ .text = "Send", .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(8, 16),
        .h = .{ .fixed = 36 },
        .disabled = !vm.canSend(),
        .on_click = .{ .f = onSend, .ctx = vm },
    });
}

fn onSend(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    _ = vm.field.submit();
}

fn quiet(_: *Scope) void {}
