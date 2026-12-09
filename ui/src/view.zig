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

/// A section of the pane as the rail names it: the label and the card it opens.
const rail_items = [_]struct { section: view_model.Section, text: []const u8 }{
    .{ .section = .agent, .text = "Agent" },
    .{ .section = .koneksi, .text = "Koneksi" },
    .{ .section = .perilaku, .text = "Perilaku" },
    .{ .section = .lanjutan, .text = "Lanjutan" },
    .{ .section = .tools, .text = "Tools" },
};

/// Every word the pane says, in the two languages it speaks: the mock's Indonesian, and the app's English.
const Words = struct {
    rail: [5][]const u8,
    card_title: [5][]const u8,
    card_hint: [5][]const u8,
    fields: [8][]const u8,
    add_agent: []const u8,
    ganti_key: []const u8,
    test_label: []const u8,
    salin: []const u8,
    reload: []const u8,
    provider_hint: []const u8,
    agent_name_hint: []const u8,
    agent_model_hint: []const u8,
    key_hint: []const u8,
    steps_hint: []const u8,
    effort_hint: []const u8,
    test_untested: []const u8,
    test_testing: []const u8,
    test_ok: []const u8,
    test_failed: []const u8,
    save_reading: []const u8,
    save_saving: []const u8,
    save_invalid: []const u8,
    key_stored: []const u8,
    key_empty: []const u8,
    budget_placeholder: []const u8,
    json_hint: []const u8,
    tools_title: []const u8,
    tools_hint: []const u8,
    tool_on: []const u8,
    tool_off: []const u8,
};

const words_id: Words = .{
    .rail = .{ "Agent", "Koneksi", "Perilaku", "Lanjutan", "Tools" },
    .card_title = .{ "Agent", "Koneksi", "Perilaku", "Lanjutan · khusus Anthropic", "MCP dan Tools" },
    .card_hint = .{
        "Agent yang dipakai chat baru. Tiap agent punya model, endpoint, dan key sendiri.",
        "Key tersimpan di file config dan ditampilkan di sini; hanya dipakai agent ini.",
        "Seberapa jauh agent boleh berjalan dan seberapa dalam ia berpikir.",
        "Tidak berlaku untuk provider openai saat ini, jadi dibuat redup.",
        "Dua cara klien mengakses tools backend ini, dan apa yang boleh dipanggil agent.",
    },
    .fields = .{ "Nama agent", "Endpoint", "API key", "Langkah maksimal", "Reasoning effort", "Thinking", "Thinking budget (token)", "Model" },
    .add_agent = "+ Agent baru",
    .ganti_key = "Ganti key",
    .test_label = "Uji koneksi",
    .salin = "Salin",
    .reload = "Muat ulang",
    .provider_hint = "Scripted menjawab offline (prompt = shell command). OpenAI dan Anthropic butuh endpoint dan key.",
    .agent_name_hint = "Dipakai chat untuk memilih agent ini",
    .agent_model_hint = "Nama model yang diminta agent",
    .key_hint = "Wajib untuk openai dan anthropic. Menyimpan tanpa mengisi key akan mempertahankan yang lama.",
    .steps_hint = "Berhenti dan melapor setelah langkah ini",
    .effort_hint = "Makin tinggi, makin teliti tetapi lebih lambat.",
    .test_untested = "Belum diuji sejak perubahan terakhir",
    .test_testing = "Menguji…",
    .test_ok = "Tersambung",
    .test_failed = "Gagal tersambung",
    .save_reading = "membaca…",
    .save_saving = "menyimpan…",
    .save_invalid = "tidak tersimpan",
    .key_stored = "Key tersimpan · ••••••••",
    .key_empty = "Tempel API key…",
    .budget_placeholder = "Kosong = setengah batas balasan",
    .json_hint = "Pengaturan yang sama sebagai satu dokumen: kedua wajah menampilkan nilai yang sama. Jeda setelah ketikan terakhir menyimpannya; dokumen yang bukan JSON tidak pernah dikirim.",
    .tools_title = "Tool agent ini",
    .tools_hint = "Matikan yang tidak boleh dipakai agent ini. Semua mati berarti agent tidak punya tool sama sekali; bawaan adalah semua dipakai.",
    .tool_on = "dipakai",
    .tool_off = "tidak dipakai",
};

const words_en: Words = .{
    .rail = .{ "Agent", "Connection", "Behaviour", "Advanced", "Tools" },
    .card_title = .{ "Agent", "Connection", "Behaviour", "Advanced · Anthropic only", "MCP and tools" },
    .card_hint = .{
        "The agent a new chat starts on. Every agent keeps its own model, endpoint and key.",
        "The key is stored in the config file and shown here; it belongs to this agent alone.",
        "How far the agent may run, and how deeply it thinks before it answers.",
        "Not in force for the openai provider right now, so it is shown dimmed.",
        "Two ways a client reaches this backend's tools, and what the agent may call.",
    },
    .fields = .{ "Agent name", "Endpoint", "API key", "Max steps", "Reasoning effort", "Thinking", "Thinking budget (tokens)", "Model" },
    .add_agent = "+ New agent",
    .ganti_key = "Change key",
    .test_label = "Test connection",
    .salin = "Copy",
    .reload = "Reload",
    .provider_hint = "Scripted answers offline (the prompt is the shell command). OpenAI and Anthropic need an endpoint and a key.",
    .agent_name_hint = "The key a chat picks this agent by",
    .agent_model_hint = "The model name this agent asks",
    .key_hint = "Required for openai and anthropic. Saving without a key keeps the one already stored.",
    .steps_hint = "It stops and reports after this many steps",
    .effort_hint = "Higher is more careful and slower.",
    .test_untested = "Not tested since the last change",
    .test_testing = "Testing…",
    .test_ok = "Connected",
    .test_failed = "Could not connect",
    .save_reading = "reading…",
    .save_saving = "saving…",
    .save_invalid = "not saved",
    .key_stored = "Key stored · ••••••••",
    .key_empty = "Paste an API key…",
    .budget_placeholder = "Empty = half the reply ceiling",
    .json_hint = "The same settings as one document: both faces show the same values. A pause after the last key saves it; a document that is not JSON is never sent.",
    .tools_title = "This agent's tools",
    .tools_hint = "Turn off what this agent may not use. All off means no tools at all; the default is every tool on.",
    .tool_on = "on",
    .tool_off = "off",
};

/// The words in force: the toggle in the head decides, and every string below comes from here.
fn words(vm: *ViewModel) *const Words {
    return if (vm.settings.language == .en) &words_en else &words_id;
}

/// The green the key row shows when a key is stored; the theme has no success role, and this is the only place that needs one.
const key_stored: glinlandui.Color = glinlandui.Color.rgb(0x7a, 0xb0, 0x7a);

fn settingsPane(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.settings.pane" },
        .direction = .column,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
        .pad = props.Pad.all(22),
        .gap = .{ .px = 16 },
    }, scope, settingsChildren);
}

fn settingsChildren(scope: *Scope) void {
    box(.{
        .id = .{ .text = "app.settings.head" },
        .direction = .row,
        .w = .grow,
        .child_align = .{ .y = .center },
        .gap = .{ .px = 10 },
    }, scope, settingsHead);
    box(.{
        .id = .{ .text = "app.settings.body" },
        .direction = .row,
        .w = .grow,
        .h = .grow,
        .gap = .{ .px = 20 },
    }, scope, settingsBody);
}

/// The head is the state of the pane: which face it shows, and whether the edit has landed yet.
fn settingsHead(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    box(.{
        .id = .{ .text = "app.settings.head.text" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
        .child_align = .{ .y = .center },
    }, scope, headTitle);
    box(.{
        .id = .{ .text = "app.settings.lang" },
        .direction = .row,
        .bg = t.colors.surface_variant,
        .radius = props.Radius.all(8),
        .pad = props.Pad.all(2),
        .gap = .{ .px = 2 },
    }, scope, settingsLanguages);
    if (vm.settings.dirty or vm.settings.saveState() == .invalid) {
        button(.{
            .id = .{ .text = "app.settings.reload" },
            .label = .{ .text = words(vm).reload, .size = t.type_scale.label, .color = t.colors.text },
            .bg = t.colors.surface,
            .hover_bg = t.colors.hover,
            .radius = props.Radius.all(6),
            .pad = props.Pad.axes(5, 10),
            .on_click = .{ .f = onReloadSettings, .ctx = vm },
        });
    }
    box(.{
        .id = .{ .text = "app.settings.modes" },
        .direction = .row,
        .bg = t.colors.surface_variant,
        .radius = props.Radius.all(8),
        .pad = props.Pad.all(2),
        .gap = .{ .px = 2 },
    }, scope, settingsSegments);
    iconButton(scope, "app.settings.close", "×", false, t.type_scale.title, .{ .f = onCloseSettings, .ctx = vm });
}

fn headTitle(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Settings", .size = t.type_scale.title, .color = t.colors.text } });
    // The save speaks only when it has something to say: the quiet head is the happy path.
    const state = vm.settings.saveState();
    if (state != .idle) {
        label(.{ .label = .{ .text = saveLabel(vm, state), .size = t.type_scale.caption, .color = saveColor(t, state) } });
    }
}

/// What the head says the auto-save is doing, in the one word that fits.
fn saveLabel(vm: *ViewModel, state: view_model.SaveState) []const u8 {
    const w = words(vm);
    return switch (state) {
        .reading => w.save_reading,
        .saving, .pending => w.save_saving,
        .invalid => w.save_invalid,
        .idle => w.save_saving,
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

/// The language the pane speaks: two letters, and every word the pane says follows them.
fn settingsLanguages(scope: *Scope) void {
    settingsLanguage(scope, .id, "ID");
    settingsLanguage(scope, .en, "EN");
}

fn settingsLanguage(scope: *Scope, language: view_model.Language, text: []const u8) void {
    const t = scope.vm.theme;
    const active = scope.vm.settings.language == language;
    scope.glyph = text;
    scope.glyph_fg = if (active) t.colors.on_primary else t.colors.text_dim;
    scope.glyph_size = t.type_scale.label;
    box(.{
        .id = .{ .text = switch (language) {
            .id => "app.settings.lang.id",
            .en => "app.settings.lang.en",
        } },
        .bg = if (active) t.colors.primary else null,
        .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(4, 9),
        .on_click = .{ .f = switch (language) {
            .id => onLanguageId,
            .en => onLanguageEn,
        }, .ctx = scope.vm },
    }, scope, glyphChild);
}

fn onLanguageId(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setLanguage(.id);
}

fn onLanguageEn(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setLanguage(.en);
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

/// The rail, then the card it picked: one decision at a time, on a pane this tall.
fn settingsBody(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.settings.rail" },
        .direction = .column,
        .w = .{ .fixed = 190 },
        .gap = .{ .px = 2 },
    }, scope, settingsRail);
    scroll(.{
        .id = .{ .text = "app.settings.form" },
        .direction = .vertical,
        .w = .grow,
        .h = .grow,
        .bg = t.colors.background,
        .thumb_bg = t.colors.surface_variant,
        .thumb_hover_bg = t.colors.primary,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 0 },
    }, scope, settingsFace);
}

fn settingsRail(scope: *Scope) void {
    const texts = words(scope.vm).rail;
    for (rail_items, 0..) |item, index| railItem(scope, item.section, texts[index], index);
}

fn railItem(scope: *Scope, section: view_model.Section, text: []const u8, index: usize) void {
    const vm = scope.vm;
    const t = vm.theme;
    const active = vm.settings.section == section;
    scope.glyph = text;
    scope.glyph_fg = if (active) t.colors.text else t.colors.text_dim;
    scope.glyph_size = t.type_scale.body;
    box(.{
        .id = .{ .indexed = .{ .prefix = "app.settings.rail", .index = @intCast(index) } },
        .w = .grow,
        .bg = if (active) t.colors.surface else null,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(8),
        .pad = props.Pad.axes(9, 12),
        .on_click = .{ .f = onRail, .ctx = &vm.rail_ctxs[index] },
    }, scope, glyphChild);
}

fn settingsFace(scope: *Scope) void {
    switch (scope.vm.settings.mode) {
        .form => {
            // The form's own card never shows the running notice; a refusal has to be seen, though.
            if (scope.vm.settings.notice_kind == .err) settingsNotice(scope);
            settingsCard(scope);
        },
        .json => settingsJson(scope),
    }
}

/// One card: surface, hairline, corners and room to breathe — the mock's whole visual language.
fn settingsCard(scope: *Scope) void {
    const t = scope.vm.theme;
    box(.{
        .id = .{ .text = "app.settings.card" },
        .direction = .column,
        .w = .grow,
        .bg = t.colors.surface,
        .radius = props.Radius.all(12),
        .pad = props.Pad.all(20),
        .gap = .{ .px = 14 },
        .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
    }, scope, settingsCardBody);
}

fn settingsCardBody(scope: *Scope) void {
    switch (scope.vm.settings.section) {
        .agent => agentCard(scope),
        .koneksi => koneksiCard(scope),
        .perilaku => perilakuCard(scope),
        .lanjutan => lanjutanCard(scope),
        .tools => toolsCard(scope),
    }
}

/// A card's name and the one line that says what the fields under it decide: the tag is the section, never the copy.
fn cardHead(scope: *Scope, section: view_model.Section, title: []const u8, hint: []const u8) void {
    const t = scope.vm.theme;
    label(.{ .label = .{ .text = title, .size = t.type_scale.label, .color = t.colors.text } });
    wrapped(scope, frame.formatText("app.settings.card.{s}", .{@tagName(section)}), hint, t.type_scale.caption, t.colors.text_dim, cardTextWidth());
}

/// A helper line under a field: the mock's small grey sentence.
fn fieldHint(scope: *Scope, id: []const u8, text: []const u8) void {
    fieldHintWidth(scope, id, text, cardTextWidth());
}

fn fieldHintWidth(scope: *Scope, id: []const u8, text: []const u8, width: f32) void {
    wrapped(scope, id, text, scope.vm.theme.type_scale.caption, scope.vm.theme.colors.text_dim, width);
}

// ---- agent -------------------------------------------------------------------------------------

fn agentCard(scope: *Scope) void {
    const t = scope.vm.theme;
    const w = words(scope.vm);
    cardHead(scope, .agent, w.card_title[0], w.card_hint[0]);
    box(.{
        .id = .{ .text = "app.settings.agents" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 8 },
        .child_align = .{ .y = .center },
    }, scope, agentChips);
    box(.{
        .id = .{ .text = "app.settings.agent.columns" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 14 },
        .child_align = .{ .y = .bottom },
    }, scope, agentColumns);
    label(.{ .label = .{ .text = "Provider", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    box(.{
        .id = .{ .text = "app.settings.provider" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 4 },
    }, scope, providerSegments);
    fieldHint(scope, "app.settings.provider.hint", w.provider_hint);
}

/// The agent chips, then `+ Agent baru`: the dashed door the mock puts beside them.
fn agentChips(scope: *Scope) void {
    modelPickChips(scope);
    const t = scope.vm.theme;
    button(.{
        .id = .{ .text = "app.settings.agent_new" },
        .label = .{ .text = "+ Agent baru", .size = t.type_scale.caption, .color = t.colors.text_dim },
        .bg = t.colors.surface,
        .hover_bg = t.colors.hover,
        .border = .{ .width = .{ .px = 1 }, .color = t.colors.divider },
        .radius = props.Radius.all(10),
        .pad = props.Pad.axes(4, 12),
        .on_click = .{ .f = onAddAgent, .ctx = scope.vm },
    });
}

fn agentColumns(scope: *Scope) void {
    const column = props.Size{ .fixed = (cardTextWidth() - 14) / 2 };
    box(.{
        .id = .{ .text = "app.settings.agent.name.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, agentNameColumn);
    box(.{
        .id = .{ .text = "app.settings.agent.model.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, agentModelColumn);
}

fn agentNameColumn(scope: *Scope) void {
    settingsField(scope, 0);
    fieldHintWidth(scope, "app.settings.agent.name.hint", words(scope.vm).agent_name_hint, columnTextWidth());
}

fn agentModelColumn(scope: *Scope) void {
    settingsField(scope, 7);
    fieldHintWidth(scope, "app.settings.agent.model.hint", words(scope.vm).agent_model_hint, columnTextWidth());
}

/// The provider as a full-width segment: three equal halves of one decision.
fn providerSegments(scope: *Scope) void {
    const width = (cardTextWidth() - 8) / 3;
    providerSegment(scope, .scripted, onScripted, width);
    providerSegment(scope, .openai, onOpenai, width);
    providerSegment(scope, .anthropic, onAnthropic, width);
}

fn providerSegment(scope: *Scope, kind: view_model.Provider, click: *const fn (?*anyopaque) void, width: f32) void {
    const t = scope.vm.theme;
    const active = scope.vm.settings.provider == kind;
    button(.{
        .id = .{ .text = frame.formatText("app.settings.{s}", .{@tagName(kind)}) },
        .label = .{ .text = @tagName(kind), .size = t.type_scale.body, .color = if (active) t.colors.on_primary else t.colors.text },
        .bg = if (active) t.colors.primary else t.colors.surface_variant,
        .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
        .w = .{ .fixed = width },
        .h = .{ .fixed = 38 },
        .radius = props.Radius.all(6),
        .on_click = .{ .f = click, .ctx = scope.vm },
    });
}

// ---- koneksi -----------------------------------------------------------------------------------

fn koneksiCard(scope: *Scope) void {
    const t = scope.vm.theme;
    const w = words(scope.vm);
    cardHead(scope, .koneksi, w.card_title[1], w.card_hint[1]);
    label(.{ .label = .{ .text = "Endpoint", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    settingsField(scope, 1);

    label(.{ .label = .{ .text = "API key", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    box(.{
        .id = .{ .text = "app.settings.key.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 10 },
        .child_align = .{ .y = .center },
    }, scope, keyRow);

    fieldHint(scope, "app.settings.key.hint", words(scope.vm).key_hint);
    box(.{
        .id = .{ .text = "app.settings.test.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 12 },
        .child_align = .{ .y = .center },
    }, scope, testRow);
}

fn keyRow(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    // The dot is the state, not decoration: green means the backend holds a key for this agent.
    box(.{
        .id = .{ .text = "app.settings.key.dot" },
        .w = .{ .fixed = 9 },
        .h = .{ .fixed = 9 },
        .radius = props.Radius.all(5),
        .bg = if (vm.settings.keyExists()) key_stored else t.colors.divider,
    }, scope, quiet);
    // The field says what is stored as its placeholder: a key is never sent back, so none is ever shown.
    const field = &vm.settings_boxes[2];
    field.value = settingsValue(vm, 2);
    field.placeholder = if (vm.settings.keyExists()) words(vm).key_stored else words(vm).key_empty;
    field.placeholder_fg = t.colors.text_dim;
    textField(field);
    button(.{
        .id = .{ .text = "app.settings.key.change" },
        .label = .{ .text = words(scope.vm).ganti_key, .size = t.type_scale.label, .color = t.colors.text },
        .bg = t.colors.surface_variant,
        .hover_bg = t.colors.hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(8, 14),
        .on_click = .{ .f = onGantiKey, .ctx = scope.vm },
    });
}

fn testRow(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    button(.{
        .id = .{ .text = "app.settings.test" },
        .label = .{ .text = words(scope.vm).test_label, .size = t.type_scale.label, .color = t.colors.on_primary },
        .bg = t.colors.primary,
        .hover_bg = t.colors.primary_hover,
        .radius = props.Radius.all(6),
        .pad = props.Pad.axes(8, 16),
        .on_click = .{ .f = onTestConnection, .ctx = vm },
    });
    label(.{ .label = .{
        .text = testWords(vm),
        .size = t.type_scale.caption,
        .color = switch (vm.settings.test_state) {
            .ok => key_stored,
            .failed => danger,
            else => t.colors.text_dim,
        },
    } });
}

/// What the status line beside the button says: never "ok" unless the backend really answered.
fn testWords(vm: *ViewModel) []const u8 {
    const w = words(vm);
    return switch (vm.settings.test_state) {
        .testing => w.test_testing,
        .ok => w.test_ok,
        .failed => if (vm.settings.testText().len > 0) vm.settings.testText() else w.test_failed,
        else => w.test_untested,
    };
}

// ---- perilaku ----------------------------------------------------------------------------------

fn perilakuCard(scope: *Scope) void {
    const w = words(scope.vm);
    cardHead(scope, .perilaku, w.card_title[2], w.card_hint[2]);
    box(.{
        .id = .{ .text = "app.settings.perilaku.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 16 },
        .child_align = .{ .y = .top },
    }, scope, perilakuColumns);
}

fn perilakuColumns(scope: *Scope) void {
    const column = props.Size{ .fixed = (cardTextWidth() - 16) / 2 };
    box(.{
        .id = .{ .text = "app.settings.steps.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, stepsColumn);
    box(.{
        .id = .{ .text = "app.settings.effort.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, effortColumn);
}

fn stepsColumn(scope: *Scope) void {
    settingsField(scope, 3);
    fieldHintWidth(scope, "app.settings.steps.hint", words(scope.vm).steps_hint, columnTextWidth());
}

fn effortColumn(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Reasoning effort", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    box(.{
        .id = .{ .text = "app.settings.effort.segments" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 4 },
    }, scope, effortSegments);
    plainField(scope, 4);
    fieldHintWidth(scope, "app.settings.effort.hint", words(scope.vm).effort_hint, columnTextWidth());
}

fn effortSegments(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const width = ((cardTextWidth() - 16) / 2 - 12) / 4;
    const current = std.mem.trim(u8, vm.settings.effortText(), " \t");
    for (vm.effortChoices(), 0..) |choice, index| {
        vm.effort_ctxs[index] = .{ .vm = vm, .index = index };
        const active = std.mem.eql(u8, choice, current);
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.effort", .index = @intCast(index) } },
            .label = .{ .text = choice, .size = t.type_scale.caption, .color = if (active) t.colors.on_primary else t.colors.text },
            .bg = if (active) t.colors.primary else t.colors.surface_variant,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .w = .{ .fixed = width },
            .h = .{ .fixed = 32 },
            .radius = props.Radius.all(6),
            .on_click = .{ .f = onPickEffort, .ctx = &vm.effort_ctxs[index] },
        });
    }
}

// ---- lanjutan ----------------------------------------------------------------------------------

fn lanjutanCard(scope: *Scope) void {
    const w = words(scope.vm);
    cardHead(scope, .lanjutan, w.card_title[3], w.card_hint[3]);
    box(.{
        .id = .{ .text = "app.settings.lanjutan.row" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 16 },
        .child_align = .{ .y = .top },
    }, scope, lanjutanColumns);
}

fn lanjutanColumns(scope: *Scope) void {
    const column = props.Size{ .fixed = (cardTextWidth() - 16) / 2 };
    box(.{
        .id = .{ .text = "app.settings.thinking.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, thinkingColumn);
    box(.{
        .id = .{ .text = "app.settings.budget.column" },
        .direction = .column,
        .w = column,
        .gap = .{ .px = 6 },
    }, scope, budgetColumn);
}

fn thinkingColumn(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Thinking", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    box(.{
        .id = .{ .text = "app.settings.thinking.segments" },
        .direction = .row,
        .w = .grow,
        .gap = .{ .px = 4 },
    }, scope, thinkingSegments);
    plainField(scope, 5);
}

fn thinkingSegments(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const width = ((cardTextWidth() - 16) / 2 - 8) / 3;
    for (vm.thinkingChoices(), 0..) |choice, index| {
        vm.thinking_ctxs[index] = .{ .vm = vm, .index = index };
        const active = vm.thinkingSelected(choice);
        button(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.thinking", .index = @intCast(index) } },
            .label = .{ .text = choice, .size = t.type_scale.caption, .color = if (active) t.colors.on_primary else t.colors.text },
            .bg = if (active) t.colors.primary else t.colors.surface_variant,
            .hover_bg = if (active) t.colors.primary_hover else t.colors.hover,
            .w = .{ .fixed = width },
            .h = .{ .fixed = 32 },
            .radius = props.Radius.all(6),
            .on_click = .{ .f = onPickThinking, .ctx = &vm.thinking_ctxs[index] },
        });
    }
}

fn budgetColumn(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = "Thinking budget (token)", .size = t.type_scale.caption, .color = t.colors.text_dim } });
    const field = &vm.settings_boxes[6];
    field.value = settingsValue(vm, 6);
    field.placeholder = words(vm).budget_placeholder;
    field.placeholder_fg = t.colors.text_dim;
    textField(field);
}

// ---- tools -------------------------------------------------------------------------------------

fn toolsCard(scope: *Scope) void {
    const w = words(scope.vm);
    cardHead(scope, .tools, w.tools_title, w.tools_hint);
    box(.{
        .id = .{ .text = "app.settings.tools" },
        .direction = .column,
        .w = .grow,
        .gap = .{ .px = 6 },
    }, scope, toolRows);
}

fn toolRows(scope: *Scope) void {
    const vm = scope.vm;
    for (vm.settings.toolsView(), 0..) |_, index| {
        vm.tool_ctxs[index] = .{ .vm = vm, .index = index };
        scope.block = index;
        box(.{
            .id = .{ .indexed = .{ .prefix = "app.settings.tool", .index = @intCast(index) } },
            .direction = .row,
            .w = .grow,
            .bg = vm.theme.colors.surface_variant,
            .hover_bg = vm.theme.colors.hover,
            .radius = props.Radius.all(8),
            .pad = props.Pad.axes(8, 12),
            .gap = .{ .px = 10 },
            .child_align = .{ .y = .center },
            .on_click = .{ .f = onToggleToolRow, .ctx = &vm.tool_ctxs[index] },
        }, scope, toolRowChildren);
    }
}

fn toolRowChildren(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;
    const index = scope.block;
    const tool = &vm.settings.toolsView()[index];
    const name = tool.name[0..tool.name_len];
    const on = vm.settings.toolEnabled(name);
    label(.{ .label = .{ .text = name, .size = t.type_scale.body, .color = if (on) t.colors.text else t.colors.text_dim } });
    box(.{ .id = .{ .text = frame.formatText("app.settings.tool.{d}.space", .{index}) }, .w = .grow, .h = .{ .fixed = 1 } }, scope, quiet);
    label(.{ .label = .{
        .text = if (on) words(vm).tool_on else words(vm).tool_off,
        .size = t.type_scale.caption,
        .color = if (on) t.colors.primary else t.colors.text_dim,
    } });
}

fn onToggleToolRow(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.ChoiceCtx = @ptrCast(@alignCast(raw.?));
    const view = ctx.vm.settings.toolsView();
    if (ctx.index >= view.len) return;
    const tool = &view[ctx.index];
    ctx.vm.toggleAgentTool(tool.name[0..tool.name_len]);
}

/// One labelled field, by its index in `view_model.settings_fields`.
fn settingsField(scope: *Scope, index: usize) void {
    const vm = scope.vm;
    const t = vm.theme;
    label(.{ .label = .{ .text = words(vm).fields[index], .size = t.type_scale.label, .color = t.colors.text } });
    const field = &vm.settings_boxes[index];
    field.value = settingsValue(vm, index);
    field.w = .grow;
    field.placeholder = "";
    textField(field);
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
    wrapped(scope, "app.settings.notice.text", vm.settings.noticeText(), t.type_scale.caption, noticeColor(t, vm.settings.notice_kind), cardTextWidth() - 20);
}

fn onAddAgent(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.addAgent();
}

fn onGantiKey(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.gantiKey();
}

fn onTestConnection(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.testConnection();
}

fn onRail(raw: ?*anyopaque) void {
    const ctx: *view_model.ViewModel.ChoiceCtx = @ptrCast(@alignCast(raw.?));
    ctx.vm.selectSectionIndex(ctx.index);
}

/// The JSON face: the same settings as one document, committed by a pause and never while it is unreadable.
fn settingsJson(scope: *Scope) void {
    const vm = scope.vm;
    const t = vm.theme;

    settingsNotice(scope);
    wrapped(scope, "app.settings.json.hint", words(vm).json_hint, t.type_scale.caption, t.colors.text_dim, settingsTextWidth());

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
        .label = .{ .text = words(scope.vm).salin, .size = t.type_scale.caption, .color = t.colors.text },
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

fn onFormMode(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setMode(.form);
}

fn onJsonMode(raw: ?*anyopaque) void {
    const vm: *ViewModel = @ptrCast(@alignCast(raw.?));
    vm.setMode(.json);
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

/// A field whose label the control above already says: no second caption.
fn plainField(scope: *Scope, index: usize) void {
    const vm = scope.vm;
    const field = &vm.settings_boxes[index];
    field.value = settingsValue(vm, index);
    field.w = .grow;
    field.placeholder = "";
    textField(field);
}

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
    // The pane, less its padding, its rail, the gap after the rail and the scrollbar's gutter.
    return @max(160, frame.viewport().w - sidebar_w.px - 1 - 44 - 190 - 20 - 14);
}

/// The width a card's own text may take: the pane less the card's padding on both sides.
fn cardTextWidth() f32 {
    return @max(140, settingsTextWidth() - 40);
}

/// The width one of a card's two columns may take: the gap between them comes off the card's own width.
fn columnTextWidth() f32 {
    return @max(120, (cardTextWidth() - 14) / 2);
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
