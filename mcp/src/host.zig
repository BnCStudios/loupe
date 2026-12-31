//! The browser with its sessions, pages and waits, and the tools that scripts call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const loupe = @import("loupe");
const turret = @import("turret");
const Call = turret.registry.Call;
const Data = turret.data.Data;
const Outcome = turret.registry.Outcome;
const member = loupe.connection.member;
const string = loupe.connection.string;
const isOver = loupe.websocket.isOver;
const milliseconds = loupe.websocket.milliseconds;
const budget = @import("budget.zig");
const expressions = @import("expression.zig");
const observe = @import("observe.zig");
const views = @import("snapshot.zig");
const Ref = views.Ref;
const Page = loupe.Page;
const Patience = loupe.locator.Wait;

pub const MAX_SESSIONS: usize = 8;
/// Of all sessions together.
pub const MAX_PAGES: usize = 16;
/// Most waits remembered. The oldest one makes room.
const MAX_WAITS: usize = 64;
/// Most actions in one call.
const MAX_ACTIONS: usize = 64;
/// Longest wait for a page to answer one command.
const COMMAND_MS: u32 = 10_000;
const MAX_ACTION_MS: u32 = 30_000;
const MAX_WAIT_MS: u32 = 10 * 60_000;
const MAX_VALUE_BYTES: usize = 256 * 1024;
const MAX_MESSAGE_BYTES: usize = 2_000;
const MAX_ERROR_BYTES: usize = 300;
const TOO_LATE = "it took longer than `timeout_ms`";
/// Most memory kept from one try of an action to the next.
const SCRATCH_BYTES: usize = 1 << 20;
const VIEWPORT = .{ 1280, 720 };

const Session = struct {
    /// Empty until a script has it.
    name: []u8 = &.{},
    context: loupe.Context,

    /// Not to be moved, because its tabs point to it.
    fn create(gpa: Allocator, browser: *loupe.Browser) !*Session {
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{ .context = try browser.newContext() };
        return self;
    }

    /// All its tabs must be gone.
    fn destroy(self: *Session, gpa: Allocator) void {
        self.context.deinit();
        gpa.free(self.name);
        gpa.destroy(self);
    }
};

const Tab = struct {
    /// Empty until a script has it.
    name: []u8 = &.{},
    session: *Session,
    page: Page,
    /// The loaders of the documents that were looked at. A ref has the place in this list,
    /// counted from 1. None is forgotten, because then its place would mean another one.
    documents: std.ArrayList([]u8) = .empty,
    history: views.History,

    fn create(gpa: Allocator, session: *Session) !*Tab {
        const self = try gpa.create(Tab);
        errdefer gpa.destroy(self);
        self.* = .{ .session = session, .page = try session.context.newPage(), .history = .{ .gpa = gpa } };
        errdefer self.page.deinit();
        self.page.timeout_ms = COMMAND_MS;
        try self.page.setViewport(VIEWPORT[0], VIEWPORT[1], 1);
        return self;
    }

    fn destroy(self: *Tab, gpa: Allocator) void {
        self.page.deinit();
        self.history.deinit();
        for (self.documents.items) |loader| gpa.free(loader);
        self.documents.deinit(gpa);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    fn documentNumber(self: *const Tab, loader: []const u8) ?u32 {
        for (self.documents.items, 1..) |own, number| if (std.mem.eql(u8, own, loader)) return @intCast(number);
        return null;
    }

    /// Reads the page, and makes a revision of it if it is not as the last one. With
    /// `max_bytes` it has only the nodes for which an answer has room, and those are all
    /// that the caller has seen then.
    fn look(self: *Tab, host: *const Host, max_bytes: ?usize) !*const views.History.Revision {
        const gpa = host.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        // Holds the nodes that are left out as well.
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const seen = try observe.allBy(&self.page, if (max_bytes == null) arena.allocator() else scratch.allocator(), .{ .is_whole = max_bytes != null });
        const document = self.documentNumber(seen.frame.loader) orelse new: {
            const own = try gpa.dupe(u8, seen.frame.loader);
            errdefer gpa.free(own);
            try self.documents.append(gpa, own);
            break :new @as(u32, @intCast(self.documents.items.len));
        };
        // Both of any length still leave most of the answer for the nodes.
        const share = @min(views.MAX_URL_BYTES, (max_bytes orelse std.math.maxInt(usize)) / 8);
        const url: views.Text = try .within(arena.allocator(), seen.frame.url, share);
        const title: views.Text = try .within(arena.allocator(), seen.title, share);
        const view: views.View = .{ .document = document, .url = url, .title = title, .nodes = seen.nodes, .cut = seen.cut, .cut_controls = seen.cut_controls, .max_bytes = max_bytes };
        // Before `add` gets the arena, which it copies.
        const own = if (max_bytes == null) view else try PageTools.fit(arena.allocator(), scratch.allocator(), self, view, host.options.maxSnapshotBytes());
        return self.history.add(arena, own);
    }
};

/// What a script waits for.
const Condition = union(enum) {
    /// The document of this navigation, and of no other one.
    loaded: loupe.page.Navigation,
    url: []const u8,
    expression: []const u8,
    element: struct { target: Target, state: loupe.locator.State },

    /// Where the page is once it is so, or null when it was not so within `limit_ms`.
    fn reach(self: Condition, arena: Allocator, tab: *Tab, limit_ms: u32) !?Where {
        const patience: Patience = .init(&tab.page, .{ .timeout_ms = limit_ms });
        tab.page.cutoff = patience.last;
        defer tab.page.cutoff = .none;
        while (try self.waitFor(tab, patience.left())) {
            const where = try whereIs(arena, tab);
            // The page can have gone on before it said where it is.
            if (self != .loaded or try self.waitFor(tab, 0)) return where;
        }
        return null;
    }

    /// Returns false when it was not so within `limit_ms`, and then `Page.problem` has the
    /// reason.
    fn waitFor(self: Condition, tab: *Tab, limit_ms: u32) !bool {
        self.expect(tab, limit_ms) catch |err| return if (err == error.Timeout or err == error.ElementNotFound) false else err;
        return true;
    }

    fn expect(self: Condition, tab: *Tab, limit_ms: u32) !void {
        const page = &tab.page;
        switch (self) {
            .loaded => |navigation| try page.waitForNavigation(navigation, .load, limit_ms),
            .url => |pattern| try loupe.expect.waitForUrl(page, pattern, .{ .timeout_ms = limit_ms }),
            .expression => |expression| {
                if (!expressions.isReadOnly(expression, .wait)) page.endRedirects();
                page.waitForFunction(expression, limit_ms) catch |err| {
                    if (err == error.Timeout) try page.setProblem("the expression is not true");
                    return err;
                };
            },
            .element => |own| try (try own.target.locator(page)).waitFor(own.state, .{ .timeout_ms = limit_ms }),
        }
    }
};

const Wait = struct {
    key: []const u8,
    /// Holds the texts of this wait, and its answer.
    arena: std.heap.ArenaAllocator,
    /// The name of the page, which may be closed meanwhile.
    page: []const u8,
    condition: Condition,
    /// Counted from the call of the tool.
    deadline: Io.Timeout,
    /// Why it was not so when it was last looked at.
    problem: []const u8,
    answer: ?turret.engine.Answer = null,
};

/// Names an element without a ref.
const Target = struct {
    role: ?[]const u8 = null,
    name: ?[]const u8 = null,
    text: ?[]const u8 = null,
    label: ?[]const u8 = null,
    test_id: ?[]const u8 = null,
    css: ?[]const u8 = null,
    exact: bool = false,
    nth: ?u32 = null,

    /// The fields that `args` has of the same names.
    fn of(args: anytype) Target {
        var self: Target = .{};
        inline for (@typeInfo(Target).@"struct".field_names) |name| @field(self, name) = @field(args, name);
        return self;
    }

    fn count(self: Target) usize {
        var given: usize = 0;
        for ([_]?[]const u8{ self.role, self.text, self.label, self.test_id, self.css }) |one| given += @intFromBool(one != null);
        return given;
    }

    fn locator(self: Target, page: *Page) error{NoTarget}!loupe.Locator {
        const found = if (self.role) |role|
            page.getByRole(role, .{ .name = self.name, .exact = self.exact })
        else if (self.text) |text|
            page.getByText(text, .{ .exact = self.exact })
        else if (self.label) |label|
            page.getByLabel(label, .{ .exact = self.exact })
        else if (self.test_id) |id|
            page.getByTestId(id)
        else if (self.css) |css|
            page.locator(css)
        else
            return error.NoTarget;
        return if (self.nth) |index| found.nth(index) else found;
    }

    fn dupe(self: Target, arena: Allocator) Allocator.Error!Target {
        var own = self;
        inline for (.{ "role", "name", "text", "label", "test_id", "css" }) |name| {
            if (@field(self, name)) |text| @field(own, name) = try arena.dupe(u8, text);
        }
        return own;
    }
};

pub const Options = struct {
    launch: loupe.LaunchOptions = .{},
    /// Set when the program is to end. All tools fail from then on.
    stop: ?*const std.atomic.Value(bool) = null,
    /// How long a tool waits itself, before it lets the script be suspended.
    inline_ms: u32 = 5_000,
    /// How long `resume` waits before it says that there is nothing yet.
    resume_ms: u32 = 20_000,
    /// Most tokens of a snapshot, also if a script asks for more or does not ask.
    max_snapshot_tokens: ?u32 = null,

    fn maxSnapshotBytes(self: Options) ?usize {
        return @as(usize, self.max_snapshot_tokens orelse return null) *| budget.TOKEN_BYTES;
    }
};

/// Starts Chromium and makes one session with a tab, in a task of its own. It has nothing
/// of the host, and lives on the heap because the host may still move. What it made belongs
/// to the task until that is over, and to who ended it from then on.
const Start = struct {
    gpa: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    launch: loupe.LaunchOptions,
    task: Io.Future(void) = undefined,
    is_done: Io.Event = .unset,
    browser: ?*loupe.Browser = null,
    /// With the session of its own.
    tab: ?*Tab = null,

    fn run(self: *Start) void {
        defer self.is_done.set(self.io);
        // Who asks for a session tries again, and gets the error.
        self.browser = launchBrowser(self.gpa, self.io, self.environ_map, self.launch) catch return;
        // Without a tab there is still a browser.
        const session = Session.create(self.gpa, self.browser.?) catch return;
        self.tab = Tab.create(self.gpa, session) catch return session.destroy(self.gpa);
    }
};

/// On the heap, because contexts point to it.
fn launchBrowser(gpa: Allocator, io: Io, environ_map: *const Environ.Map, options: loupe.LaunchOptions) !*loupe.Browser {
    const browser = try gpa.create(loupe.Browser);
    errdefer gpa.destroy(browser);
    browser.* = try .launch(gpa, io, environ_map, options);
    return browser;
}

/// Must not move once `context` or `waiter` was called.
pub const Host = struct {
    gpa: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    options: Options,
    /// Started for the first session, or by `warm`.
    browser: ?*loupe.Browser = null,
    /// Goes on in the background after `warm`.
    start: ?*Start = null,
    /// The tab, with its session, that `warm` made for the first `session.open`. No script
    /// knows it yet, so it is in none of the lists below and does not count.
    standby: ?*Tab = null,
    sessions: std.ArrayList(*Session) = .empty,
    tabs: std.ArrayList(*Tab) = .empty,
    waits: std.ArrayList(Wait) = .empty,
    last_name: u32 = 0,
    /// Part of every name, so that one from an earlier server is not taken for one of this.
    nonce: [6]u8,

    pub fn init(gpa: Allocator, io: Io, environ_map: *const Environ.Map, options: Options) Host {
        var nonce: [6]u8 = undefined;
        io.random(&nonce);
        for (&nonce) |*byte| byte.* = 'a' + byte.* % 26;
        return .{ .gpa = gpa, .io = io, .environ_map = environ_map, .options = options, .nonce = nonce };
    }

    /// Ends Chromium, with all that is open.
    pub fn deinit(self: *Host) void {
        if (self.start) |start| {
            // A Chromium that does not get anywhere is not waited for.
            start.task.cancel(self.io);
            self.takeOver(start);
        }
        self.closeAll();
        while (self.waits.pop()) |wait| {
            var own = wait;
            own.arena.deinit();
        }
        self.waits.deinit(self.gpa);
        self.tabs.deinit(self.gpa);
        self.sessions.deinit(self.gpa);
        self.* = undefined;
    }

    /// Starts Chromium in the background, with a session that is ready for the first
    /// `session.open`. There is only this one, and no other is made after it was taken: that
    /// would hold up whoever comes next, and take the memory of a tab for as long as the
    /// server runs. If anything fails, sessions are opened as without this.
    pub fn warm(self: *Host) void {
        std.debug.assert(self.browser == null and self.start == null);
        const start = self.gpa.create(Start) catch return;
        start.* = .{ .gpa = self.gpa, .io = self.io, .environ_map = self.environ_map, .launch = self.options.launch };
        start.task = self.io.concurrent(Start.run, .{start}) catch return self.gpa.destroy(start);
        self.start = start;
    }

    /// Waits for the start in the background, if there is one.
    fn finishStart(self: *Host) Io.Cancelable!void {
        const start = self.start orelse return;
        try start.is_done.wait(self.io);
        self.takeOver(start);
    }

    /// The task must be over, or about to return.
    fn takeOver(self: *Host, start: *Start) void {
        start.task.await(self.io);
        self.browser = start.browser;
        self.standby = start.tab;
        self.start = null;
        self.gpa.destroy(start);
    }

    /// Gives a script the tab that was made ahead, if there is one and it still works.
    fn takeStandby(self: *Host) Allocator.Error!?*Tab {
        const tab = self.standby orelse return null;
        if (!isAlive(tab)) {
            self.dropStandby();
            return null;
        }
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        try self.tabs.ensureUnusedCapacity(self.gpa, 1);
        const session_name = try self.newName('s');
        errdefer self.gpa.free(session_name);
        tab.name = try self.newName('p');
        tab.session.name = session_name;
        self.sessions.appendAssumeCapacity(tab.session);
        self.tabs.appendAssumeCapacity(tab);
        self.standby = null;
        return tab;
    }

    /// Reads what the tab sent so far. A tab that crashed has said so.
    fn isAlive(tab: *Tab) bool {
        _ = tab.page.pump(0) catch return false;
        return true;
    }

    fn dropStandby(self: *Host) void {
        const tab = self.standby orelse return;
        self.standby = null;
        const session = tab.session;
        tab.destroy(self.gpa);
        session.destroy(self.gpa);
    }

    fn closeAll(self: *Host) void {
        self.dropStandby();
        while (self.sessions.items.len > 0) self.closeSession(self.sessions.items[self.sessions.items.len - 1]);
        const browser = self.browser orelse return;
        browser.deinit();
        self.gpa.destroy(browser);
        self.browser = null;
    }

    fn closeSession(self: *Host, session: *Session) void {
        var index = self.tabs.items.len;
        while (index > 0) {
            index -= 1;
            if (self.tabs.items[index].session == session) self.closeTab(self.tabs.items[index]);
        }
        _ = self.sessions.orderedRemove(std.mem.findScalar(*Session, self.sessions.items, session).?);
        session.destroy(self.gpa);
    }

    fn closeTab(self: *Host, tab: *Tab) void {
        _ = self.tabs.orderedRemove(std.mem.findScalar(*Tab, self.tabs.items, tab).?);
        tab.destroy(self.gpa);
    }

    /// Handles what the pages did while no script ran, such as opening dialogs.
    pub fn pump(self: *Host) void {
        if (self.start) |start| if (start.is_done.isSet()) self.takeOver(start);
        // So that nothing piles up. Whether it still works is asked when it is taken.
        if (self.standby) |tab| _ = isAlive(tab);
        // What is wrong with a page is told to the next one who uses it.
        for (self.tabs.items) |tab| _ = tab.page.pump(0) catch false;
    }

    /// Forgets a browser that has gone, with all that was open in it.
    fn dropDeadBrowser(self: *Host) void {
        const browser = self.browser orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        // It is only noticed when something is asked. Any other error is for who comes next.
        _ = browser.control.call(scratch.allocator(), "Browser.getVersion", struct {}{}, milliseconds(self.io, COMMAND_MS), {}) catch {};
        if (browser.control.is_closed) self.closeAll();
    }

    pub fn context(self: *Host) turret.registry.Context {
        return .of(self);
    }

    pub fn waiter(self: *Host) turret.mcp.Server.Waiter {
        return .{ .context = self, .poll = poll };
    }

    fn newName(self: *Host, letter: u8) Allocator.Error![]u8 {
        self.last_name += 1;
        return std.fmt.allocPrint(self.gpa, "{c}{d}{s}", .{ letter, self.last_name, &self.nonce });
    }

    fn openSession(self: *Host) !*Session {
        if (self.browser == null) self.browser = try launchBrowser(self.gpa, self.io, self.environ_map, self.options.launch);
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        const session: *Session = try .create(self.gpa, self.browser.?);
        errdefer session.destroy(self.gpa);
        session.name = try self.newName('s');
        self.sessions.appendAssumeCapacity(session);
        return session;
    }

    fn openTab(self: *Host, session: *Session) !*Tab {
        try self.tabs.ensureUnusedCapacity(self.gpa, 1);
        const tab: *Tab = try .create(self.gpa, session);
        errdefer tab.destroy(self.gpa);
        tab.name = try self.newName('p');
        self.tabs.appendAssumeCapacity(tab);
        return tab;
    }

    fn findTab(self: *const Host, name: []const u8) ?*Tab {
        for (self.tabs.items) |tab| if (std.mem.eql(u8, tab.name, name)) return tab;
        return null;
    }

    /// Remembers what to wait for, and returns its key.
    fn addWait(self: *Host, tab: *Tab, condition: Condition, deadline: Io.Timeout) Allocator.Error![]const u8 {
        try self.waits.ensureUnusedCapacity(self.gpa, 1);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        self.last_name += 1;
        const key = try std.fmt.allocPrint(arena, "w{d}{s}", .{ self.last_name, &self.nonce });
        const page = try arena.dupe(u8, tab.name);
        const own: Condition = switch (condition) {
            .loaded => condition,
            .url => |text| .{ .url = try arena.dupe(u8, text) },
            .expression => |text| .{ .expression = try arena.dupe(u8, text) },
            .element => |element| .{ .element = .{ .target = try element.target.dupe(arena), .state = element.state } },
        };
        const problem = try arena.dupe(u8, tab.page.problem());
        if (self.waits.items.len == MAX_WAITS) {
            var oldest = self.waits.orderedRemove(0);
            oldest.arena.deinit();
        }
        self.waits.appendAssumeCapacity(.{ .key = key, .arena = arena_state, .page = page, .condition = own, .deadline = deadline, .problem = problem });
        return key;
    }

    /// For `resume`: goes on waiting for a while.
    fn poll(pointer: *anyopaque, arena: Allocator, _: []const u8, key: []const u8) error{OutOfMemory}!?turret.engine.Answer {
        const self: *Host = @ptrCast(@alignCast(pointer));
        const wait = for (self.waits.items) |*own| {
            if (std.mem.eql(u8, own.key, key)) break own;
        } else return .{ .raised = .{ .code = "WaitForgotten", .message = "this server does not remember the wait any more; look at the page again" } };
        // Another script in the same state may ask for it too.
        if (wait.answer) |answer| return answer;
        const answer = try self.settle(arena, wait) orelse return null;
        const own = wait.arena.allocator();
        wait.answer = switch (answer) {
            .value => |value| .{ .value = .{ .record = try own.dupe(Data.Field, &.{.{ .name = "url", .value = .{ .string = try own.dupe(u8, value.record[0].value.string) } }}) } },
            .raised => |failure| .{ .raised = .{ .code = failure.code, .message = try own.dupe(u8, failure.message) } },
            .failed => unreachable,
        };
        return wait.answer;
    }

    fn settle(self: *Host, arena: Allocator, wait: *Wait) error{OutOfMemory}!?turret.engine.Answer {
        const tab = self.findTab(wait.page) orelse return .{ .raised = .{ .code = "UnknownPage", .message = "the page was closed while the script waited for it" } };
        const where = self.waitOnce(arena, tab, wait) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return .{ .raised = .{ .code = @errorName(err), .message = try problemOf(arena, tab, err) } },
        } orelse return null;
        return .{ .value = turret.registry.encode(arena, where) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.NumberTooLarge => unreachable,
        } };
    }

    fn waitOnce(self: *Host, arena: Allocator, tab: *Tab, wait: *Wait) !?Where {
        try self.checkStop();
        // What came after the end does not count, although it is there now.
        if (isOver(self.io, wait.deadline)) {
            try tab.page.setProblem(wait.problem);
            return error.Timeout;
        }
        try tab.page.setProblem("");
        const left = leftOf(self.io, wait.deadline);
        const where = try wait.condition.reach(arena, tab, @min(left, self.options.resume_ms));
        // Reading can end a part of a millisecond early, and the last part of a wait is its end.
        if ((where == null and left <= self.options.resume_ms) or isOver(self.io, wait.deadline)) {
            if (where != null) try tab.page.setProblem(TOO_LATE);
            return error.Timeout;
        }
        if (where == null) wait.problem = try wait.arena.allocator().dupe(u8, tab.page.problem());
        return where;
    }

    fn checkStop(self: *const Host) error{Stopping}!void {
        if (self.options.stop) |stop| if (stop.load(.acquire)) return error.Stopping;
    }
};

/// Milliseconds up to `deadline`, or 0 when it is over, and only then.
fn leftOf(io: Io, deadline: Io.Timeout) u32 {
    const nanoseconds = @max(deadline.toDurationFromNow(io).?.raw.nanoseconds, 0);
    return @intCast(@min(@divFloor(nanoseconds + std.time.ns_per_ms - 1, std.time.ns_per_ms), MAX_WAIT_MS));
}

const Where = struct { url: []const u8 };

/// Fails if this is only the page that says that there is none.
fn whereIs(arena: Allocator, tab: *Tab) !Where {
    const now = try observe.frame(&tab.page, arena);
    if (now.is_unreachable) {
        try tab.page.setProblem(try std.fmt.allocPrint(arena, "{s} could not be loaded", .{now.url}));
        return error.PageUnreachable;
    }
    return .{ .url = now.url };
}

/// What to do about an error for which loupe has no words, because it says it all.
fn adviceOf(err: anyerror) []const u8 {
    return switch (err) {
        error.PageCrashed => "the page crashed; close it and open another one",
        error.PageClosed => "the page is gone; close it and open another one",
        error.ConnectionClosed => "the browser is gone; open a new session",
        error.Timeout => "the page did not answer in time",
        error.Stopping => "the server is stopping",
        error.NavigationSuperseded => "the page went to another address before this one was loaded; look at it with page.snapshot, or call page.goto again",
        error.BrowserNotFound => "there is no Chromium; start the server with --chrome or with CHROME set",
        else => @errorName(err),
    };
}

fn problemOf(arena: Allocator, tab: *const Tab, err: anyerror) Allocator.Error![]const u8 {
    const problem = switch (err) {
        // These are the words for an agent.
        error.NavigationSuperseded => "",
        error.PressInterrupted => try std.fmt.allocPrint(arena, "{s}. It may have been pressed already. Look at the page before you try again", .{tab.page.problem()}),
        else => tab.page.problem(),
    };
    return views.clip(arena, if (problem.len > 0) problem else adviceOf(err), MAX_MESSAGE_BYTES);
}

/// Fails with the words of loupe and a code that stays the same.
fn failed(call: *Call, tab: *const Tab, err: anyerror) anyerror {
    return call.raise(err, "{s}", .{try problemOf(call.arena, tab, err)});
}

fn hostOf(call: *Call) !*Host {
    const host = call.context(Host);
    host.checkStop() catch |err| return call.raise(err, "{s}", .{adviceOf(err)});
    return host;
}

fn tabOf(call: *Call, name: []const u8) !*Tab {
    const host = try hostOf(call);
    const tab = host.findTab(name) orelse return call.raise(error.UnknownPage, "there is no page `{s}`; session.list shows those that are open", .{name});
    try tab.page.setProblem("");
    return tab;
}

fn sessionOf(call: *Call, name: []const u8) !*Session {
    const host = try hostOf(call);
    for (host.sessions.items) |session| if (std.mem.eql(u8, session.name, name)) return session;
    return call.raise(error.UnknownSession, "there is no session `{s}`; session.list shows those that are open", .{name});
}

fn openTab(call: *Call, session: *Session) !*Tab {
    const host = call.context(Host);
    if (host.tabs.items.len == MAX_PAGES) return call.raise(error.TooManyPages, "{d} pages are open already; close one", .{MAX_PAGES});
    try host.browser.?.control.root.setProblem("");
    return host.openTab(session) catch |err| {
        const problem = host.browser.?.problem();
        return call.raise(err, "{s}", .{try views.clip(call.arena, if (problem.len > 0) problem else adviceOf(err), MAX_MESSAGE_BYTES)});
    };
}

pub const SessionTools = struct {
    pub const docs = .{
        .open = "Open a browser session with cookies and storage of its own, and an empty page in it",
        .list = "List open sessions and their pages",
        .close = "Close a session with all its pages",
    };

    pub fn open(call: *Call) !struct { session: []const u8, page: []const u8 } {
        const host = try hostOf(call);
        host.finishStart() catch |err| return call.raise(err, "{s}", .{adviceOf(error.Stopping)});
        host.dropDeadBrowser();
        if (host.sessions.items.len == MAX_SESSIONS) return call.raise(error.TooManySessions, "{d} sessions are open already; close one", .{MAX_SESSIONS});
        if (try host.takeStandby()) |tab| return .{ .session = tab.session.name, .page = tab.name };
        const session = host.openSession() catch |err| return call.raise(err, "the browser did not start: {s}", .{adviceOf(err)});
        const tab = openTab(call, session) catch |err| {
            host.closeSession(session);
            return err;
        };
        return .{ .session = session.name, .page = tab.name };
    }

    const Listed = struct { page: []const u8, url: []const u8, title: []const u8 };

    const Row = struct { session: []const u8, pages: []const Listed };

    pub fn list(call: *Call) ![]const Row {
        const host = try hostOf(call);
        host.dropDeadBrowser();
        const arena = call.arena;
        // The browser knows it, even of a page that does not answer.
        const targets = if (host.browser) |browser| (browser.control.call(arena, "Target.getTargets", struct {}{}, milliseconds(host.io, COMMAND_MS), {}) catch |err|
            return call.raise(err, "{s}", .{adviceOf(err)})) else null;
        const infos = member(targets, "targetInfos");
        const out = try arena.alloc(Row, host.sessions.items.len);
        for (out, host.sessions.items) |*row, session| {
            var pages: std.ArrayList(Listed) = .empty;
            for (host.tabs.items) |tab| if (tab.session == session) {
                var listed: Listed = .{ .page = tab.name, .url = "", .title = "" };
                if (infos != null and infos.? == .array) for (infos.?.array.items) |info| {
                    const id = string(member(info, "targetId")) orelse continue;
                    if (!std.mem.eql(u8, id, tab.page.session.target)) continue;
                    listed.url = try views.clip(arena, string(member(info, "url")) orelse "", MAX_MESSAGE_BYTES);
                    listed.title = try views.clip(arena, string(member(info, "title")) orelse "", views.MAX_TEXT_BYTES);
                };
                try pages.append(arena, listed);
            };
            row.* = .{ .session = session.name, .pages = pages.items };
        }
        return out;
    }

    pub fn close(call: *Call, args: struct { session: []const u8 }) !void {
        const session = try sessionOf(call, args.session);
        call.context(Host).closeSession(session);
    }
};

pub const PageTools = struct {
    pub const docs = .{
        .open = "Open another page in a session, which shares its cookies and storage",
        .close = "Close a page",
        .goto = "Go to an address and wait until it is loaded; a slow one suspends the script",
        .snapshot = "List what the page shows, in document order. A ref names one element for as long as it lives; use it with the revision. `cut` counts nodes that did not fit. `max_tokens` (an estimate, 2 bytes of JSON each) or `max_bytes` limits the answer: controls in the window come first, and `truncated` says what was left out",
        .changes = "What changed since revision `base`: put `upsert` over the nodes you have, drop `removed`. If `full`, forget the old nodes, `upsert` is all there is; `why` says the reason. Takes `max_tokens` and `max_bytes` too, else those of `base` hold",
        .act = "Do actions in order: click, fill, press a key, check, uncheck, select an option. Name the element by ref (with the revision you saw it in) or by role and name, text, label, test_id or css. Roles `text` and `document` are only to be read. Stops at the first that fails",
        .wait = "Wait for one of: an element to be in a state, a url such as `**/done`, or a JavaScript expression to be true. A long wait suspends the script",
        .eval = "The value of a JavaScript expression in the page, after its promise",
        .errors = "Console errors, exceptions and failed loads of the page so far",
        .screenshot = "Take a picture of the page. Return `image` from the script to see it",
    };

    const Shown = struct {
        ref: []const u8,
        /// The ref of the node above it.
        parent: ?[]const u8,
        /// The ref of the sibling before it.
        after: ?[]const u8,
        role: []const u8,
        name: []const u8,
        value: ?[]const u8,
        states: []const []const u8,
        attributes: Data,
    };

    fn show(arena: Allocator, tab: *const Tab, document: u32, nodes: []const views.Node) Allocator.Error![]const Shown {
        const out = try arena.alloc(Shown, nodes.len);
        for (out, nodes) |*shown, node| {
            const attributes = try arena.alloc(Data.Field, node.attributes.len);
            for (attributes, node.attributes) |*to, own| to.* = .{ .name = own.name, .value = .{ .string = own.value.shown } };
            shown.* = .{
                .ref = try refText(arena, tab, document, node.id),
                .parent = if (node.parent) |id| try refText(arena, tab, document, id) else null,
                .after = if (node.after) |id| try refText(arena, tab, document, id) else null,
                .role = node.role,
                .name = node.name.shown,
                .value = if (node.value) |value| value.shown else null,
                .states = node.states,
                .attributes = .{ .record = attributes },
            };
        }
        return out;
    }

    fn refText(arena: Allocator, tab: *const Tab, document: u32, id: i64) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{f}", .{Ref{ .page = tab.name, .document = document, .node = id }});
    }

    pub fn open(call: *Call, args: struct { session: []const u8 }) !struct { page: []const u8 } {
        const tab = try openTab(call, try sessionOf(call, args.session));
        return .{ .page = tab.name };
    }

    pub fn close(call: *Call, args: struct { page: []const u8 }) !void {
        const tab = try tabOf(call, args.page);
        call.context(Host).closeTab(tab);
    }

    pub fn goto(call: *Call, args: struct { page: []const u8, url: []const u8, timeout_ms: u32 = 30_000 }) !Outcome(Where) {
        const tab = try tabOf(call, args.page);
        if (!isAllowed(args.url)) return call.raise(error.UrlDenied, "only http, https, data and about addresses can be opened, not `{s}`", .{try views.clip(call.arena, args.url, views.MAX_TEXT_BYTES)});
        const deadline = milliseconds(tab.page.io, @min(args.timeout_ms, MAX_WAIT_MS));
        const navigation = tab.page.startNavigation(args.url) catch |err| return failed(call, tab, err);
        return waitOrSuspend(call, tab, .{ .loaded = navigation }, deadline, args.timeout_ms == 0);
    }

    /// Waits a while itself, and for the rest of the time the script is suspended. With
    /// `is_once` there is no time to wait, and only what is so already counts.
    fn waitOrSuspend(call: *Call, tab: *Tab, condition: Condition, deadline: Io.Timeout, is_once: bool) !Outcome(Where) {
        const host = call.context(Host);
        const left = leftOf(host.io, deadline);
        const where = condition.reach(call.arena, tab, @min(left, host.options.inline_ms)) catch |err| return failed(call, tab, err);
        if (where) |own| {
            if (is_once or !isOver(host.io, deadline)) return .{ .value = own };
            try tab.page.setProblem(TOO_LATE);
            return failed(call, tab, error.Timeout);
        }
        if (left <= host.options.inline_ms or isOver(host.io, deadline)) return failed(call, tab, error.Timeout);
        return .{ .@"suspend" = try host.addWait(tab, condition, deadline) };
    }

    /// A script comes from a model that reads pages, and files of this machine are not for
    /// it.
    fn isAllowed(url: []const u8) bool {
        return for ([_][]const u8{ "http:", "https:", "data:", "about:" }) |scheme| {
            if (std.ascii.startsWithIgnoreCase(url, scheme)) break true;
        } else false;
    }

    /// Says that nodes are missing, and what to do about it.
    const Truncated = struct {
        nodes: u32,
        interactive: u32,
        /// The limit of the answer, or null if there was only that of every snapshot.
        max_tokens: ?u32,
        max_bytes: ?u32,
        hint: []const u8,

        fn of(view: views.View) ?Truncated {
            if (view.cut == 0) return null;
            const bytes: ?u32 = if (view.max_bytes) |max| std.math.lossyCast(u32, max) else null;
            return .{
                .nodes = std.math.lossyCast(u32, view.cut),
                .interactive = std.math.lossyCast(u32, view.cut_controls),
                .max_tokens = if (bytes) |max| @intCast(max / budget.TOKEN_BYTES) else null,
                .max_bytes = bytes,
                .hint = if (bytes == null) "the end is missing; with max_tokens what is in the window comes first, or use locators or page.eval" else "what matters less is missing; ask for more, scroll, or use locators or page.eval",
            };
        }
    };

    /// How many bytes an answer may have. What the script asks for holds up to the limit of
    /// the program, and `usual` if it does not ask.
    fn limitOf(call: *Call, max_tokens: ?u32, max_bytes: ?u32, usual: ?usize) ?usize {
        const none = std.math.maxInt(usize);
        const by_tokens: usize = if (max_tokens) |tokens| @as(usize, tokens) *| budget.TOKEN_BYTES else none;
        const by_bytes: usize = max_bytes orelse none;
        const asked: usize = @min(by_tokens, by_bytes);
        const own: usize = call.context(Host).options.maxSnapshotBytes() orelse none;
        const limit: usize = @min(if (asked == none) usual orelse none else asked, own);
        return if (limit == none) null else limit;
    }

    /// How long the JSON of `value` is, as a client gets it.
    fn lengthOf(scratch: Allocator, value: anytype) error{ OutOfMemory, WriteFailed }!usize {
        var counter: Io.Writer.Discarding = .init(&.{});
        const data = turret.registry.encode(scratch, value) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.NumberTooLarge => unreachable,
        };
        turret.data.writeJson(data, &counter.writer) catch |err| switch (err) {
            error.WriteFailed => |e| return e,
            // There are neither secrets nor many levels in an answer.
            else => unreachable,
        };
        return @intCast(counter.fullCount());
    }

    const OTHER_DOCUMENT = "the page shows another document";
    const TOO_MANY_CHANGES = "the changes would take more than the limit";

    /// How long an answer with `view` is without its nodes, at most. A snapshot and the
    /// changes since any revision both have to have room for them.
    fn frameLength(scratch: Allocator, tab: *const Tab, view: views.View) !usize {
        const most = std.math.maxInt(u32);
        const missing = [_][]const u8{ OTHER_DOCUMENT, TOO_MANY_CHANGES, try views.noRevisionYet(scratch, most, most), try views.revisionTooOld(scratch, most) };
        var why: []const u8 = "";
        for (missing) |text| if (text.len > why.len) {
            why = text;
        };
        const truncated: ?Truncated = .of(view);
        const cut = std.math.lossyCast(u32, view.cut);
        const whole: Snapshot = .{ .page = tab.name, .url = view.url.shown, .title = view.title.shown, .revision = most, .nodes = &.{}, .cut = cut, .truncated = truncated };
        const since: Changes = .{ .page = tab.name, .url = view.url.shown, .title = view.title.shown, .full = true, .why = why, .base = null, .revision = most, .upsert = &.{}, .removed = &.{}, .cut = cut, .truncated = truncated };
        return @max(try lengthOf(scratch, whole), try lengthOf(scratch, since));
    }

    /// The part of `view`, which has all nodes of the page, that its limit has room for.
    /// `most` is the limit of the program, which is above that of the view.
    fn fit(arena: Allocator, scratch: Allocator, tab: *Tab, view: views.View, most: ?usize) !views.View {
        const max = view.max_bytes.?;
        const own = try scratch.alloc(usize, view.nodes.len);
        var node_state: std.heap.ArenaAllocator = .init(scratch);
        for (own, view.nodes) |*cost, node| {
            _ = node_state.reset(.retain_capacity);
            var alone = node;
            alone.parent = null;
            alone.after = null;
            const shown = try show(node_state.allocator(), tab, view.document, &.{alone});
            // With the comma.
            cost.* = try lengthOf(node_state.allocator(), shown[0]) + 1;
        }
        const ref = try refText(scratch, tab, view.document, 1);
        const costs: budget.Costs = .{ .own = own, .link = "\"\"".len + ref.len - "1".len - "null".len };

        var part = view;
        part.cut = 0;
        part.cut_controls = 0;
        const frame = try frameLength(scratch, tab, part);
        part.nodes = if (max >= frame) try budget.choose(scratch, scratch, view.nodes, costs, max - frame) else &.{};
        if (max < frame or part.nodes.len < view.nodes.len) {
            part.cut = view.nodes.len;
            part.cut_controls = view.nodes.len;
            const least = try frameLength(scratch, tab, part);
            if (max < least) {
                const tokens = (least + budget.TOKEN_BYTES - 1) / budget.TOKEN_BYTES;
                // Then asking for more is of no use.
                const problem = if (most != null and most.? < least)
                    try std.fmt.allocPrint(scratch, "this server was started with --max-snapshot-tokens {d}, which has no room for even an answer without nodes, and neither `max_tokens` nor `max_bytes` can raise it; it would have to be started with at least {d}. Use locators or page.eval", .{ most.? / budget.TOKEN_BYTES, tokens })
                else
                    try std.fmt.allocPrint(scratch, "the limit of {d} bytes has no room for even an answer without nodes; the least here is `max_tokens` {d} or `max_bytes` {d}", .{ max, tokens, least });
                try tab.page.setProblem(problem);
                return error.InvalidArguments;
            }
            part.nodes = try budget.choose(scratch, scratch, view.nodes, costs, max - least);
            part.cut = view.nodes.len - part.nodes.len;
            part.cut_controls = 0;
            for (view.nodes) |node| part.cut_controls += @intFromBool(node.isControl());
            for (part.nodes) |node| part.cut_controls -= @intFromBool(node.isControl());
        }
        const nodes = try arena.alloc(views.Node, part.nodes.len);
        for (nodes, part.nodes) |*to, node| to.* = try node.dupe(arena);
        part.nodes = nodes;
        return part;
    }

    const Snapshot = struct { page: []const u8, url: []const u8, title: []const u8, revision: u32, nodes: []const Shown, cut: u32, truncated: ?Truncated };

    pub fn snapshot(call: *Call, args: struct { page: []const u8, max_tokens: ?u32 = null, max_bytes: ?u32 = null }) !Snapshot {
        const tab = try tabOf(call, args.page);
        const revision = tab.look(call.context(Host), limitOf(call, args.max_tokens, args.max_bytes, null)) catch |err| return failed(call, tab, err);
        const view = revision.view;
        return .{
            .page = tab.name,
            .url = view.url.shown,
            .title = view.title.shown,
            .revision = revision.number,
            .nodes = try show(call.arena, tab, view.document, view.nodes),
            .cut = std.math.lossyCast(u32, view.cut),
            .truncated = .of(view),
        };
    }

    const Changes = struct {
        page: []const u8,
        url: []const u8,
        title: []const u8,
        full: bool,
        why: ?[]const u8,
        /// Null if `full`.
        base: ?u32,
        revision: u32,
        upsert: []const Shown,
        removed: []const []const u8,
        cut: u32,
        truncated: ?Truncated,
    };

    pub fn changes(call: *Call, args: struct { page: []const u8, base: u32, max_tokens: ?u32 = null, max_bytes: ?u32 = null }) !Changes {
        const arena = call.arena;
        const tab = try tabOf(call, args.page);
        // Now, because the next revision may get this number.
        const early = try tab.history.find(arena, args.base);
        const limit = limitOf(call, args.max_tokens, args.max_bytes, tab.history.budgetOf(args.base));
        const now = tab.look(call.context(Host), limit) catch |err| return failed(call, tab, err);
        const found = if (early == .missing) early else try tab.history.find(arena, args.base);
        const why: ?[]const u8 = switch (found) {
            .missing => |text| text,
            .revision => |old| if (old.view.document != now.view.document) OTHER_DOCUMENT else null,
        };
        if (why == null) {
            const answer = try changesOf(arena, tab, args.base, null, now, try views.diff(arena, found.revision.view, now.view));
            // The nodes fit without the refs of those that went.
            if (limit == null or try lengthOf(arena, answer) <= limit.?) return answer;
        }
        return changesOf(arena, tab, args.base, why orelse TOO_MANY_CHANGES, now, .{ .upsert = now.view.nodes, .removed = &.{} });
    }

    /// The answer is full if there is a reason for it.
    fn changesOf(arena: Allocator, tab: *const Tab, base: u32, why: ?[]const u8, now: *const views.History.Revision, delta: views.Delta) Allocator.Error!Changes {
        const removed = try arena.alloc([]const u8, delta.removed.len);
        for (removed, delta.removed) |*out, id| out.* = try refText(arena, tab, now.view.document, id);
        return .{
            .page = tab.name,
            .url = now.view.url.shown,
            .title = now.view.title.shown,
            .full = why != null,
            .why = why,
            .base = if (why == null) base else null,
            .revision = now.number,
            .upsert = try show(arena, tab, now.view.document, delta.upsert),
            .removed = removed,
            .cut = std.math.lossyCast(u32, now.view.cut),
            .truncated = .of(now.view),
        };
    }

    const Action = struct {
        action: enum { click, fill, press, check, uncheck, select },
        ref: ?[]const u8 = null,
        role: ?[]const u8 = null,
        name: ?[]const u8 = null,
        text: ?[]const u8 = null,
        label: ?[]const u8 = null,
        test_id: ?[]const u8 = null,
        css: ?[]const u8 = null,
        exact: bool = false,
        /// Counted from 0.
        nth: ?u32 = null,
        /// The text for `fill`, the key for `press`, the option for `select`.
        value: ?[]const u8 = null,

        fn needsValue(self: Action) bool {
            return switch (self.action) {
                .fill, .press, .select => true,
                .click, .check, .uncheck => false,
            };
        }

        /// Looks once whether the element could be acted on now, and scrolls to it.
        fn isReady(self: Action, arena: Allocator, locator: loupe.Locator, patience: Patience, attempt: u32) !bool {
            var request: loupe.locator.Request = .{ .op = .ready, .attempt = attempt };
            switch (self.action) {
                .click => request.action = .click,
                .check => request.action = .check,
                .uncheck => request.action = .uncheck,
                .fill => {
                    request.action = .{ .fill = self.value.? };
                    request.value = self.value;
                },
                .select => {
                    request.action = .{ .select = &.{} };
                    request.values = try arena.dupe([]const u8, &.{self.value.?});
                },
                .press => return true,
            }
            // It is done if there is nothing to do, as for a box that is checked already.
            return switch ((try locator.look(arena, patience, request)).status) {
                .ready, .done => true,
                else => false,
            };
        }

        fn run(self: Action, locator: loupe.Locator, options: loupe.locator.WaitOptions) !void {
            switch (self.action) {
                .click => try locator.click(options),
                .fill => try locator.fill(self.value.?, options),
                .press => try locator.press(self.value.?, options),
                .check => try locator.check(options),
                .uncheck => try locator.uncheck(options),
                .select => try locator.selectOption(&.{self.value.?}, options),
            }
        }
    };

    pub fn act(call: *Call, args: struct { page: []const u8, revision: ?u32 = null, actions: []const Action, timeout_ms: u32 = 5_000 }) !void {
        const arena = call.arena;
        const tab = try tabOf(call, args.page);
        if (args.actions.len == 0 or args.actions.len > MAX_ACTIONS) return call.raise(error.InvalidArguments, "`actions` takes 1 to {d} actions", .{MAX_ACTIONS});
        // All of them first, so that a mistake is found before anything is done.
        for (args.actions, 0..) |action, index| {
            const mistake = mistakeIn(tab, action, args.revision) orelse continue;
            return call.raise(error.InvalidArguments, "actions[{d}] {s}; nothing was done", .{ index, mistake });
        }
        tab.page.endRedirects();
        const limit = @min(args.timeout_ms, MAX_ACTION_MS);
        for (args.actions, 0..) |action, index| {
            perform(call.context(Host), arena, tab, action, args.revision, limit) catch |err| {
                const problem = try problemOf(arena, tab, err);
                if (args.actions.len == 1) return call.raise(err, "{s}", .{problem});
                return call.raise(err, "actions[{d}] ({t}) failed: {s}. Done before it: {d}. Not tried after it: {d}", .{ index, action.action, problem, index, args.actions.len - index - 1 });
            };
        }
    }

    fn mistakeIn(tab: *const Tab, action: Action, revision: ?u32) ?[]const u8 {
        const target: Target = .of(action);
        if (target.count() + @intFromBool(action.ref != null) != 1) return "needs one of `ref`, `role`, `text`, `label`, `test_id` and `css`";
        if (target.name != null and target.role == null) return "has a `name`, which goes with `role`";
        if (action.needsValue() and action.value == null) return "needs a `value`";
        if (!action.needsValue() and action.value != null) return "takes no `value`";
        const text = action.ref orelse return null;
        const ref = Ref.parse(text) orelse return "has a `ref` that is not from a snapshot";
        if (!std.mem.eql(u8, ref.page, tab.name)) return "has a `ref` of another page";
        if (revision == null) return "has a `ref`, which needs the `revision` that you saw it in";
        return null;
    }

    fn perform(host: *Host, arena: Allocator, tab: *Tab, action: Action, revision: ?u32, limit_ms: u32) !void {
        try tab.page.setProblem("");
        try host.checkStop();
        const text = action.ref orelse return action.run(try Target.of(action).locator(&tab.page), .{ .timeout_ms = limit_ms });
        const ref = Ref.parse(text).?;
        const was = switch (try tab.history.judge(arena, ref, revision.?)) {
            .node => |node| node,
            .stale => |why| return stale(arena, tab, text, why, NOT_DONE),
        };
        var sighting: Sighting = .{ .tab = tab, .text = text, .ref = ref, .was = was, .action = action.action };
        const locator = tab.page.locatorForNodeOf(ref.node, tab.documents.items[ref.document - 1]);
        // Many tries of a page with much to say would fill the memory.
        var scratch_state: std.heap.ArenaAllocator = .init(host.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        // A key is not waited for, it needs neither rest nor a way for the mouse.
        const needs_look = action.action != .press;
        var is_ready = !needs_look;
        var attempt: u32 = 0;
        const patience: Patience = .init(&tab.page, .{ .timeout_ms = limit_ms });
        // Each try asks the page several times, and any answer can be late.
        tab.page.cutoff = patience.last;
        defer tab.page.cutoff = .none;
        while (true) {
            _ = scratch_state.reset(.{ .retain_with_limit = SCRATCH_BYTES });
            // Each time, and last of all when it is ready, because it can become something
            // else while it is waited for.
            _ = try sighting.again(scratch);
            if (std.mem.eql(u8, was.role, "text") or std.mem.eql(u8, was.role, "document")) {
                try tab.page.setProblem(try std.fmt.allocPrint(scratch, "{s} is a {s}, which is only there to be read", .{ text, was.role }));
                return error.WrongElement;
            }
            if (!is_ready) {
                const is_there = action.isReady(scratch, locator, patience, attempt) catch |err| switch (err) {
                    error.StaleNode => return stale(scratch, tab, text, tab.page.problem(), NOT_DONE),
                    else => return err,
                };
                // When the time is up, the action itself says what is in the way.
                is_ready = is_there or patience.isOver();
                if (is_ready) continue;
            } else if (action.run(locator, .{ .timeout_ms = 0, .check = .{ .context = &sighting, .look = Sighting.look } })) |_| {
                return;
            } else |err| switch (err) {
                // Checking looks at the element after its click as well.
                error.StaleNode => return stale(scratch, tab, text, tab.page.problem(), if (action.action == .check or action.action == .uncheck) "It may have been clicked before that" else NOT_DONE),
                // It was clicked, and is not clicked again.
                error.StateNotReached => return awaitChecked(&scratch_state, locator, action.action == .check, patience),
                // Nothing was pressed yet.
                error.ElementNotClickable, error.ElementNotReady, error.OptionNotFound => if (patience.isOver()) return err,
                else => return err,
            }
            is_ready = !needs_look;
            attempt +|= 1;
            try host.checkStop();
            try patience.pause();
        }
    }

    /// Waits for the effect of a click that did not show at once. `problem` says already
    /// what it is if there is none.
    fn awaitChecked(scratch_state: *std.heap.ArenaAllocator, locator: loupe.Locator, is_on: bool, patience: Patience) !void {
        while (!patience.isOver()) {
            try patience.pause();
            _ = scratch_state.reset(.{ .retain_with_limit = SCRATCH_BYTES });
            const reply = locator.look(scratch_state.allocator(), patience, .{ .op = .look, .want = .checked }) catch |err| switch (err) {
                error.StaleNode => break,
                else => return err,
            };
            if (reply.status == .ok and reply.checked == is_on) return;
        }
        return error.StateNotReached;
    }

    const NOT_DONE = "Nothing was done to it";

    fn stale(arena: Allocator, tab: *Tab, ref: []const u8, why: []const u8, done: []const u8) anyerror {
        try tab.page.setProblem(try std.fmt.allocPrint(arena, "{s} is not what you saw: {s}. {s}. Call page.changes or page.snapshot, and choose again", .{ ref, why, done }));
        return error.StaleRef;
    }

    /// The node that somebody saw, to which an action is held until the press.
    const Sighting = struct {
        tab: *Tab,
        text: []const u8,
        ref: Ref,
        was: *const views.Node,
        action: @FieldType(Action, "action"),

        /// The node as it is now, or `error.StaleRef` if it is not the one that was seen.
        fn again(self: *const Sighting, arena: Allocator) !observe.Detail {
            const now = try observe.frame(&self.tab.page, arena);
            if (self.tab.documentNumber(now.loader) != self.ref.document) return self.refuse(arena, "the page shows another document");
            const is = try observe.one(&self.tab.page, arena, self.ref.node) orelse return self.refuse(arena, "it is not on the page any more, or hidden");
            if (try views.difference(arena, self.was.*, is.node, self.action == .click)) |why| return self.refuse(arena, why);
            return is;
        }

        fn refuse(self: *const Sighting, arena: Allocator, why: []const u8) anyerror {
            return stale(arena, self.tab, self.text, why, NOT_DONE);
        }

        /// The last look, with the mouse there already. What it finds holds up to the
        /// press, because the page is asked for it again inside of the event.
        fn look(context: *anyopaque, arena: Allocator) anyerror!loupe.locator.Expected {
            const self: *const Sighting = @ptrCast(@alignCast(context));
            const is = try self.again(arena);
            const is_right = switch (self.action) {
                .check => is.isChecked() == true,
                .uncheck => is.isChecked() == false,
                else => false,
            };
            if (is_right) {
                // A click would undo it. The next try finds nothing to do.
                try self.tab.page.setProblem("it changed right before the press");
                return error.ElementNotClickable;
            }
            return is.expected(arena, switch (self.action) {
                .click, .check, .uncheck => true,
                .fill, .press, .select => false,
            });
        }
    };

    pub fn wait(call: *Call, args: struct {
        page: []const u8,
        url: ?[]const u8 = null,
        expression: ?[]const u8 = null,
        role: ?[]const u8 = null,
        name: ?[]const u8 = null,
        text: ?[]const u8 = null,
        label: ?[]const u8 = null,
        test_id: ?[]const u8 = null,
        css: ?[]const u8 = null,
        exact: bool = false,
        nth: ?u32 = null,
        state: loupe.locator.State = .visible,
        timeout_ms: u32 = 30_000,
    }) !Outcome(Where) {
        const tab = try tabOf(call, args.page);
        const deadline = milliseconds(tab.page.io, @min(args.timeout_ms, MAX_WAIT_MS));
        const target: Target = .of(args);
        const given = target.count() + @intFromBool(args.url != null) + @intFromBool(args.expression != null);
        if (given != 1 or (target.name != null and target.role == null)) {
            return call.raise(error.InvalidArguments, "give one of `url`, `expression`, `role` (with `name`), `text`, `label`, `test_id` and `css`", .{});
        }
        const condition: Condition = if (args.url) |url| .{ .url = url } else if (args.expression) |text| .{ .expression = text } else .{ .element = .{ .target = target, .state = args.state } };
        return waitOrSuspend(call, tab, condition, deadline, args.timeout_ms == 0);
    }

    pub fn eval(call: *Call, args: struct { page: []const u8, expression: []const u8, timeout_ms: u32 = COMMAND_MS }) !Data {
        const tab = try tabOf(call, args.page);
        if (!expressions.isReadOnly(args.expression, .value)) tab.page.endRedirects();
        tab.page.timeout_ms = @min(args.timeout_ms, MAX_ACTION_MS);
        defer tab.page.timeout_ms = COMMAND_MS;
        const json = tab.page.evalJson(args.expression) catch |err| return failed(call, tab, err);
        defer tab.page.gpa.free(json);
        if (json.len > MAX_VALUE_BYTES) return call.raise(error.ValueTooLarge, "the value has {d} bytes of JSON, and the limit is {d}; return less of it", .{ json.len, MAX_VALUE_BYTES });
        return turret.data.parseJson(call.arena, try call.arena.dupe(u8, json)) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            error.NestingTooDeep => call.raise(error.ValueTooDeep, "the value is nested too deeply", .{}),
            error.InvalidJson => call.raise(error.UnexpectedReply, "the value has no form that a script can hold", .{}),
        };
    }

    const Errors = struct {
        errors: []const struct { kind: loupe.PageError.Kind, text: []const u8, url: []const u8 },
        /// How many more there were.
        dropped: u32,
    };

    pub fn errors(call: *Call, args: struct { page: []const u8, clear: bool = false }) !Errors {
        const tab = try tabOf(call, args.page);
        const list = tab.page.errors() catch |err| return failed(call, tab, err);
        const out = try call.arena.alloc(@typeInfo(@FieldType(Errors, "errors")).pointer.child, list.len);
        for (out, list) |*to, own| to.* = .{
            .kind = own.kind,
            .text = try views.clip(call.arena, own.text, MAX_ERROR_BYTES),
            .url = try views.clip(call.arena, own.url, MAX_ERROR_BYTES),
        };
        const dropped = std.math.lossyCast(u32, tab.page.errors_dropped);
        if (args.clear) tab.page.clearErrors();
        return .{ .errors = out, .dropped = dropped };
    }

    pub fn screenshot(call: *Call, args: struct { page: []const u8 }) !struct { image: []const u8 } {
        const tab = try tabOf(call, args.page);
        const png = tab.page.screenshotPng() catch |err| return failed(call, tab, err);
        defer tab.page.gpa.free(png);
        return .{ .image = try call.attach("image/png", png) };
    }
};

pub const StorageTools = struct {
    pub const docs = .{
        .read = "Read all cookies of the session, and localStorage of the origins the page shows and of `origins`",
        .write = "Add cookies and localStorage items to the session, in the form that storage.read gives",
        .clear_cookies = "Remove all cookies of the session",
    };

    pub fn read(call: *Call, args: struct { page: []const u8, origins: []const []const u8 = &.{} }) !loupe.StorageState {
        const tab = try tabOf(call, args.page);
        return loupe.storage.exportState(&tab.page, call.arena, .{ .origins = args.origins }) catch |err| return failed(call, tab, err);
    }

    pub fn write(call: *Call, args: struct { page: []const u8, cookies: []const loupe.storage.Cookie = &.{}, origins: []const loupe.storage.Origin = &.{} }) !void {
        const tab = try tabOf(call, args.page);
        loupe.storage.importState(&tab.page, .{ .cookies = args.cookies, .origins = args.origins }) catch |err| return failed(call, tab, err);
    }

    pub fn clear_cookies(call: *Call, args: struct { page: []const u8 }) !void {
        const tab = try tabOf(call, args.page);
        loupe.storage.clearCookies(&tab.page) catch |err| return failed(call, tab, err);
    }
};

test "a wait has time left until it is over" {
    const io = std.testing.io;
    const deadline = milliseconds(io, 3);
    while (leftOf(io, deadline) > 0) {}
    try std.testing.expect(isOver(io, deadline));
    try std.testing.expectEqual(MAX_WAIT_MS, leftOf(io, milliseconds(io, MAX_WAIT_MS + 1000)));
}
