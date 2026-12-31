//! Needs a real Chromium, see `zig build test-browser`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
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
    .{ .path = "asking.html", .body = "<!doctype html><title>asking</title><script>localStorage.go = 1</script><script src=/api/script.js></script>" },
    .{ .path = "plain.txt", .body = "from the server" },
    .{ .path = "app.html", .body = app_page },
};

const app_page =
    \\<!doctype html><title>app</title>
    \\<label>Name <input id=name></label> <label>Locked <input readonly></label>
    \\<label><input type=checkbox id=urgent> Urgent</label>
    \\<select><option value=red>Red</option><option value=blue>Blue</option></select>
    \\<button id=save>Save</button> <button>Save all</button> <button disabled>Off</button>
    \\<button onclick="setTimeout(() => { late.hidden = false }, 200)">Later</button>
    \\<ul><li>one</li><li>two</li></ul><p data-testid=out id=out></p><p id=late hidden>late</p><a href=index.html>Home</a>
    \\<script>
    \\save.onclick = () => { out.textContent = [document.getElementById("name").value, urgent.checked, document.querySelector("select").value].join(" "); };
    \\</script>
;

const LIMIT_MS: u32 = 60_000;
/// Longest time for the daemon to end.
const END_MS: u32 = 20_000;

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
    is_over: Io.Event = .unset,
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
        self.is_over = .unset;
        self.task = try testing.io.concurrent(run, .{self});
        _ = try self.ask("initialize", .{ .protocolVersion = 1 });
    }

    fn run(self: *Session) void {
        loupe.daemon.serve(testing.allocator, testing.io, &self.environ, &self.to.interface, &self.from.writer, .{}) catch |err| std.debug.print("daemon: {t}\n", .{err});
        self.from.close();
        self.is_over.set(testing.io);
    }

    /// Ends the input, waits for the daemon and looks for what it left behind. The
    /// test runner would wait for a browser that is left, so that this has to be the
    /// end of it.
    fn finish(self: *Session) !void {
        self.to.close();
        self.is_over.waitTimeout(testing.io, milliseconds(testing.io, END_MS)) catch |err| std.debug.panic("the daemon goes on: {t}", .{err});
        var entries = self.profiles.dir.iterate();
        if (try entries.next(testing.io)) |entry| std.debug.panic("a browser is left behind, with the profile {s}", .{entry.name});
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

    /// The next message is a request of this page, and its name is returned.
    fn receiveRequest(self: *Session, page: []const u8, path: []const u8) ![]const u8 {
        const message = try self.receive();
        errdefer std.debug.print("{s}\n", .{std.json.Stringify.valueAlloc(self.arena_state.allocator(), message, .{}) catch "?"});
        try testing.expectEqualStrings("route.request", string(member(message, "method")) orelse "");
        const params = member(message, "params");
        try testing.expectEqualStrings(page, string(member(params, "page")).?);
        try testing.expectEqualStrings(try self.url(path), string(member(params, "url")).?);
        return string(member(params, "request")).?;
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
    fn open(self: *Session, transport: []const u8) !void {
        const parent = try self.profiles.dir.realPathFileAlloc(testing.io, ".", self.arena_state.allocator());
        const launched = try self.ask("browser.launch", .{ .hasNoSandbox = true, .profileParent = parent, .transport = transport });
        try testing.expectEqualStrings("b1", string(member(launched, "browser")).?);
        try testing.expectEqualStrings("c1", string(member(try self.ask("browser.newContext", .{ .browser = "b1" }), "context")).?);
        try testing.expectEqualStrings("p1", string(member(try self.ask("context.newPage", .{ .context = "c1" }), "page")).?);
    }
};

test "a client opens, reads and closes a page" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("websocket");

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
    try session.open("pipe");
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

test "locators find, act and say what is wrong" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("websocket");
    const arena = session.arena_state.allocator();
    _ = try session.ask("page.goto", .{ .page = "p1", .url = try session.url("/app.html") });
    const name = .{ .label = "Name" };
    const save = .{ .role = "button", .name = "Save", .exact = true };
    const color = .{ .css = "select" };
    const item = .{ .css = "li" };

    _ = try session.ask("locator.fill", .{ .page = "p1", .locator = name, .value = "Ada" });
    _ = try session.ask("locator.press", .{ .page = "p1", .locator = name, .key = "!" });
    _ = try session.ask("expect.value", .{ .page = "p1", .locator = name, .expected = "Ada!" });
    try testing.expectEqualStrings("Ada!", string(member(try session.ask("locator.inputValue", .{ .page = "p1", .locator = name }), "value")).?);
    _ = try session.ask("locator.check", .{ .page = "p1", .locator = .{ .label = "Urgent" } });
    _ = try session.ask("locator.click", .{ .page = "p1", .locator = save });
    _ = try session.ask("expect.text", .{ .page = "p1", .locator = .{ .testId = "out" }, .expected = .{ .exact = "Ada! true red" } });
    _ = try session.ask("locator.uncheck", .{ .page = "p1", .locator = .{ .label = "Urgent" } });
    _ = try session.ask("locator.selectOption", .{ .page = "p1", .locator = color, .values = .{"Blue"} });
    _ = try session.ask("locator.click", .{ .page = "p1", .locator = save });
    _ = try session.ask("expect.text", .{ .page = "p1", .locator = .{ .testId = "out" }, .expected = .{ .contains = "false blue" } });

    // Both of them get a frame, and nothing is asked of anyone before.
    const shot = string(member(try session.ask("page.failureScreenshot", .{ .page = "p1", .locator = item, .reason = "two of them", .timeoutMs = 30_000 }), "data")).?;
    const bytes = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(shot));
    try std.base64.standard.Decoder.decode(bytes, shot);
    const picture = (try loupe.png.Picture.read(arena, bytes)).?;
    var count: usize = 0;
    for (0..picture.width) |x| for (0..picture.height) |y| {
        if (std.mem.eql(u8, &picture.at(x, y), &.{ 0xd0, 0, 0x3c })) count += 1;
    };
    try testing.expect(count > 1000);
    _ = try session.expectKind("InvalidParams", "page.failureScreenshot", .{ .page = "p1" });

    try testing.expectEqual(2, member(try session.ask("locator.count", .{ .page = "p1", .locator = item }), "count").?.integer);
    for ([_]Pick{ .{ .first = true }, .{ .last = true }, .{ .nth = 1 } }, [_][]const u8{ "one", "two", "two" }) |pick, text| {
        const found = try session.ask("locator.textContent", .{ .page = "p1", .locator = .{ .css = "li", .first = pick.first, .last = pick.last, .nth = pick.nth } });
        try testing.expectEqualStrings(text, string(member(found, "text")).?);
    }
    _ = try session.ask("locator.click", .{ .page = "p1", .locator = .{ .text = "Later" } });
    _ = try session.ask("locator.waitFor", .{ .page = "p1", .locator = .{ .css = "#late" } });
    try testing.expect(member(try session.ask("locator.isVisible", .{ .page = "p1", .locator = .{ .css = "#late" } }), "visible").?.bool);
    _ = try session.ask("page.waitForSelector", .{ .page = "p1", .selector = "li", .state = "attached" });
    _ = try session.ask("expect.visible", .{ .page = "p1", .locator = .{ .css = "#late" } });
    _ = try session.ask("expect.hidden", .{ .page = "p1", .locator = .{ .css = "#none" } });

    inline for (.{
        .{ "AmbiguousLocator", "locator.click", .{ .page = "p1", .locator = item }, "locator(\"li\") matches 2 elements" },
        .{ "AmbiguousLocator", "expect.visible", .{ .page = "p1", .locator = item }, "matches 2 elements" },
        .{ "InvalidSelector", "locator.count", .{ .page = "p1", .locator = .{ .css = "li[" } }, "li[" },
        .{ "WrongElement", "locator.fill", .{ .page = "p1", .locator = save, .value = "a" }, "getByRole(\"button\", \"Save\")" },
        .{ "InvalidKey", "locator.press", .{ .page = "p1", .locator = name, .key = "Nothing" }, "Nothing" },
        .{ "ElementNotFound", "locator.click", .{ .page = "p1", .locator = .{ .css = "#none" }, .timeoutMs = 100 }, "nothing matches" },
        .{ "ElementNotClickable", "locator.click", .{ .page = "p1", .locator = .{ .role = "button", .name = "Off" }, .timeoutMs = 100 }, "disabled" },
        .{ "ElementNotReady", "locator.fill", .{ .page = "p1", .locator = .{ .label = "Locked" }, .value = "a", .timeoutMs = 100 }, "Locked" },
        .{ "OptionNotFound", "locator.selectOption", .{ .page = "p1", .locator = color, .values = .{"Green"}, .timeoutMs = 100 }, "Green" },
        .{ "ExpectationFailed", "expect.text", .{ .page = "p1", .locator = .{ .testId = "out" }, .expected = .{ .exact = "no" }, .timeoutMs = 100 }, "Ada! false blue" },
        .{ "ExpectationFailed", "expect.url", .{ .page = "p1", .url = "**/none", .timeoutMs = 100 }, "app.html" },
        .{ "Timeout", "page.waitForURL", .{ .page = "p1", .url = "**/none", .timeoutMs = 100 }, "app.html" },
    }) |case| {
        const detail = string(member(try session.expectKind(case[0], case[1], case[2]), "detail")).?;
        errdefer std.debug.print("{s} {s}: {s}\n", .{ case[1], case[0], detail });
        try testing.expect(std.mem.find(u8, detail, case[3]) != null);
    }

    // A page that is busy for longer than the limit still gives the reason.
    _ = try session.ask("page.evaluate", .{ .page = "p1", .expression = "void setTimeout(() => { const end = Date.now() + 1000; while (Date.now() < end); }, 50)" });
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    _ = try session.expectKind("ElementNotReady", "locator.fill", .{ .page = "p1", .locator = .{ .label = "Locked" }, .value = "a", .timeoutMs = 100 });

    _ = try session.ask("locator.click", .{ .page = "p1", .locator = .{ .role = "link", .name = "Home" } });
    _ = try session.ask("page.waitForURL", .{ .page = "p1", .url = "**/index.html" });
    _ = try session.ask("expect.url", .{ .page = "p1", .url = try std.mem.concat(arena, u8, &.{ try session.url("/"), "index.html" }) });
    try session.finish();
}

const Pick = struct { first: bool = false, last: bool = false, nth: ?u32 = null };

test "routes answer, change and stop requests" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("pipe");
    const get = "(path) => fetch(path).then((reply) => reply.text(), () => 'stopped')";
    inline for (.{
        .{ "**/api/hello", .{ .fulfill = .{ .status = 201, .contentType = "text/plain", .bodyBase64 = "aGk=" } } },
        .{ "**/api/none", .{ .abort = "BlockedByClient" } },
        .{ "**/api/other", .{ .@"continue" = .{ .url = try session.url("/plain.txt") } } },
    }) |route| _ = try session.ask("page.route", .{ .page = "p1", .pattern = route[0], .decision = route[1] });
    _ = try session.ask("page.goto", .{ .page = "p1", .url = try session.url("/") });
    for ([_][]const u8{ "/api/hello", "/api/none", "/api/other" }, [_][]const u8{ "hi", "stopped", "from the server" }) |path, text| {
        try testing.expectEqualStrings(text, string(member(try session.ask("page.evaluate", .{ .page = "p1", .function = get, .arg = path }), "value")).?);
    }
    const seen = try session.ask("page.requests", .{ .page = "p1" });
    try testing.expectEqual(0, member(seen, "dropped").?.integer);
    for ([_][]const u8{ "/", "/api/hello", "/api/none", "/api/other" }, [_][]const u8{ "continued", "fulfilled", "aborted", "continued" }) |path, outcome| {
        for (member(seen, "requests").?.array.items) |request| {
            if (!std.mem.eql(u8, string(member(request, "url")).?, try session.url(path))) continue;
            try testing.expectEqualStrings(outcome, string(member(request, "outcome")).?);
            break;
        } else return error.TestRequestNotSeen;
    }
    try testing.expectEqual(1, member(try session.ask("page.unroute", .{ .page = "p1", .pattern = "**/api/none" }), "removed").?.integer);
    try testing.expectEqualStrings("Not Found", string(member(try session.ask("page.evaluate", .{ .page = "p1", .function = "(path) => fetch(path).then((reply) => reply.statusText)", .arg = "/api/none" }), "value")).?);
    const refusal = try session.expectKind("InvalidParams", "page.route", .{ .page = "p1", .pattern = "**", .decision = .{ .fulfill = .{ .status = 99 } } });
    try testing.expect(std.mem.find(u8, string(member(refusal, "detail")).?, "status") != null);
    try session.finish();
}

test "the client decides about requests while a page loads, and other pages wait" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("websocket");
    try testing.expectEqualStrings("p2", string(member(try session.ask("context.newPage", .{ .context = "c1" }), "page")).?);
    for ([_][]const u8{ "p1", "p2" }) |page| _ = try session.ask("page.route", .{ .page = page, .pattern = "**/api/*", .callback = true, .timeoutMs = 20_000 });
    _ = try session.ask("page.goto", .{ .page = "p2", .url = try session.url("/") });
    // Its timer waits for the other page.
    _ = try session.ask("page.evaluate", .{ .page = "p2", .expression = "void (async () => { while (!localStorage.go) await new Promise((next) => setTimeout(next, 10)); window.got = await (await fetch('/api/two')).text(); })()" });

    const going = try session.send("page.goto", .{ .page = "p1", .url = try session.url("/asking.html") });
    const first = try session.receiveRequest("p1", "/api/script.js");
    const later = try session.send("page.title", .{ .page = "p1" });
    // The second page asks by now, but nobody listens to it before the first is loaded.
    try testing.io.sleep(.fromMilliseconds(500), .awake);
    const wrong = try session.send("route.decide", .{ .request = first, .decision = .{ .fulfill = .{ .headers = .{.{ .name = "a b", .value = "" }} } } });
    try testing.expectEqual(wrong, @as(u32, @intCast(member(try session.receive(), "id").?.integer)));
    const decided = try session.send("route.decide", .{ .request = first, .decision = .{ .fulfill = .{ .contentType = "text/javascript", .body = "document.title = 'decided'" } } });
    _ = try session.receiveResult(decided);
    _ = try session.receiveResult(going);

    // Between the two requests it may have its turn.
    var message = try session.receive();
    const second = if (member(message, "id") == null) string(member(member(message, "params"), "request")).? else second: {
        try testing.expectEqualStrings("decided", string(member(member(message, "result"), "title")).?);
        break :second try session.receiveRequest("p2", "/api/two");
    };
    const has_title = member(message, "id") != null;
    _ = try session.receiveResult(try session.send("route.decide", .{ .request = second, .decision = .{ .fulfill = .{ .body = "two" } } }));
    if (!has_title) {
        message = try session.receive();
        try testing.expectEqual(later, @as(u32, @intCast(member(message, "id").?.integer)));
    }
    _ = try session.ask("page.waitForFunction", .{ .page = "p2", .expression = "window.got === 'two'" });
    _ = try session.expectKind("UnknownRouteRequest", "route.decide", .{ .request = first, .decision = .{ .abort = "Failed" } });

    // Nobody decides.
    _ = try session.ask("page.unroute", .{ .page = "p1", .pattern = "**/api/*" });
    _ = try session.ask("page.route", .{ .page = "p1", .pattern = "**/api/*", .callback = true, .timeoutMs = 200 });
    const asking = try session.send("page.evaluate", .{ .page = "p1", .expression = "fetch('/api/never').then(() => 'answered', () => 'stopped')" });
    const never = try session.receiveRequest("p1", "/api/never");
    const failed = try session.receive();
    try testing.expectEqualStrings("route.failed", string(member(failed, "method")).?);
    try testing.expectEqualStrings(never, string(member(member(failed, "params"), "request")).?);
    try testing.expectEqualStrings("Timeout", string(member(member(failed, "params"), "kind")).?);
    try testing.expectEqualStrings("stopped", string(member(try session.receiveResult(asking), "value")).?);
    try testing.expectEqualStrings("decided", string(member(try session.ask("page.title", .{ .page = "p1" }), "title")).?);

    // Nor does the client get more time than it gave to the request itself.
    _ = try session.ask("page.unroute", .{ .page = "p1", .pattern = "**/api/*" });
    _ = try session.ask("page.route", .{ .page = "p1", .pattern = "**/api/*", .callback = true, .timeoutMs = 20_000 });
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    const brief = try session.send("page.goto", .{ .page = "p1", .url = try session.url("/asking.html"), .timeoutMs = 4_000 });
    _ = try session.receiveRequest("p1", "/api/script.js");
    try testing.expectEqualStrings("Timeout", string(member(member(try session.receive(), "params"), "kind")).?);
    const late = try session.receive();
    try testing.expectEqual(brief, @as(u32, @intCast(member(late, "id").?.integer)));
    try testing.expectEqualStrings("Timeout", string(member(member(member(late, "error"), "data"), "kind")).?);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 10_000);

    // At the end of the input nobody can decide any more, and it does not wait.
    _ = try session.send("page.evaluate", .{ .page = "p2", .expression = "fetch('/api/end').then(() => 'answered', () => 'stopped')" });
    _ = try session.receiveRequest("p2", "/api/end");
    try session.finish();
    try testing.expectEqualStrings("InputEnded", string(member(member(try session.receive(), "params"), "kind")).?);
}

test "what was lost is told once" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("pipe");
    _ = try session.ask("context.newPage", .{ .context = "c1" });
    _ = try session.ask("page.route", .{ .page = "p2", .pattern = "**/api/*", .decision = .{ .fulfill = .{ .body = "ok" } } });
    for ([_][]const u8{ "p1", "p2" }) |page| _ = try session.ask("page.goto", .{ .page = page, .url = try session.url("/") });
    // More than is kept for a page while another one is served.
    _ = try session.ask("page.evaluate", .{ .page = "p2", .expression = "setTimeout(() => { for (let i = 0; i < 40; i++) fetch('/api/big', { method: 'POST', body: 'x'.repeat(1 << 20) }).catch(() => {}); localStorage.sent = 1 }, 200); 0" });
    _ = try session.ask("page.waitForFunction", .{ .page = "p1", .expression = "localStorage.sent && new Promise((done) => setTimeout(() => done(true), 2000))" });
    // A picture does not take it away from the next one, nor its words.
    _ = try session.ask("page.failureScreenshot", .{ .page = "p2", .reason = "x", .timeoutMs = 30_000 });
    const lost = try session.expectKind("EventsLost", "page.title", .{ .page = "p2" });
    try testing.expect(std.mem.find(u8, string(member(lost, "detail")).?, "dropped") != null);
    _ = try session.ask("page.title", .{ .page = "p2" });
    try session.finish();
}

test "cookies and storage go into another context" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("pipe");
    const address = try session.url("/");
    _ = try session.ask("context.addCookies", .{ .context = "c1", .cookies = .{.{ .name = "a", .value = "1", .url = address, .httpOnly = true }} });
    const missing = try session.expectKind("InvalidCookie", "context.addCookies", .{ .context = "c1", .cookies = .{.{ .name = "b", .value = "1" }} });
    try testing.expect(std.mem.find(u8, string(member(missing, "detail")).?, "'b'") != null);
    _ = try session.ask("page.goto", .{ .page = "p1", .url = address });
    _ = try session.ask("page.evaluate", .{ .page = "p1", .expression = "localStorage.setItem('key', 'kept')" });
    const state = try session.ask("context.storageState", .{ .context = "c1" });
    try testing.expectEqual(1, member(state, "cookies").?.array.items.len);
    try testing.expectEqual(1, member(state, "origins").?.array.items.len);

    // The state goes back as it came.
    try testing.expectEqualStrings("c2", string(member(try session.ask("browser.newContext", .{ .browser = "b1", .storageState = state }), "context")).?);
    try testing.expectEqualStrings("p2", string(member(try session.ask("context.newPage", .{ .context = "c2" }), "page")).?);
    _ = try session.ask("page.goto", .{ .page = "p2", .url = address });
    try testing.expectEqualStrings("kept", string(member(try session.ask("page.evaluate", .{ .page = "p2", .expression = "localStorage.getItem('key')" }), "value")).?);
    const cookie = member(try session.ask("context.cookies", .{ .context = "c2" }), "cookies").?.array.items[0];
    try testing.expectEqualStrings("a", string(member(cookie, "name")).?);
    try testing.expect(member(cookie, "httpOnly").?.bool);

    // Contexts have nothing to do with each other.
    _ = try session.ask("context.clearCookies", .{ .context = "c2" });
    try testing.expectEqual(0, member(try session.ask("context.cookies", .{ .context = "c2" }), "cookies").?.array.items.len);
    try testing.expectEqual(1, member(try session.ask("context.cookies", .{ .context = "c1" }), "cookies").?.array.items.len);

    // A context that cannot be filled is not left behind.
    _ = try session.expectKind("InvalidOrigin", "browser.newContext", .{ .browser = "b1", .storageState = .{ .origins = .{.{ .origin = "nowhere", .localStorage = .{.{ .name = "a", .value = "b" }} }} } });
    _ = try session.expectKind("UnknownHandle", "context.newPage", .{ .context = "c3" });
    try session.finish();
}

test "one page does not spoil another one, nor its context" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.open("pipe");
    const address = try session.url("/");
    _ = try session.ask("context.newPage", .{ .context = "c1" });
    _ = try session.ask("page.goto", .{ .page = "p2", .url = address });
    _ = try session.ask("page.evaluate", .{ .page = "p2", .expression = "localStorage.setItem('key', 'kept'); document.cookie = 'a=1'" });

    // Half a character, again and again, while the other page is used and between requests.
    _ = try session.ask("page.evaluate", .{ .page = "p1", .expression = "void setInterval(() => console.log('\\u{1f600}'.slice(0, 1)), 5)" });
    _ = try session.ask("page.waitForFunction", .{ .page = "p2", .expression = "new Promise((done) => setTimeout(() => done(true), 300))" });
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqualStrings("\u{fffd}", string(member(try session.ask("page.evaluate", .{ .page = "p1", .expression = "'\\u{1f600}'.slice(1)" }), "value")).?);

    _ = try session.expectKind("PageCrashed", "cdp.send", .{ .page = "p1", .method = "Page.crash" });
    for (0..2) |_| {
        try testing.expectEqual(1, member(try session.ask("context.cookies", .{ .context = "c1" }), "cookies").?.array.items.len);
        const state = try session.ask("context.storageState", .{ .context = "c1" });
        const origin = member(state, "origins").?.array.items[0];
        try testing.expectEqualStrings("kept", string(member(member(origin, "localStorage").?.array.items[0], "value")).?);
    }
    // Without any page that is left.
    _ = try session.ask("page.close", .{ .page = "p2" });
    try testing.expectEqual(1, member(try session.ask("context.cookies", .{ .context = "c1" }), "cookies").?.array.items.len);
    try session.finish();
}

/// The real program, with real pipes.
const Program = struct {
    child: std.process.Child,
    from: Channel,
    task: Io.Future(void),

    fn init(self: *Program, environ: *const std.process.Environ.Map) !void {
        self.child = try std.process.spawn(testing.io, .{ .argv = &.{ build_options.loupe_exe, "--pipe" }, .environ_map = environ, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit });
        errdefer self.child.kill(testing.io);
        self.from.init();
        self.task = try testing.io.concurrent(read, .{self});
    }

    fn read(self: *Program) void {
        defer self.from.close();
        var buffer: [4096]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(testing.io, &buffer);
        while (true) {
            const bytes = reader.interface.peekGreedy(1) catch return;
            self.from.write(bytes) catch return;
            reader.interface.toss(bytes.len);
        }
    }

    /// Whatever happened, the program is gone after this.
    fn deinit(self: *Program) void {
        self.closeInput();
        // It closes its browser, if it can.
        _ = self.expectEnd() catch {};
        self.child.kill(testing.io);
        self.task.await(testing.io);
        self.from.deinit();
    }

    fn write(self: *Program, bytes: []const u8) !void {
        try self.child.stdin.?.writeStreamingAll(testing.io, bytes);
    }

    fn closeInput(self: *Program) void {
        if (self.child.stdin) |file| file.close(testing.io);
        self.child.stdin = null;
    }

    /// Its output ends with it. Fails when there is more of it.
    fn expectEnd(self: *Program) !void {
        const timeout = milliseconds(testing.io, END_MS);
        try self.from.mutex.lock(testing.io);
        defer self.from.mutex.unlock(testing.io);
        while (!self.from.is_closed) try self.from.changed.waitTimeout(testing.io, &self.from.mutex, timeout);
        try testing.expectEqualStrings("", self.from.bytes.items);
    }
};

test "the program serves real pipes, and ends with its input or when it is told to" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    var profiles = testing.tmpDir(.{ .iterate = true });
    defer profiles.cleanup();
    const parent = try profiles.dir.realPathFileAlloc(io, ".", arena);
    for ([_]bool{ false, true }) |is_told| {
        var program: Program = undefined;
        try program.init(&environ);
        defer program.deinit();
        const launch = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 2, .method = "browser.launch", .params = .{ .hasNoSandbox = true, .profileParent = parent } }, .{});
        try program.write("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, try program.from.takeLine(arena), "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,"));
        for ([_][]const u8{ launch, "\r\n", "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.newContext\",\"params\":{\"browser\":\"b1\"}}\r\n{\"jsonrpc\":\"2.0\",\"id\":4,\"meth", "od\":\"context.newPage\",\"params\":{\"context\":\"c1\"}}\r\n" }) |part| try program.write(part);
        for ([_][]const u8{ "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"browser\":\"b1\"}}", "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"context\":\"c1\"}}", "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"page\":\"p1\"}}" }) |reply| {
            try testing.expectEqualStrings(reply, try program.from.takeLine(arena));
        }
        if (is_told) {
            // The input stays open, and the program must not wait for more of it.
            try program.write("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\"}\r\n");
            try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":null}", try program.from.takeLine(arena));
        } else program.closeInput();
        try program.expectEnd();
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try program.child.wait(io));
        var entries = profiles.dir.iterate();
        try testing.expect(try entries.next(io) == null);
    }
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
    try session.open("pipe");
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

/// A browser that somebody else has started.
const Other = struct {
    browser: loupe.Browser,
    address: []const u8,

    fn start(arena: Allocator, environ: *const std.process.Environ.Map) !Other {
        var browser: loupe.Browser = try .launch(testing.allocator, testing.io, environ, .{ .has_no_sandbox = true, .profile_parent = ".zig-cache/loupe-daemon" });
        errdefer browser.deinit();
        // Its first line is the port.
        const path = try std.fs.path.join(arena, &.{ browser.profile, "DevToolsActivePort" });
        const text = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1024));
        const port, _ = std.mem.cutScalar(u8, text, '\n') orelse return error.TestNoPort;
        var self: Other = .{ .browser = browser, .address = try std.mem.concat(arena, u8, &.{ "http://127.0.0.1:", port }) };
        // Its first tab may come after its first answer.
        try self.check(arena);
        return self;
    }

    /// It is still there, and nothing was left open in it but its first tab. The
    /// browser answers that it closes a tab before the tab has gone.
    fn check(self: *Other, arena: Allocator) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            const pages = try self.pageCount(arena);
            if (pages == 1) return;
            if (tries == 100) {
                std.debug.print("{d} tabs, not 1\n", .{pages});
                return error.SomethingStaysBehind;
            }
            try testing.io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    fn pageCount(self: *Other, arena: Allocator) !usize {
        const reply = try self.browser.control.call(arena, "Target.getTargets", struct {}{}, milliseconds(testing.io, 10_000), {});
        var count: usize = 0;
        for (member(reply, "targetInfos").?.array.items) |info| count += @intFromBool(std.mem.eql(u8, string(member(info, "type")).?, "page"));
        return count;
    }
};

test "a browser that already runs is used and left alone" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const arena = session.arena_state.allocator();
    var other: Other = try .start(arena, &session.environ);
    defer other.browser.deinit();

    _ = try session.expectKind("InvalidEndpoint", "browser.connectOverCDP", .{ .endpoint = "127.0.0.1" });
    _ = try session.expectKind("TlsUnsupported", "browser.connectOverCDP", .{ .endpoint = "wss://127.0.0.1:1/a" });
    try testing.expectEqualStrings("b1", string(member(try session.ask("browser.connectOverCDP", .{ .endpoint = other.address }), "browser")).?);
    for (0..2) |_| try testing.expectEqualStrings("c1", string(member(try session.ask("browser.defaultContext", .{ .browser = "b1" }), "context")).?);
    try testing.expectEqualStrings("c2", string(member(try session.ask("browser.newContext", .{ .browser = "b1" }), "context")).?);
    for ([_][]const u8{ "c1", "c2" }, [_][]const u8{ "p1", "p2" }) |context, page| {
        _ = try session.ask("context.newPage", .{ .context = context });
        _ = try session.ask("page.goto", .{ .page = page, .url = try session.url("/") });
        _ = try session.ask("page.evaluate", .{ .page = page, .function = "(name) => { document.cookie = name + '=1' }", .arg = context });
    }
    // Only the default context is that of the browser itself.
    const cookies = try other.browser.control.call(arena, "Storage.getCookies", struct {}{}, milliseconds(testing.io, 10_000), {});
    try testing.expectEqual(1, member(cookies, "cookies").?.array.items.len);
    try testing.expectEqualStrings("c1", string(member(member(cookies, "cookies").?.array.items[0], "name")).?);
    try session.finish();
    try other.check(arena);
}

test "a benchmark of browsers that were started in all three ways" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(gpa);
    defer environ.deinit();
    var other: Other = try .start(arena, &environ);
    defer other.browser.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const executable = try loupe.findExecutable(arena, io, &environ);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var log: Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    const status = try loupe.bench.main(gpa, io, &environ, &.{
        "--browser",                                                          try std.fmt.allocPrintSentinel(arena, "piped={s}", .{executable}, 0),
        "--browser",                                                          try std.fmt.allocPrintSentinel(arena, "template={s},--headless,--no-sandbox,--no-first-run,--use-mock-keychain,--user-data-dir={s}/profile,--remote-debugging-port={{port}},about:blank", .{ executable, root }, 0),
        "--browser",                                                          try std.fmt.allocPrintSentinel(arena, "attached={s}", .{other.address}, 0),
        "--browser",                                                          try std.fmt.allocPrintSentinel(arena, "missing={s}/none,{{port}}", .{root}, 0),
        "--pid",                                                              try std.fmt.allocPrintSentinel(arena, "attached={d}", .{other.browser.process.id.?}, 0),
        "--samples",                                                          "2",
        "--warmups",                                                          "0",
        "--scenario",                                                         "navigate",
        "--scenario",                                                         "fetch",
        "--transport",                                                        "pipe",
        // Several browsers start at once, which took a cold machine more than half a minute.
        "--timeout",                                                          "90000",
        "--no-sandbox",                                                       "--json",
        try std.fmt.allocPrintSentinel(arena, "{s}/report.json", .{root}, 0),
    }, &out.writer, &log.writer);
    errdefer std.debug.print("{s}\n{s}\n", .{ log.written(), out.written() });
    try testing.expectEqual(0, status);
    const report = try std.json.parseFromSliceLeaky(loupe.bench.Report, arena, try tmp.dir.readFileAlloc(io, "report.json", arena, .limited(1024 * 1024)), .{});
    try testing.expectEqual(2, report.scenarios.len);
    for (report.scenarios) |scenario| {
        for (scenario.results[0..3]) |result| {
            try testing.expectEqual(.ok, result.verdict);
            try testing.expect(result.peakRssBytes.? > 0 and result.cpuMsPerSample != null);
        }
        try testing.expectEqual(.failed, scenario.results[3].verdict);
        try testing.expectEqual(null, scenario.results[3].timesMs);
    }
    try testing.expectEqual(4, report.comparisons.len);
    try other.check(arena);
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
    for (report.scenarios) |scenario| for (scenario.results) |result| {
        errdefer std.debug.print("{s} {s}: {s}\n", .{ scenario.name, result.browser, result.detail });
        try testing.expectEqual(.ok, result.verdict);
        try testing.expectEqual(2, result.timesMs.?.len);
        try testing.expect(result.minMs.? > 0 and result.minMs.? <= result.p50Ms.? and result.p50Ms.? <= result.p95Ms.?);
        try testing.expect(!result.isP95Reliable);
        if (builtin.os.tag == .linux) try testing.expect(result.peakPssBytes.? > 0 and result.peakPssBytes.? <= result.peakRssBytes.?);
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) try testing.expect(result.cpuMsPerSample.? > 0);
    };
    try testing.expectEqual(6, report.comparisons.len);
}
