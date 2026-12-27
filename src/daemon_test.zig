//! Needs a real Chromium, see `zig build test-browser`.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const testing = std.testing;
const member = loupe.connection.member;
const string = loupe.connection.string;
const milliseconds = loupe.websocket.milliseconds;

const files = [_]loupe.MemoryFile{
    .{ .path = "index.html", .body = "<!doctype html><title>home</title><h1 id=top>Hello</h1><button onclick=\"document.title = 'clicked'\">Go</button><script>setTimeout(() => { late.hidden = false }, 200)</script><p id=late hidden>late</p>" },
    .{ .path = "broken.html", .body = "<!doctype html><script>console.error('bad')</script>" },
    .{ .path = "ticking.html", .body = "<!doctype html><script>setTimeout(() => { alert('Go on?'); fetch('/asked'); }, 300)</script>" },
};

const LIMIT_MS: u32 = 60_000;

/// One direction between the client and the daemon.
const Channel = struct {
    interface: Io.Reader,
    writer: Io.Writer,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    bytes: std.ArrayList(u8) = .empty,
    is_closed: bool = false,
    buffer: [4096]u8 = undefined,

    fn init(self: *Channel) void {
        self.* = .{
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = &self.buffer, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
        };
    }

    fn deinit(self: *Channel) void {
        self.bytes.deinit(testing.allocator);
    }

    fn close(self: *Channel) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.is_closed = true;
        self.changed.broadcast(testing.io);
    }

    fn write(self: *Channel, bytes: []const u8) !void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        try self.bytes.appendSlice(testing.allocator, bytes);
        self.changed.broadcast(testing.io);
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Channel = @alignCast(@fieldParentPtr("writer", writer));
        var count: usize = 0;
        for (data, 1..) |part, index| for (0..if (index == data.len) splat else 1) |_| {
            self.write(part) catch return error.WriteFailed;
            count += part.len;
        };
        return count;
    }

    fn stream(reader: *Io.Reader, out: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Channel = @alignCast(@fieldParentPtr("interface", reader));
        self.mutex.lock(testing.io) catch return error.ReadFailed;
        defer self.mutex.unlock(testing.io);
        while (self.bytes.items.len == 0) {
            if (self.is_closed) return error.EndOfStream;
            self.changed.wait(testing.io, &self.mutex) catch return error.ReadFailed;
        }
        const count = try out.write(limit.sliceConst(self.bytes.items));
        self.bytes.replaceRangeAssumeCapacity(0, count, &.{});
        return count;
    }

    /// The next whole line.
    fn takeLine(self: *Channel, arena: Allocator) ![]const u8 {
        const timeout = milliseconds(testing.io, LIMIT_MS);
        try self.mutex.lock(testing.io);
        defer self.mutex.unlock(testing.io);
        while (true) {
            if (std.mem.findScalar(u8, self.bytes.items, '\n')) |end| {
                const line = try arena.dupe(u8, self.bytes.items[0..end]);
                self.bytes.replaceRangeAssumeCapacity(0, end + 1, &.{});
                return line;
            }
            if (self.is_closed) return error.EndOfStream;
            try self.changed.waitTimeout(testing.io, &self.mutex, timeout);
        }
    }
};

/// A daemon in this process, and the client that talks to it.
const Session = struct {
    arena_state: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    server: *loupe.Server,
    to: Channel,
    from: Channel,
    task: Io.Future(void),
    last_id: u32 = 0,
    /// The profile is made in here, and should be gone in the end.
    profiles: testing.TmpDir,

    fn init(self: *Session) !void {
        self.arena_state = .init(testing.allocator);
        self.environ = try testing.environ.createMap(testing.allocator);
        self.server = try loupe.serveFiles(testing.allocator, testing.io, &files, &.{});
        self.last_id = 0;
        self.profiles = testing.tmpDir(.{ .iterate = true });
        self.to.init();
        self.from.init();
        self.task = try testing.io.concurrent(run, .{self});
        _ = try self.ask("initialize", .{ .protocolVersion = 1 });
    }

    fn run(self: *Session) void {
        loupe.daemon.serve(testing.allocator, testing.io, &self.environ, &self.to.interface, &self.from.writer, .{}) catch |err| std.debug.print("daemon: {t}\n", .{err});
        self.from.close();
    }

    /// Ends the input, waits for the daemon and looks for what it left behind.
    fn finish(self: *Session) !void {
        self.to.close();
        self.task.await(testing.io);
        var entries = self.profiles.dir.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
    }

    fn deinit(self: *Session) void {
        self.to.close();
        self.task.await(testing.io);
        self.to.deinit();
        self.from.deinit();
        self.profiles.cleanup();
        self.server.deinit();
        self.environ.deinit();
        self.arena_state.deinit();
    }

    fn url(self: *Session, path: []const u8) ![]const u8 {
        return self.server.url(self.arena_state.allocator(), path);
    }

    fn send(self: *Session, method: []const u8, params: anytype) !u32 {
        self.last_id += 1;
        const line = try std.json.Stringify.valueAlloc(self.arena_state.allocator(), .{ .jsonrpc = "2.0", .id = self.last_id, .method = method, .params = params }, .{});
        try self.to.write(line);
        try self.to.write("\n");
        return self.last_id;
    }

    fn receive(self: *Session) !Value {
        const arena = self.arena_state.allocator();
        return std.json.parseFromSliceLeaky(Value, arena, try self.from.takeLine(arena), .{});
    }

    fn receiveResult(self: *Session, id: u32) !Value {
        const reply = try self.receive();
        errdefer std.debug.print("{s}\n", .{std.json.Stringify.valueAlloc(self.arena_state.allocator(), reply, .{}) catch "?"});
        try testing.expectEqual(id, @as(u32, @intCast(member(reply, "id").?.integer)));
        return member(reply, "result") orelse error.TestUnexpectedError;
    }

    fn ask(self: *Session, method: []const u8, params: anytype) !Value {
        return self.receiveResult(try self.send(method, params));
    }

    fn expectKind(self: *Session, kind: []const u8, method: []const u8, params: anytype) !Value {
        const id = try self.send(method, params);
        const reply = try self.receive();
        errdefer std.debug.print("{s}\n", .{std.json.Stringify.valueAlloc(self.arena_state.allocator(), reply, .{}) catch "?"});
        try testing.expectEqual(id, @as(u32, @intCast(member(reply, "id").?.integer)));
        const data = member(member(reply, "error"), "data") orelse return error.TestExpectedError;
        try testing.expectEqualStrings(kind, string(member(data, "kind")).?);
        return data;
    }

    /// Launches a browser and opens `p1` in `c1` of `b1`.
    fn open(self: *Session) !void {
        const parent = try self.profiles.dir.realPathFileAlloc(testing.io, ".", self.arena_state.allocator());
        const launched = try self.ask("browser.launch", .{ .hasNoSandbox = true, .profileParent = parent });
        try testing.expectEqualStrings("b1", string(member(launched, "browser")).?);
        try testing.expectEqualStrings("c1", string(member(try self.ask("browser.newContext", .{ .browser = "b1" }), "context")).?);
        try testing.expectEqualStrings("p1", string(member(try self.ask("context.newPage", .{ .context = "c1" }), "page")).?);
    }
};

test "a client opens, reads and closes a page" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open();

    _ = try session.ask("page.goto", .{ .page = "p1", .url = try session.url("/") });
    try testing.expectEqualStrings("home", string(member(try session.ask("page.title", .{ .page = "p1" }), "title")).?);
    try testing.expectEqualStrings(try session.url("/"), string(member(try session.ask("page.url", .{ .page = "p1" }), "url")).?);
    const content = string(member(try session.ask("page.content", .{ .page = "p1" }), "content")).?;
    try testing.expect(std.mem.startsWith(u8, content, "<!DOCTYPE html><html><head><title>home</title>"));

    const sum = try session.ask("page.evaluate", .{ .page = "p1", .function = "async (a) => [a.x + 1, Object.keys(a), a.none]", .arg = .{ .x = 41, .__proto__ = "own" } });
    try testing.expectEqualStrings("[42,[\"x\",\"__proto__\"],null]", try std.json.Stringify.valueAlloc(session.arena_state.allocator(), member(sum, "value").?, .{}));
    const thrown = try session.expectKind("ScriptFailed", "page.evaluate", .{ .page = "p1", .expression = "(() => { throw new Error('oops') })()" });
    try testing.expect(std.mem.startsWith(u8, string(member(thrown, "detail")).?, "Error: oops"));

    _ = try session.ask("page.waitForFunction", .{ .page = "p1", .expression = "!late.hidden" });
    // What went wrong before is not said about this one.
    const late = try session.expectKind("Timeout", "page.waitForFunction", .{ .page = "p1", .expression = "false", .timeoutMs = 100 });
    try testing.expectEqualStrings("", string(member(late, "detail")).?);
    _ = try session.ask("page.title", .{ .page = "p1" });

    _ = try session.ask("page.setViewport", .{ .page = "p1", .width = 320, .height = 200 });
    const shot = string(member(try session.ask("page.screenshot", .{ .page = "p1" }), "data")).?;
    var head: [24]u8 = undefined;
    try std.base64.standard.Decoder.decode(&head, shot[0..32]);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\n", head[0..8]);
    try testing.expectEqual(320, std.mem.readInt(u32, head[16..20], .big));

    _ = try session.ask("page.goto", .{ .page = "p1", .url = try session.url("/broken.html") });
    const errors = member(try session.ask("page.errors", .{ .page = "p1", .clear = true }), "errors").?.array.items;
    try testing.expectEqual(1, errors.len);
    try testing.expectEqualStrings("bad", string(member(errors[0], "text")).?);
    try testing.expectEqual(0, member(try session.ask("page.errors", .{ .page = "p1" }), "errors").?.array.items.len);

    const version = try session.ask("cdp.send", .{ .browser = "b1", .method = "Browser.getVersion" });
    try testing.expect(string(member(member(version, "result"), "product")) != null);
    _ = try session.expectKind("BrowserRefused", "cdp.send", .{ .page = "p1", .method = "Page.fly" });

    _ = try session.ask("context.close", .{ .context = "c1" });
    _ = try session.expectKind("UnknownHandle", "page.title", .{ .page = "p1" });
    _ = try session.ask("browser.close", .{ .browser = "b1" });
    _ = try session.expectKind("UnknownHandle", "browser.newContext", .{ .browser = "b1" });
    try session.finish();
}

test "requests are answered in order, idle pages go on, and nothing is left at the end of the input" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open();
    _ = try session.ask("page.goto", .{ .page = "p1", .url = try session.url("/ticking.html") });
    // The dialog stands in the way until the daemon has looked after the page.
    for (0..100) |_| {
        if (session.server.requestCount("/asked") > 0) break;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.TestDialogStillOpen;

    const slow = try session.send("page.waitForFunction", .{ .page = "p1", .expression = "new Promise((done) => setTimeout(() => done(true), 300))" });
    const quick = try session.send("page.title", .{ .page = "p1" });
    _ = try session.receiveResult(slow);
    _ = try session.receiveResult(quick);
    // The browser and its page are still open, and this wait has only begun.
    _ = try session.send("page.waitForFunction", .{ .page = "p1", .expression = "false", .timeoutMs = 1_000 });
    try session.finish();
}

test "a browser that is not started says why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const arena = session.arena_state.allocator();
    try session.profiles.dir.createDir(testing.io, "bin", .default_dir);
    try session.profiles.dir.writeFile(testing.io, .{ .sub_path = "bin/broken", .data = "#!/bin/sh\necho no display here >&2\n", .flags = .{ .permissions = .executable_file } });
    const path = try session.profiles.dir.realPathFileAlloc(testing.io, "bin/broken", arena);
    const failure = try session.expectKind("BrowserExited", "browser.launch", .{ .executable = path });
    try testing.expect(std.mem.find(u8, string(member(failure, "detail")).?, "no display here") != null);
}

test "the probe finds what Chromium has" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open();
    const report = try session.ask("probe.run", .{ .browser = "b1" });
    try testing.expectEqual(false, member(report, "connectionLost").?.bool);
    try testing.expectEqual(0, member(member(report, "counts"), "not_run").?.integer);
    for (member(report, "results").?.array.items) |result| {
        const method = string(member(result, "method")).?;
        errdefer std.debug.print("{s}: {s}\n", .{ method, string(member(result, "detail")).? });
        for ([_][]const u8{ "Page.navigate", "Runtime.evaluate", "Fetch.enable", "Page.captureScreenshot", "Target.closeTarget" }) |own| {
            if (std.mem.eql(u8, own, method)) try testing.expectEqualStrings("supported", string(member(result, "status")).?);
        }
    }
    // It leaves the pages of others alone.
    _ = try session.ask("page.title", .{ .page = "p1" });
}

test "a benchmark of one browser under two names" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(gpa);
    defer environ.deinit();
    const executable = try loupe.findExecutable(arena, io, &environ);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.joinZ(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "report.json" });
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var log: Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    const status = try loupe.bench.main(gpa, io, &environ, &.{
        "--browser",    try std.fmt.allocPrintSentinel(arena, "one={s}", .{executable}, 0),
        "--browser",    try std.fmt.allocPrintSentinel(arena, "two={s}", .{executable}, 0),
        "--samples",    "2",
        "--warmups",    "0",
        "--no-sandbox", "--json",
        path,
    }, &out.writer, &log.writer);
    errdefer std.debug.print("{s}\n{s}\n", .{ log.written(), out.written() });
    try testing.expectEqual(0, status);

    const text = try tmp.dir.readFileAlloc(io, "report.json", arena, .limited(1024 * 1024));
    const report = try std.json.parseFromSliceLeaky(loupe.bench.Report, arena, text, .{});
    try testing.expectEqual(loupe.bench.SCHEMA_VERSION, report.schemaVersion);
    try testing.expectEqual(2, report.browsers.len);
    for (report.browsers) |browser| try testing.expect(browser.product != null);
    try testing.expectEqual(6, report.scenarios.len);
    var passed: usize = 0;
    for (report.scenarios) |scenario| for (scenario.results) |result| {
        errdefer std.debug.print("{s} {s}: {s}\n", .{ scenario.name, result.browser, result.detail });
        // TODO after the actions lane: `form` has to pass as well.
        if (std.mem.eql(u8, scenario.name, "form") and result.verdict == .unsupported) continue;
        passed += 1;
        try testing.expectEqual(.ok, result.verdict);
        try testing.expectEqual(2, result.timesMs.?.len);
        try testing.expect(result.minMs.? > 0 and result.minMs.? <= result.p50Ms.? and result.p50Ms.? <= result.p95Ms.?);
        try testing.expect(!result.isP95Reliable);
        if (builtin.os.tag == .linux) try testing.expect(result.peakPssBytes.? > 0 and result.peakPssBytes.? <= result.peakRssBytes.?);
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) try testing.expect(result.cpuMsPerSample.? > 0);
    };
    try testing.expectEqual(passed / 2, report.comparisons.len);
}
