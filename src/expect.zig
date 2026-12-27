//! Assertions that try again until they hold, or until the time is up.
//!
//! They fail with `error.ExpectationFailed`, and `Page.problem` then says what was
//! expected and what was there last.

const std = @import("std");
const Page = @import("page.zig").Page;
const locators = @import("locator.zig");
const Locator = locators.Locator;
const WaitOptions = locators.WaitOptions;

pub const Match = union(enum) {
    /// The whole text, with runs of white space as one space.
    exact: []const u8,
    contains: []const u8,
};

pub fn expectVisible(locator: Locator, options: WaitOptions) !void {
    _ = .{ locator, options };
    return error.NotImplemented;
}

pub fn expectHidden(locator: Locator, options: WaitOptions) !void {
    _ = .{ locator, options };
    return error.NotImplemented;
}

pub fn expectText(locator: Locator, expected: Match, options: WaitOptions) !void {
    _ = .{ locator, expected, options };
    return error.NotImplemented;
}

/// The value of a form control, compared as it is.
pub fn expectValue(locator: Locator, expected: []const u8, options: WaitOptions) !void {
    _ = .{ locator, expected, options };
    return error.NotImplemented;
}

/// `pattern` is a whole address or a glob, see `network.matches`.
pub fn expectUrl(page: *Page, pattern: []const u8, options: WaitOptions) !void {
    _ = .{ page, pattern, options };
    return error.NotImplemented;
}

/// As `expectUrl`, but fails with `error.Timeout`.
pub fn waitForUrl(page: *Page, pattern: []const u8, options: WaitOptions) !void {
    _ = .{ page, pattern, options };
    return error.NotImplemented;
}
