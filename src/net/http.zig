//! HTTP mínimo sobre std.http.Client (una petición, respuesta completa en memoria).
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn ok(r: Response) bool {
        return r.status >= 200 and r.status < 300;
    }
};

pub const Header = std.http.Header;

pub fn request(a: Allocator, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8) !Response {
    var client: std.http.Client = .{ .allocator = a };
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .extra_headers = headers,
        .response_writer = &out.writer,
        .keep_alive = false,
    });
    return .{ .status = @intFromEnum(result.status), .body = try out.toOwnedSlice() };
}

pub fn post(a: Allocator, url: []const u8, headers: []const Header, body: []const u8) !Response {
    return request(a, .POST, url, headers, body);
}

pub fn get(a: Allocator, url: []const u8, headers: []const Header) !Response {
    return request(a, .GET, url, headers, null);
}

/// Cuerpo multipart/form-data. Devuelve (cuerpo, content-type).
pub const Multipart = struct {
    a: Allocator,
    boundary: []const u8 = "----SumakiBoundary7MA4YWxkTrZu0gW",
    buf: std.ArrayList(u8) = .empty,

    pub fn field(m: *Multipart, name: []const u8, value: []const u8) !void {
        try m.buf.print(m.a, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ m.boundary, name, value });
    }

    pub fn file(m: *Multipart, name: []const u8, filename: []const u8, mime: []const u8, data: []const u8) !void {
        try m.buf.print(m.a, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ m.boundary, name, filename, mime });
        try m.buf.appendSlice(m.a, data);
        try m.buf.appendSlice(m.a, "\r\n");
    }

    pub fn finish(m: *Multipart) ![]u8 {
        try m.buf.print(m.a, "--{s}--\r\n", .{m.boundary});
        return m.buf.toOwnedSlice(m.a);
    }

    pub fn contentType(m: *Multipart) ![]u8 {
        return std.fmt.allocPrint(m.a, "multipart/form-data; boundary={s}", .{m.boundary});
    }
};
