//! Connects the server to its input and output, and closes the browser at the end.
//!
//! One task reads lines, and another one alone answers them and uses the browser. So the
//! end of the input and a signal are noticed while a script runs, and pages are looked
//! after while none does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const loupe = @import("loupe");
const turret = @import("turret");
const milliseconds = loupe.websocket.milliseconds;
const Host = @import("host.zig").Host;

const STOP_CHECK_MS: u32 = 200;
const IDLE_MS: u32 = 100;

pub const Options = struct {
    /// Set by a signal handler, and ends everything at once. `Host` has it too.
    stop: *std.atomic.Value(bool),
    /// A script that runs when the input ends may go on for this long.
    grace_ms: u32 = 10_000,
};

/// Answers until the input ends or `stop` is set. The caller closes the host after that.
/// Returns whether all answers could be written.
pub fn serve(gpa: Allocator, io: Io, server: *turret.mcp.Server, host: *Host, in: *Io.Reader, out: *Io.Writer, options: Options) !bool {
    var inbox: Inbox = .{};
    defer inbox.deinit(gpa);
    var done: Io.Event = .unset;
    var is_broken = false;
    var worker = try io.concurrent(work, .{ gpa, io, server, host, &inbox, out, &done, &is_broken });
    defer worker.cancel(io);
    var reader = io.concurrent(read, .{ gpa, io, in, &inbox }) catch |err| {
        inbox.close(io);
        return err;
    };
    defer reader.cancel(io);
    // Before both are cancelled, so that a script does not start anything new.
    defer options.stop.store(true, .release);
    var limit: ?Io.Timeout = null;
    while (!options.stop.load(.acquire)) {
        if (done.waitTimeout(io, milliseconds(io, STOP_CHECK_MS))) break else |err| if (err != error.Timeout) return err;
        if (limit == null and inbox.isClosed(io)) limit = milliseconds(io, options.grace_ms);
        if (limit) |own| if (loupe.websocket.isOver(io, own)) break;
    }
    return !is_broken;
}

fn work(gpa: Allocator, io: Io, server: *turret.mcp.Server, host: *Host, inbox: *Inbox, out: *Io.Writer, done: *Io.Event, is_broken: *bool) void {
    defer done.set(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    while (true) {
        _ = arena_state.reset(.{ .retain_with_limit = 1 << 20 });
        const line = inbox.take(io, milliseconds(io, IDLE_MS)) catch |err| switch (err) {
            error.Timeout => {
                host.pump();
                continue;
            },
            error.Closed, error.Canceled => return,
        };
        defer line.deinit(gpa);
        const answer: []const u8 = switch (line) {
            .text => |text| (server.handle(arena_state.allocator(), text) catch
                "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"the server is out of memory\"}}") orelse "",
            .oversized => "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"the line is too long\"}}",
        };
        if (answer.len == 0) continue;
        write(out, answer) catch {
            is_broken.* = true;
            return;
        };
    }
}

fn write(out: *Io.Writer, answer: []const u8) Io.Writer.Error!void {
    try out.writeAll(answer);
    try out.writeByte('\n');
    try out.flush();
}

/// Reads lines ahead, so that the end of the input is noticed early. The buffer of `in` is
/// the longest one.
fn read(gpa: Allocator, io: Io, in: *Io.Reader, inbox: *Inbox) void {
    defer inbox.close(io);
    while (true) {
        const text = in.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return,
            error.StreamTooLong => {
                inbox.put(gpa, io, .oversized) catch return;
                _ = in.discardDelimiterInclusive('\n') catch return;
                continue;
            },
        } orelse return;
        const line = std.mem.trim(u8, text, " \t\r");
        if (line.len > 0) inbox.put(gpa, io, .{ .text = gpa.dupe(u8, line) catch return }) catch return;
    }
}

const Line = union(enum) {
    text: []u8,
    oversized,

    fn size(self: Line) usize {
        return if (self == .text) self.text.len else 0;
    }

    fn deinit(self: Line, gpa: Allocator) void {
        if (self == .text) gpa.free(self.text);
    }
};

const Inbox = struct {
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    lines: std.Deque(Line) = .empty,
    bytes: usize = 0,
    is_closed: bool = false,

    const MAX_LINES: usize = 64;
    const MAX_BYTES: usize = 2 * turret.mcp.MAX_LINE;

    fn deinit(self: *Inbox, gpa: Allocator) void {
        while (self.lines.popFront()) |line| line.deinit(gpa);
        self.lines.deinit(gpa);
    }

    /// Waits for room, and takes over the line even when it fails.
    fn put(self: *Inbox, gpa: Allocator, io: Io, line: Line) !void {
        errdefer line.deinit(gpa);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (self.lines.len == MAX_LINES or self.bytes + line.size() > MAX_BYTES) try self.changed.wait(io, &self.mutex);
        try self.lines.pushBack(gpa, line);
        self.bytes += line.size();
        self.changed.broadcast(io);
    }

    /// Gives all lines before `error.Closed`.
    fn take(self: *Inbox, io: Io, timeout: Io.Timeout) error{ Timeout, Canceled, Closed }!Line {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.lines.popFront()) |line| {
                self.bytes -= line.size();
                self.changed.broadcast(io);
                return line;
            }
            if (self.is_closed) return error.Closed;
            try self.changed.waitTimeout(io, &self.mutex, timeout);
        }
    }

    fn close(self: *Inbox, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.is_closed = true;
        self.changed.broadcast(io);
    }

    fn isClosed(self: *Inbox, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.is_closed;
    }
};
