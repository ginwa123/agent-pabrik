const std = @import("std");
const kserver = @import("kabelweb").server;
const json_mod = @import("../json.zig");

pub const Body = struct {
    type: []const u8 = "about:blank",
    title: []const u8,
    status: u16,
    detail: []const u8 = "",
};

pub fn respond(allocator: std.mem.Allocator, status: u16, title: []const u8, detail: []const u8) kserver.HttpResponse {
    const body = json_mod.stringify(allocator, Body{ .title = title, .status = status, .detail = detail }) catch "{}";
    return kserver.HttpResponse.init(status, reason(status), allocator)
        .withBody(body)
        .setContentType("application/problem+json");
}

pub fn json(allocator: std.mem.Allocator, body: []const u8) kserver.HttpResponse {
    return kserver.HttpResponse.init(200, "OK", allocator).withJson(body);
}

pub fn created(allocator: std.mem.Allocator, body: []const u8) kserver.HttpResponse {
    return kserver.HttpResponse.init(201, "Created", allocator).withJson(body);
}

pub fn accepted(allocator: std.mem.Allocator, body: []const u8) kserver.HttpResponse {
    return kserver.HttpResponse.init(202, "Accepted", allocator).withJson(body);
}

pub fn noContent(allocator: std.mem.Allocator) kserver.HttpResponse {
    return kserver.HttpResponse.init(204, "No Content", allocator);
}

fn reason(status: u16) []const u8 {
    return switch (status) {
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Content Too Large",
        415 => "Unsupported Media Type",
        422 => "Unprocessable Content",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        else => "Error",
    };
}

test "a problem response says what went wrong in a body a client can parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = respond(arena.allocator(), 404, "Not Found", "there is no such session");

    const parsed = try json_mod.parse(Body, arena.allocator(), response.body);
    try std.testing.expectEqual(@as(u16, 404), response.status_code);
    try std.testing.expectEqualStrings("about:blank", parsed.type);
    try std.testing.expectEqualStrings("there is no such session", parsed.detail);
    try std.testing.expectEqual(@as(u16, 404), parsed.status);
}

test "a successful response is JSON with a 200" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = json(arena.allocator(), "{\"ok\":true}");

    try std.testing.expectEqual(@as(u16, 200), response.status_code);
    try std.testing.expectEqualStrings("{\"ok\":true}", response.body);
}
