//! Commands and events of the Chrome DevTools Protocol. One connection serves the
//! browser and all its pages, each of which is a session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const hub = @import("hub.zig");
const pipe = @import("pipe.zig");
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;
const isOver = websocket.isOver;

/// Longest text kept about a failure. A script can throw one of any length.
pub const MAX_PROBLEM_BYTES: usize = 64 * 1024;
/// Most events kept for a session while others are served, in number and in bytes.
/// The last quarter of both is only for `essential` events.
pub const MAX_QUEUED_EVENTS: usize = 4096;
pub const MAX_QUEUED_BYTES: usize = 16 * 1024 * 1024;
/// Most messages that one `pump` handles.
const MAX_PUMPED: usize = 1024;
/// Longest wait for the browser to take a command that nobody waits for.
pub const POST_MS: u32 = 5_000;
/// How often the browser is asked to remove a context that it does not want to remove, and how
/// long to wait before it is asked again.
pub const MAX_REFUSALS: usize = 3;
pub const REFUSAL_PAUSE_MS: u32 = 100;

/// Events without which a page would wait for something that never comes, or
/// something in the browser would wait for an answer that never comes.
pub const essential = std.StaticStringMap(void).initComptime(.{
    .{"Fetch.authRequired"},
    .{"Fetch.requestPaused"},
    .{"Inspector.targetCrashed"},
    .{"Page.frameNavigated"},
    .{"Page.javascriptDialogOpening"},
    .{"Page.lifecycleEvent"},
    // What a page hears from a session of its own.
    .{"Target.attachedToTarget"},
    .{"Target.detachedFromTarget"},
    .{"Target.receivedMessageFromTarget"},
});

pub const Transport = union(enum) {
    websocket: websocket.Client,
    pipe: pipe.Client,
    /// One pipe that several connections share, each from a task of its own.
    hub: *hub.Port,

    fn send(self: *Transport, command: hub.Command, timeout: Io.Timeout) !void {
        switch (self.*) {
            .websocket => |*client| try client.send(.text, command.text, timeout),
            .pipe => |*client| try client.send(command.text, timeout),
            .hub => |port| try port.send(command, timeout),
        }
    }

    fn isClosed(self: *const Transport) bool {
        return switch (self.*) {
            .hub => |port| port.isClosed(),
            inline else => |*client| client.is_closed,
        };
    }

    /// The id for the command after the one with `last`. All that share a pipe take theirs
    /// from the same row.
    fn nextId(self: *Transport, last: u32) u32 {
        return if (self.* == .hub) self.hub.nextId() else last + 1;
    }

    /// Valid until the next call.
    fn receive(self: *Transport, timeout: Io.Timeout) ![]const u8 {
        return switch (self.*) {
            .websocket => |*client| (try client.receive(timeout)).bytes,
            .pipe => |*client| client.receive(timeout),
            .hub => |port| port.receive(timeout),
        };
    }

    pub fn deinit(self: *Transport) void {
        switch (self.*) {
            .hub => |port| port.deinit(),
            inline else => |*client| client.deinit(),
        }
    }
};

/// The code of the browser for a session that it does not know, or not any more.
const SESSION_NOT_FOUND = -32001;

/// Something that a command makes in the browser. When the reply comes after
/// nobody waits any more, it is removed again.
pub const Made = enum { context, target };

/// For one task at a time. Lives on the heap, so that its sessions can be moved
/// about freely.
pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    transport: Transport,
    is_closed: bool = false,
    last_id: u32 = 0,
    /// Commands that someone waits for or is going to, by id. Others are not here,
    /// so that their replies are let go of at once.
    pending: std.array_hash_map.Auto(u32, Pending) = .empty,
    /// Sessions of pages. `root` is not among them.
    sessions: std.ArrayList(*Session) = .empty,
    /// The browser itself. Its events are not kept.
    root: Session,

    const Pending = struct {
        session: *Session,
        state: union(enum) {
            waiting,
            abandoned: Made,
            /// The whole message.
            answered: []u8,
            /// What to send if the browser refuses.
            guarded: struct { method: []const u8, params: []u8 },
        } = .waiting,

        fn deinit(self: Pending, gpa: Allocator) void {
            switch (self.state) {
                .answered => |bytes| gpa.free(bytes),
                .guarded => |instead| gpa.free(instead.params),
                .waiting, .abandoned => {},
            }
        }
    };

    /// Takes over the transport, unless it fails.
    pub fn create(gpa: Allocator, io: Io, transport: Transport) Allocator.Error!*Connection {
        const self = try gpa.create(Connection);
        self.* = .{ .gpa = gpa, .io = io, .transport = transport, .root = .{ .connection = self } };
        return self;
    }

    /// All sessions of pages must be over.
    pub fn destroy(self: *Connection) void {
        std.debug.assert(self.sessions.items.len == 0);
        const gpa = self.gpa;
        self.transport.deinit();
        for (self.pending.values()) |pending| pending.deinit(gpa);
        self.pending.deinit(gpa);
        self.sessions.deinit(gpa);
        self.root.free();
        gpa.destroy(self);
    }

    /// Whether nothing can be sent any more, as far as is known.
    pub fn isClosed(self: *const Connection) bool {
        return self.is_closed or self.transport.isClosed();
    }

    /// Starts to debug a target, such as a page. End it with `detach`.
    pub fn attach(self: *Connection, target: []const u8, timeout: Io.Timeout) !*Session {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), "Target.attachToTarget", .{ .targetId = target, .flatten = true }, timeout, {});
        return self.addSession(string(member(reply, "sessionId")) orelse return error.UnexpectedReply, target);
    }

    fn addSession(self: *Connection, id: []const u8, target: []const u8) Allocator.Error!*Session {
        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        session.* = .{ .connection = self };
        errdefer session.free();
        session.id = try self.gpa.dupe(u8, id);
        session.target = try self.gpa.dupe(u8, target);
        try self.sessions.append(self.gpa, session);
        return session;
    }

    /// Forgets a session with all that was meant for it. What the browser still
    /// sends for it is let go of.
    pub fn detach(self: *Connection, session: *Session) void {
        _ = self.sessions.swapRemove(std.mem.findScalar(*Session, self.sessions.items, session).?);
        var index = self.pending.count();
        while (index > 0) {
            index -= 1;
            const pending = self.pending.values()[index];
            if (pending.session != session) continue;
            pending.deinit(self.gpa);
            self.pending.swapRemoveAt(index);
        }
        session.free();
        self.gpa.destroy(session);
    }

    /// As `Session.call`, for the browser itself.
    pub fn call(self: *Connection, arena: Allocator, method: []const u8, params: anytype, timeout: Io.Timeout, listener: anytype) !Value {
        return self.root.call(arena, method, params, timeout, listener);
    }

    /// As `call`, for a command that makes something. If that is only there after
    /// `error.Timeout`, it is removed again.
    pub fn callToMake(self: *Connection, arena: Allocator, made: Made, method: []const u8, params: anytype, timeout: Io.Timeout) !Value {
        const id = try self.root.send(method, params, timeout);
        return self.root.waitOnly(arena, id, timeout, {}) catch |err| {
            const is_late = err == error.Timeout or err == error.Canceled;
            if (is_late) self.pending.getPtr(id).?.state = .{ .abandoned = made } else self.forget(id);
            return err;
        };
    }

    /// Removes what a command has made, and waits for that.
    pub fn remove(self: *Connection, made: Made, id: []const u8, timeout: Io.Timeout) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        _ = try switch (made) {
            .context => self.call(arena_state.allocator(), "Target.disposeBrowserContext", .{ .browserContextId = id }, timeout, {}),
            .target => self.call(arena_state.allocator(), "Target.closeTarget", .{ .targetId = id }, timeout, {}),
        };
    }

    /// Removes a context, and asks again when the browser refuses. Returns whether it is known
    /// to be gone. With a hub that goes on asking when this has returned.
    pub fn dispose(self: *Connection, context: []const u8, timeout: Io.Timeout) bool {
        const deadline = timeout.toDeadline(self.io);
        var refusals: usize = 0;
        while (true) {
            self.remove(.context, context, deadline) catch |err| {
                // Then the browser has let go of it by itself, or is about to.
                if (err == error.ConnectionClosed) return true;
                if (err != error.BrowserRefused) return false;
                if (isNoContext(self.root.problem)) return true;
                refusals += 1;
                if (self.transport == .hub or refusals == MAX_REFUSALS or isOver(self.io, deadline)) return false;
                self.io.sleep(.fromMilliseconds(REFUSAL_PAUSE_MS), .awake) catch return false;
                continue;
            };
            return true;
        }
    }

    /// Waits until everything is removed that was made too late.
    pub fn settle(self: *Connection, timeout: Io.Timeout) void {
        var has_waited = false;
        while (for (self.pending.values()) |pending| {
            if (pending.state == .abandoned) break true;
        } else false) {
            if (has_waited and isOver(self.io, timeout)) return;
            has_waited = true;
            _ = self.receive(&self.root, timeout, {}) catch return;
        }
        if (!has_waited) return;
        // The browser has read all that was sent once it answers this.
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        _ = self.call(arena_state.allocator(), "Browser.getVersion", struct {}{}, timeout, {}) catch return;
    }

    /// Removes a command. Its reply is let go of.
    pub fn forget(self: *Connection, id: u32) void {
        const entry = self.pending.fetchSwapRemove(id) orelse return;
        entry.value.deinit(self.gpa);
    }

    fn takeReply(self: *Connection, id: u32) ?[]u8 {
        const pending = self.pending.get(id) orelse return null;
        if (pending.state != .answered) return null;
        _ = self.pending.swapRemove(id);
        return pending.state.answered;
    }

    /// Reads one message and puts it where it belongs. Events of `served` go to
    /// `listener` at once. Returns whether it was one of these.
    fn receive(self: *Connection, served: *Session, timeout: Io.Timeout, listener: anytype) !bool {
        if (self.is_closed) return error.ConnectionClosed;
        if (self.transport == .hub) self.noteLosses(self.transport.hub);
        const bytes = self.transport.receive(timeout) catch |err| switch (err) {
            error.Timeout, error.Canceled, error.OutOfMemory => |e| return e,
            error.ConnectionResetByPeer, error.ConnectionClosed => {
                self.is_closed = true;
                return error.ConnectionClosed;
            },
            // Where the next message starts is not known.
            else => |e| {
                self.is_closed = true;
                return e;
            },
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const own = withoutSurrogates(arena, bytes) catch |err| return self.fail(err);
        const head = parse(Head, arena, own) catch |err| {
            // What is wrong with one page is not told to another one.
            const owner = if (err == error.UnexpectedReply) self.findOwner(own) else null;
            if (owner == null or owner == served) return self.fail(err);
            owner.?.lose(true);
            return false;
        };
        const session = self.find(head.sessionId) orelse return false;
        if (session != served or head.id != null) {
            self.keep(arena, session, head, own) catch |err| {
                if (err != error.UnexpectedReply or session == served) return self.fail(err);
                session.lose(true);
            };
            return false;
        }
        const method = head.method orelse return error.UnexpectedReply;
        const message = parseCopy(arena, own) catch |err| {
            // The event is gone, and this error alone does not say that to the next call.
            session.lose(essential.has(method));
            return if (isEnd(method)) self.fail(err) else err;
        };
        const params = member(message, "params");
        self.noteEnd(session, method, params);
        if (@TypeOf(listener) != void) try listener.onEvent(method, params);
        return true;
    }

    /// Events that found no room in the hub are lost for their sessions.
    fn noteLosses(self: *Connection, port: *hub.Port) void {
        if (!port.hasNewLoss()) return;
        for (self.sessions.items) |session| {
            const loss = port.takeLoss(session.id) orelse continue;
            session.events_dropped += loss.count;
            if (loss.is_essential) session.has_lost = true;
        }
    }

    /// Puts a reply, or an event of a session that is not served, where it belongs.
    fn keep(self: *Connection, arena: Allocator, session: *Session, head: Head, bytes: []const u8) !void {
        if (head.id) |id| return self.keepReply(arena, session, id, bytes);
        const method = head.method orelse return error.UnexpectedReply;
        if (isEnd(method)) self.noteEnd(session, method, member(try parse(Value, arena, bytes), "params"));
        if (session != &self.root) session.keepEvent(method, bytes);
    }

    fn findOwner(self: *Connection, bytes: []const u8) ?*Session {
        return self.find(lastSessionId(bytes) orelse return null);
    }

    /// Without memory a message is lost, and whoever it was for would wait in vain. So
    /// that is the end of the connection.
    fn fail(self: *Connection, err: anytype) @TypeOf(err) {
        if (err == error.OutOfMemory) self.is_closed = true;
        return err;
    }

    /// The parts that say where a message belongs. The others are only skipped.
    const Head = struct {
        id: ?u32 = null,
        method: ?[]const u8 = null,
        sessionId: ?[]const u8 = null,
    };

    fn find(self: *Connection, id: ?[]const u8) ?*Session {
        const own = id orelse return &self.root;
        for (self.sessions.items) |session| if (std.mem.eql(u8, session.id, own)) return session;
        return null;
    }

    fn keepReply(self: *Connection, arena: Allocator, session: *Session, id: u32, bytes: []const u8) !void {
        const pending = self.pending.getPtr(id) orelse {
            const refusal = member(try parse(Value, arena, bytes), "error") orelse return;
            return session.noteFailure(refusal);
        };
        if (pending.session != session) {
            // It is the answer to something else, unless the browser itself says that it
            // does not know the session any more.
            const refusal = member(try parse(Value, arena, bytes), "error");
            if (session != &self.root or integer(member(refusal, "code")) != SESSION_NOT_FOUND) return;
            pending.session.end(.closed);
        }
        switch (pending.state) {
            .waiting => {
                // Not in one step, which may set the tag before there is a copy.
                const own = try self.gpa.dupe(u8, bytes);
                pending.state = .{ .answered = own };
            },
            .answered => return error.UnexpectedReply,
            .guarded => |instead| {
                const refusal = member(try parse(Value, arena, bytes), "error");
                defer self.forget(id);
                if (refusal == null) return;
                const own = pending.session;
                try own.noteFailure(refusal);
                own.post(instead.method, Raw{ .text = instead.params }) catch |err| switch (err) {
                    // Then there is nothing left that waits for it.
                    error.PageCrashed, error.PageClosed => {},
                    else => |e| return e,
                };
            },
            .abandoned => |made| {
                self.forget(id);
                const result = member(try parse(Value, arena, bytes), "result");
                switch (made) {
                    .context => if (string(member(result, "browserContextId"))) |own| {
                        const params = .{ .browserContextId = own };
                        // A hub asks again by itself.
                        if (self.transport == .hub) try self.root.post("Target.disposeBrowserContext", params) else try self.root.postOr("Target.disposeBrowserContext", params, "Target.disposeBrowserContext", params);
                    },
                    .target => if (string(member(result, "targetId"))) |own| try self.root.post("Target.closeTarget", .{ .targetId = own }),
                }
            },
        }
    }

    /// Takes note of sessions that are over, because the browser does not answer
    /// what they were asked before.
    fn noteEnd(self: *Connection, session: *Session, method: []const u8, params: ?Value) void {
        switch (std.meta.stringToEnum(End, method) orelse return) {
            .@"Inspector.targetCrashed" => session.end(.crashed),
            .@"Inspector.detached" => session.end(.closed),
            .@"Target.targetCrashed" => {
                const target = string(member(params, "targetId")) orelse return;
                for (self.sessions.items) |own| if (std.mem.eql(u8, own.target, target)) own.end(.crashed);
            },
            .@"Target.detachedFromTarget" => {
                const own = self.find(string(member(params, "sessionId")) orelse return) orelse return;
                own.end(.closed);
            },
        }
    }
};

/// Whether the browser says that there is no such context, or not any more.
pub fn isNoContext(problem: []const u8) bool {
    return std.mem.startsWith(u8, problem, "Failed to find context");
}

const End = enum { @"Inspector.targetCrashed", @"Inspector.detached", @"Target.targetCrashed", @"Target.detachedFromTarget" };

/// Whether an event may say that a session is over.
pub fn isEnd(method: []const u8) bool {
    return std.meta.stringToEnum(End, method) != null;
}

/// The session of a message that cannot be read as a whole. The browser writes it
/// last, and text in a message never looks like this, because its quotes are escaped.
pub fn lastSessionId(bytes: []const u8) ?[]const u8 {
    const key = "\"sessionId\":\"";
    const at = std.mem.findLast(u8, bytes, key) orelse return null;
    const rest = bytes[at + key.len ..];
    return rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return null];
}

/// One conversation on a connection: with a page, or with the browser itself.
///
/// While another session is served, events are kept for later. When there are too
/// many, new ones are dropped and counted in `events_dropped`: first those that
/// only tell something, such as console messages. If one is dropped that a page
/// cannot do without, such as a paused request, the next wait fails with
/// `error.EventsLost` instead of waiting for what does not come.
pub const Session = struct {
    connection: *Connection,
    /// Empty for the browser.
    id: []u8 = &.{},
    target: []u8 = &.{},
    state: enum { open, crashed, closed } = .open,
    /// When whatever the session is used for has to be done. Events that were kept go on
    /// waiting from then on, so that those that take long do not add up.
    deadline: Io.Timeout = .none,
    /// What was said about the last call that failed.
    problem: []u8 = &.{},
    /// The number that the browser gave for that, if it was the browser.
    problem_code: ?i64 = null,
    /// Whole messages, oldest first.
    queue: std.Deque([]u8) = .empty,
    queued_bytes: usize = 0,
    events_dropped: usize = 0,
    /// Whether an essential event was dropped, and nobody was told yet.
    has_lost: bool = false,
    /// Commands that failed while nobody waited for them, such as those of `post`.
    failures_unheard: usize = 0,
    last_unheard: []u8 = &.{},

    fn free(self: *Session) void {
        const gpa = self.connection.gpa;
        while (self.queue.popFront()) |bytes| gpa.free(bytes);
        self.queue.deinit(gpa);
        for ([_][]u8{ self.id, self.target, self.problem, self.last_unheard }) |text| gpa.free(text);
        self.* = undefined;
    }

    fn assertInvariants(self: *const Session) void {
        std.debug.assert(self.queue.len <= MAX_QUEUED_EVENTS and self.queued_bytes <= MAX_QUEUED_BYTES);
        std.debug.assert(self.queue.len > 0 or self.queued_bytes == 0);
        std.debug.assert(!self.has_lost or self.events_dropped > 0);
    }

    pub fn setProblem(self: *Session, text: []const u8) Allocator.Error!void {
        try self.setText(&self.problem, text);
        self.problem_code = null;
    }

    fn setText(self: *Session, to: *[]u8, text: []const u8) Allocator.Error!void {
        const gpa = self.connection.gpa;
        const own = try gpa.dupe(u8, text[0..@min(text.len, MAX_PROBLEM_BYTES)]);
        gpa.free(to.*);
        to.* = own;
    }

    fn noteFailure(self: *Session, refusal: ?Value) Allocator.Error!void {
        self.failures_unheard += 1;
        try self.setText(&self.last_unheard, string(member(refusal, "message")) orelse "no reason given");
    }

    fn end(self: *Session, state: @FieldType(Session, "state")) void {
        if (self.state == .open) self.state = state;
    }

    fn check(self: *const Session) error{ PageCrashed, PageClosed }!void {
        switch (self.state) {
            .open => {},
            .crashed => return error.PageCrashed,
            .closed => return error.PageClosed,
        }
    }

    /// Sends a command without waiting for the reply. If it fails, that is counted
    /// in `failures_unheard`, with the reason in `last_unheard`.
    pub fn post(self: *Session, method: []const u8, params: anytype) !void {
        _ = try self.writeUnheard(method, params);
    }

    /// As `post`. If the browser refuses the command, sends another one instead as soon
    /// as the refusal is read, whichever session is served then.
    pub fn postOr(self: *Session, method: []const u8, params: anytype, comptime other_method: []const u8, other_params: anytype) !void {
        const gpa = self.connection.gpa;
        try self.connection.pending.ensureUnusedCapacity(gpa, 1);
        const other = try std.json.Stringify.valueAlloc(gpa, other_params, .{ .emit_null_optional_fields = false });
        errdefer gpa.free(other);
        const id = try self.writeUnheard(method, params);
        self.connection.pending.putAssumeCapacityNoClobber(id, .{ .session = self, .state = .{ .guarded = .{ .method = other_method, .params = other } } });
    }

    fn writeUnheard(self: *Session, method: []const u8, params: anytype) !u32 {
        return self.write(method, params, milliseconds(self.connection.io, POST_MS)) catch |err| {
            if (err != error.Timeout) return err;
            // Nobody would send it again, and something in the browser may need it.
            self.connection.is_closed = true;
            return error.ConnectionClosed;
        };
    }

    /// Sends a command, and returns its id for `wait`, which has to follow.
    /// Several may be on their way, and be waited for in any order.
    pub fn send(self: *Session, method: []const u8, params: anytype, timeout: Io.Timeout) !u32 {
        try self.connection.pending.ensureUnusedCapacity(self.connection.gpa, 1);
        const id = try self.write(method, params, timeout);
        self.connection.pending.putAssumeCapacityNoClobber(id, .{ .session = self });
        return id;
    }

    fn write(self: *Session, method: []const u8, params: anytype, timeout: Io.Timeout) !u32 {
        try self.check();
        const connection = self.connection;
        if (connection.is_closed) return error.ConnectionClosed;
        connection.last_id = connection.transport.nextId(connection.last_id);
        const command = try std.json.Stringify.valueAlloc(connection.gpa, .{
            .id = connection.last_id,
            .method = method,
            .params = params,
            .sessionId = if (self.id.len > 0) self.id else null,
        }, .{ .emit_null_optional_fields = false });
        defer connection.gpa.free(command);
        connection.transport.send(.{ .id = connection.last_id, .method = method, .session = self.id, .text = command }, timeout) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Timeout => |e| {
                connection.is_closed = connection.transport.isClosed();
                try self.setProblem("the browser does not read what it is sent");
                return e;
            },
            // It may have been sent in part.
            else => |e| {
                // But not to a hub, where nobody is stopped in the middle of a message.
                if (e != error.Canceled or connection.transport != .hub) connection.is_closed = true;
                return if (e == error.Canceled) error.Canceled else error.ConnectionClosed;
            },
        };
        return connection.last_id;
    }

    /// Waits for the result of a command, which lives in `arena`. Events of this
    /// session that come first go to `listener.onEvent`, unless it is `{}`.
    /// After an error the reply is let go of.
    pub fn wait(self: *Session, arena: Allocator, id: u32, timeout: Io.Timeout, listener: anytype) !Value {
        errdefer self.connection.forget(id);
        return self.waitOnly(arena, id, timeout, listener);
    }

    /// As `wait`, but after an error the command stays, so that it can be waited for again
    /// or has to be let go of with `Connection.forget`.
    pub fn waitOnly(self: *Session, arena: Allocator, id: u32, timeout: Io.Timeout, listener: anytype) !Value {
        // Others may have so much to say that something always comes in time.
        const deadline = timeout.toDeadline(self.connection.io);
        var has_read = false;
        while (true) : (has_read = true) {
            _ = try self.deliver(deadline, listener);
            // The reply came after them.
            if (self.queue.len > 0) return error.Timeout;
            if (self.connection.takeReply(id)) |bytes| {
                defer self.connection.gpa.free(bytes);
                const reply = try parseCopy(arena, bytes);
                if (member(reply, "error")) |refusal| {
                    try self.setProblem(string(member(refusal, "message")) orelse "no reason given");
                    self.problem_code = integer(member(refusal, "code"));
                    try self.check();
                    return error.BrowserRefused;
                }
                return member(reply, "result") orelse error.UnexpectedReply;
            }
            try self.check();
            // What is already here is read without looking at the time.
            if (has_read and isOver(self.connection.io, deadline)) return error.Timeout;
            _ = try self.connection.receive(self, deadline, listener);
        }
    }

    /// Sends a command and waits for its result, as `wait` does. Events that were
    /// kept come first, and nothing is sent when one of them is an error.
    pub fn call(self: *Session, arena: Allocator, method: []const u8, params: anytype, timeout: Io.Timeout, listener: anytype) !Value {
        const deadline = timeout.toDeadline(self.connection.io);
        return self.wait(arena, try self.begin(method, params, deadline, listener), deadline, listener);
    }

    /// The first half of `call`: returns the id for `wait` or `waitOnly`.
    pub fn begin(self: *Session, method: []const u8, params: anytype, timeout: Io.Timeout, listener: anytype) !u32 {
        const deadline = timeout.toDeadline(self.connection.io);
        _ = try self.deliver(deadline, listener);
        if (self.queue.len > 0) return error.Timeout;
        return self.send(method, params, deadline);
    }

    /// Hands events to `listener`, and waits for some if there are none. There may be
    /// some each time, so that who calls it again and again has to look at the time.
    pub fn step(self: *Session, timeout: Io.Timeout, listener: anytype) !void {
        const deadline = timeout.toDeadline(self.connection.io);
        if (try self.deliver(deadline, listener) > 0) return;
        if (self.queue.len > 0) return error.Timeout;
        try self.check();
        _ = try self.connection.receive(self, deadline, listener);
    }

    /// Hands what is already there to `listener`. Only if that is no event of this
    /// session, waits for one until the time is up. Returns whether there was any.
    pub fn pump(self: *Session, timeout: Io.Timeout, listener: anytype) !bool {
        const deadline = timeout.toDeadline(self.connection.io);
        var count = try self.deliver(.none, listener);
        // Those that are left come before any new one.
        if (self.queue.len > 0) return true;
        var reads: usize = 0;
        while (true) : (reads += 1) {
            try self.check();
            // Others may have so much to say that reading never has to wait.
            if (reads >= MAX_PUMPED and (count > 0 or isOver(self.connection.io, deadline))) break;
            const until = if (count > 0) milliseconds(self.connection.io, 0) else deadline;
            const has_event = self.connection.receive(self, until, listener) catch |err| switch (err) {
                error.Timeout => break,
                // The next call says it again.
                error.ConnectionClosed => |e| if (count > 0) break else return e,
                else => |e| return e,
            };
            if (has_event) count += 1;
        }
        return count > 0;
    }

    /// Hands over the events that were kept, and returns how many. The rest stays when the
    /// time is up.
    fn deliver(self: *Session, timeout: Io.Timeout, listener: anytype) !usize {
        defer self.assertInvariants();
        const connection = self.connection;
        const gpa = connection.gpa;
        var count: usize = 0;
        while (self.queue.front()) |bytes| : (count += 1) {
            if (isOver(connection.io, timeout) or isOver(connection.io, self.deadline)) return count;
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const message: Value = if (@TypeOf(listener) == void) .null else parse(Value, arena_state.allocator(), bytes) catch |err| message: {
                // It stays for when there is memory again.
                if (err == error.OutOfMemory) return err;
                break :message .null;
            };
            _ = self.queue.popFront();
            defer gpa.free(bytes);
            self.queued_bytes -= bytes.len;
            if (@TypeOf(listener) == void) continue;
            if (message == .null) {
                self.lose(true);
                continue;
            }
            try listener.onEvent(string(member(message, "method")).?, member(message, "params"));
        }
        if (self.has_lost) {
            self.has_lost = false;
            var buffer: [96]u8 = undefined;
            try self.setProblem(std.mem.print(&buffer, "{d} events were dropped while other pages were served", .{self.events_dropped}) catch unreachable);
            return error.EventsLost;
        }
        return count;
    }

    /// Without memory for it, the event is dropped.
    fn keepEvent(self: *Session, method: []const u8, bytes: []const u8) void {
        defer self.assertInvariants();
        const is_essential = essential.has(method);
        const max_events = if (is_essential) MAX_QUEUED_EVENTS else MAX_QUEUED_EVENTS / 4 * 3;
        const max_bytes = if (is_essential) MAX_QUEUED_BYTES else MAX_QUEUED_BYTES / 4 * 3;
        const has_room = self.queue.len < max_events and self.queued_bytes + bytes.len <= max_bytes;
        if (has_room) if (self.enqueue(bytes)) return else |_| {};
        self.lose(is_essential);
    }

    /// Counts an event that nobody gets. Those of the browser itself are not kept anyway.
    fn lose(self: *Session, is_essential: bool) void {
        self.events_dropped += 1;
        if (is_essential and self != &self.connection.root) self.has_lost = true;
    }

    fn enqueue(self: *Session, bytes: []const u8) Allocator.Error!void {
        const gpa = self.connection.gpa;
        const own = try gpa.dupe(u8, bytes);
        errdefer gpa.free(own);
        try self.queue.pushBack(gpa, own);
        self.queued_bytes += own.len;
    }
};

/// JSON that is already text.
pub const Raw = struct {
    text: []const u8,

    pub fn jsonStringify(self: Raw, writer: anytype) !void {
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.text);
        writer.endWriteRaw();
    }
};

/// The message with U+FFFD for each half of a character that JavaScript can have alone
/// in a string, such as `"\ud83d"`. The browser passes them on, and the JSON parser takes
/// the whole message for wrong. Only copied when there are any.
pub fn withoutSurrogates(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var own: ?[]u8 = null;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, at, '\\')) |start| {
        const unit = unitAt(bytes, start) orelse {
            // Another escape, and a backslash in it begins none.
            at = start + 2;
            continue;
        };
        at = start + 6;
        if (!std.unicode.utf16IsHighSurrogate(unit) and !std.unicode.utf16IsLowSurrogate(unit)) continue;
        if (std.unicode.utf16IsHighSurrogate(unit)) if (unitAt(bytes, at)) |next| if (std.unicode.utf16IsLowSurrogate(next)) {
            at += 6;
            continue;
        };
        if (own == null) own = try arena.dupe(u8, bytes);
        @memcpy(own.?[start..at], "\\ufffd");
    }
    return own orelse bytes;
}

/// The code unit of an escape such as `\u00e9`, if there is one.
fn unitAt(bytes: []const u8, at: usize) ?u16 {
    if (bytes.len - @min(at, bytes.len) < 6 or bytes[at] != '\\' or bytes[at + 1] != 'u') return null;
    return std.fmt.parseInt(u16, bytes[at + 2 ..][0..4], 16) catch null;
}

/// Numbers stay text in a `Value`, so that none of them loses digits on the way.
///
/// The texts and numbers of a `Value` are not copied: they point into `bytes`, which the caller
/// has to keep, unchanged, for as long as the value or any part of it is read. What a transport
/// receives lasts only until the next message, so that whatever outlives that needs a copy, of
/// `bytes` before or of the part after. Any other `T` has copies of all in `arena`.
pub fn parse(comptime T: type, arena: Allocator, bytes: []const u8) error{ OutOfMemory, UnexpectedReply }!T {
    const value = (if (T == Value) parseValue(arena, bytes) else std.json.parseFromSliceLeaky(T, arena, bytes, .{ .parse_numbers = false, .allocate = .alloc_always, .ignore_unknown_fields = true })) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.UnexpectedReply,
    };
    if (T == Value and value != .object) return error.UnexpectedReply;
    return value;
}

/// A message that is read for longer than the transport keeps its bytes, which is until the
/// next one is received. A listener may do that, and then go on with what it was given.
fn parseCopy(arena: Allocator, bytes: []const u8) error{ OutOfMemory, UnexpectedReply }!Value {
    return parse(Value, arena, try arena.dupe(u8, bytes));
}

/// What `std.json` makes of it as well, but in a fraction of the time, because each text and
/// each number is not copied, and each list is made only when its length is known. Replies
/// can have a hundred thousand numbers.
fn parseValue(arena: Allocator, bytes: []const u8) !Value {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    defer scanner.deinit();
    // The values of all lists and objects that are open. In objects each comes after its name.
    var values: std.ArrayList(Value) = .empty;
    // Where in `values` each of these begins.
    var starts: std.ArrayList(usize) = .empty;
    // The parts of a text with escapes.
    var text: std.ArrayList(u8) = .empty;
    while (true) {
        const value: Value = switch (try scanner.next()) {
            .array_begin, .object_begin => {
                try starts.append(arena, values.items.len);
                continue;
            },
            .array_end => value: {
                const own = values.items[starts.pop().?..];
                values.items.len -= own.len;
                break :value .{ .array = .fromOwnedSlice(arena, try arena.dupe(Value, own)) };
            },
            .object_end => value: {
                const own = values.items[starts.pop().?..];
                values.items.len -= own.len;
                var object: std.json.ObjectMap = .empty;
                try object.ensureTotalCapacity(arena, own.len / 2);
                var index: usize = 0;
                while (index < own.len) : (index += 2) {
                    const place = object.getOrPutAssumeCapacity(own[index].string);
                    if (place.found_existing) return error.DuplicateField;
                    place.value_ptr.* = own[index + 1];
                }
                break :value .{ .object = object };
            },
            .true => .{ .bool = true },
            .false => .{ .bool = false },
            .null => .null,
            .number => |own| .{ .number_string = own },
            .string => |own| value: {
                if (text.items.len == 0) break :value .{ .string = own };
                try text.appendSlice(arena, own);
                break :value .{ .string = try text.toOwnedSlice(arena) };
            },
            .partial_string => |own| {
                try text.appendSlice(arena, own);
                continue;
            },
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |own| {
                try text.appendSlice(arena, &own);
                continue;
            },
            // The whole message is here.
            .partial_number, .allocated_number, .allocated_string => unreachable,
            .end_of_document => return if (values.items.len == 1) values.items[0] else error.UnexpectedEndOfInput,
        };
        try values.append(arena, value);
    }
}

/// `value.name`, when `value` is an object that has it.
pub fn member(value: ?Value, name: []const u8) ?Value {
    const own = value orelse return null;
    return if (own == .object) own.object.get(name) else null;
}

pub fn string(value: ?Value) ?[]const u8 {
    const own = value orelse return null;
    return if (own == .string) own.string else null;
}

pub fn integer(value: ?Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |own| own,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

/// Deepest value that `stringify` takes. The standard library does not go further.
pub const MAX_DEPTH: usize = 256;

/// A value as JSON. The caller frees it.
pub fn stringify(gpa: Allocator, value: Value) error{ OutOfMemory, ValueTooDeep }![]u8 {
    if (!isWithin(value, MAX_DEPTH)) return error.ValueTooDeep;
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}

fn isWithin(value: Value, depth: usize) bool {
    switch (value) {
        .array => |array| {
            if (depth == 0) return false;
            for (array.items) |item| if (!isWithin(item, depth - 1)) return false;
        },
        .object => |object| {
            if (depth == 0) return false;
            for (object.values()) |item| if (!isWithin(item, depth - 1)) return false;
        },
        else => {},
    }
    return true;
}

const testing = std.testing;

test "members are read from whatever the browser sends" {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, "{\"a\":{\"b\":\"c\"},\"n\":12,\"f\":1.5}", .{ .parse_numbers = false });
    defer parsed.deinit();
    try testing.expectEqualStrings("c", string(member(member(parsed.value, "a"), "b")).?);
    try testing.expectEqual(12, integer(member(parsed.value, "n")).?);
    try testing.expectEqual(null, integer(member(parsed.value, "f")));
    try testing.expectEqual(null, string(member(parsed.value, "n")));
    try testing.expectEqual(null, member(member(parsed.value, "n"), "b"));
}

test "a value is what `std.json` makes of it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{}",                                                                                     "{\"a\":[]}",
        "{\"a\":[1,-2.50,3e9,true,false,null,\"\"],\"b\":{\"c\":[[],[{}],[1,[2]]]},\"d\":\"x\"}", "{\"\\n\\u00e9\\ud83d\\ude00 \u{e9}\":\"\\\"a\\\\\\/b\\u0000\",\"\":\"plain\"}",
        " { \"a\" : [ 1 , 2 ] , \"b\" : \"\\t\" } ",
    }) |message| {
        const expected = try std.json.parseFromSliceLeaky(Value, arena, message, .{ .parse_numbers = false });
        try testing.expectEqualStrings(try std.json.Stringify.valueAlloc(arena, expected, .{}), try std.json.Stringify.valueAlloc(arena, try parse(Value, arena, message), .{}));
    }
    for ([_][]const u8{ "", "{", "{}{}", "{\"a\":}", "{\"a\":1,}", "{\"a\":1,\"a\":2}", "{a:1}", "[1", "{\"a\":[1,]}", "{\"a\":[1}", "{\"a\":01}", "{\"a\":\"\\x\"}", "{\"a\":\"\n\"}", "{\"a\":\"\xff\"}", "[]", "1" }) |message| {
        errdefer std.debug.print("{s}\n", .{message});
        try testing.expectError(error.UnexpectedReply, parse(Value, arena, message));
    }
}

test "a value that is too deep is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ MAX_DEPTH, MAX_DEPTH + 1, 200_000 }) |depth| {
        for ([_][2][]const u8{ .{ "[", "]" }, .{ "{\"a\":", "}" } }) |pair| {
            var text: std.ArrayList(u8) = .empty;
            for (0..depth) |_| try text.appendSlice(arena, pair[0]);
            try text.append(arena, '1');
            for (0..depth) |_| try text.appendSlice(arena, pair[1]);
            const message = try std.mem.concat(arena, u8, &.{ "{\"id\":1,\"result\":", text.items, "}" });
            _ = try parse(Connection.Head, arena, message);
            const value = member(try parse(Value, arena, message), "result").?;
            if (depth > MAX_DEPTH) {
                try testing.expectError(error.ValueTooDeep, stringify(arena, value));
            } else try testing.expectEqualStrings(text.items, try stringify(arena, value));
        }
    }
}

const Rig = struct {
    loop: pipe.Loop,
    connection: *Connection,

    fn init() !Rig {
        const loop: pipe.Loop = try .init();
        return .{ .loop = loop, .connection = try .create(testing.allocator, testing.io, .{ .pipe = loop.client }) };
    }

    fn deinit(self: *Rig) void {
        while (self.connection.sessions.items.len > 0) self.connection.detach(self.connection.sessions.items[0]);
        self.connection.destroy();
        self.loop.peer.deinit();
    }

    /// The next command that arrived at the browser.
    fn expectCommand(self: *Rig, json: []const u8) !void {
        try testing.expectEqualStrings(json, try self.loop.hear());
    }
};

fn soon() Io.Timeout {
    return milliseconds(testing.io, 10_000);
}

/// Remembers events, and posts a command for each that is a paused request.
const Listener = struct {
    session: *Session,
    count: usize = 0,
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn onEvent(self: *Listener, method: []const u8, params: ?Value) !void {
        self.count += 1;
        const text = string(member(params, "n")) orelse "";
        if (self.len + text.len <= self.buffer.len) {
            @memcpy(self.buffer[self.len..][0..text.len], text);
            self.len += text.len;
        }
        if (std.mem.eql(u8, method, "Fetch.requestPaused")) try self.session.post("Fetch.continueRequest", .{ .n = text });
    }

    fn seen(self: *const Listener) []const u8 {
        return self.buffer[0..self.len];
    }
};

test "commands are answered in any order" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = &rig.connection.root;
    var ids: [3]u32 = undefined;
    for (&ids, [_][]const u8{ "A.a", "B.b", "C.c" }) |*id, method| id.* = try root.send(method, .{ .x = @as(u8, 7) }, soon());
    try rig.expectCommand("{\"id\":1,\"method\":\"A.a\",\"params\":{\"x\":7}}");
    try rig.loop.write("{\"id\":3,\"result\":{\"v\":\"three\"}}\x00{\"id\":1,\"result\":{\"v\":\"one\"}}\x00{\"id\":2,\"error\":{\"code\":-32601,\"message\":\"no\"}}\x00");
    try testing.expectError(error.BrowserRefused, root.wait(arena, ids[1], soon(), {}));
    try testing.expectEqualStrings("no", root.problem);
    try testing.expectEqual(-32601, root.problem_code);
    try root.setProblem("own");
    try testing.expectEqual(null, root.problem_code);
    try testing.expectEqualStrings("three", string(member(try root.wait(arena, ids[2], soon(), {}), "v")).?);
    try testing.expectEqualStrings("one", string(member(try root.wait(arena, ids[0], soon(), {}), "v")).?);
    try testing.expectEqual(0, rig.connection.pending.count());
}

test "sessions share a connection and nothing else" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try rig.connection.addSession("S1", "T1");
    const two = try rig.connection.addSession("S2", "T2");
    var first: Listener = .{ .session = one };
    var second: Listener = .{ .session = two };
    const of_two = try two.send("X.x", struct {}{}, soon());
    try rig.expectCommand("{\"id\":1,\"method\":\"X.x\",\"params\":{},\"sessionId\":\"S2\"}");
    try rig.loop.write("{\"method\":\"E.e\",\"params\":{\"n\":\"a\"},\"sessionId\":\"S2\"}\x00" ++
        "{\"method\":\"Fetch.requestPaused\",\"params\":{\"n\":\"b\"},\"sessionId\":\"S1\"}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"gone\"},\"sessionId\":\"S9\"}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"root\"}}\x00" ++
        "{\"id\":1,\"error\":{\"message\":\"second\"},\"sessionId\":\"S2\"}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"c\"},\"sessionId\":\"S2\"}\x00" ++
        "{\"id\":2,\"result\":{},\"sessionId\":\"S1\"}\x00");
    _ = try one.call(arena, "Y.y", struct {}{}, soon(), &first);
    try testing.expectEqualStrings("b", first.seen());
    try rig.expectCommand("{\"id\":2,\"method\":\"Y.y\",\"params\":{},\"sessionId\":\"S1\"}");
    // Posted by the listener in the middle of the call.
    try rig.expectCommand("{\"id\":3,\"method\":\"Fetch.continueRequest\",\"params\":{\"n\":\"b\"},\"sessionId\":\"S1\"}");
    try testing.expectError(error.BrowserRefused, two.wait(arena, of_two, soon(), &second));
    try testing.expectEqualStrings("ac", second.seen());
    try testing.expectEqualStrings("second", two.problem);
    try testing.expectEqual(null, two.problem_code);
    try testing.expectEqualStrings("", one.problem);
    try testing.expectEqual(0, one.events_dropped + two.events_dropped);
}

test "a listener can call the browser, and still read its event" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const session = try rig.connection.addSession("S", "T");
    const Caller = struct {
        rig: *Rig,
        seen: usize = 0,

        pub fn onEvent(self: *@This(), _: []const u8, params: ?Value) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            // Only now, so that it is received into the place of the event.
            var buffer: [256]u8 = undefined;
            try self.rig.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{\"v\":\"{s}\"}}}}\x00", .{ self.rig.connection.last_id + 1, &@as([128]u8, @splat('x')) }));
            _ = try self.rig.connection.call(arena_state.allocator(), "A.a", struct {}{}, soon(), {});
            try testing.expectEqualStrings("an event", string(member(params, "n")).?);
            try testing.expectEqual(17, integer(member(params, "count")).?);
            self.seen += 1;
        }
    };
    var caller: Caller = .{ .rig = &rig };
    const event = "{\"method\":\"E.e\",\"params\":{\"n\":\"an event\",\"count\":17},\"sessionId\":\"S\"}\x00";
    try rig.loop.write(event);
    try session.step(soon(), &caller);
    // One that was kept while another session was served.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try rig.loop.write(event ++ "{\"id\":2,\"result\":{}}\x00");
    _ = try rig.connection.call(arena_state.allocator(), "B.b", struct {}{}, soon(), {});
    try session.step(soon(), &caller);
    try testing.expectEqual(2, caller.seen);
}

/// Writes messages for session `S`, and then a reply.
fn flood(loop: *pipe.Loop, count: usize, message: []const u8, reply: []const u8) !void {
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    for (0..count) |_| try all.appendSlice(testing.allocator, message);
    try all.appendSlice(testing.allocator, reply);
    try loop.write(all.items);
}

test "a full queue drops what only tells something, and counts it" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try rig.connection.addSession("S", "T");
    var listener: Listener = .{ .session = session };
    const room = MAX_QUEUED_EVENTS / 4 * 3;
    const chatter = "{\"method\":\"Log.entryAdded\",\"sessionId\":\"S\"}\x00";
    const needed = "{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S\"}\x00";
    for ([_]struct { usize, []const u8, usize, usize }{
        .{ room + 10, chatter, room, 10 },
        .{ MAX_QUEUED_EVENTS - room, needed, MAX_QUEUED_EVENTS, 10 },
    }, 1..) |case, id| {
        var reply: [32]u8 = undefined;
        var task = try testing.io.concurrent(flood, .{ &rig.loop, case[0], case[1], try std.mem.print(&reply, "{{\"id\":{d},\"result\":{{}}}}\x00", .{id}) });
        defer _ = task.cancel(testing.io) catch {};
        _ = try rig.connection.call(arena, "A.a", struct {}{}, soon(), {});
        try task.await(testing.io);
        try testing.expectEqual(case[2], session.queue.len);
        try testing.expectEqual(case[3], session.events_dropped);
    }
    // All of them are handed over, without an error.
    try testing.expect(try session.pump(milliseconds(testing.io, 0), &listener));
    try testing.expectEqual(MAX_QUEUED_EVENTS, listener.count);
    try testing.expect(!try session.pump(milliseconds(testing.io, 0), &listener));
}

test "a lost event that a page needs is an error, once" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try rig.connection.addSession("S", "T");
    var listener: Listener = .{ .session = session };
    {
        const paused = "{\"method\":\"Page.frameNavigated\",\"sessionId\":\"S\"}\x00";
        var task = try testing.io.concurrent(flood, .{ &rig.loop, MAX_QUEUED_EVENTS + 3, paused, "{\"id\":1,\"result\":{}}\x00" });
        defer _ = task.cancel(testing.io) catch {};
        _ = try rig.connection.call(arena, "A.a", struct {}{}, soon(), {});
        try task.await(testing.io);
    }
    try testing.expectEqual(3, session.events_dropped);
    try testing.expectError(error.EventsLost, session.call(arena, "B.b", struct {}{}, soon(), &listener));
    try testing.expectEqual(MAX_QUEUED_EVENTS, listener.count);
    try testing.expectEqualStrings("3 events were dropped while other pages were served", session.problem);
    // Nothing was sent for that, and the session goes on.
    try rig.loop.write("{\"id\":2,\"result\":{},\"sessionId\":\"S\"}\x00");
    _ = try session.call(arena, "C.c", struct {}{}, soon(), &listener);
    try rig.expectCommand("{\"id\":1,\"method\":\"A.a\",\"params\":{}}");
    try rig.expectCommand("{\"id\":2,\"method\":\"C.c\",\"params\":{},\"sessionId\":\"S\"}");
}

test "half a character that stands alone does not make a message wrong" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "\\ud83d", "\\ufffd" },
        .{ "\\uDE00", "\\ufffd" },
        .{ "a\\ud83d\\ude00b", "a\\ud83d\\ude00b" },
        .{ "\\ud83d\\ud83d\\ude00", "\\ufffd\\ud83d\\ude00" },
        .{ "\\ude00\\ud83d", "\\ufffd\\ufffd" },
        .{ "\\ud83dx\\ude00", "\\ufffdx\\ufffd" },
        .{ "\\ud83d\\n\\u00e9", "\\ufffd\\n\\u00e9" },
        // The backslash itself, and then plain letters.
        .{ "\\\\ud83d", "\\\\ud83d" },
        .{ "\\\\\\ud83d\\\\ude00", "\\\\\\ufffd\\\\ude00" },
        .{ "\\\"\\ud800\\\"", "\\\"\\ufffd\\\"" },
        .{ "none", "none" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const given = try std.mem.concat(arena, u8, &.{ "{\"a\":\"", case[0], "\"}" });
        const own = try withoutSurrogates(arena, given);
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"a\":\"", case[1], "\"}" }), own);
        _ = try parse(Value, arena, own);
    }
    // Cut off in the middle, which the parser refuses.
    for ([_][]const u8{ "\\", "\\u", "\\ud83", "\\ud83d", "\\ud83d\\", "\\ud83d\\ude0" }) |cut| _ = try withoutSurrogates(arena, cut);
}

test "what is wrong in one page does not end the call of another one" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try rig.connection.addSession("S1", "T1");
    const two = try rig.connection.addSession("S2", "T2");
    var first: Listener = .{ .session = one };
    var second: Listener = .{ .session = two };
    // Half a character in the console of the first page, and in what both are answered.
    const of_one = try one.send("X.x", struct {}{}, soon());
    try rig.loop.write("{\"method\":\"E.e\",\"params\":{\"n\":\"a\\ud83d\"},\"sessionId\":\"S1\"}\x00" ++
        "{\"id\":1,\"result\":{\"v\":\"\\udc00\"},\"sessionId\":\"S1\"}\x00" ++
        "{\"id\":2,\"result\":{\"v\":\"b\\ud83d\"},\"sessionId\":\"S2\"}\x00");
    try testing.expectEqualStrings("b\u{fffd}", string(member(try two.call(arena, "Y.y", struct {}{}, soon(), &second), "v")).?);
    try testing.expectEqualStrings("\u{fffd}", string(member(try one.wait(arena, of_one, soon(), &first), "v")).?);
    try testing.expectEqualStrings("a\u{fffd}", first.seen());
    try testing.expectEqual(0, one.events_dropped + two.events_dropped);

    // Messages of the first page that make no sense at all.
    for ([_][]const u8{
        "{\"method\":\"E.e\",\"params\":{\"sessionId\":\"S2\",},\"sessionId\":\"S1\"}\x00",
        "{\"method\":7,\"sessionId\":\"S1\"}\x00",
        "{\"params\":{},\"sessionId\":\"S1\"}\x00",
    }, 3..) |wrong, id| {
        var buffer: [64]u8 = undefined;
        try rig.loop.write(wrong);
        try rig.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{}},\"sessionId\":\"S2\"}}\x00", .{id}));
        _ = try two.call(arena, "Y.y", struct {}{}, soon(), &second);
        try testing.expectError(error.EventsLost, one.pump(milliseconds(testing.io, 0), &first));
        // For its own page it is an error at once.
        try rig.loop.write(wrong);
        try testing.expectError(error.UnexpectedReply, one.pump(soon(), &first));
    }
    try testing.expectEqualStrings("", second.seen());
}

test "a reply only counts for the session that was asked" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try rig.connection.addSession("S1", "T1");
    _ = try rig.connection.addSession("S2", "T2");
    try rig.loop.write("{\"id\":1,\"result\":{\"v\":\"other\"},\"sessionId\":\"S2\"}\x00" ++
        "{\"id\":1,\"error\":{\"code\":-32000,\"message\":\"browser\"}}\x00" ++
        "{\"id\":1,\"error\":{\"message\":\"other\"},\"sessionId\":\"S2\"}\x00" ++
        "{\"id\":1,\"result\":{\"v\":\"browser\"}}\x00" ++
        "{\"id\":1,\"result\":{\"v\":\"own\"},\"sessionId\":\"S1\"}\x00");
    try testing.expectEqualStrings("own", string(member(try one.call(arena, "A.a", struct {}{}, soon(), {}), "v")).?);
    // The browser says without a session that it does not know that one.
    try rig.loop.write("{\"id\":2,\"error\":{\"code\":-32001,\"message\":\"Session with given id not found.\"}}\x00");
    try testing.expectError(error.PageClosed, one.call(arena, "A.a", struct {}{}, soon(), {}));
    try testing.expectEqualStrings("Session with given id not found.", one.problem);
    try testing.expectError(error.PageClosed, one.post("A.a", struct {}{}));
}

test "another command is sent if the first is refused, and only then" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try rig.connection.addSession("S", "T");
    for (0..3) |_| try session.postOr("A.a", struct {}{}, "B.b", .{ .n = "x", .none = @as(?u8, null) });
    for (0..3) |_| _ = try rig.loop.hear();
    try rig.loop.write("{\"id\":1,\"result\":{},\"sessionId\":\"S\"}\x00{\"id\":2,\"error\":{\"message\":\"no\"},\"sessionId\":\"S\"}\x00{\"id\":4,\"result\":{}}\x00");
    // Whoever reads the refusal.
    _ = try rig.connection.call(arena, "C.c", struct {}{}, soon(), {});
    try rig.expectCommand("{\"id\":4,\"method\":\"C.c\",\"params\":{}}");
    try rig.expectCommand("{\"id\":5,\"method\":\"B.b\",\"params\":{\"n\":\"x\"},\"sessionId\":\"S\"}");
    try testing.expectEqual(1, session.failures_unheard);
    try testing.expectEqualStrings("no", session.last_unheard);
    // The third is never answered, and forgotten with its session.
    try testing.expectEqual(1, rig.connection.pending.count());
}

test "a browser that does not read ends a command in time" {
    const large = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = &rig.connection.root;
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.Timeout, root.call(arena_state.allocator(), "A.a", .{ .text = large }, milliseconds(testing.io, 100), {}));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 5_000);
    try testing.expectEqualStrings("the browser does not read what it is sent", root.problem);
    // Half of the command is in the pipe, and nothing may follow it.
    try testing.expectError(error.ConnectionClosed, root.post("B.b", struct {}{}));
    try testing.expectError(error.ConnectionClosed, root.call(arena_state.allocator(), "C.c", struct {}{}, soon(), {}));
    try testing.expectEqual(0, rig.connection.pending.count());
}

test "a queue is limited in bytes too" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const session = try rig.connection.addSession("S", "T");
    const message = try std.mem.concat(testing.allocator, u8, &.{ "{\"method\":\"Log.entryAdded\",\"sessionId\":\"S\",\"params\":\"", &@as([1024 * 1024]u8, @splat('x')), "\"}\x00" });
    defer testing.allocator.free(message);
    var task = try testing.io.concurrent(flood, .{ &rig.loop, 14, message, "{\"id\":1,\"result\":{}}\x00" });
    defer _ = task.cancel(testing.io) catch {};
    _ = try rig.connection.call(arena_state.allocator(), "A.a", struct {}{}, soon(), {});
    try task.await(testing.io);
    // Each is a little more than 1 MiB, and there is room for 12.
    try testing.expectEqual(11, session.queue.len);
    try testing.expectEqual(3, session.events_dropped);
    try testing.expectEqual(11 * (message.len - 1), session.queued_bytes);
}

test "a closed connection fails all commands but those with a reply" {
    var rig: Rig = try .init();
    defer {
        rig.connection.detach(rig.connection.sessions.items[0]);
        rig.connection.destroy();
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try rig.connection.addSession("S", "T");
    const root = &rig.connection.root;
    const ids = [_]u32{ try root.send("A.a", struct {}{}, soon()), try session.send("B.b", struct {}{}, soon()), try root.send("C.c", struct {}{}, soon()) };
    try rig.loop.write("{\"id\":3,\"result\":{}}\x00");
    rig.loop.peer.deinit();
    const timeout = soon();
    try testing.expectError(error.ConnectionClosed, session.wait(arena, ids[1], timeout, {}));
    try testing.expectError(error.ConnectionClosed, root.wait(arena, ids[0], timeout, {}));
    _ = try root.wait(arena, ids[2], timeout, {});
    try testing.expectError(error.ConnectionClosed, root.post("D.d", struct {}{}));
    try testing.expectError(error.ConnectionClosed, session.pump(timeout, {}));
    try testing.expectEqual(0, rig.connection.pending.count());
}

test "late replies are let go of, and failures without a listener are noted" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = &rig.connection.root;
    try testing.expectError(error.Timeout, root.call(arena, "A.a", struct {}{}, milliseconds(testing.io, 20), {}));
    try testing.expectEqual(0, rig.connection.pending.count());
    try root.post("B.b", struct {}{});
    try rig.loop.write("{\"id\":1,\"result\":{\"v\":\"late\"}}\x00{\"id\":2,\"error\":{\"message\":\"bad post\"}}\x00{\"id\":3,\"result\":{\"v\":\"own\"}}\x00");
    try testing.expectEqualStrings("own", string(member(try root.call(arena, "C.c", struct {}{}, soon(), {}), "v")).?);
    try testing.expectEqual(0, rig.connection.pending.count());
    try testing.expectEqual(1, root.failures_unheard);
    try testing.expectEqualStrings("bad post", root.last_unheard);
    try testing.expectEqualStrings("", root.problem);
}

test "a wait ends in time, however much others have to say" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const session = try rig.connection.addSession("S", "T");
    const Chatter = struct {
        fn run(loop: *pipe.Loop) !void {
            for (0..100) |_| {
                try loop.write("{\"method\":\"E.e\"}\x00");
                try testing.io.sleep(.fromMilliseconds(10), .awake);
            }
        }
    };
    var task = try testing.io.concurrent(Chatter.run, .{&rig.loop});
    defer task.cancel(testing.io) catch {};
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.Timeout, session.call(arena_state.allocator(), "A.a", struct {}{}, timeout, {}));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 900);
}

test "a wait ends in time, however much is already there" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const session = try rig.connection.addSession("S", "T");
    const Slow = struct {
        pub fn onEvent(_: @This(), _: []const u8, _: ?Value) !void {
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    };
    var task = try testing.io.concurrent(flood, .{ &rig.loop, 200, "{\"method\":\"E.e\",\"sessionId\":\"S\"}\x00", "{\"id\":1,\"result\":{},\"sessionId\":\"S\"}\x00" });
    defer _ = task.cancel(testing.io) catch {};
    try testing.expectError(error.Timeout, session.call(arena_state.allocator(), "A.a", struct {}{}, milliseconds(testing.io, 100), Slow{}));
    // All of them would take 4 seconds.
    const last = session.connection.transport.pipe.incoming.items;
    try testing.expect(last.len > 0);
}

test "events that take long do not add up, and none of them is lost" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const session = try rig.connection.addSession("S", "T");
    const Slow = struct {
        count: usize = 0,

        pub fn onEvent(self: *@This(), _: []const u8, _: ?Value) !void {
            self.count += 1;
            try testing.io.sleep(.fromMilliseconds(50), .awake);
        }
    };
    var slow: Slow = .{};
    for (0..100) |_| session.keepEvent("E.e", "{\"method\":\"E.e\",\"sessionId\":\"S\"}");
    // Neither those before the command, nor those before its reply.
    try testing.expectError(error.Timeout, session.call(arena_state.allocator(), "A.a", struct {}{}, milliseconds(testing.io, 10), &slow));
    const id = try session.send("A.a", struct {}{}, soon());
    try testing.expectError(error.Timeout, session.wait(arena_state.allocator(), id, milliseconds(testing.io, 10), &slow));
    try testing.expect(slow.count < 10);
    // Nor what pumps, once whoever uses the session has no time left.
    const count = slow.count;
    session.deadline = milliseconds(testing.io, 10);
    for (0..10) |_| try testing.expect(try session.pump(milliseconds(testing.io, 1), &slow));
    try testing.expect(slow.count < count + 5);
    try testing.expectEqual(100, slow.count + session.queue.len);
    session.deadline = .none;
    try testing.expect(try session.pump(milliseconds(testing.io, 1), &slow));
    try testing.expectEqual(100, slow.count);
}

test "an event that finds no memory is not lost without a word" {
    for (0..100) |count| {
        errdefer std.debug.print("after {d} allocations\n", .{count});
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const loop: pipe.Loop = try .init();
        var rig: Rig = .{ .loop = loop, .connection = try .create(failing.allocator(), testing.io, .{ .pipe = loop.client }) };
        defer rig.deinit();
        const session = try rig.connection.addSession("S", "T");
        var listener: Listener = .{ .session = session };
        try rig.connection.transport.pipe.incoming.ensureTotalCapacity(failing.allocator(), 1024 * 1024);
        // Kept for later, and right when it comes.
        const is_kept = count % 2 == 0;
        const event = "{\"method\":\"Fetch.requestPaused\",\"params\":{\"n\":\"a\"},\"sessionId\":\"S\"}";
        if (is_kept) session.keepEvent("Fetch.requestPaused", event) else try rig.loop.write(event ++ "\x00");
        failing.fail_index = failing.alloc_index + count / 2;
        const first = session.pump(milliseconds(testing.io, 200), &listener);
        failing.fail_index = std.math.maxInt(usize);
        if (first) |has_event| {
            try testing.expect(has_event);
            if (count > 10 and !is_kept) break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        if (listener.count > 0) continue;
        if (session.pump(milliseconds(testing.io, 200), &listener)) |has_event| try testing.expect(has_event) else |err| {
            if (err != error.EventsLost and err != error.ConnectionClosed) return err;
        }
    } else return error.TestNeverEnoughMemory;
}

test "without memory nobody waits in vain" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const loop: pipe.Loop = try .init();
    var rig: Rig = .{ .loop = loop, .connection = try .create(failing.allocator(), testing.io, .{ .pipe = loop.client }) };
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const session = try rig.connection.addSession("S", "T");
    const id = try session.send("A.a", struct {}{}, soon());
    try rig.loop.write("{\"id\":1,\"result\":{},\"sessionId\":\"S\"}\x00");
    // The bytes are read before memory runs out.
    try rig.connection.transport.pipe.incoming.ensureTotalCapacity(failing.allocator(), 1024 * 1024);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, rig.connection.root.pump(soon(), {}));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectError(error.ConnectionClosed, session.wait(arena_state.allocator(), id, soon(), {}));

    failing.fail_index = failing.alloc_index;
    session.keepEvent("Fetch.requestPaused", "{}");
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectError(error.EventsLost, session.pump(soon(), {}));
}

test "what was made too late is removed again" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const brief = milliseconds(testing.io, 20);
    try testing.expectError(error.Timeout, rig.connection.callToMake(arena, .context, "A.a", struct {}{}, brief));
    try testing.expectError(error.Timeout, rig.connection.callToMake(arena, .target, "B.b", struct {}{}, brief));
    try rig.loop.write("{\"id\":1,\"result\":{\"browserContextId\":\"C1\"}}\x00{\"id\":2,\"result\":{\"targetId\":\"T1\"}}\x00");
    try testing.expect(!try rig.connection.root.pump(milliseconds(testing.io, 100), {}));
    for ([_][]const u8{
        "{\"id\":1,\"method\":\"A.a\",\"params\":{}}",
        "{\"id\":2,\"method\":\"B.b\",\"params\":{}}",
        "{\"id\":3,\"method\":\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C1\"}}",
        "{\"id\":4,\"method\":\"Target.closeTarget\",\"params\":{\"targetId\":\"T1\"}}",
    }) |command| try rig.expectCommand(command);
    // The browser is asked for the context once more.
    try rig.loop.write("{\"id\":3,\"error\":{\"message\":\"not now\"}}\x00{\"id\":4,\"result\":{}}\x00");
    try testing.expect(!try rig.connection.root.pump(milliseconds(testing.io, 100), {}));
    try rig.expectCommand("{\"id\":5,\"method\":\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C1\"}}");
    try testing.expectEqual(0, rig.connection.pending.count());
}

test "a session that ends fails its waits at once" {
    for ([_]struct { []const u8, anyerror }{
        .{ "{\"method\":\"Target.detachedFromTarget\",\"params\":{\"sessionId\":\"S\"}}\x00", error.PageClosed },
        .{ "{\"method\":\"Target.targetCrashed\",\"params\":{\"targetId\":\"T\"}}\x00", error.PageCrashed },
        .{ "{\"method\":\"Inspector.targetCrashed\",\"params\":{},\"sessionId\":\"S\"}\x00", error.PageCrashed },
        .{ "{\"method\":\"Inspector.detached\",\"params\":{\"reason\":\"x\"},\"sessionId\":\"S\"}\x00", error.PageClosed },
    }) |case| for ([_]bool{ false, true }) |is_served| {
        var rig: Rig = try .init();
        defer rig.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const session = try rig.connection.addSession("S", "T");
        const other = try rig.connection.addSession("S2", "T2");
        const id = try session.send("A.a", struct {}{}, soon());
        try rig.loop.write(case[0]);
        if (!is_served) try testing.expect(!try other.pump(milliseconds(testing.io, 50), {}));
        try testing.expectError(case[1], session.wait(arena, id, soon(), {}));
        try testing.expectError(case[1], session.post("B.b", struct {}{}));
        try testing.expectError(case[1], session.pump(soon(), {}));
        try testing.expectEqual(0, rig.connection.pending.count());
        try other.post("C.c", struct {}{});
    };
}

test "the end of something else that a page debugs is not its own" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try rig.connection.addSession("S", "T");
    var listener: Listener = .{ .session = session };
    try rig.loop.write("{\"method\":\"Target.receivedMessageFromTarget\",\"params\":{\"n\":\"a\",\"sessionId\":\"inner\"},\"sessionId\":\"S\"}\x00" ++
        "{\"method\":\"Target.detachedFromTarget\",\"params\":{\"n\":\"b\",\"sessionId\":\"inner\",\"targetId\":\"T9\"},\"sessionId\":\"S\"}\x00" ++
        "{\"method\":\"Target.targetCrashed\",\"params\":{\"n\":\"c\",\"targetId\":\"T9\"},\"sessionId\":\"S\"}\x00" ++
        "{\"id\":1,\"result\":{},\"sessionId\":\"S\"}\x00");
    _ = try session.call(arena, "Target.closeTarget", .{ .targetId = "T9" }, soon(), &listener);
    try testing.expectEqualStrings("abc", listener.seen());
    try session.post("A.a", struct {}{});
}

test "an error of a listener comes out of a call of its own session" {
    const Refuser = struct {
        pub fn onEvent(_: @This(), _: []const u8, _: ?Value) !void {
            return error.Refused;
        }
    };
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try rig.connection.addSession("S1", "T1");
    const two = try rig.connection.addSession("S2", "T2");
    try rig.loop.write("{\"method\":\"E.e\",\"sessionId\":\"S1\"}\x00{\"id\":1,\"result\":{}}\x00{\"id\":2,\"result\":{},\"sessionId\":\"S2\"}\x00{\"id\":3,\"result\":{},\"sessionId\":\"S1\"}\x00");
    _ = try rig.connection.call(arena, "A.a", struct {}{}, soon(), {});
    _ = try two.call(arena, "B.b", struct {}{}, soon(), Refuser{});
    try testing.expectError(error.Refused, one.call(arena, "C.c", struct {}{}, soon(), Refuser{}));
    _ = try one.call(arena, "C.c", struct {}{}, soon(), Refuser{});
}

test "what is already there is pumped without waiting" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const session = try rig.connection.addSession("S", "T");
    var listener: Listener = .{ .session = session };
    try rig.loop.write("{\"method\":\"E.e\",\"params\":{\"n\":\"x\"}}\x00{\"method\":\"E.e\",\"params\":{\"n\":\"1\"},\"sessionId\":\"S\"}\x00{\"method\":\"E.e\",\"params\":{\"n\":\"2\"},\"sessionId\":\"S\"}\x00");
    try testing.expect(try session.pump(milliseconds(testing.io, 0), &listener));
    try testing.expectEqualStrings("12", listener.seen());
    try testing.expect(!try session.pump(milliseconds(testing.io, 0), &listener));
}
