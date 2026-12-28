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

    /// Sends one message, which must not have a zero byte in it. JSON never has.
    pub fn send(self: *Client, message: []const u8) !void {
        if (self.is_closed) return error.ConnectionClosed;
        std.debug.assert(std.mem.findScalar(u8, message, 0) == null);
        var writer = self.to.writerStreaming(self.io, &.{});
        for ([_][]const u8{ message, "\x00" }) |bytes| writer.interface.writeAll(bytes) catch return writer.err orelse error.ConnectionClosed;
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
        const windows = std.os.windows;
        var token: [16]u8 = undefined;
        io.random(&token);
        var name_buffer: [64]u8 = undefined;
        const name = std.mem.print(&name_buffer, "\\\\.\\pipe\\loupe-{x}", .{&token}) catch unreachable;
        var wide: [64]u16 = undefined;
        wide[std.unicode.wtf8ToWtf16Le(&wide, name) catch unreachable] = 0;
        const path: [*:0]const u16 = @ptrCast(&wide);

        // Only a named pipe can be read with a time limit.
        const from = kernel32.CreateNamedPipeW(path, PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_REJECT_REMOTE_CLIENTS, 1, READ_BYTES, READ_BYTES, 0, null);
        if (from == windows.INVALID_HANDLE_VALUE) return error.PipeUnsupported;
        errdefer windows.CloseHandle(from);
        const their_to = kernel32.CreateFileW(path, GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
        if (their_to == windows.INVALID_HANDLE_VALUE) return error.PipeUnsupported;
        errdefer windows.CloseHandle(their_to);
        var their_from: windows.HANDLE = undefined;
        var to: windows.HANDLE = undefined;
        if (kernel32.CreatePipe(&their_from, &to, null, READ_BYTES) == .FALSE) return error.PipeUnsupported;
        return .{
            .from = .{ .handle = from, .flags = .{ .nonblocking = true } },
            .to = .{ .handle = to, .flags = .{ .nonblocking = false } },
            .theirs = .{
                .{ .handle = their_from, .flags = .{ .nonblocking = false } },
                .{ .handle = their_to, .flags = .{ .nonblocking = false } },
            },
        };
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
const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;
const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x8_0000;
const PIPE_REJECT_REMOTE_CLIENTS: u32 = 8;
const GENERIC_WRITE: u32 = 0x4000_0000;
const OPEN_EXISTING: u32 = 3;

const kernel32 = struct {
    const windows = std.os.windows;
    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_bytes: u32, in_bytes: u32, default_timeout: u32, security: ?*windows.SECURITY_ATTRIBUTES) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*windows.SECURITY_ATTRIBUTES, creation: u32, flags: u32, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn CreatePipe(read: *windows.HANDLE, write: *windows.HANDLE, security: ?*windows.SECURITY_ATTRIBUTES, bytes: u32) callconv(.winapi) windows.BOOL;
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
    try testing.expectError(error.ConnectionClosed, loop.client.send("late"));
}

test "a message larger than the pipe goes through" {
    var loop: Loop = try .init();
    defer loop.client.deinit();
    defer loop.peer.deinit();
    const text = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(text);
    for (text, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    var task = try testing.io.concurrent(Client.send, .{ &loop.peer, text });
    defer _ = task.cancel(testing.io) catch {};
    try testing.expectEqualStrings(text, try loop.client.receive(milliseconds(testing.io, 10_000)));
    try task.await(testing.io);
}
