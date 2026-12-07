// The entry point: the window, the Host, and the composable it renders. Nothing else.
const std = @import("std");
const glinlandui = @import("glinlandui");
const ui = @import("agent_pabrik_ui");

pub const version = "0.1.0";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // `--help` and `--version` answer without a window, which is how a script asks this binary what it is.
    if (flag(init.minimal.args, gpa, "--version") != null or flag(init.minimal.args, gpa, "-V") != null) {
        var buffer: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "agent-pabrik-ui {s}\n", .{version}) catch "agent-pabrik-ui\n";
        std.Io.File.stdout().writeStreamingAll(init.io, line) catch {};
        return;
    }
    if (flag(init.minimal.args, gpa, "--help") != null or flag(init.minimal.args, gpa, "-h") != null) {
        std.Io.File.stdout().writeStreamingAll(init.io, usage) catch {};
        return;
    }

    const base_url = value(init.minimal.args, gpa, "--base-url") orelse ui.api.default_base_url;

    // `--smoke`: one real round trip over REST with no window, which is what a build and CI run.
    if (flag(init.minimal.args, gpa, "--smoke") != null) {
        const folder = value(init.minimal.args, gpa, "--cwd") orelse currentFolder(init.io, gpa) orelse ".";
        const prompt = value(init.minimal.args, gpa, "--prompt") orelse "pwd";
        std.process.exit(try ui.smoke.run(gpa, init.io, .{ .base_url = base_url, .cwd = folder, .prompt = prompt }));
    }

    // The app's own face, installed before the first frame so no width was measured with the toolkit's.
    ui.font.install(gpa) catch |err| glinlandui.log.warn("the embedded face could not be installed ({s}); using the toolkit's", .{@errorName(err)});

    const app = try ui.app.App.init(gpa, init.io, .{ .base_url = base_url });
    defer app.deinit();
    app.start();
    // `--dev`: the glinlandui devtool drives this app with no window, exactly as a browser test drives a page.
    if (flag(init.minimal.args, gpa, "--dev") != null) return runDev(gpa, init.io, init.minimal.args, app);
    // `--settings` opens the window on that pane, which is also how a screenshot of it is taken.
    if (flag(init.minimal.args, gpa, "--settings") != null) app.vm.openSettings();

    var host = try glinlandui.host.Host.init(gpa, app, ui.app.App.content);
    defer host.deinit();
    host.theme = app.theme;
    host.min_content = .{ .w = 760, .h = 520 };
    // `--inspect` (or `GLIN_DEVTOOLS=1`): glinlandui's own inspector, on a right click over any node of this window.
    if (flag(init.minimal.args, gpa, "--inspect") != null or glinlandui.platform.devtoolsRequested()) {
        _ = glinlandui.devtools.attach(gpa, &host);
        std.Io.File.stderr().writeStreamingAll(init.io, "inspect: right-click any node for the component tree\n") catch {};
    }

    var window = glinlandui.Window.init(gpa, .{
        .app_id = "agent-pabrik-ui",
        .title = "agent-pabrik",
        .width = 1080,
        .height = 760,
        .min_width = 760,
        .min_height = 520,
    });
    // While a call is in flight the window keeps presenting frames, so the poll can collect it.
    app.vm.pump = .{ .ctx = &window, .set_fn = setAnimating };
    window.delegate = host.delegate();
    try window.run();
}

/// `--dev`: the glinlandui devtool drives the real app headlessly and prints its tree, so a bug is reproduced on the same nodes a person clicks (`--do=click:app.settings`, `--do=type:settings.api_key:sk-x`).
fn runDev(gpa: std.mem.Allocator, io: std.Io, args: std.process.Args, app: *ui.app.App) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return error.NoArguments;
    defer iterator.deinit();
    _ = iterator.skip();
    while (iterator.next()) |argument| try argv.append(gpa, argument);
    const opts = glinlandui.devtools.cli.parse(argv.items);

    // A devtool run cannot sit out the 600 ms a person pauses for, so here the pause is the next frame.
    app.vm.settings.debounce_ms = 0;
    var driver = try glinlandui.testing.Driver.initOwned(std.heap.page_allocator, app, ui.app.App.content);
    defer driver.deinit();
    driver.host.theme = app.theme;
    driver.headless = true;
    const width: u32 = if (opts.size_given) opts.width else 1080;
    const height: u32 = if (opts.size_given) opts.height else 760;
    try driver.start(.{ .width = width, .height = height });
    try settleDev(io, app, &driver);

    if (opts.bad_action) return error.BadAction;
    for (opts.actions[0..opts.action_count]) |action| {
        try playDev(&driver, action);
        try settleDev(io, app, &driver);
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const snap = glinlandui.devtools.snapshot.Snapshot.build(width, height);
    if (opts.json) {
        try snap.writeJson(&out.writer, .{ .depth = opts.depth, .pretty = true });
    } else {
        try snap.writeText(&out.writer, opts.depth);
    }
    const written = try out.toOwnedSlice();
    defer gpa.free(written);
    try std.Io.File.stdout().writeStreamingAll(io, written);
}

/// One action through the app's own pointer and key path, then the frame that shows its effect.
fn playDev(driver: *glinlandui.testing.Driver, action: glinlandui.devtools.cli.Action) !void {
    if (action.kind == .key) {
        const code = try std.fmt.parseInt(u32, action.target, 10);
        _ = try driver.key(code);
        return;
    }
    const at = try glinlandui.devtools.cli.targetOf(action);
    if (action.kind == .type_text) {
        // Focus first and run the frame that hands the field the keyboard, then type — the two steps a person takes.
        try glinlandui.devtools.cli.performOn(driver.host, .{ .kind = .click, .target = action.target }, at);
        driver.frame();
        try driver.typeText(action.args);
        return;
    }
    if (action.kind == .longpress) {
        driver.pressAt(at.x, at.y);
        var held: usize = 0;
        while (held < 12) : (held += 1) driver.frame();
        driver.releaseAt(at.x, at.y);
        return;
    }
    try glinlandui.devtools.cli.performOn(driver.host, action, at);
    driver.frame();
}

/// Run frames until nothing is in flight, the way the window's pump does, so a real round trip really lands.
fn settleDev(io: std.Io, app: *ui.app.App, driver: *glinlandui.testing.Driver) !void {
    var spent: usize = 0;
    while ((app.vm.busy() or app.vm.settingsAwaiting()) and spent < 20_000) : (spent += 1) {
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        driver.frame();
    }
    driver.frame();
    if (spent >= 20_000) return error.NeverSettled;
}

// Only a backend that can be asked has `setAnimating`; the Linux window draws on demand, so there it is a no-op.
fn setAnimating(ctx: ?*anyopaque, on: bool) void {
    const win: *glinlandui.Window = @ptrCast(@alignCast(ctx.?));
    if (@hasDecl(glinlandui.Window, "setAnimating")) win.setAnimating(on);
}

/// `--name value` or `--name=value`: the argument the flag carries, or null when it is not there.
fn value(args: std.process.Args, gpa: std.mem.Allocator, asked: []const u8) ?[]const u8 {
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return null;
    defer iterator.deinit();
    _ = iterator.skip();
    while (iterator.next()) |argument| {
        if (std.mem.eql(u8, argument, asked)) return iterator.next();
        if (std.mem.startsWith(u8, argument, asked) and argument.len > asked.len and argument[asked.len] == '=') {
            return argument[asked.len + 1 ..];
        }
    }
    return null;
}

/// `--flag`: present or not, with no value of its own.
fn flag(args: std.process.Args, gpa: std.mem.Allocator, asked: []const u8) ?[]const u8 {
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return null;
    defer iterator.deinit();
    _ = iterator.skip();
    while (iterator.next()) |argument| {
        if (std.mem.eql(u8, argument, asked)) return argument;
    }
    return null;
}

/// The folder this process was started in: what `--smoke` works in when no `--cwd` says otherwise.
fn currentFolder(io: std.Io, gpa: std.mem.Allocator) ?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = std.Io.Dir.cwd().realPath(io, &buffer) catch return null;
    return gpa.dupe(u8, buffer[0..length]) catch null;
}

const usage =
    \\agent-pabrik-ui — a desktop chat window for the agent-pabrik backend
    \\
    \\usage:
    \\  agent-pabrik-ui [--base-url URL] [--inspect]
    \\  agent-pabrik-ui --smoke [--base-url URL] [--cwd DIR] [--prompt TEXT]
    \\  agent-pabrik-ui --settings
    \\  agent-pabrik-ui --dev [--base-url URL] [--do=ACTION ...] [--text|--json]
    \\
    \\  The backend defaults to http://127.0.0.1:8791 (start it with `agent-pabrik serve`).
    \\  New chat picks a folder; the agent runs its tools there.
    \\  --smoke runs one real REST round trip with no window and prints the transcript.
    \\  --dev runs the real window headless under the glinlandui devtool and prints its tree.
    \\
    \\flags: --base-url URL, --settings, --inspect, --smoke, --cwd DIR, --prompt TEXT, --dev, --do=ACTION, --text, --json, --size=WxH, --version, --help
    \\
;
