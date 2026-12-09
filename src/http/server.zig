const std = @import("std");
const kserver = @import("kabelweb").server;
const app_mod = @import("../app.zig");
const handlers = @import("handlers.zig");
const sse = @import("sse.zig");

pub fn serve(app: *app_mod.App) !void {
    const address = try kserver.Address.init(app.config.host, app.config.port);
    var server = try kserver.GinwaServer.init(app.allocator, app.io, address);
    defer server.deinit();

    handlers.attach(app);
    defer handlers.detach();
    app.broker.attach(&server.sse_manager);
    sse.setActive(&app.broker);
    server.sse_manager.on_disconnect = sse.dropClient;
    defer {
        server.sse_manager.on_disconnect = null;
        sse.setActive(null);
        app.broker.detach();
    }

    try registerRoutes(&server.router);
    try server.sse_manager.startEventLoop(5);
    defer server.sse_manager.stop();

    app.logger.info("listening on http://{s}:{d} (provider {s})", .{ app.config.host, app.config.port, @tagName(app.config.provider) });
    try server.listenEventLoop(.{ .dispatch_mode = .worker_pool });
}

pub fn registerRoutes(router: *kserver.Router) !void {
    var root = router.group("");
    try root.get("/health", handlers.health);
    try root.get("/api/tools", handlers.listTools);
    try root.post("/api/sessions", handlers.createSession);
    try root.get("/api/sessions", handlers.listSessions);
    try root.get("/api/sessions/:id", handlers.showSession);
    try root.patch("/api/sessions/:id", handlers.patchSession);
    try root.delete("/api/sessions/:id", handlers.deleteSession);
    try root.post("/api/sessions/:id/messages", handlers.postMessage);
    try root.delete("/api/sessions/:id/run", handlers.cancelRun);
    try root.sse("/api/sessions/:id/events", handlers.eventStream);
    try root.get("/api/config", handlers.getConfig);
    try root.patch("/api/config", handlers.patchConfig);
    try root.post("/api/config/test", handlers.testConfig);
    try root.post("/mcp", handlers.mcpPost);
}

test "every route this server serves is registered and reachable by a client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var router = kserver.Router.init(allocator);
    defer router.deinit();

    try registerRoutes(&router);

    const probes = [_]struct { method: []const u8, path: []const u8 }{
        .{ .method = "GET", .path = "/health" },
        .{ .method = "GET", .path = "/api/tools" },
        .{ .method = "POST", .path = "/api/sessions" },
        .{ .method = "GET", .path = "/api/sessions" },
        .{ .method = "GET", .path = "/api/sessions/s_1" },
        .{ .method = "PATCH", .path = "/api/sessions/s_1" },
        .{ .method = "DELETE", .path = "/api/sessions/s_1" },
        .{ .method = "POST", .path = "/api/sessions/s_1/messages" },
        .{ .method = "DELETE", .path = "/api/sessions/s_1/run" },
        .{ .method = "GET", .path = "/api/config" },
        .{ .method = "PATCH", .path = "/api/config" },
        .{ .method = "POST", .path = "/api/config/test" },
        .{ .method = "POST", .path = "/mcp" },
    };
    for (probes) |probe| {
        var request: kserver.HttpRequest = .{
            .method = probe.method,
            .path = probe.path,
            .version = "HTTP/1.1",
            .headers = std.StringHashMap([]const u8).init(allocator),
            .body = "",
            .raw = "",
            .params = std.StringHashMap([]const u8).init(allocator),
            .query = std.StringHashMap([]const u8).init(allocator),
            ._client_fd = -1,
        };
        const ctx: kserver.HttpContext = .{ .allocator = allocator, .io = std.testing.io };
        try std.testing.expect(router.matchRoute(request.method, request.path, &request, ctx) != null);
    }
}
