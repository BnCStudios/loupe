//! Answers, changes or stops the requests of a page, and remembers them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("page.zig").Page;
const Header = std.http.Header;

/// Most requests remembered. Later ones are only counted.
pub const MAX_REQUESTS: usize = 16 * 1024;

pub const Fulfill = struct {
    status: u16 = 200,
    headers: []const Header = &.{},
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
};

/// Null leaves that part of the request as it is.
pub const Overrides = struct {
    url: ?[]const u8 = null,
    method: ?[]const u8 = null,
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
};

pub const Request = struct {
    url: []const u8,
    method: []const u8,
    /// As the protocol names it, such as `Document`, `Script` or `Fetch`.
    resource_type: []const u8,
    headers: []const Header = &.{},
    post_data: ?[]const u8 = null,
};

pub const Handler = union(enum) {
    /// Copied by `route`.
    decision: Decision,
    /// Called in the middle of whatever call reads from the browser. It may take its
    /// time but must not use the page.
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

    /// Starts to intercept. The page must not move, and must outlive the router.
    pub fn init(gpa: Allocator, page: *Page) !*Router {
        _ = .{ gpa, page };
        return error.NotImplemented;
    }

    /// Stops intercepting, and lets go of what still waits.
    pub fn deinit(self: *Router) void {
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Handles requests whose address matches the glob. The latest route wins, and
    /// requests without one continue.
    pub fn route(self: *Router, pattern: []const u8, handler: Handler) !void {
        _ = .{ self, pattern, handler };
        return error.NotImplemented;
    }

    /// Removes all routes with exactly this pattern, and returns how many.
    pub fn unroute(self: *Router, pattern: []const u8) usize {
        _ = .{ self, pattern };
        return 0;
    }

    /// A copy of all requests so far, oldest first.
    pub fn requests(self: *const Router, arena: Allocator) Allocator.Error![]const Entry {
        _ = .{ self, arena };
        return &.{};
    }
};

/// Whether an address matches a glob: `*` is anything but `/`, `**` is anything,
/// `?` is a plain character as in addresses, and `{a,b}` is one of these.
pub fn matches(pattern: []const u8, url: []const u8) bool {
    return std.mem.eql(u8, pattern, url);
}
