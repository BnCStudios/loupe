//! Browsers, contexts, pages and connections from their start to their end. Needs
//! a real Chromium, see `zig build test-browser`.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const Transport = @FieldType(loupe.LaunchOptions, "transport");
const transports = [_]Transport{ .websocket, .pipe };

const files = [_]loupe.MemoryFile{
    .{ .path = "index.html", .body = "<!doctype html><title>first</title><button id=go onclick='window.clicks = (window.clicks ?? 0) + 1'>go</button><script src=app.js></script>" },
    .{ .path = "app.js", .body = "window.is_app = true;" },
};

const Stand = struct {
    server: *loupe.Server,
    browser: loupe.Browser,
    url: []u8,

    fn init(transport: Transport) !Stand {
        errdefer std.debug.print("with a {t}\n", .{transport});
        const server = try loupe.serveFiles(testing.allocator, testing.io, &files, &.{});
        errdefer server.deinit();
        const url = try server.url(testing.allocator, "/");
        errdefer testing.allocator.free(url);
        var environ = try testing.environ.createMap(testing.allocator);
        defer environ.deinit();
        var stderr = Io.File.stderr().writerStreaming(testing.io, &.{});
        var self: Stand = .{
            .server = server,
            .url = url,
            .browser = try .launch(testing.allocator, testing.io, &environ, .{
                // The only pages are the ones above.
                .has_no_sandbox = true,
                .profile_parent = ".zig-cache/loupe-lifecycle",
                .log = &stderr.interface,
                .transport = transport,
            }),
        };
        errdefer self.browser.deinit();
        // The browser may answer before its first tab is there, which would be missing
        // from what a test counts at its start.
        try expectLeft(&self.browser, 0, 1);
        return self;
    }

    fn deinit(self: *Stand) void {
        self.browser.deinit();
        self.server.deinit();
        testing.allocator.free(self.url);
    }

    /// `http://127.0.0.1:port`. The caller frees it.
    fn endpoint(self: *Stand) ![]u8 {
        const path = try std.fs.path.join(testing.allocator, &.{ self.browser.profile, "DevToolsActivePort" });
        defer testing.allocator.free(path);
        const text = try Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1024));
        defer testing.allocator.free(text);
        const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        return std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{s}", .{text[0..end]});
    }
};

fn goTo(page: *loupe.Page, url: []const u8) !void {
    errdefer std.debug.print("{s}: {s}\n", .{ url, page.problem() });
    try page.navigate(url);
}

fn expectJson(page: *loupe.Page, expression: []const u8, json: []const u8) !void {
    errdefer std.debug.print("{s}: {s}\n", .{ expression, page.problem() });
    const text = try page.evalJson(expression);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(json, text);
}

/// A list that the browser itself gives.
fn list(arena: Allocator, browser: *loupe.Browser, method: []const u8, name: []const u8) ![]const std.json.Value {
    const reply = try browser.control.call(arena, method, struct {}{}, loupe.websocket.milliseconds(testing.io, 10_000), {});
    return loupe.connection.member(reply, name).?.array.items;
}

fn contextCount(browser: *loupe.Browser) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    return (try list(arena_state.allocator(), browser, "Target.getBrowserContexts", "browserContextIds")).len;
}

/// Only those of the tests, because some browsers open and close tabs of their own.
fn tabCount(browser: *loupe.Browser) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var count: usize = 0;
    for (try list(arena_state.allocator(), browser, "Target.getTargets", "targetInfos")) |target| {
        const url = loupe.connection.string(loupe.connection.member(target, "url")).?;
        if (std.mem.eql(u8, url, "about:blank") or std.mem.startsWith(u8, url, "http://127.0.0.1:")) count += 1;
    }
    return count;
}

/// The browser answers that it closes a tab before the tab has gone.
fn expectLeft(browser: *loupe.Browser, contexts: usize, tabs: usize) !void {
    var tries: usize = 0;
    while (try contextCount(browser) != contexts or try tabCount(browser) != tabs) : (tries += 1) {
        if (tries == 100) {
            std.debug.print("{d} contexts and {d} tabs, not {d} and {d}\n", .{ try contextCount(browser), try tabCount(browser), contexts, tabs });
            return error.SomethingStaysBehind;
        }
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
}

test "pages of one browser take turns" {
    for (transports) |transport| {
        var stand: Stand = try .init(transport);
        defer stand.deinit();
        errdefer std.debug.print("with a {t}\n", .{transport});
        var one = try stand.browser.openPage();
        defer one.deinit();
        var two = try stand.browser.openPage();
        defer two.deinit();
        try goTo(&one, stand.url);
        try goTo(&two, stand.url);
        for ([_]*loupe.Page{ &one, &two, &two, &one }) |page| try page.clickSelector("#go");
        try expectJson(&one, "clicks", "2");
        try expectJson(&two, "clicks", "2");

        try testing.expectError(error.ScriptFailed, one.evalJson("null.x"));
        try testing.expectEqualStrings("", two.problem());
        try testing.expect(one.problem().len > 0);

        // What a page says while the other is used is not lost.
        try expectJson(&one, "setTimeout(() => console.error('later'), 20) > 0", "true");
        try two.waitForFunction("new Promise((done) => setTimeout(() => done(true), 200))", 10_000);
        try testing.expectEqual(0, (try two.errors()).len);
        const errors = try one.errors();
        try testing.expectEqual(1, errors.len);
        try testing.expectEqualStrings("later", errors[0].text);
        try testing.expectEqual(0, one.eventsDropped() + two.eventsDropped());
    }
}

/// Lets each request go on that the page holds.
const Gate = struct {
    passed: usize = 0,

    fn onEvent(context: *anyopaque, page: *loupe.Page, method: []const u8, params: ?std.json.Value) anyerror!void {
        const self: *Gate = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, method, "Fetch.requestPaused")) return;
        const id = loupe.connection.string(loupe.connection.member(params, "requestId")).?;
        try page.post("Fetch.continueRequest", .{ .requestId = id });
        self.passed += 1;
    }
};

test "an observer answers requests in the middle of other calls" {
    for (transports) |transport| {
        var stand: Stand = try .init(transport);
        defer stand.deinit();
        errdefer std.debug.print("with a {t}\n", .{transport});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var page = try stand.browser.openPage();
        defer page.deinit();
        var gate: Gate = .{};
        try page.addObserver(.{ .context = &gate, .onEvent = Gate.onEvent });
        _ = try page.call(arena_state.allocator(), "Fetch.enable", struct {}{});
        try goTo(&page, stand.url);
        try testing.expect(gate.passed >= 2);
        try testing.expectEqual(0, page.failedPosts());

        // The request waits while another page is used, and goes on after that.
        var other = try stand.browser.openPage();
        defer other.deinit();
        try expectJson(&page, "setTimeout(() => fetch('app.js').then(() => window.has_fetched = true), 50) > 0", "true");
        const before = gate.passed;
        try goTo(&other, stand.url);
        try other.waitForFunction("new Promise((done) => setTimeout(() => done(true), 200))", 10_000);
        try testing.expectEqual(before, gate.passed);
        try page.waitForFunction("window.has_fetched", 10_000);
        try testing.expect(gate.passed > before);

        try page.post("Fetch.continueRequest", .{ .requestId = "none" });
        try expectJson(&page, "1", "1");
        try testing.expectEqual(1, page.failedPosts());
        try testing.expect(page.failedPostProblem().len > 0);
        page.removeObserver(&gate);
    }
}

test "contexts are gone with what they belong to" {
    for (transports) |transport| {
        var stand: Stand = try .init(transport);
        defer stand.deinit();
        errdefer std.debug.print("with a {t}\n", .{transport});
        const browser = &stand.browser;
        const contexts = try contextCount(browser);
        const tabs = try tabCount(browser);
        for (0..3) |_| {
            var page = try browser.openPage();
            defer page.deinit();
            try testing.expectEqual(contexts + 1, try contextCount(browser));
        }
        try testing.expectEqual(contexts, try contextCount(browser));
        {
            var pages: [3]loupe.Page = undefined;
            var open: usize = 0;
            defer for (pages[0..open]) |*page| page.deinit();
            while (open < pages.len) : (open += 1) pages[open] = try browser.openPage();
            try testing.expectEqual(contexts + 3, try contextCount(browser));
        }
        try testing.expectEqual(contexts, try contextCount(browser));
        {
            var context = try browser.newContext();
            defer context.deinit();
            {
                var one = try context.newPage();
                defer one.deinit();
                try goTo(&one, stand.url);
                try expectJson(&one, "localStorage.mark = 'shared'", "\"shared\"");
            }
            // The context is still there for the next one.
            try testing.expectEqual(contexts + 1, try contextCount(browser));
            var two = try context.newPage();
            defer two.deinit();
            try goTo(&two, stand.url);
            try expectJson(&two, "localStorage.mark", "\"shared\"");
        }
        try testing.expectEqual(contexts, try contextCount(browser));

        // The browser makes the context, but nobody waits for it any more.
        const timeout_ms = browser.timeout_ms;
        browser.timeout_ms = 0;
        try testing.expectError(error.Timeout, browser.openPage());
        browser.timeout_ms = timeout_ms;
        try expectLeft(browser, contexts, tabs);
    }
}

test "a tab that is closed or a browser that is killed ends a call at once" {
    for (transports) |transport| {
        var stand: Stand = try .init(transport);
        defer stand.deinit();
        errdefer std.debug.print("with a {t}\n", .{transport});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var one = try stand.browser.openPage();
        defer one.deinit();
        var two = try stand.browser.openPage();
        defer two.deinit();
        try one.post("Page.close", struct {}{});
        try testing.expectError(error.PageClosed, one.call(arena, "Runtime.evaluate", .{ .expression = "new Promise(() => {})", .awaitPromise = true }));
        try expectJson(&two, "1", "1");
        if (builtin.os.tag == .windows) continue;
        try testing.expectEqual(0, std.posix.system.kill(stand.browser.process.id.?, .KILL));
        try testing.expectError(error.ConnectionClosed, two.call(arena, "Runtime.evaluate", .{ .expression = "new Promise(() => {})", .awaitPromise = true }));
    }
}

test "a browser that already runs is used and left as it was" {
    var stand: Stand = try .init(.websocket);
    defer stand.deinit();
    var own = own: {
        var context = try stand.browser.defaultContext();
        defer context.deinit();
        break :own try context.newPage();
    };
    defer own.deinit();
    try goTo(&own, stand.url);
    try expectJson(&own, "document.cookie = 'mark=mine'", "\"mark=mine\"");
    const contexts = try contextCount(&stand.browser);
    const tabs = try tabCount(&stand.browser);

    const http = try stand.endpoint();
    defer testing.allocator.free(http);
    const named = try std.mem.replaceOwned(u8, testing.allocator, http, "127.0.0.1", "localhost");
    defer testing.allocator.free(named);
    const with_slash = try std.mem.concat(testing.allocator, u8, &.{ named, "/" });
    defer testing.allocator.free(with_slash);
    const path = try loupe.endpoint.findPath(testing.allocator, testing.io, try loupe.endpoint.parse(http), loupe.websocket.milliseconds(testing.io, 10_000));
    defer testing.allocator.free(path);
    const socket = try std.mem.concat(testing.allocator, u8, &.{ "ws", http["http".len..], path });
    defer testing.allocator.free(socket);

    for ([_][]const u8{ http, with_slash, socket }) |address| {
        errdefer std.debug.print("at {s}\n", .{address});
        {
            var browser: loupe.Browser = try .connectOverCDP(testing.allocator, testing.io, address, .{});
            defer browser.deinit();
            var page = try browser.openPage();
            defer page.deinit();
            try goTo(&page, stand.url);
            try expectJson(&page, "document.cookie", "\"\"");
            var context = try browser.defaultContext();
            defer context.deinit();
            var shared = try context.newPage();
            defer shared.deinit();
            try goTo(&shared, stand.url);
            try expectJson(&shared, "document.cookie", "\"mark=mine\"");
            try testing.expectEqual(contexts + 1, try contextCount(&stand.browser));
        }
        {
            // The tab is there, but nobody waits for it any more.
            var browser: loupe.Browser = try .connectOverCDP(testing.allocator, testing.io, address, .{});
            defer browser.deinit();
            var context = try browser.defaultContext();
            defer context.deinit();
            browser.timeout_ms = 0;
            try testing.expectError(error.Timeout, context.newPage());
        }
        try expectLeft(&stand.browser, contexts, tabs);
        try expectJson(&own, "document.cookie", "\"mark=mine\"");
    }
    try testing.expectError(error.TlsUnsupported, loupe.Browser.connectOverCDP(testing.allocator, testing.io, "https://127.0.0.1:1", .{}));
    try testing.expectError(error.InvalidEndpoint, loupe.Browser.connectOverCDP(testing.allocator, testing.io, "127.0.0.1:1", .{}));
}
