// The view: pure declaration from the model's state. A widget raises an intent; the next frame draws the answer.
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
    header(scope);
    transcript(scope);
    composer(scope);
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
