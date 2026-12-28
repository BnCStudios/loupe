//! A WebSocket client, without encryption.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const frame = @import("frame.zig");

/// Largest message accepted. A screenshot arrives as one.
pub const MAX_MESSAGE_BYTES: usize = 128 * 1024 * 1024;
/// Longest answer to the handshake.
const MAX_HANDSHAKE_BYTES: usize = 16 * 1024;
const READ_BYTES: usize = 64 * 1024;

pub fn milliseconds(io: Io, count: u32) Io.Timeout {
    return .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(count), .clock = .awake }) };
}

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    stream: net.Stream,
    /// Bytes read, of which the first `consumed` are done with.
    incoming: std.ArrayList(u8) = .empty,
    consumed: usize = 0,
    assembler: frame.Assembler = .{ .max_bytes = MAX_MESSAGE_BYTES },
    is_closed: bool = false,

    /// Connects to `path` on a loopback port.
    pub fn connect(gpa: Allocator, io: Io, port: u16, path: []const u8, timeout: Io.Timeout) !Client {
        return connectTo(gpa, io, "127.0.0.1", port, path, timeout);
    }

    /// Connects to `path` on a host, given as a name or as an address.
    pub fn connectTo(gpa: Allocator, io: Io, host: []const u8, port: u16, path: []const u8, timeout: Io.Timeout) !Client {
        var self: Client = .{ .gpa = gpa, .io = io, .stream = try openStream(io, host, port, timeout) };
        errdefer self.destroy();
        try self.shakeHands(host, port, path, timeout);
        return self;
    }

    /// Says goodbye if the connection is still up, and closes it.
    pub fn deinit(self: *Client) void {
        if (!self.is_closed) self.send(.close, &.{ 0x03, 0xe8 }) catch {};
        self.destroy();
    }

    fn destroy(self: *Client) void {
        self.stream.close(self.io);
        self.incoming.deinit(self.gpa);
        self.assembler.deinit(self.gpa);
        self.* = undefined;
    }

    fn assertInvariants(self: *const Client) void {
        std.debug.assert(self.consumed <= self.incoming.items.len);
    }

    fn shakeHands(self: *Client, host: []const u8, port: u16, path: []const u8, timeout: Io.Timeout) !void {
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        const request = try std.fmt.allocPrint(self.gpa, "GET {s} HTTP/1.1\r\n" ++
            "Host: {f}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n", .{ path, Authority{ .host = host, .port = port }, &key });
        defer self.gpa.free(request);
        try self.write(request);

        const end = while (true) {
            if (std.mem.find(u8, self.incoming.items, "\r\n\r\n")) |found| break found + 4;
            if (self.incoming.items.len > MAX_HANDSHAKE_BYTES) return error.HandshakeRefused;
            try self.fill(timeout);
        };
        if (!isAccepted(self.incoming.items[0..end], &key)) return error.HandshakeRefused;
        self.consumed = end;
    }

    /// Sends one message, or one control frame.
    pub fn send(self: *Client, opcode: frame.Opcode, payload: []const u8) !void {
        if (self.is_closed) return error.ConnectionClosed;
        var mask: frame.Mask = undefined;
        self.io.random(&mask);
        const bytes = try frame.encodeMasked(self.gpa, opcode, mask, payload);
        defer self.gpa.free(bytes);
        try self.write(bytes);
    }

    fn write(self: *Client, bytes: []const u8) !void {
        var writer = self.stream.writer(self.io, &.{});
        writer.interface.writeAll(bytes) catch return writer.err orelse error.ConnectionClosed;
    }

    pub const Message = struct {
        bytes: []const u8,
        is_text: bool,
    };

    /// The next message, which is valid until the next call. Answers pings. After
    /// `error.Timeout` the connection is still good.
    pub fn receive(self: *Client, timeout: Io.Timeout) !Message {
        defer self.assertInvariants();
        while (true) {
            if (self.is_closed) return error.ConnectionClosed;
            const event = try self.nextEvent() orelse {
                try self.fill(timeout);
                continue;
            };
            switch (event) {
                .text => |bytes| return .{ .bytes = bytes, .is_text = true },
                .binary => |bytes| return .{ .bytes = bytes, .is_text = false },
                .ping => |bytes| try self.send(.pong, bytes),
                .pong => {},
                .close => |code| {
                    var payload: [2]u8 = undefined;
                    std.mem.writeInt(u16, &payload, code orelse 1000, .big);
                    self.send(.close, &payload) catch {};
                    self.is_closed = true;
                },
            }
        }
    }

    /// Takes complete frames until one gives an event, or none is left.
    fn nextEvent(self: *Client) !?frame.Event {
        while (true) {
            const rest = self.incoming.items[self.consumed..];
            const decoded = try frame.decode(rest) orelse return null;
            const header = &decoded.header;
            if (header.mask != null) return error.ProtocolViolation; // Only clients mask.
            if (header.payload_len > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
            const len: usize = @intCast(header.payload_len);
            if (rest.len - decoded.len < len) return null;
            self.consumed += decoded.len + len;
            if (try self.assembler.push(self.gpa, header.opcode, header.is_final, rest[decoded.len..][0..len])) |event| return event;
        }
    }

    /// Waits for more bytes.
    fn fill(self: *Client, timeout: Io.Timeout) !void {
        dropConsumed(&self.incoming, &self.consumed);
        try self.incoming.ensureUnusedCapacity(self.gpa, READ_BYTES);
        const count = try readSome(self.stream, self.io, self.incoming.unusedCapacitySlice(), timeout);
        if (count == 0) {
            self.is_closed = true;
            return error.ConnectionClosed;
        }
        self.incoming.items.len += count;
    }
};

/// Whether `head` switches to the WebSocket protocol for `key`.
fn isAccepted(head: []const u8, key: []const u8) bool {
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 101")) return false;
    var is_upgraded = false;
    var is_keyed = false;
    var headers: std.http.HeaderIterator = .init(head);
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) is_upgraded = std.ascii.eqlIgnoreCase(header.value, "websocket");
        if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-accept")) is_keyed = std.mem.eql(u8, header.value, &frame.acceptKey(key));
    }
    return is_upgraded and is_keyed;
}

/// Moves what is left to the start of the buffer.
pub fn dropConsumed(buffer: *std.ArrayList(u8), consumed: *usize) void {
    if (consumed.* == 0) return;
    const rest = buffer.items.len - consumed.*;
    std.mem.copyForwards(u8, buffer.items[0..rest], buffer.items[consumed.*..]);
    buffer.shrinkRetainingCapacity(rest);
    consumed.* = 0;
}

/// A host and a port as they stand in an address.
pub const Authority = struct {
    host: []const u8,
    port: u16,

    pub fn format(self: Authority, writer: *Io.Writer) Io.Writer.Error!void {
        const is_ip6 = std.mem.findScalar(u8, self.host, ':') != null;
        try writer.print("{s}{s}{s}:{d}", .{ if (is_ip6) "[" else "", self.host, if (is_ip6) "]" else "", self.port });
    }
};

/// Connects in a task, and cancels it when the time is up. The system may take
/// minutes to give up on a host that does not answer.
pub fn openStream(io: Io, host: []const u8, port: u16, timeout: Io.Timeout) !net.Stream {
    const Task = struct {
        fn run(own_io: Io, own_host: []const u8, own_port: u16, done: *Io.Event) !net.Stream {
            defer done.set(own_io);
            if (net.IpAddress.parse(own_host, own_port)) |address| return address.connect(own_io, .{ .mode = .stream }) else |_| {}
            const name: net.HostName = try .init(own_host);
            return name.connect(own_io, own_port, .{ .mode = .stream });
        }
    };
    var done: Io.Event = .unset;
    var task = try io.concurrent(Task.run, .{ io, host, port, &done });
    done.waitTimeout(io, timeout) catch |waited| {
        if (task.cancel(io)) |stream| stream.close(io) else |_| {}
        return waited;
    };
    return task.await(io);
}

/// Waits for some bytes, or for the end, which is 0.
pub fn readSome(stream: net.Stream, io: Io, buffer: []u8, timeout: Io.Timeout) !usize {
    if (builtin.os.tag == .windows) return readSomeWindows(stream, io, buffer, timeout);
    var data = [1][]u8{buffer};
    const result = operateWithin(io, .{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } }, timeout) catch |err| switch (err) {
        // Not every system can wait for a socket with a time limit.
        error.ConcurrencyUnavailable => return readInTask(stream, io, buffer, timeout),
        else => |e| return e,
    };
    return (try result.net_read).data_len;
}

/// The standard library does not wait for sockets with a time limit here. It does
/// for the request to the driver that such a read amounts to.
fn readSomeWindows(stream: net.Stream, io: Io, buffer: []u8, timeout: Io.Timeout) !usize {
    const windows = std.os.windows;
    const buffers = [1]windows.AFD.WSABUF(.@"var"){.{ .buf = buffer.ptr, .len = std.math.lossyCast(u32, buffer.len) }};
    const info: windows.AFD.RECV_INFO = .{
        .BufferArray = &buffers,
        .BufferCount = buffers.len,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{ .NORMAL = true },
    };
    const result = try operateWithin(io, .{ .device_io_control = .{
        .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = true } },
        .code = windows.IOCTL.AFD.RECEIVE,
        .in = @ptrCast(&info),
    } }, timeout);
    return switch (result.device_io_control.u.Status) {
        .SUCCESS => result.device_io_control.Information,
        .CONNECTION_RESET, .REMOTE_DISCONNECT, .LOCAL_DISCONNECT => error.ConnectionResetByPeer,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

/// As `Io.operateTimeout`, for reads. But nothing goes on in the background after a timeout,
/// and what was done just before it is not lost.
pub fn operateWithin(io: Io, operation: Io.Operation, timeout: Io.Timeout) Io.OperateTimeoutError!Io.Operation.Result {
    if (timeout == .none) return io.operate(operation);
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, operation);
    batch.awaitConcurrent(io, timeout) catch |waited| {
        if (waited == error.ConcurrencyUnavailable) return waited;
        if (builtin.os.tag == .windows) {
            // Up to Zig 0.17.1, `Batch.cancel` first waits for something to happen here,
            // which this makes sure of. It is only about requests of this thread.
            var status: std.os.windows.IO_STATUS_BLOCK = undefined;
            _ = std.os.windows.ntdll.NtCancelIoFile(switch (operation) {
                .device_io_control => |own| own.file.handle,
                .file_read_streaming => |own| own.file.handle,
                else => unreachable,
            }, &status);
        }
        batch.cancel(io);
        const done = batch.next() orelse return waited;
        if (waited == error.Canceled) io.recancel();
        return done.result;
    };
    return batch.next().?.result;
}

/// Reads in a task, and cancels it when the time is up.
fn readInTask(stream: net.Stream, io: Io, buffer: []u8, timeout: Io.Timeout) !usize {
    const Task = struct {
        fn run(own: net.Stream, own_io: Io, into: []u8, done: *Io.Event) net.Stream.Reader.Error!usize {
            defer done.set(own_io);
            var data = [1][]u8{into};
            return own.read(own_io, &data);
        }
    };
    var done: Io.Event = .unset;
    var task = try io.concurrent(Task.run, .{ stream, io, buffer, &done });
    done.waitTimeout(io, timeout) catch |waited| {
        // What the task read in the meantime must not get lost.
        const count = task.cancel(io) catch |err| return if (err == error.Canceled) waited else err;
        if (waited == error.Canceled) io.recancel();
        return count;
    };
    return task.await(io);
}

const testing = std.testing;

/// A server that takes one connection, answers the handshake, and then sends
/// `script` as it is.
const Peer = struct {
    listener: net.Server,
    script: []const u8,
    accept: enum { right, wrong } = .right,
    /// What the client sent after the handshake.
    heard: [256]u8 = undefined,

    fn port(self: *const Peer) u16 {
        return self.listener.socket.address.getPort();
    }

    fn init(script: []const u8) !Peer {
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try address.listen(testing.io, .{}), .script = script };
    }

    fn run(self: *Peer) anyerror![]const u8 {
        const io = testing.io;
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var key: [24]u8 = undefined;
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (std.mem.cutPrefix(u8, line, "Sec-WebSocket-Key: ")) |value| key = value[0..24].*;
        }
        if (self.accept == .wrong) key[0] ^= 1;
        var writer = stream.writer(io, &.{});
        try writer.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n{s}", .{ &frame.acceptKey(&key), self.script });
        const count = try reader.interface.readSliceShort(&self.heard);
        return self.heard[0..count];
    }
};

test "a client reads fragments, answers a ping and closes" {
    var peer: Peer = try .init("\x01\x03Hel" ++ "\x89\x02hi" ++ "\x80\x02lo" ++ "\x82\x01\xff" ++ "\x88\x02\x03\xe9");
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    {
        var client: Client = try .connect(testing.allocator, testing.io, peer.port(), "/x", milliseconds(testing.io, 10_000));
        defer client.deinit();
        const timeout = milliseconds(testing.io, 10_000);
        const text = try client.receive(timeout);
        try testing.expect(text.is_text);
        try testing.expectEqualStrings("Hello", text.bytes);
        try testing.expectEqualStrings("\xff", (try client.receive(timeout)).bytes);
        try testing.expectError(error.ConnectionClosed, client.receive(timeout));
        try testing.expectError(error.ConnectionClosed, client.send(.text, "late"));
    }
    var heard: []const u8 = try task.await(testing.io);
    for ([_]struct { frame.Opcode, []const u8 }{ .{ .pong, "hi" }, .{ .close, "\x03\xe9" } }) |expected| {
        const decoded = (try frame.decode(heard)).?;
        try testing.expectEqual(expected[0], decoded.header.opcode);
        var payload: [2]u8 = heard[decoded.len..][0..2].*;
        frame.applyMask(decoded.header.mask.?, &payload);
        try testing.expectEqualStrings(expected[1], &payload);
        heard = heard[decoded.len + 2 ..];
    }
    try testing.expectEqual(0, heard.len);
}

test "a server with the wrong key is refused" {
    var peer: Peer = try .init("");
    peer.accept = .wrong;
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    try testing.expectError(error.HandshakeRefused, Client.connect(testing.allocator, testing.io, peer.port(), "/", milliseconds(testing.io, 10_000)));
}

test "silence ends in a timeout, after which the client still works" {
    var peer: Peer = try .init("\x81\x05He");
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    var client: Client = try .connect(testing.allocator, testing.io, peer.port(), "/", milliseconds(testing.io, 10_000));
    defer client.deinit();
    for (0..2) |_| try testing.expectError(error.Timeout, client.receive(milliseconds(testing.io, 20)));
    try client.send(.text, "still here");
}

test "reading in a task gives the same bytes and the same timeout" {
    var peer: Peer = try .init("abc");
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    const address: net.IpAddress = .{ .ip4 = .loopback(peer.port()) };
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var writer = stream.writer(testing.io, &.{});
    try writer.interface.writeAll("GET / HTTP/1.1\r\n\r\n");
    var buffer: [512]u8 = undefined;
    var len: usize = 0;
    while (!std.mem.endsWith(u8, buffer[0..len], "\r\n\r\nabc")) {
        const count = try readInTask(stream, testing.io, buffer[len..], milliseconds(testing.io, 10_000));
        try testing.expect(count > 0);
        len += count;
    }
    try testing.expectError(error.Timeout, readInTask(stream, testing.io, &buffer, milliseconds(testing.io, 20)));
}

test "what is already there is read without waiting" {
    var peer: Peer = try .init("\x81\x02hi");
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    var client: Client = try .connectTo(testing.allocator, testing.io, "localhost", peer.port(), "/", milliseconds(testing.io, 10_000));
    defer client.deinit();
    // The handshake may have come alone.
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqualStrings("hi", (try client.receive(milliseconds(testing.io, 0))).bytes);
    try testing.expectError(error.Timeout, client.receive(milliseconds(testing.io, 0)));
}

test "an address of the sixth version stands in brackets" {
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("[::1]:80", try std.mem.print(&buffer, "{f}", .{Authority{ .host = "::1", .port = 80 }}));
    try testing.expectEqualStrings("a.b:1", try std.mem.print(&buffer, "{f}", .{Authority{ .host = "a.b", .port = 1 }}));
}
