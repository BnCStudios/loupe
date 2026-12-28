//! Assertions that try again until they hold, or until the time is up.
//!
//! They fail with `error.ExpectationFailed`, and `Page.problem` then says what was
//! expected and what was there last. What waiting cannot help fails at once, with the
//! errors of `locator.zig`: an ambiguous locator, a selector that is not one, or a node
//! that has gone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("page.zig").Page;
const locators = @import("locator.zig");
const network = @import("network.zig");
const Locator = locators.Locator;
const WaitOptions = locators.WaitOptions;

pub const Match = union(enum) {
    /// The whole text, with runs of white space as one space.
    exact: []const u8,
    contains: []const u8,
};

pub fn expectVisible(locator: Locator, options: WaitOptions) !void {
    return expect(locator, .{ .op = .look, .want = .visible }, true, "to be visible", options);
}

/// Holds as well when there is no such element.
pub fn expectHidden(locator: Locator, options: WaitOptions) !void {
    return expect(locator, .{ .op = .look, .want = .visible }, false, "to be hidden", options);
}

/// Compares the `textContent` of the element, and its case.
pub fn expectText(locator: Locator, expected: Match, options: WaitOptions) !void {
    const text, const verb = switch (expected) {
        .exact => |text| .{ text, "to have the text" },
        .contains => |text| .{ text, "to contain" },
    };
    return expect(locator, .{ .op = .look, .want = .text_match, .expected = text, .is_part = expected == .contains }, true, verb, options);
}

/// The value of a form control, compared as it is.
pub fn expectValue(locator: Locator, expected: []const u8, options: WaitOptions) !void {
    return expect(locator, .{ .op = .look, .want = .value_match, .expected = expected }, true, "to have the value", options);
}

/// `pattern` is a whole address or a glob, see `network.matches`.
pub fn expectUrl(page: *Page, pattern: []const u8, options: WaitOptions) !void {
    return if (try isAtUrl(page, pattern, options)) {} else error.ExpectationFailed;
}

/// As `expectUrl`, but fails with `error.Timeout`.
pub fn waitForUrl(page: *Page, pattern: []const u8, options: WaitOptions) !void {
    return if (try isAtUrl(page, pattern, options)) {} else error.Timeout;
}

/// Returns false, with a problem, when the time is up.
fn isAtUrl(page: *Page, pattern: []const u8, options: WaitOptions) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wait: locators.Wait = .init(page, options);
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const url: ?[]const u8 = if (locators.ask(page, arena, wait, .{ .op = .url })) |reply| reply.text else |err| switch (err) {
            error.BetweenPages => null,
            else => |e| return e,
        };
        if (url) |own| if (network.matches(pattern, own)) return true;
        if (wait.isOver()) {
            try page.setProblem(try std.fmt.allocPrint(arena, "expected the page to be at {s}, but {s}{s}", .{ pattern, if (url == null) locators.between_pages else "it is at ", url orelse "" }));
            return false;
        }
        try wait.pause();
    }
}

fn expect(locator: Locator, request: locators.Request, is_wanted: bool, verb: []const u8, options: WaitOptions) !void {
    const page = locator.page;
    var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wait: locators.Wait = .init(page, options);
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const seen: ?locators.Reply = locator.look(arena, wait, request) catch |err| switch (err) {
            error.BetweenPages => null,
            error.StaleNode => |e| return if (is_wanted) e else {},
            else => |e| return e,
        };
        if (seen) |reply| {
            const holds = reply.status == .ok and if (request.expected == null) reply.is_visible else reply.holds;
            if (holds == is_wanted) return;
        }
        if (wait.isOver()) {
            try page.setProblem(try message(arena, locator, request, verb, seen));
            return error.ExpectationFailed;
        }
        try wait.pause();
    }
}

fn message(arena: Allocator, locator: Locator, request: locators.Request, verb: []const u8, seen: ?locators.Reply) Allocator.Error![]const u8 {
    const quote: []const u8 = if (request.expected == null) "" else "'";
    const actual: []const u8 = if (seen) |reply| switch (reply.status) {
        .ok => if (request.expected != null) try std.mem.concat(arena, u8, &.{ "it is '", reply.text, "'" }) else if (reply.is_visible) "it is visible" else "it is not visible",
        else => reply.reason,
    } else locators.between_pages;
    return std.fmt.allocPrint(arena, "expected {f} {s}{s}{s}{s}{s}, but {s}", .{ locator, verb, if (request.expected == null) "" else " ", quote, request.expected orelse "", quote, actual });
}

const testing = std.testing;

test "a failure says what was expected and what was there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var page: Page = undefined;
    const locator = page.locator("#a");
    const value: locators.Request = .{ .op = .look, .want = .value_match, .expected = "x" };
    try testing.expectEqualStrings("expected locator(\"#a\") to have the value 'x', but it is 'y'", try message(arena, locator, value, "to have the value", .{ .text = "y" }));
    try testing.expectEqualStrings("expected locator(\"#a\") to have the value 'x', but nothing matches", try message(arena, locator, value, "to have the value", .{ .status = .missing, .reason = "nothing matches" }));
    const visible: locators.Request = .{ .op = .look, .want = .visible };
    try testing.expectEqualStrings("expected locator(\"#a\") to be visible, but it is not visible", try message(arena, locator, visible, "to be visible", .{}));
    try testing.expectEqualStrings("expected locator(\"#a\") to be hidden, but the page is loading", try message(arena, locator, visible, "to be hidden", null));
}
