const std = @import("std");

pub const Error = error{OutOfMemory} || std.Io.Writer.Error;

pub fn stringify(allocator: std.mem.Allocator, value: anytype) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// Like `stringify`, but a null optional field is left out instead of written as `null`.
pub fn stringifyLean(allocator: std.mem.Allocator, value: anytype) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

pub fn parse(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn fieldText(value: std.json.Value, key: []const u8) []const u8 {
    const object = switch (value) {
        .object => |map| map,
        else => return "",
    };
    const found = object.get(key) orelse return "";
    return switch (found) {
        .string => |text| text,
        else => "",
    };
}

pub fn fieldBool(value: std.json.Value, key: []const u8, fallback: bool) bool {
    const object = switch (value) {
        .object => |map| map,
        else => return fallback,
    };
    const found = object.get(key) orelse return fallback;
    return switch (found) {
        .bool => |flag| flag,
        else => fallback,
    };
}

/// Whether the document carries the key at all, which an empty string cannot tell you.
pub fn hasField(value: std.json.Value, key: []const u8) bool {
    return switch (value) {
        .object => |map| map.get(key) != null,
        else => false,
    };
}

/// An integer field as a count, with a floor of zero: a negative offset is not a window a tool can honour.
pub fn fieldUsize(value: std.json.Value, key: []const u8, fallback: usize) usize {
    const object = switch (value) {
        .object => |map| map,
        else => return fallback,
    };
    const found = object.get(key) orelse return fallback;
    return switch (found) {
        .integer => |number| if (number < 0) 0 else @intCast(number),
        else => fallback,
    };
}

test "a struct round-trips through stringify and parse" {
    const Shape = struct { name: []const u8, count: usize };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const bytes = try stringify(arena.allocator(), Shape{ .name = "run", .count = 3 });
    const back = try parse(Shape, arena.allocator(), bytes);

    try std.testing.expectEqualStrings("run", back.name);
    try std.testing.expectEqual(@as(usize, 3), back.count);
}

test "a missing or mistyped field falls back instead of failing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const document = try parse(std.json.Value, arena.allocator(), "{\"content\":\"hello\",\"run\":\"yes\"}");

    try std.testing.expectEqualStrings("hello", fieldText(document, "content"));
    try std.testing.expectEqualStrings("", fieldText(document, "absent"));
    try std.testing.expect(fieldBool(document, "run", true));
}
