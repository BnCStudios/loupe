//! Tests that run at the same time, with a browser for each worker and with one for all.
//! Needs a real Chromium, see `zig build test-browser`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const milliseconds = loupe.websocket.milliseconds;

const files = [_]loupe.MemoryFile{
    .{ .path = "index.html", .body = "<!doctype html><title>home</title><h1>Hello</h1>" },
    .{ .path = "board.html", .body = board_page },
};

const board_page =
    \\<!doctype html><title>board</title>
    \\<label>New task <input id=text></label> <button id=add>Add</button>
    \\<label>Show <select id=filter><option>all</option><option>open</option><option>done</option></select></label>
    \\<ul id=tasks></ul><p data-testid=summary></p>
    \\<script>
    \\const tasks = JSON.parse(localStorage.tasks ?? "[]");
    \\const save = () => { localStorage.tasks = JSON.stringify(tasks); show(); };
    \\function show() {
    \\  const own = tasks.filter((task) => filter.value === "all" || task.done === (filter.value === "done"));
    \\  document.querySelector("#tasks").replaceChildren(...own.map((task) => {
    \\    const row = document.createElement("li"), label = document.createElement("label"), box = document.createElement("input");
    \\    box.type = "checkbox";
    \\    box.checked = task.done;
    \\    box.onchange = () => { task.done = box.checked; save(); };
    \\    label.append(box, " " + task.name);
    \\    row.append(label);
    \\    return row;
    \\  }));
    \\  document.querySelector("[data-testid=summary]").textContent = `${tasks.filter((task) => task.done).length} of ${tasks.length} done`;
    \\}
    \\add.onclick = () => { tasks.push({ name: text.value, done: false }); text.value = ""; save(); };
    \\filter.onchange = show;
    \\show();
    \\</script>
;

/// For the end of a run after it was told to stop. The browsers are killed at once, so what
/// is left is to notice it (50 ms), to wait for their helpers (5 s) and to remove the
/// profile, which some systems let happen only after a while (2 s). Twice that, rounded up.
const STOP_LIMIT_MS = 15_000;

const Stand = struct {
    server: *loupe.Server,
    environ: std.process.Environ.Map,
    url: []u8,
    /// Profiles are made in here, and should be gone in the end.
    tmp: testing.TmpDir,
    profiles: Io.Dir,
    profile_parent: []u8,

    fn init(path: []const u8) !Stand {
        const server = try loupe.serveFiles(testing.allocator, testing.io, &files, &.{});
        const tmp = testing.tmpDir(.{ .iterate = true });
        try tmp.dir.createDir(testing.io, "profiles", .default_dir);
        const root = try tmp.dir.realPathFileAlloc(testing.io, "profiles", testing.allocator);
        defer testing.allocator.free(root);
        return .{
            .server = server,
            .environ = try testing.environ.createMap(testing.allocator),
            .url = try server.url(testing.allocator, path),
            .tmp = tmp,
            .profiles = try tmp.dir.openDir(testing.io, "profiles", .{}),
            .profile_parent = try testing.allocator.dupe(u8, root),
        };
    }

    fn deinit(self: *Stand) void {
        self.profiles.close(testing.io);
        self.tmp.cleanup();
        testing.allocator.free(self.profile_parent);
        testing.allocator.free(self.url);
        self.environ.deinit();
        self.server.deinit();
    }

    fn options(self: *const Stand, workers: usize, is_shared: bool) loupe.runner.Options {
        return .{ .workers = workers, .share_browser = is_shared, .launch = .{ .has_no_sandbox = true, .profile_parent = self.profile_parent, .transport = .pipe }, .timeout_ms = 60_000 };
    }

    fn run(self: *const Stand, tests: []const loupe.runner.Test, given: loupe.runner.Options) !loupe.runner.Report {
        var report = try loupe.runner.run(testing.allocator, testing.io, &self.environ, tests, given);
        errdefer report.deinit();
        try testing.expectEqual(0, try self.countProfiles());
        try testing.expectEqual(0, report.contexts_left orelse 0);
        return report;
    }

    /// One for each browser that runs.
    fn countProfiles(self: *const Stand) !usize {
        // Tests count at the same time, and a handle has only one position in the directory.
        var dir = try self.profiles.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var count: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(testing.io)) |_| count += 1;
        return count;
    }
};

fn expectPassed(report: *const loupe.runner.Report) !void {
    for (report.results) |result| if (result.err) |err| std.debug.print("{s}: {t}: {s}\n", .{ result.name, err, result.problem });
    try testing.expectEqual(0, report.failedCount());
}

/// Makes tests wait for each other, so that they are known to run at the same time.
const Meeting = struct {
    count: usize,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    here: usize = 0,

    fn wait(self: *Meeting) !void {
        const timeout = milliseconds(testing.io, 50_000);
        try self.mutex.lock(testing.io);
        defer self.mutex.unlock(testing.io);
        self.here += 1;
        const round = (self.here + self.count - 1) / self.count;
        self.changed.broadcast(testing.io);
        while (self.here < round * self.count) try self.changed.waitTimeout(testing.io, &self.mutex, timeout);
    }
};

/// Whether an expression gives this JSON.
fn expectJson(page: *loupe.Page, expression: []const u8, json: []const u8) !void {
    const text = try page.evalJson(expression);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(json, text);
}

const Neighbor = struct {
    stand: *const Stand,
    meeting: *Meeting,
    number: u8,
    browsers: usize = 0,
    roots: usize = 0,

    fn call(context: ?*anyopaque, page: *loupe.Page) anyerror!void {
        const self: *Neighbor = @ptrCast(@alignCast(context.?));
        try page.navigate(self.stand.url);
        try expectJson(page, "[document.cookie, localStorage.length]", "[\"\",0]");
        var buffer: [128]u8 = undefined;
        try page.waitForFunction(try std.mem.print(&buffer, "() => {{ document.cookie = 'mark={d}'; localStorage.mark = {d}; return true; }}", .{ self.number, self.number }), 10_000);
        // The other one has written its own by now.
        try self.meeting.wait();
        try page.navigate(self.stand.url);
        try expectJson(page, "[document.cookie, localStorage.mark]", try std.mem.print(&buffer, "[\"mark={d}\",\"{d}\"]", .{ self.number, self.number }));
        self.browsers = try self.stand.countProfiles();
        self.roots = try countChildren();
        try self.meeting.wait();
    }
};

/// How many processes this one has started that go on, each with a tree of its own. 0 where
/// nobody can be asked.
fn countChildren() !usize {
    return eachChild(null);
}

/// Sends a signal to them as well.
fn eachChild(signal: ?std.posix.SIG) !usize {
    if (builtin.os.tag != .linux) return 0;
    var dir = try Io.Dir.cwd().openDir(testing.io, "/proc", .{ .iterate = true });
    defer dir.close(testing.io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        _ = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        var path: [32]u8 = undefined;
        var buffer: [1024]u8 = undefined;
        const text = dir.readFile(testing.io, std.mem.print(&path, "{s}/stat", .{entry.name}) catch continue, &buffer) catch continue;
        const end = std.mem.findScalarLast(u8, text, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, text[end + 1 ..], ' ');
        if (std.mem.eql(u8, fields.next().?, "Z")) continue;
        if (try std.fmt.parseInt(i32, fields.next().?, 10) == std.os.linux.getpid()) {
            count += 1;
            if (signal) |own| try testing.expectEqual(0, std.posix.system.kill(try std.fmt.parseInt(i32, entry.name, 10), own));
        }
    }
    return count;
}

test "tests at the same time share nothing, in one browser or in several" {
    for ([_]bool{ true, false }) |is_shared| for ([_]usize{ 2, 4 }) |workers| {
        errdefer std.debug.print("{d} workers, shared: {}\n", .{ workers, is_shared });
        var stand: Stand = try .init("/");
        defer stand.deinit();
        var meeting: Meeting = .{ .count = workers };
        var neighbors: [8]Neighbor = undefined;
        var tests: [8]loupe.runner.Test = undefined;
        for (&neighbors, &tests, 1..) |*own, *one, number| {
            own.* = .{ .stand = &stand, .meeting = &meeting, .number = @intCast(number) };
            one.* = .{ .name = "neighbor", .context = own, .call = Neighbor.call };
        }
        var report = try stand.run(&tests, stand.options(workers, is_shared));
        defer report.deinit();
        try expectPassed(&report);
        const browsers: usize = if (is_shared) 1 else workers;
        try testing.expectEqual(browsers, report.browsers_started);
        try testing.expectEqual(0, report.contexts_left);
        for (neighbors) |own| {
            try testing.expectEqual(browsers, own.browsers);
            if (builtin.os.tag == .linux) try testing.expectEqual(browsers, own.roots);
        }
        try testing.expectEqual(0, try countChildren());
    };
}

var home: []const u8 = "";

fn visit(page: *loupe.Page) !void {
    try page.navigate(home);
    try loupe.expect.expectText(page.getByRole("heading", .{}), .{ .exact = "Hello" }, .{});
}

fn failInTheMiddle(page: *loupe.Page) !void {
    try visit(page);
    try loupe.expect.expectText(page.getByRole("heading", .{}), .{ .exact = "Bye" }, .{ .timeout_ms = 100 });
}

fn hang(page: *loupe.Page) !void {
    try visit(page);
    page.timeout_ms = 120_000;
    try page.waitForFunction("new Promise(() => {})", 120_000);
}

/// Waits for something that has nothing to do with the page.
fn sleep(_: *loupe.Page) !void {
    try testing.io.sleep(.fromSeconds(120), .awake);
}

fn spin(page: *loupe.Page) !void {
    page.timeout_ms = 120_000;
    try expectJson(page, "(() => { for (;;); })()", "0");
}

fn crash(page: *loupe.Page) !void {
    try visit(page);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    _ = try page.call(arena_state.allocator(), "Page.crash", struct {}{});
}

test "a test that fails, hangs or crashes its page leaves the others alone" {
    for ([_]bool{ true, false }) |is_shared| {
        errdefer std.debug.print("shared: {}\n", .{is_shared});
        var stand: Stand = try .init("/");
        defer stand.deinit();
        home = stand.url;
        const kinds = [_]struct { loupe.runner.Test, ?anyerror, []const u8 }{
            .{ .of("visit", visit), null, "" },
            .{ .of("fail", failInTheMiddle), error.ExpectationFailed, "Bye" },
            .{ .of("crash", crash), error.PageCrashed, "" },
            .{ .of("hang", hang), error.Timeout, "the test took longer than 15000 ms" },
            .{ .of("sleep", sleep), error.Timeout, "the test took longer than 15000 ms" },
            .{ .of("spin", spin), error.Timeout, "the test took longer than 15000 ms" },
        };
        // Good ones come before and after, and next to those that take long, for which there
        // is one worker less than all.
        var tests: [30]loupe.runner.Test = undefined;
        for (&tests, 0..) |*own, index| own.* = kinds[kindOf(index, kinds.len)][0];
        var options = stand.options(4, is_shared);
        // A slow machine needs some of it for the good ones.
        options.timeout_ms = 15_000;
        var report = try stand.run(&tests, options);
        defer report.deinit();
        for (report.results, 0..) |result, index| {
            const kind = kinds[kindOf(index, kinds.len)];
            errdefer std.debug.print("{s} {d}: {?t}: {s}\n", .{ result.name, index, result.err, result.problem });
            try testing.expectEqual(kind[1], result.err);
            try testing.expect(std.mem.find(u8, result.problem, kind[2]) != null);
            try testing.expect(result.duration_ns > 0 and result.duration_ns < 40 * std.time.ns_per_s);
        }
        // None of them is a reason for another browser.
        try testing.expectEqual(@as(usize, if (is_shared) 1 else 4), report.browsers_started);
        try testing.expectEqual(0, report.contexts_left);
        try testing.expectEqual(0, try countChildren());
    }
}

fn kindOf(index: usize, count: usize) usize {
    return if (index > 4 and index < 4 + count) index - 4 else 0;
}

const Killer = struct {
    /// `Browser.close` takes its time, and tests may come to it that find no page.
    method: []const u8 = "Browser.close",
    /// How many tests are still going to end their browser.
    left: std.atomic.Value(usize),

    fn call(context: ?*anyopaque, page: *loupe.Page) anyerror!void {
        const self: *Killer = @ptrCast(@alignCast(context.?));
        try visit(page);
        const left = self.left.load(.acquire);
        if (left == 0) return;
        self.left.store(left - 1, .release);
        page.session.connection.root.post(self.method, struct {}{}) catch {};
        // What a page has to say about it takes any of several forms.
        while (true) _ = page.pump(1_000) catch return error.ConnectionClosed;
    }
};

test "a browser that dies is replaced, but not for ever" {
    for ([_]struct { bool, usize, usize }{ .{ true, 1, 1 }, .{ false, 1, 1 }, .{ true, 100, 4 }, .{ false, 100, 4 } }) |case| {
        const is_shared, const deaths, const failures = case;
        errdefer std.debug.print("shared: {}, {d} deaths\n", .{ is_shared, deaths });
        var stand: Stand = try .init("/");
        defer stand.deinit();
        home = stand.url;
        var killer: Killer = .{ .left = .init(deaths) };
        const tests: [8]loupe.runner.Test = @splat(.{ .name = "killer", .context = &killer, .call = Killer.call });
        var report = try stand.run(&tests, stand.options(1, is_shared));
        defer report.deinit();
        for (report.results, 0..) |result, index| {
            errdefer std.debug.print("{d}: {?t}: {s}\n", .{ index, result.err, result.problem });
            const expected: ?anyerror = if (index < failures) error.ConnectionClosed else if (deaths > failures) error.BrowserGone else null;
            try testing.expectEqual(expected, result.err);
        }
        try testing.expectEqual(1 + @as(usize, @min(deaths, loupe.runner.MAX_RESTARTS)), report.browsers_started);
        try testing.expectEqual(0, try countChildren());
    }
}

test "a shared browser that dies fails only what ran in it" {
    var stand: Stand = try .init("/");
    defer stand.deinit();
    home = stand.url;
    var killer: Killer = .{ .method = "Browser.crash", .left = .init(1) };
    var tests: [24]loupe.runner.Test = @splat(.of("visit", visit));
    tests[5] = .{ .name = "killer", .context = &killer, .call = Killer.call };
    var report = try stand.run(&tests, stand.options(4, true));
    defer report.deinit();
    try testing.expectEqual(2, report.browsers_started);
    const failed = report.failedCount();
    try testing.expect(failed >= 1 and failed <= 4);
    try testing.expectEqual(error.ConnectionClosed, report.results[5].err.?);
    for (report.results[12..]) |result| try testing.expectEqual(null, result.err);
}

test "a run that is stopped ends at once" {
    for ([_]bool{ true, false }) |is_shared| {
        var stand: Stand = try .init("/");
        defer stand.deinit();
        home = stand.url;
        var stop: std.atomic.Value(bool) = .init(false);
        const tests = [_]loupe.runner.Test{ .of("visit", visit), .of("hang", hang), .of("sleep", sleep), .of("visit", visit) };
        var options = stand.options(2, is_shared);
        options.stop = &stop;
        const Stopper = struct {
            fn run(own: *std.atomic.Value(bool)) void {
                testing.io.sleep(.fromSeconds(3), .awake) catch {};
                own.store(true, .release);
            }
        };
        var stopper = try testing.io.concurrent(Stopper.run, .{&stop});
        defer stopper.cancel(testing.io);
        var report = try stand.run(&tests, options);
        defer report.deinit();
        try testing.expect(report.is_stopped);
        try testing.expectEqual(error.Canceled, report.results[2].err.?);
        try testing.expectEqual(error.Canceled, report.results[3].err.?);
        try testing.expect(report.duration_ns < 20 * std.time.ns_per_s);
        try testing.expectEqual(0, try countChildren());
    }
}

const Freezer = struct {
    meeting: *Meeting,
    is_frozen: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    /// Hangs the browsers once all tests have a page, and only then stops the run.
    fn call(context: ?*anyopaque, page: *loupe.Page) anyerror!void {
        const self: *Freezer = @ptrCast(@alignCast(context.?));
        try visit(page);
        try self.meeting.wait();
        if (!self.is_frozen.swap(true, .acq_rel)) {
            try testing.expect(try eachChild(.STOP) > 0);
            self.stop.store(true, .release);
        }
        try hang(page);
    }
};

test "a run that is stopped does not wait for a browser that hangs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |is_shared| {
        errdefer std.debug.print("shared: {}\n", .{is_shared});
        var stand: Stand = try .init("/");
        defer stand.deinit();
        home = stand.url;
        var meeting: Meeting = .{ .count = 2 };
        var freezer: Freezer = .{ .meeting = &meeting };
        const tests: [3]loupe.runner.Test = @splat(.{ .name = "freezer", .context = &freezer, .call = Freezer.call });
        var options = stand.options(2, is_shared);
        options.stop = &freezer.stop;
        var report = try stand.run(&tests, options);
        defer report.deinit();
        try testing.expect(report.is_stopped);
        for (report.results) |result| try testing.expectEqual(error.Canceled, result.err.?);
        const ms = report.duration_ns / std.time.ns_per_ms;
        errdefer std.debug.print("{d} ms\n", .{ms});
        // One wait for an answer alone would take that long.
        try testing.expect(ms < 5_000);
        try testing.expectEqual(0, try countChildren());
    }
}

fn freeze(page: *loupe.Page) !void {
    try visit(page);
    try testing.expect(try eachChild(.STOP) > 0);
}

test "a browser that hangs is replaced, although nobody stops the run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |is_shared| {
        errdefer std.debug.print("shared: {}\n", .{is_shared});
        var stand: Stand = try .init("/");
        defer stand.deinit();
        home = stand.url;
        const tests = [_]loupe.runner.Test{ .of("visit", visit), .of("freeze", freeze), .of("visit", visit), .of("visit", visit) };
        var options = stand.options(1, is_shared);
        options.timeout_ms = 5_000;
        var report = try stand.run(&tests, options);
        defer report.deinit();
        try expectPassed(&report);
        try testing.expectEqual(2, report.browsers_started);
        try testing.expectEqual(0, try countChildren());
    }
}

/// Is done just after its time is up, and before it is stopped.
fn passLate(page: *loupe.Page) !void {
    try visit(page);
    const left = page.cutoff.toDurationFromNow(testing.io).?.raw;
    try testing.io.sleep(.fromNanoseconds(left.nanoseconds + 300 * std.time.ns_per_ms), .awake);
}

/// As a wait for the end of the test that ends a moment too soon, which happens on macOS.
fn endEarly(page: *loupe.Page) !void {
    while (page.cutoff.toDurationFromNow(testing.io).?.raw.nanoseconds > 4 * std.time.ns_per_ms) {}
    return error.Timeout;
}

test "a test that passes after its time has failed" {
    var stand: Stand = try .init("/");
    defer stand.deinit();
    home = stand.url;
    const tests = [_]loupe.runner.Test{ .of("visit", visit), .of("late", passLate), .of("early", endEarly), .of("visit", visit) };
    var options = stand.options(1, true);
    options.timeout_ms = 5_000;
    var report = try stand.run(&tests, options);
    defer report.deinit();
    try testing.expectEqual(2, report.failedCount());
    for (report.results[1..3]) |result| {
        try testing.expectEqual(error.Timeout, result.err.?);
        try testing.expectEqualStrings("the test took longer than 5000 ms", result.problem);
    }
}

test "a test whose page does not open in time says so" {
    var stand: Stand = try .init("/");
    defer stand.deinit();
    home = stand.url;
    const tests: [3]loupe.runner.Test = @splat(.of("visit", visit));
    var options = stand.options(1, true);
    options.timeout_ms = 1;
    var report = try stand.run(&tests, options);
    defer report.deinit();
    for (report.results) |result| {
        try testing.expectEqual(error.Timeout, result.err.?);
        try testing.expectEqualStrings("the test took longer than 1 ms: its page did not open", result.problem);
    }
    try testing.expectEqual(1, report.browsers_started);
}

// The program.

fn boardSpec(arena: Allocator, url: []const u8, count: usize, expected: []const u8) ![]const u8 {
    const Step = struct { method: []const u8, params: std.json.Value };
    var steps: std.ArrayList(Step) = .empty;
    for ([_][2][]const u8{
        .{ "page.goto", try std.fmt.allocPrint(arena, "{{\"url\":\"{s}\"}}", .{url}) },
        .{ "locator.fill", "{\"locator\":{\"label\":\"New task\"},\"value\":\"Milk\"}" },
        .{ "locator.click", "{\"locator\":{\"role\":\"button\",\"name\":\"Add\"}}" },
        .{ "locator.fill", "{\"locator\":{\"label\":\"New task\"},\"value\":\"Bread\"}" },
        .{ "locator.click", "{\"locator\":{\"role\":\"button\",\"name\":\"Add\"}}" },
        .{ "locator.fill", "{\"locator\":{\"label\":\"New task\"},\"value\":\"Eggs\"}" },
        .{ "locator.click", "{\"locator\":{\"role\":\"button\",\"name\":\"Add\"}}" },
        .{ "locator.check", "{\"locator\":{\"label\":\"Bread\"}}" },
        .{ "expect.text", try std.fmt.allocPrint(arena, "{{\"locator\":{{\"testId\":\"summary\"}},\"expected\":{{\"exact\":\"{s}\"}},\"timeoutMs\":5000}}", .{expected}) },
        .{ "locator.selectOption", "{\"locator\":{\"label\":\"Show\"},\"values\":[\"open\"]}" },
        .{ "page.waitForFunction", "{\"expression\":\"document.querySelectorAll('#tasks li').length === 2\"}" },
    }) |step| try steps.append(arena, .{ .method = step[0], .params = try std.json.parseFromSliceLeaky(std.json.Value, arena, step[1], .{}) });
    const Test = struct { name: []const u8, steps: []const Step };
    const tests = try arena.alloc(Test, count);
    for (tests, 1..) |*own, number| own.* = .{ .name = try std.fmt.allocPrint(arena, "board {d}", .{number}), .steps = steps.items };
    return std.json.Stringify.valueAlloc(arena, .{ .tests = tests }, .{});
}

const Outcome = struct { term: std.process.Child.Term, out: []const u8, log: []const u8 };

/// Runs `loupe test` with the profiles of the stand.
fn runProgram(arena: Allocator, stand: *const Stand, args: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ build_options.loupe_exe, "test", "--no-sandbox", "--profile-dir", stand.profile_parent });
    try argv.appendSlice(arena, args);
    const result = try std.process.run(arena, testing.io, .{ .argv = argv.items, .environ_map = &stand.environ });
    try testing.expectEqual(0, try stand.countProfiles());
    return .{ .term = result.term, .out = result.stdout, .log = result.stderr };
}

test "forty specs on four workers pass each time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stand: Stand = try .init("/board.html");
    defer stand.deinit();
    const root = try stand.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const spec = try std.fs.path.join(arena, &.{ root, "board.json" });
    const json = try std.fs.path.join(arena, &.{ root, "report.json" });
    try stand.tmp.dir.writeFile(testing.io, .{ .sub_path = "board.json", .data = try boardSpec(arena, stand.url, 40, "1 of 3 done") });
    for (0..4) |round| {
        const is_shared = round < 3;
        const args = [_][]const u8{ "--workers", "4", "--json", json, spec, "--share-browser" };
        const outcome = try runProgram(arena, &stand, args[0 .. args.len - @intFromBool(!is_shared)]);
        errdefer std.debug.print("{s}{s}\n", .{ outcome.out, outcome.log });
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, outcome.term);
        try testing.expect(std.mem.startsWith(u8, outcome.out, if (is_shared) "40 passed, 0 failed (4 workers, shared browser) in " else "40 passed, 0 failed (4 workers, 4 browsers) in "));
        try testing.expectEqualStrings("", outcome.log);
        const text = try stand.tmp.dir.readFileAlloc(testing.io, "report.json", arena, .limited(1024 * 1024));
        const report = try std.json.parseFromSliceLeaky(struct { schemaVersion: u32, passed: usize, browsersStarted: usize, tests: []const struct { name: []const u8, passed: bool } }, arena, text, .{ .ignore_unknown_fields = true });
        try testing.expectEqual(40, report.passed);
        try testing.expectEqual(@as(usize, if (is_shared) 1 else 4), report.browsersStarted);
        try testing.expectEqualStrings("board 40", report.tests[39].name);
    }
}

test "the program says what failed, and refuses a wrong file before it runs anything" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stand: Stand = try .init("/board.html");
    defer stand.deinit();
    const root = try stand.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const good = try std.fs.path.join(arena, &.{ root, "good.json" });
    const bad = try std.fs.path.join(arena, &.{ root, "bad.json" });
    const wrong = try std.fs.path.join(arena, &.{ root, "wrong.json" });
    try stand.tmp.dir.writeFile(testing.io, .{ .sub_path = "good.json", .data = try boardSpec(arena, stand.url, 2, "1 of 3 done") });
    try stand.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.json", .data = try boardSpec(arena, stand.url, 1, "all done") });
    try stand.tmp.dir.writeFile(testing.io, .{ .sub_path = "wrong.json", .data = "{\"tests\":[{\"name\":\"n\",\"steps\":[{\"method\":\"locator.clack\"}]}]}" });
    {
        const outcome = try runProgram(arena, &stand, &.{ "--workers", "2", "--share-browser", good, bad });
        errdefer std.debug.print("{s}{s}\n", .{ outcome.out, outcome.log });
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, outcome.term);
        var lines = std.mem.splitScalar(u8, outcome.out, '\n');
        const line = lines.next().?;
        try testing.expect(std.mem.startsWith(u8, line, try std.fmt.allocPrint(arena, "FAIL {s}: board 1: step 9 expect.text: ExpectationFailed: ", .{bad})));
        try testing.expect(std.mem.find(u8, line, "1 of 3 done") != null);
        try testing.expect(std.mem.startsWith(u8, lines.next().?, "2 passed, 1 failed (2 workers, shared browser) in "));
    }
    {
        // Its first request would be seen.
        stand.server.clearRequests();
        const outcome = try runProgram(arena, &stand, &.{ good, wrong });
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, outcome.term);
        try testing.expectEqualStrings("", outcome.out);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}: test 1 \"n\": step 1 locator.clack: there is no such method\n", .{wrong}), outcome.log);
        try testing.expectEqual(0, stand.server.requestCount("/board.html"));
    }
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, (try runProgram(arena, &stand, &.{ "--workers", "17", good })).term);
    const outcome = try runProgram(arena, &stand, &.{ "--chrome", "no-such-browser", good });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, outcome.term);
    try testing.expect(std.mem.find(u8, outcome.log, "BrowserNotFound: no-such-browser") != null);
}

test "a signal in the middle leaves no process and no profile" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stand: Stand = try .init("/");
    defer stand.deinit();
    const root = try stand.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const spec = try std.fs.path.join(arena, &.{ root, "long.json" });
    const step = try std.fmt.allocPrint(arena, "{{\"name\":\"n\",\"steps\":[{{\"method\":\"page.goto\",\"params\":{{\"url\":\"{s}\"}}}},{{\"method\":\"expect.visible\",\"params\":{{\"locator\":{{\"css\":\"#never\"}}}}}}]}}", .{stand.url});
    try stand.tmp.dir.writeFile(testing.io, .{ .sub_path = "long.json", .data = try std.fmt.allocPrint(arena, "{{\"tests\":[{s},{s},{s}]}}", .{ step, step, step }) });
    const signals = [_]std.posix.SIG{ .TERM, .INT, .HUP };
    for (signals, [_]bool{ true, false, true }) |signal, is_shared| {
        errdefer std.debug.print("{t}\n", .{signal});
        const args = [_][]const u8{ build_options.loupe_exe, "test", "--no-sandbox", "--workers", "2", "--profile-dir", stand.profile_parent, spec, "--share-browser" };
        var child = try std.process.spawn(testing.io, .{ .argv = args[0 .. args.len - @intFromBool(!is_shared)], .environ_map = &stand.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
        defer child.kill(testing.io);
        const until = milliseconds(testing.io, 60_000);
        while (stand.server.requestCount("/") < 2) {
            if (loupe.websocket.isOver(testing.io, until)) return error.TestNeverBegan;
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
        stand.server.clearRequests();
        // The browsers have its stderr closed, and this pipe is not theirs either.
        const start: Io.Clock.Timestamp = .now(testing.io, .awake);
        try testing.expectEqual(0, std.posix.system.kill(child.id.?, signal));
        var buffer: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(testing.io, &buffer);
        const out = try reader.interface.allocRemaining(arena, .limited(64 * 1024));
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(testing.io));
        const ms = start.untilNow(testing.io).raw.toMilliseconds();
        errdefer std.debug.print("{d} ms\n", .{ms});
        try testing.expect(ms < STOP_LIMIT_MS);
        try testing.expect(std.mem.startsWith(u8, out, "stopped by a signal: 0 passed, 3 failed or not run (2 workers, "));
        try testing.expectEqual(0, try stand.countProfiles());
        try testing.expectEqual(0, try countUsers(stand.profile_parent));
    }
}

/// How many processes have a text in their arguments.
fn countUsers(text: []const u8) !usize {
    if (builtin.os.tag != .linux) return 0;
    var dir = try Io.Dir.cwd().openDir(testing.io, "/proc", .{ .iterate = true });
    defer dir.close(testing.io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        _ = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        var path: [32]u8 = undefined;
        const args = dir.readFileAlloc(testing.io, std.mem.print(&path, "{s}/cmdline", .{entry.name}) catch continue, testing.allocator, .limited(1024 * 1024)) catch continue;
        defer testing.allocator.free(args);
        if (std.mem.find(u8, args, text) != null) count += 1;
    }
    return count;
}
