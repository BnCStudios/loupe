//! Finds out which parts of the protocol a browser has.
//!
//! It works in a context and a page of its own, and calls each method once with
//! something harmless. What it learns from one reply, such as the id of its page,
//! goes into the parameters of later calls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const Value = std.json.Value;
const browsers = @import("browser.zig");
const Browser = browsers.Browser;
const connections = @import("connection.zig");
const Made = connections.Made;
const pipe = @import("pipe.zig");
const milliseconds = @import("websocket.zig").milliseconds;

pub const Status = enum {
    supported,
    /// The browser does not know the method.
    unsupported,
    /// The browser knows it, but the call went wrong, took too long or gave
    /// something else than it should.
    failed,
    /// Not tried, because something before it is missing.
    not_run,
};

pub const Result = struct {
    method: []const u8,
    status: Status,
    detail: []const u8 = "",
};

/// The names are those of the JSON.
pub const Report = struct {
    schemaVersion: u32 = 1,
    /// What `Browser.getVersion` says, or empty.
    product: []const u8 = "",
    /// The browser went away, and what comes after that is `not_run`.
    connectionLost: bool = false,
    counts: struct { supported: usize = 0, unsupported: usize = 0, failed: usize = 0, not_run: usize = 0 } = .{},
    results: []const Result = &.{},
};

pub const Options = struct {
    /// Limit for each call.
    timeout_ms: u32 = 5_000,
    /// Limit for all of them.
    total_ms: u32 = 120_000,
};

/// What a later call may need, as JSON.
const Variable = enum {
    product,
    context,
    target,
    session,
    frame,
    object,
    node,
    script,

    /// Whether `value` can be one. A call with anything else would not say anything
    /// about its method.
    fn accepts(self: Variable, value: Value) bool {
        return if (self == .node) connections.integer(value) != null else value == .string;
    }
};

/// Most time to remove what a probe leaves behind that does not come to its end.
const REMOVE_MS: u32 = 1_000;

const Check = struct {
    method: []const u8,
    /// `$name` stands for a variable. The call is left out when it is not known.
    params: []const u8 = "{}",
    /// Taken instead when a variable is not known.
    or_else: ?[]const u8 = null,
    is_for_page: bool = true,
    /// Members of the reply that lead to something that has to be there.
    path: ?[]const u8 = null,
    /// JSON that has to be there.
    is: ?[]const u8 = null,
    saves: ?Variable = null,
    /// There is nothing to call it for, so that a refusal is right too.
    may_refuse: bool = false,
};

const document = "data:text/html,<!doctype html><title>probe</title><button id=b>b</button><input id=i>";
const loaded = "new Promise((done) => document.readyState === 'complete' ? done(2) : addEventListener('load', () => done(2)))";

/// In this order. Nothing here touches other pages, or cookies outside of the
/// context that is made for it.
const checks = [_]Check{
    .{ .method = "Browser.getVersion", .is_for_page = false, .path = "product", .saves = .product },
    .{ .method = "Target.getTargets", .is_for_page = false, .path = "targetInfos" },
    // The browser removes it by itself when the connection ends before the probe does.
    .{ .method = "Target.createBrowserContext", .params = "{\"disposeOnDetach\":true}", .is_for_page = false, .path = "browserContextId", .saves = .context },
    .{ .method = "Target.createTarget", .params = "{\"url\":\"about:blank\",\"browserContextId\":$context}", .or_else = "{\"url\":\"about:blank\"}", .is_for_page = false, .path = "targetId", .saves = .target },
    .{ .method = "Target.getTargetInfo", .params = "{\"targetId\":$target}", .is_for_page = false, .path = "targetInfo" },
    .{ .method = "Target.attachToTarget", .params = "{\"targetId\":$target,\"flatten\":true}", .is_for_page = false, .path = "sessionId", .saves = .session },
    .{ .method = "Storage.setCookies", .params = "{\"browserContextId\":$context,\"cookies\":[{\"name\":\"a\",\"value\":\"b\",\"url\":\"http://127.0.0.1/\"}]}", .is_for_page = false },
    .{ .method = "Storage.getCookies", .params = "{\"browserContextId\":$context}", .is_for_page = false, .path = "cookies" },
    .{ .method = "Storage.clearCookies", .params = "{\"browserContextId\":$context}", .is_for_page = false },
    .{ .method = "Browser.grantPermissions", .params = "{\"browserContextId\":$context,\"permissions\":[]}", .is_for_page = false },
    .{ .method = "Browser.setDownloadBehavior", .params = "{\"browserContextId\":$context,\"behavior\":\"deny\"}", .is_for_page = false },

    .{ .method = "Target.setAutoAttach", .params = "{\"autoAttach\":false,\"waitForDebuggerOnStart\":false,\"flatten\":true}" },
    .{ .method = "Page.enable" },
    .{ .method = "Runtime.enable" },
    .{ .method = "Log.enable" },
    .{ .method = "Inspector.enable" },
    .{ .method = "Network.enable" },
    .{ .method = "DOM.enable" },
    .{ .method = "Page.setLifecycleEventsEnabled", .params = "{\"enabled\":true}" },
    .{ .method = "Page.getFrameTree", .path = "frameTree.frame.id", .saves = .frame },
    .{ .method = "Page.addScriptToEvaluateOnNewDocument", .params = "{\"source\":\"0\"}", .path = "identifier", .saves = .script },
    .{ .method = "Page.navigate", .params = "{\"url\":\"" ++ document ++ "\"}", .path = "frameId" },
    .{ .method = "Runtime.evaluate", .params = "{\"expression\":\"" ++ loaded ++ "\",\"awaitPromise\":true,\"returnByValue\":true}", .path = "result.value", .is = "2" },
    .{ .method = "Page.removeScriptToEvaluateOnNewDocument", .params = "{\"identifier\":$script}" },
    // Only a handle, which the calls below need.
    .{ .method = "Runtime.evaluate", .params = "{\"expression\":\"document.getElementById('i')\"}", .path = "result.objectId", .saves = .object },
    .{ .method = "Runtime.callFunctionOn", .params = "{\"objectId\":$object,\"functionDeclaration\":\"function () { return this.id }\",\"returnByValue\":true}", .path = "result.value", .is = "\"i\"" },
    .{ .method = "Runtime.getProperties", .params = "{\"objectId\":$object,\"ownProperties\":true}", .path = "result" },
    .{ .method = "Runtime.addBinding", .params = "{\"name\":\"loupeProbe\"}" },
    .{ .method = "Page.createIsolatedWorld", .params = "{\"frameId\":$frame,\"worldName\":\"probe\"}", .path = "executionContextId" },
    .{ .method = "Page.getLayoutMetrics", .path = "cssLayoutViewport" },
    .{ .method = "Page.getNavigationHistory", .path = "entries" },
    .{ .method = "Page.bringToFront" },
    .{ .method = "DOM.getDocument", .path = "root.nodeId", .saves = .node },
    .{ .method = "DOM.querySelector", .params = "{\"nodeId\":$node,\"selector\":\"#b\"}", .path = "nodeId" },
    .{ .method = "DOM.describeNode", .params = "{\"objectId\":$object}", .path = "node.nodeName", .is = "\"INPUT\"" },
    .{ .method = "DOM.resolveNode", .params = "{\"nodeId\":$node}", .path = "object.objectId" },
    .{ .method = "DOM.scrollIntoViewIfNeeded", .params = "{\"objectId\":$object}" },
    .{ .method = "DOM.getContentQuads", .params = "{\"objectId\":$object}", .path = "quads" },
    .{ .method = "DOM.getBoxModel", .params = "{\"objectId\":$object}", .path = "model" },
    .{ .method = "DOM.focus", .params = "{\"objectId\":$object}" },
    .{ .method = "DOM.setFileInputFiles", .params = "{\"objectId\":$object,\"files\":[]}", .may_refuse = true },
    .{ .method = "Accessibility.getFullAXTree", .path = "nodes" },
    .{ .method = "Accessibility.queryAXTree", .params = "{\"objectId\":$object,\"role\":\"textbox\"}", .path = "nodes" },
    .{ .method = "Input.dispatchMouseEvent", .params = "{\"type\":\"mouseMoved\",\"x\":1,\"y\":1}" },
    .{ .method = "Input.dispatchKeyEvent", .params = "{\"type\":\"rawKeyDown\",\"key\":\"Shift\",\"code\":\"ShiftLeft\",\"windowsVirtualKeyCode\":16}" },
    .{ .method = "Input.insertText", .params = "{\"text\":\"a\"}" },
    .{ .method = "Emulation.setDeviceMetricsOverride", .params = "{\"width\":640,\"height\":480,\"deviceScaleFactor\":1,\"mobile\":false}" },
    .{ .method = "Emulation.clearDeviceMetricsOverride" },
    .{ .method = "Emulation.setEmulatedMedia", .params = "{\"media\":\"print\"}" },
    .{ .method = "Emulation.setLocaleOverride", .params = "{\"locale\":\"en_US\"}" },
    .{ .method = "Emulation.setTimezoneOverride", .params = "{\"timezoneId\":\"Europe/Paris\"}" },
    .{ .method = "Emulation.setGeolocationOverride", .params = "{\"latitude\":1,\"longitude\":1,\"accuracy\":1}" },
    .{ .method = "Emulation.setTouchEmulationEnabled", .params = "{\"enabled\":false}" },
    .{ .method = "Emulation.setUserAgentOverride", .params = "{\"userAgent\":\"loupe\"}" },
    .{ .method = "Page.captureScreenshot", .params = "{\"format\":\"png\"}", .path = "data" },
    .{ .method = "Page.printToPDF", .path = "data" },
    .{ .method = "Page.handleJavaScriptDialog", .params = "{\"accept\":true}", .may_refuse = true },
    .{ .method = "Page.setInterceptFileChooserDialog", .params = "{\"enabled\":false}" },
    // These would reach all pages if the page were not in a context of its own.
    .{ .method = "Network.setCookie", .params = "{\"name\":\"a\",\"value\":\"b\",\"url\":\"http://127.0.0.1/\"}" },
    .{ .method = "Network.getCookies", .params = "{\"urls\":[\"http://127.0.0.1/\"]}", .path = "cookies" },
    .{ .method = "Network.deleteCookies", .params = "{\"name\":\"a\",\"url\":\"http://127.0.0.1/\"}" },
    .{ .method = "Network.setExtraHTTPHeaders", .params = "{\"headers\":{}}" },
    .{ .method = "Network.setCacheDisabled", .params = "{\"cacheDisabled\":true}" },
    .{ .method = "Network.emulateNetworkConditions", .params = "{\"offline\":false,\"latency\":0,\"downloadThroughput\":-1,\"uploadThroughput\":-1}" },
    .{ .method = "Network.getResponseBody", .params = "{\"requestId\":\"none\"}", .may_refuse = true },
    .{ .method = "Fetch.enable", .params = "{\"patterns\":[{\"urlPattern\":\"*\"}]}" },
    .{ .method = "Fetch.continueRequest", .params = "{\"requestId\":\"none\"}", .may_refuse = true },
    .{ .method = "Fetch.fulfillRequest", .params = "{\"requestId\":\"none\",\"responseCode\":200}", .may_refuse = true },
    .{ .method = "Fetch.failRequest", .params = "{\"requestId\":\"none\",\"errorReason\":\"Failed\"}", .may_refuse = true },
    .{ .method = "Fetch.getResponseBody", .params = "{\"requestId\":\"none\"}", .may_refuse = true },
    .{ .method = "Fetch.disable" },
    .{ .method = "Runtime.releaseObject", .params = "{\"objectId\":$object}" },
    .{ .method = "Page.reload" },
    .{ .method = "Target.closeTarget", .params = "{\"targetId\":$target}", .is_for_page = false },
    .{ .method = "Target.disposeBrowserContext", .params = "{\"browserContextId\":$context}", .is_for_page = false },
};

/// Methods that need a context of their own, because they change its cookies.
fn needsContext(method: []const u8) bool {
    return for ([_][]const u8{ "Network.setCookie", "Network.deleteCookies" }) |own| {
        if (std.mem.eql(u8, own, method)) break true;
    } else false;
}

const Reply = union(enum) {
    result: Value,
    refused: struct { code: ?i64 = null, text: []const u8 = "" },
    late,
    malformed,
    /// The page crashed or was closed, but the browser is still there.
    gone: anyerror,
    lost: anyerror,
};

/// Uses the connection of a browser, whatever it goes over.
const Peer = struct {
    connection: *connections.Connection,
    session: ?*connections.Session = null,

    fn deinit(self: *Peer) void {
        if (self.session) |session| self.connection.detach(session);
    }

    fn call(self: *Peer, arena: Allocator, session: ?[]const u8, method: []const u8, params: []const u8, timeout: Io.Timeout) !Reply {
        const own = if (session != null) self.session.? else &self.connection.root;
        try own.setProblem("");
        return .{ .result = self.ask(own, arena, method, params, timeout) catch |err| return switch (err) {
            error.OutOfMemory, error.Canceled => err,
            error.Timeout => .late,
            error.BrowserRefused => .{ .refused = .{ .code = own.problem_code, .text = try arena.dupe(u8, own.problem) } },
            error.UnexpectedReply => if (self.connection.is_closed) .{ .lost = err } else .malformed,
            error.PageCrashed, error.PageClosed => .{ .gone = err },
            else => .{ .lost = err },
        } };
    }

    fn ask(self: *Peer, session: *connections.Session, arena: Allocator, method: []const u8, params: []const u8, timeout: Io.Timeout) !Value {
        const value = std.json.parseFromSliceLeaky(Value, arena, params, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => unreachable, // They are in `checks`, and what is filled in is JSON.
        };
        const result = if (std.mem.eql(u8, method, "Target.attachToTarget")) attached: {
            self.session = try self.connection.attach(connections.string(connections.member(value, "targetId")).?, timeout);
            var object: std.json.ObjectMap = .empty;
            try object.put(arena, "sessionId", .{ .string = self.session.?.id });
            break :attached Value{ .object = object };
        } else if (std.mem.eql(u8, method, "Target.createBrowserContext"))
            try self.connection.callToMake(arena, .context, method, value, timeout)
        else if (std.mem.eql(u8, method, "Target.createTarget"))
            try self.connection.callToMake(arena, .target, method, value, timeout)
        else
            try session.call(arena, method, value, timeout, {});
        return if (result == .object) result else error.UnexpectedReply;
    }

    fn remove(self: *Peer, made: Made, id: []const u8) void {
        self.connection.remove(made, id, milliseconds(self.connection.io, REMOVE_MS)) catch {};
    }
};

/// Probes a browser that is connected. The report lives in `arena`.
pub fn run(arena: Allocator, connection: *connections.Connection, options: Options) !Report {
    var peer: Peer = .{ .connection = connection };
    defer peer.deinit();
    return runWith(arena, connection.io, &peer, options);
}

fn runWith(arena: Allocator, io: Io, peer: anytype, options: Options) !Report {
    var report: Report = .{};
    var known: std.EnumMap(Variable, []const u8) = .init(.{});
    const end = milliseconds(io, options.total_ms);
    // The browser may go on without us. Its context goes last, because of the tab in it.
    var context: ?[]const u8 = null;
    defer if (context) |id| peer.remove(.context, id);
    var target: ?[]const u8 = null;
    defer if (target) |id| peer.remove(.target, id);
    const results = try arena.alloc(Result, checks.len);
    for (results, checks) |*own, check| {
        own.* = .{ .method = check.method, .status = .not_run };
        if (report.connectionLost) {
            own.detail = "the connection is lost";
            continue;
        }
        // What was opened is closed in any case.
        const closes: ?*?[]const u8 = if (std.mem.eql(u8, check.method, "Target.closeTarget")) &target else if (std.mem.eql(u8, check.method, "Target.disposeBrowserContext")) &context else null;
        if (closes == null and end.toDurationFromNow(io).?.raw.nanoseconds <= 0) {
            own.detail = "out of time";
            continue;
        }
        var missing: ?Variable = null;
        if (check.is_for_page and !known.contains(.session)) missing = .session;
        if (needsContext(check.method) and !known.contains(.context)) missing = .context;
        const params = if (missing == null) try fillIn(arena, check.params, &known, &missing) orelse check.or_else else null;
        const text = params orelse {
            own.detail = try std.fmt.allocPrint(arena, "needs the {t}, which is not there", .{missing.?});
            continue;
        };
        const reply: Reply = try peer.call(arena, if (check.is_for_page) known.get(.session) else null, check.method, text, milliseconds(io, options.timeout_ms));
        // Otherwise it is tried once more in the end.
        if (closes) |id| if (reply == .result) {
            id.* = null;
        };
        if (reply == .result) if (check.saves) |variable| switch (variable) {
            // First of all, because everything else can fail.
            .context => context = connections.string(follow(reply.result, check.path.?)),
            .target => target = connections.string(follow(reply.result, check.path.?)),
            else => {},
        };
        if (reply == .lost) report.connectionLost = true;
        if (reply == .gone) known.remove(.session);
        own.* = try judge(arena, &check, reply);
        if (own.status == .supported) if (check.saves) |variable| {
            known.put(variable, try std.json.Stringify.valueAlloc(arena, follow(reply.result, check.path.?).?, .{}));
            if (variable == .product) report.product = connections.string(follow(reply.result, check.path.?)) orelse "";
        };
    }
    for (results) |result| switch (result.status) {
        inline else => |status| @field(report.counts, @tagName(status)) += 1,
    };
    report.results = results;
    return report;
}

/// `text` with its variables, or null and the first one that is not known.
fn fillIn(arena: Allocator, text: []const u8, known: *const std.EnumMap(Variable, []const u8), missing: *?Variable) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '$')) |at| {
        try out.appendSlice(arena, rest[0..at]);
        rest = rest[at + 1 ..];
        var len: usize = 0;
        while (len < rest.len and std.ascii.isLower(rest[len])) len += 1;
        const variable = std.meta.stringToEnum(Variable, rest[0..len]).?;
        try out.appendSlice(arena, known.get(variable) orelse {
            missing.* = variable;
            return null;
        });
        rest = rest[len..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn follow(value: Value, path: []const u8) ?Value {
    var at: ?Value = value;
    var names = std.mem.splitScalar(u8, path, '.');
    while (names.next()) |name| at = connections.member(at, name);
    return if (at == null or at.? == .null) null else at;
}

fn judge(arena: Allocator, check: *const Check, reply: Reply) Allocator.Error!Result {
    const status: Status, const detail: []const u8 = switch (reply) {
        .late => .{ .failed, "no reply in time" },
        .malformed => .{ .failed, "the reply is malformed" },
        .gone => |err| .{ .failed, try std.fmt.allocPrint(arena, "the page is gone: {t}", .{err}) },
        .lost => |err| .{ .failed, try std.fmt.allocPrint(arena, "the connection is lost: {t}", .{err}) },
        .refused => |refusal| .{
            if (isUnknown(check.method, refusal.code, refusal.text)) .unsupported else if (check.may_refuse) .supported else .failed,
            if (refusal.code) |code| try std.fmt.allocPrint(arena, "{d} {s}", .{ code, refusal.text }) else try std.fmt.allocPrint(arena, "(no code) {s}", .{refusal.text}),
        },
        .result => |result| outcome: {
            const path = check.path orelse break :outcome .{ .supported, "" };
            const found = follow(result, path) orelse break :outcome .{ .failed, try std.fmt.allocPrint(arena, "the reply has no {s}", .{path}) };
            const is_usable = if (check.saves) |variable| variable.accepts(found) else true;
            if (is_usable and check.is == null) break :outcome .{ .supported, "" };
            const text = try std.json.Stringify.valueAlloc(arena, found, .{});
            if (!is_usable) break :outcome .{ .failed, try std.fmt.allocPrint(arena, "{s} is {s}, which nothing can be done with", .{ path, text[0..@min(text.len, 200)] }) };
            const wanted = check.is.?;
            if (std.mem.eql(u8, text, wanted)) break :outcome .{ .supported, "" };
            break :outcome .{ .failed, try std.fmt.allocPrint(arena, "{s} is {s} instead of {s}", .{ path, text[0..@min(text.len, 200)], wanted }) };
        },
    };
    return .{ .method = check.method, .status = status, .detail = detail };
}

/// Whether a refusal means that there is no such method. Not all browsers have the
/// code for that. Null for a `method` that is not known.
pub fn isUnknown(method: ?[]const u8, code: ?i64, text: []const u8) bool {
    if (code == -32601) return true;
    for ([_][]const u8{ "method not found", "unknown method", "unknownmethod", "unsupported method", "unknown domain", "unknowndomain", "unknown command", "not implemented", "notimplemented", "unimplemented", "not supported" }) |part| {
        if (std.ascii.findIgnoreCase(text, part) != null) return true;
    }
    // Nodes, sessions and requests are not found either, so the method has to stand
    // right before these words.
    for ([_][]const u8{ "wasn't found", "was not found", "not found" }) |part| {
        const at = std.ascii.findIgnoreCase(text, part) orelse continue;
        const before = std.mem.trimEnd(u8, text[0..at], quotes ++ ":");
        const name = before[if (std.mem.findLastAny(u8, before, quotes)) |last| last + 1 else 0..];
        if (if (method) |own| std.ascii.eqlIgnoreCase(own, name) else isMethodName(name)) return true;
    }
    return false;
}

const quotes = " '\"`";

fn isMethodName(name: []const u8) bool {
    const domain, const rest = std.mem.cutScalar(u8, name, '.') orelse return false;
    for ([_][]const u8{ domain, rest }) |part| {
        if (part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    }
    return std.ascii.isUpper(domain[0]) and std.ascii.isLower(rest[0]);
}

pub fn writeText(report: *const Report, out: *Io.Writer) !void {
    try out.print("{s}\n\n", .{if (report.product.len > 0) report.product else "unknown browser"});
    for (report.results) |result| try out.print("{t: <12} {s}{s}{s}\n", .{ result.status, result.method, if (result.detail.len > 0) "  " else "", result.detail });
    const counts = report.counts;
    try out.print("\n{d} supported, {d} unsupported, {d} failed, {d} not run\n", .{ counts.supported, counts.unsupported, counts.failed, counts.not_run });
    if (report.connectionLost) try out.writeAll("The connection was lost on the way.\n");
}

pub const usage =
    \\loupe probe [--json] [--timeout MS] (--connect URL | --executable PATH [--no-sandbox] [--transport websocket|pipe])
    \\
;

/// `loupe probe`. Returns the status to exit with.
pub fn main(gpa: Allocator, io: Io, environ_map: *const Environ.Map, args: []const [:0]const u8, out: *Io.Writer, log: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var is_json = false;
    var launch_options: browsers.Options = .{ .log = log };
    var options: Options = .{};
    var url: ?[]const u8 = null;
    var executable: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) {
            is_json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-sandbox")) {
            launch_options.has_no_sandbox = true;
            continue;
        }
        const name = std.meta.stringToEnum(enum { @"--timeout", @"--connect", @"--executable", @"--transport" }, arg);
        if (name == null or index + 1 == args.len) return wrongUsage(log, arg);
        index += 1;
        switch (name.?) {
            .@"--timeout" => options.timeout_ms = std.fmt.parseInt(u32, args[index], 10) catch return wrongUsage(log, arg),
            .@"--connect" => url = args[index],
            .@"--executable" => executable = args[index],
            .@"--transport" => launch_options.transport = std.meta.stringToEnum(@TypeOf(launch_options.transport), args[index]) orelse return wrongUsage(log, arg),
        }
    }
    if ((url == null) == (executable == null)) return wrongUsage(log, "either --connect or --executable is needed");
    if (options.timeout_ms == 0) return wrongUsage(log, "--timeout");
    launch_options.executable = executable;
    var browser: Browser = if (url) |address| Browser.connectOverCDP(gpa, io, address, .{}) catch |err| switch (err) {
        error.InvalidEndpoint, error.TlsUnsupported => return wrongUsage(log, address),
        else => |e| return e,
    } else try .launch(gpa, io, environ_map, launch_options);
    defer browser.deinit();
    const report = try run(arena, browser.control, options);
    if (is_json) {
        try std.json.Stringify.value(report, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else try writeText(&report, out);
    try out.flush();
    return if (report.connectionLost) 1 else 0;
}

fn wrongUsage(log: *Io.Writer, what: []const u8) !u8 {
    try log.print("loupe probe: {s}\n{s}", .{ what, usage });
    try log.flush();
    return 2;
}

const testing = std.testing;

/// Answers from a list, and otherwise as a browser that has everything.
const Fake = struct {
    answers: []const struct { []const u8, Reply } = &.{},
    calls: std.ArrayList([]const u8) = .empty,
    /// The call that ends the probe.
    ends_at: []const u8 = "",
    removed: std.EnumMap(Made, []const u8) = .init(.{}),

    fn remove(self: *Fake, made: Made, id: []const u8) void {
        // The tab has to go first.
        std.debug.assert(!self.removed.contains(.context));
        self.removed.put(made, id);
    }

    fn call(self: *Fake, arena: Allocator, session: ?[]const u8, method: []const u8, params: []const u8, _: Io.Timeout) !Reply {
        try self.calls.append(arena, try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ method, params, session orelse "" }));
        if (std.mem.eql(u8, self.ends_at, method)) return error.Canceled;
        for (self.answers) |own| if (std.mem.eql(u8, own[0], method)) return own[1];
        const check = for (checks) |own| {
            if (std.mem.eql(u8, own.method, method) and (own.is != null or std.mem.find(u8, params, "(") == null or own.saves != null)) break own;
        } else unreachable;
        // A reply with just what the check looks for.
        var text: []const u8 = check.is orelse try std.fmt.allocPrint(arena, "\"of {s}\"", .{method});
        if (check.path) |path| {
            var names = std.mem.splitBackwardsScalar(u8, path, '.');
            while (names.next()) |name| text = try std.fmt.allocPrint(arena, "{{\"{s}\":{s}}}", .{ name, text });
        } else text = "{}";
        if (std.mem.eql(u8, method, "DOM.getDocument")) text = "{\"root\":{\"nodeId\":7}}";
        if (std.mem.eql(u8, method, "Runtime.evaluate")) text = "{\"result\":{\"value\":2,\"objectId\":\"o\"}}";
        return .{ .result = try std.json.parseFromSliceLeaky(Value, arena, text, .{}) };
    }

    fn has(self: *const Fake, part: []const u8) bool {
        return for (self.calls.items) |own| {
            if (std.mem.find(u8, own, part) != null) break true;
        } else false;
    }
};

fn statusOf(report: *const Report, method: []const u8) Status {
    return for (report.results) |result| {
        if (std.mem.eql(u8, result.method, method)) break result.status;
    } else unreachable;
}

test "a browser that has everything" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const report = try runWith(arena, testing.io, &fake, .{});
    try testing.expectEqual(checks.len, report.counts.supported);
    try testing.expectEqualStrings("of Browser.getVersion", report.product);
    try testing.expect(fake.has("DOM.focus {\"objectId\":\"o\"}\"of Target.attachToTarget\""));
    try testing.expect(fake.has("Target.createTarget {\"url\":\"about:blank\",\"browserContextId\":\"of Target.createBrowserContext\"}"));
    try testing.expect(!fake.has("Browser.close"));
    try testing.expect(fake.has("Target.createBrowserContext {\"disposeOnDetach\":true}"));
    // Its last calls have removed all, and not twice.
    try testing.expectEqual(0, fake.removed.count());
}

test "an id that is none is a failure, and is not used" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "Browser.getVersion", "{\"product\":[1]}", "product is [1], which nothing can be done with", "Browser.close" },
        .{ "Target.createBrowserContext", "{\"browserContextId\":5}", "browserContextId is 5, which nothing can be done with", "Storage.setCookies" },
        .{ "Target.createTarget", "{\"targetId\":7}", "targetId is 7, which nothing can be done with", "Target.attachToTarget" },
        .{ "Target.attachToTarget", "{\"sessionId\":{}}", "sessionId is {}, which nothing can be done with", "Page.enable" },
        .{ "Page.getFrameTree", "{\"frameTree\":{\"frame\":{\"id\":true}}}", "frameTree.frame.id is true, which nothing can be done with", "Page.createIsolatedWorld" },
        .{ "DOM.getDocument", "{\"root\":{\"nodeId\":\"7\"}}", "root.nodeId is \"7\", which nothing can be done with", "DOM.querySelector" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var fake: Fake = .{ .answers = &.{.{ case[0], .{ .result = try std.json.parseFromSliceLeaky(Value, arena, case[1], .{}) } }} };
        const report = try runWith(arena, testing.io, &fake, .{});
        for (report.results) |result| if (std.mem.eql(u8, result.method, case[0])) try testing.expectEqualDeep(Result{ .method = case[0], .status = .failed, .detail = case[2] }, result);
        try testing.expect(!fake.has(case[3]));
        try testing.expect(!report.connectionLost);
    }
}

test "a probe that is ended leaves nothing open" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, bool, bool }{
        .{ "Target.createBrowserContext", false, false },
        .{ "Target.createTarget", true, false },
        .{ "Target.attachToTarget", true, true },
        .{ "Page.navigate", true, true },
        .{ "Target.disposeBrowserContext", true, false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var fake: Fake = .{ .ends_at = case[0] };
        try testing.expectError(error.Canceled, runWith(arena, testing.io, &fake, .{}));
        try testing.expectEqualDeep(@as(?[]const u8, if (case[1]) "of Target.createBrowserContext" else null), fake.removed.get(.context));
        try testing.expectEqualDeep(@as(?[]const u8, if (case[2]) "of Target.createTarget" else null), fake.removed.get(.target));
    }
}

test "what the browser did not close is closed in the end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fake: Fake = .{ .answers = &.{ .{ "Target.closeTarget", .late }, .{ "Target.disposeBrowserContext", .{ .refused = .{ .text = "no" } } } } };
    _ = try runWith(arena_state.allocator(), testing.io, &fake, .{});
    try testing.expectEqualStrings("of Target.createTarget", fake.removed.get(.target).?);
    try testing.expectEqualStrings("of Target.createBrowserContext", fake.removed.get(.context).?);
}

test "a method that is missing is told apart from one that goes wrong" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const number = try std.json.parseFromSliceLeaky(Value, arena, "{\"result\":{\"value\":3}}", .{});
    var fake: Fake = .{ .answers = &.{
        .{ "Log.enable", .{ .refused = .{ .code = -32601, .text = "whatever" } } },
        .{ "DOM.enable", .{ .refused = .{ .code = -32000, .text = "'DOM.enable' wasn't found" } } },
        .{ "Network.enable", .{ .refused = .{ .text = "UnknownMethod" } } },
        .{ "DOM.querySelector", .{ .refused = .{ .code = -32000, .text = "Could not find node with given id" } } },
        .{ "Page.printToPDF", .late },
        .{ "Page.reload", .malformed },
        .{ "Page.getFrameTree", .{ .result = number } },
        .{ "Runtime.callFunctionOn", .{ .result = number } },
        .{ "Fetch.continueRequest", .{ .refused = .{ .code = -32602, .text = "Invalid InterceptionId." } } },
        .{ "Fetch.failRequest", .{ .refused = .{ .code = -31998, .text = "Not implemented" } } },
    } };
    const report = try runWith(arena, testing.io, &fake, .{});
    for ([_]struct { []const u8, Status }{
        .{ "Log.enable", .unsupported },
        .{ "DOM.enable", .unsupported },
        .{ "Network.enable", .unsupported },
        .{ "DOM.querySelector", .failed },
        .{ "Page.printToPDF", .failed },
        .{ "Page.reload", .failed },
        .{ "Page.getFrameTree", .failed },
        .{ "Page.createIsolatedWorld", .not_run },
        .{ "Runtime.callFunctionOn", .failed },
        .{ "Fetch.continueRequest", .supported },
        .{ "Fetch.failRequest", .unsupported },
        .{ "Target.closeTarget", .supported },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqual(case[1], statusOf(&report, case[0]));
    }
    try testing.expect(!report.connectionLost);
}

test "a lost connection stops the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fake: Fake = .{ .answers = &.{.{ "Page.navigate", .{ .lost = error.ConnectionClosed } }} };
    const report = try runWith(arena_state.allocator(), testing.io, &fake, .{});
    try testing.expect(report.connectionLost);
    try testing.expectEqual(.supported, statusOf(&report, "Page.getFrameTree"));
    try testing.expectEqual(.failed, statusOf(&report, "Page.navigate"));
    try testing.expectEqual(.not_run, statusOf(&report, "Page.reload"));
    try testing.expectEqual(.not_run, statusOf(&report, "Target.closeTarget"));
    try testing.expectEqual(1, report.counts.failed);
    try testing.expect(std.mem.startsWith(u8, fake.calls.items[fake.calls.items.len - 1], "Page.navigate"));
}

test "without a context of its own no cookies are touched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fake: Fake = .{ .answers = &.{.{ "Target.createBrowserContext", .{ .refused = .{ .code = -32601 } } }} };
    const report = try runWith(arena_state.allocator(), testing.io, &fake, .{});
    try testing.expectEqual(.supported, statusOf(&report, "Page.navigate"));
    for ([_][]const u8{ "Storage.clearCookies", "Storage.setCookies", "Network.setCookie", "Network.deleteCookies", "Browser.setDownloadBehavior" }) |method| {
        try testing.expectEqual(.not_run, statusOf(&report, method));
        try testing.expect(!fake.has(method));
    }
}

test "out of time, only what was opened is closed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fake: Fake = .{};
    const report = try runWith(arena_state.allocator(), testing.io, &fake, .{ .total_ms = 0 });
    try testing.expectEqual(checks.len, report.counts.not_run);
    try testing.expectEqual(0, fake.calls.items.len);
}

test "words about a method are told from words about an object" {
    for ([_]struct { ?i64, []const u8, bool }{
        .{ -32601, "", true },
        .{ -32000, "'DOM.focus' wasn't found", true },
        .{ null, "DOM.focus was not found", true },
        .{ null, "\"DOM.focus\": not found", true },
        .{ -32000, "Method not found", true },
        .{ -31998, "UnknownMethod", true },
        .{ -32000, "DOM.focus is not implemented", true },
        .{ -32000, "Not supported", true },
        .{ -32000, "No node with given id found", false },
        .{ -32001, "Session with given id not found.", false },
        .{ -32000, "Node was not found", false },
        .{ -32000, "DOM.focus: node not found", false },
        .{ -32000, "'DOM.enable' wasn't found", false },
        .{ -32602, "Invalid parameters", false },
        .{ null, "", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqual(case[2], isUnknown("DOM.focus", case[0], case[1]));
    }
    try testing.expect(isUnknown(null, null, "'Page.captureScreenshot' wasn't found"));
    for ([_][]const u8{ "Node was not found", "file a.b not found", "1.5 not found", "not found" }) |text| try testing.expect(!isUnknown(null, null, text));
}

test "a page that is gone stops only what needs it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fake: Fake = .{ .answers = &.{.{ "Page.captureScreenshot", .{ .gone = error.PageCrashed } }} };
    const report = try runWith(arena_state.allocator(), testing.io, &fake, .{});
    try testing.expect(!report.connectionLost);
    try testing.expectEqual(.failed, statusOf(&report, "Page.captureScreenshot"));
    try testing.expectEqual(.not_run, statusOf(&report, "Page.printToPDF"));
    try testing.expectEqual(.supported, statusOf(&report, "Target.closeTarget"));
}

test "code and words of a refusal come from the connection, and so does its end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var loop: pipe.Loop = try .init();
    const Task = struct {
        fn run(own: *pipe.Loop) !void {
            defer own.peer.deinit();
            for ([_][]const u8{ "{\"id\":1,\"result\":{\"product\":\"Own/1\"}}\x00", "{\"id\":2,\"error\":{\"code\":-32000,\"message\":\"No node with given id found\"}}\x00" }) |reply| {
                _ = try own.hear();
                try own.write(reply);
            }
        }
    };
    var task = try testing.io.concurrent(Task.run, .{&loop});
    defer task.cancel(testing.io) catch {};
    const connection: *connections.Connection = try .create(testing.allocator, testing.io, .{ .pipe = loop.client });
    defer connection.destroy();
    const report = try run(arena_state.allocator(), connection, .{ .timeout_ms = 10_000 });
    try testing.expectEqualStrings("Own/1", report.product);
    try testing.expect(report.connectionLost);
    try testing.expectEqualDeep(Result{ .method = "Target.getTargets", .status = .failed, .detail = "-32000 No node with given id found" }, report.results[1]);
    try testing.expectEqualDeep(Result{ .method = "Target.createBrowserContext", .status = .failed, .detail = "the connection is lost: ConnectionClosed" }, report.results[2]);
    try testing.expectEqual(checks.len - 3, report.counts.not_run);
}
