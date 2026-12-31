//! One browser for several tasks, over one pair of pipes.
//!
//! A `Connection` is for one task. Here each task has one of its own, and all of them end
//! in `Port`s of the same `Hub`, which alone has the pipes. Nothing else is shared.
//!
//! One task reads the pipe and puts each message into the inbox of whoever it is for:
//! a reply goes to the port that asked, an event of a session to the port that attached to
//! it, and an event of the browser to the port that it concerns, or to all if nobody knows.
//! The ids of commands are the same on both sides, because all ports take them from one
//! row. So no message has to be written anew, and those can be large.
//!
//! Commands are written by the task that sends them, one at a time and always to the end.
//! Another task only removes the contexts of those who left, because the one that reads must
//! never wait for the browser to read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const connection = @import("connection.zig");
const pipe = @import("pipe.zig");
const websocket = @import("websocket.zig");
const member = connection.member;
const string = connection.string;
const milliseconds = websocket.milliseconds;

/// Most events that wait for one port, in number and in bytes, as for a `Session`. The last
/// quarter of both is only for essential ones. A single event may be larger.
pub const MAX_EVENTS: usize = connection.MAX_QUEUED_EVENTS;
pub const MAX_EVENT_BYTES: usize = connection.MAX_QUEUED_BYTES;
/// Most replies that wait for one port. None is ever dropped, because somebody may wait for
/// it. Whoever goes on to send and does not read is cut off instead.
pub const MAX_REPLIES: usize = 4096;
pub const MAX_REPLY_BYTES: usize = 2 * pipe.MAX_MESSAGE_BYTES;
/// Most events, and bytes in them, of sessions that nobody is known to have, kept while
/// somebody is about to have one.
const MAX_STRAYS: usize = 256;
const MAX_STRAY_BYTES: usize = 1024 * 1024;
/// Longest time to wait for the browser to remove the contexts of a port.
const LEAVE_MS: u32 = 5_000;
/// Most times that the browser may refuse to remove a context. Then it is left there, and only
/// `Target.getBrowserContexts` says so.
const MAX_REFUSALS: usize = connection.MAX_REFUSALS;

pub const Command = struct {
    id: u32,
    method: []const u8,
    /// Empty for the browser.
    session: []const u8,
    /// All of it, as JSON.
    text: []const u8,
};

pub const Hub = struct {
    gpa: Allocator,
    io: Io,
    /// Both have the same two files. One is only for the task that reads, and the other one
    /// for whoever has the turn to write.
    reading: pipe.Client,
    writing: pipe.Client,
    last_id: std.atomic.Value(u32) = .init(0),
    reader: Io.Future(void) = undefined,
    sweeper: Io.Future(void) = undefined,

    /// For all below, and for all of the ports.
    mutex: Io.Mutex = .init,
    /// Nobody writes any more.
    is_free: Io.Condition = .init,
    /// Something of a port that left has to be removed, or was removed.
    is_swept: Io.Condition = .init,
    is_writing: bool = false,
    is_closed: bool = false,
    ports: std.ArrayList(*Port) = .empty,
    /// Commands without a reply, by id.
    pending: std.array_hash_map.Auto(u32, Pending) = .empty,
    sessions: std.ArrayList(*Session) = .empty,
    contexts: std.ArrayList(Context) = .empty,
    strays: std.ArrayList([]u8) = .empty,
    stray_bytes: usize = 0,
    has_lost_strays: bool = false,

    const Pending = struct {
        /// Null once it has left.
        port: ?*Port,
        session: ?*Session = null,
        kind: Kind = .plain,
        /// The context that is to be removed.
        context: []u8 = &.{},
    };

    const Kind = enum {
        plain,
        attach,
        make_context,
        remove_context,

        fn of(method: []const u8) Kind {
            const Known = enum { @"Target.attachToTarget", @"Target.attachToBrowserTarget", @"Target.createBrowserContext", @"Target.disposeBrowserContext" };
            return switch (std.meta.stringToEnum(Known, method) orelse return .plain) {
                .@"Target.attachToTarget", .@"Target.attachToBrowserTarget" => .attach,
                .@"Target.createBrowserContext" => .make_context,
                .@"Target.disposeBrowserContext" => .remove_context,
            };
        }
    };

    const Session = struct {
        id: []u8,
        port: *Port,
        /// The session that this one came from, and ends with.
        parent: ?*Session,
        dropped: usize = 0,
        has_lost: bool = false,
    };

    const Context = struct {
        id: []u8,
        /// Null once it has left, and then the context has to go too.
        port: ?*Port,
        is_asked: bool = false,
        /// How often the browser did not want to remove it, and when it is asked again.
        refusals: usize = 0,
        next_try: Io.Timeout = .none,

        /// Whether it is going to be removed, or may be on its way.
        fn isLeaving(self: *const Context) bool {
            return self.port == null and self.refusals < MAX_REFUSALS;
        }
    };

    /// Takes over the files of `client`, unless it fails, and returns the first port. The hub
    /// is ended with `destroy`, after all ports. `gpa` has to be one for several threads.
    pub fn create(gpa: Allocator, io: Io, client: pipe.Client) !*Port {
        const self = try gpa.create(Hub);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .reading = client, .writing = client };
        self.writing.incoming = .empty;
        errdefer self.ports.deinit(gpa);
        const port = try self.connect();
        errdefer port.deinit();
        self.sweeper = try io.concurrent(sweep, .{self});
        errdefer self.sweeper.cancel(io);
        // Last, because it may take a new buffer for the client.
        self.reader = try io.concurrent(read, .{self});
        return port;
    }

    pub fn destroy(self: *Hub) void {
        const gpa = self.gpa;
        const io = self.io;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        std.debug.assert(self.ports.items.len == 0 and self.sessions.items.len == 0);
        self.sweeper.cancel(io);
        self.reader.cancel(io);
        for (self.pending.values()) |own| gpa.free(own.context);
        self.pending.deinit(gpa);
        for (self.contexts.items) |own| gpa.free(own.id);
        self.contexts.deinit(gpa);
        self.forgetStrays();
        self.strays.deinit(gpa);
        self.sessions.deinit(gpa);
        self.ports.deinit(gpa);
        self.reading.deinit();
        gpa.destroy(self);
    }

    /// A port for one more connection. End it with `Port.deinit`.
    pub fn connect(self: *Hub) !*Port {
        const port = try self.gpa.create(Port);
        errdefer self.gpa.destroy(port);
        port.* = .{ .hub = self };
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.is_closed) return error.ConnectionClosed;
        try self.ports.append(self.gpa, port);
        return port;
    }

    pub fn isClosed(self: *Hub) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.is_closed;
    }

    // Those below that do not lock say so, unless their caller has the lock.

    fn close(self: *Hub) void {
        self.is_closed = true;
        for (self.ports.items) |port| port.changed.broadcast(self.io);
        self.is_free.broadcast(self.io);
        self.is_swept.broadcast(self.io);
    }

    /// Waits until nobody else writes. `finishTurn` has to follow.
    fn takeTurn(self: *Hub, timeout: Io.Timeout) !void {
        while (self.is_writing and !self.is_closed) try self.is_free.waitTimeout(self.io, &self.mutex, timeout);
        if (self.is_closed) return error.ConnectionClosed;
        self.is_writing = true;
    }

    fn finishTurn(self: *Hub) void {
        self.is_writing = false;
        self.is_free.broadcast(self.io);
    }

    /// Writes as whoever has the turn, and ends it. Does not have the lock while it writes.
    /// After an error the browser has not got the command.
    fn write(self: *Hub, id: u32, text: []const u8, timeout: Io.Timeout) !void {
        self.mutex.unlock(self.io);
        // Half a message would be the end for everybody. The time has a limit anyway.
        const protection = self.io.swapCancelProtection(.blocked);
        const result = self.writing.send(text, timeout);
        _ = self.io.swapCancelProtection(protection);
        self.mutex.lockUncancelable(self.io);
        self.finishTurn();
        result catch |err| {
            self.forget(id);
            if (self.writing.is_closed or err != error.Timeout) self.close();
            return err;
        };
    }

    fn forget(self: *Hub, id: u32) void {
        const entry = self.pending.fetchSwapRemove(id) orelse return;
        self.gpa.free(entry.value.context);
        if (entry.value.kind == .attach) self.endStrays();
    }

    /// Reads until the browser goes away or `destroy` ends it.
    fn read(self: *Hub) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const err = while (true) {
            _ = arena_state.reset(.{ .retain_with_limit = 1024 * 1024 });
            const bytes = self.reading.receive(.none) catch |err| break err;
            // Without memory a message is lost, and whoever it was for would wait in vain.
            self.route(arena_state.allocator(), bytes) catch |err| break err;
        };
        switch (err) {
            error.ConnectionClosed, error.ConnectionResetByPeer, error.Canceled => {},
            else => |own| std.log.warn("the connection to the browser is over for all: {t}", .{own}),
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.close();
    }

    const Head = struct {
        id: ?u32 = null,
        method: ?[]const u8 = null,
        sessionId: ?[]const u8 = null,
    };

    /// Puts a message where it belongs. Locks.
    fn route(self: *Hub, arena: Allocator, bytes: []const u8) Allocator.Error!void {
        const own = try connection.withoutSurrogates(arena, bytes);
        const head = connection.parse(Head, arena, own) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.UnexpectedReply => {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                // Its own connection says what is wrong with it.
                const session = self.find(connection.lastSessionId(own)) orelse
                    return std.log.warn("the browser sent {d} bytes that make no sense", .{own.len});
                return session.port.putEvent(own, session, .{});
            },
        };
        const kind = if (head.id) |id| self.kindOf(id) else .plain;
        // Only these say more than where they belong.
        const is_of_targets = if (head.method) |method| std.mem.startsWith(u8, method, "Target.") else false;
        const message: Value = if (is_of_targets or kind != .plain) connection.parse(Value, arena, own) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.UnexpectedReply => .null,
        } else .null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (head.id) |id| return self.routeReply(id, own, message);
        const method = head.method orelse return;
        if (head.sessionId) |id| {
            const session = self.find(id) orelse return self.keepStray(own);
            try self.noteTarget(method, member(message, "params"), session);
            return session.port.putEvent(own, session, .of(method, true));
        }
        try self.routeOfBrowser(method, own, member(message, "params"));
    }

    /// Locks.
    fn kindOf(self: *Hub, id: u32) Kind {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.pending.get(id)) |own| own.kind else .plain;
    }

    fn routeReply(self: *Hub, id: u32, bytes: []const u8, message: Value) Allocator.Error!void {
        const result = member(message, "result");
        const own = (self.pending.fetchSwapRemove(id) orelse return).value;
        defer self.gpa.free(own.context);
        // Before those that it lets go of, such as events that came too early.
        if (own.port) |port| try port.putReply(bytes);
        switch (own.kind) {
            .plain => {},
            .attach => {
                defer self.endStrays();
                const port = own.port orelse return;
                const session = try self.learn(string(member(result, "sessionId")) orelse return, port, null);
                self.giveStrays(session);
            },
            .make_context => {
                const name = string(member(result, "browserContextId")) orelse return self.is_swept.broadcast(self.io);
                try self.contexts.ensureUnusedCapacity(self.gpa, 1);
                self.contexts.appendAssumeCapacity(.{ .id = try self.gpa.dupe(u8, name), .port = own.port });
                self.is_swept.broadcast(self.io);
            },
            .remove_context => if (result != null or connection.isNoContext(string(member(member(message, "error"), "message")) orelse "")) self.forgetContext(own.context) else self.keepContext(own.context),
        }
    }

    /// The browser did not remove it, so that it still has to go, whoever asked.
    fn keepContext(self: *Hub, id: []const u8) void {
        for (self.contexts.items) |*context| if (std.mem.eql(u8, context.id, id)) {
            context.port = null;
            context.is_asked = false;
            context.refusals += 1;
            context.next_try = milliseconds(self.io, connection.REFUSAL_PAUSE_MS);
            if (context.refusals == MAX_REFUSALS) std.log.warn("the browser does not remove a context, which stays until it ends", .{});
        };
        self.is_swept.broadcast(self.io);
    }

    fn forgetContext(self: *Hub, id: []const u8) void {
        for (self.contexts.items, 0..) |context, index| if (std.mem.eql(u8, context.id, id)) {
            self.gpa.free(context.id);
            _ = self.contexts.swapRemove(index);
            break;
        };
        self.is_swept.broadcast(self.io);
    }

    /// An event of the browser itself.
    fn routeOfBrowser(self: *Hub, method: []const u8, bytes: []const u8, params: ?Value) Allocator.Error!void {
        if (string(member(params, "sessionId"))) |id| {
            if (self.find(id) == null) try self.noteTarget(method, params, null);
            // Whoever had it has left, or is told by the reply.
            const session = self.find(id) orelse return;
            session.port.putEvent(bytes, session, .of(method, false));
            if (std.mem.eql(u8, method, "Target.detachedFromTarget")) self.forgetSession(session);
            return;
        }
        if (self.ownerOf(params)) |port| return port.putEvent(bytes, null, .of(method, false));
        for (self.ports.items) |port| port.putEvent(bytes, null, .of(method, false));
    }

    /// The port whose context a target is in, if it is said and known.
    fn ownerOf(self: *Hub, params: ?Value) ?*Port {
        const id = string(member(member(params, "targetInfo"), "browserContextId")) orelse return null;
        for (self.contexts.items) |context| if (std.mem.eql(u8, context.id, id)) return context.port;
        return null;
    }

    /// Learns of a session that begins or ends without a command for it, such as one of a
    /// frame, which belongs to whoever has the page. `parent` is null for the browser.
    fn noteTarget(self: *Hub, method: []const u8, params: ?Value, parent: ?*Session) Allocator.Error!void {
        const id = string(member(params, "sessionId")) orelse return;
        if (std.mem.eql(u8, method, "Target.attachedToTarget")) {
            const port = if (parent) |own| own.port else self.ownerOf(params) orelse return;
            _ = try self.learn(id, port, parent);
        } else if (std.mem.eql(u8, method, "Target.detachedFromTarget")) {
            if (self.find(id)) |session| if (session != parent) self.forgetSession(session);
        }
    }

    fn find(self: *Hub, id: ?[]const u8) ?*Session {
        const own = id orelse return null;
        for (self.sessions.items) |session| if (std.mem.eql(u8, session.id, own)) return session;
        return null;
    }

    fn learn(self: *Hub, id: []const u8, port: *Port, parent: ?*Session) Allocator.Error!*Session {
        if (self.find(id)) |session| {
            session.port = port;
            return session;
        }
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        session.* = .{ .id = try self.gpa.dupe(u8, id), .port = port, .parent = parent };
        self.sessions.appendAssumeCapacity(session);
        return session;
    }

    /// With all that came from it. The browser does not answer any more what they were asked.
    fn forgetSession(self: *Hub, session: *Session) void {
        _ = self.sessions.swapRemove(std.mem.findScalar(*Session, self.sessions.items, session).?);
        while (for (self.sessions.items) |own| {
            if (own.parent == session) break own;
        } else null) |child| self.forgetSession(child);
        var index = self.pending.count();
        while (index > 0) {
            index -= 1;
            const own = self.pending.values()[index];
            if (own.session == session) self.forget(self.pending.keys()[index]);
        }
        self.gpa.free(session.id);
        self.gpa.destroy(session);
    }

    /// Keeps an event for the reply that says whose it is, if there may be one.
    fn keepStray(self: *Hub, bytes: []const u8) Allocator.Error!void {
        if (!self.isAttaching()) return;
        if (self.strays.items.len == MAX_STRAYS or self.stray_bytes + bytes.len > MAX_STRAY_BYTES) {
            self.has_lost_strays = true;
            return;
        }
        try self.strays.ensureUnusedCapacity(self.gpa, 1);
        self.strays.appendAssumeCapacity(try self.gpa.dupe(u8, bytes));
        self.stray_bytes += bytes.len;
    }

    fn isAttaching(self: *const Hub) bool {
        return for (self.pending.values()) |own| {
            if (own.kind == .attach) break true;
        } else false;
    }

    fn giveStrays(self: *Hub, session: *Session) void {
        // Some may have been its own.
        if (self.has_lost_strays) session.port.lose(session, true);
        for (self.strays.items) |bytes| {
            if (!std.mem.eql(u8, connection.lastSessionId(bytes) orelse "", session.id)) continue;
            // It may be one that is needed.
            session.port.putEvent(bytes, session, .{ .is_essential = true });
        }
    }

    /// Nobody is about to have a session any more.
    fn endStrays(self: *Hub) void {
        if (!self.isAttaching()) self.forgetStrays();
    }

    fn forgetStrays(self: *Hub) void {
        for (self.strays.items) |bytes| self.gpa.free(bytes);
        self.strays.clearRetainingCapacity();
        self.stray_bytes = 0;
        self.has_lost_strays = false;
    }

    /// Removes the contexts of ports that left, until `destroy` ends it. Locks.
    fn sweep(self: *Hub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.is_closed) {
            var pause: Io.Timeout = .none;
            const context = for (self.contexts.items) |*own| {
                if (!own.isLeaving() or own.is_asked) continue;
                if (own.refusals == 0 or websocket.isOver(self.io, own.next_try)) break own;
                pause = websocket.earlier(self.io, pause, own.next_try);
            } else {
                self.is_swept.waitTimeout(self.io, &self.mutex, pause) catch |err| if (err == error.Canceled) return;
                continue;
            };
            context.is_asked = true;
            const id = self.gpa.dupe(u8, context.id) catch return self.close();
            self.removeContext(id) catch |err| switch (err) {
                error.Canceled, error.ConnectionClosed => return,
                error.OutOfMemory => return self.close(),
                // The browser is busy, and has not got it.
                error.Timeout => for (self.contexts.items) |*own| {
                    if (own.port == null and self.isUnasked(own.id)) own.is_asked = false;
                },
            };
        }
    }

    fn isUnasked(self: *const Hub, context: []const u8) bool {
        return for (self.pending.values()) |own| {
            if (own.kind == .remove_context and std.mem.eql(u8, own.context, context)) break false;
        } else true;
    }

    /// Takes over the id.
    fn removeContext(self: *Hub, context: []u8) error{ Canceled, ConnectionClosed, OutOfMemory, Timeout }!void {
        const text, const id = made: {
            errdefer self.gpa.free(context);
            const timeout = milliseconds(self.io, connection.POST_MS);
            try self.pending.ensureUnusedCapacity(self.gpa, 1);
            const id = self.last_id.fetchAdd(1, .monotonic) + 1;
            const text = try std.json.Stringify.valueAlloc(self.gpa, .{ .id = id, .method = "Target.disposeBrowserContext", .params = .{ .browserContextId = context } }, .{});
            errdefer self.gpa.free(text);
            try self.takeTurn(timeout);
            break :made .{ text, id };
        };
        defer self.gpa.free(text);
        // Others may have taken the room while this one waited.
        self.pending.put(self.gpa, id, .{ .port = null, .kind = .remove_context, .context = context }) catch |err| {
            self.gpa.free(context);
            self.finishTurn();
            return err;
        };
        self.write(id, text, milliseconds(self.io, connection.POST_MS)) catch |err| return if (err == error.Timeout) error.Timeout else error.ConnectionClosed;
    }

    /// Whether something of those that left is still there, or on its way. What the browser
    /// does not want to remove does not count.
    fn hasLeftovers(self: *const Hub) bool {
        for (self.contexts.items) |*own| if (own.isLeaving()) return true;
        for (self.pending.values()) |own| if (own.port == null and own.kind == .make_context) return true;
        return false;
    }
};

/// The end of the hub for one connection. For one task at a time, as that is.
///
/// Events that find no room in the inbox are dropped, first those that only tell something.
/// The sessions that they were for are told, as if they had been dropped there.
pub const Port = struct {
    hub: *Hub,
    inbox: std.Deque(Item) = .empty,
    changed: Io.Condition = .init,
    event_count: usize = 0,
    event_bytes: usize = 0,
    reply_bytes: usize = 0,
    /// It has not read for too long.
    is_cut_off: bool = false,
    has_new_loss: bool = false,
    /// What `receive` gave last.
    last: []u8 = &.{},

    const Item = struct { bytes: []u8, is_event: bool };

    pub const Loss = struct { count: usize, is_essential: bool };

    /// Gives up all that is on its way, and waits until the contexts are gone that were made
    /// through this port and not removed.
    pub fn deinit(self: *Port) void {
        const hub = self.hub;
        const gpa = hub.gpa;
        const io = hub.io;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        _ = hub.ports.swapRemove(std.mem.findScalar(*Port, hub.ports.items, self).?);
        while (for (hub.sessions.items) |own| {
            if (own.port == self) break own;
        } else null) |session| hub.forgetSession(session);
        for (hub.pending.values()) |*own| if (own.port == self) {
            own.port = null;
        };
        for (hub.contexts.items) |*own| if (own.port == self) {
            own.port = null;
        };
        self.empty();
        self.inbox.deinit(gpa);
        gpa.free(self.last);
        gpa.destroy(self);
        if (!hub.hasLeftovers()) return;
        hub.is_swept.broadcast(io);
        const timeout = milliseconds(io, LEAVE_MS);
        while (hub.hasLeftovers() and !hub.is_closed) hub.is_swept.waitTimeout(io, &hub.mutex, timeout) catch return;
    }

    pub fn nextId(self: *Port) u32 {
        return self.hub.last_id.fetchAdd(1, .monotonic) + 1;
    }

    pub fn isClosed(self: *const Port) bool {
        self.hub.mutex.lockUncancelable(self.hub.io);
        defer self.hub.mutex.unlock(self.hub.io);
        return self.hub.is_closed or self.is_cut_off;
    }

    /// Sends a command as `pipe.Client.send` does, after those of others that came before it.
    /// After `error.Canceled` nothing was sent. When half of a message is all that the browser
    /// takes in time, that is the end for all ports.
    pub fn send(self: *Port, command: Command, timeout: Io.Timeout) !void {
        const hub = self.hub;
        const deadline = timeout.toDeadline(hub.io);
        const kind: Hub.Kind = .of(command.method);
        var context: []u8 = if (kind == .remove_context) try contextOf(hub.gpa, command.text) else &.{};
        errdefer hub.gpa.free(context);
        try hub.mutex.lock(hub.io);
        defer hub.mutex.unlock(hub.io);
        try hub.takeTurn(deadline);
        {
            errdefer hub.finishTurn();
            if (self.is_cut_off) return error.ConnectionClosed;
            try hub.pending.put(hub.gpa, command.id, .{
                .port = self,
                .session = if (command.session.len > 0) hub.find(command.session) else null,
                .kind = kind,
                .context = context,
            });
        }
        context = &.{};
        try hub.write(command.id, command.text, deadline);
    }

    /// The context that a command removes, or empty.
    fn contextOf(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const command = connection.parse(Value, arena_state.allocator(), text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
        return gpa.dupe(u8, string(member(member(command, "params"), "browserContextId")) orelse "");
    }

    /// The next message for this port, which is valid until the next call. Gives all that is
    /// there before `error.ConnectionClosed`, unless it was cut off.
    pub fn receive(self: *Port, timeout: Io.Timeout) error{ Canceled, ConnectionClosed, Timeout }![]const u8 {
        const hub = self.hub;
        const deadline = timeout.toDeadline(hub.io);
        try hub.mutex.lock(hub.io);
        defer hub.mutex.unlock(hub.io);
        while (true) {
            if (self.inbox.popFront()) |item| {
                if (item.is_event) {
                    self.event_count -= 1;
                    self.event_bytes -= item.bytes.len;
                } else self.reply_bytes -= item.bytes.len;
                hub.gpa.free(self.last);
                self.last = item.bytes;
                return item.bytes;
            }
            if (hub.is_closed or self.is_cut_off) return error.ConnectionClosed;
            try self.changed.waitTimeout(hub.io, &hub.mutex, deadline);
        }
    }

    /// Whether `takeLoss` has something for a session. Asking ends that.
    pub fn hasNewLoss(self: *Port) bool {
        self.hub.mutex.lockUncancelable(self.hub.io);
        defer self.hub.mutex.unlock(self.hub.io);
        defer self.has_new_loss = false;
        return self.has_new_loss;
    }

    /// What was dropped for a session since the last time.
    pub fn takeLoss(self: *Port, session_id: []const u8) ?Loss {
        self.hub.mutex.lockUncancelable(self.hub.io);
        defer self.hub.mutex.unlock(self.hub.io);
        const session = self.hub.find(session_id) orelse return null;
        if (session.dropped == 0) return null;
        defer {
            session.dropped = 0;
            session.has_lost = false;
        }
        return .{ .count = session.dropped, .is_essential = session.has_lost };
    }

    // The caller of all below has the lock.

    fn empty(self: *Port) void {
        while (self.inbox.popFront()) |item| self.hub.gpa.free(item.bytes);
        self.event_count = 0;
        self.event_bytes = 0;
        self.reply_bytes = 0;
    }

    fn put(self: *Port, item: Item) Allocator.Error!void {
        try self.inbox.pushBack(self.hub.gpa, item);
        self.changed.broadcast(self.hub.io);
    }

    fn putReply(self: *Port, bytes: []const u8) Allocator.Error!void {
        if (self.is_cut_off) return;
        const count = self.inbox.len - self.event_count;
        if (count >= MAX_REPLIES or (count > 0 and self.reply_bytes + bytes.len > MAX_REPLY_BYTES)) {
            self.is_cut_off = true;
            self.empty();
            return self.changed.broadcast(self.hub.io);
        }
        const own = try self.hub.gpa.dupe(u8, bytes);
        errdefer self.hub.gpa.free(own);
        try self.put(.{ .bytes = own, .is_event = false });
        self.reply_bytes += own.len;
    }

    const Weight = struct {
        is_essential: bool = false,
        /// Says that a session is over, for which there always is room. There is one for each.
        is_end: bool = false,

        /// What a session says of others that it debugs is not about itself.
        fn of(method: []const u8, has_session: bool) Weight {
            return .{
                .is_essential = connection.essential.has(method),
                .is_end = connection.isEnd(method) and (!has_session or std.mem.startsWith(u8, method, "Inspector.")),
            };
        }
    };

    /// `session` is told when the event is dropped. Without memory for it, it is.
    fn putEvent(self: *Port, bytes: []const u8, session: ?*Hub.Session, weight: Weight) void {
        if (self.is_cut_off) return;
        const max_events = if (weight.is_essential) MAX_EVENTS else MAX_EVENTS / 4 * 3;
        const max_bytes = if (weight.is_essential) MAX_EVENT_BYTES else MAX_EVENT_BYTES / 4 * 3;
        const has_room = weight.is_end or self.event_count == 0 or (self.event_count < max_events and self.event_bytes + bytes.len <= max_bytes);
        if (has_room) if (self.enqueue(bytes)) return else |_| {};
        self.lose(session, weight.is_essential);
    }

    fn enqueue(self: *Port, bytes: []const u8) Allocator.Error!void {
        const own = try self.hub.gpa.dupe(u8, bytes);
        errdefer self.hub.gpa.free(own);
        try self.put(.{ .bytes = own, .is_event = true });
        self.event_count += 1;
        self.event_bytes += own.len;
    }

    fn lose(self: *Port, session: ?*Hub.Session, is_essential: bool) void {
        const own = session orelse return;
        own.dropped += 1;
        if (is_essential) own.has_lost = true;
        self.has_new_loss = true;
        // It may be what somebody waits for.
        self.changed.broadcast(self.hub.io);
    }
};

const testing = std.testing;
const Connection = connection.Connection;

/// Two workers, and the browser is the other end of the pipes.
const Rig = struct {
    loop: pipe.Loop,
    hub: *Hub,
    ports: [2]*Port,
    workers: [2]*Connection,
    has_peer: bool = true,
    has_left: [2]bool = .{ false, false },

    fn init() !Rig {
        const loop: pipe.Loop = try .init();
        const first = try Hub.create(testing.allocator, testing.io, loop.client);
        const second = try first.hub.connect();
        return .{ .loop = loop, .hub = first.hub, .ports = .{ first, second }, .workers = .{
            try .create(testing.allocator, testing.io, .{ .hub = first }),
            try .create(testing.allocator, testing.io, .{ .hub = second }),
        } };
    }

    fn deinit(self: *Rig) void {
        // Then nobody waits for an answer to what is removed.
        self.kill();
        for (0..self.workers.len) |index| self.leave(index);
        self.hub.destroy();
    }

    fn kill(self: *Rig) void {
        if (self.has_peer) self.loop.peer.deinit();
        self.has_peer = false;
    }

    fn leave(self: *Rig, index: usize) void {
        if (self.has_left[index]) return;
        const worker = self.workers[index];
        while (worker.sessions.items.len > 0) worker.detach(worker.sessions.items[0]);
        worker.destroy();
        self.has_left[index] = true;
    }

    fn expectCommand(self: *Rig, json: []const u8) !void {
        try testing.expectEqualStrings(json, try self.loop.hear());
    }

    /// Attaches a worker to a target. The browser says `before` ahead of its reply.
    fn attach(self: *Rig, index: usize, target: []const u8, session: []const u8, before: []const u8) !*connection.Session {
        const id = self.hub.last_id.load(.monotonic) + 1;
        var buffer: [1024]u8 = undefined;
        // It may answer before it is asked, but only what somebody asked gets there.
        var task = try testing.io.concurrent(answer, .{ &self.loop, "Target.attachToTarget", try std.mem.print(&buffer, "{s}{{\"id\":{d},\"result\":{{\"sessionId\":\"{s}\"}}}}\x00", .{ before, id, session }) });
        defer task.cancel(testing.io) catch {};
        const own = try self.workers[index].attach(target, soon());
        try task.await(testing.io);
        return own;
    }

    fn makeContext(self: *Rig, index: usize, arena: Allocator, context: []const u8) !void {
        const id = self.hub.last_id.load(.monotonic) + 1;
        var buffer: [256]u8 = undefined;
        var task = try testing.io.concurrent(answer, .{ &self.loop, "Target.createBrowserContext", try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{\"browserContextId\":\"{s}\"}}}}\x00", .{ id, context }) });
        defer task.cancel(testing.io) catch {};
        _ = try self.workers[index].callToMake(arena, .context, "Target.createBrowserContext", struct {}{}, soon());
        try task.await(testing.io);
    }
};

/// Waits for a command and answers it.
fn answer(loop: *pipe.Loop, method: []const u8, text: []const u8) anyerror!void {
    const command = try loop.hear();
    errdefer std.debug.print("{s} is not {s}\n", .{ command, method });
    try testing.expect(std.mem.find(u8, command, method) != null);
    try loop.write(text);
}

fn soon() Io.Timeout {
    return milliseconds(testing.io, 10_000);
}

const Listener = struct {
    count: usize = 0,
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn onEvent(self: *Listener, _: []const u8, params: ?Value) !void {
        self.count += 1;
        const text = string(member(params, "n")) orelse "";
        if (self.len + text.len > self.buffer.len) return;
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
    }

    fn seen(self: *const Listener) []const u8 {
        return self.buffer[0..self.len];
    }
};

test "replies go to whoever asked, in any order" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = &rig.workers[0].root;
    const two = &rig.workers[1].root;
    const ids = [_]u32{ try one.send("A.a", struct {}{}, soon()), try two.send("B.b", struct {}{}, soon()), try one.send("C.c", struct {}{}, soon()), try two.send("D.d", struct {}{}, soon()) };
    for ([_][]const u8{ "A.a", "B.b", "C.c", "D.d" }, 1..) |method, id| {
        var buffer: [64]u8 = undefined;
        try rig.expectCommand(try std.mem.print(&buffer, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{{}}}}", .{ id, method }));
    }
    try rig.loop.write("{\"id\":4,\"result\":{\"v\":\"d\"}}\x00{\"id\":1,\"result\":{\"v\":\"a\"}}\x00{\"id\":3,\"error\":{\"message\":\"c\"}}\x00{\"id\":2,\"result\":{\"v\":\"\\ud83d\"}}\x00");
    try testing.expectError(error.BrowserRefused, one.wait(arena, ids[2], soon(), {}));
    try testing.expectEqualStrings("c", one.problem);
    try testing.expectEqualStrings("", two.problem);
    try testing.expectEqualStrings("\u{fffd}", string(member(try two.wait(arena, ids[1], soon(), {}), "v")).?);
    try testing.expectEqualStrings("a", string(member(try one.wait(arena, ids[0], soon(), {}), "v")).?);
    try testing.expectEqualStrings("d", string(member(try two.wait(arena, ids[3], soon(), {}), "v")).?);
    // Nobody has the ids of another one, although each connection counts for itself.
    for (rig.workers) |worker| try testing.expectEqual(0, worker.pending.count());
    try testing.expectEqual(0, rig.hub.pending.count());
}

/// Asks many times, each time for something else, and checks the answers.
fn askOften(worker: *Connection, name: u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (0..200) |index| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        // Some of them do not fit into the pipe at once.
        const text = try std.fmt.allocPrint(arena, "{c}{d}{s}", .{ name, index, if (index % 20 == 0) &@as([200_000]u8, @splat(name)) else "" });
        const result = try worker.call(arena, "A.a", .{ .text = text }, soon(), {});
        try testing.expectEqualStrings(text, string(member(result, "text")).?);
    }
}

fn echo(loop: *pipe.Loop, count: usize) anyerror!void {
    for (0..count) |_| {
        const bytes = try loop.peer.receive(.none);
        const command = try std.json.parseFromSlice(struct { id: u32, params: struct { text: []const u8 } }, testing.allocator, bytes, .{ .ignore_unknown_fields = true });
        defer command.deinit();
        const reply = try std.json.Stringify.valueAlloc(testing.allocator, .{ .id = command.value.id, .result = .{ .text = command.value.params.text } }, .{});
        defer testing.allocator.free(reply);
        try loop.write(reply);
        try loop.write("\x00");
    }
}

test "workers that ask at the same time do not mix their messages" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var browser = try testing.io.concurrent(echo, .{ &rig.loop, 400 });
    defer browser.cancel(testing.io) catch {};
    var other = try testing.io.concurrent(askOften, .{ rig.workers[1], 'b' });
    defer other.cancel(testing.io) catch {};
    try askOften(rig.workers[0], 'a');
    try other.await(testing.io);
    try browser.await(testing.io);
}

test "events go to whoever has the session, also those that come before the reply" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const early = "{\"method\":\"Target.attachedToTarget\",\"params\":{\"sessionId\":\"S1\",\"targetInfo\":{\"targetId\":\"T1\"}}}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"x\"},\"sessionId\":\"S9\"}\x00";
    const one = try rig.attach(0, "T1", "S1", early);
    const two = try rig.attach(1, "T2", "S2", "{\"method\":\"E.e\",\"params\":{\"n\":\"y\"},\"sessionId\":\"S1\"}\x00");
    try rig.loop.write("{\"method\":\"E.e\",\"params\":{\"n\":\"2\"},\"sessionId\":\"S2\"}\x00{\"method\":\"E.e\",\"params\":{\"n\":\"1\"},\"sessionId\":\"S1\"}\x00");
    var first: Listener = .{};
    var second: Listener = .{};
    while (second.count < 1) try testing.expect(try two.pump(soon(), &second));
    while (first.count < 2) try testing.expect(try one.pump(soon(), &first));
    try testing.expectEqualStrings("y1", first.seen());
    try testing.expectEqualStrings("2", second.seen());
    try testing.expectEqual(0, rig.hub.strays.items.len);

    // The hub has learned of a session from its reply before it reads on. What was there
    // before anybody could know is kept for the port.
    const id = try rig.workers[1].root.send("Target.attachToTarget", .{ .targetId = "T3" }, soon());
    var buffer: [256]u8 = undefined;
    try rig.loop.write("{\"method\":\"Page.lifecycleEvent\",\"params\":{\"n\":\"early\"},\"sessionId\":\"S3\"}\x00");
    try rig.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{\"sessionId\":\"S3\"}}}}\x00", .{id}));
    try testing.expect(std.mem.startsWith(u8, try rig.ports[1].receive(soon()), "{\"id\":"));
    try testing.expect(std.mem.find(u8, try rig.ports[1].receive(soon()), "early") != null);
}

test "sessions within a session belong to whoever has that, and end with it" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const one = try rig.attach(0, "T1", "S1", "");
    var listener: Listener = .{};
    try rig.loop.write("{\"method\":\"Target.attachedToTarget\",\"params\":{\"n\":\"a\",\"sessionId\":\"F1\"},\"sessionId\":\"S1\"}\x00" ++
        "{\"method\":\"Target.attachedToTarget\",\"params\":{\"n\":\"b\",\"sessionId\":\"W1\"},\"sessionId\":\"F1\"}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"c\"},\"sessionId\":\"W1\"}\x00" ++
        "{\"method\":\"E.e\",\"params\":{\"n\":\"d\"},\"sessionId\":\"S1\"}\x00");
    for ([_][]const u8{ "\"a\"", "\"b\"", "\"c\"", "\"d\"" }) |part| try testing.expect(std.mem.find(u8, try rig.ports[0].receive(soon()), part) != null);
    try testing.expectEqual(3, rig.hub.sessions.items.len);
    try rig.loop.write("{\"method\":\"Target.detachedFromTarget\",\"params\":{\"sessionId\":\"S1\",\"targetId\":\"T1\"}}\x00");
    try testing.expectError(error.PageClosed, one.pump(soon(), &listener));
    try testing.expectEqual(0, rig.hub.sessions.items.len);
    try testing.expectEqual(0, rig.ports[1].inbox.len);
}

test "events of the browser go to the one that they concern, or to all" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try rig.makeContext(1, arena_state.allocator(), "C2");
    try rig.loop.write("{\"method\":\"Target.targetCreated\",\"params\":{\"targetInfo\":{\"targetId\":\"own\",\"browserContextId\":\"C2\"}}}\x00" ++
        "{\"method\":\"Target.targetCreated\",\"params\":{\"targetInfo\":{\"targetId\":\"any\",\"browserContextId\":\"C0\"}}}\x00" ++
        "{\"method\":\"Target.targetCrashed\",\"params\":{\"targetId\":\"all\"}}\x00");
    for ([_][]const u8{ "any", "all" }) |part| try testing.expect(std.mem.find(u8, try rig.ports[0].receive(soon()), part) != null);
    for ([_][]const u8{ "own", "any", "all" }) |part| try testing.expect(std.mem.find(u8, try rig.ports[1].receive(soon()), part) != null);
}

/// Writes messages, and then something else.
fn flood(loop: *pipe.Loop, count: usize, message: []const u8, last: []const u8) anyerror!void {
    for (0..count) |_| try loop.write(message);
    try loop.write(last);
}

test "a worker that does not read loses its own events, and holds up nobody" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const slow = try rig.attach(0, "T1", "S1", "");
    const quick = try rig.attach(1, "T2", "S2", "");
    const room = MAX_EVENTS / 4 * 3;
    for ([_]struct { usize, []const u8, usize }{
        .{ room + 10, "{\"method\":\"Log.entryAdded\",\"sessionId\":\"S1\"}\x00", room },
        .{ MAX_EVENTS - room + 3, "{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S1\"}\x00", MAX_EVENTS },
    }) |case| {
        const id = try quick.send("A.a", struct {}{}, soon());
        var buffer: [96]u8 = undefined;
        var task = try testing.io.concurrent(flood, .{ &rig.loop, case[0], case[1], try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{}},\"sessionId\":\"S2\"}}\x00", .{id}) });
        defer task.cancel(testing.io) catch {};
        _ = try quick.wait(arena, id, soon(), {});
        try task.await(testing.io);
        try testing.expectEqual(case[2], rig.ports[0].event_count);
    }
    // The end of the page has room at any time.
    try rig.loop.write("{\"method\":\"Inspector.targetCrashed\",\"sessionId\":\"S1\"}\x00");
    var listener: Listener = .{};
    const start = listener.count;
    try testing.expect(try slow.pump(soon(), &listener));
    try testing.expectError(error.EventsLost, slow.pump(soon(), &listener));
    try testing.expectEqualStrings("13 events were dropped while other pages were served", slow.problem);
    try testing.expect(listener.count > start);
    while (slow.pump(soon(), &listener)) |has_event| try testing.expect(has_event) else |err| try testing.expectEqual(error.PageCrashed, err);
    try testing.expectEqual(MAX_EVENTS + 1, listener.count);
    try testing.expectEqual(0, quick.events_dropped);
}

test "the inbox is limited in bytes too, and one large event fits" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const session = try rig.attach(0, "T1", "S1", "");
    const text = try testing.allocator.alloc(u8, MAX_EVENT_BYTES);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    const message = try std.mem.concat(testing.allocator, u8, &.{ "{\"method\":\"Log.entryAdded\",\"params\":\"", text, "\",\"sessionId\":\"S1\"}\x00" });
    defer testing.allocator.free(message);
    for (0..3) |_| try rig.loop.write(message);
    try rig.loop.write("{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S1\"}\x00");
    // Something that always arrives comes last.
    try rig.loop.write("{\"method\":\"Inspector.detached\",\"sessionId\":\"S1\"}\x00");
    try testing.expectEqual(message.len - 1, (try rig.ports[0].receive(soon())).len);
    while (std.mem.find(u8, try rig.ports[0].receive(soon()), "Inspector.detached") == null) {}
    const loss = rig.ports[0].takeLoss(session.id).?;
    try testing.expect(loss.count >= 1 and loss.count <= 3);
    try testing.expectEqual(null, rig.ports[0].takeLoss(session.id));
}

test "whoever sends and never reads is cut off, and nobody else" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Echo = struct {
        fn run(loop: *pipe.Loop) anyerror!void {
            for (0..MAX_REPLIES + 2) |_| {
                const command = try std.json.parseFromSlice(struct { id: u32 }, testing.allocator, try loop.peer.receive(.none), .{ .ignore_unknown_fields = true });
                defer command.deinit();
                var buffer: [64]u8 = undefined;
                try loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{}}}}\x00", .{command.value.id}));
            }
        }
    };
    var browser = try testing.io.concurrent(Echo.run, .{&rig.loop});
    defer browser.cancel(testing.io) catch {};
    for (0..MAX_REPLIES + 1) |_| try rig.workers[0].root.post("A.a", struct {}{});
    _ = try rig.workers[1].call(arena_state.allocator(), "B.b", struct {}{}, soon(), {});
    try browser.await(testing.io);
    try testing.expect(rig.ports[0].isClosed() and !rig.ports[1].isClosed());
    try testing.expectEqual(0, rig.ports[0].inbox.len);
    try testing.expectError(error.ConnectionClosed, rig.workers[0].root.post("A.a", struct {}{}));
    try testing.expectError(error.ConnectionClosed, rig.workers[0].root.pump(soon(), {}));
}

test "the contexts of a worker that leaves are removed, also those that are still being made" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try rig.makeContext(0, arena, "C1");
    try rig.makeContext(0, arena, "C2");
    try rig.makeContext(1, arena, "C3");
    const session = try rig.attach(0, "T1", "S1", "");
    _ = try session.send("A.a", struct {}{}, soon());
    // One is removed in good order.
    {
        var task = try testing.io.concurrent(answer, .{ &rig.loop, "\"A.a\"", "" });
        try task.await(testing.io);
        task = try testing.io.concurrent(answer, .{ &rig.loop, "\"browserContextId\":\"C1\"", "{\"id\":6,\"result\":{}}\x00" });
        defer task.cancel(testing.io) catch {};
        try rig.workers[0].remove(.context, "C1", soon());
        try task.await(testing.io);
    }
    try testing.expectError(error.Timeout, rig.workers[0].callToMake(arena, .context, "Target.createBrowserContext", struct {}{}, milliseconds(testing.io, 20)));
    // The context that is still being made only comes when all others have gone.
    const Browser = struct {
        fn run(loop: *pipe.Loop, has_ended: *Io.Event) anyerror!void {
            try answer(loop, "Target.createBrowserContext", "");
            try answer(loop, "\"id\":8,\"method\":\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C2\"}", "{\"id\":5,\"result\":{},\"sessionId\":\"S1\"}\x00{\"id\":8,\"result\":{}}\x00");
            try testing.io.sleep(.fromMilliseconds(50), .awake);
            try loop.write("{\"id\":7,\"result\":{\"browserContextId\":\"C4\"}}\x00");
            try answer(loop, "\"id\":9,\"method\":\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C4\"}", "");
            has_ended.set(testing.io);
            try loop.write("{\"id\":9,\"result\":{}}\x00");
        }
    };
    var has_ended: Io.Event = .unset;
    var task = try testing.io.concurrent(Browser.run, .{ &rig.loop, &has_ended });
    defer task.cancel(testing.io) catch {};
    // Returns once they have gone.
    rig.leave(0);
    try testing.expect(has_ended.isSet());
    try task.await(testing.io);
    try testing.expectEqual(1, rig.hub.contexts.items.len);
    try testing.expectEqualStrings("C3", rig.hub.contexts.items[0].id);
    try testing.expectEqual(0, rig.hub.pending.count());
    try testing.expectEqual(0, rig.hub.sessions.items.len);

    // The other one goes on, and hears nothing of all that.
    var reply = try testing.io.concurrent(answer, .{ &rig.loop, "B.b", "{\"id\":10,\"result\":{}}\x00" });
    defer reply.cancel(testing.io) catch {};
    _ = try rig.workers[1].call(arena, "B.b", struct {}{}, soon(), {});
    try testing.expectEqual(0, rig.ports[1].inbox.len);
}

test "a context that the browser does not want to remove is not forgotten, and asked for again" {
    // It says that it gives up.
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const refused = "\"error\":{\"code\":-32000,\"message\":\"not now\"}";
    const gone = "\"error\":{\"code\":-32000,\"message\":\"Failed to find context with id C1\"}";
    // What the browser says each time, and how many contexts it is known to have then.
    for ([_]struct { []const []const u8, usize }{
        .{ &.{ refused, "\"result\":{}" }, 0 },
        .{ &.{ refused, refused, gone }, 0 },
        .{ &.{gone}, 0 },
        // It is left in peace at some time, and nobody waits for it.
        .{ &.{ refused, refused, refused }, 1 },
    }) |case| for ([_]bool{ true, false }) |is_asked_by_worker| {
        var rig: Rig = try .init();
        defer rig.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try rig.makeContext(0, arena_state.allocator(), "C1");
        const Browser = struct {
            fn run(loop: *pipe.Loop, answers: []const []const u8) anyerror!void {
                for (answers, 2..) |own, id| {
                    var buffer: [2][128]u8 = undefined;
                    try answer(loop, try std.mem.print(&buffer[0], "\"id\":{d},\"method\":\"Target.disposeBrowserContext\",\"params\":{{\"browserContextId\":\"C1\"}}", .{id}), try std.mem.print(&buffer[1], "{{\"id\":{d},{s}}}\x00", .{ id, own }));
                }
            }
        };
        var task = try testing.io.concurrent(Browser.run, .{ &rig.loop, case[0] });
        defer task.cancel(testing.io) catch {};
        if (is_asked_by_worker) try testing.expectEqual(case[0].len == 1, rig.workers[0].dispose("C1", soon()));
        const start: Io.Clock.Timestamp = .now(testing.io, .awake);
        rig.leave(0);
        try task.await(testing.io);
        try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < LEAVE_MS / 2);
        try testing.expectEqual(case[1], rig.hub.contexts.items.len);
        try testing.expect(!rig.hub.hasLeftovers());
    };
}

fn waitForever(worker: *Connection, has_begun: *Io.Event) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const id = try worker.root.send("A.a", struct {}{}, soon());
    has_begun.set(testing.io);
    _ = try worker.root.wait(arena_state.allocator(), id, soon(), {});
}

test "all workers hear at once that the browser has gone" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var has_begun: [2]Io.Event = @splat(.unset);
    var tasks: [2]Io.Future(anyerror!void) = undefined;
    for (&tasks, rig.workers, &has_begun) |*task, worker, *event| task.* = try testing.io.concurrent(waitForever, .{ worker, event });
    defer for (&tasks) |*task| task.cancel(testing.io) catch {};
    for (&has_begun) |*event| try event.waitTimeout(testing.io, soon());
    try rig.loop.write("{\"id\":7,\"result\":{}}\x00{\"half");
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    rig.kill();
    for (&tasks) |*task| try testing.expectError(error.ConnectionClosed, task.await(testing.io));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 5_000);
    for (rig.workers) |worker| {
        try testing.expect(worker.isClosed());
        try testing.expectError(error.ConnectionClosed, worker.root.post("B.b", struct {}{}));
    }
    try testing.expectError(error.ConnectionClosed, rig.hub.connect());
}

test "a worker that is stopped leaves the others alone" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (0..20) |_| {
        var has_begun: Io.Event = .unset;
        var task = try testing.io.concurrent(waitForever, .{ rig.workers[0], &has_begun });
        try has_begun.waitTimeout(testing.io, soon());
        try testing.expectError(error.Canceled, task.cancel(testing.io));
        _ = try rig.loop.hear();
        const id = try rig.workers[1].root.send("B.b", struct {}{}, soon());
        _ = try rig.loop.hear();
        var buffer: [96]u8 = undefined;
        // The first one is for nobody any more.
        try rig.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{{}}}}\x00{{\"id\":{d},\"result\":{{}}}}\x00", .{ id - 1, id }));
        _ = try rig.workers[1].root.wait(arena_state.allocator(), id, soon(), {});
    }
    // Nor is a message cut in two when it is stopped in the middle of it.
    const large = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    const Sender = struct {
        fn run(port: *Port, text: []const u8) anyerror!void {
            try port.send(.{ .id = port.nextId(), .method = "A.a", .session = "", .text = text }, soon());
        }
    };
    var sender = try testing.io.concurrent(Sender.run, .{ rig.ports[0], large });
    while (!isBusy(rig.hub)) try testing.io.sleep(.fromMilliseconds(1), .awake);
    var stopper = try testing.io.concurrent(Io.Future(anyerror!void).cancel, .{ &sender, testing.io });
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectEqualStrings(large, try rig.loop.hear());
    stopper.await(testing.io) catch |err| try testing.expectEqual(error.Canceled, err);
    try rig.workers[1].root.post("C.c", struct {}{});
    try testing.expect(std.mem.find(u8, try rig.loop.hear(), "C.c") != null);
}

fn isBusy(hub: *Hub) bool {
    hub.mutex.lockUncancelable(testing.io);
    defer hub.mutex.unlock(testing.io);
    return hub.is_writing;
}

test "half a message is the end for all, and a wait for the turn is not" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const large = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    const Sender = struct {
        fn run(worker: *Connection, text: []const u8) anyerror!void {
            _ = try worker.root.send("A.a", .{ .text = text }, milliseconds(testing.io, 500));
        }
    };
    var sender = try testing.io.concurrent(Sender.run, .{ rig.workers[0], large });
    defer sender.cancel(testing.io) catch {};
    while (!isBusy(rig.hub)) try testing.io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectError(error.Timeout, rig.workers[1].root.send("B.b", struct {}{}, milliseconds(testing.io, 20)));
    try testing.expect(!rig.workers[1].isClosed());
    // The browser takes no more of it.
    try testing.expectError(error.ConnectionClosed, rig.workers[1].root.pump(soon(), {}));
    try testing.expectError(error.Timeout, sender.await(testing.io));
    for (rig.workers) |worker| try testing.expectError(error.ConnectionClosed, worker.root.post("C.c", struct {}{}));
}

test "without memory nobody waits in vain" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    for (0..200) |count| {
        errdefer std.debug.print("after {d} allocations\n", .{count});
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var loop: pipe.Loop = try .init();
        const port = try Hub.create(failing.allocator(), testing.io, loop.client);
        const worker: *Connection = try .create(testing.allocator, testing.io, .{ .hub = port });
        const hub = port.hub;
        defer hub.destroy();
        defer worker.destroy();
        defer loop.peer.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const id = try worker.root.send("Target.attachToTarget", struct {}{}, soon());
        failing.fail_index = failing.alloc_index + count;
        try loop.write("{\"method\":\"E.e\",\"sessionId\":\"S1\"}\x00{\"id\":1,\"result\":{\"sessionId\":\"S1\"}}\x00");
        const result = worker.root.wait(arena_state.allocator(), id, soon(), {});
        const has_all = !failing.has_induced_failure;
        if (result) |_| {} else |err| try testing.expectEqual(error.ConnectionClosed, err);
        if (has_all and count > 5) break;
    } else return error.TestNeverEnoughMemory;
}
