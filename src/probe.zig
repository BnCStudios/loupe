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
const Browser = @import("browser.zig").Browser;
const connection = @import("connection.zig");
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;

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
const Variable = enum { product, context, target, session, frame, object, node, script };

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
    .{ .method = "Target.createBrowserContext", .is_for_page = false, .path = "browserContextId", .saves = .context },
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
    lost: anyerror,
};

/// Its own connection, because it needs the code of an error, and browsers without
/// all that `Page` needs should be probed as well.
const Peer = struct {
    client: websocket.Client,
    last_id: u32 = 0,

    fn call(self: *Peer, arena: Allocator, session: ?[]const u8, method: []const u8, params: []const u8, timeout: Io.Timeout) !Reply {
        self.last_id += 1;
        const command = try std.fmt.allocPrint(arena, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}{s}{s}}}", .{ self.last_id, method, params, if (session != null) ",\"sessionId\":" else "", session orelse "" });
        self.client.send(.text, command) catch |err| return failure(err);
        while (true) {
            const message = self.client.receive(timeout) catch |err| return failure(err);
            const value = std.json.parseFromSliceLeaky(Value, arena, message.bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return .malformed,
            };
            if (connection.string(connection.member(value, "method")) != null) continue;
            if (connection.integer(connection.member(value, "id")) != self.last_id) continue;
            return toReply(value);
        }
    }

    fn failure(err: anyerror) !Reply {
        return switch (err) {
            error.OutOfMemory, error.Canceled => err,
            error.Timeout => .late,
            else => .{ .lost = err },
        };
    }
};

fn toReply(value: Value) Reply {
    if (connection.member(value, "error")) |refusal| {
        if (refusal != .object) return .malformed;
        return .{ .refused = .{ .code = connection.integer(connection.member(refusal, "code")), .text = connection.string(connection.member(refusal, "message")) orelse "" } };
    }
    const result = connection.member(value, "result") orelse return .malformed;
    return if (result == .object) .{ .result = result } else .malformed;
}

/// Probes the browser that listens on a loopback port. The report lives in `arena`.
pub fn run(arena: Allocator, io: Io, port: u16, options: Options) !Report {
    return runAt(arena, io, port, try socketPath(arena, io, port, milliseconds(io, options.timeout_ms)), options);
}

fn runAt(arena: Allocator, io: Io, port: u16, path: []const u8, options: Options) !Report {
    var peer: Peer = .{ .client = try .connect(arena, io, port, path, milliseconds(io, options.timeout_ms)) };
    defer peer.client.deinit();
    return runWith(arena, io, &peer, options);
}

fn runWith(arena: Allocator, io: Io, peer: anytype, options: Options) !Report {
    var report: Report = .{};
    var known: std.EnumMap(Variable, []const u8) = .init(.{});
    const end = milliseconds(io, options.total_ms);
    const results = try arena.alloc(Result, checks.len);
    for (results, checks) |*own, check| {
        own.* = .{ .method = check.method, .status = .not_run };
        if (report.connectionLost) {
            own.detail = "the connection is lost";
            continue;
        }
        // What was opened is closed in any case.
        const is_cleanup = !check.is_for_page and (std.mem.eql(u8, check.method, "Target.closeTarget") or std.mem.eql(u8, check.method, "Target.disposeBrowserContext"));
        if (!is_cleanup and end.toDurationFromNow(io).?.raw.nanoseconds <= 0) {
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
        if (reply == .lost) report.connectionLost = true;
        own.* = try judge(arena, &check, reply);
        if (own.status == .supported) if (check.saves) |variable| {
            known.put(variable, try std.json.Stringify.valueAlloc(arena, follow(reply.result, check.path.?).?, .{}));
            if (variable == .product) report.product = connection.string(follow(reply.result, check.path.?)) orelse "";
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
    while (names.next()) |name| at = connection.member(at, name);
    return if (at == null or at.? == .null) null else at;
}

fn judge(arena: Allocator, check: *const Check, reply: Reply) Allocator.Error!Result {
    const status: Status, const detail: []const u8 = switch (reply) {
        .late => .{ .failed, "no reply in time" },
        .malformed => .{ .failed, "the reply is malformed" },
        .lost => |err| .{ .failed, try std.fmt.allocPrint(arena, "the connection is lost: {t}", .{err}) },
        .refused => |refusal| .{
            if (isUnknown(refusal.code, refusal.text)) .unsupported else if (check.may_refuse) .supported else .failed,
            if (refusal.code) |code| try std.fmt.allocPrint(arena, "{d} {s}", .{ code, refusal.text }) else refusal.text,
        },
        .result => |result| outcome: {
            const path = check.path orelse break :outcome .{ .supported, "" };
            const found = follow(result, path) orelse break :outcome .{ .failed, try std.fmt.allocPrint(arena, "the reply has no {s}", .{path}) };
            const wanted = check.is orelse break :outcome .{ .supported, "" };
            const text = try std.json.Stringify.valueAlloc(arena, found, .{});
            if (std.mem.eql(u8, text, wanted)) break :outcome .{ .supported, "" };
            break :outcome .{ .failed, try std.fmt.allocPrint(arena, "{s} is {s} instead of {s}", .{ path, text[0..@min(text.len, 200)], wanted }) };
        },
    };
    return .{ .method = check.method, .status = status, .detail = detail };
}

/// Whether a refusal means that there is no such method. Not all browsers have the
/// code for that.
pub fn isUnknown(code: ?i64, text: []const u8) bool {
    if (code == -32601) return true;
    // "not found" alone is said about nodes and requests too.
    return for ([_][]const u8{ "wasn't found", "method not found", "unknown method", "unknownmethod", "unknown domain", "unknowndomain", "unknown command", "not implemented", "notimplemented", "unimplemented", "not supported", "unsupported" }) |part| {
        if (std.ascii.findIgnoreCase(text, part) != null) break true;
    } else false;
}

/// What a browser says about itself at `/json/version`.
pub const Version = struct {
    Browser: []const u8 = "",
    webSocketDebuggerUrl: []const u8 = "",
};

pub fn version(arena: Allocator, io: Io, port: u16, timeout: Io.Timeout) !Version {
    const body = try get(arena, io, port, "/json/version", timeout);
    return std.json.parseFromSliceLeaky(Version, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => error.UnexpectedReply,
    };
}

fn socketPath(arena: Allocator, io: Io, port: u16, timeout: Io.Timeout) ![]const u8 {
    return (try parseAddress((try version(arena, io, port, timeout)).webSocketDebuggerUrl)).path;
}

pub const Address = struct {
    port: u16,
    /// Empty or `/` for the address of a server, and else that of a WebSocket.
    path: []const u8,
};

/// `http://127.0.0.1:9222` or `ws://127.0.0.1:9222/devtools/browser/...`. Only
/// browsers on this machine are reached.
pub fn parseAddress(text: []const u8) error{InvalidAddress}!Address {
    const uri = std.Uri.parse(text) catch return error.InvalidAddress;
    const is_socket = std.mem.eql(u8, uri.scheme, "ws");
    if (!is_socket and !std.mem.eql(u8, uri.scheme, "http")) return error.InvalidAddress;
    const host = switch (uri.host orelse return error.InvalidAddress) {
        .raw, .percent_encoded => |own| own,
    };
    for ([_][]const u8{ "127.0.0.1", "localhost", "0.0.0.0", "[::1]" }) |own| {
        if (std.mem.eql(u8, own, host)) break;
    } else return error.InvalidAddress;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |own| own,
    };
    if (is_socket and path.len == 0) return .{ .port = uri.port orelse return error.InvalidAddress, .path = "/" };
    return .{ .port = uri.port orelse return error.InvalidAddress, .path = if (is_socket) path else "" };
}

const MAX_BODY_BYTES: usize = 1024 * 1024;

/// The body of a small file from a server on this machine.
fn get(gpa: Allocator, io: Io, port: u16, path: []const u8, timeout: Io.Timeout) ![]u8 {
    var done: Io.Event = .unset;
    var task = try io.concurrent(getInTask, .{ gpa, io, port, path, &done });
    done.waitTimeout(io, timeout) catch |waited| {
        return task.cancel(io) catch |err| if (err == error.Canceled) waited else err;
    };
    return task.await(io);
}

fn getInTask(gpa: Allocator, io: Io, port: u16, path: []const u8, done: *Io.Event) anyerror![]u8 {
    defer done.set(io);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{ path, port }) catch return writer.err orelse error.ConnectionClosed;
    var buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    return readBody(gpa, &reader.interface) catch |err| if (err == error.ReadFailed) reader.err orelse err else err;
}

fn readBody(gpa: Allocator, reader: *Io.Reader) ![]u8 {
    var status = std.mem.tokenizeScalar(u8, try reader.takeDelimiterInclusive('\n'), ' ');
    _ = status.next();
    if (!std.mem.eql(u8, status.next() orelse "", "200")) return error.UnexpectedReply;
    var len: ?usize = null;
    while (true) {
        const line = std.mem.trimEnd(u8, try reader.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) len = std.fmt.parseInt(usize, std.mem.trim(u8, value, " \t"), 10) catch return error.UnexpectedReply;
    }
    // Some servers keep the connection open in spite of what they were asked.
    const own = len orelse return reader.allocRemaining(gpa, .limited(MAX_BODY_BYTES));
    if (own > MAX_BODY_BYTES) return error.UnexpectedReply;
    return reader.readAllocAll(gpa, own);
}

pub fn writeText(report: *const Report, out: *Io.Writer) !void {
    try out.print("{s}\n\n", .{if (report.product.len > 0) report.product else "unknown browser"});
    for (report.results) |result| try out.print("{t: <12} {s}{s}{s}\n", .{ result.status, result.method, if (result.detail.len > 0) "  " else "", result.detail });
    const counts = report.counts;
    try out.print("\n{d} supported, {d} unsupported, {d} failed, {d} not run\n", .{ counts.supported, counts.unsupported, counts.failed, counts.not_run });
    if (report.connectionLost) try out.writeAll("The connection was lost on the way.\n");
}

pub const usage =
    \\loupe probe [--json] [--timeout MS] [--no-sandbox] (--connect URL | --executable PATH)
    \\
;

/// `loupe probe`. Returns the status to exit with.
pub fn main(gpa: Allocator, io: Io, environ_map: *const Environ.Map, args: []const [:0]const u8, out: *Io.Writer, log: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var is_json = false;
    var has_no_sandbox = false;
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
            has_no_sandbox = true;
            continue;
        }
        const name = std.meta.stringToEnum(enum { @"--timeout", @"--connect", @"--executable" }, arg);
        if (name == null or index + 1 == args.len) return wrongUsage(log, arg);
        index += 1;
        switch (name.?) {
            .@"--timeout" => options.timeout_ms = std.fmt.parseInt(u32, args[index], 10) catch return wrongUsage(log, arg),
            .@"--connect" => url = args[index],
            .@"--executable" => executable = args[index],
        }
    }
    if ((url == null) == (executable == null)) return wrongUsage(log, "either --connect or --executable is needed");
    var browser: ?Browser = null;
    defer if (browser) |*own| own.deinit();
    const report = report: {
        if (url) |text| {
            const address = parseAddress(text) catch return wrongUsage(log, text);
            if (address.path.len > 0) break :report try runAt(arena, io, address.port, address.path, options);
            break :report try run(arena, io, address.port, options);
        }
        browser = try .launch(gpa, io, environ_map, .{ .executable = executable, .has_no_sandbox = has_no_sandbox, .log = log });
        break :report try run(arena, io, browser.?.port, options);
    };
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

    fn call(self: *Fake, arena: Allocator, session: ?[]const u8, method: []const u8, params: []const u8, _: Io.Timeout) !Reply {
        try self.calls.append(arena, try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ method, params, session orelse "" }));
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

test "replies of any shape are read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, std.meta.Tag(Reply) }{
        .{ "{\"id\":1,\"result\":{}}", .result },
        .{ "{\"id\":1,\"error\":{\"code\":-32601,\"message\":\"x\"}}", .refused },
        .{ "{\"id\":1,\"error\":{}}", .refused },
        .{ "{\"id\":1,\"error\":\"x\"}", .malformed },
        .{ "{\"id\":1,\"result\":7}", .malformed },
        .{ "{\"id\":1}", .malformed },
        .{ "[]", .malformed },
    }) |case| try testing.expectEqual(case[1], std.meta.activeTag(toReply(try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), case[0], .{}))));
}

test "addresses of a browser" {
    try testing.expectEqualDeep(Address{ .port = 9222, .path = "" }, try parseAddress("http://127.0.0.1:9222"));
    try testing.expectEqualDeep(Address{ .port = 1, .path = "/devtools/browser/a-b" }, try parseAddress("ws://localhost:1/devtools/browser/a-b"));
    try testing.expectEqualDeep(Address{ .port = 1, .path = "/" }, try parseAddress("ws://127.0.0.1:1"));
    for ([_][]const u8{ "", "127.0.0.1:9222", "http://127.0.0.1", "https://127.0.0.1:1", "ws://example.com:1/x" }) |text| try testing.expectError(error.InvalidAddress, parseAddress(text));
}

test "a body is read by its length" {
    for ([_][]const u8{ "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}more", "HTTP/1.1 200 OK\r\nX: y\r\n\r\n{}" }) |text| {
        var reader: Io.Reader = .fixed(text);
        const body = try readBody(testing.allocator, &reader);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("{}", body);
    }
    var missing: Io.Reader = .fixed("HTTP/1.1 404 Not Found\r\n\r\n");
    try testing.expectError(error.UnexpectedReply, readBody(testing.allocator, &missing));
}
