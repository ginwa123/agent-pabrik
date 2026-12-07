// The app as a module: what `@import("agent_pabrik_ui")` gives a test, and nothing more.
pub const app = @import("app.zig");
pub const api = @import("api.zig");
pub const job = @import("job.zig");
pub const smoke = @import("smoke.zig");
pub const sse = @import("sse.zig");
pub const wire = @import("wire.zig");
pub const view = @import("view.zig");
pub const view_model = @import("view_model.zig");
pub const reasoning = @import("reasoning.zig");
pub const tool_view = @import("tool_view.zig");
pub const markdown = @import("markdown.zig");
pub const font = @import("font.zig");

// Every file's own tests, collected without adding an anonymous one of its own.
comptime {
    _ = @import("wire.zig");
    _ = @import("api.zig");
    _ = @import("job.zig");
    _ = @import("smoke.zig");
    _ = @import("sse.zig");
    _ = @import("view_model.zig");
    _ = @import("view.zig");
    _ = @import("reasoning.zig");
    _ = @import("tool_view.zig");
    _ = @import("markdown.zig");
    _ = @import("app.zig");
    _ = @import("font.zig");
}
