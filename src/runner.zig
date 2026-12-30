//! Runs tests on several workers at once, each test in a context and a page of its own.
//!
//! With `share_browser` all workers use one browser, see `SharedBrowser`. Otherwise each has
//! one for itself. A test that fails, takes too long or loses its page to a crash does not
//! concern the others.
//!
//! When a browser dies, the tests that ran in it fail with `error.ConnectionClosed`. They are
//! not run again, because one of them may be the reason. The others get a new browser, but
//! not more often than `MAX_RESTARTS`: a shared one for the whole run, and otherwise each
//! worker. After that, tests that are left fail with `error.BrowserGone`.
//!
//! A run that is stopped kills its browsers first. Pages and contexts that would be closed in
//! good order otherwise go with them, and no wait for an answer holds up the end.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const browsers = @import("browser.zig");
const connection = @import("connection.zig");
const Page = @import("page.zig").Page;
const milliseconds = @import("websocket.zig").milliseconds;
const Browser = browsers.Browser;

pub const MAX_WORKERS: usize = 16;
/// Most times that a browser that died is replaced.
pub const MAX_RESTARTS: usize = 3;
/// What a test gets after its time is up, to say what it was waiting for. Then it is stopped.
const GRACE_MS: u32 = 1_000;
const STOP_CHECK_MS: u32 = 50;
/// Longest wait for a browser that opens no pages any more to go. One that closes in good
/// order takes seconds for that.
const CLOSING_MS: u32 = 10_000;
/// Longest wait for a browser to tell which contexts are left.
const COUNT_MS: u32 = 5_000;

pub const Test = struct {
    name: []const u8,
    /// Given to `call`.
    context: ?*anyopaque = null,
    /// The page is gone after it returns. It is called from a task of its own, at the same
    /// time as those of other tests.
    call: *const fn (context: ?*anyopaque, page: *Page) anyerror!void,

    /// A function that takes only the page.
    pub fn of(name: []const u8, comptime function: anytype) Test {
        const Plain = struct {
            fn call(_: ?*anyopaque, page: *Page) anyerror!void {
                return function(page);
            }
        };
        return .{ .name = name, .call = Plain.call };
    }
};

pub const Options = struct {
    /// From 1 to `MAX_WORKERS`. There are never more than tests.
    workers: usize = 1,
    /// Whether all workers use one browser. That always uses pipes, whatever `launch` says.
    share_browser: bool = false,
    launch: browsers.Options = .{},
    /// Limit for each test, with the time to open its page. All that a test asks of its page
    /// fails after that with `error.Timeout`, and any other wait of `std.Io` is cancelled a
    /// little later. A test that does neither goes on, and so does its worker.
    timeout_ms: u32 = 30_000,
    /// Ends the run when it is set, such as by a signal handler.
    stop: ?*const std.atomic.Value(bool) = null,
};

pub const Result = struct {
    name: []const u8,
    /// Null if it passed. `error.Canceled` if the run was stopped before it was over.
    err: ?anyerror,
    /// What the page or the browser said about it, or empty.
    problem: []u8,
    duration_ns: u64,
};

pub const Report = struct {
    gpa: Allocator,
    /// In the order of the tests.
    results: []Result,
    workers: usize,
    browsers_started: usize,
    /// With the start and the end of the browsers.
    duration_ns: u64,
    is_stopped: bool,
    /// How many contexts a shared browser still had when all workers had left it. Null if
    /// nobody could tell, or if there was none at the end.
    contexts_left: ?usize,

    pub fn deinit(self: *Report) void {
        for (self.results) |result| self.gpa.free(result.problem);
        self.gpa.free(self.results);
        self.* = undefined;
    }

    pub fn failedCount(self: *const Report) usize {
        var count: usize = 0;
        for (self.results) |result| count += @intFromBool(result.err != null);
        return count;
    }
};

/// Runs all tests, and returns what became of them once all browsers are gone. `gpa` has to
/// be one for several threads. Fails when no browser started at all, and when it is cancelled
/// itself. The names of the tests have to stay as long as the report.
pub fn run(gpa: Allocator, io: Io, environ_map: *const Environ.Map, tests: []const Test, options: Options) !Report {
    if (options.workers == 0 or options.workers > MAX_WORKERS) return error.InvalidWorkers;
    if (options.timeout_ms == 0) return error.InvalidTimeout;
    const start: Io.Clock.Timestamp = .now(io, .awake);
    const results = try gpa.alloc(Result, tests.len);
    for (results, tests) |*result, own| result.* = .{ .name = own.name, .err = error.Canceled, .problem = &.{}, .duration_ns = 0 };
    var report: Report = .{
        .gpa = gpa,
        .results = results,
        .workers = @min(options.workers, tests.len),
        .browsers_started = 0,
        .duration_ns = 0,
        .is_stopped = false,
        .contexts_left = null,
    };
    errdefer report.deinit();
    if (tests.len == 0) return report;

    var state: Run = .{ .gpa = gpa, .io = io, .environ_map = environ_map, .tests = tests, .options = &options, .results = results, .working = .init(report.workers) };
    defer state.deinit();
    state.work(report.workers) catch |err| switch (err) {
        error.Stopped => report.is_stopped = true,
        else => |e| return e,
    };
    report.contexts_left = state.closeShared();
    report.browsers_started = state.started;
    if (state.started == 0 and !report.is_stopped) if (state.start_error) |err| {
        if (options.launch.log) |log| log.writeAll(state.start_problem) catch {};
        return err;
    };
    if (state.start_error) |err| if (state.started > 0 and !report.is_stopped) std.log.warn("a browser did not start, so that there were fewer workers: {t}", .{err});
    // Those that nobody took.
    const next = state.next.load(.acquire);
    if (!report.is_stopped and next < tests.len) for (results[next..]) |*result| {
        result.err = state.start_error orelse error.BrowserGone;
        result.problem = try gpa.dupe(u8, if (state.start_error != null) state.start_problem else "the browser died too often, and is not started again");
    };
    report.duration_ns = since(io, start);
    return report;
}

fn since(io: Io, start: Io.Clock.Timestamp) u64 {
    return @intCast(@max(0, start.untilNow(io).raw.nanoseconds));
}

/// A browser that several workers use. Whoever leaves one that died last closes it.
const Shared = struct {
    browser: browsers.SharedBrowser,
    users: usize = 0,
};

const Run = struct {
    gpa: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    tests: []const Test,
    options: *const Options,
    results: []Result,
    /// The next test that nobody has taken.
    next: std.atomic.Value(usize) = .init(0),
    working: std.atomic.Value(usize),
    is_done: Io.Event = .unset,
    is_stopping: std.atomic.Value(bool) = .init(false),

    /// For `running`. Never held for long, unlike `mutex`, with which a browser is started.
    running_mutex: Io.Mutex = .init,
    /// All browsers that were started and are not being ended. Those that are shared and died
    /// have a user each, and there can be another one.
    running: [MAX_WORKERS + 1]?*Browser = @splat(null),

    /// For all below.
    mutex: Io.Mutex = .init,
    shared: ?*Shared = null,
    started: usize = 0,
    start_error: ?anyerror = null,
    start_problem: []u8 = &.{},

    fn deinit(self: *Run) void {
        _ = self.closeShared();
        self.gpa.free(self.start_problem);
    }

    /// Waits for all workers, and stops them if it has to.
    fn work(self: *Run, count: usize) !void {
        const io = self.io;
        var workers: Io.Group = .init;
        defer {
            // Before they are cancelled, so that none of them takes another test.
            self.is_stopping.store(true, .release);
            workers.cancel(io);
        }
        errdefer self.abort();
        for (0..count) |_| try workers.concurrent(io, Worker.run, .{self});
        const stop = self.options.stop orelse return self.is_done.wait(io);
        while (!stop.load(.acquire)) {
            return self.is_done.waitTimeout(io, milliseconds(io, STOP_CHECK_MS)) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => |e| return e,
            };
        }
        return error.Stopped;
    }

    /// Kills all browsers, also one that is just being started. That ends a test that does not
    /// learn that it is cancelled as well. With Zig 0.17.1 this happens in Debug builds on macOS,
    /// where the allocator takes stack traces, waits for others that do, and drops
    /// `error.Canceled`.
    fn abort(self: *Run) void {
        self.running_mutex.lockUncancelable(self.io);
        defer self.running_mutex.unlock(self.io);
        self.is_stopping.store(true, .release);
        for (self.running) |own| if (own) |browser| browser.abort();
    }

    /// `browser` must not move until `leaveOut`.
    fn include(self: *Run, browser: *Browser) void {
        self.running_mutex.lockUncancelable(self.io);
        defer self.running_mutex.unlock(self.io);
        const free = for (&self.running) |*own| {
            if (own.* == null) break own;
        } else unreachable;
        free.* = browser;
        if (self.is_stopping.load(.acquire)) browser.abort();
    }

    /// Before the browser is ended, because its process id can be that of another one then.
    fn leaveOut(self: *Run, browser: *Browser) void {
        self.running_mutex.lockUncancelable(self.io);
        defer self.running_mutex.unlock(self.io);
        for (&self.running) |*own| if (own.* == browser) {
            own.* = null;
        };
    }

    /// Without a worker that still uses it. Returns how many contexts were left.
    fn closeShared(self: *Run) ?usize {
        const own = self.shared orelse return null;
        self.shared = null;
        std.debug.assert(own.users == 0);
        const count = countContexts(&own.browser.browser) catch null;
        self.destroyShared(own);
        return count;
    }

    fn destroyShared(self: *Run, own: *Shared) void {
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        self.leaveOut(&own.browser.browser);
        own.browser.deinit();
        self.gpa.destroy(own);
    }

    /// Keeps the first reason. The caller has the lock.
    fn noteStartError(self: *Run, err: anyerror, words: []const u8) void {
        if (self.start_error != null) return;
        self.start_error = err;
        self.start_problem = self.gpa.dupe(u8, std.mem.trim(u8, words, " \r\n")) catch &.{};
    }
};

fn countContexts(browser: *Browser) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(browser.gpa);
    defer arena_state.deinit();
    const reply = try browser.control.call(arena_state.allocator(), "Target.getBrowserContexts", struct {}{}, milliseconds(browser.io, COUNT_MS), {});
    const list = connection.member(reply, "browserContextIds") orelse return error.UnexpectedReply;
    return if (list == .array) list.array.items.len else error.UnexpectedReply;
}

const Worker = struct {
    state: *Run,
    browser: ?Browser = null,
    /// Of which `browser` is a part, if it is shared.
    shared: ?*Shared = null,
    starts: usize = 0,

    fn run(state: *Run) Io.Cancelable!void {
        var self: Worker = .{ .state = state };
        // Its last act, because the run is over with it.
        defer if (state.working.fetchSub(1, .acq_rel) == 1) state.is_done.set(state.io);
        defer self.leave();
        while (!state.is_stopping.load(.acquire)) {
            // Before it takes a test, because without a browser others may still have one.
            if (state.next.load(.acquire) >= state.tests.len) return;
            self.enter() catch return;
            const index = state.next.fetchAdd(1, .acq_rel);
            if (index >= state.tests.len) return;
            self.perform(&state.tests[index], &state.results[index]);
        }
    }

    /// Makes sure that there is a browser. When it fails, there is none for this worker any
    /// more, and the run knows why.
    fn enter(self: *Worker) !void {
        if (self.browser) |*browser| {
            if (!browser.control.isClosed()) return;
            self.leave();
        }
        const state = self.state;
        if (!state.options.share_browser) {
            if (self.starts > MAX_RESTARTS) return error.BrowserGone;
            self.starts += 1;
            self.browser = try self.launch(Browser);
            state.include(&self.browser.?);
            return;
        }
        // Whoever comes first starts it, and the others wait for that.
        try state.mutex.lock(state.io);
        defer state.mutex.unlock(state.io);
        if (state.shared) |own| if (own.browser.isClosed()) {
            state.shared = null;
            // Else by the last one who leaves.
            if (own.users == 0) state.destroyShared(own);
        };
        const own = state.shared orelse made: {
            if (state.start_error) |err| return err;
            if (state.started > MAX_RESTARTS) return error.BrowserGone;
            const own = try state.gpa.create(Shared);
            errdefer state.gpa.destroy(own);
            own.* = .{ .browser = try self.launchLocked(browsers.SharedBrowser) };
            state.include(&own.browser.browser);
            state.shared = own;
            break :made own;
        };
        self.browser = try own.browser.open();
        self.shared = own;
        own.users += 1;
    }

    fn launch(self: *Worker, comptime T: type) !T {
        var words: Io.Writer.Allocating = .init(self.state.gpa);
        defer words.deinit();
        const result = self.start(T, &words);
        self.state.mutex.lockUncancelable(self.state.io);
        defer self.state.mutex.unlock(self.state.io);
        return self.note(T, result, &words);
    }

    fn launchLocked(self: *Worker, comptime T: type) !T {
        var words: Io.Writer.Allocating = .init(self.state.gpa);
        defer words.deinit();
        return self.note(T, self.start(T, &words), &words);
    }

    fn start(self: *Worker, comptime T: type, words: *Io.Writer.Allocating) anyerror!T {
        var options = self.state.options.launch;
        options.log = &words.writer;
        return T.launch(self.state.gpa, self.state.io, self.state.environ_map, options);
    }

    fn note(self: *Worker, comptime T: type, result: anyerror!T, words: *Io.Writer.Allocating) anyerror!T {
        if (result) |_| self.state.started += 1 else |err| self.state.noteStartError(err, words.written());
        return result;
    }

    fn leave(self: *Worker) void {
        const state = self.state;
        const protection = state.io.swapCancelProtection(.blocked);
        defer _ = state.io.swapCancelProtection(protection);
        if (self.browser) |*browser| {
            state.leaveOut(browser);
            browser.deinit();
        }
        self.browser = null;
        const own = self.shared orelse return;
        self.shared = null;
        state.mutex.lockUncancelable(state.io);
        defer state.mutex.unlock(state.io);
        own.users -= 1;
        if (own.users == 0 and state.shared != own) state.destroyShared(own);
    }

    fn perform(self: *Worker, own: *const Test, result: *Result) void {
        const io = self.state.io;
        const timeout_ms = self.state.options.timeout_ms;
        var start_at: Io.Clock.Timestamp = undefined;
        var page = while (true) {
            start_at = .now(io, .awake);
            const browser = &self.browser.?;
            browser.timeout_ms = @min(self.state.options.launch.timeout_ms, timeout_ms);
            break browser.openPage() catch |err| {
                // It died after the last test, and this one had no part in it.
                if (isGoing(browser, err) and !self.state.is_stopping.load(.acquire)) {
                    self.enter() catch |other| return self.finish(result, start_at, other, "the browser died, and there is no other one");
                    continue;
                }
                return self.finish(result, start_at, err, browser.problem());
            };
        };
        defer {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            page.deinit();
        }
        const limit = after(start_at, timeout_ms);
        const last = after(start_at, timeout_ms +| GRACE_MS);
        page.cutoff = limit;
        const Body = struct {
            fn run(body: *const Test, on: *Page, is_done: *Io.Event, own_io: Io) anyerror!void {
                defer is_done.set(own_io);
                return body.call(body.context, on);
            }
        };
        var is_done: Io.Event = .unset;
        var is_late = false;
        const outcome: anyerror!void = outcome: {
            if (self.state.is_stopping.load(.acquire)) break :outcome error.Canceled;
            var task = io.concurrent(Body.run, .{ own, &page, &is_done, io }) catch |err| break :outcome err;
            is_done.waitTimeout(io, last) catch |err| {
                is_late = err == error.Timeout;
                break :outcome task.cancel(io);
            };
            break :outcome task.await(io);
        };
        const err: ?anyerror = if (outcome) |_| null else |err| err;
        const has_stopped = is_late and (err == null or err.? == error.Canceled);
        if (!has_stopped and (err == null or err.? != error.Timeout or !isPast(io, limit))) return self.finish(result, start_at, err, page.problem());
        // The page may know what the test was waiting for.
        const words = page.problem();
        const text = std.fmt.allocPrint(self.state.gpa, "the test took longer than {d} ms{s}{s}", .{ timeout_ms, if (words.len > 0) ": " else "", words }) catch &.{};
        defer self.state.gpa.free(text);
        self.finish(result, start_at, error.Timeout, text);
    }

    fn finish(self: *Worker, result: *Result, start_at: Io.Clock.Timestamp, err: ?anyerror, problem: []const u8) void {
        result.duration_ns = since(self.state.io, start_at);
        // Its browser was killed because of that.
        const is_cut_off = err != null and err.? == error.ConnectionClosed and self.state.is_stopping.load(.acquire);
        result.err = if (is_cut_off) error.Canceled else err;
        // Without memory for the words, the error alone is better than nothing.
        if (err != null) result.problem = self.state.gpa.dupe(u8, problem) catch &.{};
    }
};

fn after(start_at: Io.Clock.Timestamp, count: u32) Io.Timeout {
    return .{ .deadline = start_at.addDuration(.{ .raw = .fromMilliseconds(count), .clock = .awake }) };
}

/// Whether a page could not be opened because the browser has gone, or is about to.
fn isGoing(browser: *Browser, err: anyerror) bool {
    switch (err) {
        error.ConnectionClosed => return true,
        error.Canceled, error.OutOfMemory, error.Timeout => return false,
        else => {},
    }
    const problem = browser.gpa.dupe(u8, browser.problem()) catch null;
    defer if (problem) |text| browser.gpa.free(text);
    const until = milliseconds(browser.io, CLOSING_MS);
    while (!isPast(browser.io, until)) _ = browser.control.root.pump(until, {}) catch |other| switch (other) {
        error.Canceled => return false,
        else => if (browser.control.isClosed()) return true,
    };
    if (problem) |text| browser.control.root.setProblem(text) catch {};
    return false;
}

fn isPast(io: Io, limit: Io.Timeout) bool {
    return @import("websocket.zig").isOver(io, limit);
}

const testing = std.testing;

fn pass(_: *Page) !void {}

test "a run needs workers and time, and no browser when there is nothing to do" {
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const tests = [_]Test{.of("one", pass)};
    for ([_]usize{ 0, MAX_WORKERS + 1 }) |count| try testing.expectError(error.InvalidWorkers, run(testing.allocator, testing.io, &environ, &tests, .{ .workers = count }));
    try testing.expectError(error.InvalidTimeout, run(testing.allocator, testing.io, &environ, &tests, .{ .timeout_ms = 0 }));
    var report = try run(testing.allocator, testing.io, &environ, &.{}, .{ .workers = 4 });
    defer report.deinit();
    try testing.expectEqual(0, report.results.len + report.workers + report.browsers_started);
}

test "a browser that does not start is the end of the run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const tests: [5]Test = @splat(.of("one", pass));
    for ([_]bool{ false, true }) |is_shared| {
        try testing.expectError(error.BrowserNotFound, run(testing.allocator, testing.io, &environ, &tests, .{ .workers = 3, .share_browser = is_shared, .launch = .{ .executable = "no-such-browser" } }));
    }
}
