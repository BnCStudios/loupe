//! Protocol messages over a pair of pipes, for `--remote-debugging-pipe`.
//!
//! Each message is JSON with a zero byte after it. The browser reads from file
//! descriptor 3 and writes to 4. On Windows it is told the handles instead.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;

pub const MAX_MESSAGE_BYTES = websocket.MAX_MESSAGE_BYTES;
const READ_BYTES: usize = 64 * 1024;
/// What a pipe has room for when the system says that it has any, `PIPE_BUF`. Windows
/// goes on with a write of any size while we wait.
const LEAST_ROOM: usize = switch (builtin.os.tag) {
    .windows => std.math.maxInt(u32),
    .linux => 4096,
    else => 512,
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    /// What the browser writes to.
    from: Io.File,
    /// What the browser reads from.
    to: Io.File,
    /// Bytes read, of which the first `consumed` are done with.
    incoming: std.ArrayList(u8) = .empty,
    consumed: usize = 0,
    /// Bytes after `consumed` that have no end of a message.
    searched: usize = 0,
    is_closed: bool = false,

    /// Takes over both files.
    pub fn init(gpa: Allocator, io: Io, from: Io.File, to: Io.File) Client {
        return .{ .gpa = gpa, .io = io, .from = from, .to = to };
    }

    pub fn deinit(self: *Client) void {
        self.to.close(self.io);
        self.from.close(self.io);
        self.incoming.deinit(self.gpa);
        self.* = undefined;
    }

    fn assertInvariants(self: *const Client) void {
        std.debug.assert(self.consumed + self.searched <= self.incoming.items.len);
    }

    /// Sends one message, which must not have a zero byte in it. JSON never has. When
    /// the time is up in the middle of it, there is a little more for the rest, and then
    /// the connection is closed, because the next message would be taken for the rest of
    /// this one. When nothing was sent by then, the connection is still good.
    pub fn send(self: *Client, message: []const u8, timeout: Io.Timeout) !void {
        if (self.is_closed) return error.ConnectionClosed;
        std.debug.assert(std.mem.findScalar(u8, message, 0) == null);
        var deadline = timeout.toDeadline(self.io);
        if (!websocket.isWholeAfter(error.Timeout)) deadline = websocket.withRest(self.io, deadline);
        var sent: usize = 0;
        while (sent <= message.len) {
            // A browser that takes a little at a time always has room.
            const is_late = sent > 0 and websocket.isOver(self.io, deadline);
            const count = (if (is_late) error.Timeout else self.writeSome(message[sent..], deadline)) catch |err| {
                if (sent > 0 or !websocket.isWholeAfter(err)) self.is_closed = true;
                return err;
            };
            if (sent == 0) deadline = websocket.withRest(self.io, deadline);
            sent += count;
        }
    }

    /// Writes some of `rest` and of the zero byte after it, and waits for room.
    fn writeSome(self: *Client, rest: []const u8, timeout: Io.Timeout) !usize {
        const part = rest[0..@min(rest.len, LEAST_ROOM)];
        const has_end = part.len == rest.len and part.len < LEAST_ROOM;
        const data = [_][]const u8{ part, if (has_end) "\x00" else "" };
        const result = try websocket.operateWithin(self.io, .{ .file_write_streaming = .{ .file = self.to, .data = &data } }, timeout);
        return result.file_write_streaming;
    }

    /// The next message, which is valid until the next call. After `error.Timeout`
    /// the connection is still good.
    pub fn receive(self: *Client, timeout: Io.Timeout) ![]const u8 {
        defer self.assertInvariants();
        while (true) {
            const rest = self.incoming.items[self.consumed..];
            if (std.mem.findScalarPos(u8, rest, self.searched, 0)) |end| {
                self.consumed += end + 1;
                self.searched = 0;
                if (end > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
                return rest[0..end];
            }
            self.searched = rest.len;
            if (rest.len > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
            if (self.is_closed) return error.ConnectionClosed;
            try self.fill(timeout);
        }
    }

    /// Waits for more bytes.
    fn fill(self: *Client, timeout: Io.Timeout) !void {
        websocket.dropConsumed(&self.incoming, &self.consumed);
        try self.incoming.ensureUnusedCapacity(self.gpa, READ_BYTES);
        const data = [1][]u8{self.incoming.unusedCapacitySlice()};
        const result = try websocket.operateWithin(self.io, .{ .file_read_streaming = .{ .file = self.from, .data = &data } }, timeout);
        self.incoming.items.len += result.file_read_streaming catch |err| switch (err) {
            error.EndOfStream => {
                self.is_closed = true;
                return error.ConnectionClosed;
            },
            else => |e| return e,
        };
    }
};

/// Comes before the command that starts a browser elsewhere. A process is only
/// given its standard input and output, so that a shell moves these to where the
/// browser wants them. The browser then takes the place of the shell.
pub const shell_args = [_][]const u8{ "/bin/sh", "-c", "exec 3<&0 4>&1 </dev/null >/dev/null; exec \"$@\"", "sh" };

/// Pipes to give to a browser on Windows, made before it starts because the
/// command line names them.
pub const Pair = struct {
    from: Io.File,
    to: Io.File,
    /// The ends for the browser to read from and to write to.
    theirs: [2]Io.File,

    pub fn init(io: Io) !Pair {
        if (builtin.os.tag != .windows) return error.PipeUnsupported;
        const from, const their_to = try connect(io, PIPE_ACCESS_INBOUND, GENERIC_WRITE);
        errdefer for ([_]Io.File{ from, their_to }) |file| file.close(io);
        const to, const their_from = try connect(io, PIPE_ACCESS_OUTBOUND, GENERIC_READ);
        return .{ .from = from, .to = to, .theirs = .{ their_from, their_to } };
    }

    /// Our end of a pipe and that of the browser. Only a named pipe can be read and
    /// written with a time limit.
    fn connect(io: Io, ours: u32, their_access: u32) !struct { Io.File, Io.File } {
        const windows = std.os.windows;
        var token: [16]u8 = undefined;
        io.random(&token);
        var name_buffer: [64]u8 = undefined;
        const name = std.mem.print(&name_buffer, "\\\\.\\pipe\\loupe-{x}", .{&token}) catch unreachable;
        var wide: [64]u16 = undefined;
        wide[std.unicode.wtf8ToWtf16Le(&wide, name) catch unreachable] = 0;
        const path: [*:0]const u16 = @ptrCast(&wide);
        const own = kernel32.CreateNamedPipeW(path, ours | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_REJECT_REMOTE_CLIENTS, 1, READ_BYTES, READ_BYTES, 0, null);
        if (own == windows.INVALID_HANDLE_VALUE) return error.PipeUnsupported;
        errdefer windows.CloseHandle(own);
        const theirs = kernel32.CreateFileW(path, their_access, 0, null, OPEN_EXISTING, 0, null);
        if (theirs == windows.INVALID_HANDLE_VALUE) return error.PipeUnsupported;
        return .{ .{ .handle = own, .flags = .{ .nonblocking = true } }, .{ .handle = theirs, .flags = .{ .nonblocking = false } } };
    }

    /// Once the browser has them. Its end is only seen when nobody else has them.
    pub fn closeTheirs(self: *const Pair, io: Io) void {
        for (self.theirs) |file| file.close(io);
    }

    pub fn closeOurs(self: *const Pair, io: Io) void {
        self.from.close(io);
        self.to.close(io);
    }

    /// The argument that names the handles. The caller frees it.
    pub fn argument(self: *const Pair, gpa: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(gpa, "--remote-debugging-io-pipes={d},{d}", .{ number(self.theirs[0]), number(self.theirs[1]) });
    }

    fn number(file: Io.File) usize {
        return if (builtin.os.tag == .windows) @intFromPtr(file.handle) else unreachable;
    }
};

const PIPE_ACCESS_INBOUND: u32 = 1;
const PIPE_ACCESS_OUTBOUND: u32 = 2;
const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;
const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x8_0000;
const PIPE_REJECT_REMOTE_CLIENTS: u32 = 8;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const OPEN_EXISTING: u32 = 3;

const kernel32 = struct {
    const windows = std.os.windows;
    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_bytes: u32, in_bytes: u32, default_timeout: u32, security: ?*windows.SECURITY_ATTRIBUTES) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*windows.SECURITY_ATTRIBUTES, creation: u32, flags: u32, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
};

const testing = std.testing;

/// Both ends of two pipes in one process, for tests here and in `connection.zig`.
pub const Loop = struct {
    client: Client,
    /// Reads what the client sends, and writes what it receives.
    peer: Client,

    pub fn init() !Loop {
        const gpa = testing.allocator;
        const io = testing.io;
        if (builtin.os.tag == .windows) {
            const pair: Pair = try .init(io);
            return .{ .client = .init(gpa, io, pair.from, pair.to), .peer = .init(gpa, io, pair.theirs[0], pair.theirs[1]) };
        }
        const there = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const back = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{ .client = .init(gpa, io, plain(back[0]), plain(there[1])), .peer = .init(gpa, io, plain(there[0]), plain(back[1])) };
    }

    fn plain(handle: Io.File.Handle) Io.File {
        return .{ .handle = handle, .flags = .{ .nonblocking = false } };
    }

    /// The next message that the client sent. In a task, because its end of the pipe
    /// has no time limit on Windows.
    pub fn hear(self: *Loop) ![]const u8 {
        const Task = struct {
            fn run(peer: *Client, done: *Io.Event) ![]const u8 {
                defer done.set(testing.io);
                return peer.receive(.none);
            }
        };
        var done: Io.Event = .unset;
        var task = try testing.io.concurrent(Task.run, .{ &self.peer, &done });
        done.waitTimeout(testing.io, milliseconds(testing.io, 10_000)) catch |waited| {
            _ = task.cancel(testing.io) catch {};
            return waited;
        };
        return task.await(testing.io);
    }

    /// Writes bytes as they are to the client.
    pub fn write(self: *Loop, bytes: []const u8) !void {
        var writer = self.peer.to.writerStreaming(testing.io, &.{});
        try writer.interface.writeAll(bytes);
    }
};

test "messages arrive whole, however they are cut" {
    var loop: Loop = try .init();
    defer loop.client.deinit();
    {
        defer loop.peer.deinit();
        const now = milliseconds(testing.io, 0);
        const soon = milliseconds(testing.io, 10_000);
        try loop.write("{\"a\":1}\x00{\"b\":2}\x00{\"c\"");
        try testing.expectEqualStrings("{\"a\":1}", try loop.client.receive(soon));
        try testing.expectEqualStrings("{\"b\":2}", try loop.client.receive(now));
        try testing.expectError(error.Timeout, loop.client.receive(now));
        try testing.expectError(error.Timeout, loop.client.receive(milliseconds(testing.io, 20)));
        try loop.write(":3");
        try testing.expectError(error.Timeout, loop.client.receive(milliseconds(testing.io, 20)));
        try loop.write("}\x00\x00last\x00cut");
        try testing.expectEqualStrings("{\"c\":3}", try loop.client.receive(soon));
        try testing.expectEqualStrings("", try loop.client.receive(now));
    }
    // What came before the end is still there.
    try testing.expectEqualStrings("last", try loop.client.receive(milliseconds(testing.io, 10_000)));
    for (0..2) |_| try testing.expectError(error.ConnectionClosed, loop.client.receive(milliseconds(testing.io, 10_000)));
    try testing.expectError(error.ConnectionClosed, loop.client.send("late", milliseconds(testing.io, 10_000)));
}

test "a message larger than the pipe goes through" {
    var loop: Loop = try .init();
    defer loop.client.deinit();
    defer loop.peer.deinit();
    const text = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(text);
    for (text, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    var task = try testing.io.concurrent(Client.send, .{ &loop.peer, text, .none });
    defer _ = task.cancel(testing.io) catch {};
    try testing.expectEqualStrings(text, try loop.client.receive(milliseconds(testing.io, 10_000)));
    try task.await(testing.io);

    // The other way, where the time has a limit, and with sizes around that of one write.
    for ([_]usize{ 0, 511, 512, 513, 4095, 4096, 4097, text.len }) |len| {
        errdefer std.debug.print("{d} bytes\n", .{len});
        var own = try testing.io.concurrent(Client.send, .{ &loop.client, text[0..len], milliseconds(testing.io, 10_000) });
        defer _ = own.cancel(testing.io) catch {};
        try testing.expectEqualStrings(text[0..len], try loop.hear());
        try own.await(testing.io);
    }
}

test "a browser that does not read ends a write in time, and nothing follows half a message" {
    var loop: Loop = try .init();
    defer loop.client.deinit();
    defer loop.peer.deinit();
    const text = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.Timeout, loop.client.send(text, milliseconds(testing.io, 100)));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 5_000);
    try testing.expectError(error.ConnectionClosed, loop.client.send("late", milliseconds(testing.io, 100)));
}

test "a message with hardly any time still arrives whole" {
    var loop: Loop = try .init();
    defer loop.client.deinit();
    defer loop.peer.deinit();
    const text: [100 * 1024]u8 = @splat('x');
    var task = try testing.io.concurrent(Client.send, .{ &loop.client, &text, milliseconds(testing.io, 0) });
    defer _ = task.cancel(testing.io) catch {};
    try testing.expectEqualStrings(&text, try loop.hear());
    try task.await(testing.io);
}

test "a full pipe leaves the connection as it is when nothing was sent" {
    // Here nobody says how much was sent, and so the connection is closed.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var loop: Loop = try .init();
    defer loop.client.deinit();
    defer loop.peer.deinit();
    const text: [LEAST_ROOM - 1]u8 = @splat('x');
    var count: usize = 0;
    while (loop.client.send(&text, milliseconds(testing.io, 50))) count += 1 else |err| try testing.expectEqual(error.Timeout, err);
    try testing.expect(!loop.client.is_closed);
    for (0..count) |_| try testing.expectEqualStrings(&text, try loop.hear());
    try loop.client.send("more", milliseconds(testing.io, 10_000));
    try testing.expectEqualStrings("more", try loop.hear());
}
