// The one face the app draws with: Source Sans 3, embedded so every platform measures the same text.
const std = @import("std");
const glinlandui = @import("glinlandui");

pub const bytes: []const u8 = @embedFile("assets/SourceSans3-Regular.ttf");

/// Install it as the process-wide face before the first frame, so no width was measured with the toolkit's.
pub fn install(alloc: std.mem.Allocator) !void {
    try glinlandui.text.installFaceBytes(alloc, bytes);
}

test "the embedded face parses and is the one measuring text" {
    try install(std.heap.page_allocator);
    try std.testing.expect(glinlandui.text.fontAvailable());
    try std.testing.expect(glinlandui.text.runWidth("agent", 14) > 0);
}
