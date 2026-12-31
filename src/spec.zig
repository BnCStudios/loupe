//! `loupe test`: tests that are written as JSON, run on several workers.
//!
//! A step is a method of the `loupe --pipe` protocol that takes a page, without the page.
//! All files are checked before anything runs.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const Value = std.json.Value;
const daemon = @import("daemon.zig");
const params_module = @import("params.zig");
const runner = @import("runner.zig");
const Page = @import("page.zig").Page;

/// Raised by a change that breaks readers of the JSON.
pub const SCHEMA_VERSION: u32 = 1;
const MAX_FILE_BYTES: usize = 16 * 1024 * 1024;
const MAX_DEFAULT_WORKERS: usize = 4;
/// Longest reason in a line of the output. The JSON has all of it.
const MAX_LINE_WORDS: usize = 1024;

pub const usage = std.fmt.comptimePrint(
    \\loupe test [options] SPEC...
    \\
    \\Runs the tests of JSON files, each in a page and a context of its own.
    \\
    \\  --workers N        how many run at the same time, 1 to {d} (default: half of the
    \\                     processors, at most {d})
    \\  --share-browser    all workers use one Chromium, over one pair of pipes; without it
    \\                     each has one of its own
    \\  --chrome PATH      the Chromium to start (default: CHROME, PATH, the usual places)
    \\  --no-sandbox       needed as root and in containers, for pages that you trust
    \\  --profile-dir DIR  where profiles are made and removed again (default: the temporary
    \\                     directory)
    \\  --timeout MS       limit for each test (default: 30000)
    \\  --json FILE        write a report as well, also when no browser starts; it replaces the file
    \\                     only when it is complete, and must not be one of the SPEC files
    \\
    \\A file is {{"tests":[{{"name":"...","steps":[{{"method":"...","params":{{...}}}}]}}]}}.
    \\A step is a method of loupe --pipe that acts on a page, waits or expects, such as
    \\page.goto, locator.click or expect.text, with its params but for the page.
    \\
    \\Exit code: 0 if all tests passed, 1 if one failed or the browser kept something of them, 2 if
    \\the arguments or a file are wrong.
    \\
, .{ runner.MAX_WORKERS, MAX_DEFAULT_WORKERS });

const File = struct {
    tests: []const struct {
        name: []const u8,
        steps: []const Step,
    },
};

const Step = struct {
    method: []const u8,
    params: Value = .{ .object = .empty },
};

/// A test of a file, and how far it came. Only the task that runs it uses it.
const Case = struct {
    file: []const u8,
    name: []const u8,
    steps: []const Step,
    /// The step that runs or failed, from 1. 0 before the first one and after the last one.
    at: usize = 0,

    fn call(context: ?*anyopaque, page: *Page) anyerror!void {
        const self: *Case = @ptrCast(@alignCast(context.?));
        var steps: daemon.Steps = undefined;
        try steps.init(page);
        defer steps.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
        defer arena_state.deinit();
        for (self.steps, 1..) |step, number| {
            _ = arena_state.reset(.retain_capacity);
            self.at = number;
            try steps.perform(arena_state.allocator(), step.method, step.params);
        }
        self.at = 0;
    }
};

/// Reads the tests of a file. What is wrong with it is written to `log`, all of it at once.
/// Everything lives in `arena`.
fn parse(arena: Allocator, name: []const u8, text: []const u8, cases: *std.ArrayList(Case), log: *Io.Writer) !void {
    if (!std.unicode.utf8ValidateSlice(text) or !params_module.isShallow(text)) {
        try log.print("{s}: is not UTF-8, or nested too deep\n", .{name});
        return error.WrongSpec;
    }
    var diagnostics: std.json.Diagnostics = .{};
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    scanner.enableDiagnostics(&diagnostics);
    // Numbers stay text, so that none of them loses digits on the way.
    const value = std.json.parseFromTokenSourceLeaky(Value, arena, &scanner, .{ .parse_numbers = false, .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return err;
        try log.print("{s}:{d}:{d}: {s}\n", .{ name, diagnostics.getLine(), diagnostics.getColumn(), if (err == error.DuplicateField) "a name comes twice in an object" else "is not JSON" });
        return error.WrongSpec;
    };
    var decoder: params_module.Decoder = .{ .arena = arena };
    try decoder.path.appendSlice(arena, "spec");
    const file = decoder.decode(File, value) catch |err| {
        if (err == error.OutOfMemory) return err;
        try log.print("{s}: {s}\n", .{ name, decoder.problem });
        return error.WrongSpec;
    };
    var is_wrong = false;
    if (file.tests.len == 0) {
        is_wrong = true;
        try log.print("{s}: has no tests\n", .{name});
    }
    for (file.tests, 1..) |own, number| {
        if (own.name.len == 0 or own.steps.len == 0) {
            is_wrong = true;
            try log.print("{s}: test {d} \"{s}\": has no {s}\n", .{ name, number, own.name, if (own.name.len == 0) "name" else "steps" });
        }
        for (own.steps, 1..) |step, at| {
            var problem: []const u8 = "";
            daemon.Steps.check(arena, step.method, step.params, &problem) catch |err| {
                if (err != error.InvalidStep) return err;
                is_wrong = true;
                try log.print("{s}: test {d} \"{s}\": step {d} {s}: {s}\n", .{ name, number, own.name, at, step.method[0..@min(step.method.len, 100)], problem });
            };
        }
        try cases.append(arena, .{ .file = name, .name = own.name, .steps = own.steps });
    }
    if (is_wrong) return error.WrongSpec;
}

const Command = struct {
    options: runner.Options,
    json_path: ?[]const u8 = null,
    files: []const []const u8 = &.{},
};

/// Null when the arguments are wrong, as `problem` then says.
fn parseArgs(arena: Allocator, environ_map: *const Environ.Map, args: []const [:0]const u8, problem: *[]const u8) Allocator.Error!?Command {
    var command: Command = .{ .options = .{ .workers = defaultWorkers(std.Thread.getCpuCount() catch 1) } };
    command.options.launch.profile_parent = daemon.temporaryDir(environ_map);
    command.options.launch.transport = .pipe;
    command.options.launch.is_tied = true;
    var files: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        problem.* = arg;
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (arg.len == 0) return null;
            try files.append(arena, arg);
            continue;
        }
        const name = std.meta.stringToEnum(enum { @"--share-browser", @"--no-sandbox", @"--workers", @"--chrome", @"--profile-dir", @"--timeout", @"--json" }, arg) orelse return null;
        switch (name) {
            .@"--share-browser" => {
                command.options.share_browser = true;
                continue;
            },
            .@"--no-sandbox" => {
                command.options.launch.has_no_sandbox = true;
                continue;
            },
            else => {},
        }
        index += 1;
        if (index == args.len) {
            problem.* = try std.mem.concat(arena, u8, &.{ arg, " needs a value" });
            return null;
        }
        const value = args[index];
        problem.* = try std.mem.join(arena, " ", &.{ arg, value });
        if (value.len == 0) return null;
        switch (name) {
            .@"--share-browser", .@"--no-sandbox" => unreachable,
            .@"--workers" => {
                command.options.workers = std.fmt.parseInt(usize, value, 10) catch return null;
                if (command.options.workers == 0 or command.options.workers > runner.MAX_WORKERS) return null;
            },
            .@"--timeout" => {
                command.options.timeout_ms = std.fmt.parseInt(u32, value, 10) catch return null;
                if (command.options.timeout_ms == 0) return null;
            },
            .@"--chrome" => command.options.launch.executable = value,
            .@"--profile-dir" => command.options.launch.profile_parent = value,
            .@"--json" => command.json_path = value,
        }
    }
    problem.* = "at least one file is needed";
    if (files.items.len == 0) return null;
    command.files = files.items;
    return command;
}

/// The browser has threads and processes of its own for each page.
fn defaultWorkers(processors: usize) usize {
    return std.math.clamp(processors / 2, 1, MAX_DEFAULT_WORKERS);
}

/// Whether two paths lead to the same file, by whatever name or link.
fn isSameFile(io: Io, a: []const u8, b: []const u8) Io.Cancelable!bool {
    const one = Io.Dir.cwd().statFile(io, a, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    const other = Io.Dir.cwd().statFile(io, b, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    // The number alone can come twice, in two file systems.
    return one.kind == .file and one.inode == other.inode and one.size == other.size and one.mtime.nanoseconds == other.mtime.nanoseconds;
}

/// Where the report goes. The file that is there stays as it is until the new one is complete.
const Output = union(enum) {
    atomic: Io.File.Atomic,
    /// Such as a terminal or a pipe, which cannot be replaced.
    direct: Io.File,

    fn open(arena: Allocator, io: Io, path: []const u8) !Output {
        const cwd = Io.Dir.cwd();
        const kind = if (cwd.statFile(io, path, .{})) |stat| stat.kind else |err| if (err == error.FileNotFound) null else return err;
        if (kind == .directory) return error.IsDir;
        if (kind != null and kind != .file) return .{ .direct = try cwd.openFile(io, path, .{ .mode = .write_only }) };
        // A link stays, and leads to the new file.
        const target = if (kind == null) path else try cwd.realPathFileAlloc(io, path, arena);
        return .{ .atomic = try cwd.createFileAtomic(io, target, .{ .replace = true }) };
    }

    fn write(self: *Output, io: Io, text: []const u8) !void {
        switch (self.*) {
            .atomic => |*own| {
                try own.file.writeStreamingAll(io, text);
                try own.replace(io);
            },
            .direct => |file| try file.writeStreamingAll(io, text),
        }
    }

    fn close(self: *Output, io: Io) void {
        switch (self.*) {
            .atomic => |*own| own.deinit(io),
            .direct => |file| file.close(io),
        }
    }
};

/// `stop` ends the run when a signal handler sets it.
pub fn main(gpa: Allocator, io: Io, environ_map: *const Environ.Map, args: []const [:0]const u8, out: *Io.Writer, log: *Io.Writer, stop: ?*const std.atomic.Value(bool)) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer log.flush() catch {};
    var problem: []const u8 = "";
    var command = try parseArgs(arena, environ_map, args, &problem) orelse {
        try log.print("loupe test: {s}\n{s}", .{ problem, usage });
        return 2;
    };
    var cases: std.ArrayList(Case) = .empty;
    var is_wrong = false;
    for (command.files) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_FILE_BYTES)) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            is_wrong = true;
            try log.print("{s}: cannot be read: {t}\n", .{ path, err });
            continue;
        };
        parse(arena, path, text, &cases, log) catch |err| {
            if (err != error.WrongSpec) return err;
            is_wrong = true;
        };
    }
    if (command.json_path) |path| for (command.files) |file| if (try isSameFile(io, path, file)) {
        is_wrong = true;
        try log.print("--json {s}: is the same file as {s}, which has tests\n", .{ path, file });
    };
    if (is_wrong) return 2;
    // Before the tests take their time.
    var json: ?Output = if (command.json_path) |path| Output.open(arena, io, path) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        try log.print("{s}: cannot be written: {t}\n", .{ path, err });
        return 2;
    } else null;
    defer if (json) |*output| output.close(io);

    const tests = try arena.alloc(runner.Test, cases.items.len);
    for (tests, cases.items) |*own, *case| own.* = .{ .name = case.name, .context = case, .call = Case.call };
    command.options.stop = stop;
    command.options.launch.log = log;
    var report = runner.run(gpa, io, environ_map, tests, command.options) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        try log.print("\nloupe test: the browser did not start: {t}{s}{s}\n", .{ err, if (err == error.BrowserNotFound) ": " else "", if (err == error.BrowserNotFound) command.options.launch.executable orelse "name one with --chrome" else "" });
        if (json) |*output| writeJson(arena, io, output, try toJsonWithoutBrowser(arena, err, cases.items, command.options), command.json_path.?, log) catch |other| if (other != error.NotWritten) return other;
        return 1;
    };
    defer report.deinit();
    try writeLines(arena, &report, cases.items, command.options.share_browser, out);
    try out.flush();
    var is_good = report.failedCount() == 0 and !report.is_stopped and (report.contexts_left orelse 0) == 0;
    if (json) |*output| {
        const own = try toJson(arena, &report, cases.items, command.options.share_browser);
        writeJson(arena, io, output, own, command.json_path.?, log) catch |err| {
            if (err != error.NotWritten) return err;
            is_good = false;
        };
    }
    return if (is_good) 0 else 1;
}

fn writeJson(arena: Allocator, io: Io, output: *Output, report: JsonReport, path: []const u8, log: *Io.Writer) !void {
    const text = try std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 });
    output.write(io, text) catch |err| {
        if (err == error.Canceled) return err;
        try log.print("{s}: cannot be written: {t}\n", .{ path, err });
        return error.NotWritten;
    };
}

fn writeLines(arena: Allocator, report: *const runner.Report, cases: []const Case, is_shared: bool, out: *Io.Writer) !void {
    for (report.results, cases) |result, case| {
        const err = result.err orelse continue;
        // Those that the signal stopped did nothing wrong.
        if (report.is_stopped and err == error.Canceled) continue;
        try out.print("FAIL {s}: {s}: ", .{ case.file, try oneLine(arena, case.name) });
        if (case.at > 0) try out.print("step {d} {s}: ", .{ case.at, case.steps[case.at - 1].method });
        try out.print("{t}{s}{s}\n", .{ err, if (result.problem.len > 0) ": " else "", try oneLine(arena, result.problem) });
    }
    const left = report.contexts_left orelse 0;
    if (left > 0) try out.print("FAIL: the browser did not remove {d} context{s} of the tests\n", .{ left, plural(left) });
    const failed = report.failedCount();
    if (report.is_stopped) try out.writeAll("stopped by a signal: ");
    try out.print("{d} passed, {d} {s} ({d} worker{s}, ", .{ report.results.len - failed, failed, if (report.is_stopped) "failed or not run" else "failed", report.workers, plural(report.workers) });
    if (is_shared) try out.writeAll("shared browser") else try out.print("{d} browser{s}", .{ report.browsers_started, plural(report.browsers_started) });
    try out.print(") in {d} ms\n", .{report.duration_ns / std.time.ns_per_ms});
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

/// Words of a page, without what would make them look like other lines.
fn oneLine(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var end = @min(text.len, MAX_LINE_WORDS);
    // Not in the middle of a character.
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    const out = try arena.dupe(u8, text[0..end]);
    for (out) |*byte| if (std.ascii.isControl(byte.*)) {
        byte.* = ' ';
    };
    return out;
}

const JsonReport = struct {
    schemaVersion: u32 = SCHEMA_VERSION,
    passed: usize,
    failed: usize,
    workers: usize,
    sharedBrowser: bool,
    browsersStarted: usize,
    durationMs: f64,
    /// By a signal. The tests that were not over by then are `failed` with `Canceled`.
    stopped: bool = false,
    /// What the browsers did not remove although they were asked to. Null if they did not say.
    contextsLeft: ?usize = null,
    /// Why no browser started, and then no test ran.
    @"error": ?[]const u8 = null,
    tests: []const JsonTest,

    const JsonTest = struct {
        file: []const u8,
        name: []const u8,
        passed: bool,
        durationMs: f64,
        step: ?usize = null,
        method: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
        problem: ?[]const u8 = null,
    };
};

fn toJson(arena: Allocator, report: *const runner.Report, cases: []const Case, is_shared: bool) Allocator.Error!JsonReport {
    const tests = try arena.alloc(JsonReport.JsonTest, cases.len);
    for (tests, report.results, cases) |*own, result, case| {
        own.* = .{ .file = case.file, .name = case.name, .passed = result.err == null, .durationMs = toMs(result.duration_ns) };
        const err = result.err orelse continue;
        own.@"error" = @errorName(err);
        if (result.problem.len > 0) own.problem = result.problem;
        if (case.at == 0) continue;
        own.step = case.at;
        own.method = case.steps[case.at - 1].method;
    }
    const failed = report.failedCount();
    return .{
        .passed = report.results.len - failed,
        .failed = failed,
        .workers = report.workers,
        .sharedBrowser = is_shared,
        .browsersStarted = report.browsers_started,
        .durationMs = toMs(report.duration_ns),
        .stopped = report.is_stopped,
        .contextsLeft = report.contexts_left,
        .tests = tests,
    };
}

fn toJsonWithoutBrowser(arena: Allocator, err: anyerror, cases: []const Case, options: runner.Options) Allocator.Error!JsonReport {
    const tests = try arena.alloc(JsonReport.JsonTest, cases.len);
    for (tests, cases) |*own, case| own.* = .{ .file = case.file, .name = case.name, .passed = false, .durationMs = 0, .@"error" = @errorName(err) };
    return .{
        .passed = 0,
        .failed = cases.len,
        .workers = @min(options.workers, cases.len),
        .sharedBrowser = options.share_browser,
        .browsersStarted = 0,
        .durationMs = 0,
        .@"error" = @errorName(err),
        .tests = tests,
    };
}

fn toMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns / std.time.ns_per_us)) / std.time.us_per_ms;
}

const testing = std.testing;

fn expectWrong(text: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var cases: std.ArrayList(Case) = .empty;
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    try testing.expectError(error.WrongSpec, parse(arena_state.allocator(), "a.json", text, &cases, &log.writer));
    try testing.expectEqualStrings(expected, log.written());
}

test "what is wrong with a file is said with its test and step, all at once" {
    try expectWrong("{\"tests\":[\n{]}", "a.json:2:2: is not JSON\n");
    try expectWrong("{\"tests\":[],\"tests\":[]}", "a.json:1:23: a name comes twice in an object\n");
    try expectWrong("[]", "a.json: spec: expected an object\n");
    try expectWrong("{\"tests\":[]}", "a.json: has no tests\n");
    try expectWrong("{\"tests\":[{\"name\":\"n\",\"steps\":[]}]}", "a.json: test 1 \"n\": has no steps\n");
    try expectWrong("{\"tests\":[{\"name\":\"n\",\"steps\":[{\"method\":\"page.goto\",\"param\":{}}]}]}", "a.json: spec.tests[0].steps[0]: unknown field \"param\"\n");
    try expectWrong(
        \\{"tests":[{"name":"n","steps":[
        \\  {"method":"page.goto","params":{"url":"http://a/"}},
        \\  {"method":"page.goto"},
        \\  {"method":"page.fly","params":{}},
        \\  {"method":"page.title"},
        \\  {"method":"page.close"},
        \\  {"method":"browser.close"},
        \\  {"method":"page.goto","params":{"page":"p1","url":"http://a/"}},
        \\  {"method":"page.goto","params":[]},
        \\  {"method":"page.goto","params":{"url":"http://a/","timeoutMs":0}},
        \\  {"method":"locator.click","params":{"locator":{"css":"a","text":"b"}}},
        \\  {"method":"locator.fill","params":{"locator":{"css":"a"},"value":7}},
        \\  {"method":"page.evaluate","params":{}},
        \\  {"method":"page.route","params":{"pattern":"**","callback":true}},
        \\  {"method":"page.route","params":{"pattern":"**"}},
        \\  {"method":"page.route","params":{"pattern":"**","decision":{"fulfill":{"status":99}}}},
        \\  {"method":"cdp.send","params":{"browser":"b1","method":"Browser.close"}}
        \\]},{"name":"","steps":[{"method":"expect.visible","params":{"locator":{"css":"a"}}}]}]}
    ,
        \\a.json: test 1 "n": step 2 page.goto: params.url: missing
        \\a.json: test 1 "n": step 3 page.fly: there is no such method
        \\a.json: test 1 "n": step 4 page.title: is not for a test, which has one page and does not look at answers: use one that acts, waits or expects
        \\a.json: test 1 "n": step 5 page.close: is not for a test, which has one page and does not look at answers: use one that acts, waits or expects
        \\a.json: test 1 "n": step 6 browser.close: is not for a test, which has one page and does not look at answers: use one that acts, waits or expects
        \\a.json: test 1 "n": step 7 page.goto: params.page: is not given, because each test has a page of its own
        \\a.json: test 1 "n": step 8 page.goto: params: expected an object
        \\a.json: test 1 "n": step 9 page.goto: params.timeoutMs: has to be more than 0
        \\a.json: test 1 "n": step 10 locator.click: params.locator: needs exactly one of css, role, text, label and testId
        \\a.json: test 1 "n": step 11 locator.fill: params.value: expected a string
        \\a.json: test 1 "n": step 12 page.evaluate: params: needs either expression or function
        \\a.json: test 1 "n": step 13 page.route: params.callback: there is no client to ask
        \\a.json: test 1 "n": step 14 page.route: params.decision: missing
        \\a.json: test 1 "n": step 15 page.route: decision.fulfill.status: has to be from 200 to 599
        \\a.json: test 1 "n": step 16 cdp.send: params.browser: is not for a test, which has only a page
        \\a.json: test 2 "": has no name
        \\
    );
}

test "a report is not written over its tests, and only as a whole" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const spec = try std.fs.path.join(arena, &.{ root, "spec.json" });
    const text = "{\"tests\":[{\"name\":\"n\",\"steps\":[{\"method\":\"page.goto\",\"params\":{\"url\":\"http://a/\"}}]}]}";
    try tmp.dir.writeFile(io, .{ .sub_path = "spec.json", .data = text });
    try tmp.dir.createDir(io, "in", .default_dir);
    // Windows needs a right for links that point, and `Io` makes no others there.
    const has_links = builtin.os.tag != .windows;
    if (has_links) {
        try tmp.dir.symLink(io, "spec.json", "link.json", .{});
        try Io.Dir.hardLink(tmp.dir, "spec.json", tmp.dir, "hard.json", io, .{});
    }
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    for ([_][]const u8{ "spec.json", "in/../spec.json", "hard.json", "link.json" }, 0..) |name, index| {
        if (!has_links and index >= 2) continue;
        errdefer std.debug.print("{s}\n", .{name});
        const json = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, name }, 0);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        try testing.expectEqual(2, try main(testing.allocator, io, &environ, &.{ "--json", json, "--chrome", "no-such-browser", try arena.dupeSentinel(u8, spec, 0) }, &out.writer, &log.writer, null));
        try testing.expect(std.mem.find(u8, log.written(), "is the same file as ") != null);
        try testing.expectEqualStrings(text, try tmp.dir.readFileAlloc(io, "spec.json", arena, .limited(1024)));
    }

    const report = try std.fmt.allocPrintSentinel(arena, "{s}/report.json", .{root}, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "report.json", .data = "old" });
    {
        var output: Output = try .open(arena, io, report);
        defer output.close(io);
        try testing.expectEqualStrings("old", try tmp.dir.readFileAlloc(io, "report.json", arena, .limited(1024)));
    }
    try testing.expectEqualStrings("old", try tmp.dir.readFileAlloc(io, "report.json", arena, .limited(1024)));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    try testing.expectEqual(1, try main(testing.allocator, io, &environ, &.{ "--json", report, "--profile-dir", try arena.dupeSentinel(u8, root, 0), "--chrome", "no-such-browser", try arena.dupeSentinel(u8, spec, 0) }, &out.writer, &log.writer, null));
    const got = try std.json.parseFromSliceLeaky(struct { passed: usize, failed: usize, @"error": []const u8, tests: []const struct { name: []const u8, passed: bool, @"error": []const u8 } }, arena, try tmp.dir.readFileAlloc(io, "report.json", arena, .limited(4096)), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(0, got.passed);
    try testing.expectEqual(1, got.failed);
    try testing.expectEqualStrings("BrowserNotFound", got.@"error");
    try testing.expectEqualStrings("BrowserNotFound", got.tests[0].@"error");
    // No other file is left.
    var count: usize = 0;
    var entries = tmp.dir.iterate();
    while (try entries.next(io)) |_| count += 1;
    try testing.expectEqual(@as(usize, if (builtin.os.tag == .windows) 4 else 5), count);
}

test "arguments are checked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", "there");
    var problem: []const u8 = "";
    const least = (try parseArgs(arena, &environ, &.{"a.json"}, &problem)).?;
    try testing.expect(!least.options.share_browser and least.options.workers >= 1 and least.options.workers <= MAX_DEFAULT_WORKERS);
    try testing.expectEqualStrings("there", least.options.launch.profile_parent);
    const most = (try parseArgs(arena, &environ, &.{ "a.json", "--workers", "16", "--share-browser", "--chrome", "c", "--no-sandbox", "--profile-dir", "d", "--timeout", "7", "--json", "r.json", "b.json" }, &problem)).?;
    try testing.expectEqual(16, most.options.workers);
    try testing.expect(most.options.share_browser and most.options.launch.has_no_sandbox);
    try testing.expectEqual(7, most.options.timeout_ms);
    try testing.expectEqualStrings("d", most.options.launch.profile_parent);
    try testing.expectEqual(2, most.files.len);
    for ([_]struct { []const [:0]const u8, []const u8 }{
        .{ &.{}, "at least one file is needed" },
        .{ &.{"--share-browser"}, "at least one file is needed" },
        .{ &.{ "--workers", "0", "a" }, "--workers 0" },
        .{ &.{ "--workers", "17", "a" }, "--workers 17" },
        .{ &.{ "a", "--workers" }, "--workers needs a value" },
        .{ &.{ "--timeout", "0", "a" }, "--timeout 0" },
        .{ &.{ "--worker", "1", "a" }, "--worker" },
    }) |case| {
        try testing.expectEqual(null, try parseArgs(arena, &environ, case[0], &problem));
        try testing.expectEqualStrings(case[1], problem);
    }
    for ([_][2]usize{ .{ 1, 1 }, .{ 2, 1 }, .{ 6, 3 }, .{ 8, 4 }, .{ 128, 4 } }) |case| try testing.expectEqual(case[1], defaultWorkers(case[0]));
}

test "a report has a line for each failure, and one for all" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = [_]Step{ .{ .method = "page.goto" }, .{ .method = "expect.text" } };
    var words = "expected \"a\"\nFAIL".*;
    var results = [_]runner.Result{
        .{ .name = "one", .err = null, .problem = &.{}, .duration_ns = 1_500_000 },
        .{ .name = "two", .err = error.ExpectationFailed, .problem = &words, .duration_ns = 0 },
        .{ .name = "three", .err = error.BrowserGone, .problem = &.{}, .duration_ns = 0 },
    };
    const cases = [_]Case{ .{ .file = "a.json", .name = "one", .steps = &steps }, .{ .file = "a.json", .name = "two", .steps = &steps, .at = 2 }, .{ .file = "b.json", .name = "three", .steps = &steps } };
    var report: runner.Report = .{ .gpa = arena, .results = &results, .workers = 2, .browsers_started = 1, .duration_ns = 12_345_678, .is_stopped = false, .contexts_left = 0 };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeLines(arena, &report, &cases, true, &out.writer);
    try testing.expectEqualStrings(
        \\FAIL a.json: two: step 2 expect.text: ExpectationFailed: expected "a" FAIL
        \\FAIL b.json: three: BrowserGone
        \\1 passed, 2 failed (2 workers, shared browser) in 12 ms
        \\
    , out.written());
    out.clearRetainingCapacity();
    report.contexts_left = 2;
    try writeLines(arena, &report, &cases, true, &out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "\nFAIL: the browser did not remove 2 contexts of the tests\n1 passed, ") != null);
    out.clearRetainingCapacity();
    report.workers = 1;
    report.is_stopped = true;
    results[2].err = error.Canceled;
    try writeLines(arena, &report, &cases, false, &out.writer);
    try testing.expect(std.mem.endsWith(u8, out.written(), "\nstopped by a signal: 1 passed, 2 failed or not run (1 worker, 1 browser) in 12 ms\n"));
    const text = try std.json.Stringify.valueAlloc(arena, try toJson(arena, &report, &cases, true), .{});
    try testing.expect(std.mem.find(u8, text, "{\"file\":\"a.json\",\"name\":\"one\",\"passed\":true,\"durationMs\":1.5,\"step\":null,") != null);
    try testing.expect(std.mem.find(u8, text, "\"stopped\":true,\"contextsLeft\":2,") != null);
    try testing.expect(std.mem.find(u8, text, "\"step\":2,\"method\":\"expect.text\",\"error\":\"ExpectationFailed\",\"problem\":\"expected \\\"a\\\"\\nFAIL\"") != null);
}
