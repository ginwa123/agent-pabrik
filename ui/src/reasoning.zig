// What each vendor's models are known to take for reasoning, and the switch an Anthropic model takes: quick picks, never a gate.
const std = @import("std");

pub const Rule = struct {
    prefix: []const u8,
    efforts: []const []const u8,
};

/// The families ginwaaitoolbox's model catalog (models.dev) knows: an empty list means the vendor has no effort knob.
pub const rules = [_]Rule{
    .{ .prefix = "deepseek", .efforts = &.{ "low", "high", "max" } },
    .{ .prefix = "gpt-5", .efforts = &.{ "minimal", "low", "medium", "high" } },
    .{ .prefix = "gpt-6", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "o1", .efforts = &.{ "minimal", "low", "medium", "high" } },
    .{ .prefix = "o3", .efforts = &.{ "minimal", "low", "medium", "high" } },
    .{ .prefix = "o4", .efforts = &.{ "minimal", "low", "medium", "high" } },
    .{ .prefix = "qwen3", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "kimi", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "glm", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "grok", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "minimax", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "mimo", .efforts = &.{ "low", "medium", "high" } },
    .{ .prefix = "claude", .efforts = &.{} },
    .{ .prefix = "hy", .efforts = &.{} },
};

/// The three values a reasoning vendor accepts when nothing more specific is known.
pub const general_efforts = [_][]const u8{ "low", "medium", "high" };

/// The Anthropic switch: nothing sent, a budget, or the API's own choice.
pub const thinking_choices = [_][]const u8{ "off", "on", "auto" };

/// The effort values this model is known to take; empty when its vendor uses the thinking switch instead.
pub fn effortsFor(model: []const u8) []const []const u8 {
    for (rules) |rule| {
        if (!std.ascii.startsWithIgnoreCase(model, rule.prefix)) continue;
        return if (rule.efforts.len > 0) rule.efforts else &.{};
    }
    return &general_efforts;
}

/// Whether a thinking value is one of the three the form offers, so the pane can mark the active chip.
pub fn isThinkingChoice(value: []const u8) bool {
    return std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "on") or std.mem.eql(u8, value, "auto");
}

test "a family is quick-picked from what it publishes, and an unknown model gets the general three" {
    try std.testing.expectEqualStrings("max", effortsFor("deepseek-v4.1-flash")[2]);
    try std.testing.expectEqual(@as(usize, 4), effortsFor("gpt-5.6-luna").len);
    try std.testing.expectEqualStrings("minimal", effortsFor("o3-mini")[0]);
    // A model whose vendor takes a thinking budget instead offers no effort at all.
    try std.testing.expectEqual(@as(usize, 0), effortsFor("claude-sonnet-4-5").len);
    try std.testing.expectEqualStrings("medium", effortsFor("some-local-model")[1]);
    // The case a person types does not decide which family it is.
    try std.testing.expectEqualStrings("low", effortsFor("DeepSeek-V3")[0]);
}

test "the thinking switch has exactly the three states the API takes" {
    try std.testing.expectEqual(@as(usize, 3), thinking_choices.len);
    try std.testing.expect(isThinkingChoice("auto"));
    try std.testing.expect(!isThinkingChoice("maybe"));
    try std.testing.expect(!isThinkingChoice(""));
}
