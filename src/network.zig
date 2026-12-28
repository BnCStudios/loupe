//! Answers, changes or stops the requests of a page, and remembers them.
//!
//! Nothing here locks: a router, its page and its callbacks belong to one thread, the
//! one that uses the page. Seen are the requests of the page and of its frames in the
//! same process, and each step of a redirect as one of its own; not those of workers,
//! of frames that the browser keeps in another process, or of WebSockets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Page = @import("page.zig").Page;
const member = @import("connection.zig").member;
const string = @import("connection.zig").string;
const Header = std.http.Header;

/// Most requests remembered. Later ones are only counted.
pub const MAX_REQUESTS: usize = 16 * 1024;
/// Most bytes of addresses remembered with them.
pub const MAX_LOG_BYTES: usize = 16 * 1024 * 1024;
/// Longest pattern of a route.
pub const MAX_PATTERN_BYTES: usize = 4096;

pub const Fulfill = struct {
    status: u16 = 200,
    headers: []const Header = &.{},
    /// Replaces a `Content-Type` in `headers`.
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
};

/// Null leaves that part of the request as it is.
pub const Overrides = struct {
    /// The page does not get to know it.
    url: ?[]const u8 = null,
    method: ?[]const u8 = null,
    /// All headers, not only those that change. The request fails when there is one that
    /// only the browser sets, such as `Host` or `Content-Length`.
    headers: ?[]const Header = null,
    post_data: ?[]const u8 = null,
};

/// The names of `Network.ErrorReason`.
pub const AbortReason = enum { Failed, Aborted, TimedOut, AccessDenied, ConnectionClosed, ConnectionReset, ConnectionRefused, ConnectionAborted, ConnectionFailed, NameNotResolved, InternetDisconnected, AddressUnreachable, BlockedByClient, BlockedByResponse };

/// What it points to must live until the browser has been told, so a handler
/// allocates in the arena that it gets.
pub const Decision = union(enum) {
    fulfill: Fulfill,
    @"continue": Overrides,
    abort: AbortReason,

    /// Refuses a status that is not from 200 to 599, a header or a method that is not a
    /// token, a header value that is not one line of UTF-8, and an address without a
    /// host. The browser would refuse such an answer without a word, and the request
    /// would wait. `Router` asks this of every decision as well.
    pub fn validate(self: Decision) error{ InvalidStatus, InvalidHeader, InvalidMethod, InvalidUrl }!void {
        switch (self) {
            .fulfill => |own| {
                if (own.status < 200 or own.status > 599) return error.InvalidStatus;
                for (own.headers) |header| if (!isValidHeader(header)) return error.InvalidHeader;
                if (own.content_type) |value| if (!isValidHeader(.{ .name = "Content-Type", .value = value })) return error.InvalidHeader;
            },
            .@"continue" => |own| {
                if (own.headers) |headers| for (headers) |header| if (!isValidHeader(header)) return error.InvalidHeader;
                if (own.method) |method| if (!isToken(method)) return error.InvalidMethod;
                if (own.url) |url| {
                    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
                    if (uri.host == null) return error.InvalidUrl;
                }
            },
            .abort => {},
        }
    }

    pub fn dupe(self: Decision, arena: Allocator) Allocator.Error!Decision {
        return switch (self) {
            .fulfill => |own| .{ .fulfill = .{
                .status = own.status,
                .headers = try dupeHeaders(arena, own.headers),
                .content_type = if (own.content_type) |text| try arena.dupe(u8, text) else null,
                .body = try arena.dupe(u8, own.body),
            } },
            .@"continue" => |own| .{ .@"continue" = .{
                .url = if (own.url) |text| try arena.dupe(u8, text) else null,
                .method = if (own.method) |text| try arena.dupe(u8, text) else null,
                .headers = if (own.headers) |headers| try dupeHeaders(arena, headers) else null,
                .post_data = if (own.post_data) |bytes| try arena.dupe(u8, bytes) else null,
            } },
            .abort => |reason| .{ .abort = reason },
        };
    }

    fn outcome(self: Decision) Outcome {
        return switch (self) {
            .fulfill => .fulfilled,
            .@"continue" => .continued,
            .abort => .aborted,
        };
    }
};

pub const Request = struct {
    url: []const u8,
    method: []const u8,
    /// As the protocol names it, such as `Document`, `Script` or `XHR`, which is
    /// also what it calls a `fetch`.
    resource_type: []const u8,
    headers: []const Header = &.{},
    /// Without the parts that are files.
    post_data: ?[]const u8 = null,
};

pub const Handler = union(enum) {
    /// Copied by `route`.
    decision: Decision,
    /// Called in the middle of whatever call reads from the browser. It may take its
    /// time but must not use the page. When it fails, the request is aborted, and that
    /// call fails with `error.RouteFailed`. `Router.failure` has the first such error.
    callback: struct {
        context: *anyopaque,
        decide: *const fn (context: *anyopaque, arena: Allocator, request: *const Request) anyerror!Decision,
    },
};

pub const Outcome = enum { continued, fulfilled, aborted };

pub const Entry = struct {
    url: []const u8,
    method: []const u8,
    resource_type: []const u8,
    outcome: Outcome,
};

/// One for each page. Requests are only answered while something reads from the
/// browser, such as a call of the page or `Page.pump`.
pub const Router = struct {
    gpa: Allocator,
    page: *Page,
    routes: std.ArrayList(Route) = .empty,
    log_arena: std.heap.ArenaAllocator,
    log: std.ArrayList(Entry) = .empty,
    log_bytes: usize = 0,
    /// Requests that did not fit in the log.
    dropped: usize = 0,
    /// What went wrong first in a callback, or with what it gave.
    failure: ?anyerror = null,
    is_closing: bool = false,

    const Route = struct {
        /// Holds the pattern and the decision.
        arena: std.heap.ArenaAllocator.State,
        pattern: []const u8,
        handler: Handler,
    };

    /// Starts to intercept. The page must not move, and must outlive the router.
    pub fn init(gpa: Allocator, page: *Page) !*Router {
        const self = try gpa.create(Router);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .page = page, .log_arena = .init(gpa) };
        errdefer self.free();
        try page.addObserver(.{ .context = self, .onEvent = onEvent });
        errdefer page.removeObserver(self);
        try self.enable();
        return self;
    }

    /// Stops intercepting. What waits by then is still answered by the routes, and
    /// what comes later goes to the network.
    pub fn deinit(self: *Router) void {
        const gpa = self.gpa;
        self.is_closing = true;
        // Everything that was held before the reply comes before the reply.
        self.enable() catch {};
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        _ = self.page.call(arena_state.allocator(), "Fetch.disable", struct {}{}) catch {
            self.page.post("Fetch.disable", struct {}{}) catch {};
        };
        self.page.removeObserver(self);
        self.free();
        gpa.destroy(self);
    }

    fn free(self: *Router) void {
        for (self.routes.items) |*own| own.arena.promote(self.gpa).deinit();
        self.routes.deinit(self.gpa);
        self.log_arena.deinit();
    }

    fn enable(self: *Router) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        _ = try self.page.call(arena_state.allocator(), "Fetch.enable", .{ .patterns = .{.{ .urlPattern = "*" }} });
    }

    fn assertInvariants(self: *const Router) void {
        std.debug.assert(self.log.items.len <= MAX_REQUESTS);
        std.debug.assert(self.log_bytes <= MAX_LOG_BYTES);
    }

    /// Handles requests whose address matches the glob. The latest route wins, and
    /// requests without one continue.
    pub fn route(self: *Router, pattern: []const u8, handler: Handler) !void {
        if (pattern.len > MAX_PATTERN_BYTES) return error.PatternTooLong;
        if (handler == .decision) try handler.decision.validate();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const own_pattern = try arena.dupe(u8, pattern);
        const own_handler: Handler = switch (handler) {
            .decision => |decision| .{ .decision = try decision.dupe(arena) },
            .callback => handler,
        };
        try self.routes.append(self.gpa, .{ .arena = arena_state.state, .pattern = own_pattern, .handler = own_handler });
    }

    /// Removes all routes with exactly this pattern, and returns how many.
    pub fn unroute(self: *Router, pattern: []const u8) usize {
        var removed: usize = 0;
        var index = self.routes.items.len;
        while (index > 0) {
            index -= 1;
            if (!std.mem.eql(u8, self.routes.items[index].pattern, pattern)) continue;
            var own = self.routes.orderedRemove(index);
            own.arena.promote(self.gpa).deinit();
            removed += 1;
        }
        return removed;
    }

    /// A copy of all requests so far, oldest first.
    pub fn requests(self: *const Router, arena: Allocator) Allocator.Error![]const Entry {
        const out = try arena.dupe(Entry, self.log.items);
        for (out) |*entry| entry.* = try dupeEntry(arena, entry.*);
        return out;
    }

    fn remember(self: *Router, entry: Entry) Allocator.Error!void {
        defer self.assertInvariants();
        const bytes = entry.url.len + entry.method.len + entry.resource_type.len;
        if (self.dropped > 0 or self.log.items.len == MAX_REQUESTS or bytes > MAX_LOG_BYTES - self.log_bytes) {
            self.dropped += 1;
            return;
        }
        const arena = self.log_arena.allocator();
        try self.log.append(arena, try dupeEntry(arena, entry));
        self.log_bytes += bytes;
    }

    fn onEvent(context: *anyopaque, page: *Page, method: []const u8, params: ?Value) anyerror!void {
        const self: *Router = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, method, "Fetch.requestPaused")) return;
        const id = string(member(params, "requestId")) orelse return error.UnexpectedReply;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var is_answered = false;
        // Whatever goes wrong, the request must not wait for ever.
        errdefer if (!is_answered) page.post("Fetch.failRequest", .{ .requestId = id, .errorReason = "Failed" }) catch {};
        const request = try readRequest(arena, params);
        const decision, const failure = self.decide(arena, &request);
        if (self.failure == null) self.failure = failure;
        try self.remember(.{ .url = request.url, .method = request.method, .resource_type = request.resource_type, .outcome = decision.outcome() });
        try answer(page, arena, id, decision);
        is_answered = true;
        if (failure) |err| {
            // It must not end the reading of the requests that still wait.
            if (self.is_closing) return;
            try page.setProblem(try std.fmt.allocPrint(arena, "the route of {s} failed: {t}", .{ request.url, err }));
            // One of its own could be taken for what the call itself does, such as a timeout.
            return error.RouteFailed;
        }
    }

    /// A route that fails aborts the request, and the error comes along.
    fn decide(self: *const Router, arena: Allocator, request: *const Request) struct { Decision, ?anyerror } {
        var index = self.routes.items.len;
        const handler = while (index > 0) {
            index -= 1;
            const own = self.routes.items[index];
            if (matches(own.pattern, request.url)) break own.handler;
        } else return .{ .{ .@"continue" = .{} }, null };
        const callback = switch (handler) {
            .decision => |decision| return .{ decision, null },
            .callback => |callback| callback,
        };
        const decision = callback.decide(callback.context, arena, request) catch |err| return .{ .{ .abort = .Failed }, err };
        decision.validate() catch |err| return .{ .{ .abort = .Failed }, err };
        return .{ decision, null };
    }
};

/// Does not wait for the reply. The request may be gone, because the page is, and then
/// the browser refuses, which nobody has to know.
fn answer(page: *Page, arena: Allocator, id: []const u8, decision: Decision) !void {
    switch (decision) {
        .fulfill => |own| try page.post("Fetch.fulfillRequest", .{
            .requestId = id,
            .responseCode = own.status,
            .responsePhrase = @as(std.http.Status, @fromBackingInt(@as(u10, @intCast(own.status)))).phrase() orelse "Unknown",
            .responseHeaders = try responseHeaders(arena, own),
            .body = try base64(arena, own.body),
        }),
        .@"continue" => |own| {
            const params = .{
                .requestId = id,
                .url = own.url,
                .method = own.method,
                .headers = own.headers,
                .postData = if (own.post_data) |bytes| try base64(arena, bytes) else null,
            };
            if (own.headers == null) return page.post("Fetch.continueRequest", params);
            // The browser refuses headers that are its own business, such as `Host`, and
            // the request would wait for ever.
            try page.postOr("Fetch.continueRequest", params, "Fetch.failRequest", .{ .requestId = id, .errorReason = "Failed" });
        },
        .abort => |reason| try page.post("Fetch.failRequest", .{ .requestId = id, .errorReason = @tagName(reason) }),
    }
}

fn responseHeaders(arena: Allocator, own: Fulfill) Allocator.Error![]const Header {
    const content_type = own.content_type orelse return own.headers;
    var out: std.ArrayList(Header) = .empty;
    for (own.headers) |header| if (!std.ascii.eqlIgnoreCase(header.name, "content-type")) try out.append(arena, header);
    try out.append(arena, .{ .name = "Content-Type", .value = content_type });
    return out.items;
}

fn readRequest(arena: Allocator, params: ?Value) !Request {
    const own = member(params, "request");
    return .{
        .url = string(member(own, "url")) orelse return error.UnexpectedReply,
        .method = string(member(own, "method")) orelse return error.UnexpectedReply,
        .resource_type = string(member(params, "resourceType")) orelse "Other",
        .headers = try readHeaders(arena, member(own, "headers")),
        .post_data = try readPostData(arena, own),
    };
}

fn readHeaders(arena: Allocator, headers: ?Value) Allocator.Error![]const Header {
    const own = headers orelse return &.{};
    if (own != .object) return &.{};
    var out: std.ArrayList(Header) = .empty;
    var entries = own.object.iterator();
    while (entries.next()) |entry| try out.append(arena, .{ .name = entry.key_ptr.*, .value = string(entry.value_ptr.*) orelse continue });
    return out.items;
}

/// The entries have the bytes as they are, and `postData` only has text.
fn readPostData(arena: Allocator, request: ?Value) !?[]const u8 {
    const entries = member(request, "postDataEntries") orelse return string(member(request, "postData"));
    if (entries != .array) return error.UnexpectedReply;
    var out: std.ArrayList(u8) = .empty;
    const decoder = std.base64.standard.Decoder;
    for (entries.array.items) |entry| {
        const text = string(member(entry, "bytes")) orelse continue;
        const len = decoder.calcSizeForSlice(text) catch return error.UnexpectedReply;
        decoder.decode(try out.addManyAsSlice(arena, len), text) catch return error.UnexpectedReply;
    }
    return out.items;
}

fn base64(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

fn dupeHeaders(arena: Allocator, headers: []const Header) Allocator.Error![]const Header {
    const out = try arena.dupe(Header, headers);
    for (out) |*header| header.* = .{ .name = try arena.dupe(u8, header.name), .value = try arena.dupe(u8, header.value) };
    return out;
}

fn dupeEntry(arena: Allocator, entry: Entry) Allocator.Error!Entry {
    return .{ .url = try arena.dupe(u8, entry.url), .method = try arena.dupe(u8, entry.method), .resource_type = try arena.dupe(u8, entry.resource_type), .outcome = entry.outcome };
}

fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    return for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) break false;
    } else true;
}

fn isValidHeader(header: Header) bool {
    return isToken(header.name) and std.mem.findAny(u8, header.value, "\r\n\x00") == null and std.unicode.utf8ValidateSlice(header.value);
}

/// Whether an address matches a glob: `*` is anything but `/`, `**` is anything,
/// `?` is a plain character as in addresses, and `{a,b}` is one of these. A pattern of
/// more than `MAX_PATTERN_BYTES` only matches itself.
pub fn matches(pattern: []const u8, url: []const u8) bool {
    if (pattern.len > MAX_PATTERN_BYTES) return std.mem.eql(u8, pattern, url);
    const glob: Glob = .init(pattern);
    // All places in the pattern where the address so far can end.
    var sets: [2]Glob.Set = @splat(.empty);
    var now: *Glob.Set = &sets[0];
    var next: *Glob.Set = &sets[1];
    var seen: Glob.Set = .empty;
    glob.enter(now, &seen, 0);
    for (url) |byte| {
        next.* = .empty;
        seen = .empty;
        var places = now.iterator(.{});
        while (places.next()) |at| {
            if (at == pattern.len) continue;
            if (glob.isStar(at)) {
                if (byte != '/' or glob.isDoubleStar(at)) glob.enter(next, &seen, at);
            } else if (pattern[at] == byte) glob.enter(next, &seen, at + 1);
        }
        if (next.findFirstSet() == null) return false;
        std.mem.swap(*Glob.Set, &now, &next);
    }
    return now.isSet(pattern.len);
}

const Glob = struct {
    pattern: []const u8,
    /// For the `{` of a group, and for each `,` and the `}` of it, where the group ends.
    /// 0 for everything else, also for brackets without a partner.
    ends: [MAX_PATTERN_BYTES]u16,

    const Set = std.bit_set.ArrayBitSet(usize, MAX_PATTERN_BYTES + 1);

    fn init(pattern: []const u8) Glob {
        var self: Glob = .{ .pattern = pattern, .ends = @splat(0) };
        var open: [MAX_PATTERN_BYTES]u16 = undefined;
        var depth: usize = 0;
        for (pattern, 0..) |byte, at| switch (byte) {
            '{' => {
                open[depth] = @intCast(at);
                depth += 1;
            },
            '}' => if (depth > 0) {
                depth -= 1;
                const end: u16 = @intCast(at + 1);
                self.ends[open[depth]] = end;
                self.ends[at] = end;
                // Those of groups in it have theirs already, or belong to a `{` without
                // a partner, which `depth` has passed by.
                var inner: usize = open[depth] + 1;
                while (inner < at) : (inner += 1) switch (pattern[inner]) {
                    '{' => if (self.ends[inner] > 0) {
                        inner = self.ends[inner] - 1;
                    },
                    ',' => self.ends[inner] = end,
                    else => {},
                };
            },
            else => {},
        };
        return self;
    }

    fn isStar(self: *const Glob, at: usize) bool {
        return self.pattern[at] == '*';
    }

    fn isDoubleStar(self: *const Glob, at: usize) bool {
        return at + 1 < self.pattern.len and self.pattern[at + 1] == '*';
    }

    /// Adds `at`, and all places that are reached from there without a character.
    /// `seen` has also the brackets that were passed, so that none is passed twice.
    fn enter(self: *const Glob, set: *Set, seen: *Set, at: usize) void {
        if (seen.isSet(at)) return;
        seen.set(at);
        if (at == self.pattern.len) return set.set(at);
        const end = self.ends[at];
        if (end == 0) {
            set.set(at);
            if (self.isStar(at)) self.enter(set, seen, at + @as(usize, if (self.isDoubleStar(at)) 2 else 1));
            return;
        }
        if (self.pattern[at] != '{') return self.enter(set, seen, end);
        self.enter(set, seen, at + 1);
        var inner = at + 1;
        while (inner < end - 1) : (inner += 1) switch (self.pattern[inner]) {
            '{' => if (self.ends[inner] > 0) {
                inner = self.ends[inner] - 1;
            },
            ',' => self.enter(set, seen, inner + 1),
            else => {},
        };
    }
};

const testing = std.testing;

test "globs" {
    const url = "https://a.test/api/v1/users?page=2";
    for ([_][]const u8{
        url,                             "**",                      "**/api/**",         "https://a.test/api/*/users?page=2", "**/users?page=*",
        "https://*.test/**",             "**/{users,posts}?page=2", "{http,https}://**", "**/v1/{posts,use{r,x}s}*",          "**/api/v1/users{,?page=2}",
        "https://a.test/{api/**,other}", "**{**}**",                "https:**2",         "***",                               "{**/none,**/users*}",
    }) |pattern| {
        errdefer std.debug.print("{s}\n", .{pattern});
        try testing.expect(matches(pattern, url));
    }
    for ([_][]const u8{
        "",            "*",                  "https://a.test/*", "**/api",  "**/users",                           "**/users?page=?", "https://a.test/api/*?page=2",
        "**/{posts}*", "**/users{?page=3,}", "HTTPS://**",       "{https}", "https://a.test/api/v1/users.page=2",
    }) |pattern| {
        errdefer std.debug.print("{s}\n", .{pattern});
        try testing.expect(!matches(pattern, url));
    }
    // Brackets without a partner, and commas outside of a group, are plain.
    for ([_][2][]const u8{ .{ "a{b", "a{b" }, .{ "a}b,c", "a}b,c" }, .{ "{a,{b}", "{a,b" }, .{ "", "" }, .{ "{}", "" }, .{ "a*", "a" }, .{ "{a,b}{c,d}", "bc" } }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expect(matches(case[0], case[1]));
    }
    try testing.expect(!matches("{a,b}", "a,b"));
}

test "a pattern of many stars is no trap" {
    const url: [2000]u8 = @splat('a');
    const stars: [120]u8 = @bitCast(@as([40][3]u8, @splat("**a".*)));
    try testing.expect(!matches(&(stars ++ "b".*), &url));
    try testing.expect(matches(&stars, &url));
    const groups: [180]u8 = @bitCast(@as([60][3]u8, @splat("{,}".*)));
    try testing.expect(!matches(&(groups ++ "x".*), "y"));
    try testing.expect(matches(&(groups ++ "x".*), "x"));
    const long: [MAX_PATTERN_BYTES + 1]u8 = @splat('*');
    try testing.expect(matches(&long, &long));
    try testing.expect(!matches(&long, "a"));
    const half = MAX_PATTERN_BYTES / 2;
    const nested = @as([half]u8, @splat('{')) ++ @as([half]u8, @splat('}'));
    try testing.expect(matches(&nested, ""));
}

test "an answer that the browser would refuse is an error" {
    for ([_]struct { Decision, anyerror }{
        .{ .{ .fulfill = .{ .status = 99 } }, error.InvalidStatus },
        .{ .{ .fulfill = .{ .status = 600 } }, error.InvalidStatus },
        .{ .{ .fulfill = .{ .headers = &.{.{ .name = "a b", .value = "" }} } }, error.InvalidHeader },
        .{ .{ .fulfill = .{ .headers = &.{.{ .name = "a", .value = "b\r\nc: d" }} } }, error.InvalidHeader },
        .{ .{ .fulfill = .{ .content_type = "a\nb" } }, error.InvalidHeader },
        .{ .{ .@"continue" = .{ .headers = &.{.{ .name = "", .value = "x" }} } }, error.InvalidHeader },
        .{ .{ .@"continue" = .{ .method = "GET /" } }, error.InvalidMethod },
        .{ .{ .@"continue" = .{ .url = "/relative" } }, error.InvalidUrl },
        .{ .{ .@"continue" = .{ .url = "about:blank" } }, error.InvalidUrl },
    }) |case| try testing.expectError(case[1], case[0].validate());
    try (Decision{ .fulfill = .{ .status = 404, .headers = &.{ .{ .name = "Set-Cookie", .value = "a=1" }, .{ .name = "Set-Cookie", .value = "b=2" } } } }).validate();
    try (Decision{ .@"continue" = .{ .url = "http://127.0.0.1:1/x?y", .method = "PATCH" } }).validate();
}

test "requests are read with their bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"resourceType":"Fetch","request":{"url":"http://a/","method":"POST","headers":{"A":"1","B":"2, 3"},
        \\ "postData":"??","postDataEntries":[{"bytes":"AP8="},{},{"bytes":"YQ=="}]}}
    , .{});
    const request = try readRequest(arena, params);
    try testing.expectEqualDeep(Request{
        .url = "http://a/",
        .method = "POST",
        .resource_type = "Fetch",
        .headers = &.{ .{ .name = "A", .value = "1" }, .{ .name = "B", .value = "2, 3" } },
        .post_data = "\x00\xffa",
    }, request);
    try testing.expectError(error.UnexpectedReply, readRequest(arena, null));
    try testing.expectEqualDeep(@as([]const Header, &.{ .{ .name = "a", .value = "1" }, .{ .name = "Content-Type", .value = "x/y" } }), try responseHeaders(arena, .{
        .headers = &.{ .{ .name = "a", .value = "1" }, .{ .name = "content-type", .value = "old" } },
        .content_type = "x/y",
    }));
}

fn failingDecide(_: *anyopaque, _: Allocator, _: *const Request) anyerror!Decision {
    return error.Broken;
}

test "the latest route wins, and the log has an end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var page: Page = undefined;
    var router: Router = .{ .gpa = testing.allocator, .page = &page, .log_arena = .init(testing.allocator) };
    defer router.free();
    const request: Request = .{ .url = "http://a/b", .method = "GET", .resource_type = "Fetch" };
    try testing.expectEqual(Outcome.continued, router.decide(arena, &request)[0].outcome());
    try router.route("**/b", .{ .decision = .{ .fulfill = .{} } });
    try router.route("**", .{ .decision = .{ .abort = .Aborted } });
    try router.route("**/b", .{ .callback = .{ .context = &router, .decide = failingDecide } });
    try testing.expectError(error.InvalidStatus, router.route("**", .{ .decision = .{ .fulfill = .{ .status = 0 } } }));
    const decision, const failure = router.decide(arena, &request);
    try testing.expectEqual(Outcome.aborted, decision.outcome());
    try testing.expectEqual(error.Broken, failure.?);
    try testing.expectEqual(2, router.unroute("**/b"));
    try testing.expectEqual(0, router.unroute("**/b"));
    try testing.expectEqual(AbortReason.Aborted, router.decide(arena, &request)[0].abort);

    for (0..MAX_REQUESTS + 2) |_| try router.remember(.{ .url = request.url, .method = request.method, .resource_type = request.resource_type, .outcome = .aborted });
    try testing.expectEqual(MAX_REQUESTS, (try router.requests(arena)).len);
    try testing.expectEqual(2, router.dropped);
}
