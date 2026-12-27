//! Finds elements the way a person names them, and acts on them once they are ready.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("page.zig").Page;

pub const RoleOptions = struct {
    /// Accessible name. Null takes any.
    name: ?[]const u8 = null,
    /// Compare the whole name with its case, instead of a part of it without.
    exact: bool = false,
};

pub const TextOptions = struct {
    /// Compare the whole text with its case, instead of a part of it without.
    exact: bool = false,
};

/// Texts are borrowed, and must outlive the locator.
pub const Selector = union(enum) {
    css: []const u8,
    role: struct { role: []const u8, options: RoleOptions = .{} },
    text: struct { text: []const u8, options: TextOptions = .{} },
    label: struct { text: []const u8, options: TextOptions = .{} },
    test_id: []const u8,
};

pub const Pick = union(enum) {
    /// More than one match is `error.AmbiguousLocator`.
    only,
    first,
    last,
    /// Counted from 0.
    nth: u32,
};

pub const WaitOptions = struct {
    /// Null takes the limit of the page.
    timeout_ms: ?u32 = null,
};

pub const State = enum { attached, detached, visible, hidden };

/// Names elements and does not hold them, so that every use looks for them again.
pub const Locator = struct {
    page: *Page,
    selector: Selector,
    pick: Pick = .only,

    pub fn first(self: Locator) Locator {
        return self.with(.first);
    }

    pub fn last(self: Locator) Locator {
        return self.with(.last);
    }

    pub fn nth(self: Locator, index: u32) Locator {
        return self.with(.{ .nth = index });
    }

    fn with(self: Locator, pick: Pick) Locator {
        return .{ .page = self.page, .selector = self.selector, .pick = pick };
    }

    /// How many elements match now, whatever `pick` says.
    pub fn count(self: Locator) !usize {
        _ = self;
        return error.NotImplemented;
    }

    pub fn click(self: Locator, options: WaitOptions) !void {
        _ = .{ self, options };
        return error.NotImplemented;
    }

    /// Replaces the value of a text field.
    pub fn fill(self: Locator, value: []const u8, options: WaitOptions) !void {
        _ = .{ self, value, options };
        return error.NotImplemented;
    }

    /// Focuses the element and presses a key, such as `a`, `Enter` or `Control+A`.
    pub fn press(self: Locator, key: []const u8, options: WaitOptions) !void {
        _ = .{ self, key, options };
        return error.NotImplemented;
    }

    /// Makes sure that a checkbox or a radio button is on.
    pub fn check(self: Locator, options: WaitOptions) !void {
        _ = .{ self, options };
        return error.NotImplemented;
    }

    pub fn uncheck(self: Locator, options: WaitOptions) !void {
        _ = .{ self, options };
        return error.NotImplemented;
    }

    /// Selects the options of a `<select>` whose value or label is in `values`, and
    /// no others.
    pub fn selectOption(self: Locator, values: []const []const u8, options: WaitOptions) !void {
        _ = .{ self, values, options };
        return error.NotImplemented;
    }

    pub fn waitFor(self: Locator, state: State, options: WaitOptions) !void {
        _ = .{ self, state, options };
        return error.NotImplemented;
    }

    /// Waits for the element, and gives its `textContent`. The caller frees it.
    pub fn textContent(self: Locator, gpa: Allocator, options: WaitOptions) ![]u8 {
        _ = .{ self, gpa, options };
        return error.NotImplemented;
    }

    /// Waits for the form control, and gives its value. The caller frees it.
    pub fn inputValue(self: Locator, gpa: Allocator, options: WaitOptions) ![]u8 {
        _ = .{ self, gpa, options };
        return error.NotImplemented;
    }

    /// Whether the element is there and visible now. Does not wait.
    pub fn isVisible(self: Locator) !bool {
        _ = self;
        return error.NotImplemented;
    }
};
