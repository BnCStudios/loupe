//! Cookies and the storage of a context, to keep and to give back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Page = @import("page.zig").Page;
const locators = @import("locator.zig");
const pipe = @import("pipe.zig");
const Connection = @import("connection.zig").Connection;
const integer = @import("connection.zig").integer;
const member = @import("connection.zig").member;
const string = @import("connection.zig").string;
const withoutSurrogates = @import("connection.zig").withoutSurrogates;
const milliseconds = @import("websocket.zig").milliseconds;

/// Longest wait for a tab to close.
const LEAVE_MS: u32 = 2_000;

/// The names in JSON are those that Playwright documents for its storage state.
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    /// Either both of `domain` and `path`, or `url`. A domain without a `.` at the
    /// start is that host alone.
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    url: ?[]const u8 = null,
    /// Seconds since 1970, or -1 for a cookie of the session.
    expires: f64 = -1,
    httpOnly: bool = false,
    secure: bool = false,
    sameSite: ?SameSite = null,

    pub const SameSite = enum { Strict, Lax, None };
};

pub const Item = struct { name: []const u8, value: []const u8 };
pub const Origin = struct { origin: []const u8, localStorage: []const Item = &.{} };

pub const StorageState = struct {
    cookies: []const Cookie = &.{},
    origins: []const Origin = &.{},
};

pub const ExportOptions = struct {
    /// Origins to read besides those that the page shows now.
    origins: []const []const u8 = &.{},
};

// `Network` and not `Storage`: for a page, that one goes to the cookies of the default
// context, whatever context the page is in.

/// All cookies of the context that `page` belongs to.
pub fn cookies(page: *Page, arena: Allocator) ![]const Cookie {
    const reply = try page.call(arena, "Network.getAllCookies", struct {}{});
    return readCookies(arena, member(reply, "cookies") orelse return error.UnexpectedReply);
}

/// What the browser refuses about them is in `Page.problem` after `error.BrowserRefused`.
pub fn addCookies(page: *Page, list: []const Cookie) !void {
    if (list.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wire = try arena.alloc(WireCookie, list.len);
    for (wire, list) |*out, cookie| out.* = WireCookie.of(cookie) catch |err| {
        try page.setProblem(try std.fmt.allocPrint(arena, "the cookie '{s}' needs a url, or a domain and a path", .{cookie.name}));
        return err;
    };
    _ = try page.call(arena, "Network.setCookies", .{ .cookies = wire });
}

pub fn clearCookies(page: *Page) !void {
    var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena_state.deinit();
    _ = try page.call(arena_state.allocator(), "Network.clearBrowserCookies", struct {}{});
}

/// The cookies of the context, and the `localStorage` of the origins that the page and
/// its frames show now, and of those in `options`. Origins without items are left out.
/// Nothing is asked of their servers.
pub fn exportState(page: *Page, arena: Allocator, options: ExportOptions) !StorageState {
    for (options.origins) |origin| try validateOrigin(page, origin);
    const all_cookies = try cookies(page, arena);
    var out: std.ArrayList(Origin) = .empty;
    const shown = (try ownOrigin(page, arena, null, .read)).?;
    if (shown.localStorage.len > 0) try out.append(arena, shown);

    var others: std.ArrayList([]const u8) = .empty;
    const tree = try page.call(arena, "Page.getFrameTree", struct {}{});
    try addFrameOrigins(arena, &others, member(tree, "frameTree"));
    try others.appendSlice(arena, options.origins);
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    try seen.put(arena, shown.origin, {});
    var tab: ?*Tab = null;
    defer if (tab) |own| own.close();
    for (others.items) |origin| {
        const bare = std.mem.trimEnd(u8, origin, "/");
        if ((try seen.getOrPut(arena, bare)).found_existing) continue;
        if (tab == null) tab = try .open(page);
        const read = try tab.?.access(arena, bare, .read);
        if (read.localStorage.len > 0) try out.append(arena, read);
    }
    return .{ .cookies = all_cookies, .origins = out.items };
}

/// Adds the cookies and the items to the context that `page` belongs to. Nothing is
/// asked of the servers of the origins, and the page keeps its document.
pub fn importState(page: *Page, state: StorageState) !void {
    for (state.origins) |origin| try validateOrigin(page, origin.origin);
    try addCookies(page, state.cookies);
    var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tab: ?*Tab = null;
    defer if (tab) |own| own.close();
    for (state.origins) |origin| {
        if (origin.localStorage.len == 0) continue;
        const bare = std.mem.trimEnd(u8, origin.origin, "/");
        if (try ownOrigin(page, arena, bare, .{ .write = origin.localStorage }) != null) continue;
        if (tab == null) tab = try .open(page);
        _ = try tab.?.access(arena, bare, .{ .write = origin.localStorage });
    }
}

/// How the protocol takes a cookie. Null members are left out.
const WireCookie = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8,
    path: ?[]const u8,
    url: ?[]const u8,
    expires: ?f64,
    httpOnly: bool,
    secure: bool,
    sameSite: ?Cookie.SameSite,

    fn of(cookie: Cookie) error{InvalidCookie}!WireCookie {
        if (cookie.url == null and (cookie.domain == null or cookie.path == null)) return error.InvalidCookie;
        if (!std.math.isFinite(cookie.expires)) return error.InvalidCookie;
        return .{
            .name = cookie.name,
            .value = cookie.value,
            .domain = cookie.domain,
            .path = cookie.path,
            .url = cookie.url,
            .expires = if (cookie.expires < 0) null else cookie.expires,
            .httpOnly = cookie.httpOnly,
            .secure = cookie.secure,
            .sameSite = cookie.sameSite,
        };
    }
};

fn readCookies(arena: Allocator, list: Value) ![]const Cookie {
    if (list != .array) return error.UnexpectedReply;
    const out = try arena.alloc(Cookie, list.array.items.len);
    for (out, list.array.items) |*cookie, own| {
        cookie.* = std.json.parseFromValueLeaky(Cookie, arena, own, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.UnexpectedReply,
        };
        if (cookie.expires < 0) cookie.expires = -1;
    }
    return out;
}

/// `http` or `https`, a host, and nothing after the port.
fn isOrigin(origin: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, origin, "http://") orelse std.mem.cutPrefix(u8, origin, "https://") orelse return false;
    const place = std.mem.cutSuffix(u8, rest, "/") orelse rest;
    for (place) |byte| if (byte <= ' ' or byte >= 0x7f or std.mem.findScalar(u8, "/\\?#@", byte) != null) return false;
    // The colons of an IPv6 address are in brackets.
    const end = if (std.mem.startsWith(u8, place, "[")) (std.mem.findScalar(u8, place, ']') orelse return false) + 1 else std.mem.findScalar(u8, place, ':') orelse place.len;
    if (end == 0) return false;
    if (end == place.len) return true;
    if (place[end] != ':') return false;
    for (place[end + 1 ..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return if (std.fmt.parseInt(u16, place[end + 1 ..], 10)) |_| true else |_| false;
}

fn validateOrigin(page: *Page, origin: []const u8) !void {
    if (isOrigin(origin)) return;
    const text = try std.fmt.allocPrint(page.gpa, "'{s}' is not an origin such as https://example.com", .{origin});
    defer page.gpa.free(text);
    try page.setProblem(text);
    return error.InvalidOrigin;
}

fn addFrameOrigins(arena: Allocator, out: *std.ArrayList([]const u8), tree: ?Value) Allocator.Error!void {
    if (string(member(member(tree, "frame"), "securityOrigin"))) |origin| if (isOrigin(origin)) try out.append(arena, origin);
    const children = member(tree, "childFrames") orelse return;
    if (children == .array) for (children.array.items) |child| try addFrameOrigins(arena, out, child);
}

const Access = union(enum) { read, write: []const Item };

/// JavaScript that gives an `Origin`, or null in a document of another one than `wanted`.
fn accessScript(arena: Allocator, wanted: ?[]const u8, access: Access) Allocator.Error![]const u8 {
    const items: []const Item = switch (access) {
        .read => &.{},
        .write => |items| items,
    };
    return std.fmt.allocPrint(arena,
        \\((wanted, items) => {{
        \\  const origin = self.origin;
        \\  if (wanted !== null && origin !== new URL(wanted).origin) return null;
        \\  if (!/^https?:/.test(origin)) return {{ origin }};
        \\  for (const {{ name, value }} of items) localStorage.setItem(name, value);
        \\  const read = [];
        \\  if ({}) for (let index = 0; index < localStorage.length; index++) {{
        \\    const name = localStorage.key(index), value = localStorage.getItem(name);
        \\    if (!name.isWellFormed() || !value.isWellFormed()) throw new Error(`the item ${{JSON.stringify(name)}} of ${{origin}} is not valid Unicode`);
        \\    read.push({{ name, value }});
        \\  }}
        \\  return {{ origin, localStorage: read }};
        \\}})({f}, {f})
    , .{ access == .read, std.json.fmt(wanted, .{}), std.json.fmt(items, .{}) });
}

fn readOrigin(arena: Allocator, value: Value) !Origin {
    return std.json.parseFromValueLeaky(Origin, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => error.UnexpectedReply,
    };
}

/// The storage of the document that the page shows, or null if that is not one of
/// `wanted`. The page can go somewhere else at any time, so the script itself looks.
fn ownOrigin(page: *Page, arena: Allocator, wanted: ?[]const u8, access: Access) !?Origin {
    const script = try accessScript(arena, wanted, access);
    const wait: locators.Wait = .init(page, .{});
    while (true) {
        const value = locators.evaluate(page, arena, wait, script) catch |err| switch (err) {
            error.BetweenPages => {
                if (wait.isOver()) return error.Timeout;
                try wait.pause();
                continue;
            },
            else => |e| return e,
        };
        return if (value == .null) null else try readOrigin(arena, value);
    }
}

/// A tab beside the page, in the same context, where every address is an empty document.
/// It is reached through the page, whose observer hears what it says.
const Tab = struct {
    page: *Page,
    /// Holds the names of the tab.
    arena: std.heap.ArenaAllocator,
    target: []const u8,
    session: []const u8 = "",
    is_gone: bool = false,
    last_id: u32 = 0,
    /// The answer to `last_id`, which the caller frees.
    answer: ?[]u8 = null,

    /// The tab is asked for as every other one, so that it is closed again when it comes
    /// too late. The rest goes through the page.
    fn open(page: *Page) !*Tab {
        const self = try page.gpa.create(Tab);
        errdefer page.gpa.destroy(self);
        self.* = .{ .page = page, .arena = .init(page.gpa), .target = "" };
        errdefer self.arena.deinit();
        errdefer if (self.answer) |text| page.gpa.free(text);
        const arena = self.arena.allocator();
        const connection = page.session.connection;
        // The first context of a browser has no name.
        const context: ?[]const u8 = if (page.context_id.len > 0) page.context_id else null;
        try page.addObserver(.{ .context = self, .onEvent = onEvent });
        errdefer page.removeObserver(self);
        const params = .{ .url = "about:blank", .browserContextId = context, .background = true };
        try connection.root.setProblem("");
        const made = connection.callToMake(arena, .target, "Target.createTarget", params, milliseconds(page.io, page.timeout_ms)) catch |err| {
            try page.setProblem(connection.root.problem);
            return err;
        };
        self.target = string(member(made, "targetId")) orelse return error.UnexpectedReply;
        errdefer self.closeTarget();
        const attached = try page.call(arena, "Target.attachToTarget", .{ .targetId = self.target, .flatten = false });
        self.session = string(member(attached, "sessionId")) orelse return error.UnexpectedReply;
        _ = try self.call(arena, "Fetch.enable", .{ .patterns = .{.{ .urlPattern = "*" }} });
        // A service worker of the origin would answer before we are asked.
        _ = try self.call(arena, "Network.enable", struct {}{});
        _ = try self.call(arena, "Network.setBypassServiceWorker", .{ .bypass = true });
        return self;
    }

    fn close(self: *Tab) void {
        const gpa = self.page.gpa;
        self.closeTarget();
        self.page.removeObserver(self);
        if (self.answer) |text| gpa.free(text);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Also waits until the tab has gone, but not for long.
    fn closeTarget(self: *Tab) void {
        // Not through the page, which may have crashed.
        self.page.session.connection.remove(.target, self.target, milliseconds(self.page.io, LEAVE_MS)) catch {};
        if (self.session.len == 0) return;
        const wait: locators.Wait = .init(self.page, .{ .timeout_ms = LEAVE_MS });
        while (!self.is_gone and !wait.isOver()) _ = self.page.pump(wait.left()) catch return;
    }

    /// Goes to the origin, and reads or writes its storage.
    fn access(self: *Tab, arena: Allocator, origin: []const u8, what: Access) !Origin {
        const url = try std.mem.concat(arena, u8, &.{ origin, "/" });
        const wait: locators.Wait = .init(self.page, .{});
        const moved = try self.call(arena, "Page.navigate", .{ .url = url });
        if (string(member(moved, "errorText"))) |text| if (text.len > 0) {
            try self.page.setProblem(text);
            return error.PageUnreachable;
        };
        const script = try accessScript(arena, origin, what);
        while (true) {
            if (self.call(arena, "Runtime.evaluate", .{ .expression = script, .returnByValue = true })) |reply| {
                if (member(reply, "exceptionDetails")) |details| {
                    try self.page.setProblem(locators.exceptionText(details));
                    return error.ScriptFailed;
                }
                const value = member(member(reply, "result"), "value") orelse return error.UnexpectedReply;
                if (value != .null) return readOrigin(arena, value);
            } else |err| if (err != error.BrowserRefused) return err;
            // The new document is not there yet.
            if (wait.isOver()) return error.Timeout;
            try wait.pause();
        }
    }

    fn call(self: *Tab, arena: Allocator, method: []const u8, params: anytype) !Value {
        const wait: locators.Wait = .init(self.page, .{});
        if (self.answer) |text| self.page.gpa.free(text);
        self.answer = null;
        self.last_id += 1;
        const message = try std.json.Stringify.valueAlloc(arena, .{ .id = self.last_id, .method = method, .params = params }, .{});
        _ = try self.page.call(arena, "Target.sendMessageToTarget", .{ .sessionId = self.session, .message = message });
        while (self.answer == null) {
            if (self.is_gone) return error.PageCrashed;
            if (wait.isOver()) return error.Timeout;
            _ = try self.page.pump(wait.left());
        }
        const reply = std.json.parseFromSliceLeaky(Value, arena, self.answer.?, .{ .parse_numbers = false, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.UnexpectedReply,
        };
        if (member(reply, "error")) |refusal| {
            try self.page.setProblem(string(member(refusal, "message")) orelse "no reason given");
            return error.BrowserRefused;
        }
        return member(reply, "result") orelse error.UnexpectedReply;
    }

    fn onEvent(context: *anyopaque, page: *Page, method: []const u8, params: ?Value) anyerror!void {
        const self: *Tab = @ptrCast(@alignCast(context));
        const is_end = std.mem.eql(u8, method, "Target.detachedFromTarget");
        if (!is_end and !std.mem.eql(u8, method, "Target.receivedMessageFromTarget")) return;
        if (!std.mem.eql(u8, string(member(params, "sessionId")) orelse return, self.session)) return;
        if (is_end) {
            self.is_gone = true;
            return;
        }
        const text = string(member(params, "message")) orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const own = try withoutSurrogates(arena, text);
        const message = std.json.parseFromSliceLeaky(Value, arena, own, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.UnexpectedReply,
        };
        if (integer(member(message, "id")) == self.last_id) {
            if (self.answer == null) self.answer = try page.gpa.dupe(u8, own);
            return;
        }
        if (!std.mem.eql(u8, string(member(message, "method")) orelse return, "Fetch.requestPaused")) return;
        const id = string(member(member(message, "params"), "requestId")) orelse return error.UnexpectedReply;
        const answer = try std.json.Stringify.valueAlloc(page.gpa, .{ .id = 0, .method = "Fetch.fulfillRequest", .params = .{
            .requestId = id,
            .responseCode = 200,
            .responseHeaders = .{.{ .name = "Content-Type", .value = "text/html" }},
        } }, .{});
        defer page.gpa.free(answer);
        try page.post("Target.sendMessageToTarget", .{ .sessionId = self.session, .message = answer });
    }
};

const testing = std.testing;

test "only a scheme and a host make an origin" {
    for ([_][]const u8{ "http://a", "https://a.test:8443", "http://127.0.0.1:1/", "http://[::1]:80" }) |origin| try testing.expect(isOrigin(origin));
    for ([_][]const u8{ "", "a.test", "http://", "http:///", "file:///a", "null", "https://a/b", "https://a?b", "https://u@a", "http://a b", "http://a//", "http://a:x", "http://a:65536", "http://a:", "http://:1", "http://[::1", "http://[::1]x" }) |origin| {
        errdefer std.debug.print("{s}\n", .{origin});
        try testing.expect(!isOrigin(origin));
    }
}

test "cookies keep their form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"name":"a","value":"1","domain":".x","path":"/","expires":-1,"size":2,"httpOnly":true,"secure":false,"session":true},
        \\ {"name":"b","value":"","domain":"x","path":"/b","expires":1832972869.5,"httpOnly":false,"secure":true,"sameSite":"None"}]
    , .{ .parse_numbers = false });
    const read = try readCookies(arena, list);
    try testing.expectEqualDeep(@as([]const Cookie, &.{
        .{ .name = "a", .value = "1", .domain = ".x", .path = "/", .httpOnly = true },
        .{ .name = "b", .value = "", .domain = "x", .path = "/b", .expires = 1832972869.5, .secure = true, .sameSite = .None },
    }), read);
    try testing.expectEqual(null, (try WireCookie.of(read[0])).expires);
    try testing.expectEqual(1832972869.5, (try WireCookie.of(read[1])).expires.?);
    try testing.expectError(error.InvalidCookie, WireCookie.of(.{ .name = "a", .value = "", .domain = "x" }));
    try testing.expectError(error.InvalidCookie, WireCookie.of(.{ .name = "a", .value = "", .url = "http://a", .expires = std.math.nan(f64) }));
}

test "the state is JSON as others write it" {
    const text = "{\"cookies\":[{\"name\":\"a\",\"value\":\"1\",\"domain\":\"x\",\"path\":\"/\",\"expires\":-1,\"httpOnly\":false,\"secure\":false,\"sameSite\":\"Lax\"}],\"origins\":[{\"origin\":\"http://x\",\"localStorage\":[{\"name\":\"k\",\"value\":\"v\"}]}]}";
    const parsed = try std.json.parseFromSlice(StorageState, testing.allocator, text, .{});
    defer parsed.deinit();
    const written = try std.json.Stringify.valueAlloc(testing.allocator, parsed.value, .{ .emit_null_optional_fields = false });
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(text, written);
}

test "a tab that comes too late is closed again, also in a context without a name" {
    const Fake = struct {
        loop: pipe.Loop,
        made: u32 = 0,
        has_named: bool = false,
        has_asked: bool = false,
        has_closed: bool = false,

        fn run(self: *@This()) anyerror!void {
            while (true) {
                const text = self.loop.peer.receive(.none) catch return;
                const command = try std.json.parseFromSlice(struct { id: u32, method: []const u8, sessionId: ?[]const u8 = null }, testing.allocator, text, .{ .ignore_unknown_fields = true });
                defer command.deinit();
                const method = command.value.method;
                if (std.mem.find(u8, text, "browserContextId") != null) self.has_named = true;
                if (std.mem.eql(u8, method, "Target.getTargetInfo")) self.has_asked = true;
                if (std.mem.eql(u8, method, "Target.closeTarget") and std.mem.find(u8, text, "\"T2\"") != null) self.has_closed = true;
                const is_target = std.mem.eql(u8, method, "Target.createTarget");
                if (is_target) self.made += 1;
                if (is_target and self.made == 2) try testing.io.sleep(.fromMilliseconds(400), .awake);
                var buffer: [256]u8 = undefined;
                const result = if (is_target)
                    if (self.made == 1) "{\"targetId\":\"T1\"}" else "{\"targetId\":\"T2\"}"
                else if (std.mem.eql(u8, method, "Target.attachToTarget"))
                    "{\"sessionId\":\"S1\"}"
                else if (std.mem.eql(u8, method, "Page.getFrameTree"))
                    "{\"frameTree\":{\"frame\":{\"id\":\"F\"}}}"
                else
                    "{}";
                self.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},\"result\":{s}{s}}}\x00", .{ command.value.id, result, if (command.value.sessionId != null) ",\"sessionId\":\"S1\"" else "" })) catch return;
            }
        }
    };
    var fake: Fake = .{ .loop = try .init() };
    defer fake.loop.peer.deinit();
    var task = try testing.io.concurrent(Fake.run, .{&fake});
    {
        const connection: *Connection = try .create(testing.allocator, testing.io, .{ .pipe = fake.loop.client });
        defer connection.destroy();
        var page: Page = try .open(connection, "", 10_000, milliseconds(testing.io, 10_000));
        defer page.deinit();
        page.timeout_ms = 100;
        try testing.expectError(error.Timeout, Tab.open(&page));
        connection.settle(milliseconds(testing.io, 10_000));
    }
    try task.await(testing.io);
    try testing.expectEqual(2, fake.made);
    try testing.expect(fake.has_closed);
    try testing.expect(!fake.has_named and !fake.has_asked);
}
