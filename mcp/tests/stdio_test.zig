//! Starts the program and talks to it as a client does, with a real Chromium.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const loupe_mcp = @import("loupe_mcp");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Io = std.Io;
const testing = std.testing;
const io = testing.io;

const files = [_]loupe.MemoryFile{
    .{ .path = "login.html", .body = login_page },
    .{ .path = "asking.html", .body = "<!doctype html><title>asking</title><script>setTimeout(() => { alert('Go on?'); fetch('/asked'); }, 300)</script>" },
    .{ .path = "late.html", .body = "<!doctype html><title>late</title><p id=out></p><script>setTimeout(() => { out.textContent = 'ready' }, 7000)</script>" },
    .{ .path = "slow.html", .body = "<!doctype html><title>slow</title><script>const end = Date.now() + 7000; while (Date.now() < end);</script><h1>There</h1>" },
};

const login_page =
    \\<!doctype html><title>login</title>
    \\<form id=form><label>Email <input id=email></label><label>Password <input type=password id=password></label><button>Sign in</button></form>
    \\<button id=save>Save</button> <button id=other>Save</button> <p id=out></p>
    \\<script>
    \\window.pressed = [];
    \\save.onclick = other.onclick = (event) => pressed.push(event.target.id);
    \\form.onsubmit = (event) => { event.preventDefault(); document.cookie = "who=" + email.value; localStorage.who = email.value; form.outerHTML = "<h1>Welcome " + email.value + "</h1>"; };
    \\</script>
;

const Options = struct {
    args: []const []const u8 = &.{},
    /// Lines for the shell instead of Chromium. `CHROME` in them is the real one, and
    /// `exec` keeps the process that is counted in `starts`.
    chromium: ?[]const u8 = null,
};

const Client = struct {
    arena_state: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    server: *loupe.Server,
    site: []const u8,
    /// The profile of the browser is made in here, and should be gone in the end.
    profiles: testing.TmpDir,
    /// Has the program that is started instead of Chromium, and the list of its processes.
    tools: testing.TmpDir,
    argv: []const []const u8,
    child: std.process.Child,
    reader: Io.File.Reader,
    last_id: i64 = 0,

    fn init(self: *Client, options: Options) !void {
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.environ = try testing.environ.createMap(testing.allocator);
        errdefer self.environ.deinit();
        self.server = try loupe.serveFiles(testing.allocator, io, &files, &.{});
        errdefer self.server.deinit();
        self.site = try self.server.url(self.arena(), "");
        self.profiles = testing.tmpDir(.{ .iterate = true });
        errdefer self.profiles.cleanup();
        const parent = try self.profiles.dir.realPathFileAlloc(io, ".", self.arena());
        self.tools = testing.tmpDir(.{});
        errdefer self.tools.cleanup();
        var argv: std.ArrayList([]const u8) = .empty;
        // The only pages are the ones above.
        try argv.appendSlice(self.arena(), &.{ @import("options").exe, "--no-sandbox", "--profile-dir", parent });
        if (options.chromium) |lines| try argv.appendSlice(self.arena(), &.{ "--chrome", try self.makeChromium(lines) });
        try argv.appendSlice(self.arena(), options.args);
        self.argv = argv.items;
        try self.start();
    }

    fn start(self: *Client) !void {
        self.child = try std.process.spawn(io, .{
            .argv = self.argv,
            .environ_map = &self.environ,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        self.reader = self.child.stdout.?.readerStreaming(io, try self.arena().alloc(u8, 32 << 20));
        self.last_id = 0;
    }

    /// Whether the browser has gone with the program is seen from its profile.
    fn deinit(self: *Client) void {
        self.child.kill(io);
        self.tools.cleanup();
        self.profiles.cleanup();
        self.server.deinit();
        self.environ.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Client) Allocator {
        return self.arena_state.allocator();
    }

    fn makeChromium(self: *Client, lines: []const u8) ![]const u8 {
        const real = try loupe.findExecutable(self.arena(), io, &self.environ);
        const dir = try self.tools.dir.realPathFileAlloc(io, ".", self.arena());
        const script = try std.fmt.allocPrint(self.arena(), "#!/bin/sh\nCHROME='{s}'\necho $$ >> '{s}/starts'\n{s}\n", .{ real, dir, lines });
        try self.tools.dir.writeFile(io, .{ .sub_path = "chromium", .data = script, .flags = .{ .permissions = .executable_file } });
        return std.fs.path.join(self.arena(), &.{ dir, "chromium" });
    }

    /// The processes that were started instead of Chromium so far.
    fn starts(self: *Client) ![]const i32 {
        const text = self.tools.dir.readFileAlloc(io, "starts", self.arena(), .limited(4096)) catch |err| return if (err == error.FileNotFound) &.{} else err;
        var ids: std.ArrayList(i32) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try ids.append(self.arena(), try std.fmt.parseInt(i32, line, 10));
        return ids.items;
    }

    fn waitForStart(self: *Client) !void {
        var tries: usize = 0;
        while ((try self.starts()).len == 0) : (tries += 1) {
            try testing.expect(tries < 1000);
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    fn endInput(self: *Client) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
    }

    fn countProfiles(self: *Client) !usize {
        var count: usize = 0;
        var entries = self.profiles.dir.iterate();
        while (try entries.next(io)) |_| count += 1;
        return count;
    }

    /// Waits for the end of the program, which leaves nothing behind.
    fn expectEnd(self: *Client) !void {
        const term = try self.child.wait(io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
        var entries = self.profiles.dir.iterate();
        if (try entries.next(io)) |entry| {
            std.debug.print("a browser is left behind, with the profile {s}\n", .{entry.name});
            return error.SomethingStaysBehind;
        }
        if (builtin.os.tag == .windows) return;
        for (try self.starts()) |id| if (std.posix.errno(std.posix.system.kill(id, @fromBackingInt(@intCast(0)))) != .SRCH) {
            std.debug.print("process {d} is left behind\n", .{id});
            return error.SomethingStaysBehind;
        };
    }

    fn send(self: *Client, line: []const u8) !void {
        try self.child.stdin.?.writeStreamingAll(io, line);
        try self.child.stdin.?.writeStreamingAll(io, "\n");
    }

    fn request(self: *Client, method: []const u8, params: anytype) !void {
        self.last_id += 1;
        try self.send(try std.json.Stringify.valueAlloc(self.arena(), .{ .jsonrpc = "2.0", .id = self.last_id, .method = method, .params = params }, .{}));
    }

    fn receive(self: *Client) !Data {
        const line = try self.arena().dupe(u8, (try self.reader.interface.takeDelimiter('\n')).?);
        const answer = try turret.data.parseJson(self.arena(), line);
        try testing.expectEqual(self.last_id, answer.get("id").?.int);
        return answer.get("result") orelse {
            std.debug.print("{s}\n", .{line});
            return error.RequestFailed;
        };
    }

    fn call(self: *Client, tool: []const u8, arguments: anytype) !Data {
        try self.request("tools/call", .{ .name = tool, .arguments = arguments });
        return self.receive();
    }

    /// Runs a script with `site` in it, and returns its result.
    fn exec(self: *Client, script: []const u8) !Data {
        const result = try self.call("exec", .{ .script = try self.source(script) });
        errdefer std.debug.print("{s}\n{s}\n", .{ script, firstText(result) });
        try testing.expect(result.get("isError") == null);
        return turret.data.parseJson(self.arena(), firstText(result));
    }

    fn source(self: *Client, script: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena(), "let site = \"{s}\"\n{s}", .{ self.site, script });
    }

    fn expect(self: *Client, script: []const u8, json: []const u8) !void {
        errdefer std.debug.print("{s}\n", .{script});
        var out: Io.Writer.Allocating = .init(self.arena());
        try turret.data.writeJson(try self.exec(script), &out.writer);
        try testing.expectEqualStrings(json, out.written());
    }
};

fn firstText(result: Data) []const u8 {
    return result.get("content").?.list[0].get("text").?.string;
}

test "a session over stdio, from the first look to the end of the input" {
    var client: Client = undefined;
    try client.init(.{});
    defer client.deinit();
    const arena = client.arena();

    try client.request("initialize", .{ .protocolVersion = "2025-06-18", .capabilities = struct {}{}, .clientInfo = .{ .name = "test", .version = "1" } });
    const hello = try client.receive();
    try testing.expectEqualStrings("loupe-mcp", hello.get("serverInfo").?.get("name").?.string);
    try testing.expect(std.mem.find(u8, hello.get("instructions").?.string, "StaleRef") != null);
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try client.request("tools/list", struct {}{});
    const tools = (try client.receive()).get("tools").?.list;
    try testing.expectEqual(3, tools.len);
    for (tools, [_][]const u8{ "discover", "exec", "resume" }) |tool, name| try testing.expectEqualStrings(name, tool.get("name").?.string);
    const names = firstText(try client.call("discover", .{ .query = "" }));
    try testing.expect(std.mem.startsWith(u8, names, "session: open, list, close\npage: "));
    const found = firstText(try client.call("discover", .{ .query = "click a button" }));
    try testing.expect(std.mem.startsWith(u8, found, "page.act("));

    // Look, act on what was seen, and ask for what changed.
    const seen = try client.exec(
        \\let p = session.open().page
        \\page.goto({ page: p, url: site + "/login.html" })
        \\let s = page.snapshot({ page: p })
        \\let ref = (role, name) => s.nodes.find(n => n.role == role && n.name == name).ref
        \\page.act({ page: p, revision: s.revision, actions: [
        \\  { action: "fill", ref: ref("textbox", "Email"), value: "ada" },
        \\  { action: "fill", ref: ref("textbox", "Password"), value: "hunter2" },
        \\  { action: "click", ref: ref("button", "Sign in") }
        \\] })
        \\page.wait({ page: p, role: "heading", name: "Welcome ada" })
        \\let c = page.changes({ page: p, base: s.revision })
        \\return { p, base: s.revision, revision: c.revision, full: c.full, new: c.upsert.filter(n => n.role == "heading").map(n => n.name), gone: c.removed.contains(ref("textbox", "Email")), save: ref("button", "Save") }
    );
    try testing.expect(!seen.get("full").?.bool);
    try testing.expectEqualStrings("Welcome ada", seen.get("new").?.list[0].string);
    try testing.expect(seen.get("gone").?.bool);
    client.site = try std.fmt.allocPrint(arena, "{s}\"\nlet p = \"{s}\"\nlet base = {d}\nlet save = \"{s}", .{ client.site, seen.get("p").?.string, seen.get("base").?.int, seen.get("save").?.string });

    // Refs hold from one call to the next, until their node is another one.
    try client.expect(
        \\fn js(expression) { return page.eval({ page: p, expression }) }
        \\fn press(ref, revision) { try { page.act({ page: p, revision, actions: [{ action: "click", ref }] }); return "ok" } catch e { return e.code } }
        \\let out = [press(save, base)]
        \\js("save.textContent = 'Delete'")
        \\push(out, press(save, base))
        \\js("save.textContent = 'Save'")
        \\push(out, press(save, base))
        \\js("save.outerHTML = save.outerHTML; 0")
        \\push(out, press(save, base))
        \\push(out, js("pressed"))
        \\page.goto({ page: p, url: site + "/login.html" })
        \\push(out, press(save, base))
        \\push(out, js("pressed"))
        \\return out
    , "[\"ok\",\"StaleRef\",\"ok\",\"StaleRef\",[\"save\",\"save\"],\"StaleRef\",[]]");
    const failed = try client.call("exec", .{ .script = try client.source("page.act({ page: p, actions: [{ action: \"fill\", css: \"#email\", value: \"x\" }, { action: \"click\", css: \"#none\" }, { action: \"click\", css: \"#save\" }], timeout_ms: 200 })") });
    try testing.expect(failed.get("isError").?.bool);
    try testing.expect(std.mem.startsWith(u8, firstText(failed), "ElementNotFound"));
    try testing.expect(std.mem.find(u8, firstText(failed), "actions[1] (click) failed") != null);
    try testing.expect(std.mem.find(u8, firstText(failed), "Done before it: 1. Not tried after it: 1") != null);
    try client.expect("page.eval({ page: p, expression: \"[email.value, pressed.length]\" })", "[\"x\",0]");
    try client.expect("let s = storage.read({ page: p })\nreturn [s.cookies.map(c => c.value), s.origins.map(o => o.localStorage)]", "[[\"ada\"],[[{\"name\":\"who\",\"value\":\"ada\"}]]]");

    const pictured = try client.call("exec", .{ .script = try client.source("page.screenshot({ page: p })") });
    const content = pictured.get("content").?.list;
    try testing.expectEqual(2, content.len);
    try testing.expectStringStartsWith(firstText(pictured), "{\"image\":\"blob:");
    try testing.expect(firstText(pictured).len < 100);
    try testing.expectEqualStrings("image", content[1].get("type").?.string);
    try testing.expectEqualStrings("image/png", content[1].get("mimeType").?.string);
    const encoded = content[1].get("data").?.string;
    const png = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    try std.base64.standard.Decoder.decode(png, encoded);
    try testing.expectStringStartsWith(png, "\x89PNG\r\n\x1a\n");
    try testing.expectEqual(1280, std.mem.readInt(u32, png[16..20], .big));
    try testing.expectEqual(720, std.mem.readInt(u32, png[20..24], .big));
    try testing.expectEqualStrings("IEND", png[png.len - 8 ..][0..4]);

    client.endInput();
    try client.expectEnd();
}

test "the program limits every snapshot" {
    var client: Client = undefined;
    try client.init(.{ .args = &.{ "--max-snapshot-tokens", "400" } });
    defer client.deinit();
    const result = try client.call("exec", .{ .script = try client.source("let p = session.open().page\npage.goto({ page: p, url: site + \"/login.html\" })\npage.snapshot({ page: p, max_tokens: 5000 })") });
    // It is what the client gets that counts.
    const text = firstText(result);
    errdefer std.debug.print("{s}\n", .{text});
    try testing.expect(text.len <= 800);
    const answer = try turret.data.parseJson(client.arena(), text);
    try testing.expectEqual(400, answer.get("truncated").?.get("max_tokens").?.int);
    try testing.expectEqualStrings("textbox", answer.get("nodes").?.list[0].get("role").?.string);
    client.endInput();
    try client.expectEnd();
}

test "a script waits across calls, and pages are looked after in between" {
    var client: Client = undefined;
    try client.init(.{});
    defer client.deinit();
    for ([_][2][]const u8{
        .{ "page.goto({ page: session.open().page, url: site + \"/slow.html\" }).url == site + \"/slow.html\"", "true" },
        .{ "let p = session.open().page\npage.goto({ page: p, url: site + \"/late.html\" })\npage.wait({ page: p, text: \"ready\" })\npage.snapshot({ page: p }).nodes.any(n => n.name == \"ready\")", "true" },
    }) |case| {
        const event = try client.exec(case[0]);
        const snapshot = event.get("snapshot").?.string;
        const key = event.get("wait_key").?.string;
        const refused = try client.call("resume", .{ .snapshot = snapshot, .wait_key = "w1" });
        try testing.expect(refused.get("isError").?.bool);
        const resumed = try client.call("resume", .{ .snapshot = snapshot, .wait_key = key });
        try testing.expectEqualStrings(case[1], firstText(resumed));
        // It is used up.
        const again = try client.call("resume", .{ .snapshot = snapshot, .wait_key = key });
        try testing.expect(again.get("isError").?.bool);
    }
    _ = try client.exec("page.goto({ page: session.open().page, url: site + \"/asking.html\" })");
    var tries: usize = 0;
    while (client.server.requestCount("/asked") == 0) : (tries += 1) {
        try testing.expect(tries < 200);
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    client.endInput();
    try client.expectEnd();
}

test "the end of the input and a signal end a script that goes on for long" {
    for ([_]bool{ false, true }) |is_signal| {
        if (is_signal and builtin.os.tag == .windows) continue;
        var client: Client = undefined;
        try client.init(.{});
        defer client.deinit();
        _ = try client.exec("session.open()");
        try client.request("tools/call", .{ .name = "exec", .arguments = .{ .script =
            \\let p = session.open().page
            \\while true { try { page.wait({ page: p, expression: "false", timeout_ms: 3000 }) } catch e { } }
        } });
        try io.sleep(.fromMilliseconds(1000), .awake);
        const start: Io.Clock.Timestamp = .now(io, .awake);
        if (builtin.os.tag != .windows and is_signal) try testing.expectEqual(0, std.posix.system.kill(client.child.id.?, .TERM)) else client.endInput();
        try client.expectEnd();
        // The input gives a script ten seconds, and a signal gives it none.
        try testing.expect(start.untilNow(io).raw.toMilliseconds() < @as(i64, if (is_signal) 9_000 else 25_000));
    }
}

test "the example that models see does what it says" {
    var client: Client = undefined;
    try client.init(.{});
    defer client.deinit();
    const page = "data:text/html,<label>Email <input id=email></label><button onclick=\\\"document.body.innerHTML='<h1>Welcome</h1>'\\\">Sign in</button>";
    const script = try std.mem.replaceOwned(u8, client.arena(), loupe_mcp.example, "https://example.com/login", page);
    try testing.expect(script.len != loupe_mcp.example.len);
    const got = try client.exec(script);
    try testing.expect(!got.get("full").?.bool);
    try testing.expectEqualStrings("Welcome", got.get("new").?.list[0].get("name").?.string);
    client.endInput();
    try client.expectEnd();
}

test "a warm server answers while its browser starts, and the first session waits for that start" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var client: Client = undefined;
    try client.init(.{ .args = &.{"--warm"}, .chromium = "sleep 3\nexec \"$CHROME\" \"$@\"" });
    defer client.deinit();
    try client.waitForStart();
    const start: Io.Clock.Timestamp = .now(io, .awake);
    try client.request("initialize", .{ .protocolVersion = "2025-06-18", .capabilities = struct {}{}, .clientInfo = .{ .name = "test", .version = "1" } });
    _ = try client.receive();
    try client.request("tools/list", struct {}{});
    _ = try client.receive();
    _ = try client.call("discover", .{ .query = "" });
    // One that is not open yet is not in the list.
    try client.expect("session.list()", "[]");
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 2_000);
    try client.expect(
        \\let one = session.open()
        \\let two = session.open()
        \\page.goto({ page: one.page, url: site + "/login.html" })
        \\page.goto({ page: two.page, url: site + "/login.html" })
        \\return [page.eval({ page: one.page, expression: "document.title" }), one.session != two.session, len(session.list())]
    , "[\"login\",true,2]");
    try testing.expect(start.untilNow(io).raw.toMilliseconds() > 2_500);
    try testing.expectEqual(1, (try client.starts()).len);
    client.endInput();
    try client.expectEnd();
}

test "a warm server whose browser does not start goes on, and says why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const none: Options = .{ .args = &.{ "--warm", "--chrome", "/no/such/browser" } };
    const broken: Options = .{ .args = &.{"--warm"}, .chromium = "exit 1" };
    // The second start is the one that the script asks for.
    for ([_]Options{ none, broken }, [_][]const u8{ "BrowserNotFound", "BrowserExited" }, [_]usize{ 0, 3 }) |options, code, starts| {
        var client: Client = undefined;
        try client.init(options);
        defer client.deinit();
        for (0..2) |_| try client.expect("try { session.open(); return \"ok\" } catch e { return e.code }", try std.fmt.allocPrint(client.arena(), "\"{s}\"", .{code}));
        try testing.expectEqual(starts, (try client.starts()).len);
        client.endInput();
        try client.expectEnd();
    }
}

test "a warm server whose browser was killed starts another one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var client: Client = undefined;
    try client.init(.{ .args = &.{"--warm"}, .chromium = "exec \"$CHROME\" \"$@\"" });
    defer client.deinit();
    try client.waitForStart();
    try io.sleep(.fromMilliseconds(2000), .awake);
    try testing.expectEqual(0, std.posix.system.kill((try client.starts())[0], .KILL));
    try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2");
    try testing.expectEqual(2, (try client.starts()).len);
    client.endInput();
    try client.expectEnd();
}

test "a server that is killed leaves no browser, and the next one removes its profile" {
    for ([_][]const []const u8{ &.{"--warm"}, &.{} }) |args| {
        errdefer std.debug.print("{d} arguments\n", .{args.len});
        var client: Client = undefined;
        try client.init(.{ .args = args, .chromium = if (builtin.os.tag == .windows) null else "exec \"$CHROME\" \"$@\"" });
        defer client.deinit();
        try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2");
        try testing.expectEqual(1, try client.countProfiles());
        // Without a chance to do anything about it.
        client.child.kill(io);
        if (builtin.os.tag != .windows) {
            // `kill` only asks, and then the server has cleaned up.
            try testing.expectEqual(0, try client.countProfiles());
            try client.start();
            try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2");
            try testing.expectEqual(0, std.posix.system.kill(client.child.id.?, .KILL));
            _ = try client.child.wait(io);
            for (try client.starts()) |id| try waitUntilGone(id);
        }
        try testing.expectEqual(1, try client.countProfiles());

        try client.start();
        // One that is in use stays.
        try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2");
        var tries: usize = 0;
        while (try client.countProfiles() != 1) : (tries += 1) {
            try testing.expect(tries < 1000);
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2");
        client.endInput();
        try client.expectEnd();
    }
}

/// Nobody waits for the process of a server that was killed but the system.
fn waitUntilGone(id: i32) !void {
    var tries: usize = 0;
    while (std.posix.errno(std.posix.system.kill(id, @fromBackingInt(@intCast(0)))) != .SRCH) : (tries += 1) {
        if (tries == 1000) return error.SomethingStaysBehind;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "a warm server that ends leaves nothing behind" {
    const Moment = enum { hung, asked, starting, unused, used };
    const Reason = enum { input, TERM, INT, HUP };
    for (std.enums.values(Moment)) |moment| for (std.enums.values(Reason)) |reason| {
        errdefer std.debug.print("{t} by {t}\n", .{ moment, reason });
        if (builtin.os.tag == .windows and (reason != .input or moment == .hung or moment == .asked)) continue;
        // The end of the input gives a script ten seconds.
        if (moment == .asked and reason == .input) continue;
        var client: Client = undefined;
        const is_hung = moment == .hung or moment == .asked;
        try client.init(.{ .args = &.{"--warm"}, .chromium = if (builtin.os.tag == .windows) null else if (is_hung) "exec sleep 60" else "exec \"$CHROME\" \"$@\"" });
        defer client.deinit();
        switch (moment) {
            .hung => try client.waitForStart(),
            .asked => {
                try client.waitForStart();
                try client.request("tools/call", .{ .name = "exec", .arguments = .{ .script = "session.open()" } });
                try io.sleep(.fromMilliseconds(300), .awake);
            },
            // Another moment of the start for each reason.
            .starting => if (builtin.os.tag != .windows) {
                try client.waitForStart();
                try io.sleep(.fromMilliseconds(@as(i64, @backingInt(reason)) * 70), .awake);
            },
            .unused => try io.sleep(.fromMilliseconds(1500), .awake),
            .used => try client.expect("page.eval({ page: session.open().page, expression: \"1 + 1\" })", "2"),
        }
        const start: Io.Clock.Timestamp = .now(io, .awake);
        if (builtin.os.tag == .windows or reason == .input) client.endInput() else {
            const signal = std.meta.stringToEnum(std.posix.SIG, @tagName(reason)).?;
            try testing.expectEqual(0, std.posix.system.kill(client.child.id.?, signal));
        }
        try client.expectEnd();
        // A start that is not given up goes on for thirty seconds. The processes of a browser
        // that is killed can take five to leave on a busy machine.
        try testing.expect(start.untilNow(io).raw.toMilliseconds() < 12_000);
    };
}
