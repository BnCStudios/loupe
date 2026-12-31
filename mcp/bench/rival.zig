//! Compares MCP servers for browsers: the same work on the same pages with the same browser.
//!
//! A server that gets anything wrong ends the benchmark, because it is easy to be fast at
//! the wrong thing.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const milliseconds = loupe.websocket.milliseconds;
const memory = @import("memory.zig");
const pages = @import("pages.zig");
const Step = pages.Step;
const Workload = pages.Workload;

/// Raised by a change that breaks readers of the JSON.
const SCHEMA_VERSION: u32 = 1;
const DEFAULT_RUNS: u32 = 7;
const MAX_RUNS: u32 = 1000;
/// Longest time for one trial, after which its server is killed.
const TRIAL_MS: u32 = 120_000;
/// How long a warm server is left alone before the clock starts.
const IDLE_MS: i64 = 800;
/// How long a server may take to end.
const LEAVE_MS: u32 = 10_000;
/// Longest time for a post to arrive after the page has said that all is done.
const ARRIVE_MS: u32 = 5_000;
const MAX_LINE: usize = 32 << 20;

const usage =
    \\bench-rival: compares MCP servers for browsers on one Chromium.
    \\
    \\  --browser PATH          the Chromium for all of them; needed
    \\  --loupe-mcp PATH        the server to measure; `zig build bench-rival` gives the one it built
    \\  --baseline PATH         an older loupe-mcp, to compare with
    \\  --bloodwright PATH      cli.js of Bloodwright, to compare with; needs --node
    \\  --node PATH             the node that runs it
    \\  --loupe PATH            the loupe program, whose `test` runs the specs of runner-40; without it
    \\                          that workload is skipped
    \\  --workload NAME         only this one, can be repeated
    \\  --runs N                trials of each arm, 7 by default
    \\  --no-sandbox            start Chromium without its sandbox, for all arms, on hosts that have
    \\                          no user namespaces
    \\  --commit SHA            for the report
    \\  --json FILE             write the report there too
    \\
;

const Command = struct {
    browser: []const u8 = "",
    loupe_mcp: []const u8 = "",
    baseline: ?[]const u8 = null,
    bloodwright: ?[]const u8 = null,
    node: ?[]const u8 = null,
    loupe: ?[]const u8 = null,
    workloads: []const Workload = &pages.workloads,
    runs: u32 = DEFAULT_RUNS,
    has_no_sandbox: bool = false,
    commit: ?[]const u8 = null,
    json_path: ?[]const u8 = null,

    /// Null and a `problem` when they make no sense.
    fn parse(arena: Allocator, args: []const []const u8, problem: *[]const u8) Allocator.Error!?Command {
        var self: Command = .{};
        var chosen: std.ArrayList(Workload) = .empty;
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            problem.* = args[index];
            if (std.mem.eql(u8, args[index], "--no-sandbox")) {
                self.has_no_sandbox = true;
                continue;
            }
            const Flag = enum { @"--browser", @"--loupe-mcp", @"--baseline", @"--bloodwright", @"--node", @"--loupe", @"--workload", @"--runs", @"--commit", @"--json" };
            const flag = std.meta.stringToEnum(Flag, args[index]) orelse return null;
            index += 1;
            if (index == args.len) return null;
            const value = args[index];
            problem.* = try std.mem.join(arena, " ", &.{ args[index - 1], value });
            switch (flag) {
                .@"--browser" => self.browser = value,
                .@"--loupe-mcp" => self.loupe_mcp = value,
                .@"--baseline" => self.baseline = value,
                .@"--bloodwright" => self.bloodwright = value,
                .@"--node" => self.node = value,
                .@"--loupe" => self.loupe = value,
                .@"--workload" => try chosen.append(arena, for (pages.workloads) |workload| {
                    if (std.mem.eql(u8, workload.name, value)) break workload;
                } else return null),
                .@"--runs" => {
                    self.runs = std.fmt.parseInt(u32, value, 10) catch return null;
                    if (self.runs == 0 or self.runs > MAX_RUNS) return null;
                },
                .@"--commit" => self.commit = value,
                .@"--json" => self.json_path = value,
            }
        }
        problem.* = "--browser and --loupe-mcp are needed";
        if (self.browser.len == 0 or self.loupe_mcp.len == 0) return null;
        problem.* = "--bloodwright and --node go together";
        if ((self.bloodwright == null) != (self.node == null)) return null;
        if (chosen.items.len > 0) self.workloads = chosen.items;
        return self;
    }
};

/// One way to do the work.
const Arm = struct {
    name: []const u8,
    /// Who reads the numbers has to know this.
    about: []const u8,
    kind: enum {
        /// One `exec` for each step.
        loupe,
        /// One `exec` for all steps.
        loupe_script,
        bloodwright,
        /// Programs that run the specs of `Bench.specs`.
        loupe_test,
        bloodwright_test,
    },
    argv: []const []const u8,
    is_warm: bool = false,
};

const Trial = struct {
    ms: f64,
    memory: memory.Usage,
};

const Bench = struct {
    gpa: Allocator,
    /// Lives as long as the report.
    arena: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    server: *loupe.Server,
    /// Where the server got to, without a `/` at the end.
    site: []const u8,
    /// Directory of the specs, and of what the runners say.
    specs: []const u8,

    /// Runs each arm once per round. Another one is first each time, so that none always has
    /// the cache, or the heat, that the others left.
    fn measure(self: *Bench, workload: Workload, arms: []const Arm, runs: u32) ![]const []const Trial {
        const trials = try self.arena.alloc([]Trial, arms.len);
        for (trials) |*own| own.* = try self.arena.alloc(Trial, runs);
        for (0..runs) |run| for (0..arms.len) |offset| {
            const index = (run + offset) % arms.len;
            errdefer std.debug.print("{s} failed at {s}, in round {d}\n", .{ arms[index].name, workload.name, run + 1 });
            trials[index][run] = try self.runOnce(arms[index], workload);
        };
        return trials;
    }

    fn runOnce(self: *Bench, arm: Arm, workload: Workload) !Trial {
        if (workload.is_runner) return self.runTests(arm);
        var client: Client = undefined;
        try client.init(self, arm);
        defer client.deinit();
        return client.run(workload);
    }

    fn writeSpecs(self: *Bench) !void {
        const cwd = Io.Dir.cwd();
        for (1..pages.suites + 1) |suite| {
            const name = try std.fmt.allocPrint(self.arena, "{s}/suite-{d}", .{ self.specs, suite });
            try cwd.writeFile(self.io, .{ .sub_path = try std.mem.concat(self.arena, u8, &.{ name, ".json" }), .data = try pages.loupeSpec(self.arena, self.site, suite) });
            try cwd.writeFile(self.io, .{ .sub_path = try std.mem.concat(self.arena, u8, &.{ name, ".spec.mjs" }), .data = try pages.playwrightSpec(self.arena, self.site, suite) });
        }
    }

    /// From the start of the program to its end.
    fn runTests(self: *Bench, arm: Arm) !Trial {
        const io = self.io;
        const path = try std.fs.path.join(self.arena, &.{ self.specs, "said.txt" });
        const said = try Io.Dir.cwd().createFile(io, path, .{});
        defer said.close(io);
        self.server.clearRequests();
        const start: Io.Clock.Timestamp = .now(io, .awake);
        var program: Program = undefined;
        try program.init(self, arm, .{ .argv = arm.argv, .environ_map = self.environ_map, .cwd = .{ .path = self.specs }, .stdin = .ignore, .stdout = .{ .file = said }, .stderr = .{ .file = said }, .pgid = 0 });
        const term = program.child.wait(io) catch |err| {
            program.deinit();
            return err;
        };
        const ms = @as(f64, @floatFromInt(start.untilNow(io).raw.nanoseconds)) / std.time.ns_per_ms;
        const peak = program.sampler.stop();
        program.deinit();
        const text = try Io.Dir.cwd().readFileAlloc(io, path, self.arena, .limited(1 << 20));
        const tests = pages.suites * pages.tests_per_suite;
        const count = self.server.requestCount(pages.board_target);
        const wanted = std.fmt.comptimePrint("{d} passed, 0 failed", .{tests});
        if (!std.meta.eql(term, .{ .exited = 0 }) or std.mem.find(u8, text, wanted) == null or count != tests) {
            std.debug.print("{s} should have said {s}. It opened the page {d} times, and said\n{s}\n", .{ arm.name, wanted, count, text[text.len -| 4000..] });
            return error.WrongAnswer;
        }
        return .{ .ms = ms, .memory = try peak };
    }
};

/// A program that is measured, and killed when it goes on for too long. It has a process
/// group of its own, for all that it starts.
const Program = struct {
    io: Io,
    name: []const u8,
    child: std.process.Child,
    group: i32,
    sampler: memory.Sampler,
    watch: Io.Future(void) = undefined,
    is_over: Io.Event = .unset,

    /// In place, because its tasks point to it.
    fn init(self: *Program, bench: *Bench, arm: Arm, options: std.process.SpawnOptions) !void {
        const io = bench.io;
        self.* = .{ .io = io, .name = arm.name, .child = try std.process.spawn(io, options), .group = undefined, .sampler = undefined };
        self.group = self.child.id.?;
        errdefer self.end();
        self.watch = try io.concurrent(killAfter, .{ self, TRIAL_MS });
        errdefer self.watch.cancel(io);
        self.sampler = .{ .gpa = bench.gpa, .io = io, .root = self.group };
        try self.sampler.start();
    }

    fn deinit(self: *Program) void {
        _ = self.sampler.stop() catch {};
        self.watch.cancel(self.io);
        self.end();
    }

    /// Lets it leave by itself at first, so that it takes its browser along.
    fn end(self: *Program) void {
        const io = self.io;
        if (self.child.id == null) return;
        if (self.child.stdin) |stdin| stdin.close(io);
        self.child.stdin = null;
        var late = io.concurrent(killAfter, .{ self, LEAVE_MS }) catch {
            self.killGroup();
            self.child.kill(io);
            return;
        };
        _ = self.child.wait(io) catch {};
        late.cancel(io);
    }

    fn killAfter(self: *Program, limit_ms: u32) void {
        self.is_over.waitTimeout(self.io, milliseconds(self.io, limit_ms)) catch |err| if (err == error.Timeout) {
            std.debug.print("{s} took more than {d} ms, and is killed\n", .{ self.name, limit_ms });
            self.killGroup();
        };
    }

    fn killGroup(self: *Program) void {
        _ = std.posix.system.kill(-self.group, .KILL);
    }
};

/// A server that was started for one trial, and what it is asked.
const Client = struct {
    bench: *Bench,
    arm: Arm,
    arena_state: std.heap.ArenaAllocator,
    program: Program = undefined,
    reader: Io.File.Reader = undefined,
    last_id: u32 = 0,
    /// The page that loupe opened.
    page: []const u8 = "",

    /// In place, as its program.
    fn init(self: *Client, bench: *Bench, arm: Arm) !void {
        self.* = .{ .bench = bench, .arm = arm, .arena_state = .init(bench.gpa) };
        errdefer self.arena_state.deinit();
        const buffer = try self.arena().alloc(u8, MAX_LINE);
        bench.server.clearRequests();
        try self.program.init(bench, arm, .{ .argv = arm.argv, .environ_map = bench.environ_map, .stdin = .pipe, .stdout = .pipe, .pgid = 0 });
        self.reader = self.program.child.stdout.?.readerStreaming(bench.io, buffer);
    }

    fn deinit(self: *Client) void {
        self.program.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Client) Allocator {
        return self.arena_state.allocator();
    }

    fn run(self: *Client, workload: Workload) !Trial {
        const io = self.bench.io;
        _ = try self.request("initialize", .{ .protocolVersion = "2025-03-26", .capabilities = struct {}{}, .clientInfo = .{ .name = "bench", .version = "1" } });
        try self.send(.{ .jsonrpc = "2.0", .method = "notifications/initialized" });
        // An agent also thinks before its first call. This is not timed.
        if (self.arm.is_warm) try io.sleep(.fromMilliseconds(IDLE_MS), .awake);
        const start: Io.Clock.Timestamp = .now(io, .awake);
        if (self.arm.kind == .loupe_script) {
            try self.runScript(workload);
        } else for (workload.steps) |step| {
            errdefer std.debug.print("at the step {f}\n", .{std.json.fmt(step, .{})});
            try self.runStep(step);
        }
        const ms = @as(f64, @floatFromInt(start.untilNow(io).raw.nanoseconds)) / std.time.ns_per_ms;
        const peak = try self.program.sampler.stop();
        switch (self.arm.kind) {
            .loupe, .loupe_script => _ = try self.exec("for s in session.list() { session.close({ session: s.session }) }"),
            .bloodwright => _ = try self.call("browser_close", struct {}{}),
            .loupe_test, .bloodwright_test => unreachable,
        }
        return .{ .ms = ms, .memory = peak };
    }

    fn runStep(self: *Client, step: Step) !void {
        if (step == .arrived) return self.expectArrived(step.arrived);
        const text = try if (self.arm.kind == .bloodwright) self.askBloodwright(step) else self.askLoupe(step);
        switch (step) {
            .see => |part| try self.expect(std.mem.find(u8, text, part) != null, part, text),
            .read => |own| {
                // A script gives JSON.
                const wanted = if (self.arm.kind == .bloodwright) own[1] else try std.json.Stringify.valueAlloc(self.arena(), own[1], .{});
                try self.expect(std.mem.eql(u8, text, wanted), wanted, text);
            },
            .open, .click, .fill, .type, .wait, .arrived => {},
        }
    }

    fn askBloodwright(self: *Client, step: Step) ![]const u8 {
        return switch (step) {
            .open => |path| self.call("browser_open", .{ .url = try self.address(path) }),
            .see => self.call("browser_snapshot", struct {}{}),
            .click => |css| self.call("browser_click", .{ .target = css }),
            .fill => |own| self.call("browser_fill", .{ .target = own[0], .value = own[1] }),
            .type => |own| self.call("browser_type", .{ .target = own[0], .text = own[1] }),
            .wait => |text| self.call("browser_wait", .{ .target = try std.mem.concat(self.arena(), u8, &.{ "text=", text }) }),
            .read => |own| self.call("browser_text", .{ .target = own[0] }),
            .arrived => unreachable,
        };
    }

    fn askLoupe(self: *Client, step: Step) ![]const u8 {
        var script: Io.Writer.Allocating = .init(self.arena());
        const is_first = self.page.len == 0;
        if (is_first) try script.writer.writeAll("let p = session.open().page\n") else try script.writer.print("let p = \"{s}\"\n", .{self.page});
        try self.writeStep(&script.writer, step);
        // The first step only opens a page, whose name the later ones need.
        if (is_first) try script.writer.writeAll("\nreturn p");
        const text = try self.exec(script.written());
        if (is_first) self.page = std.mem.trim(u8, text, "\"");
        return text;
    }

    fn writeStep(self: *Client, out: *Io.Writer, step: Step) !void {
        switch (step) {
            .open => |path| try out.print("page.goto({{ page: p, url: {f} }})", .{std.json.fmt(try self.address(path), .{})}),
            // All nodes, and of each what is needed to choose one and to act on it. With all
            // fields, those of a big page are more than a script may return.
            .see => try out.writeAll("page.snapshot({ page: p }).nodes.map(n => [n.ref, n.role, n.name, n.value])"),
            .click => |css| try out.print("page.act({{ page: p, actions: [{{ action: \"click\", css: {f} }}] }})", .{std.json.fmt(css, .{})}),
            .fill => |own| try out.print("page.act({{ page: p, actions: [{{ action: \"fill\", css: {f}, value: {f} }}] }})", .{ std.json.fmt(own[0], .{}), std.json.fmt(own[1], .{}) }),
            // loupe has no action for it, but takes many keys in one call.
            .type => |own| {
                try out.writeAll("page.act({ page: p, actions: [");
                for (own[1]) |key| try out.print("{{ action: \"press\", css: {f}, value: \"{c}\" }}, ", .{ std.json.fmt(own[0], .{}), key });
                try out.writeAll("] })");
            },
            .wait => |text| try out.print("page.wait({{ page: p, text: {f} }})", .{std.json.fmt(text, .{})}),
            .read => |own| try out.print("page.eval({{ page: p, expression: {f} }})", .{std.json.fmt(try std.fmt.allocPrint(self.arena(), "document.querySelector({f}).innerText", .{std.json.fmt(own[0], .{})}), .{})}),
            .arrived => {},
        }
    }

    /// All steps in one script, which gives back only whether it saw what it should. What
    /// the server got is checked after it.
    fn runScript(self: *Client, workload: Workload) !void {
        var script: Io.Writer.Allocating = .init(self.arena());
        const out = &script.writer;
        try out.writeAll("let p = session.open().page\nlet seen = []\n");
        for (workload.steps) |step| {
            switch (step) {
                .see => |text| {
                    try out.writeAll("push(seen, to_json(");
                    try self.writeStep(out, step);
                    try out.print(").contains({f}))", .{std.json.fmt(text, .{})});
                },
                .read => |own| {
                    try out.writeAll("push(seen, ");
                    try self.writeStep(out, step);
                    try out.print(" == {f})", .{std.json.fmt(own[1], .{})});
                },
                else => try self.writeStep(out, step),
            }
            try out.writeByte('\n');
        }
        try out.writeAll("return seen.all(is_right => is_right)");
        const text = try self.exec(script.written());
        try self.expect(std.mem.eql(u8, text, "true"), "true", text);
        for (workload.steps) |step| if (step == .arrived) try self.expectArrived(step.arrived);
    }

    fn address(self: *Client, path: []const u8) ![]const u8 {
        return std.mem.concat(self.arena(), u8, &.{ self.bench.site, path });
    }

    fn expect(self: *Client, is_right: bool, wanted: []const u8, text: []const u8) !void {
        if (is_right) return;
        std.debug.print("{s} should have said {s}, and said {s}\n", .{ self.arm.name, wanted, text[0..@min(text.len, 2000)] });
        return error.WrongAnswer;
    }

    /// Pages post after they have shown that all is done, so it may take a moment.
    fn expectArrived(self: *Client, target: []const u8) !void {
        const io = self.bench.io;
        const limit = milliseconds(io, ARRIVE_MS).toDeadline(io);
        while (self.bench.server.requestCount(target) == 0) {
            if (loupe.websocket.isOver(io, limit)) break;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        const count = self.bench.server.requestCount(target);
        if (count == 1) return;
        std.debug.print("the server got {d} posts to {s}\n", .{ count, target });
        return error.WrongRequests;
    }

    fn exec(self: *Client, script: []const u8) ![]const u8 {
        const text = try self.call("exec", .{ .script = script });
        // No step takes that long.
        try self.expect(!std.mem.startsWith(u8, text, "{\"snapshot\""), "a result", text);
        return text;
    }

    /// The text of what a tool gives.
    fn call(self: *Client, tool: []const u8, arguments: anytype) ![]const u8 {
        const result = try self.request("tools/call", .{ .name = tool, .arguments = arguments });
        const content = loupe.connection.member(result, "content") orelse return error.UnexpectedReply;
        if (content != .array or content.array.items.len == 0) return error.UnexpectedReply;
        const text = loupe.connection.string(loupe.connection.member(content.array.items[0], "text")) orelse return error.UnexpectedReply;
        if (loupe.connection.member(result, "isError")) |is_error| if (is_error == .bool and is_error.bool) {
            std.debug.print("{s}: {s}\n", .{ tool, text });
            return error.ToolFailed;
        };
        return text;
    }

    fn request(self: *Client, method: []const u8, params: anytype) !std.json.Value {
        self.last_id += 1;
        try self.send(.{ .jsonrpc = "2.0", .id = self.last_id, .method = method, .params = params });
        const line = try self.reader.interface.takeDelimiter('\n') orelse return error.ServerLeft;
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), line, .{ .allocate = .alloc_always });
        return loupe.connection.member(reply, "result") orelse {
            std.debug.print("{s}\n", .{line[0..@min(line.len, 2000)]});
            return error.RequestFailed;
        };
    }

    fn send(self: *Client, message: anytype) !void {
        const line = try std.json.Stringify.valueAlloc(self.arena(), message, .{});
        try self.program.child.stdin.?.writeStreamingAll(self.bench.io, try std.mem.concat(self.arena(), u8, &.{ line, "\n" }));
    }
};

const Report = struct {
    schemaVersion: u32 = SCHEMA_VERSION,
    metadata: struct {
        date: []const u8,
        browser: []const u8,
        browserSha256: []const u8,
        hasSandbox: bool,
        commit: ?[]const u8,
        /// How this program and the server that was built with it were compiled.
        mode: []const u8,
        node: ?[]const u8,
        os: []const u8,
        cpu: ?[]const u8,
        cores: ?usize,
        memoryMiB: ?u64,
        runs: u32,
        idleMs: i64 = IDLE_MS,
        method: []const u8 = method,
    },
    arms: []const struct { name: []const u8, about: []const u8, command: []const []const u8 },
    results: []const Result,

    const Result = struct {
        workload: []const u8,
        arm: []const u8,
        medianMs: f64,
        minMs: f64,
        maxMs: f64,
        /// Medians of the peaks. Null is not known.
        peakPssMiB: ?f64,
        peakRssMiB: ?f64,
        samples: []const struct { ms: f64, peakPssMiB: ?f64, peakRssMiB: ?f64, processes: usize },
    };

    const method = "Wall time from the first tool call to the last answer, with a fresh server and a fresh browser for each trial. " ++
        "Each arm runs once per round, and another one is first each time. Peak memory is of the server with all processes that it started, " ++
        "looked at every 50 ms: rss counts shared memory once for each process, pss splits it. Warm arms are left alone for 800 ms after `initialize`, " ++
        "which is not timed. In runner-40 it is the wall time of the whole program. Any wrong answer ends the benchmark.";
};

/// The mean of the two in the middle if there is not only one.
fn median(arena: Allocator, values: []const f64) Allocator.Error!f64 {
    const sorted = try arena.dupe(f64, values);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const middle = sorted.len / 2;
    return if (sorted.len % 2 == 1) sorted[middle] else (sorted[middle - 1] + sorted[middle]) / 2;
}

/// Null when one is not known.
fn medianOf(arena: Allocator, trials: []const Trial, comptime name: []const u8) Allocator.Error!?f64 {
    const values = try arena.alloc(f64, trials.len);
    for (values, trials) |*value, trial| value.* = mebibytes(@field(trial.memory, name)) orelse return null;
    return try median(arena, values);
}

fn mebibytes(bytes: ?u64) ?f64 {
    return @as(f64, @floatFromInt(bytes orelse return null)) / (1 << 20);
}

fn summarize(arena: Allocator, workload: []const u8, arm: []const u8, trials: []const Trial) Allocator.Error!Report.Result {
    const samples = try arena.alloc(std.meta.Elem(@FieldType(Report.Result, "samples")), trials.len);
    const times = try arena.alloc(f64, trials.len);
    for (samples, times, trials) |*sample, *time, trial| {
        time.* = trial.ms;
        sample.* = .{ .ms = trial.ms, .peakPssMiB = mebibytes(trial.memory.pss), .peakRssMiB = mebibytes(trial.memory.rss), .processes = trial.memory.processes };
    }
    return .{
        .workload = workload,
        .arm = arm,
        .medianMs = try median(arena, times),
        .minMs = std.mem.min(f64, times),
        .maxMs = std.mem.max(f64, times),
        .peakPssMiB = try medianOf(arena, trials, "pss"),
        .peakRssMiB = try medianOf(arena, trials, "rss"),
        .samples = samples,
    };
}

fn writeRow(out: *Io.Writer, result: Report.Result) !void {
    var buffers: [2][32]u8 = undefined;
    var texts: [2][]const u8 = undefined;
    for (&texts, &buffers, [_]?f64{ result.peakPssMiB, result.peakRssMiB }) |*text, *buffer, value| {
        text.* = if (value) |own| try std.mem.print(buffer, "{d:.0} MiB", .{own}) else "n/a";
    }
    try out.print("{s: <15} {s: <17} {d: >8.0} ms {d: >8.0} {d: >8.0} {s: >9} {s: >9}\n", .{ result.workload, result.arm, result.medianMs, result.minMs, result.maxMs, texts[0], texts[1] });
    try out.flush();
}

/// The time as in `2026-01-31T12:00:00Z`.
fn writeDate(arena: Allocator, seconds: u64) ![]const u8 {
    const all: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year = all.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = all.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ year.year, month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute() });
}

/// The first line that a program writes.
fn firstLine(arena: Allocator, io: Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024), .timeout = milliseconds(io, 30_000) });
    const text = std.mem.trim(u8, result.stdout, " \r\n");
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

fn hashOf(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buffer = try arena.alloc(u8, 1 << 20);
    var reader = file.readerStreaming(io, &.{});
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    while (true) {
        const count = try reader.interface.readSliceShort(buffer);
        hash.update(buffer[0..count]);
        if (count < buffer.len) break;
    }
    return std.fmt.allocPrint(arena, "{x}", .{&hash.finalResult()});
}

fn cpuName(arena: Allocator, io: Io) !?[]const u8 {
    if (builtin.os.tag == .macos) return try firstLine(arena, io, &.{ "/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string" });
    if (builtin.os.tag != .linux) return null;
    var buffer: [4096]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/cpuinfo", &buffer) catch return null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, name, " \t"), "model name")) return try arena.dupe(u8, std.mem.trim(u8, value, " \t"));
    }
    return null;
}

/// Starts the browser without its sandbox. Not all servers have an option for that, and
/// this way each of them gets the same.
fn makeWrapper(arena: Allocator, io: Io, dir: []const u8, browser: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, browser, '\'') != null) return error.QuoteInPath;
    const path = try std.fs.path.join(arena, &.{ dir, "browser" });
    const script = try std.fmt.allocPrint(arena, "#!/bin/sh\nexec '{s}' --no-sandbox \"$@\"\n", .{browser});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script, .flags = .{ .permissions = .executable_file } });
    return path;
}

const WORKERS = "4";

/// The programs that run the specs. None without `loupe`.
fn listRunners(arena: Allocator, command: *const Command, browser: []const u8) Allocator.Error![]const Arm {
    var arms: std.ArrayList(Arm) = .empty;
    const own = command.loupe orelse return &.{};
    var specs: [pages.suites][]const u8 = undefined;
    for (&specs, 1..) |*spec, suite| spec.* = try std.fmt.allocPrint(arena, "suite-{d}.json", .{suite});
    for ([_]bool{ false, true }) |is_shared| {
        const shared: []const []const u8 = if (is_shared) &.{"--share-browser"} else &.{};
        try arms.append(arena, .{
            .name = if (is_shared) "loupe-test-share" else "loupe-test",
            .about = if (is_shared) "the same with --share-browser" else "`loupe test` with 4 workers",
            .kind = .loupe_test,
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{ own, "test", "--workers", WORKERS, "--chrome", browser }, shared, &specs }),
        });
    }
    const cli = command.bloodwright orelse return arms.items;
    for ([_]bool{ false, true }) |is_shared| {
        const shared: []const []const u8 = if (is_shared) &.{"--share-browser"} else &.{};
        try arms.append(arena, .{
            .name = if (is_shared) "bloodwright-share" else "bloodwright-test",
            .about = if (is_shared) "the same with --share-browser" else "`bloodwright test` with 4 workers, and the same steps as Playwright specs",
            .kind = .bloodwright_test,
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{ command.node.?, cli, "test", "--workers", WORKERS, "--executable-path", browser }, shared, &.{"."} }),
        });
    }
    return arms.items;
}

fn listArms(arena: Allocator, command: *const Command, browser: []const u8) Allocator.Error![]const Arm {
    var arms: std.ArrayList(Arm) = .empty;
    const own = try arena.dupe([]const u8, &.{ command.loupe_mcp, "--chrome", browser });
    const warm = try arena.dupe([]const u8, &.{ command.loupe_mcp, "--chrome", browser, "--warm" });
    try arms.append(arena, .{ .name = "loupe", .about = "loupe-mcp, one `exec` for each step; its snapshots end after 2000 nodes, and only ref, role, name and value of each are sent", .kind = .loupe, .argv = own });
    try arms.append(arena, .{ .name = "loupe-warm", .about = "the same with --warm, after 800 ms alone", .kind = .loupe, .argv = warm, .is_warm = true });
    try arms.append(arena, .{ .name = "loupe-script", .about = "loupe-mcp, all steps in one `exec`: fewer calls than the other arms, and snapshots stay in the server", .kind = .loupe_script, .argv = own });
    if (command.baseline) |path| try arms.append(arena, .{ .name = "loupe-baseline", .about = "an older loupe-mcp, one `exec` for each step", .kind = .loupe, .argv = try arena.dupe([]const u8, &.{ path, "--chrome", browser }) });
    if (command.bloodwright) |cli| {
        const rival = try arena.dupe([]const u8, &.{ command.node.?, cli, "mcp", "--engine", "chromium" });
        const rival_warm = try arena.dupe([]const u8, &.{ command.node.?, cli, "mcp", "--engine", "chromium", "--warm" });
        try arms.append(arena, .{ .name = "bloodwright", .about = "Bloodwright with its direct driver, one tool call for each step", .kind = .bloodwright, .argv = rival });
        try arms.append(arena, .{ .name = "bloodwright-warm", .about = "the same with --warm, after 800 ms alone", .kind = .bloodwright, .argv = rival_warm, .is_warm = true });
    }
    return arms.items;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) {
        std.debug.print("this benchmark needs Linux or macOS\n", .{});
        return 2;
    }
    const args = try init.minimal.args.toSlice(arena);
    var problem: []const u8 = "";
    const own_args = try arena.alloc([]const u8, args.len - 1);
    for (own_args, args[1..]) |*own, arg| own.* = arg;
    const command = try Command.parse(arena, own_args, &problem) orelse {
        std.debug.print("{s}\n\n{s}", .{ problem, usage });
        return 2;
    };

    const browser = try Io.Dir.cwd().realPathFileAlloc(io, command.browser, arena);
    const temporary = for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
        if (init.environ_map.get(name)) |path| if (path.len > 0) break path;
    } else "/tmp";
    var token: [8]u8 = undefined;
    io.random(&token);
    const dir = try std.fmt.allocPrint(arena, "{s}/loupe-bench-{x}", .{ temporary, &token });
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const started = if (command.has_no_sandbox) try makeWrapper(arena, io, dir, browser) else browser;
    const arms = try listArms(arena, &command, started);
    const runners = try listRunners(arena, &command, started);

    var environ = try init.environ_map.clone(init.gpa);
    defer environ.deinit();
    // As the benchmark of Bloodwright itself does it.
    try environ.put("BLOODWRIGHT_BROWSER_PATH", started);
    try environ.put("BLOODWRIGHT_DRIVER", "direct");

    const names = std.posix.uname();
    const now: Io.Clock.Timestamp = .now(io, .real);
    var report: Report = .{
        .metadata = .{
            .date = try writeDate(arena, @intCast(now.raw.toSeconds())),
            .browser = try firstLine(arena, io, &.{ browser, "--version" }),
            .browserSha256 = try hashOf(arena, io, browser),
            .hasSandbox = !command.has_no_sandbox,
            .commit = command.commit,
            .mode = @tagName(builtin.mode),
            .node = if (command.node) |path| try firstLine(arena, io, &.{ path, "--version" }) else null,
            .os = try std.fmt.allocPrint(arena, "{s} {s} {t}", .{ std.mem.sliceTo(&names.sysname, 0), std.mem.sliceTo(&names.release, 0), builtin.cpu.arch }),
            .cpu = try cpuName(arena, io),
            .cores = std.Thread.getCpuCount() catch null,
            .memoryMiB = if (std.process.totalSystemMemory()) |bytes| bytes >> 20 else |_| null,
            .runs = command.runs,
        },
        .arms = &.{},
        .results = &.{},
    };
    const all_arms = try std.mem.concat(arena, Arm, &.{ arms, runners });
    const listed = try arena.alloc(std.meta.Elem(@FieldType(Report, "arms")), all_arms.len);
    for (listed, all_arms) |*own, arm| own.* = .{ .name = arm.name, .about = arm.about, .command = arm.argv };
    report.arms = listed;
    const about = &report.metadata;
    try out.print("{s}\nbrowser: {s}, sha256 {s}{s}\nhost: {s}, {s}, {?d} cores, {?d} MiB\n{s} build, commit {s}, {d} runs\n", .{
        about.date,                      about.browser, about.browserSha256, if (about.hasSandbox) "" else ", without its sandbox for all arms", about.os, about.cpu orelse "unknown CPU", about.cores, about.memoryMiB, about.mode,
        about.commit orelse "not given", about.runs,
    });
    if (about.node) |version| try out.print("node: {s}\n", .{version});
    for (all_arms) |arm| try out.print("{s: <17} {s}\n", .{ arm.name, arm.about });
    if (command.bloodwright == null) try out.writeAll("Bloodwright is not compared, because there is no --bloodwright.\n");
    if (command.loupe == null) try out.writeAll("runner-40 is skipped, because there is no --loupe.\n");
    if (builtin.os.tag == .macos) try out.writeAll("This system does not tell pss.\n");
    try out.print("\n{s: <15} {s: <17} {s: >11} {s: >8} {s: >8} {s: >9} {s: >9}\n", .{ "workload", "arm", "median", "min", "max", "pss", "rss" });
    try out.flush();

    const server = try loupe.Server.start(init.gpa, io, .{ .files = &pages.files, .echo_path = pages.post_path });
    defer server.deinit();
    var bench: Bench = .{ .gpa = init.gpa, .arena = arena, .io = io, .environ_map = &environ, .server = server, .site = try server.url(arena, ""), .specs = dir };
    if (command.loupe != null) try bench.writeSpecs();
    var results: std.ArrayList(Report.Result) = .empty;
    for (command.workloads) |workload| {
        const own_arms = if (workload.is_runner) runners else arms;
        const trials = bench.measure(workload, own_arms, command.runs) catch |err| {
            std.debug.print("{t}: there is no result\n", .{err});
            return 1;
        };
        for (own_arms, trials) |arm, own| {
            const result = try summarize(arena, workload.name, arm.name, own);
            try results.append(arena, result);
            try writeRow(out, result);
        }
    }
    report.results = results.items;
    if (command.json_path) |path| {
        const text = try std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
        try out.print("\nwritten to {s}\n", .{path});
        try out.flush();
    }
    return 0;
}

const testing = std.testing;

test "the median is in the middle" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(2, try median(arena_state.allocator(), &.{ 9, 1, 2 }));
    try testing.expectEqual(3, try median(arena_state.allocator(), &.{ 9, 1, 2, 4 }));
    try testing.expectEqual(7, try median(arena_state.allocator(), &.{7}));
}

test "a sample whose memory is not known leaves no median of it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const trials = [_]Trial{
        .{ .ms = 30, .memory = .{ .processes = 2, .rss = 4 << 20, .pss = null } },
        .{ .ms = 10, .memory = .{ .processes = 3, .rss = 2 << 20, .pss = 1 << 20 } },
    };
    const result = try summarize(arena_state.allocator(), "w", "a", &trials);
    try testing.expectEqual(20, result.medianMs);
    try testing.expectEqual(10, result.minMs);
    try testing.expectEqual(30, result.maxMs);
    try testing.expectEqual(3, result.peakRssMiB.?);
    try testing.expectEqual(null, result.peakPssMiB);
    // As they were taken.
    try testing.expectEqual(30, result.samples[0].ms);
}

test "a command says what is wrong with it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const command = (try Command.parse(arena, &.{ "--loupe-mcp", "a", "--browser", "b", "--runs", "3", "--no-sandbox", "--workload", "store", "--bloodwright", "c", "--node", "d" }, &problem)).?;
    try testing.expectEqual(3, command.runs);
    try testing.expectEqualStrings("store", command.workloads[0].name);
    const arms = try listArms(arena, &command, "b");
    try testing.expectEqual(5, arms.len);
    for ([_][]const []const u8{ &.{}, &.{"--runs"}, &.{ "--runs", "0" }, &.{"--what"}, &.{ "--workload", "none" }, &.{ "--browser", "b" }, &.{ "--browser", "b", "--loupe-mcp", "a", "--node", "d" } }, [_][]const u8{ "are needed", "--runs", "--runs 0", "--what", "--workload none", "are needed", "go together" }) |args, part| {
        try testing.expectEqual(null, try Command.parse(arena, args, &problem));
        try testing.expect(std.mem.find(u8, problem, part) != null);
    }
}

test "a date is written as others read it" {
    const text = try writeDate(testing.allocator, 1_709_210_096);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("2024-02-29T12:34:56Z", text);
}

test {
    _ = memory;
    _ = pages;
}
