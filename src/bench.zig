//! Compares browsers on the same pages.
//!
//! A browser that gives a wrong answer gets no time for that scenario, because it
//! is easy to be fast at the wrong thing. See `docs/bench.md`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const browsers = @import("browser.zig");
const Browser = browsers.Browser;
const connection = @import("connection.zig");
const Page = @import("page.zig").Page;
const probe = @import("probe.zig");
const process_tree = @import("process_tree.zig");
const static_server = @import("static_server.zig");
const milliseconds = @import("websocket.zig").milliseconds;

/// Raised by a change that breaks readers of the JSON.
pub const SCHEMA_VERSION: u32 = 1;
/// With fewer samples the 95th percentile is just the slowest one.
pub const MIN_P95_SAMPLES: usize = 20;
const MAX_SAMPLES: u32 = 10_000;
const POLL_MS: i64 = 25;

pub const Verdict = enum {
    ok,
    /// It did something, but not what it should.
    wrong,
    /// It says that it does not have what the scenario needs.
    unsupported,
    /// It crashed, took too long, or broke in another way.
    failed,
};

// The pages, and what they should come to.

const rows = 200;
const navigate_page = "<!doctype html><title>navigate</title><link rel=stylesheet href=style.css><ul id=list>" ++ repeat("<li class=row>one <b>row</b></li>", rows) ++ "</ul><img src=dot.svg><script src=ready.js></script>";
const script_page =
    \\<!doctype html><title>script</title><script>
    \\function run() {
    \\  let x = 1;
    \\  const kept = [];
    \\  for (let i = 0; i < 3000000; i++) {
    \\    x = (Math.imul(x, 1103515245) + 12345) & 0x7fffffff;
    \\    if (i % 1000 === 0) kept.push(x);
    \\  }
    \\  kept.sort((a, b) => a - b);
    \\  return [x, kept.length, kept[0], kept[kept.length - 1]];
    \\}
    \\</script>
;
const dom_page =
    \\<!doctype html><title>dom</title><div id=root></div><script>
    \\function run() {
    \\  const root = document.getElementById("root");
    \\  for (let i = 0; i < 4000; i++) {
    \\    const row = document.createElement("p");
    \\    row.setAttribute("data-row", i);
    \\    row.textContent = "row " + i;
    \\    root.appendChild(row);
    \\  }
    \\  for (const row of [...root.children]) if (row.getAttribute("data-row") % 2) row.remove();
    \\  for (const row of [...root.children]) root.insertBefore(row, root.firstChild);
    \\  root.firstChild.innerHTML = "<i>first</i>";
    \\  return [root.children.length, root.firstChild.textContent, root.lastChild.textContent, document.querySelectorAll("[data-row$='8']").length];
    \\}
    \\</script>
;
const fetch_page =
    \\<!doctype html><title>fetch</title><script>
    \\async function run() {
    \\  const own = location.search;
    \\  let sum = 0;
    \\  for (let i = 0; i < 5; i++) sum += (await (await fetch("data.json" + own)).json()).value;
    \\  for (const part of await Promise.all([1, 2, 3, 4, 5].map(() => fetch("data.json" + own).then((r) => r.json())))) sum += part.value;
    \\  const old = await new Promise((done, fail) => {
    \\    const request = new XMLHttpRequest();
    \\    request.onload = () => done(JSON.parse(request.responseText).value);
    \\    request.onerror = fail;
    \\    request.open("GET", "data.json" + own);
    \\    request.send();
    \\  });
    \\  const echo = await (await fetch("echo" + own, { method: "POST", body: "sum " + sum })).text();
    \\  return [sum, old, echo];
    \\}
    \\</script>
;
const form_page =
    \\<!doctype html><title>form</title>
    \\<label>Name <input id=name></label> <button id=add>Add</button> <button id=other>Other</button><p id=out></p>
    \\<script>
    \\let count = 0;
    \\document.getElementById("add").addEventListener("click", () => {
    \\  document.getElementById("out").textContent = ++count + " " + document.getElementById("name").value;
    \\});
    \\</script>
;
const picture_page = "<!doctype html><title>picture</title><style>html { background: #0a6cf0 } body { margin: 60px; font: 20px sans-serif }</style>" ++ repeat("<p>The quick brown fox</p>", 20);

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    @setEvalBranchQuota(10 * count);
    comptime var out: []const u8 = "";
    inline for (0..count) |_| out = out ++ text;
    return out;
}

const files = [_]static_server.MemoryFile{
    .{ .path = "navigate.html", .body = navigate_page },
    .{ .path = "style.css", .body = "li { color: #123456; padding: 1px }" },
    .{ .path = "dot.svg", .body = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"><circle cx=\"4\" cy=\"4\" r=\"4\"/></svg>" },
    .{ .path = "ready.js", .body = "document.getElementById('list').dataset.ready = 'yes';" },
    .{ .path = "script.html", .body = script_page },
    .{ .path = "dom.html", .body = dom_page },
    .{ .path = "fetch.html", .body = fetch_page },
    .{ .path = "data.json", .body = "{\"value\":7}" },
    .{ .path = "form.html", .body = form_page },
    .{ .path = "picture.html", .body = picture_page },
};
const echo_path = "/echo";

/// One try of one scenario in one browser.
const Attempt = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    page: *Page,
    server: *static_server.Server,
    /// Goes into the addresses, so that the requests of each try are known.
    number: u32,
    started: ?Io.Timestamp = null,
    elapsed_ns: u64 = 0,
    /// Says what is wrong after `error.WrongValue`.
    detail: []const u8 = "",

    fn start(self: *Attempt) void {
        self.started = .now(self.io, .awake);
    }

    fn stop(self: *Attempt) void {
        self.elapsed_ns = @intCast(self.started.?.durationTo(.now(self.io, .awake)).nanoseconds);
    }

    fn target(self: *Attempt, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}?n={d}", .{ path, self.number });
    }

    fn goTo(self: *Attempt, path: []const u8) !void {
        try self.page.navigate(try self.server.url(self.arena, try self.target(path)));
    }

    fn expect(self: *Attempt, what: []const u8, expected: []const u8, found: []const u8) !void {
        if (std.mem.eql(u8, expected, found)) return;
        self.detail = try std.fmt.allocPrint(self.arena, "{s} is {s} instead of {s}", .{ what, found[0..@min(found.len, 200)], expected });
        return error.WrongValue;
    }

    fn expectValue(self: *Attempt, expression: []const u8, expected: []const u8) !void {
        const found = try self.page.evalJson(expression);
        defer self.gpa.free(found);
        try self.expect(expression, expected, found);
    }

    /// What the page says about its requests has to agree with the server.
    fn expectRequests(self: *Attempt, path: []const u8, count: usize) !void {
        const found = self.server.requestCount(path);
        if (found == count) return;
        self.detail = try std.fmt.allocPrint(self.arena, "the server got {d} requests for {s} instead of {d}", .{ found, path, count });
        return error.WrongValue;
    }

    /// Calls `run()` of the page and takes the time.
    fn timeRun(self: *Attempt, expected: []const u8) !void {
        self.start();
        const found = try self.page.evalJson("run()");
        self.stop();
        defer self.gpa.free(found);
        try self.expect("run()", expected, found);
    }
};

const Scenario = struct {
    name: []const u8,
    description: []const u8,
    run: *const fn (*Attempt) anyerror!void,
};

const scenarios = [_]Scenario{
    .{ .name = "navigate", .description = "load a static page with a style sheet, a picture and a script", .run = runNavigate },
    .{ .name = "script", .description = "three million steps of arithmetic and a sort", .run = runScript },
    .{ .name = "dom", .description = "add, remove, move and find 4000 elements", .run = runDom },
    .{ .name = "fetch", .description = "ten fetches, one XMLHttpRequest and a POST", .run = runFetch },
    .{ .name = "form", .description = "fill a text field by its label and click a button by its role", .run = runForm },
    .{ .name = "screenshot", .description = "a picture of 800 x 600 pixels", .run = runScreenshot },
};

fn runNavigate(attempt: *Attempt) !void {
    const url = try attempt.server.url(attempt.arena, try attempt.target("/navigate.html"));
    attempt.start();
    try attempt.page.navigate(url);
    attempt.stop();
    try attempt.expectValue("[document.title, document.querySelectorAll('li.row').length, document.getElementById('list').dataset.ready]", std.fmt.comptimePrint("[\"navigate\",{d},\"yes\"]", .{rows}));
    try attempt.expectRequests(try attempt.target("/navigate.html"), 1);
    try attempt.expectRequests("/ready.js", 1);
}

fn runScript(attempt: *Attempt) !void {
    try attempt.goTo("/script.html");
    try attempt.timeRun(try expectedScript(attempt.arena));
}

/// The same as `run` in `script_page`.
fn expectedScript(arena: Allocator) ![]const u8 {
    var x: u32 = 1;
    var least: u32 = std.math.maxInt(u32);
    var most: u32 = 0;
    for (0..3_000_000) |index| {
        x = (x *% 1103515245 +% 12345) & 0x7fffffff;
        if (index % 1000 != 0) continue;
        least = @min(least, x);
        most = @max(most, x);
    }
    return std.fmt.allocPrint(arena, "[{d},3000,{d},{d}]", .{ x, least, most });
}

fn runDom(attempt: *Attempt) !void {
    try attempt.goTo("/dom.html");
    try attempt.timeRun("[2000,\"first\",\"row 0\",400]");
}

fn runFetch(attempt: *Attempt) !void {
    try attempt.goTo("/fetch.html");
    try attempt.timeRun("[70,7,\"sum 70\"]");
    try attempt.expectRequests(try attempt.target("/data.json"), 11);
    try attempt.expectRequests(try attempt.target(echo_path), 1);
}

fn runForm(attempt: *Attempt) !void {
    try attempt.goTo("/form.html");
    attempt.start();
    try attempt.page.getByLabel("Name", .{}).fill("loupe", .{});
    try attempt.page.getByRole("button", .{ .name = "Add" }).click(.{});
    attempt.stop();
    try attempt.expectValue("document.getElementById('out').textContent", "\"1 loupe\"");
}

fn runScreenshot(attempt: *Attempt) !void {
    try attempt.page.setViewport(800, 600, 1);
    try attempt.goTo("/picture.html");
    attempt.start();
    const png = try attempt.page.screenshotPng();
    attempt.stop();
    defer attempt.gpa.free(png);
    const picture = try readPng(attempt.gpa, png, 800, 600) orelse {
        attempt.detail = "the picture is not a complete PNG file";
        return error.WrongValue;
    };
    if (picture.width != 800 or picture.height != 600) {
        attempt.detail = try std.fmt.allocPrint(attempt.arena, "the picture has {d} x {d} pixels instead of 800 x 600", .{ picture.width, picture.height });
        return error.WrongValue;
    }
    // Browsers may round colors a little on the way.
    for (picture.pixel, [3]u8{ 0x0a, 0x6c, 0xf0 }) |found, expected| if (@max(found, expected) - @min(found, expected) > 4) {
        attempt.detail = try std.fmt.allocPrint(attempt.arena, "the first pixel is {x} instead of 0a6cf0", .{&picture.pixel});
        return error.WrongValue;
    };
}

const Picture = struct {
    width: u32,
    height: u32,
    /// The first one, which is not read when the size is another one than wanted.
    pixel: [3]u8 = @splat(0),
};

/// Reads all of a picture with 8 bits for each color, so that a browser gets no time
/// for one that it did not finish. Null for a file with anything wrong in it. No more
/// is unpacked than a picture of the wanted size has, whatever the file says.
fn readPng(gpa: Allocator, png: []const u8, width: u32, height: u32) Allocator.Error!?Picture {
    const signature = "\x89PNG\r\n\x1a\n";
    if (!std.mem.startsWith(u8, png, signature)) return null;
    var rest = png[signature.len..];
    const header = nextChunk(&rest) orelse return null;
    if (!std.mem.eql(u8, &header.kind, "IHDR") or header.data.len != 13) return null;
    // One value for each of red, green and blue, and maybe one more for alpha.
    const channels: usize = switch (header.data[9]) {
        2 => 3,
        6 => 4,
        else => return null,
    };
    // The only ways to pack and to filter that there are, and not interlaced.
    if (header.data[8] != 8 or !std.mem.eql(u8, header.data[10..13], &.{ 0, 0, 0 })) return null;
    var picture: Picture = .{ .width = std.mem.readInt(u32, header.data[0..4], .big), .height = std.mem.readInt(u32, header.data[4..8], .big) };

    // The data may be cut into chunks anywhere, but with nothing else in between.
    var packed_rows: std.ArrayList(u8) = .empty;
    defer packed_rows.deinit(gpa);
    var place: enum { before, within, after } = .before;
    while (true) {
        const chunk = nextChunk(&rest) orelse return null;
        if (std.mem.eql(u8, &chunk.kind, "IDAT")) {
            if (place == .after) return null;
            place = .within;
            try packed_rows.appendSlice(gpa, chunk.data);
            continue;
        }
        if (place == .within) place = .after;
        if (std.mem.eql(u8, &chunk.kind, "IEND")) {
            if (place != .after or chunk.data.len > 0 or rest.len > 0) return null;
            break;
        }
        // A small first letter says that a picture can be read without knowing the chunk.
        const is_palette = std.mem.eql(u8, &chunk.kind, "PLTE") and place == .before;
        if (std.ascii.isUpper(chunk.kind[0]) and !is_palette) return null;
    }
    if (picture.width != width or picture.height != height) return picture;

    // What comes after the rows is their checksum.
    if (packed_rows.items.len < 6 or std.mem.readInt(u16, packed_rows.items[0..2], .big) % 31 != 0) return null;
    const row = try gpa.alloc(u8, 1 + channels * width);
    defer gpa.free(row);
    var input: Io.Reader = .fixed(packed_rows.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    var sum: std.hash.Adler32 = .{};
    for (0..height) |index| {
        inflate.reader.readSliceAll(row) catch return null;
        // The first byte says how the row is filtered, in one of five ways. None of them
        // changes the first pixel.
        if (row[0] > 4) return null;
        if (index == 0) picture.pixel = row[1..4].*;
        sum.update(row);
    }
    if (inflate.reader.takeByte()) |_| return null else |err| if (err != error.EndOfStream) return null;
    if (input.bufferedLen() > 0 or sum.adler != std.mem.readInt(u32, packed_rows.items[packed_rows.items.len - 4 ..][0..4], .big)) return null;
    return picture;
}

const Chunk = struct { kind: [4]u8, data: []const u8 };

/// Takes a chunk off `rest`, or gives null if it is not whole.
fn nextChunk(rest: *[]const u8) ?Chunk {
    const text = rest.*;
    if (text.len < 12) return null;
    const len = std.mem.readInt(u32, text[0..4], .big);
    if (len > text.len - 12) return null;
    // The checksum is about the name and the data.
    if (std.hash.Crc32.hash(text[4..][0 .. 4 + len]) != std.mem.readInt(u32, text[8 + len ..][0..4], .big)) return null;
    const kind = text[4..8].*;
    for (kind) |letter| if (!std.ascii.isAlphabetic(letter)) return null;
    rest.* = text[12 + len ..];
    return .{ .kind = kind, .data = text[8..][0..len] };
}

/// Where a browser comes from.
const Source = union(enum) {
    /// Started like Chromium, with these arguments after its own.
    launch: []const []const u8,
    /// Started with just these arguments, where `{port}` is a free port.
    template: []const []const u8,
    /// Already runs there.
    attach: []const u8,
};

const Contender = struct {
    name: []const u8,
    source: Source,
    /// Process to measure.
    pid: ?i32 = null,
    product: []const u8 = "",
    /// Null after it has failed, until it is needed again.
    browser: ?*Browser = null,
    child: ?std.process.Child = null,
    start_error: ?anyerror = null,

    fn open(self: *Contender, bench: *Bench) !*Browser {
        if (self.browser) |browser| return browser;
        // One that did not start once is not waited for again.
        if (self.start_error) |err| return err;
        return self.openNow(bench) catch |err| {
            self.start_error = err;
            self.close(bench);
            return err;
        };
    }

    fn openNow(self: *Contender, bench: *Bench) !*Browser {
        const browser = try bench.gpa.create(Browser);
        errdefer bench.gpa.destroy(browser);
        const options = &bench.options;
        switch (self.source) {
            .launch => |argv| {
                browser.* = try .launch(bench.gpa, bench.io, bench.environ_map, .{ .executable = argv[0], .extra_args = argv[1..], .has_no_sandbox = options.has_no_sandbox, .transport = options.transport, .timeout_ms = options.timeout_ms, .log = bench.log });
                if (builtin.os.tag != .windows) self.pid = browser.process.id;
            },
            .template => |argv| browser.* = try self.start(bench, argv),
            .attach => |address| browser.* = try .connectOverCDP(bench.gpa, bench.io, address, .{ .timeout_ms = options.timeout_ms }),
        }
        self.browser = browser;
        const version = browser.control.call(bench.arena, "Browser.getVersion", struct {}{}, milliseconds(bench.io, options.timeout_ms), {}) catch null;
        if (connection.string(connection.member(version, "product"))) |product| self.product = product;
        return browser;
    }

    /// Starts a program that is no Chromium, and connects as soon as it listens.
    fn start(self: *Contender, bench: *Bench, template: []const []const u8) !Browser {
        const port = try std.fmt.allocPrint(bench.arena, "{d}", .{try freePort(bench.io)});
        const argv = try bench.arena.alloc([]const u8, template.len);
        for (argv, template) |*own, arg| own.* = try std.mem.replaceOwned(u8, bench.arena, arg, "{port}", port);
        self.child = try std.process.spawn(bench.io, .{ .argv = argv, .environ_map = bench.environ_map, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        if (builtin.os.tag != .windows) self.pid = self.child.?.id;
        const address = try std.mem.concat(bench.arena, u8, &.{ "http://127.0.0.1:", port });
        const timeout = milliseconds(bench.io, bench.options.timeout_ms);
        while (true) {
            const failure = if (Browser.connectOverCDP(bench.gpa, bench.io, address, .{ .timeout_ms = bench.options.timeout_ms })) |browser| return browser else |err| err;
            if (failure == error.OutOfMemory or failure == error.Canceled) return failure;
            if (timeout.toDurationFromNow(bench.io).?.raw.nanoseconds <= 0) return failure;
            try bench.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
    }

    fn close(self: *Contender, bench: *Bench) void {
        if (self.browser) |browser| {
            browser.deinit();
            bench.gpa.destroy(browser);
        }
        self.browser = null;
        if (self.child) |*child| {
            if (builtin.os.tag != .windows) if (child.id) |id| {
                _ = std.posix.system.kill(id, .KILL);
            };
            child.kill(bench.io);
        }
        self.child = null;
        if (self.source != .attach) self.pid = null;
    }

    fn measure(self: *const Contender, bench: *Bench) !?process_tree.Usage {
        return process_tree.measure(bench.gpa, bench.io, self.pid orelse return null);
    }
};

fn freePort(io: Io) !u16 {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

/// What is known about one browser in one scenario.
const Tally = struct {
    verdict: ?Verdict = null,
    detail: []const u8 = "",
    /// The browser refused because it does not have the method.
    is_unknown: bool = false,
    times: std.ArrayList(u64) = .empty,
    first: ?process_tree.Usage = null,
    last: ?process_tree.Usage = null,
    rss_bytes: ?u64 = null,
    pss_bytes: ?u64 = null,

    fn add(self: *Tally, arena: Allocator, elapsed_ns: u64, used: ?process_tree.Usage) !void {
        try self.times.append(arena, elapsed_ns);
        self.last = used;
        const own = used orelse return;
        if (own.rss_bytes) |bytes| self.rss_bytes = @max(self.rss_bytes orelse 0, bytes);
        if (own.pss_bytes) |bytes| self.pss_bytes = @max(self.pss_bytes orelse 0, bytes);
    }

    fn cpuNs(self: *const Tally) ?u64 {
        const before = (self.first orelse return null).cpu_ns orelse return null;
        const after = (self.last orelse return null).cpu_ns orelse return null;
        return (after -| before) / self.times.items.len;
    }
};

pub const Options = struct {
    samples: u32 = 20,
    /// Rounds before those that count. They have to be right as well.
    warmups: u32 = 2,
    seed: u64 = 1,
    timeout_ms: u32 = 30_000,
    has_no_sandbox: bool = false,
    /// For browsers that are started like Chromium.
    transport: @FieldType(browsers.Options, "transport") = .websocket,
    /// Only these, or all if it is empty.
    scenarios: []const []const u8 = &.{},
};

/// The names are those of the JSON. Null is what was not measured.
pub const Report = struct {
    schemaVersion: u32 = SCHEMA_VERSION,
    loupeVersion: []const u8,
    host: Host,
    options: struct { samples: u32, warmups: u32, seed: u64, timeoutMs: u32, transport: []const u8 },
    percentileMethod: []const u8 = "nearest-rank",
    browsers: []const BrowserInfo,
    scenarios: []const ScenarioResult,
    comparisons: []const Comparison,

    pub const Host = struct { name: ?[]const u8, os: []const u8, release: ?[]const u8, arch: []const u8, cpus: ?usize };
    pub const BrowserInfo = struct { name: []const u8, kind: []const u8, product: ?[]const u8 };
    pub const ScenarioResult = struct { name: []const u8, description: []const u8, results: []const Result };
    pub const Result = struct {
        browser: []const u8,
        verdict: Verdict,
        detail: []const u8,
        samples: usize,
        /// In the order they were taken. All times are null unless the verdict is `ok`.
        timesMs: ?[]const f64 = null,
        minMs: ?f64 = null,
        p50Ms: ?f64 = null,
        p95Ms: ?f64 = null,
        isP95Reliable: bool = false,
        cpuMsPerSample: ?f64 = null,
        peakRssBytes: ?u64 = null,
        peakPssBytes: ?u64 = null,
    };
    /// Only for scenarios that both browsers pass.
    pub const Comparison = struct { scenario: []const u8, baseline: []const u8, browser: []const u8, p50Ratio: f64 };
};

const Bench = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ_map: *const Environ.Map,
    log: *Io.Writer,
    options: Options,
    contenders: []Contender,
    server: *static_server.Server,
    attempts: u32 = 0,

    fn run(self: *Bench) !Report {
        var chosen: std.ArrayList(*const Scenario) = .empty;
        for (&scenarios) |*scenario| if (isChosen(self.options.scenarios, scenario.name)) try chosen.append(self.arena, scenario);
        const results = try self.arena.alloc(Report.ScenarioResult, chosen.items.len);
        var comparisons: std.ArrayList(Report.Comparison) = .empty;
        for (results, chosen.items) |*own, scenario| {
            const tallies = try self.runScenario(scenario);
            const list = try self.arena.alloc(Report.Result, tallies.len);
            for (list, tallies, self.contenders) |*result, *tally, *contender| result.* = try summarize(self.arena, contender.name, tally);
            own.* = .{ .name = scenario.name, .description = scenario.description, .results = list };
            try compare(self.arena, &comparisons, own);
        }
        const infos = try self.arena.alloc(Report.BrowserInfo, self.contenders.len);
        for (infos, self.contenders) |*info, *contender| info.* = .{
            .name = contender.name,
            .kind = @tagName(contender.source),
            .product = if (contender.product.len > 0) contender.product else null,
        };
        const options = &self.options;
        return .{
            .loupeVersion = @import("root.zig").version,
            .host = try describeHost(self.arena),
            .options = .{ .samples = options.samples, .warmups = options.warmups, .seed = options.seed, .timeoutMs = options.timeout_ms, .transport = @tagName(options.transport) },
            .browsers = infos,
            .scenarios = results,
            .comparisons = comparisons.items,
        };
    }

    fn runScenario(self: *Bench, scenario: *const Scenario) ![]Tally {
        const tallies = try self.arena.alloc(Tally, self.contenders.len);
        @memset(tallies, .{});
        const order = try self.arena.alloc(usize, self.contenders.len);
        for (0..self.options.warmups + self.options.samples) |round| {
            try self.log.print("\r{s} {d}/{d}   ", .{ scenario.name, round + 1, self.options.warmups + self.options.samples });
            orderOf(order, self.options.seed, round);
            for (order) |index| {
                const tally = &tallies[index];
                const contender = &self.contenders[index];
                if (tally.verdict != null) continue;
                self.sample(scenario, contender, tally, round >= self.options.warmups) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory) return err;
                    tally.verdict = verdictOf(err, tally.is_unknown);
                    if (tally.detail.len == 0) tally.detail = @errorName(err);
                    // The next scenario starts with a new one.
                    if (tally.verdict == .failed) contender.close(self);
                };
            }
        }
        for (tallies) |*tally| if (tally.verdict == null) {
            tally.verdict = .ok;
        };
        try self.log.writeAll("\n");
        return tallies;
    }

    /// Runs the scenario once, in a page of its own.
    fn sample(self: *Bench, scenario: *const Scenario, contender: *Contender, tally: *Tally, is_counted: bool) !void {
        const browser = contender.open(self) catch |err| {
            tally.detail = try std.fmt.allocPrint(self.arena, "cannot be used: {t}", .{err});
            return err;
        };
        if (is_counted and tally.times.items.len == 0) tally.first = try contender.measure(self);
        var page = browser.openPage() catch |err| {
            tally.is_unknown = err == error.BrowserRefused and probe.isUnknown(null, browser.control.root.problem_code, browser.problem());
            tally.detail = try std.fmt.allocPrint(self.arena, "cannot open a page: {t} {s}", .{ err, browser.problem() });
            return err;
        };
        defer page.deinit();
        self.attempts += 1;
        self.server.clearRequests();
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        var attempt: Attempt = .{ .gpa = self.gpa, .arena = scratch.allocator(), .io = self.io, .page = &page, .server = self.server, .number = self.attempts };
        scenario.run(&attempt) catch |err| {
            tally.is_unknown = err == error.BrowserRefused and probe.isUnknown(null, page.session.problem_code, page.problem());
            tally.detail = if (err == error.WrongValue) try self.arena.dupe(u8, attempt.detail) else try std.fmt.allocPrint(self.arena, "{t} {s}", .{ err, page.problem() });
            return err;
        };
        if (is_counted) try tally.add(self.arena, attempt.elapsed_ns, try contender.measure(self));
    }
};

fn isChosen(names: []const []const u8, name: []const u8) bool {
    if (names.len == 0) return true;
    return for (names) |own| {
        if (std.mem.eql(u8, own, name)) break true;
    } else false;
}

fn verdictOf(err: anyerror, is_unknown: bool) Verdict {
    if (is_unknown) return .unsupported;
    return if (err == error.WrongValue) .wrong else .failed;
}

/// The order of the browsers in a round. The seed shuffles them once. Then every
/// second round is the one before it backwards, and each pair starts one browser
/// later, so that two of them go ABBA. After twice as many rounds as there are
/// browsers, each one had each place twice.
fn orderOf(order: []usize, seed: u64, round: usize) void {
    const count = order.len;
    for (order, 0..) |*own, index| own.* = index;
    var random: std.Random.DefaultPrng = .init(seed);
    random.random().shuffle(usize, order);
    std.mem.rotate(usize, order, round / 2 % count);
    if (round % 2 == 1) std.mem.reverse(usize, order);
}

/// The nearest rank: the smallest sample that `percent` of all samples do not
/// exceed. It is always one that was really taken.
fn percentile(sorted: []const u64, percent: usize) u64 {
    std.debug.assert(sorted.len > 0 and percent > 0 and percent <= 100);
    return sorted[(sorted.len * percent + 99) / 100 - 1];
}

fn toMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn summarize(arena: Allocator, name: []const u8, tally: *const Tally) Allocator.Error!Report.Result {
    var result: Report.Result = .{ .browser = name, .verdict = tally.verdict.?, .detail = tally.detail, .samples = tally.times.items.len };
    if (result.verdict != .ok or tally.times.items.len == 0) return result;
    const times = try arena.alloc(f64, tally.times.items.len);
    for (times, tally.times.items) |*own, ns| own.* = toMs(ns);
    const sorted = try arena.dupe(u64, tally.times.items);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    result.timesMs = times;
    result.minMs = toMs(sorted[0]);
    result.p50Ms = toMs(percentile(sorted, 50));
    result.p95Ms = toMs(percentile(sorted, 95));
    result.isP95Reliable = sorted.len >= MIN_P95_SAMPLES;
    result.cpuMsPerSample = if (tally.cpuNs()) |ns| toMs(ns) else null;
    result.peakRssBytes = tally.rss_bytes;
    result.peakPssBytes = tally.pss_bytes;
    return result;
}

/// Adds how each browser does against the first one.
fn compare(arena: Allocator, out: *std.ArrayList(Report.Comparison), scenario: *const Report.ScenarioResult) Allocator.Error!void {
    const baseline = &scenario.results[0];
    const base = baseline.p50Ms orelse return;
    if (base == 0) return;
    for (scenario.results[1..]) |*result| {
        const own = result.p50Ms orelse continue;
        try out.append(arena, .{ .scenario = scenario.name, .baseline = baseline.browser, .browser = result.browser, .p50Ratio = own / base });
    }
}

fn describeHost(arena: Allocator) !Report.Host {
    var host: Report.Host = .{ .name = null, .os = @tagName(builtin.os.tag), .release = null, .arch = @tagName(builtin.cpu.arch), .cpus = std.Thread.getCpuCount() catch null };
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const names = std.posix.uname();
        host.name = try arena.dupe(u8, std.mem.sliceTo(&names.nodename, 0));
        host.release = try arena.dupe(u8, std.mem.sliceTo(&names.release, 0));
    }
    return host;
}

fn cell(arena: Allocator, value: ?f64, unit: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d:.2}{s}", .{ value orelse return "n/a", unit });
}

fn megabytes(bytes: ?u64) ?f64 {
    return @as(f64, @floatFromInt(bytes orelse return null)) / (1024 * 1024);
}

pub fn writeTable(arena: Allocator, report: *const Report, out: *Io.Writer) !void {
    const host = &report.host;
    try out.print("loupe {s} on {s} ({s} {s}, {s})\n", .{ report.loupeVersion, host.name orelse "this host", host.os, host.release orelse "", host.arch });
    for (report.browsers) |browser| try out.print("  {s}: {s}\n", .{ browser.name, browser.product orelse "unknown version" });
    try out.print("{d} samples after {d} warmups, seed {d}\n", .{ report.options.samples, report.options.warmups, report.options.seed });
    for (report.scenarios) |scenario| {
        try out.print("\n{s}: {s}\n  {s: <20} {s: <12} {s: >10} {s: >10} {s: >11} {s: >10} {s: >10} {s: >10} {s: >8}\n", .{ scenario.name, scenario.description, "", "verdict", "min", "p50", "p95", "cpu", "rss", "pss", "p50 x" });
        for (scenario.results) |result| {
            try out.print("  {s: <20} {t: <12}", .{ result.browser, result.verdict });
            if (result.verdict != .ok) {
                try out.print(" {s}\n", .{result.detail});
                continue;
            }
            const ratio: ?f64 = for (report.comparisons) |own| {
                if (std.mem.eql(u8, own.scenario, scenario.name) and std.mem.eql(u8, own.browser, result.browser)) break own.p50Ratio;
            } else null;
            const p95 = try std.mem.concat(arena, u8, &.{ try cell(arena, result.p95Ms, " ms"), if (result.isP95Reliable) "" else "?" });
            try out.print(" {s: >10} {s: >10} {s: >11} {s: >10} {s: >10} {s: >10} {s: >8}\n", .{
                try cell(arena, result.minMs, " ms"),
                try cell(arena, result.p50Ms, " ms"),
                p95,
                try cell(arena, result.cpuMsPerSample, " ms"),
                try cell(arena, megabytes(result.peakRssBytes), " MB"),
                try cell(arena, megabytes(result.peakPssBytes), " MB"),
                if (ratio) |own| try std.fmt.allocPrint(arena, "{d:.2}", .{own}) else "",
            });
        }
    }
    try out.writeAll("\nrss counts memory that processes share once for each of them, and pss does not.\n");
    if (report.options.samples < MIN_P95_SAMPLES) try out.print("p95 with a ? comes from fewer than {d} samples, and says little.\n", .{MIN_P95_SAMPLES});
}

pub const usage =
    \\loupe bench --browser NAME=WHAT [--browser NAME=WHAT ...] [options]
    \\
    \\WHAT is one of
    \\  /path/to/chrome[,arg...]             started like Chromium
    \\  /path/to/other,arg,{port}[,arg...]   started with just these arguments, on a free port
    \\  http://127.0.0.1:9222                already running
    \\A comma that belongs to an argument is written as \,
    \\
    \\  --pid NAME=PID      process to measure, for a browser that is already running
    \\  --samples N         20 by default
    \\  --warmups N         2 by default
    \\  --seed N            for the order of the browsers, 1 by default
    \\  --scenario NAME     run only this one, can be repeated
    \\  --timeout MS        limit for each step, 30000 by default
    \\  --transport HOW     websocket or pipe, for browsers that are started like Chromium
    \\  --no-sandbox        needed as root and in some containers
    \\  --json FILE         write the report there too
    \\
;

const Command = struct {
    options: Options = .{},
    contenders: []Contender = &.{},
    json_path: ?[]const u8 = null,
};

/// Null and a `problem` when they make no sense.
fn parseArgs(arena: Allocator, args: []const [:0]const u8, problem: *[]const u8) Allocator.Error!?Command {
    var command: Command = .{};
    var contenders: std.ArrayList(Contender) = .empty;
    var chosen: std.ArrayList([]const u8) = .empty;
    var pids: std.ArrayList(struct { []const u8, i32 }) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        problem.* = arg;
        if (std.mem.eql(u8, arg, "--no-sandbox")) {
            command.options.has_no_sandbox = true;
            continue;
        }
        const name = std.meta.stringToEnum(enum { @"--browser", @"--pid", @"--samples", @"--warmups", @"--seed", @"--scenario", @"--timeout", @"--transport", @"--json" }, arg) orelse return null;
        index += 1;
        if (index == args.len) return null;
        const value = args[index];
        problem.* = try std.mem.join(arena, " ", &.{ arg, value });
        switch (name) {
            .@"--browser" => {
                const own, const what = std.mem.cutScalar(u8, value, '=') orelse return null;
                if (own.len == 0 or what.len == 0) return null;
                for (contenders.items) |other| if (std.mem.eql(u8, other.name, own)) return null;
                try contenders.append(arena, .{ .name = own, .source = try parseSource(arena, what) });
            },
            .@"--pid" => {
                const own, const text = std.mem.cutScalar(u8, value, '=') orelse return null;
                const pid = std.fmt.parseInt(i32, text, 10) catch return null;
                if (pid <= 0) return null;
                try pids.append(arena, .{ own, pid });
            },
            .@"--samples" => command.options.samples = parseCount(value, 1) orelse return null,
            .@"--warmups" => command.options.warmups = parseCount(value, 0) orelse return null,
            .@"--seed" => command.options.seed = std.fmt.parseInt(u64, value, 10) catch return null,
            .@"--scenario" => {
                for (scenarios) |scenario| {
                    if (std.mem.eql(u8, scenario.name, value)) break;
                } else return null;
                try chosen.append(arena, value);
            },
            .@"--timeout" => {
                command.options.timeout_ms = std.fmt.parseInt(u32, value, 10) catch return null;
                if (command.options.timeout_ms == 0) return null;
            },
            .@"--transport" => command.options.transport = std.meta.stringToEnum(@TypeOf(command.options.transport), value) orelse return null,
            .@"--json" => command.json_path = value,
        }
    }
    problem.* = "at least one --browser is needed";
    if (contenders.items.len == 0) return null;
    for (pids.items) |own| {
        problem.* = try std.fmt.allocPrint(arena, "--pid {s}: only for a browser that is already running", .{own[0]});
        const contender = for (contenders.items) |*other| {
            if (std.mem.eql(u8, other.name, own[0])) break other;
        } else return null;
        if (contender.source != .attach) return null;
        contender.pid = own[1];
    }
    command.contenders = contenders.items;
    command.options.scenarios = chosen.items;
    return command;
}

fn parseCount(text: []const u8, least: u32) ?u32 {
    const count = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (count >= least and count <= MAX_SAMPLES) count else null;
}

fn parseSource(arena: Allocator, text: []const u8) Allocator.Error!Source {
    if (std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "ws://")) return .{ .attach = text };
    var argv: std.ArrayList([]const u8) = .empty;
    var arg: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] == '\\' and index + 1 < text.len and text[index + 1] == ',') {
            index += 1;
        } else if (text[index] == ',') {
            try argv.append(arena, try arg.toOwnedSlice(arena));
            continue;
        }
        try arg.append(arena, text[index]);
    }
    try argv.append(arena, arg.items);
    const has_port = for (argv.items[1..]) |own| {
        if (std.mem.find(u8, own, "{port}") != null) break true;
    } else false;
    return if (has_port) .{ .template = argv.items } else .{ .launch = argv.items };
}

/// Runs all scenarios. The report lives in `arena`.
fn runCommand(gpa: Allocator, arena: Allocator, io: Io, environ_map: *const Environ.Map, command: *const Command, log: *Io.Writer) !Report {
    const server = try static_server.Server.start(gpa, io, .{ .files = &files, .echo_path = echo_path });
    defer server.deinit();
    var bench: Bench = .{ .gpa = gpa, .arena = arena, .io = io, .environ_map = environ_map, .log = log, .options = command.options, .contenders = command.contenders, .server = server };
    defer for (bench.contenders) |*contender| contender.close(&bench);
    return bench.run();
}

/// `loupe bench`. Returns the status to exit with.
pub fn main(gpa: Allocator, io: Io, environ_map: *const Environ.Map, args: []const [:0]const u8, out: *Io.Writer, log: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const command = try parseArgs(arena, args, &problem) orelse {
        try log.print("loupe bench: {s}\n{s}", .{ problem, usage });
        try log.flush();
        return 2;
    };
    const report = try runCommand(gpa, arena, io, environ_map, &command, log);
    if (command.json_path) |path| {
        const text = try std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    }
    try writeTable(arena, &report, out);
    try out.flush();
    return 0;
}

const testing = std.testing;

test {
    _ = process_tree;
}

test "the nearest rank is one of the samples" {
    try testing.expectEqual(7, percentile(&.{7}, 50));
    try testing.expectEqual(7, percentile(&.{7}, 95));
    try testing.expectEqual(1, percentile(&.{ 1, 2 }, 50));
    try testing.expectEqual(2, percentile(&.{ 1, 2, 3 }, 50));
    try testing.expectEqual(20, percentile(&.{ 15, 20, 35, 40, 50 }, 30));
    var many: [40]u64 = undefined;
    for (&many, 1..) |*own, index| own.* = index;
    try testing.expectEqual(20, percentile(&many, 50));
    try testing.expectEqual(38, percentile(&many, 95));
    try testing.expectEqual(19, percentile(many[0..20], 95));
    try testing.expectEqual(40, percentile(&many, 100));
}

test "no browser goes first more often than another" {
    for (1..6) |count| for (0..5) |seed| {
        var places: [5][5]usize = @splat(@splat(0));
        var order: [5]usize = undefined;
        for (0..2 * count) |round| {
            orderOf(order[0..count], seed, round);
            for (order[0..count], 0..) |index, place| places[index][place] += 1;
        }
        for (places[0..count]) |row| for (row[0..count]) |times| try testing.expectEqual(2, times);
    };
    var rounds: [4][2]usize = undefined;
    for (&rounds, 0..) |*own, round| orderOf(own, 7, round);
    const a = rounds[0][0];
    const b = rounds[0][1];
    for (rounds, [4][2]usize{ .{ a, b }, .{ b, a }, .{ b, a }, .{ a, b } }) |own, expected| try testing.expectEqual(expected, own);
}

test "only a browser that is right gets a time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tallies: [4]Tally = @splat(.{});
    for (&tallies, [_]Verdict{ .ok, .ok, .wrong, .unsupported }, 1..) |*tally, verdict, factor| {
        for ([_]u64{ 3, 1, 2 }) |ms| try tally.add(arena, factor * ms * std.time.ns_per_ms, .{ .processes = 1, .rss_bytes = 100 * ms });
        tally.verdict = verdict;
    }
    var results: [4]Report.Result = undefined;
    for (&results, &tallies, [_][]const u8{ "a", "b", "c", "d" }) |*result, *tally, name| result.* = try summarize(arena, name, tally);
    try testing.expectEqual(2.0, results[0].p50Ms.?);
    try testing.expectEqual(1.0, results[0].minMs.?);
    try testing.expectEqual(3.0, results[0].timesMs.?[0]);
    try testing.expectEqual(300, results[0].peakRssBytes.?);
    try testing.expectEqual(null, results[0].peakPssBytes);
    try testing.expectEqual(null, results[0].cpuMsPerSample);
    try testing.expect(!results[0].isP95Reliable);
    for (results[2..]) |result| {
        try testing.expectEqual(null, result.timesMs);
        try testing.expectEqual(null, result.p50Ms);
        try testing.expectEqual(null, result.peakRssBytes);
    }
    var comparisons: std.ArrayList(Report.Comparison) = .empty;
    try compare(arena, &comparisons, &.{ .name = "x", .description = "", .results = &results });
    try testing.expectEqual(1, comparisons.items.len);
    try testing.expectEqualDeep(Report.Comparison{ .scenario = "x", .baseline = "a", .browser = "b", .p50Ratio = 2 }, comparisons.items[0]);
    // Without a baseline there is nothing to compare with.
    std.mem.swap(Report.Result, &results[0], &results[2]);
    comparisons.items.len = 0;
    try compare(arena, &comparisons, &.{ .name = "x", .description = "", .results = &results });
    try testing.expectEqual(0, comparisons.items.len);
}

test "a value or a request that is not as expected is wrong" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const server = try static_server.Server.start(testing.allocator, testing.io, .{ .files = &files, .echo_path = echo_path });
    defer server.deinit();
    var attempt: Attempt = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .io = testing.io, .page = undefined, .server = server, .number = 7 };
    try testing.expectEqualStrings("/echo?n=7", try attempt.target(echo_path));
    try attempt.expect("run()", "[1]", "[1]");
    try testing.expectError(error.WrongValue, attempt.expect("run()", "[1]", "[2]"));
    try testing.expectEqualStrings("run() is [2] instead of [1]", attempt.detail);
    try attempt.expectRequests("/echo?n=7", 0);
    try testing.expectError(error.WrongValue, attempt.expectRequests("/echo?n=7", 1));
    try testing.expectEqualStrings("the server got 0 requests for /echo?n=7 instead of 1", attempt.detail);
}

test "a failure becomes a verdict" {
    for ([_]struct { anyerror, bool, Verdict }{
        .{ error.WrongValue, false, .wrong },
        .{ error.BrowserRefused, true, .unsupported },
        .{ error.BrowserRefused, false, .failed },
        .{ error.PageCrashed, false, .failed },
        .{ error.Timeout, false, .failed },
    }) |case| try testing.expectEqual(case[2], verdictOf(case[0], case[1]));
}

test "CPU time is shared among the samples, and is not made up" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tally: Tally = .{ .first = .{ .processes = 1, .cpu_ns = 100 } };
    try tally.add(arena_state.allocator(), 1, .{ .processes = 1, .cpu_ns = 150 });
    try tally.add(arena_state.allocator(), 1, .{ .processes = 1, .cpu_ns = 300 });
    try testing.expectEqual(100, tally.cpuNs().?);
    try tally.add(arena_state.allocator(), 1, null);
    try testing.expectEqual(null, tally.cpuNs());
}

test "browsers are named in three ways" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const command = (try parseArgs(arena, &.{
        "--browser",  "one=/bin/chrome,--window-size=1\\,2,--flag", "--browser", "two=/bin/lightpanda,serve,--port,{port}",
        "--browser",  "three=http://127.0.0.1:9222",                "--pid",     "three=12",
        "--scenario", "dom",                                        "--samples", "5",
        "--warmups",  "0",                                          "--json",    "out.json",
    }, &problem)).?;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/chrome", "--window-size=1,2", "--flag" }), command.contenders[0].source.launch);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/lightpanda", "serve", "--port", "{port}" }), command.contenders[1].source.template);
    try testing.expectEqualStrings("http://127.0.0.1:9222", command.contenders[2].source.attach);
    try testing.expectEqual(12, command.contenders[2].pid.?);
    try testing.expectEqual(5, command.options.samples);
    try testing.expectEqual(0, command.options.warmups);
    try testing.expectEqualStrings("out.json", command.json_path.?);
    try testing.expect(isChosen(command.options.scenarios, "dom") and !isChosen(command.options.scenarios, "fetch"));
    for ([_][]const [:0]const u8{
        &.{},
        &.{"--browser"},
        &.{ "--browser", "/bin/chrome" },
        &.{ "--browser", "a=/b", "--browser", "a=/c" },
        &.{ "--browser", "a=/b", "--samples", "0" },
        &.{ "--browser", "a=/b", "--scenario", "fly" },
        &.{ "--browser", "a=/b", "--pid", "a=12" },
        &.{ "--browser", "a=http://127.0.0.1:1", "--pid", "b=12" },
        &.{ "--browser", "a=/b", "--transport", "tcp" },
        &.{ "--browser", "a=/b", "--fast" },
    }) |args| try testing.expectEqual(null, try parseArgs(arena, args, &problem));
}

/// Writes pictures, right ones and others. Their data is stored without compression.
const Painter = struct {
    arena: Allocator,

    fn chunk(self: Painter, kind: *const [4]u8, data: []const u8) ![]const u8 {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(data.len), .big);
        const named = try std.mem.concat(self.arena, u8, &.{ kind, data });
        var sum: [4]u8 = undefined;
        std.mem.writeInt(u32, &sum, std.hash.Crc32.hash(named), .big);
        return std.mem.concat(self.arena, u8, &.{ &len, named, &sum });
    }

    fn head(self: Painter, width: u32, height: u32, rest: [5]u8) ![]const u8 {
        var data: [13]u8 = undefined;
        std.mem.writeInt(u32, data[0..4], width, .big);
        std.mem.writeInt(u32, data[4..8], height, .big);
        data[8..].* = rest;
        return self.chunk("IHDR", &data);
    }

    /// `pixels` in one block, with their checksum.
    fn pack(self: Painter, pixels: []const u8) ![]const u8 {
        var sizes: [4]u8 = undefined;
        std.mem.writeInt(u16, sizes[0..2], @intCast(pixels.len), .little);
        std.mem.writeInt(u16, sizes[2..4], ~@as(u16, @intCast(pixels.len)), .little);
        var sum: [4]u8 = undefined;
        std.mem.writeInt(u32, &sum, std.hash.Adler32.hash(pixels), .big);
        return std.mem.concat(self.arena, u8, &.{ "\x78\x01\x01", &sizes, pixels, &sum });
    }

    fn file(self: Painter, chunks: []const []const u8) ![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ "\x89PNG\r\n\x1a\n", try std.mem.concat(self.arena, u8, chunks) });
    }
};

test "a picture is only read when all of it is there" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const painter: Painter = .{ .arena = arena };
    const plain = [5]u8{ 8, 2, 0, 0, 0 };
    const head = try painter.head(1, 2, plain);
    const pixels = "\x02\x0a\x6c\xf0" ++ "\x04\x01\x02\x03";
    const data = try painter.pack(pixels);
    const all = try painter.chunk("IDAT", data);
    const end = try painter.chunk("IEND", "");
    const text = try painter.chunk("tEXt", "ab");
    const expected: Picture = .{ .width = 1, .height = 2, .pixel = "\x0a\x6c\xf0".* };

    const good = try painter.file(&.{ head, text, try painter.chunk("PLTE", "abc"), all, text, end });
    try testing.expectEqualDeep(expected, (try readPng(gpa, good, 1, 2)).?);
    const cut = try painter.file(&.{ head, try painter.chunk("IDAT", data[0..1]), try painter.chunk("IDAT", ""), try painter.chunk("IDAT", data[1..9]), try painter.chunk("IDAT", data[9..]), end });
    try testing.expectEqualDeep(expected, (try readPng(gpa, cut, 1, 2)).?);
    const clear = try painter.file(&.{ try painter.head(1, 1, .{ 8, 6, 0, 0, 0 }), try painter.chunk("IDAT", try painter.pack("\x00\x0a\x6c\xf0\xff")), end });
    try testing.expectEqualDeep(Picture{ .width = 1, .height = 1, .pixel = expected.pixel }, (try readPng(gpa, clear, 1, 1)).?);
    // Nothing is unpacked for another size, however large the file says that it is.
    const large = try painter.file(&.{ try painter.head(std.math.maxInt(u32), std.math.maxInt(u32), plain), all, end });
    try testing.expectEqual(std.math.maxInt(u32), (try readPng(gpa, large, 1, 2)).?.width);

    // Every byte counts, and so does every one that is missing.
    for (0..good.len) |len| {
        errdefer std.debug.print("the first {d} bytes\n", .{len});
        try testing.expectEqual(null, try readPng(gpa, good[0..len], 1, 2));
        const changed = try arena.dupe(u8, good);
        changed[len] ^= 1;
        try testing.expectEqual(null, try readPng(gpa, changed, 1, 2));
    }
    const wrong_sum = try arena.dupe(u8, data);
    wrong_sum[wrong_sum.len - 1] ^= 1;
    for ([_][]const []const u8{
        &.{ head, all, end, text },
        &.{ head, all },
        &.{ head, end },
        &.{ all, head, end },
        &.{ head, head, all, end },
        &.{ head, try painter.chunk("IDAT", data[0..9]), text, try painter.chunk("IDAT", data[9..]), end },
        &.{ head, all, try painter.chunk("PLTE", "abc"), end },
        &.{ head, try painter.chunk("ABCD", ""), all, end },
        &.{ head, all, try painter.chunk("IEND", "a") },
        &.{ try painter.head(1, 2, .{ 16, 2, 0, 0, 0 }), all, end },
        &.{ try painter.head(1, 2, .{ 8, 3, 0, 0, 0 }), all, end },
        &.{ try painter.head(1, 2, .{ 8, 2, 0, 0, 1 }), all, end },
        // Too few rows, too many, half of one, and a filter that there is not.
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels[0..4])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels ++ pixels[0..4])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels[0..6])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack("\x02abc\x05abc")), end },
        &.{ head, try painter.chunk("IDAT", data[0..1]), end },
        &.{ head, try painter.chunk("IDAT", data[0 .. data.len - 1]), end },
        &.{ head, try painter.chunk("IDAT", wrong_sum), end },
        &.{ head, all, try painter.chunk("IDAT", "more"), end },
    }, 0..) |chunks, index| {
        errdefer std.debug.print("number {d}\n", .{index});
        try testing.expectEqual(null, try readPng(gpa, try painter.file(chunks), 1, 2));
    }
}

test "the table says what was not measured" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeTable(arena_state.allocator(), &.{
        .loupeVersion = "0",
        .host = .{ .name = null, .os = "linux", .release = null, .arch = "x", .cpus = null },
        .options = .{ .samples = 3, .warmups = 0, .seed = 1, .timeoutMs = 1, .transport = "pipe" },
        .browsers = &.{ .{ .name = "a", .kind = "launch", .product = "A/1" }, .{ .name = "b", .kind = "attach", .product = null } },
        .scenarios = &.{.{ .name = "dom", .description = "", .results = &.{
            .{ .browser = "a", .verdict = .ok, .detail = "", .samples = 3, .minMs = 1, .p50Ms = 2, .p95Ms = 3 },
            .{ .browser = "b", .verdict = .wrong, .detail = "run() is 1 instead of 2", .samples = 0 },
        } }},
        .comparisons = &.{},
    }, &out.writer);
    for ([_][]const u8{ "3.00 ms?", "n/a", "run() is 1 instead of 2", "unknown version", "says little" }) |part| {
        try testing.expect(std.mem.find(u8, out.written(), part) != null);
    }
    try testing.expectEqual(null, std.mem.find(u8, out.written(), "0.00"));
}
