//! Cookies and the storage of a context, to keep and to give back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("page.zig").Page;

/// The names in JSON are those that Playwright documents for its storage state.
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    /// Either both of `domain` and `path`, or `url`.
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

/// All cookies of the context that `page` belongs to.
pub fn cookies(page: *Page, arena: Allocator) ![]const Cookie {
    _ = .{ page, arena };
    return error.NotImplemented;
}

pub fn addCookies(page: *Page, list: []const Cookie) !void {
    _ = .{ page, list };
    return error.NotImplemented;
}

pub fn clearCookies(page: *Page) !void {
    _ = page;
    return error.NotImplemented;
}

pub fn exportState(page: *Page, arena: Allocator, options: ExportOptions) !StorageState {
    _ = .{ page, arena, options };
    return error.NotImplemented;
}

/// Adds the cookies and the items to the context that `page` belongs to.
pub fn importState(page: *Page, state: StorageState) !void {
    _ = .{ page, state };
    return error.NotImplemented;
}
