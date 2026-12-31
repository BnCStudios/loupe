//! Serves the library to programs in other languages, as JSON-RPC on stdin and stdout.
//!
//! One line is one message. One task reads the lines, and
//! another one alone uses the browsers and answers in order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const Value = std.json.Value;
const browsers = @import("browser.zig");
const connection = @import("connection.zig");
const expect = @import("expect.zig");
const failures = @import("failure.zig");
const locators = @import("locator.zig");
const network = @import("network.zig");
const pages = @import("page.zig");
const params_module = @import("params.zig");
const pipe = @import("pipe.zig");
const probe = @import("probe.zig");
const storage = @import("storage.zig");
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;
const isOver = websocket.isOver;
const Browser = browsers.Browser;
const Decoder = params_module.Decoder;
const Header = std.http.Header;
const Page = pages.Page;
const Raw = connection.Raw;

/// Raised by a change that breaks clients.
pub const PROTOCOL_VERSION: u32 = 1;
/// Longest line that is read. The body of a routed response fits in one.
pub const MAX_LINE_BYTES: usize = 64 * 1024 * 1024;
/// Most lines read ahead. A client that sends more waits in its write.
pub const MAX_QUEUED: usize = 256;
/// Most bytes in those lines, unless it is a single one.
pub const MAX_QUEUED_BYTES: usize = 64 * 1024 * 1024;
/// Most handles of one kind at the same time.
pub const MAX_HANDLES: usize = 1024;
/// Most lines, and bytes in them, that are set aside while a route waits for its decision.
pub const MAX_DEFERRED: usize = 256;

/// The one code of an error that is not about the message itself.
pub const APPLICATION_ERROR: i32 = -32000;

const PUMP_MS: u32 = 10;
const MIN_IDLE_MS: u32 = 2;
const MAX_IDLE_MS: u32 = 50;
/// Most messages handled for one page before the next one has its turn.
const MAX_BURST: usize = 64;
/// How long a page is left alone after it failed once. It is twice as long each time
/// that it fails again, but not longer than `MAX_PAUSE_MS`.
const MIN_PAUSE_MS: u32 = 10;
const MAX_PAUSE_MS: u32 = 1_000;
const STOP_CHECK_MS: u32 = 200;

pub const Options = struct {
    max_line_bytes: usize = MAX_LINE_BYTES,
    max_deferred: usize = MAX_DEFERRED,
    /// What was sent before the end of the input is still done, but not for longer.
    grace_ms: u32 = 10_000,
    /// Set by a signal handler, and ends everything at once.
    stop: ?*const std.atomic.Value(bool) = null,
};

/// Answers until the input ends or the client sends `shutdown`. All browsers are
/// closed when it returns.
pub fn serve(gpa: Allocator, io: Io, environ_map: *const Environ.Map, in: *Io.Reader, out: *Io.Writer, options: Options) !void {
    var inbox: Inbox = .{};
    defer inbox.deinit(gpa);
    var ended: Io.Event = .unset;
    var done: Io.Event = .unset;
    var is_stopping: std.atomic.Value(bool) = .init(false);
    var daemon: Daemon = .{ .gpa = gpa, .io = io, .environ_map = environ_map, .inbox = &inbox, .out = out, .options = options, .is_stopping = &is_stopping };

    var worker = try io.concurrent(work, .{ &daemon, &ended, &done });
    defer worker.cancel(io);
    var reader = io.concurrent(read, .{ gpa, io, in, &inbox, options.max_line_bytes, &ended }) catch |err| {
        is_stopping.store(true, .release);
        inbox.close(io);
        return err;
    };
    defer reader.cancel(io);
    while (true) {
        const is_told = if (options.stop) |stop| stop.load(.acquire) else false;
        if (is_told) break;
        ended.waitTimeout(io, if (options.stop == null) .none else milliseconds(io, STOP_CHECK_MS)) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => |e| return e,
        };
        try waitForEnd(io, &done, options);
        break;
    }
    is_stopping.store(true, .release);
}

fn waitForEnd(io: Io, done: *Io.Event, options: Options) Io.Cancelable!void {
    const limit = milliseconds(io, options.grace_ms);
    while (limit.toDurationFromNow(io).?.raw.nanoseconds > 0) {
        if (options.stop) |stop| if (stop.load(.acquire)) return;
        const step = milliseconds(io, STOP_CHECK_MS);
        const until = if (step.deadline.raw.nanoseconds < limit.deadline.raw.nanoseconds) step else limit;
        return done.waitTimeout(io, until) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => |e| return e,
        };
    }
}

fn work(daemon: *Daemon, ended: *Io.Event, done: *Io.Event) void {
    defer ended.set(daemon.io);
    defer done.set(daemon.io);
    defer daemon.deinit();
    daemon.run() catch |err| if (err != error.Canceled) std.log.err("the daemon stopped: {t}", .{err});
}

/// Puts lines into the inbox until the input ends.
fn read(gpa: Allocator, io: Io, in: *Io.Reader, inbox: *Inbox, max_line_bytes: usize, ended: *Io.Event) void {
    defer ended.set(io);
    defer inbox.close(io);
    var framer: Framer = .{ .max_bytes = max_line_bytes };
    defer framer.deinit(gpa);
    while (true) {
        const bytes = in.peekGreedy(1) catch break;
        var rest: []const u8 = bytes;
        while (framer.next(gpa, &rest) catch return) |item| inbox.put(gpa, io, item) catch return;
        in.toss(bytes.len);
    }
    if (framer.end()) |item| inbox.put(gpa, io, item) catch {};
}

const Item = union(enum) {
    /// Without its newline. The receiver frees it.
    line: []u8,
    /// Longer than allowed, and skipped.
    oversized,
    /// The input ended before its newline.
    cut_off,

    fn size(self: Item) usize {
        return if (self == .line) self.line.len else 0;
    }

    fn deinit(self: Item, gpa: Allocator) void {
        if (self == .line) gpa.free(self.line);
    }
};

/// Cuts a stream into lines.
const Framer = struct {
    max_bytes: usize,
    line: std.ArrayList(u8) = .empty,
    /// Until the newline after a line that is too long.
    is_skipping: bool = false,

    fn deinit(self: *Framer, gpa: Allocator) void {
        self.line.deinit(gpa);
    }

    /// The next line that ends in `rest`, which moves behind it. Null once `rest`
    /// is used up. Blank lines are left out.
    fn next(self: *Framer, gpa: Allocator, rest: *[]const u8) Allocator.Error!?Item {
        while (rest.len > 0) {
            const end_at = std.mem.findScalar(u8, rest.*, '\n');
            const part = rest.*[0 .. end_at orelse rest.len];
            rest.* = rest.*[if (end_at) |at| at + 1 else rest.len..];
            if (!self.is_skipping) {
                if (self.line.items.len + part.len > self.max_bytes) {
                    self.is_skipping = true;
                    self.line.clearAndFree(gpa);
                } else try self.line.appendSlice(gpa, part);
            }
            if (end_at == null) return null;
            if (self.is_skipping) {
                self.is_skipping = false;
                return .oversized;
            }
            if (std.mem.trim(u8, self.line.items, " \t\r").len > 0) return .{ .line = try self.line.toOwnedSlice(gpa) };
            self.line.clearRetainingCapacity();
        }
        return null;
    }

    /// What is left when the input is over.
    fn end(self: *Framer) ?Item {
        return if (self.is_skipping or std.mem.trim(u8, self.line.items, " \t\r").len > 0) .cut_off else null;
    }
};

/// Hands lines from the task that reads to the task that works.
const Inbox = struct {
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    items: std.Deque(Item) = .empty,
    bytes: usize = 0,
    is_closed: bool = false,

    fn deinit(self: *Inbox, gpa: Allocator) void {
        while (self.items.popFront()) |item| item.deinit(gpa);
        self.items.deinit(gpa);
    }

    /// Waits for room, and takes over the item even when it fails.
    fn put(self: *Inbox, gpa: Allocator, io: Io, item: Item) !void {
        errdefer item.deinit(gpa);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (self.items.len == MAX_QUEUED or (self.items.len > 0 and self.bytes + item.size() > MAX_QUEUED_BYTES)) try self.changed.wait(io, &self.mutex);
        try self.items.pushBack(gpa, item);
        self.bytes += item.size();
        self.changed.broadcast(io);
    }

    fn close(self: *Inbox, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.is_closed = true;
        self.changed.broadcast(io);
    }

    /// The oldest item. Gives all of them before `error.Closed`.
    fn take(self: *Inbox, io: Io, timeout: Io.Timeout) error{ Timeout, Canceled, Closed }!Item {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.items.popFront()) |item| {
                self.bytes -= item.size();
                self.changed.broadcast(io);
                return item;
            }
            if (self.is_closed) return error.Closed;
            try self.changed.waitTimeout(io, &self.mutex, timeout);
        }
    }
};

const BrowserEntry = struct {
    number: u32 = 0,
    browser: Browser,
};

const ContextEntry = struct {
    number: u32 = 0,
    context: browsers.Context,
    owner: *BrowserEntry,
};

const PageEntry = struct {
    number: u32 = 0,
    page: Page,
    owner: *ContextEntry,
    router: ?*network.Router = null,
    routes: std.ArrayList(*Route) = .empty,
    /// Until when nobody looks after it, and for how long that was, because it failed.
    paused_until: ?Io.Timeout = null,
    pause_ms: u32 = 0,
    /// Crashed or closed, or its browser has gone. That does not change any more.
    is_gone: bool = false,
    /// Lost between two requests, and told to the next one for this page.
    unheard: ?Unheard = null,
    /// The client is not asked about its requests any more.
    is_closing: bool = false,

    const Unheard = struct {
        err: error{ EventsLost, RouteFailed },
        /// What the page said about it.
        problem: []u8,
    };

    /// Keeps the first one that nobody was told about.
    fn keepUnheard(self: *PageEntry, err: @FieldType(Unheard, "err")) void {
        if (self.unheard != null) return;
        const gpa = self.page.gpa;
        // Without memory for the words, the error alone is better than nothing.
        self.unheard = .{ .err = err, .problem = gpa.dupe(u8, self.page.problem()) catch &.{} };
    }

    fn forgetUnheard(self: *PageEntry) void {
        if (self.unheard) |own| self.page.gpa.free(own.problem);
        self.unheard = null;
    }

    fn pause(self: *PageEntry, io: Io) void {
        self.pause_ms = std.math.clamp(self.pause_ms * 2, MIN_PAUSE_MS, MAX_PAUSE_MS);
        self.paused_until = milliseconds(io, self.pause_ms);
    }

    fn unpause(self: *PageEntry) void {
        self.pause_ms = 0;
        self.paused_until = null;
    }
};

/// A route that asks the client.
const Route = struct {
    daemon: *Daemon,
    page: *const PageEntry,
    pattern: []u8,
    timeout_ms: u32,

    fn destroy(self: *Route) void {
        const gpa = self.daemon.gpa;
        gpa.free(self.pattern);
        gpa.destroy(self);
    }
};

/// Things that the client knows by a name such as `p1`. Names are not used again.
fn Table(comptime T: type, comptime prefix: []const u8) type {
    return struct {
        const Self = @This();

        list: std.ArrayList(*T) = .empty,
        last: u32 = 0,

        /// Makes sure that `add` works.
        fn reserve(self: *Self, gpa: Allocator) !void {
            if (self.list.items.len == MAX_HANDLES) return error.TooManyHandles;
            try self.list.ensureUnusedCapacity(gpa, 1);
        }

        fn add(self: *Self, item: *T) void {
            self.last += 1;
            item.number = self.last;
            self.list.appendAssumeCapacity(item);
        }

        fn find(self: *const Self, handle: []const u8) error{UnknownHandle}!*T {
            for (self.list.items) |item| {
                var buffer: [16]u8 = undefined;
                if (std.mem.eql(u8, handle, std.mem.print(&buffer, prefix ++ "{d}", .{item.number}) catch unreachable)) return item;
            }
            return error.UnknownHandle;
        }

        fn name(arena: Allocator, item: *const T) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, prefix ++ "{d}", .{item.number});
        }

        fn remove(self: *Self, item: *T) void {
            const index = std.mem.findScalar(*T, self.list.items, item).?;
            _ = self.list.orderedRemove(index);
        }
    };
}

const Request = struct {
    id: Value,
    method: []const u8,
    params: Value,
};

const Daemon = struct {
    gpa: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    inbox: *Inbox,
    out: *Io.Writer,
    options: Options,
    is_stopping: *const std.atomic.Value(bool),
    /// Lines that came while a route waited, older than those in the inbox.
    deferred: std.Deque(Item) = .empty,
    deferred_bytes: usize = 0,
    browsers: Table(BrowserEntry, "b") = .{},
    contexts: Table(ContextEntry, "c") = .{},
    pages: Table(PageEntry, "p") = .{},
    is_initialized: bool = false,
    is_over: bool = false,
    last_route_request: u64 = 0,
    pumped_at: ?Io.Timestamp = null,

    /// About the request that is worked on.
    detail: []const u8 = "",
    page: ?*PageEntry = null,
    page_timeout_ms: u32 = 0,
    browser: ?*Browser = null,
    /// The page forgets its errors once they are written.
    clears_errors: bool = false,

    fn deinit(self: *Daemon) void {
        self.closeAll();
        self.pages.list.deinit(self.gpa);
        self.contexts.list.deinit(self.gpa);
        self.browsers.list.deinit(self.gpa);
        while (self.deferred.popFront()) |item| item.deinit(self.gpa);
        self.deferred.deinit(self.gpa);
    }

    fn closeAll(self: *Daemon) void {
        while (self.browsers.list.items.len > 0) self.closeBrowser(self.browsers.list.items[self.browsers.list.items.len - 1]);
    }

    fn closeBrowser(self: *Daemon, entry: *BrowserEntry) void {
        var index = self.contexts.list.items.len;
        while (index > 0) {
            index -= 1;
            if (self.contexts.list.items[index].owner == entry) self.closeContext(self.contexts.list.items[index]);
        }
        self.browsers.remove(entry);
        entry.browser.deinit();
        self.gpa.destroy(entry);
    }

    fn closeContext(self: *Daemon, entry: *ContextEntry) void {
        var index = self.pages.list.items.len;
        while (index > 0) {
            index -= 1;
            if (self.pages.list.items[index].owner == entry) self.closePage(self.pages.list.items[index]);
        }
        self.contexts.remove(entry);
        entry.context.deinit();
        self.gpa.destroy(entry);
    }

    fn closePage(self: *Daemon, entry: *PageEntry) void {
        if (self.page == entry) self.page = null;
        self.pages.remove(entry);
        entry.is_closing = true;
        if (entry.router) |router| router.deinit();
        for (entry.routes.items) |route| route.destroy();
        entry.routes.deinit(self.gpa);
        entry.forgetUnheard();
        entry.page.deinit();
        self.gpa.destroy(entry);
    }

    fn run(self: *Daemon) !void {
        while (!self.is_over and !self.is_stopping.load(.acquire)) {
            const now: Io.Timestamp = .now(self.io, .awake);
            if (self.pumped_at == null or self.pumped_at.?.durationTo(now).toMilliseconds() >= PUMP_MS) _ = try self.pumpPages();
            const item = try self.next() orelse return;
            defer item.deinit(self.gpa);
            try self.answer(item);
        }
    }

    /// The next line. Looks after the pages until there is one, and returns null at
    /// the end of the input.
    fn next(self: *Daemon) !?Item {
        var idle_ms: u32 = MIN_IDLE_MS;
        while (true) {
            if (self.deferred.popFront()) |item| {
                self.deferred_bytes -= item.size();
                return item;
            }
            const timeout: Io.Timeout = if (self.pages.list.items.len == 0) .none else milliseconds(self.io, idle_ms);
            return self.inbox.take(self.io, timeout) catch |err| switch (err) {
                error.Timeout => {
                    idle_ms = if (try self.pumpPages()) MIN_IDLE_MS else @min(idle_ms * 2, MAX_IDLE_MS);
                    continue;
                },
                error.Closed => null,
                error.Canceled => |e| return e,
            };
        }
    }

    /// Handles what the browsers sent to their pages, and returns whether there was
    /// anything.
    fn pumpPages(self: *Daemon) !bool {
        var is_busy = false;
        for (self.pages.list.items) |entry| {
            if (entry.is_gone) continue;
            if (entry.paused_until) |until| if (!isOver(self.io, until)) continue;
            for (0..MAX_BURST) |_| {
                // With no time at all some systems never get to look.
                const has_more = entry.page.pump(1) catch |err| {
                    switch (err) {
                        error.Canceled => return err,
                        error.EventsLost, error.RouteFailed => |e| {
                            entry.keepUnheard(e);
                            // What comes after it can be handled.
                            is_busy = true;
                        },
                        error.PageCrashed, error.PageClosed, error.ConnectionClosed => entry.is_gone = true,
                        // It may pass, and the dialogs, timers and requests of the page
                        // still need someone.
                        else => entry.pause(self.io),
                    }
                    std.log.warn("p{d}: {t} {s}", .{ entry.number, err, entry.page.problem() });
                    break;
                };
                entry.unpause();
                if (!has_more) break;
                is_busy = true;
            }
        }
        self.pumped_at = .now(self.io, .awake);
        return is_busy;
    }

    fn send(self: *Daemon, message: anytype) !void {
        errdefer self.is_over = true; // Nobody listens.
        try std.json.Stringify.value(message, .{}, self.out);
        try self.out.writeByte('\n');
        try self.out.flush();
    }

    fn notify(self: *Daemon, method: []const u8, params: anytype) !void {
        try self.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    fn sendError(self: *Daemon, arena: Allocator, id: Value, code: i32, kind: []const u8, detail: []const u8) !void {
        const text = try validText(arena, detail);
        const message = if (text.len == 0) kind else try std.mem.concat(arena, u8, &.{ kind, ": ", text });
        try self.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message, .data = .{ .kind = kind, .detail = text } } });
    }

    /// Does what one line asks for. Only fails when the daemon has to end.
    fn answer(self: *Daemon, item: Item) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const request = try self.parse(arena, item) orelse return;
        self.detail = "";
        self.browser = null;
        defer self.giveBack();
        if (!self.is_initialized and !std.mem.eql(u8, request.method, "initialize")) {
            return self.sendError(arena, request.id, APPLICATION_ERROR, "NotInitialized", "send initialize first");
        }
        @setEvalBranchQuota(10_000);
        inline for (comptime methodNames()) |name| if (std.mem.eql(u8, name, request.method)) {
            const method = @field(methods, name);
            const Params = @typeInfo(@TypeOf(method)).@"fn".param_types[2].?;
            var decoder: Decoder = .{ .arena = arena };
            try decoder.path.appendSlice(arena, "params");
            const params = decoder.decode(Params, request.params) catch |err| switch (err) {
                error.InvalidParams => return self.sendError(arena, request.id, -32602, "InvalidParams", decoder.problem),
                error.OutOfMemory => |e| return e,
            };
            const result = method(self, arena, params) catch |err| {
                if (self.is_over) return err;
                try self.sendFailure(arena, request.id, err);
                return if (err == error.Canceled) err;
            };
            try self.send(.{ .jsonrpc = "2.0", .id = request.id, .result = if (@TypeOf(result) == void) null else result });
            if (self.clears_errors) self.page.?.page.clearErrors();
            self.clears_errors = false;
            return;
        };
        try self.sendError(arena, request.id, -32601, "MethodNotFound", request.method[0..@min(request.method.len, 100)]);
    }

    /// Ends what `use` began.
    fn giveBack(self: *Daemon) void {
        const entry = self.page orelse return;
        entry.page.timeout_ms = self.page_timeout_ms;
        entry.page.session.deadline = .none;
        entry.page.cutoff = .none;
        self.page = null;
    }

    fn sendFailure(self: *Daemon, arena: Allocator, id: Value, err: anyerror) !void {
        if (err == error.InvalidParams) return self.sendError(arena, id, -32602, "InvalidParams", self.detail);
        const problem = if (self.detail.len > 0) self.detail else if (self.page) |entry| entry.page.problem() else if (self.browser) |browser| browser.problem() else "";
        const kind = kindOf(err);
        // An error without a name of its own is at least said in the text.
        const detail = if (std.mem.eql(u8, kind, @errorName(err))) problem else try std.fmt.allocPrint(arena, "{t}{s}{s}", .{ err, if (problem.len > 0) ": " else "", problem });
        try self.sendError(arena, id, APPLICATION_ERROR, kind, detail);
    }

    /// Answers a line that is no request, and returns null for it.
    fn parse(self: *Daemon, arena: Allocator, item: Item) !?Request {
        const line = switch (item) {
            .line => |line| line,
            .oversized => return self.refuse(arena, .null, -32600, "LineTooLong", try std.fmt.allocPrint(arena, "a line has at most {d} bytes", .{self.options.max_line_bytes})),
            .cut_off => return self.refuse(arena, .null, -32700, "ParseError", "the input ended in the middle of a line"),
        };
        if (!std.unicode.utf8ValidateSlice(line)) return self.refuse(arena, .null, -32700, "ParseError", "the line is not UTF-8");
        if (!params_module.isShallow(line)) return self.refuse(arena, .null, -32700, "ParseError", "the line is nested too deep");
        // Numbers stay text, so that none of them loses digits on the way.
        const value = std.json.parseFromSliceLeaky(Value, arena, line, .{ .parse_numbers = false, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.DuplicateField => return self.refuse(arena, .null, -32700, "ParseError", "a name comes twice in an object"),
            else => return self.refuse(arena, .null, -32700, "ParseError", "the line is not JSON"),
        };
        if (value == .array) return self.refuse(arena, .null, -32600, "InvalidRequest", "batches are not supported, send one request in each line");
        if (value != .object) return self.refuse(arena, .null, -32600, "InvalidRequest", "a request is an object");
        const id: Value = id: {
            const own = value.object.get("id") orelse break :id .null;
            break :id if (own == .string or connection.integer(own) != null) own else .null;
        };
        if (id == .null) return self.refuse(arena, id, -32600, "InvalidRequest", "a request needs an id, which is a string or a whole number");
        if (!std.mem.eql(u8, connection.string(value.object.get("jsonrpc")) orelse "", "2.0")) return self.refuse(arena, id, -32600, "InvalidRequest", "jsonrpc has to be \"2.0\"");
        const method = connection.string(value.object.get("method")) orelse return self.refuse(arena, id, -32600, "InvalidRequest", "the method is missing");
        for (value.object.keys()) |key| {
            for ([_][]const u8{ "jsonrpc", "id", "method", "params" }) |known| {
                if (std.mem.eql(u8, key, known)) break;
            } else return self.refuse(arena, id, -32600, "InvalidRequest", "a request has only jsonrpc, id, method and params");
        }
        return .{ .id = id, .method = method, .params = value.object.get("params") orelse .{ .object = .empty } };
    }

    fn refuse(self: *Daemon, arena: Allocator, id: Value, code: i32, kind: []const u8, detail: []const u8) !?Request {
        try self.sendError(arena, id, code, kind, detail);
        return null;
    }

    fn invalid(self: *Daemon, detail: []const u8) error{InvalidParams} {
        self.detail = detail;
        return error.InvalidParams;
    }

    /// The page of the request, with the limit of the request. Both are given back
    /// when it is answered.
    fn use(self: *Daemon, handle: []const u8, timeout_ms: ?u32) !*Page {
        const entry = self.pages.find(handle) catch |err| {
            self.detail = handle[0..@min(handle.len, 100)];
            return err;
        };
        if (timeout_ms == 0) return self.invalid("params.timeoutMs: has to be more than 0");
        self.page = entry;
        entry.unpause();
        self.page_timeout_ms = entry.page.timeout_ms;
        if (timeout_ms) |limit| entry.page.timeout_ms = limit;
        entry.page.session.deadline = milliseconds(self.io, entry.page.timeout_ms);
        entry.page.cutoff = entry.page.session.deadline;
        if (entry.unheard) |own| {
            defer entry.forgetUnheard();
            try entry.page.setProblem(own.problem);
            return own.err;
        }
        // The words of an older failure say nothing about this one.
        try entry.page.setProblem("");
        return &entry.page;
    }

    fn useBrowser(self: *Daemon, handle: []const u8) !*BrowserEntry {
        const entry = self.browsers.find(handle) catch |err| {
            self.detail = handle[0..@min(handle.len, 100)];
            return err;
        };
        self.browser = &entry.browser;
        try entry.browser.control.root.setProblem("");
        return entry;
    }

    fn useContext(self: *Daemon, handle: []const u8) !*ContextEntry {
        const entry = self.contexts.find(handle) catch |err| {
            self.detail = handle[0..@min(handle.len, 100)];
            return err;
        };
        self.browser = &entry.owner.browser;
        try entry.owner.browser.control.root.setProblem("");
        return entry;
    }

    /// Runs `function` with a page of the context, which is opened for it if there
    /// is none that can be used. It may run again if a page crashes meanwhile.
    fn withPage(self: *Daemon, arena: Allocator, entry: *ContextEntry, function: anytype, args: anytype) !@typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.payload {
        for (self.pages.list.items) |own| if (own.owner == entry and !own.page.isGone()) {
            try own.page.setProblem("");
            return @call(.auto, function, .{&own.page} ++ args) catch |err| {
                // Its crash may only be known now, and does not matter to the context.
                if (own.page.isGone()) continue;
                self.detail = try arena.dupe(u8, own.page.problem());
                return err;
            };
        };
        var page = try entry.context.newPage();
        defer page.deinit();
        return @call(.auto, function, .{&page} ++ args) catch |err| {
            self.detail = try arena.dupe(u8, page.problem());
            return err;
        };
    }

    fn evaluate(_: *Daemon, arena: Allocator, page: *Page, script: []const u8) !Raw {
        const text = try page.evalJson(script);
        defer page.gpa.free(text);
        return .{ .text = try arena.dupe(u8, text) };
    }

    fn routerOf(self: *Daemon, entry: *PageEntry) !*network.Router {
        if (entry.router == null) entry.router = try .init(self.gpa, &entry.page);
        return entry.router.?;
    }

    /// For `network.Handler`: asks the client, and sets aside whatever else it sends
    /// before it has decided.
    fn decide(context: *anyopaque, arena: Allocator, request: *const network.Request) anyerror!network.Decision {
        const route: *Route = @ptrCast(@alignCast(context));
        const self = route.daemon;
        if (route.page.is_closing) return .{ .abort = .Aborted };
        self.last_route_request += 1;
        const id = try std.fmt.allocPrint(arena, "r{d}", .{self.last_route_request});
        const page = try Table(PageEntry, "p").name(arena, route.page);
        const body = request.post_data orelse "";
        const is_text = std.unicode.utf8ValidateSlice(body);
        try self.notify("route.request", .{
            .page = page,
            .request = id,
            .pattern = route.pattern,
            .url = request.url,
            .method = request.method,
            .resourceType = request.resource_type,
            .headers = request.headers,
            .postData = if (is_text) request.post_data else null,
            .postDataBase64 = if (is_text) null else try encodeBase64(arena, body),
        });
        // The request that is worked on may have less time than the route.
        const timeout = websocket.atMost(self.io, route.page.page.session.deadline, route.timeout_ms);
        var is_first = true;
        const reason: network.AbortReason, const kind: []const u8 = while (true) : (is_first = false) {
            // With a full inbox nothing below ever waits.
            if (!is_first and isOver(self.io, timeout)) break .{ .TimedOut, "Timeout" };
            const item = self.inbox.take(self.io, timeout) catch |err| switch (err) {
                error.Timeout => break .{ .TimedOut, "Timeout" },
                error.Closed => break .{ .Aborted, "InputEnded" },
                error.Canceled => |e| return e,
            };
            if (try self.takeDecision(arena, id, item)) |decision| return decision;
            if (self.deferred.len > self.options.max_deferred or self.deferred_bytes > MAX_QUEUED_BYTES) break .{ .Aborted, "TooManyRequests" };
        };
        try self.notify("route.failed", .{ .page = page, .request = id, .url = request.url, .kind = kind });
        return .{ .abort = reason };
    }

    /// Whether a line is a `route.decide`, in whatever way that is written. Anything that
    /// is wrong with it is told when its turn comes.
    fn isDecision(arena: Allocator, item: Item) bool {
        if (item != .line) return false;
        // Most lines have neither the name nor an escape that could stand in it.
        if (std.mem.find(u8, item.line, "route.decide") == null and std.mem.find(u8, item.line, "\\u") == null) return false;
        const value = std.json.parseFromSliceLeaky(Value, arena, item.line, .{ .parse_numbers = false, .allocate = .alloc_always }) catch return false;
        return std.mem.eql(u8, connection.string(connection.member(value, "method")) orelse "", "route.decide");
    }

    /// The decision if `item` has it. A `route.decide` is answered at once, and
    /// everything else is set aside. Only the decision itself is kept in `result_arena`,
    /// because any number of items may come before it.
    fn takeDecision(self: *Daemon, result_arena: Allocator, id: []const u8, item: Item) !?network.Decision {
        // Without memory for it the line has no answer, and the client would wait in vain.
        errdefer self.is_over = true;
        var is_kept = false;
        defer if (!is_kept) item.deinit(self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const request = request: {
            if (!isDecision(arena, item)) break :request null;
            break :request try self.parse(arena, item) orelse return null;
        } orelse {
            try self.deferred.pushBack(self.gpa, item);
            is_kept = true;
            self.deferred_bytes += item.size();
            return null;
        };
        var decoder: Decoder = .{ .arena = arena };
        try decoder.path.appendSlice(arena, "params");
        const outcome = decoder.decode(DecideParams, request.params);
        const params = outcome catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.sendError(arena, request.id, -32602, "InvalidParams", decoder.problem);
            return null;
        };
        if (!std.mem.eql(u8, params.request, id)) {
            try self.sendError(arena, request.id, APPLICATION_ERROR, "UnknownRouteRequest", params.request[0..@min(params.request.len, 100)]);
            return null;
        }
        // The caller still needs what is said about its own request.
        const detail = self.detail;
        defer self.detail = detail;
        const given = self.toDecision(arena, params.decision) catch |err| {
            if (err != error.InvalidParams) return err;
            try self.sendError(arena, request.id, -32602, "InvalidParams", self.detail);
            return null;
        };
        const decision = try given.dupe(result_arena);
        try self.send(.{ .jsonrpc = "2.0", .id = request.id, .result = null });
        return decision;
    }

    fn toDecision(self: *Daemon, arena: Allocator, params: DecisionParams) !network.Decision {
        const decision: network.Decision = switch (params) {
            .fulfill => |own| .{ .fulfill = .{
                .status = own.status,
                .headers = own.headers,
                .content_type = own.contentType,
                .body = try self.toBytes(arena, own.body, own.bodyBase64) orelse "",
            } },
            .@"continue" => |own| .{ .@"continue" = .{
                .url = own.url,
                .method = own.method,
                .headers = own.headers,
                .post_data = try self.toBytes(arena, own.postData, own.postDataBase64),
            } },
            .abort => |reason| .{ .abort = reason },
        };
        decision.validate() catch |err| return self.invalid(switch (err) {
            error.InvalidStatus => "decision.fulfill.status: has to be from 200 to 599",
            error.InvalidHeader => "decision: a header has a name or a value that cannot be",
            error.InvalidMethod => "decision.continue.method: is not a method",
            error.InvalidUrl => "decision.continue.url: has to be a whole address",
        });
        return decision;
    }

    fn toBytes(self: *Daemon, arena: Allocator, text: ?[]const u8, encoded: ?[]const u8) !?[]const u8 {
        const data = encoded orelse return text;
        if (text != null) return self.invalid("a body is either text or Base64");
        const decoder = std.base64.standard.Decoder;
        const out = try arena.alloc(u8, decoder.calcSizeForSlice(data) catch return self.invalid("a body is not Base64"));
        decoder.decode(out, data) catch return self.invalid("a body is not Base64");
        return out;
    }

    fn toLocator(self: *Daemon, page: *Page, params: LocatorParams) !locators.Locator {
        const selector: locators.Selector = selector: {
            const given = @as(u8, @intFromBool(params.css != null)) + @intFromBool(params.role != null) + @intFromBool(params.text != null) + @intFromBool(params.label != null) + @intFromBool(params.testId != null);
            if (given != 1) return self.invalid("params.locator: needs exactly one of css, role, text, label and testId");
            if (params.name != null and params.role == null) return self.invalid("params.locator.name: only goes with a role");
            if (params.exact != null and (params.css != null or params.testId != null)) return self.invalid("params.locator.exact: does not go with css or testId");
            const exact = params.exact orelse false;
            if (params.css) |css| break :selector .{ .css = css };
            if (params.testId) |id| break :selector .{ .test_id = id };
            if (params.role) |role| break :selector .{ .role = .{ .role = role, .options = .{ .name = params.name, .exact = exact } } };
            if (params.text) |text| break :selector .{ .text = .{ .text = text, .options = .{ .exact = exact } } };
            break :selector .{ .label = .{ .text = params.label.?, .options = .{ .exact = exact } } };
        };
        if (@as(u8, @intFromBool(params.first)) + @intFromBool(params.last) + @intFromBool(params.nth != null) > 1) return self.invalid("params.locator: takes only one of first, last and nth");
        return .{
            .page = page,
            .selector = selector,
            .pick = if (params.first) .first else if (params.last) .last else if (params.nth) |nth| .{ .nth = nth } else .only,
        };
    }

    /// The page for something that waits by itself for at most `timeout_ms`. The limit of
    /// the page stays, or else a page that is busy for a moment would be `error.Timeout`
    /// instead of the reason.
    fn useToWait(self: *Daemon, handle: []const u8, timeout_ms: ?u32) !*Page {
        const page = try self.use(handle, timeout_ms);
        page.timeout_ms = self.page_timeout_ms;
        page.cutoff = .none;
        return page;
    }

    fn locate(self: *Daemon, params: anytype) !locators.Locator {
        return self.toLocator(try self.useToWait(params.page, params.timeoutMs), params.locator);
    }

    /// For what looks once and does not wait.
    fn locateNow(self: *Daemon, params: OnLocator) !locators.Locator {
        return self.toLocator(try self.use(params.page, params.timeoutMs), params.locator);
    }

    /// The script for an expression, or for a function with its argument.
    fn toScript(self: *Daemon, arena: Allocator, expression: ?[]const u8, function: ?[]const u8, arg: ?Value) ![]const u8 {
        if ((expression == null) == (function == null)) return self.invalid("params: needs either expression or function");
        if (expression) |text| return if (arg == null) text else self.invalid("params.arg: only goes with a function");
        const own = arg orelse return std.fmt.allocPrint(arena, "({s}\n)()", .{function.?});
        // As source, a name such as `__proto__` would not be an ordinary one.
        const json = try std.json.Stringify.valueAlloc(arena, own, .{});
        return std.fmt.allocPrint(arena, "({s}\n)(JSON.parse({s}))", .{ function.?, try std.json.Stringify.valueAlloc(arena, json, .{}) });
    }
};

const LocatorParams = struct {
    css: ?[]const u8 = null,
    role: ?[]const u8 = null,
    name: ?[]const u8 = null,
    text: ?[]const u8 = null,
    label: ?[]const u8 = null,
    testId: ?[]const u8 = null,
    exact: ?bool = null,
    first: bool = false,
    last: bool = false,
    nth: ?u32 = null,
};

const DecisionParams = union(enum) {
    fulfill: struct { status: u16 = 200, headers: []const Header = &.{}, contentType: ?[]const u8 = null, body: ?[]const u8 = null, bodyBase64: ?[]const u8 = null },
    @"continue": struct { url: ?[]const u8 = null, method: ?[]const u8 = null, headers: ?[]const Header = null, postData: ?[]const u8 = null, postDataBase64: ?[]const u8 = null },
    abort: network.AbortReason,
};

const DecideParams = struct { request: []const u8, decision: DecisionParams };

const OnBrowser = struct { browser: []const u8 };
const OnContext = struct { context: []const u8 };
const OnPage = struct { page: []const u8, timeoutMs: ?u32 = null };
const OnLocator = struct { page: []const u8, locator: LocatorParams, timeoutMs: ?u32 = null };

fn methodNames() []const [:0]const u8 {
    return @typeInfo(methods).@"struct".decl_names;
}

/// Each function is a method of the protocol with the same name. The third
/// parameter is what the client sends, and the result is what it gets.
const methods = struct {
    pub fn initialize(d: *Daemon, _: Allocator, p: struct { protocolVersion: u32, client: ?struct { name: []const u8, version: []const u8 = "" } = null }) !struct {
        protocolVersion: u32,
        version: []const u8,
        methods: []const [:0]const u8,
        notifications: []const []const u8,
        limits: struct { lineBytes: usize, queuedRequests: usize, deferredRequests: usize, handles: usize, depth: usize },
    } {
        if (d.is_initialized) return error.AlreadyInitialized;
        if (p.protocolVersion == 0) return error.UnsupportedProtocol;
        d.is_initialized = true;
        return .{
            .protocolVersion = @min(p.protocolVersion, PROTOCOL_VERSION),
            .version = @import("root.zig").version,
            .methods = comptime methodNames(),
            .notifications = &.{ "route.request", "route.failed" },
            .limits = .{ .lineBytes = d.options.max_line_bytes, .queuedRequests = MAX_QUEUED, .deferredRequests = d.options.max_deferred, .handles = MAX_HANDLES, .depth = params_module.MAX_DEPTH },
        };
    }

    pub fn shutdown(d: *Daemon, _: Allocator, _: struct {}) !void {
        d.closeAll();
        d.is_over = true;
    }

    pub fn @"browser.launch"(d: *Daemon, arena: Allocator, p: struct {
        executable: ?[]const u8 = null,
        args: []const []const u8 = &.{},
        transport: @FieldType(browsers.Options, "transport") = .websocket,
        hasNoSandbox: bool = false,
        profileParent: ?[]const u8 = null,
        timeoutMs: u32 = 30_000,
    }) !struct { browser: []const u8 } {
        if (p.timeoutMs == 0) return d.invalid("params.timeoutMs: has to be more than 0");
        try d.browsers.reserve(d.gpa);
        const entry = try d.gpa.create(BrowserEntry);
        var log: Io.Writer.Allocating = .init(arena);
        entry.* = .{ .browser = Browser.launch(d.gpa, d.io, d.environ_map, .{
            .executable = p.executable,
            .extra_args = p.args,
            .transport = p.transport,
            .has_no_sandbox = p.hasNoSandbox,
            .profile_parent = p.profileParent orelse temporaryDir(d.environ_map),
            .timeout_ms = p.timeoutMs,
            .is_tied = true,
            .log = &log.writer,
        }) catch |err| {
            d.gpa.destroy(entry);
            d.detail = if (err == error.BrowserNotFound) p.executable orelse "" else log.written();
            return err;
        } };
        d.browsers.add(entry);
        // From here on there is more to undo than the memory.
        errdefer d.closeBrowser(entry);
        return .{ .browser = try Table(BrowserEntry, "b").name(arena, entry) };
    }

    pub fn @"browser.connectOverCDP"(d: *Daemon, arena: Allocator, p: struct { endpoint: []const u8, timeoutMs: u32 = 30_000 }) !struct { browser: []const u8 } {
        if (p.timeoutMs == 0) return d.invalid("params.timeoutMs: has to be more than 0");
        try d.browsers.reserve(d.gpa);
        const entry = try d.gpa.create(BrowserEntry);
        entry.* = .{ .browser = Browser.connectOverCDP(d.gpa, d.io, p.endpoint, .{ .timeout_ms = p.timeoutMs }) catch |err| {
            d.gpa.destroy(entry);
            return err;
        } };
        d.browsers.add(entry);
        errdefer d.closeBrowser(entry);
        return .{ .browser = try Table(BrowserEntry, "b").name(arena, entry) };
    }

    pub fn @"browser.newContext"(d: *Daemon, arena: Allocator, p: struct { browser: []const u8, storageState: ?storage.StorageState = null }) !struct { context: []const u8 } {
        const owner = try d.useBrowser(p.browser);
        try d.contexts.reserve(d.gpa);
        const entry = try d.gpa.create(ContextEntry);
        entry.* = .{ .owner = owner, .context = owner.browser.newContext() catch |err| {
            d.gpa.destroy(entry);
            return err;
        } };
        d.contexts.add(entry);
        errdefer d.closeContext(entry);
        if (p.storageState) |state| try d.withPage(arena, entry, storage.importState, .{state});
        return .{ .context = try Table(ContextEntry, "c").name(arena, entry) };
    }

    /// The same handle each time, as long as it is not closed.
    pub fn @"browser.defaultContext"(d: *Daemon, arena: Allocator, p: OnBrowser) !struct { context: []const u8 } {
        const owner = try d.useBrowser(p.browser);
        const known = for (d.contexts.list.items) |own| {
            if (own.owner == owner and own.context.id.len == 0) break own;
        } else null;
        const entry = known orelse made: {
            try d.contexts.reserve(d.gpa);
            const own = try d.gpa.create(ContextEntry);
            errdefer d.gpa.destroy(own);
            own.* = .{ .owner = owner, .context = try owner.browser.defaultContext() };
            d.contexts.add(own);
            break :made own;
        };
        return .{ .context = try Table(ContextEntry, "c").name(arena, entry) };
    }

    pub fn @"browser.close"(d: *Daemon, _: Allocator, p: OnBrowser) !void {
        const entry = try d.useBrowser(p.browser);
        d.browser = null;
        d.closeBrowser(entry);
    }

    pub fn @"context.newPage"(d: *Daemon, arena: Allocator, p: OnContext) !struct { page: []const u8 } {
        const owner = try d.useContext(p.context);
        try d.pages.reserve(d.gpa);
        const entry = try d.gpa.create(PageEntry);
        entry.* = .{ .owner = owner, .page = owner.context.newPage() catch |err| {
            d.gpa.destroy(entry);
            return err;
        } };
        d.pages.add(entry);
        errdefer d.closePage(entry);
        return .{ .page = try Table(PageEntry, "p").name(arena, entry) };
    }

    pub fn @"context.close"(d: *Daemon, _: Allocator, p: OnContext) !void {
        d.closeContext(try d.useContext(p.context));
    }

    pub fn @"context.cookies"(d: *Daemon, arena: Allocator, p: OnContext) !struct { cookies: []const storage.Cookie } {
        return .{ .cookies = try d.withPage(arena, try d.useContext(p.context), storage.cookies, .{arena}) };
    }

    pub fn @"context.addCookies"(d: *Daemon, arena: Allocator, p: struct { context: []const u8, cookies: []const storage.Cookie }) !void {
        try d.withPage(arena, try d.useContext(p.context), storage.addCookies, .{p.cookies});
    }

    pub fn @"context.clearCookies"(d: *Daemon, arena: Allocator, p: OnContext) !void {
        try d.withPage(arena, try d.useContext(p.context), storage.clearCookies, .{});
    }

    pub fn @"context.storageState"(d: *Daemon, arena: Allocator, p: struct { context: []const u8, origins: []const []const u8 = &.{} }) !storage.StorageState {
        const entry = try d.useContext(p.context);
        var origins: std.ArrayList([]const u8) = .empty;
        try origins.appendSlice(arena, p.origins);
        for (d.pages.list.items) |own| if (own.owner == entry) {
            // A page that crashed or was closed has nothing to tell. Without any other
            // one the state would have less in it than there is, and nobody would know.
            if (own.page.isGone()) continue;
            try own.page.setProblem("");
            const origin = own.page.eval([]const u8, "location.origin") catch |err| {
                if (own.page.isGone()) continue;
                d.detail = try arena.dupe(u8, own.page.problem());
                return err;
            };
            defer origin.deinit();
            if (!std.mem.startsWith(u8, origin.value, "http")) continue;
            for (origins.items) |known| {
                if (std.mem.eql(u8, known, origin.value)) break;
            } else try origins.append(arena, try arena.dupe(u8, origin.value));
        };
        return d.withPage(arena, entry, storage.exportState, .{ arena, storage.ExportOptions{ .origins = origins.items } });
    }

    pub fn @"page.goto"(d: *Daemon, _: Allocator, p: struct { page: []const u8, url: []const u8, waitUntil: enum { load, domcontentloaded } = .load, timeoutMs: ?u32 = null }) !void {
        const page = try d.use(p.page, p.timeoutMs);
        try page.navigateUntil(p.url, switch (p.waitUntil) {
            .load => .load,
            .domcontentloaded => .dom_content_loaded,
        });
    }

    pub fn @"page.evaluate"(d: *Daemon, arena: Allocator, p: struct { page: []const u8, expression: ?[]const u8 = null, function: ?[]const u8 = null, arg: ?Value = null, timeoutMs: ?u32 = null }) !struct { value: Raw } {
        const page = try d.use(p.page, p.timeoutMs);
        return .{ .value = try d.evaluate(arena, page, try d.toScript(arena, p.expression, p.function, p.arg)) };
    }

    pub fn @"page.screenshot"(d: *Daemon, arena: Allocator, p: OnPage) !struct { format: []const u8, data: []const u8 } {
        const page = try d.use(p.page, p.timeoutMs);
        const png = try page.screenshotPng();
        defer page.gpa.free(png);
        return .{ .format = "png", .data = try encodeBase64(arena, png) };
    }

    pub fn @"page.failureScreenshot"(d: *Daemon, arena: Allocator, p: struct { page: []const u8, reason: []const u8, locator: ?LocatorParams = null, timeoutMs: u32 = failures.TIMEOUT_MS }) !struct { format: []const u8, data: []const u8 } {
        const entry = d.pages.find(p.page) catch null;
        // Whoever has just got one error should not miss another one.
        const unheard = if (entry) |own| own.unheard else null;
        if (entry) |own| own.unheard = null;
        defer if (entry) |own| if (unheard) |older| {
            own.forgetUnheard();
            own.unheard = older;
        };
        const page = try d.use(p.page, p.timeoutMs);
        const locator = if (p.locator) |own| try d.toLocator(page, own) else null;
        const png = failures.screenshot(page, .{ .locator = locator, .reason = p.reason, .timeout_ms = p.timeoutMs }) catch |err| {
            switch (err) {
                // Its answer may be let go of, because it is only about a picture.
                error.EventsLost, error.RouteFailed => |e| entry.?.keepUnheard(e),
                else => {},
            }
            return err;
        };
        defer page.gpa.free(png);
        return .{ .format = "png", .data = try encodeBase64(arena, png) };
    }

    pub fn @"page.setViewport"(d: *Daemon, _: Allocator, p: struct { page: []const u8, width: u32, height: u32, deviceScaleFactor: f64 = 1, timeoutMs: ?u32 = null }) !void {
        try (try d.use(p.page, p.timeoutMs)).setViewport(p.width, p.height, p.deviceScaleFactor);
    }

    pub fn @"page.url"(d: *Daemon, arena: Allocator, p: OnPage) !struct { url: Raw } {
        return .{ .url = try d.evaluate(arena, try d.use(p.page, p.timeoutMs), "location.href") };
    }

    pub fn @"page.title"(d: *Daemon, arena: Allocator, p: OnPage) !struct { title: Raw } {
        return .{ .title = try d.evaluate(arena, try d.use(p.page, p.timeoutMs), "document.title") };
    }

    pub fn @"page.content"(d: *Daemon, arena: Allocator, p: OnPage) !struct { content: Raw } {
        const script = "(document.doctype ? new XMLSerializer().serializeToString(document.doctype) : '') + (document.documentElement?.outerHTML ?? '')";
        return .{ .content = try d.evaluate(arena, try d.use(p.page, p.timeoutMs), script) };
    }

    pub fn @"page.waitForSelector"(d: *Daemon, _: Allocator, p: struct { page: []const u8, selector: []const u8, state: locators.State = .visible, timeoutMs: ?u32 = null }) !void {
        try (try d.useToWait(p.page, p.timeoutMs)).locator(p.selector).first().waitFor(p.state, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"page.waitForURL"(d: *Daemon, _: Allocator, p: struct { page: []const u8, url: []const u8, timeoutMs: ?u32 = null }) !void {
        try expect.waitForUrl(try d.useToWait(p.page, p.timeoutMs), p.url, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"page.waitForFunction"(d: *Daemon, arena: Allocator, p: struct { page: []const u8, expression: ?[]const u8 = null, function: ?[]const u8 = null, arg: ?Value = null, timeoutMs: ?u32 = null }) !void {
        const page = try d.use(p.page, p.timeoutMs);
        try page.waitForFunction(try d.toScript(arena, p.expression, p.function, p.arg), page.timeout_ms);
    }

    pub fn @"page.errors"(d: *Daemon, _: Allocator, p: struct { page: []const u8, clear: bool = false, timeoutMs: ?u32 = null }) !struct { errors: []const pages.PageError, dropped: usize } {
        const page = try d.use(p.page, p.timeoutMs);
        const list = try page.errors();
        const dropped = page.errors_dropped;
        d.clears_errors = p.clear;
        return .{ .errors = list, .dropped = dropped };
    }

    pub fn @"page.close"(d: *Daemon, _: Allocator, p: OnPage) !void {
        // Whatever was lost does not matter any more.
        if (d.pages.find(p.page)) |entry| entry.forgetUnheard() else |_| {}
        _ = try d.use(p.page, p.timeoutMs);
        d.closePage(d.page.?);
    }

    pub fn @"page.route"(d: *Daemon, arena: Allocator, p: struct { page: []const u8, pattern: []const u8, decision: ?DecisionParams = null, callback: bool = false, timeoutMs: u32 = 30_000 }) !void {
        _ = try d.use(p.page, null);
        const entry = d.page.?;
        if (p.timeoutMs == 0) return d.invalid("params.timeoutMs: has to be more than 0");
        if (p.callback == (p.decision != null)) return d.invalid("params: needs either a decision or \"callback\": true");
        const router = try d.routerOf(entry);
        if (p.decision) |decision| return router.route(p.pattern, .{ .decision = try d.toDecision(arena, decision) });
        try entry.routes.ensureUnusedCapacity(d.gpa, 1);
        const pattern = try d.gpa.dupe(u8, p.pattern);
        errdefer d.gpa.free(pattern);
        const route = try d.gpa.create(Route);
        errdefer d.gpa.destroy(route);
        route.* = .{ .daemon = d, .page = entry, .pattern = pattern, .timeout_ms = p.timeoutMs };
        try router.route(p.pattern, .{ .callback = .{ .context = route, .decide = Daemon.decide } });
        entry.routes.appendAssumeCapacity(route);
    }

    pub fn @"route.decide"(_: *Daemon, _: Allocator, _: DecideParams) !void {
        return error.UnknownRouteRequest;
    }

    pub fn @"page.unroute"(d: *Daemon, _: Allocator, p: struct { page: []const u8, pattern: []const u8 }) !struct { removed: usize } {
        _ = try d.use(p.page, null);
        const entry = d.page.?;
        const router = entry.router orelse return .{ .removed = 0 };
        const removed = router.unroute(p.pattern);
        var index = entry.routes.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, entry.routes.items[index].pattern, p.pattern)) entry.routes.orderedRemove(index).destroy();
        }
        return .{ .removed = removed };
    }

    pub fn @"page.requests"(d: *Daemon, arena: Allocator, p: struct { page: []const u8 }) !struct { requests: []const RequestEntry, dropped: usize } {
        _ = try d.use(p.page, null);
        const router = try d.routerOf(d.page.?);
        const list = try router.requests(arena);
        const out = try arena.alloc(RequestEntry, list.len);
        for (out, list) |*own, entry| own.* = .{ .url = entry.url, .method = entry.method, .resourceType = entry.resource_type, .outcome = entry.outcome };
        return .{ .requests = out, .dropped = router.dropped };
    }

    pub fn @"locator.count"(d: *Daemon, _: Allocator, p: OnLocator) !struct { count: usize } {
        return .{ .count = try (try d.locateNow(p)).count() };
    }

    pub fn @"locator.click"(d: *Daemon, _: Allocator, p: OnLocator) !void {
        try (try d.locate(p)).click(.{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.fill"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, value: []const u8, timeoutMs: ?u32 = null }) !void {
        try (try d.locate(p)).fill(p.value, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.press"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, key: []const u8, timeoutMs: ?u32 = null }) !void {
        try (try d.locate(p)).press(p.key, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.check"(d: *Daemon, _: Allocator, p: OnLocator) !void {
        try (try d.locate(p)).check(.{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.uncheck"(d: *Daemon, _: Allocator, p: OnLocator) !void {
        try (try d.locate(p)).uncheck(.{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.selectOption"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, values: []const []const u8, timeoutMs: ?u32 = null }) !void {
        try (try d.locate(p)).selectOption(p.values, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.waitFor"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, state: locators.State = .visible, timeoutMs: ?u32 = null }) !void {
        try (try d.locate(p)).waitFor(p.state, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"locator.textContent"(d: *Daemon, arena: Allocator, p: OnLocator) !struct { text: []const u8 } {
        return .{ .text = try (try d.locate(p)).textContent(arena, .{ .timeout_ms = p.timeoutMs }) };
    }

    pub fn @"locator.inputValue"(d: *Daemon, arena: Allocator, p: OnLocator) !struct { value: []const u8 } {
        return .{ .value = try (try d.locate(p)).inputValue(arena, .{ .timeout_ms = p.timeoutMs }) };
    }

    pub fn @"locator.isVisible"(d: *Daemon, _: Allocator, p: OnLocator) !struct { visible: bool } {
        return .{ .visible = try (try d.locateNow(p)).isVisible() };
    }

    pub fn @"expect.visible"(d: *Daemon, _: Allocator, p: OnLocator) !void {
        try expect.expectVisible(try d.locate(p), .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"expect.hidden"(d: *Daemon, _: Allocator, p: OnLocator) !void {
        try expect.expectHidden(try d.locate(p), .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"expect.text"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, expected: expect.Match, timeoutMs: ?u32 = null }) !void {
        try expect.expectText(try d.locate(p), p.expected, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"expect.value"(d: *Daemon, _: Allocator, p: struct { page: []const u8, locator: LocatorParams, expected: []const u8, timeoutMs: ?u32 = null }) !void {
        try expect.expectValue(try d.locate(p), p.expected, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"expect.url"(d: *Daemon, _: Allocator, p: struct { page: []const u8, url: []const u8, timeoutMs: ?u32 = null }) !void {
        try expect.expectUrl(try d.useToWait(p.page, p.timeoutMs), p.url, .{ .timeout_ms = p.timeoutMs });
    }

    pub fn @"cdp.send"(d: *Daemon, arena: Allocator, p: struct { page: ?[]const u8 = null, browser: ?[]const u8 = null, method: []const u8, params: Value = .{ .object = .empty }, timeoutMs: ?u32 = null }) !struct { result: Value } {
        if (p.params != .object) return d.invalid("params.params: expected an object");
        if ((p.page == null) == (p.browser == null)) return d.invalid("params: needs either page or browser");
        const result = if (p.page) |handle| try (try d.use(handle, p.timeoutMs)).call(arena, p.method, p.params) else result: {
            if (p.timeoutMs == 0) return d.invalid("params.timeoutMs: has to be more than 0");
            const browser = &(try d.useBrowser(p.browser.?)).browser;
            break :result try browser.control.call(arena, p.method, p.params, milliseconds(d.io, p.timeoutMs orelse browser.timeout_ms), {});
        };
        // The JSON writer has a limit, and the browser has none.
        if (!params_module.isShallowValue(result, params_module.MAX_DEPTH)) return error.ValueTooDeep;
        return .{ .result = result };
    }

    pub fn @"probe.run"(d: *Daemon, arena: Allocator, p: struct { browser: []const u8, timeoutMs: u32 = 5_000 }) !probe.Report {
        if (p.timeoutMs == 0) return d.invalid("params.timeoutMs: has to be more than 0");
        const entry = try d.useBrowser(p.browser);
        return probe.run(arena, entry.browser.control, .{ .timeout_ms = p.timeoutMs });
    }
};

/// The methods that do something with one page, for whoever has the page and no client.
///
/// Those that only answer something are not among them. Nobody would look at the answer,
/// and what was meant to be a check would hold whatever it is.
pub const Steps = struct {
    daemon: Daemon,
    entry: PageEntry,
    page: *Page,
    cutoff: Io.Timeout,

    const handle = "p1";

    pub const Problem = error{InvalidStep} || Allocator.Error;

    fn ParamsOf(comptime name: []const u8) type {
        return @typeInfo(@TypeOf(@field(methods, name))).@"fn".param_types[2].?;
    }

    const names = names: {
        @setEvalBranchQuota(10_000);
        var list: []const [:0]const u8 = &.{};
        for (methodNames()) |name| {
            if (!@hasField(ParamsOf(name), "page") or std.mem.eql(u8, name, "page.close")) continue;
            const Answer = @typeInfo(@typeInfo(@TypeOf(@field(methods, name))).@"fn".return_type.?).error_union.payload;
            const has_effect = for ([_][]const u8{ "page.evaluate", "page.unroute", "cdp.send" }) |own| {
                if (std.mem.eql(u8, own, name)) break true;
            } else Answer == void;
            if (has_effect) list = list ++ .{name};
        }
        break :names list;
    };

    /// Takes the page over until `deinit`. The steps have until its `cutoff`.
    pub fn init(self: *Steps, page: *Page) Allocator.Error!void {
        self.* = .{
            // It has no client, so nothing reads the lines of one or answers it.
            .daemon = .{ .gpa = page.gpa, .io = page.io, .environ_map = undefined, .inbox = undefined, .out = undefined, .options = .{}, .is_stopping = undefined },
            .entry = .{ .page = page.*, .owner = undefined },
            .page = page,
            .cutoff = page.cutoff,
        };
        self.daemon.pages.reserve(page.gpa) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.TooManyHandles => unreachable,
        };
        self.daemon.pages.add(&self.entry);
    }

    /// Without the routes that the steps made.
    pub fn deinit(self: *Steps) void {
        const gpa = self.daemon.gpa;
        if (self.entry.router) |router| {
            // What it asks of the page has no more time than the steps, and does not hide why
            // the last one failed.
            self.entry.page.cutoff = self.cutoff;
            const problem = gpa.dupe(u8, self.entry.page.problem()) catch null;
            defer if (problem) |text| gpa.free(text);
            router.deinit();
            if (problem) |text| self.entry.page.setProblem(text) catch {};
        }
        self.entry.forgetUnheard();
        self.daemon.pages.list.deinit(gpa);
        self.page.* = self.entry.page;
        self.page.cutoff = self.cutoff;
        self.* = undefined;
    }

    /// Says in `problem` what is wrong with a step, as far as that is known without a page.
    pub fn check(arena: Allocator, method: []const u8, params: Value, problem: *[]const u8) Problem!void {
        @setEvalBranchQuota(10_000);
        inline for (names) |name| if (std.mem.eql(u8, name, method)) {
            const given = try complete(arena, name, params, null) orelse {
                problem.* = if (params == .object) "params.page: is not given, because each test has a page of its own" else "params: expected an object";
                return error.InvalidStep;
            };
            var decoder: Decoder = .{ .arena = arena };
            try decoder.path.appendSlice(arena, "params");
            const decoded = decoder.decode(ParamsOf(name), given) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidParams => {
                    problem.* = decoder.problem;
                    return error.InvalidStep;
                },
            };
            var daemon: Daemon = .{ .gpa = arena, .io = undefined, .environ_map = undefined, .inbox = undefined, .out = undefined, .options = .{}, .is_stopping = undefined };
            return checkValues(&daemon, arena, decoded) catch |err| switch (err) {
                error.OutOfMemory => |e| e,
                error.InvalidParams => {
                    problem.* = daemon.detail;
                    return error.InvalidStep;
                },
            };
        };
        for (methodNames()) |name| if (std.mem.eql(u8, name, method)) {
            problem.* = "is not for a test, which has one page and does not look at answers: use one that acts, waits or expects";
            return error.InvalidStep;
        };
        problem.* = "there is no such method";
        return error.InvalidStep;
    }

    /// What the methods themselves would find wrong before they use the page.
    fn checkValues(daemon: *Daemon, arena: Allocator, params: anytype) error{ InvalidParams, OutOfMemory }!void {
        const Params = @TypeOf(params);
        if (@hasField(Params, "timeoutMs") and params.timeoutMs == 0) return daemon.invalid("params.timeoutMs: has to be more than 0");
        if (@hasField(Params, "locator")) _ = try daemon.toLocator(undefined, params.locator);
        if (@hasField(Params, "expression")) _ = try daemon.toScript(arena, params.expression, params.function, params.arg);
        if (@hasField(Params, "decision")) {
            if (params.callback) return daemon.invalid("params.callback: there is no client to ask");
            _ = try daemon.toDecision(arena, params.decision orelse return daemon.invalid("params.decision: missing"));
        }
        if (@hasField(Params, "browser")) {
            if (params.browser != null) return daemon.invalid("params.browser: is not for a test, which has only a page");
            if (params.params != .object) return daemon.invalid("params.params: expected an object");
        }
    }

    /// The params with the page, and with no more time than there is. Null when they cannot be.
    fn complete(arena: Allocator, comptime name: []const u8, params: Value, left_ms: ?u32) Allocator.Error!?Value {
        if (params != .object or params.object.contains("page")) return null;
        var own = try params.object.clone(arena);
        try own.put(arena, "page", .{ .string = handle });
        // That of a route is not about the step.
        if (@hasField(ParamsOf(name), "timeoutMs") and @FieldType(ParamsOf(name), "timeoutMs") == ?u32) if (left_ms) |left| {
            const given = connection.integer(own.get("timeoutMs"));
            if (given == null or given.? > left) try own.put(arena, "timeoutMs", .{ .integer = left });
        };
        return .{ .object = own };
    }

    /// Does one step that `check` found right. After an error `Page.problem` has the reason.
    pub fn perform(self: *Steps, arena: Allocator, method: []const u8, params: Value) anyerror!void {
        const daemon = &self.daemon;
        const left = self.cutoff.toDurationFromNow(daemon.io);
        const left_ms: ?u32 = if (left) |own| std.math.lossyCast(u32, own.raw.toMilliseconds()) else null;
        if (left_ms == 0) return error.Timeout;
        daemon.detail = "";
        defer daemon.giveBack();
        @setEvalBranchQuota(10_000);
        inline for (names) |name| if (std.mem.eql(u8, name, method)) {
            var decoder: Decoder = .{ .arena = arena };
            const decoded = try decoder.decode(ParamsOf(name), try complete(arena, name, params, left_ms) orelse return error.InvalidStep);
            _ = @field(methods, name)(daemon, arena, decoded) catch |err| {
                if (daemon.detail.len > 0) try self.entry.page.setProblem(daemon.detail);
                return err;
            };
            return;
        };
        return error.InvalidStep;
    }
};

const RequestEntry = struct { url: []const u8, method: []const u8, resourceType: []const u8, outcome: network.Outcome };

fn encodeBase64(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

/// Text as it is, or without its special characters if it is not UTF-8.
fn validText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    const out = try arena.dupe(u8, text);
    for (out) |*byte| if (byte.* >= 0x80) {
        byte.* = '?';
    };
    return out;
}

/// Where profiles go, because the client did not ask for files in its directory.
pub fn temporaryDir(environ_map: *const Environ.Map) []const u8 {
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| if (environ_map.get(name)) |path| if (path.len > 0) return path;
    return "/tmp";
}

/// Names that clients may rely on. They are those of the
/// errors in Zig, and other errors are `Other`.
const error_kinds = [_][]const u8{
    "AlreadyInitialized",
    "AmbiguousLocator",
    "BrowserExited",
    "BrowserNotFound",
    "BrowserRefused",
    "Canceled",
    "ConnectionClosed",
    "ElementNotClickable",
    "ElementNotFound",
    "ElementNotReady",
    "EndpointRefused",
    "EventsLost",
    "ExpectationFailed",
    "InvalidCookie",
    "InvalidEndpoint",
    "InvalidKey",
    "InvalidOrigin",
    "InvalidSelector",
    "InvalidValue",
    "OptionNotFound",
    "OutOfMemory",
    "PageClosed",
    "PageCrashed",
    "PageUnreachable",
    "PatternTooLong",
    "PipeUnsupported",
    "PressInterrupted",
    "RouteFailed",
    "ScriptFailed",
    "StateNotReached",
    "Timeout",
    "TlsUnsupported",
    "TooManyHandles",
    "UnexpectedReply",
    "UnknownHandle",
    "UnknownRouteRequest",
    "UnsupportedProtocol",
    "ValueTooDeep",
    "WrongElement",
};

fn kindOf(err: anyerror) []const u8 {
    for (error_kinds) |name| if (std.mem.eql(u8, name, @errorName(err))) return name;
    return switch (err) {
        error.ConnectionResetByPeer, error.ConnectionRefused, error.BrokenPipe, error.SocketUnconnected, error.HandshakeRefused => "ConnectionClosed",
        else => "Other",
    };
}

const testing = std.testing;

test {
    _ = params_module;
}

fn expectItems(chunks: []const []const u8, max_bytes: usize, expected: []const []const u8) !void {
    var framer: Framer = .{ .max_bytes = max_bytes };
    defer framer.deinit(testing.allocator);
    var count: usize = 0;
    for (chunks) |chunk| {
        var rest = chunk;
        while (try framer.next(testing.allocator, &rest)) |item| {
            defer item.deinit(testing.allocator);
            try testing.expect(count < expected.len);
            try testing.expectEqualStrings(expected[count], if (item == .line) item.line else @tagName(item));
            count += 1;
        }
        try testing.expectEqual(0, rest.len);
    }
    if (framer.end()) |item| {
        try testing.expect(count < expected.len);
        try testing.expectEqualStrings(expected[count], @tagName(item));
        count += 1;
    }
    try testing.expectEqual(expected.len, count);
}

test "lines are cut out of whatever arrives" {
    try expectItems(&.{ "{\"a\"", ":1}\n{}\r\n\n  \n", "[]\n" }, 100, &.{ "{\"a\":1}", "{}\r", "[]" });
    try expectItems(&.{ "a", "\n", "b\n\xff\n" }, 100, &.{ "a", "b", "\xff" });
    try expectItems(&.{ "ab\nabc\nab\n", "abcd", "efgh\nxy", "\nq" }, 2, &.{ "ab", "oversized", "ab", "oversized", "xy", "cut_off" });
    try expectItems(&.{"abcdef"}, 2, &.{"cut_off"});
    try expectItems(&.{ "ab\n", " \n " }, 2, &.{"ab"});
    try expectItems(&.{}, 2, &.{});
}

const hello = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n";

/// All that the daemon says to `input`, without the answer to `hello`.
fn converse(arena: Allocator, input: []const u8, options: Options) ![]const []const u8 {
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var in: Io.Reader = .fixed(try std.mem.concat(arena, u8, &.{ hello, input }));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try serve(testing.allocator, testing.io, &environ, &in, &out.writer, options);
    return splitLines(arena, try arena.dupe(u8, out.written()), 1);
}

fn splitLines(arena: Allocator, text: []const u8, skipped: usize) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try list.append(arena, line);
    return list.items[skipped..];
}

const Expected = struct { id: []const u8, code: i64, kind: []const u8 };

fn expectError(arena: Allocator, line: []const u8, expected: Expected) !void {
    errdefer std.debug.print("{s}\n", .{line});
    const value = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
    try testing.expectEqualStrings(expected.id, try std.json.Stringify.valueAlloc(arena, value.object.get("id").?, .{}));
    const failure = value.object.get("error") orelse return error.TestExpectedError;
    try testing.expectEqual(expected.code, connection.integer(connection.member(failure, "code")).?);
    try testing.expectEqualStrings(expected.kind, connection.string(connection.member(connection.member(failure, "data"), "kind")).?);
}

test "every wrong message is answered with its own error, in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep: [10_000]u8 = @splat('[');
    const closed: [10_000]u8 = @splat(']');
    const long: [30_000]u8 = @splat(' ');
    const cases = [_]struct { []const u8, Expected }{
        .{ "{", .{ .id = "null", .code = -32700, .kind = "ParseError" } },
        .{ "{\"id\":1,\"id\":2}", .{ .id = "null", .code = -32700, .kind = "ParseError" } },
        .{ "\"\xff\"", .{ .id = "null", .code = -32700, .kind = "ParseError" } },
        .{ &deep, .{ .id = "null", .code = -32700, .kind = "ParseError" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"cdp.send\",\"params\":{\"page\":\"p1\",\"method\":\"x\",\"params\":" ++ &deep ++ &closed ++ "}}", .{ .id = "null", .code = -32700, .kind = "ParseError" } },
        .{ "7", .{ .id = "null", .code = -32600, .kind = "InvalidRequest" } },
        .{ "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"shutdown\"}]", .{ .id = "null", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\"}", .{ .id = "null", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"shutdown\"}", .{ .id = "null", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"id\":1,\"method\":\"shutdown\"}", .{ .id = "1", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":2}", .{ .id = "2", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"extra\":1}", .{ .id = "3", .code = -32600, .kind = "InvalidRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"page.fly\"}", .{ .id = "\"a\"", .code = -32601, .kind = "MethodNotFound" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":[]}", .{ .id = "4", .code = -32602, .kind = "InvalidParams" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\",\"params\":{\"now\":true}}", .{ .id = "5", .code = -32602, .kind = "InvalidParams" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"page.url\",\"params\":{\"page\":7}}", .{ .id = "6", .code = -32602, .kind = "InvalidParams" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"page.url\",\"params\":{\"page\":\"p1\"}}", .{ .id = "7", .code = -32000, .kind = "UnknownHandle" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"context.close\",\"params\":{\"context\":\"p1\"}}", .{ .id = "8", .code = -32000, .kind = "UnknownHandle" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.newContext\",\"params\":{\"browser\":\"\"}}", .{ .id = "9", .code = -32000, .kind = "UnknownHandle" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}", .{ .id = "10", .code = -32000, .kind = "AlreadyInitialized" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"route.decide\",\"params\":{\"request\":\"r1\",\"decision\":{\"abort\":\"Failed\"}}}", .{ .id = "11", .code = -32000, .kind = "UnknownRouteRequest" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"browser.launch\",\"params\":{\"executable\":\"/no/such/browser\"}}", .{ .id = "12", .code = -32000, .kind = "BrowserNotFound" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"browser.launch\",\"params\":{\"timeoutMs\":0}}", .{ .id = "13", .code = -32602, .kind = "InvalidParams" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"shutdown\"}" ++ &long, .{ .id = "null", .code = -32600, .kind = "LineTooLong" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":123456789012345678,\"method\":\"page.fly\"}\r", .{ .id = "123456789012345678", .code = -32601, .kind = "MethodNotFound" } },
    };
    var input: std.ArrayList(u8) = .empty;
    for (cases) |case| {
        try input.appendSlice(arena, case[0]);
        try input.append(arena, '\n');
    }
    try input.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"shutdown\"}");
    const lines = try converse(arena, input.items, .{ .max_line_bytes = 25_000 });
    try testing.expectEqual(cases.len + 1, lines.len);
    for (cases, lines[0..cases.len]) |case, line| try expectError(arena, line, case[1]);
    // Half a line is not acted upon, even when it looks complete.
    try expectError(arena, lines[cases.len], .{ .id = "null", .code = -32700, .kind = "ParseError" });
}

test "nothing works before initialize, and nothing is answered after shutdown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var in: Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"shutdown"}
        \\{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":0}}
        \\{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":99,"client":{"name":"test"}}}
        \\{"jsonrpc":"2.0","id":4,"method":"shutdown","params":{}}
        \\{"jsonrpc":"2.0","id":5,"method":"shutdown"}
        \\
    );
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try serve(testing.allocator, testing.io, &environ, &in, &out.writer, .{});
    const lines = try splitLines(arena, out.written(), 0);
    try testing.expectEqual(4, lines.len);
    try expectError(arena, lines[0], .{ .id = "1", .code = -32000, .kind = "NotInitialized" });
    try expectError(arena, lines[1], .{ .id = "2", .code = -32000, .kind = "UnsupportedProtocol" });
    const result = connection.member(try std.json.parseFromSliceLeaky(Value, arena, lines[2], .{}), "result");
    try testing.expectEqual(PROTOCOL_VERSION, connection.integer(connection.member(result, "protocolVersion")).?);
    try testing.expectEqual(MAX_LINE_BYTES, @as(usize, @intCast(connection.integer(connection.member(connection.member(result, "limits"), "lineBytes")).?)));
    try testing.expectEqual(methodNames().len, connection.member(result, "methods").?.array.items.len);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", lines[3]);
}

test "handles are found by their whole name and are not used again" {
    var table: Table(BrowserEntry, "b") = .{};
    defer table.list.deinit(testing.allocator);
    var entries: [2]BrowserEntry = .{ .{ .browser = undefined }, .{ .browser = undefined } };
    for (&entries) |*entry| {
        try table.reserve(testing.allocator);
        table.add(entry);
    }
    try testing.expectEqual(&entries[1], try table.find("b2"));
    for ([_][]const u8{ "", "b", "2", "b02", "b+2", "b3", "p2", "b2 " }) |handle| try testing.expectError(error.UnknownHandle, table.find(handle));
    table.remove(&entries[1]);
    try testing.expectError(error.UnknownHandle, table.find("b2"));
    table.add(&entries[1]);
    try testing.expectEqual(3, entries[1].number);
}

/// A daemon without a browser, whose route waits.
const Waiting = struct {
    environ: Environ.Map,
    inbox: Inbox = .{},
    out: Io.Writer.Allocating,
    is_stopping: std.atomic.Value(bool) = .init(false),
    entry: PageEntry = .{ .number = 4, .page = undefined, .owner = undefined },
    session: connection.Session = .{ .connection = undefined },
    daemon: Daemon = undefined,
    route: Route = undefined,

    fn init(self: *Waiting, options: Options, timeout_ms: u32) void {
        self.* = .{ .environ = .init(testing.allocator), .out = .init(testing.allocator) };
        self.daemon = .{ .gpa = testing.allocator, .io = testing.io, .environ_map = &self.environ, .inbox = &self.inbox, .out = &self.out.writer, .options = options, .is_stopping = &self.is_stopping, .is_initialized = true };
        self.entry.page = .{ .gpa = testing.allocator, .io = testing.io, .session = &self.session, .timeout_ms = 1, .error_arena = .init(testing.allocator) };
        self.route = .{ .daemon = &self.daemon, .page = &self.entry, .pattern = @constCast("**/api"), .timeout_ms = timeout_ms };
    }

    fn deinit(self: *Waiting) void {
        self.daemon.deinit();
        self.inbox.deinit(testing.allocator);
        self.out.deinit();
        self.environ.deinit();
    }

    fn say(self: *Waiting, line: []const u8) !void {
        try self.inbox.put(testing.allocator, testing.io, .{ .line = try testing.allocator.dupe(u8, line) });
    }

    fn decide(self: *Waiting, arena: Allocator) !network.Decision {
        return Daemon.decide(&self.route, arena, &.{ .url = "http://a/api", .method = "POST", .resource_type = "Fetch", .headers = &.{.{ .name = "A", .value = "b" }}, .post_data = "\xff" });
    }
};

test "a route waits for its decision and keeps the order of everything else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 10_000);
    defer waiting.deinit();
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"page.first\"}");
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"route.decide\",\"params\":{\"request\":\"r9\",\"decision\":{\"abort\":\"Failed\"}}}");
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"route.decide\",\"params\":{\"request\":\"r1\",\"decision\":{\"fulfil\":{}}}}");
    // The browser would refuse these, and nobody would know.
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"route.decide\",\"params\":{\"request\":\"r1\",\"decision\":{\"fulfill\":{\"headers\":[{\"name\":\"a b\",\"value\":\"\"}]}}}}");
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"route.decide\",\"params\":{\"request\":\"r1\",\"decision\":{\"continue\":{\"url\":\"/there\"}}}}");
    try waiting.say("not JSON with route.decide");
    const deep: [10_000]u8 = @splat('[');
    try waiting.say("{\"method\":\"route.decide\",\"params\":" ++ &deep);
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"route.decide\",\"params\":{\"request\":\"r1\",\"decision\":{\"fulfill\":{\"status\":201,\"headers\":[{\"name\":\"X\",\"value\":\"y\"}],\"bodyBase64\":\"aGk=\"}}}}");
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"page.last\"}");
    waiting.inbox.close(testing.io);
    const decision = try waiting.decide(arena);
    try testing.expectEqual(201, decision.fulfill.status);
    try testing.expectEqualStrings("hi", decision.fulfill.body);
    try testing.expectEqualStrings("y", decision.fulfill.headers[0].value);
    try waiting.daemon.run();

    const lines = try splitLines(arena, waiting.out.written(), 0);
    try testing.expectEqual(10, lines.len);
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"route.request","params":{"page":"p4","request":"r1","pattern":"**/api","url":"http://a/api","method":"POST","resourceType":"Fetch","headers":[{"name":"A","value":"b"}],"postData":null,"postDataBase64":"/w=="}}
    , lines[0]);
    try expectError(arena, lines[1], .{ .id = "2", .code = -32000, .kind = "UnknownRouteRequest" });
    try expectError(arena, lines[2], .{ .id = "3", .code = -32602, .kind = "InvalidParams" });
    try expectError(arena, lines[3], .{ .id = "31", .code = -32602, .kind = "InvalidParams" });
    try expectError(arena, lines[4], .{ .id = "32", .code = -32602, .kind = "InvalidParams" });
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", lines[5]);
    try expectError(arena, lines[6], .{ .id = "1", .code = -32601, .kind = "MethodNotFound" });
    try expectError(arena, lines[7], .{ .id = "null", .code = -32700, .kind = "ParseError" });
    try expectError(arena, lines[8], .{ .id = "null", .code = -32700, .kind = "ParseError" });
    try expectError(arena, lines[9], .{ .id = "5", .code = -32601, .kind = "MethodNotFound" });
}

test "a route without a decision is aborted and reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { usize, bool, network.AbortReason, []const u8 }{
        .{ 0, false, .TimedOut, "Timeout" },
        .{ 1, false, .TimedOut, "Timeout" },
        .{ 0, true, .Aborted, "InputEnded" },
        .{ 4, false, .Aborted, "TooManyRequests" },
    }) |case| {
        var waiting: Waiting = undefined;
        waiting.init(.{ .max_deferred = 3 }, 50);
        defer waiting.deinit();
        for (0..case[0]) |_| try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"page.other\"}");
        if (case[1]) waiting.inbox.close(testing.io);
        const decision = try waiting.decide(arena);
        try testing.expectEqual(case[2], decision.abort);
        const lines = try splitLines(arena, waiting.out.written(), 1);
        try testing.expectEqual(1, lines.len);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
            \\{{"jsonrpc":"2.0","method":"route.failed","params":{{"page":"p4","request":"r1","url":"http://a/api","kind":"{s}"}}}}
        , .{case[3]}), lines[0]);
        // Nothing that was set aside is lost.
        waiting.inbox.close(testing.io);
        try waiting.daemon.run();
        try testing.expectEqual(case[0] + 2, (try splitLines(arena, waiting.out.written(), 0)).len);
    }
}

test "a decision is read in any spelling, and the wrong ones before it are not kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 10_000);
    defer waiting.deinit();
    var body: [10_000]u8 = @splat('x');
    for (0..200) |_| {
        var buffer: [11_000]u8 = undefined;
        try waiting.say(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"route.decide\",\"params\":{{\"request\":\"r0\",\"decision\":{{\"fulfill\":{{\"body\":\"{s}\"}}}}}}}}", .{&body}));
    }
    try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":2,\"m\\u0065thod\":\"route\\u002edecide\",\"params\":{\"request\":\"r1\",\"decision\":{\"fulfill\":{\"body\":\"own\"}}}}");
    waiting.inbox.close(testing.io);
    const decision = try waiting.decide(arena_state.allocator());
    try testing.expectEqualStrings("own", decision.fulfill.body);
    try testing.expect(arena_state.queryCapacity() < 100_000);
}

test "a route ends in time, however much the client has to say" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 100);
    defer waiting.deinit();
    const Chatter = struct {
        fn run(own: *Waiting) !void {
            const end = milliseconds(testing.io, 3_000);
            while (!isOver(testing.io, end)) try own.say("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"route.decide\",\"params\":{}}");
        }
    };
    for (0..MAX_QUEUED) |_| try waiting.say("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"route.decide\",\"params\":{}}");
    var task = try testing.io.concurrent(Chatter.run, .{&waiting});
    defer task.cancel(testing.io) catch {};
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectEqual(.TimedOut, (try waiting.decide(arena_state.allocator())).abort);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 2_500);
}

test "a route waits no longer than the request that is worked on" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 10_000);
    defer waiting.deinit();
    waiting.session.deadline = milliseconds(testing.io, 50);
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectEqual(.TimedOut, (try waiting.decide(arena_state.allocator())).abort);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 5_000);
}

test "a line that finds no memory while a route waits ends the daemon" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "page.other", "route.decide" }) |method| {
        var waiting: Waiting = undefined;
        waiting.init(.{}, 10_000);
        defer waiting.deinit();
        try waiting.say(try std.fmt.allocPrint(arena_state.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\"}}", .{method}));
        const gpa = waiting.daemon.gpa;
        defer waiting.daemon.gpa = gpa;
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        waiting.daemon.gpa = failing.allocator();
        try testing.expectError(error.OutOfMemory, waiting.decide(arena_state.allocator()));
        try testing.expect(waiting.daemon.is_over);
    }
}

/// A browser that is only the other end of two pipes, and has an answer to everything.
const FakeBrowser = struct {
    loop: pipe.Loop,
    task: Io.Future(void) = undefined,
    opened: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(u32) = .init(0),
    dialogs: std.atomic.Value(u32) = .init(0),

    fn start(self: *FakeBrowser) !void {
        self.* = .{ .loop = try .init() };
        self.task = try testing.io.concurrent(run, .{self});
    }

    /// After the connection to it is closed.
    fn finish(self: *FakeBrowser) void {
        self.task.await(testing.io);
        self.loop.peer.deinit();
    }

    fn run(self: *FakeBrowser) void {
        self.serve() catch |err| switch (err) {
            // The other side went away.
            error.ConnectionClosed, error.ConnectionResetByPeer, error.BrokenPipe, error.WriteFailed => {},
            else => std.debug.panic("the fake browser: {t}", .{err}),
        };
    }

    fn serve(self: *FakeBrowser) anyerror!void {
        while (true) {
            const text = try self.loop.peer.receive(.none);
            const command = try std.json.parseFromSlice(struct { id: u32, method: []const u8, sessionId: ?[]const u8 = null }, testing.allocator, text, .{ .ignore_unknown_fields = true });
            defer command.deinit();
            const method = command.value.method;
            const own = command.value.sessionId;
            const has_storage = std.mem.find(u8, text, "localStorage") != null;
            var buffer: [256]u8 = undefined;
            const answer = if (std.mem.eql(u8, method, "Target.createTarget"))
                try std.mem.print(&buffer, "\"result\":{{\"targetId\":\"T{d}\"}}", .{self.opened.fetchAdd(1, .acq_rel) + 1})
            else if (std.mem.eql(u8, method, "Target.attachToTarget"))
                try std.mem.print(&buffer, "\"result\":{{\"sessionId\":\"S{d}\"}}", .{self.opened.load(.acquire)})
            else if (std.mem.eql(u8, method, "Page.getFrameTree"))
                "\"result\":{\"frameTree\":{\"frame\":{\"id\":\"F\"}}}"
            else if (std.mem.eql(u8, method, "Page.createIsolatedWorld"))
                "\"result\":{\"executionContextId\":1}"
            else if (std.mem.eql(u8, method, "Network.getAllCookies"))
                "\"result\":{\"cookies\":[]}"
            else if (std.mem.eql(u8, method, "Page.navigate"))
                "\"result\":{\"loaderId\":\"L\"}"
            else if (!std.mem.eql(u8, method, "Runtime.evaluate"))
                "\"result\":{}"
            else if (has_storage)
                "\"result\":{\"result\":{\"value\":{\"origin\":\"null\"}}}"
            else if (std.mem.eql(u8, own.?, "S2"))
                "\"error\":{\"message\":\"not this one\"}"
            else
                "\"result\":{\"result\":{\"value\":\"null\"}}";
            if (std.mem.eql(u8, method, "Target.closeTarget")) _ = self.closed.fetchAdd(1, .acq_rel);
            if (std.mem.eql(u8, method, "Page.handleJavaScriptDialog")) _ = self.dialogs.fetchAdd(1, .acq_rel);
            var line_buffer: [512]u8 = undefined;
            try self.loop.write(if (own) |id|
                try std.mem.print(&line_buffer, "{{\"id\":{d},{s},\"sessionId\":\"{s}\"}}\x00", .{ command.value.id, answer, id })
            else
                try std.mem.print(&line_buffer, "{{\"id\":{d},{s}}}\x00", .{ command.value.id, answer }));
            if (!std.mem.eql(u8, method, "Page.navigate")) continue;
            // This page has something to say all the time, and never that it is loaded.
            const end = milliseconds(testing.io, 3_000);
            while (!isOver(testing.io, end)) try self.loop.write("{\"method\":\"E.e\",\"sessionId\":\"S1\"}\x00");
        }
    }
};

/// A daemon with `b1` and `c1` of a fake browser, whose memory can run out.
const Stand = struct {
    waiting: Waiting,
    failing: testing.FailingAllocator,
    fake: FakeBrowser,

    fn init(self: *Stand) !void {
        self.waiting.init(.{}, 1);
        self.failing = .init(testing.allocator, .{});
        const gpa = self.failing.allocator();
        const d = &self.waiting.daemon;
        d.gpa = gpa;
        try self.fake.start();
        const owner = try gpa.create(BrowserEntry);
        owner.* = .{ .browser = .{
            .gpa = gpa,
            .io = testing.io,
            .process = undefined,
            .profile = &.{},
            .stderr = null,
            .control = try .create(gpa, testing.io, .{ .pipe = .init(gpa, testing.io, self.fake.loop.client.from, self.fake.loop.client.to) }),
            .timeout_ms = 10_000,
        } };
        try d.browsers.reserve(gpa);
        d.browsers.add(owner);
        const context = try gpa.create(ContextEntry);
        context.* = .{ .owner = owner, .context = try owner.browser.defaultContext() };
        try d.contexts.reserve(gpa);
        d.contexts.add(context);
    }

    fn deinit(self: *Stand) void {
        self.waiting.deinit();
        self.fake.finish();
    }

    /// Looks after the pages for some time, or until `has_come` of the fake is more than 0.
    fn pump(self: *Stand, has_come: *std.atomic.Value(u32)) !void {
        const end = milliseconds(testing.io, 10_000);
        while (has_come.load(.acquire) == 0) {
            if (isOver(testing.io, end)) return error.TestNothingCame;
            _ = try self.waiting.daemon.pumpPages();
            try testing.io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};

test "a page that the client never hears of is closed again" {
    // Only its name finds no memory.
    {
        var stand: Stand = undefined;
        try stand.init();
        defer stand.deinit();
        const d = &stand.waiting.daemon;
        try testing.expectError(error.OutOfMemory, methods.@"context.newPage"(d, testing.failing_allocator, .{ .context = "c1" }));
        try testing.expectEqual(0, d.pages.list.items.len);
        try testing.expectEqual(1, stand.fake.closed.load(.acquire));
        try testing.expect(!try d.pumpPages());
    }
    // Every single allocation on the way.
    var count: usize = 0;
    while (true) : (count += 1) {
        errdefer std.debug.print("after {d} allocations\n", .{count});
        var stand: Stand = undefined;
        try stand.init();
        defer stand.deinit();
        const d = &stand.waiting.daemon;
        stand.failing.fail_index = stand.failing.alloc_index + count;
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        const made = methods.@"context.newPage"(d, arena_state.allocator(), .{ .context = "c1" });
        stand.failing.fail_index = std.math.maxInt(usize);
        try testing.expectEqual(@intFromBool(!std.meta.isError(made)), d.pages.list.items.len);
        if (!std.meta.isError(made)) break;
    }
    try testing.expect(count > 10);
}

test "a browser that the client never hears of is closed again" {
    var waiting: Waiting = undefined;
    waiting.init(.{}, 1);
    defer waiting.deinit();
    var peer: websocket.Peer = try .init("");
    defer peer.listener.deinit(testing.io);
    var task = try testing.io.concurrent(websocket.Peer.run, .{&peer});
    defer _ = task.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    const endpoint = try std.mem.print(&buffer, "ws://127.0.0.1:{d}/x", .{peer.port()});
    try testing.expectError(error.OutOfMemory, methods.@"browser.connectOverCDP"(&waiting.daemon, testing.failing_allocator, .{ .endpoint = endpoint }));
    try testing.expectEqual(0, waiting.daemon.browsers.list.items.len);
    // It hears the goodbye.
    try testing.expect((try task.await(testing.io)).len > 0);

    if (@import("builtin").os.tag == .windows) return;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "profiles", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "browser", .data = "#!/bin/sh\nprintf '{\"id\":1,\"result\":{}}\\000' >&4\nexec cat <&3 >/dev/null\n", .flags = .{ .permissions = .executable_file } });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const paths = [_][]const u8{ try std.fs.path.join(testing.allocator, &.{ root, "browser" }), try std.fs.path.join(testing.allocator, &.{ root, "profiles" }) };
    defer for (paths) |path| testing.allocator.free(path);
    try testing.expectError(error.OutOfMemory, methods.@"browser.launch"(&waiting.daemon, testing.failing_allocator, .{ .executable = paths[0], .transport = .pipe, .profileParent = paths[1] }));
    try testing.expectEqual(0, waiting.daemon.browsers.list.items.len);
    var profiles = try tmp.dir.openDir(testing.io, "profiles", .{ .iterate = true });
    defer profiles.close(testing.io);
    var entries = profiles.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));
}

test "a page that failed many times is still looked after, until it is gone" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = &stand.waiting.daemon;
    _ = try methods.@"context.newPage"(d, arena_state.allocator(), .{ .context = "c1" });
    const entry = d.pages.list.items[0];
    for (0..10) |_| try stand.fake.loop.write("{\"method\":\"E.e\",,\"sessionId\":\"S1\"}\x00");
    try stand.fake.loop.write("{\"method\":\"Page.javascriptDialogOpening\",\"sessionId\":\"S1\"}\x00");
    // It is left alone for longer each time, and not looked at all the time.
    for ([_]u32{ 10, 20, 40, 80 }) |pause_ms| {
        try testing.expect(!try d.pumpPages());
        try testing.expectEqual(pause_ms, entry.pause_ms);
        try testing.expect(!try d.pumpPages());
        try testing.expectEqual(pause_ms, entry.pause_ms);
        // A sleep can end before the clock says so.
        while (!isOver(testing.io, entry.paused_until.?)) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try stand.pump(&stand.fake.dialogs);
    try testing.expectEqual(0, entry.pause_ms);

    // A request for the page ends the pause.
    entry.pause(testing.io);
    _ = try d.use("p1", null);
    try testing.expectEqual(null, entry.paused_until);

    try stand.fake.loop.write("{\"method\":\"Inspector.targetCrashed\",\"sessionId\":\"S1\"}\x00");
    for (0..1000) |_| {
        _ = try d.pumpPages();
        if (entry.is_gone) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestPageStillThere;
}

test "a context does without its pages that crashed, and hides no other error" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = &stand.waiting.daemon;
    _ = try methods.@"context.newPage"(d, arena, .{ .context = "c1" });
    _ = try methods.@"context.storageState"(d, arena, .{ .context = "c1" });
    try testing.expectEqual(1, stand.fake.opened.load(.acquire));

    // The second page refuses to say where it is.
    _ = try methods.@"context.newPage"(d, arena, .{ .context = "c1" });
    try testing.expectError(error.BrowserRefused, methods.@"context.storageState"(d, arena, .{ .context = "c1" }));
    try testing.expectEqualStrings("not this one", d.detail);

    // Nobody knows yet that both have crashed.
    for ([_][]const u8{ "S1", "S2" }) |session| {
        var buffer: [96]u8 = undefined;
        try stand.fake.loop.write(try std.mem.print(&buffer, "{{\"method\":\"Inspector.targetCrashed\",\"sessionId\":\"{s}\"}}\x00", .{session}));
    }
    for (0..2) |_| {
        try testing.expectEqual(0, (try methods.@"context.cookies"(d, arena, .{ .context = "c1" })).cookies.len);
        _ = try methods.@"context.storageState"(d, arena, .{ .context = "c1" });
    }
    // A tab of its own each time, which is closed again.
    try testing.expectEqual(2 + 4, stand.fake.opened.load(.acquire));
    try testing.expectEqual(4, stand.fake.closed.load(.acquire));
}

test "a page that never stops talking does not hold up a request for longer than its limit" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = &stand.waiting.daemon;
    _ = try methods.@"context.newPage"(d, arena_state.allocator(), .{ .context = "c1" });
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.Timeout, methods.@"page.goto"(d, arena_state.allocator(), .{ .page = "p1", .url = "http://a/", .timeoutMs = 200 }));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 2_500);
}

test "nobody is asked about a page that is being closed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 10_000);
    defer waiting.deinit();
    waiting.entry.is_closing = true;
    try testing.expectEqual(.Aborted, (try waiting.decide(arena_state.allocator())).abort);
    try testing.expectEqualStrings("", waiting.out.written());
}

test "a full inbox makes the reader wait, and a signal ends it at once" {
    var inbox: Inbox = .{};
    defer inbox.deinit(testing.allocator);
    for (0..MAX_QUEUED) |_| try inbox.put(testing.allocator, testing.io, .oversized);
    const Task = struct {
        fn run(own: *Inbox, is_done: *Io.Event) !void {
            defer is_done.set(testing.io);
            try own.put(testing.allocator, testing.io, .cut_off);
        }
    };
    var is_done: Io.Event = .unset;
    var task = try testing.io.concurrent(Task.run, .{ &inbox, &is_done });
    defer task.cancel(testing.io) catch {};
    try testing.expectError(error.Timeout, is_done.waitTimeout(testing.io, milliseconds(testing.io, 50)));
    for (0..MAX_QUEUED) |_| try testing.expectEqual(.oversized, std.meta.activeTag(try inbox.take(testing.io, .none)));
    try testing.expectEqual(.cut_off, std.meta.activeTag(try inbox.take(testing.io, .none)));
    try testing.expectError(error.Timeout, inbox.take(testing.io, milliseconds(testing.io, 1)));
    inbox.close(testing.io);
    try testing.expectError(error.Closed, inbox.take(testing.io, .none));
}

test "locators and scripts are checked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var waiting: Waiting = undefined;
    waiting.init(.{}, 1);
    defer waiting.deinit();
    const daemon = &waiting.daemon;
    const save = try daemon.toLocator(&waiting.entry.page, .{ .role = "button", .name = "Save", .exact = true, .nth = 0 });
    try testing.expectEqualDeep(locators.Selector{ .role = .{ .role = "button", .options = .{ .name = "Save", .exact = true } } }, save.selector);
    try testing.expectEqual(0, save.pick.nth);
    try testing.expectEqual(.only, std.meta.activeTag((try daemon.toLocator(&waiting.entry.page, .{ .label = "Name" })).pick));
    for ([_]LocatorParams{
        .{},
        .{ .css = "a", .text = "b" },
        .{ .css = "a", .name = "b" },
        .{ .css = "a", .exact = true },
        .{ .testId = "a", .exact = false },
        .{ .css = "a", .first = true, .nth = 1 },
        .{ .css = "a", .first = true, .last = true },
    }) |wrong| try testing.expectError(error.InvalidParams, daemon.toLocator(&waiting.entry.page, wrong));

    try testing.expectEqualStrings("1 + 1", try daemon.toScript(arena, "1 + 1", null, null));
    try testing.expectEqualStrings("(() => 1 // one\n)()", try daemon.toScript(arena, null, "() => 1 // one", null));
    try testing.expectEqualStrings("(f\n)(JSON.parse(\"\\\"a\\\"\"))", try daemon.toScript(arena, null, "f", .{ .string = "a" }));
    try testing.expectError(error.InvalidParams, daemon.toScript(arena, "1", null, .null));
    try testing.expectError(error.InvalidParams, daemon.toScript(arena, "1", "f", null));
    try testing.expectError(error.InvalidParams, daemon.toScript(arena, null, null, null));
}

test "errors have names that stay" {
    try testing.expectEqualStrings("Timeout", kindOf(error.Timeout));
    try testing.expectEqualStrings("ConnectionClosed", kindOf(error.ConnectionResetByPeer));
    try testing.expectEqualStrings("Other", kindOf(error.FileNotFound));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("a?b", try validText(arena_state.allocator(), "a\xe2b"));
    try testing.expectEqualStrings("é", try validText(arena_state.allocator(), "é"));
}
