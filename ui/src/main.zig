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

    const base_url = value(init.minimal.args, gpa, "--base-url") orelse "http://127.0.0.1:8791";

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
    // `--settings` opens the window on that pane, which is also how a screenshot of it is taken.
    if (flag(init.minimal.args, gpa, "--settings") != null) app.vm.openSettings();

    var host = try glinlandui.host.Host.init(gpa, app, ui.app.App.content);
    defer host.deinit();
    host.theme = app.theme;
    host.min_content = .{ .w = 760, .h = 520 };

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
    \\  agent-pabrik-ui [--base-url URL]
    \\  agent-pabrik-ui --smoke [--base-url URL] [--cwd DIR] [--prompt TEXT]
    \\  agent-pabrik-ui --settings
    \\
    \\  The backend defaults to http://127.0.0.1:8791 (start it with `agent-pabrik serve`).
    \\  New chat picks a folder; the agent runs its tools there.
    \\  --smoke runs one real REST round trip with no window and prints the transcript.
    \\
    \\flags: --base-url URL, --settings, --smoke, --cwd DIR, --prompt TEXT, --version, --help
    \\
;
