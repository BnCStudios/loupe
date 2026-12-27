//! Finds the WebSocket address of a browser that already runs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;

/// Longest answer about the browser, with its headers.
const MAX_REPLY_BYTES: usize = 64 * 1024;

pub const Endpoint = struct {
    /// Without brackets, when it is an address of the sixth version.
    host: []const u8,
    port: u16,
    /// Of the WebSocket. Null when the browser has to be asked for it.
    path: ?[]const u8,
};

/// Takes `http://host:port` and `ws://host:port/path` apart. The parts point into
/// `address`.
pub fn parse(address: []const u8) error{ InvalidEndpoint, TlsUnsupported }!Endpoint {
    for (address) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidEndpoint;
    const scheme, const rest = std.mem.cut(u8, address, "://") orelse return error.InvalidEndpoint;
    for ([_][]const u8{ "https", "wss" }) |name| if (std.ascii.eqlIgnoreCase(scheme, name)) return error.TlsUnsupported;
    const is_socket = std.ascii.eqlIgnoreCase(scheme, "ws");
    if (!is_socket and !std.ascii.eqlIgnoreCase(scheme, "http")) return error.InvalidEndpoint;

    const authority_len = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const path = rest[authority_len..];
    if (is_socket) {
        if (path.len < 2 or path[0] != '/' or std.mem.findScalar(u8, path, '#') != null) return error.InvalidEndpoint;
    } else if (path.len > 0 and !std.mem.eql(u8, path, "/")) return error.InvalidEndpoint;

    const host, const port = try splitAuthority(rest[0..authority_len]);
    return .{ .host = host, .port = port, .path = if (is_socket) path else null };
}

fn splitAuthority(authority: []const u8) error{InvalidEndpoint}!struct { []const u8, u16 } {
    var host = authority;
    var port: []const u8 = "80";
    if (std.mem.cutPrefix(u8, authority, "[")) |rest| {
        host, const after = std.mem.cutScalar(u8, rest, ']') orelse return error.InvalidEndpoint;
        if (after.len > 0) port = std.mem.cutPrefix(u8, after, ":") orelse return error.InvalidEndpoint;
        _ = Io.net.IpAddress.parseIp6(host, 0) catch return error.InvalidEndpoint;
    } else {
        if (std.mem.cutScalar(u8, authority, ':')) |parts| {
            host = parts[0];
            port = parts[1];
        }
        Io.net.HostName.validate(host) catch return error.InvalidEndpoint;
    }
    for (port) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidEndpoint;
    const number = std.fmt.parseInt(u16, port, 10) catch return error.InvalidEndpoint;
    if (number == 0) return error.InvalidEndpoint;
    return .{ host, number };
}

/// Asks the browser at `endpoint` for the path of its WebSocket. The caller frees it.
pub fn findPath(gpa: Allocator, io: Io, endpoint: Endpoint, timeout: Io.Timeout) ![]u8 {
    const stream = try websocket.openStream(io, endpoint.host, endpoint.port, timeout);
    defer stream.close(io);
    const authority: websocket.Authority = .{ .host = endpoint.host, .port = endpoint.port };
    var request_buffer: [512]u8 = undefined;
    const request = std.mem.print(&request_buffer, "GET /json/version HTTP/1.1\r\nHost: {f}\r\nConnection: close\r\n\r\n", .{authority}) catch return error.InvalidEndpoint;
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(request) catch return writer.err orelse error.ConnectionClosed;

    const buffer = try gpa.alloc(u8, MAX_REPLY_BYTES);
    defer gpa.free(buffer);
    var len: usize = 0;
    var is_over = false;
    while (true) {
        if (try readBody(buffer[0..len], is_over)) |body| return pathInVersion(gpa, body);
        if (is_over or len == buffer.len) return error.UnexpectedReply;
        const count = websocket.readSome(stream, io, buffer[len..], timeout) catch |err| switch (err) {
            error.ConnectionResetByPeer => 0,
            else => |e| return e,
        };
        is_over = count == 0;
        len += count;
    }
}

/// The body of an answer, or null when some of it is missing. Changes `reply` only
/// once all of it is there. `is_over` says that nothing comes after it.
fn readBody(reply: []u8, is_over: bool) error{ EndpointRefused, UnexpectedReply }!?[]const u8 {
    const head_len = (std.mem.find(u8, reply, "\r\n\r\n") orelse return null) + 4;
    const head = reply[0..head_len];
    if (!std.mem.startsWith(u8, head, "HTTP/1.")) return error.UnexpectedReply;
    // Chromium answers so to names of hosts that it does not trust.
    if (head.len < 12 or !std.mem.eql(u8, head[8..12], " 200")) return error.EndpointRefused;
    var body_len: ?usize = null;
    var is_chunked = false;
    var lines = std.mem.splitSequence(u8, head[0 .. head_len - 4], "\r\n");
    _ = lines.first();
    while (lines.next()) |line| {
        const name, const text = std.mem.cutScalar(u8, line, ':') orelse continue;
        const value = std.mem.trim(u8, text, " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) body_len = std.fmt.parseInt(usize, value, 10) catch return error.UnexpectedReply;
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnexpectedReply;
            is_chunked = true;
        }
    }
    const rest = reply[head_len..];
    if (is_chunked) return joinChunks(rest);
    const len = body_len orelse return if (is_over) rest else null;
    if (len > MAX_REPLY_BYTES) return error.UnexpectedReply;
    return if (rest.len >= len) rest[0..len] else null;
}

/// Moves chunks together, or gives null when some are missing.
fn joinChunks(bytes: []u8) error{UnexpectedReply}!?[]const u8 {
    for ([_]bool{ false, true }) |is_moving| {
        var at: usize = 0;
        var len: usize = 0;
        while (true) {
            const line_end = std.mem.findPos(u8, bytes, at, "\r\n") orelse return null;
            const line = bytes[at..line_end];
            const digits = std.mem.trim(u8, line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len], " \t");
            const size = std.fmt.parseInt(u32, digits, 16) catch return error.UnexpectedReply;
            at = line_end + 2;
            if (size == 0) break;
            if (bytes.len - at < @as(usize, size) + 2) return null;
            if (!std.mem.eql(u8, bytes[at + size ..][0..2], "\r\n")) return error.UnexpectedReply;
            if (is_moving) std.mem.copyForwards(u8, bytes[len..][0..size], bytes[at..][0..size]);
            len += size;
            at += size + 2;
        }
        if (is_moving) return bytes[0..len];
    }
    unreachable;
}

/// The host in the address is the one that was asked for, or whatever a proxy
/// makes of it, so that only the path is of use.
fn pathInVersion(gpa: Allocator, body: []const u8) ![]u8 {
    const Version = struct { webSocketDebuggerUrl: []const u8 };
    const parsed = std.json.parseFromSlice(Version, gpa, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.UnexpectedReply,
    };
    defer parsed.deinit();
    const url = parsed.value.webSocketDebuggerUrl;
    for (url) |byte| if (byte <= ' ' or byte >= 0x7f) return error.UnexpectedReply;
    _, const rest = std.mem.cut(u8, url, "://") orelse return error.UnexpectedReply;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return error.UnexpectedReply;
    return gpa.dupe(u8, rest[slash..]);
}

const testing = std.testing;

test "addresses are taken apart" {
    for ([_]struct { []const u8, []const u8, u16, ?[]const u8 }{
        .{ "http://127.0.0.1:9222", "127.0.0.1", 9222, null },
        .{ "HTTP://localhost:9222/", "localhost", 9222, null },
        .{ "http://browser", "browser", 80, null },
        .{ "http://[::1]:9222", "::1", 9222, null },
        .{ "ws://127.0.0.1:1/devtools/browser/a-b?x=1", "127.0.0.1", 1, "/devtools/browser/a-b?x=1" },
    }) |case| {
        const endpoint = try parse(case[0]);
        try testing.expectEqualStrings(case[1], endpoint.host);
        try testing.expectEqual(case[2], endpoint.port);
        try testing.expectEqualDeep(case[3], endpoint.path);
    }
    for ([_][]const u8{ "https://a:1", "wss://a:1/b", "WSS://a" }) |address| try testing.expectError(error.TlsUnsupported, parse(address));
    for ([_][]const u8{
        "",              "9222",              "localhost:9222", "ftp://a:1",         "http://",         "http://:9222", "http://a:",       "http://a:0",        "http://a:65536",
        "http://a:+1",   "http://a:1/json",   "http://a:1?x",   "http://u@a:1",      "http://a:1:2",    "ws://a:1",     "ws://a:1/",       "ws://a:1/b#c",      "http://a b:1",
        "http://[::1:1", "http://[::1]9222",  "http://[a]:1",   "http://a:1\r\nX: y",
    }) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try testing.expectError(error.InvalidEndpoint, parse(address));
    }
}

test "a body is read once all of it is there" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "HTTP/1.1 200 OK\r\nContent-Length:4\r\nContent-Type:application/json; charset=UTF-8\r\n\r\nbody", "body" },
        .{ "HTTP/1.1 200\r\nno colon\r\n: no name\r\ncONTENT-lENGTH: \t 4 \r\n\r\nbody", "body" },
        .{ "HTTP/1.0 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n2\r\nbo\r\n002;ext=1\r\ndy\r\n0\r\n", "body" },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 1\r\n\r\nA\r\n0123456789\r\n0\r\n\r\n", "0123456789" },
    }) |case| {
        var buffer: [256]u8 = undefined;
        for (0..case[0].len) |len| {
            @memcpy(buffer[0..len], case[0][0..len]);
            const early = try readBody(buffer[0..len], false) orelse continue;
            // The trailer after the last chunk does not matter.
            try testing.expectEqualStrings(case[1], early);
            try testing.expect(case[0].len - len <= "\r\n".len);
        }
        @memcpy(buffer[0..case[0].len], case[0]);
        try testing.expectEqualStrings(case[1], (try readBody(buffer[0..case[0].len], false)).?);
    }
    var endless = "HTTP/1.1 200 OK\r\n\r\nbody".*;
    try testing.expectEqual(null, try readBody(&endless, false));
    try testing.expectEqualStrings("body", (try readBody(&endless, true)).?);
    for ([_]struct { []const u8, anyerror }{
        .{ "HTTP/1.1 500 Internal Server Error\r\n\r\n", error.EndpointRefused },
        .{ "SSH-2.0\r\n\r\n", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: many\r\n\r\n", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\n\r\n", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nx\r\n", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nabc\r\n", error.UnexpectedReply },
    }) |case| {
        var buffer: [256]u8 = undefined;
        @memcpy(buffer[0..case[0].len], case[0]);
        try testing.expectError(case[1], readBody(buffer[0..case[0].len], true));
    }
}

test "the browser is asked for its path" {
    const Host = struct {
        heard: [256]u8 = undefined,

        fn run(self: *@This(), listener: *Io.net.Server, reply: []const u8) anyerror![]const u8 {
            const stream = try listener.accept(testing.io);
            defer stream.close(testing.io);
            var len: usize = 0;
            while (std.mem.find(u8, self.heard[0..len], "\r\n\r\n") == null) len += try websocket.readSome(stream, testing.io, self.heard[len..], milliseconds(testing.io, 10_000));
            var writer = stream.writer(testing.io, &.{});
            try writer.interface.writeAll(reply);
            return self.heard[0..len];
        }
    };
    for ([_]struct { []const u8, anyerror![]const u8 }{
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 62\r\n\r\n{\"Browser\":\"x\",\"webSocketDebuggerUrl\":\"ws://a:1/devtools/b/c\"}", "/devtools/b/c" },
        .{ "HTTP/1.1 200 OK\r\n\r\n{\"webSocketDebuggerUrl\":\"wss://proxy/x?y\"}", "/x?y" },
        .{ "HTTP/1.1 200 OK\r\n\r\n{\"Browser\":\"x\"}", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\n\r\n{\"webSocketDebuggerUrl\":\"ws://a/x\\r\\nEvil: 1\"}", error.UnexpectedReply },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n{", error.UnexpectedReply },
        .{ "HTTP/1.1 404 Not Found\r\n\r\n", error.EndpointRefused },
        .{ "", error.UnexpectedReply },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(testing.io, .{});
        defer listener.deinit(testing.io);
        const port = listener.socket.address.getPort();
        var host: Host = .{};
        var task = try testing.io.concurrent(Host.run, .{ &host, &listener, case[0] });
        defer _ = task.cancel(testing.io) catch {};
        const result = findPath(testing.allocator, testing.io, .{ .host = "127.0.0.1", .port = port, .path = null }, milliseconds(testing.io, 10_000));
        if (case[1]) |expected| {
            const path = try result;
            defer testing.allocator.free(path);
            try testing.expectEqualStrings(expected, path);
        } else |err| try testing.expectError(err, result);
        var buffer: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&buffer, "GET /json/version HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{port}), try task.await(testing.io));
    }
}

test "a server that says nothing ends in a timeout" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const endpoint: Endpoint = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort(), .path = null };
    try testing.expectError(error.Timeout, findPath(testing.allocator, testing.io, endpoint, milliseconds(testing.io, 50)));
}
