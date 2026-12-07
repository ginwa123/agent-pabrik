// The Activity: it owns the client and the ViewModel, and its `content` is the window's root function.
const std = @import("std");
const glinlandui = @import("glinlandui");
const api = @import("api.zig");
const sse = @import("sse.zig");
const view_model = @import("view_model.zig");
const view = @import("view.zig");

pub const Options = struct {
    /// Where the backend answers. The one thing a run configures, and the server's own default unless it is said.
    base_url: []const u8 = api.default_base_url,
    /// A test installs its own transport, so the suite never touches a socket.
    transport: ?api.Transport = null,
    /// A test installs its own folder answer, so the suite never opens a dialog.
    dialogs: view_model.Dialogs = .{},
    /// A test installs its own event stream, so the suite never opens a socket.
    source: sse.Source = .{},
};

/// Heap-allocated on purpose: the client's address travels inside the transport, so the App must not move.
pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: ?api.Client = null,
    vm: *view_model.ViewModel = undefined,
    theme: glinlandui.theme.Theme = glinlandui.theme.dark,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !*App {
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io };

        var transport = options.transport;
        var source = options.source;
        if (transport == null) {
            self.client = api.Client.init(gpa, options.base_url);
            if (self.client) |*client| {
                transport = client.transport();
                // A real stream's close joins a libcurl worker, so the frame only ever retires it.
                source = .{ .ctx = client, .open_fn = sse.openReal, .slow_close = true };
            }
        }
        self.vm = try view_model.ViewModel.init(gpa, io, transport.?, options.dialogs, source);
        return self;
    }

    pub fn deinit(self: *App) void {
        self.vm.deinit();
        if (self.client) |*client| client.deinit();
        self.gpa.destroy(self);
    }

    /// `onCreate`: the model starts its screen, and the field takes the keyboard.
    pub fn start(self: *App) void {
        self.vm.start(self.theme);
    }

    /// `setContent { ChatScreen() }`: the window repaints after every event, and a timer asks for its own frame.
    pub fn content(ctx: ?*anyopaque, w: u32, h: u32) void {
        _ = w;
        _ = h;
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.vm.tick();
        var scope = view.Scope{ .vm = self.vm };
        view.ChatScreen(&scope);
    }
};

test "an app with an injected transport opens without a client and starts on the model" {
    const app = try App.init(std.testing.allocator, std.testing.io, .{ .transport = .{ .send_fn = api.sendOffline } });
    defer app.deinit();

    try std.testing.expect(app.client == null);
    try std.testing.expect(app.vm.started == false);
    app.start();
    try std.testing.expect(app.vm.started);
    try std.testing.expect(!app.vm.hasChat());
}
