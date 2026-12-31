//! Finds elements the way a person names them, and acts on them once they are ready.
//!
//! What fails says why in `Page.problem`, with the locator and the last reason:
//! - `error.InvalidSelector`, at once: a selector or a role that cannot be.
//! - `error.AmbiguousLocator`, at once: more than one match, see `Pick`.
//! - `error.StaleNode`, at once: the node of `Page.locatorForNode` has left the page.
//! - `error.PressInterrupted`, at once: it had begun to press, and then the element was
//!   replaced or became something else, so that the rest of the press was stopped.
//! - `error.WrongElement`, at once: one that cannot do this, such as text into a link.
//! - `error.InvalidValue`, at once: a value that the control does not take.
//! - `error.InvalidKey`, at once: a key that has no such name.
//! - `error.ElementNotFound`: nothing matched until the time was up.
//! - `error.ElementNotClickable`: there was one, but nobody could have clicked on it.
//! - `error.ElementNotReady`: the same for `fill`, `press` and `selectOption`.
//! - `error.OptionNotFound`: a `<select>` without that option.
//! - `error.StateNotReached`: `check` or `uncheck` clicked, and it did not help.
//! - `error.Timeout`: `waitFor` saw another state, or the page did not answer.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const Loader = @import("page.zig").Loader;
const Page = @import("page.zig").Page;
const World = @import("page.zig").World;
const integer = @import("connection.zig").integer;
const member = @import("connection.zig").member;
const string = @import("connection.zig").string;
const earlier = @import("websocket.zig").earlier;
const milliseconds = @import("websocket.zig").milliseconds;

const POLL_MS: u32 = 25;
/// How much longer than its limit a wait may take in all while the page does not answer,
/// which a busy machine can cause as well.
const GRACE_MS: u32 = 10_000;
/// Tries to reach the next document after a click that changed it.
const FINISH_TRIES: usize = 40;
/// The world that `locator.js` runs in, and what it calls to report a press.
pub const world_name = "loupe";
const binding_name = "loupeReport";
const library = @embedFile("locator.js");
/// What it is called there, once it is in a document.
const library_name = "globalThis.loupeAsk";
const next_guard = @embedFile("next_guard.js");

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
    /// One node of the DOM. The `backendNodeId` that the protocol has for it only counts
    /// together with its document: each process of the browser gives the same small numbers.
    node: struct { id: i64, loader: Loader },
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
    /// For actions, another look at the element at the last moment.
    check: ?Check = null,
    /// For actions, how many tries there were before, of who waits between them alone.
    attempt: u32 = 0,
};

/// Asked when nothing is left to do but the press itself: after the mouse has moved over the
/// element, and before and after a key press gives it the focus. It may use the page. When it
/// fails, nothing is pressed, and the action fails with the same error.
pub const Check = struct {
    context: *anyopaque,
    look: *const fn (context: *anyopaque, arena: Allocator) anyerror!Expected,
};

/// What the element that the locator names must be like for the press. The page compares it
/// in the event itself, before any code of its own runs, so that nothing comes in between.
/// If it is something else by then, nothing is pressed, and the action goes on waiting.
pub const Expected = struct {
    /// Compared up to the click that comes of the press.
    attributes: []const Attribute = &.{},
    /// Only compared when the press arrives, because it can change them itself.
    states: []const Attribute = &.{},
    /// Of a checkbox or a radio button of HTML, compared up to the click.
    checked: ?bool = null,
};

/// Null for one that the element does not have.
pub const Attribute = struct { name: []const u8, value: ?[]const u8 };

pub const State = enum { attached, detached, visible, hidden };

/// Names elements and does not hold them, so that every use looks for them again. Only
/// `Selector.node` means one element and no other, whatever takes its place.
///
/// Every action waits until its element is there, visible, enabled and, but for
/// `press`, at rest and not covered. The press itself is watched: when the page
/// changed so that it arrived elsewhere, it is stopped before the page sees it, and
/// the action tries again. A listener for the capture phase that the page itself has
/// put on `window` still sees such a press.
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
        const reply = try self.lookNow(.{ .op = .count });
        return reply.count;
    }

    pub fn click(self: Locator, options: WaitOptions) !void {
        return self.act(.click, options);
    }

    /// Replaces the value of a text field, also of a date, a color or a range, and the
    /// text of an element that can be edited. As when a person types, `change` comes
    /// when a text field loses the focus.
    pub fn fill(self: Locator, value: []const u8, options: WaitOptions) !void {
        return self.act(.{ .fill = value }, options);
    }

    /// Focuses the element and presses a key, such as `a`, `Enter` or `Control+A`.
    /// Keys are named as in `KeyboardEvent.key`, on a US keyboard.
    pub fn press(self: Locator, key: []const u8, options: WaitOptions) !void {
        const chord = Chord.parse(key) orelse {
            try self.setProblem("press", .{ .reason = "there is no such key", .detail = key });
            return error.InvalidKey;
        };
        return self.act(.{ .press = chord }, options);
    }

    /// Makes sure that a checkbox or a radio button is on.
    pub fn check(self: Locator, options: WaitOptions) !void {
        return self.act(.check, options);
    }

    pub fn uncheck(self: Locator, options: WaitOptions) !void {
        return self.act(.uncheck, options);
    }

    /// Selects the options of a `<select>` whose value or label is in `values`, and
    /// no others.
    pub fn selectOption(self: Locator, values: []const []const u8, options: WaitOptions) !void {
        return self.act(.{ .select = values }, options);
    }

    pub fn waitFor(self: Locator, state: State, options: WaitOptions) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.page.gpa);
        defer arena_state.deinit();
        const wait: Wait = .init(self.page, options);
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            const seen: ?Reply = self.look(arena_state.allocator(), wait, .{ .op = .look, .want = .visible }) catch |err| switch (err) {
                error.BetweenPages => null,
                // It does not come back.
                error.StaleNode => |e| return if (state == .detached or state == .hidden) {} else e,
                else => |e| return e,
            };
            if (seen) |reply| {
                const is_there = reply.status == .ok;
                if (switch (state) {
                    .attached => is_there,
                    .detached => !is_there,
                    .visible => reply.is_visible,
                    .hidden => !reply.is_visible,
                }) return;
            }
            if (wait.isOver()) {
                const is_missing = seen != null and seen.?.status == .missing;
                const reason = if (seen == null) between_pages else if (is_missing) seen.?.reason else if (seen.?.is_visible) "it is visible" else if (state == .visible) "it is not visible" else "it is still there";
                try self.setProblem("waitFor", .{ .reason = reason, .detail = @tagName(state) });
                return if (is_missing) error.ElementNotFound else error.Timeout;
            }
            try wait.pause();
        }
    }

    /// Waits for the element, and gives its `textContent`. The caller frees it.
    pub fn textContent(self: Locator, gpa: Allocator, options: WaitOptions) ![]u8 {
        return self.read(gpa, .text, options);
    }

    /// Waits for the form control, and gives its value. The caller frees it.
    pub fn inputValue(self: Locator, gpa: Allocator, options: WaitOptions) ![]u8 {
        return self.read(gpa, .value, options);
    }

    /// Whether the element is there and visible now. Does not wait.
    pub fn isVisible(self: Locator) !bool {
        const reply = try self.lookNow(.{ .op = .look, .want = .visible });
        return reply.is_visible;
    }

    /// Writes how the locator was made, such as `getByRole("button", "Save").first()`.
    pub fn format(self: Locator, writer: *Io.Writer) Io.Writer.Error!void {
        switch (self.selector) {
            .css => |css| try writer.print("locator(\"{s}\")", .{css}),
            .role => |own| {
                try writer.print("getByRole(\"{s}\"", .{own.role});
                if (own.options.name) |name| try writer.print(", \"{s}\"", .{name});
                try writer.writeByte(')');
            },
            .text => |own| try writer.print("getByText(\"{s}\")", .{own.text}),
            .label => |own| try writer.print("getByLabel(\"{s}\")", .{own.text}),
            .test_id => |id| try writer.print("getByTestId(\"{s}\")", .{id}),
            .node => |own| try writer.print("locatorForNode({d})", .{own.id}),
        }
        switch (self.pick) {
            .only => {},
            .first => try writer.writeAll(".first()"),
            .last => try writer.writeAll(".last()"),
            .nth => |index| try writer.print(".nth({d})", .{index}),
        }
    }

    fn read(self: Locator, gpa: Allocator, want: Want, options: WaitOptions) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.page.gpa);
        defer arena_state.deinit();
        const wait: Wait = .init(self.page, options);
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            const seen: ?Reply = self.look(arena_state.allocator(), wait, .{ .op = .look, .want = want }) catch |err| switch (err) {
                error.BetweenPages => null,
                else => |e| return e,
            };
            if (seen) |reply| if (reply.status == .ok) return gpa.dupe(u8, reply.text);
            if (wait.isOver()) {
                try self.setProblem(@tagName(want), .{ .reason = if (seen) |reply| reply.reason else between_pages });
                return error.ElementNotFound;
            }
            try wait.pause();
        }
    }

    /// One answer from a page that is there. Its texts are gone.
    fn lookNow(self: Locator, request: Request) !Reply {
        var arena_state: std.heap.ArenaAllocator = .init(self.page.gpa);
        defer arena_state.deinit();
        const wait: Wait = .init(self.page, .{});
        while (true) {
            var reply = self.look(arena_state.allocator(), wait, request) catch |err| switch (err) {
                error.BetweenPages => {
                    if (wait.isOver()) return error.Timeout;
                    try wait.pause();
                    continue;
                },
                else => |e| return e,
            };
            reply.reason = "";
            reply.text = "";
            return reply;
        }
    }

    /// Asks the page about the elements. The status of the reply is `ok`, or one for
    /// which waiting may help. `error.BetweenPages` says that there is no page now.
    pub fn look(self: Locator, arena: Allocator, wait: Wait, request: Request) !Reply {
        var full = request;
        full.selector = .of(self.selector);
        full.index = switch (self.pick) {
            .only => null,
            .first => 0,
            .last => -1,
            .nth => |index| index,
        };
        const reply = if (self.selector != .node) try ask(self.page, arena, wait, full) else askNode(self.page, arena, wait, full, self.selector.node) catch |err| switch (err) {
            // The node stays behind in the document that leaves.
            error.BetweenPages => Reply{ .status = .stale, .reason = "the page went on to another document" },
            else => |e| return e,
        };
        const what: []const u8 = if (request.action) |action| @tagName(action) else @tagName(request.op);
        const failure: anyerror = switch (reply.status) {
            .ambiguous => {
                const text = try std.fmt.allocPrint(arena, "{f} matches {d} elements: {s}", .{ self, reply.count, reply.reason });
                try self.page.setProblem(text);
                return error.AmbiguousLocator;
            },
            .invalid => error.InvalidSelector,
            .stale => error.StaleNode,
            .wrong => error.WrongElement,
            .value => error.InvalidValue,
            .ok, .ready, .done, .wait, .missing, .option => return reply,
        };
        try self.setProblem(what, .{ .reason = reply.reason });
        return failure;
    }

    /// Where the elements are, for `failure.zig`. Does not wait.
    pub fn findBoxes(self: Locator, arena: Allocator) !Reply {
        // Each call only gets the limit of the page.
        return self.look(arena, .init(self.page, .{}), .{ .op = .boxes });
    }

    fn act(self: Locator, action: Action, options: WaitOptions) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.page.gpa);
        defer arena_state.deinit();
        const wait: Wait = .init(self.page, options);
        const own_cutoff = limitCalls(self.page, wait);
        defer self.page.cutoff = own_cutoff;
        var attempt = options.attempt;
        while (true) : (attempt +|= 1) {
            _ = arena_state.reset(.retain_capacity);
            const reply: Reply = self.actOnce(arena_state.allocator(), wait, action, attempt, options.check) catch |err| switch (err) {
                error.BetweenPages => .{ .status = .wait, .reason = between_pages },
                else => |e| return e,
            };
            if (reply.status == .done) return;
            if (reply.status == .ok) return self.verify(action == .check, reply.is_detached, wait);
            if (wait.isOver()) {
                // The node may have left during this last try.
                if (self.selector == .node) _ = try self.look(arena_state.allocator(), wait, .{ .op = .count });
                try self.setProblem(@tagName(action), .{ .reason = reply.reason });
                return switch (reply.status) {
                    .missing => error.ElementNotFound,
                    .option => error.OptionNotFound,
                    else => switch (action) {
                        .click, .check, .uncheck => error.ElementNotClickable,
                        .fill, .press, .select => error.ElementNotReady,
                    },
                };
            }
            try wait.pause();
        }
    }

    /// Tries it once. The status is `done`, `ok` for a click whose effect is not to be
    /// seen yet, or else one that says why nothing was pressed.
    fn actOnce(self: Locator, arena: Allocator, wait: Wait, action: Action, attempt: u32, last_look: ?Check) !Reply {
        const page = self.page;
        var bytes: [8]u8 = undefined;
        page.io.random(&bytes);
        const token = std.fmt.bytesToHex(bytes, .lower);
        var watch: Watch = .{ .token = &token };
        try page.addObserver(.{ .context = &watch, .onEvent = Watch.onEvent });
        defer page.removeObserver(&watch);
        try page.post("Runtime.addBinding", .{ .name = binding_name, .executionContextName = world_name });

        var request: Request = .{ .op = .start, .action = action, .attempt = attempt, .token = &token, .is_mouse = action.isMouse(), .expires_ms = page.timeout_ms };
        switch (action) {
            .fill => |value| request.value = value,
            .select => |values| request.values = values,
            .press => |own| request.key = own.key.name,
            .click, .check, .uncheck => {},
        }
        var input: Press = .{ .page = page, .wait = wait, .check = last_look, .request = request };
        errdefer input.abandon();
        if (!request.is_mouse) {
            if (last_look) |own| input.request.meant = try own.look(own.context, arena);
            // The focus alone can make the page go on to another one.
            if (action != .select) try input.guardNextDocument();
        }
        const start = self.look(arena, wait, input.request) catch |err| {
            // The events of the element took the page away, but it was done before.
            if ((err != error.BetweenPages and err != error.StaleNode) or watch.outcome != .hit) return err;
            input.abandon();
            return .{ .status = .done };
        };
        if (start.status != .ready) {
            input.abandon();
            return start;
        }
        input.is_armed = true;
        if (request.is_mouse) {
            input.at = .{ .x = start.x, .y = start.y };
            try input.guardNextDocument();
        }
        const obstacle = try input.send(arena, action);
        const end = try input.finish(arena);
        // What the first press met counts, wherever the page is now.
        const outcome = watch.outcome orelse end.state;
        if (outcome == .cut or end.state == .cut) {
            try self.setProblem(@tagName(action), .{ .reason = "it was replaced or changed when the press had begun, and the rest of the press was stopped" });
            return error.PressInterrupted;
        }
        // A press into a frame is only seen in there.
        const is_lost = outcome == .missed or end.state == .missed or (outcome == .gone and !start.is_frame);
        if (obstacle) |reason| return .{ .status = .wait, .reason = reason };
        if (is_lost and !end.is_filled) return .{ .status = .wait, .reason = changed_before };
        switch (action) {
            .click, .press => {},
            .fill => {
                // Without the document there is nothing left to look at.
                const is_done = end.is_filled or (outcome == .hit and (end.is_edited or end.state == .gone));
                if (!is_done) return .{ .status = .wait, .reason = "it did not take the text" };
            },
            .check, .uncheck => if (end.checked) |is_on| {
                const is_right = is_on == (action == .check);
                if (!is_right or end.is_detached) return .{ .status = .ok, .is_detached = is_right };
            },
            .select => unreachable,
        }
        return .{ .status = .done };
    }

    /// Waits until a click had its effect. It is not repeated, because that could undo
    /// what comes late. `may_be_gone` is for an element that was right when it left.
    fn verify(self: Locator, is_on: bool, may_be_gone: bool, wait: Wait) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.page.gpa);
        defer arena_state.deinit();
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            if (self.look(arena_state.allocator(), wait, .{ .op = .look, .want = .checked })) |reply| {
                if (if (reply.status == .ok) reply.checked == is_on else may_be_gone) return;
            } else |err| switch (err) {
                error.BetweenPages => {},
                error.StaleNode => |e| return if (may_be_gone) {} else e,
                else => |e| return e,
            }
            if (wait.isOver()) {
                try self.setProblem(if (is_on) "check" else "uncheck", .{ .reason = if (is_on) "it is still off after the click" else "it is still on after the click" });
                return error.StateNotReached;
            }
            try wait.pause();
        }
    }

    fn setProblem(self: Locator, what: []const u8, why: struct { reason: []const u8, detail: []const u8 = "" }) Allocator.Error!void {
        const gpa = self.page.gpa;
        const text = try std.fmt.allocPrint(gpa, "{s}{s}{s} {f}: {s}", .{ what, if (why.detail.len > 0) " " else "", why.detail, self, why.reason });
        defer gpa.free(text);
        try self.page.setProblem(text);
    }
};

pub const between_pages = "the page is loading";
const changed_before = "the page changed right before the press";

/// The time that a wait may take.
pub const Wait = struct {
    page: *Page,
    timeout: Io.Timeout,
    /// The end of all that is asked of the page for it, also after `timeout`.
    last: Io.Timeout,

    pub fn init(page: *Page, options: WaitOptions) Wait {
        const timeout = milliseconds(page.io, options.timeout_ms orelse page.timeout_ms);
        var last = timeout;
        last.deadline.raw.nanoseconds += @as(i96, GRACE_MS) * std.time.ns_per_ms;
        return .{ .page = page, .timeout = timeout, .last = last };
    }

    pub fn isOver(self: Wait) bool {
        return self.left() == 0;
    }

    /// Lets some time pass, in which the events of the page are handled.
    pub fn pause(self: Wait) !void {
        const end = milliseconds(self.page.io, POLL_MS);
        while (true) {
            const rest = until(self.page.io, end);
            if (rest == 0) return;
            _ = try self.page.pump(rest);
        }
    }

    /// Milliseconds that are left, or 0.
    pub fn left(self: Wait) u32 {
        return until(self.page.io, self.timeout);
    }

    fn until(io: Io, timeout: Io.Timeout) u32 {
        const nanoseconds = timeout.toDurationFromNow(io).?.raw.nanoseconds;
        if (nanoseconds <= 0) return 0;
        return std.math.cast(u32, @divFloor(nanoseconds - 1, std.time.ns_per_ms) + 1) orelse std.math.maxInt(u32);
    }
};

const Action = union(enum) {
    click,
    check,
    uncheck,
    fill: []const u8,
    press: Chord,
    select: []const []const u8,

    fn isMouse(self: Action) bool {
        return switch (self) {
            .click, .check, .uncheck => true,
            .fill, .press, .select => false,
        };
    }

    pub fn jsonStringify(self: Action, writer: anytype) !void {
        try writer.write(@tagName(self));
    }
};

const Want = enum { visible, checked, text, value, text_match, value_match };
const Point = struct { x: f64, y: f64 };

/// What `locator.js` is asked. Null members are left out.
pub const Request = struct {
    op: enum { count, look, boxes, start, hold, finish, url },
    selector: ?WireSelector = null,
    /// Null takes the only match, and -1 the last one.
    index: ?i64 = null,
    want: ?Want = null,
    expected: ?[]const u8 = null,
    is_part: bool = false,
    action: ?Action = null,
    attempt: u32 = 0,
    value: ?[]const u8 = null,
    values: ?[]const []const u8 = null,
    token: ?[]const u8 = null,
    is_mouse: bool = false,
    /// The one that is pressed, and not only held.
    key: ?[]const u8 = null,
    point: ?Point = null,
    meant: ?Expected = null,
    /// When a guard that nobody took back leaves by itself.
    expires_ms: u32 = 0,
};

const WireSelector = struct {
    css: ?[]const u8 = null,
    role: ?struct { role: []const u8, name: ?[]const u8, exact: bool } = null,
    text: ?Words = null,
    label: ?Words = null,
    test_id: ?[]const u8 = null,

    const Words = struct { text: []const u8, exact: bool };

    fn of(selector: Selector) WireSelector {
        return switch (selector) {
            .css => |css| .{ .css = css },
            .role => |own| .{ .role = .{ .role = own.role, .name = own.options.name, .exact = own.options.exact } },
            .text => |own| .{ .text = .{ .text = own.text, .exact = own.options.exact } },
            .label => |own| .{ .label = .{ .text = own.text, .exact = own.options.exact } },
            .test_id => |id| .{ .test_id = id },
            // It is handed over as an object.
            .node => .{},
        };
    }
};

pub const Reply = struct {
    status: enum { ok, ready, done, wait, missing, ambiguous, invalid, stale, wrong, value, option } = .ok,
    reason: []const u8 = "",
    count: usize = 0,
    is_visible: bool = false,
    text: []const u8 = "",
    /// Whether a text or a value is the expected one.
    holds: bool = false,
    checked: ?bool = null,
    x: f64 = 0,
    y: f64 = 0,
    /// Left, top, width and height of elements in the view, and the width of that.
    boxes: []const [4]f64 = &.{},
    width: f64 = 0,
    is_frame: bool = false,
    state: Outcome = .gone,
    is_filled: bool = false,
    is_edited: bool = false,
    is_detached: bool = false,
};

const Outcome = enum {
    /// Nothing was pressed that the page could see.
    armed,
    hit,
    /// The press was stopped.
    missed,
    /// The press arrived, and what came of it was stopped.
    cut,
    /// The document is another one, and saw nothing either.
    gone,
};

/// Asks `locator.js` in the document that the page shows now.
pub fn ask(page: *Page, arena: Allocator, wait: Wait, request: Request) !Reply {
    const own_cutoff = limitCalls(page, wait);
    defer page.cutoff = own_cutoff;
    const json = try toJson(arena, request);
    if (if (page.world) |world| world.has_library else false) {
        const value = try evaluateIn(page, arena, try std.mem.concat(arena, u8, &.{ library_name ++ "?.(", json, ") ?? null" }));
        // Null comes from a document that is new.
        if (value != .null) return readReply(arena, value);
    }
    const value = try evaluateIn(page, arena, try std.mem.concat(arena, u8, &.{ "(" ++ library_name ++ " = ", library, ")(", json, ")" }));
    if (page.world) |*world| world.has_library = true;
    return readReply(arena, value);
}

/// As `ask`, about one node of the DOM.
fn askNode(page: *Page, arena: Allocator, wait: Wait, request: Request, node: @FieldType(Selector, "node")) !Reply {
    const own_cutoff = limitCalls(page, wait);
    defer page.cutoff = own_cutoff;
    while (true) {
        const is_known = page.world != null;
        const world = page.world orelse try openWorld(page, arena);
        if (try askNodeIn(page, arena, world, request, node)) |reply| return reply;
        // The world may have gone with its document, and the node be in the next one.
        leaveWorld(page, world);
        if (!is_known) return .{ .status = .stale, .reason = "the page has no such node any more" };
    }
}

/// Null if the browser does not find the node, or the world.
fn askNodeIn(page: *Page, arena: Allocator, world: World, request: Request, node: @FieldType(Selector, "node")) !?Reply {
    const found_id = try page.send("DOM.resolveNode", .{ .backendNodeId = node.id, .objectGroup = world_name, .executionContextId = world.id });
    // Objects keep their nodes in memory. The whole group is no error when it has gone.
    defer page.post("Runtime.releaseObjectGroup", .{ .objectGroup = world_name }) catch {};
    const tree_id = page.send("Page.getFrameTree", struct {}{}) catch |err| {
        page.forget(found_id);
        return err;
    };
    const found = receivePage(page, arena, found_id) catch |err| {
        page.forget(tree_id);
        return if (err == error.BrowserRefused or err == error.BetweenPages) null else err;
    };
    // In another process the same number is another node. The object is not, so that the
    // page can go on after this.
    const tree = try receivePage(page, arena, tree_id);
    if (!node.loader.eql(string(member(member(member(tree, "frameTree"), "frame"), "loaderId")) orelse return error.UnexpectedReply)) return .{ .status = .stale, .reason = "the page went on to another document" };
    const object = string(member(member(found, "object"), "objectId")) orelse return error.UnexpectedReply;
    var has_library = world.has_library;
    while (true) {
        const reply = callPage(page, arena, "Runtime.callFunctionOn", .{
            .functionDeclaration = if (has_library) "(...all) => " ++ library_name ++ "?.(...all) ?? null" else "(...all) => (" ++ library_name ++ " = " ++ library ++ ")(...all)",
            .objectId = object,
            .arguments = .{ .{ .value = request }, .{ .objectId = object } },
            .returnByValue = true,
            .awaitPromise = true,
        }) catch |err| return if (err == error.BrowserRefused) null else err;
        const value = try resultOf(page, reply);
        if (value == .null and has_library) {
            has_library = false;
            continue;
        }
        if (page.world) |*own| if (own.id == world.id) {
            own.has_library = true;
        };
        return try readReply(arena, value);
    }
}

fn readReply(arena: Allocator, value: Value) !Reply {
    return std.json.parseFromValueLeaky(Reply, arena, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => error.UnexpectedReply,
    };
}

/// The value of an expression in the world of `locator.js`, which lives in `arena`.
pub fn evaluate(page: *Page, arena: Allocator, wait: Wait, expression: []const u8) !Value {
    const own_cutoff = limitCalls(page, wait);
    defer page.cutoff = own_cutoff;
    return evaluateIn(page, arena, expression);
}

fn evaluateIn(page: *Page, arena: Allocator, expression: []const u8) !Value {
    while (true) {
        const is_known = page.world != null;
        const world = page.world orelse try openWorld(page, arena);
        const reply = callPage(page, arena, "Runtime.evaluate", .{
            .expression = expression,
            .contextId = if (world.name_len == 0) world.id else null,
            .uniqueContextId = if (world.name_len == 0) null else world.name(),
            .returnByValue = true,
            .awaitPromise = true,
        }) catch |err| {
            // It went with its document, and nothing has run.
            if (!is_known or err != error.BetweenPages or !isNoWorld(page.problem())) return err;
            leaveWorld(page, world);
            continue;
        };
        return resultOf(page, reply);
    }
}

/// Lets all calls together take what is left of `wait`, and returns the limit that is to
/// be put back into `page.cutoff`.
fn limitCalls(page: *Page, wait: Wait) Io.Timeout {
    const own_cutoff = page.cutoff;
    page.cutoff = earlier(page.io, own_cutoff, wait.last);
    return own_cutoff;
}

/// Forgets a world, unless the page has another one by now.
fn leaveWorld(page: *Page, world: World) void {
    const now = page.world orelse return;
    if (std.mem.eql(u8, now.name(), world.name())) page.world = null;
}

/// The world of `locator.js` in the document that the page shows now. `Page.world` is the
/// same one from then on, if the browser said how it is called.
fn openWorld(page: *Page, arena: Allocator) !World {
    const made = try callPage(page, arena, "Page.createIsolatedWorld", .{ .frameId = page.main_frame, .worldName = world_name });
    const id = integer(member(made, "executionContextId")) orelse return error.UnexpectedReply;
    if (page.world) |world| if (world.id == id) return world;
    page.world = null;
    return .{ .id = id, .name_buffer = undefined, .name_len = 0 };
}

fn resultOf(page: *Page, reply: Value) !Value {
    if (member(reply, "exceptionDetails")) |details| {
        try page.setProblem(exceptionText(details));
        return error.ScriptFailed;
    }
    return member(member(reply, "result"), "value") orelse error.UnexpectedReply;
}

pub fn exceptionText(details: Value) []const u8 {
    return string(member(member(details, "exception"), "description")) orelse string(member(details, "text")) orelse "no reason given";
}

fn toJson(arena: Allocator, request: Request) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, request, .{ .emit_null_optional_fields = false });
}

fn callPage(page: *Page, arena: Allocator, method: []const u8, params: anytype) !Value {
    return receivePage(page, arena, try page.send(method, params));
}

fn receivePage(page: *Page, arena: Allocator, id: u32) !Value {
    return page.receive(arena, id) catch |err| {
        if (err == error.BrowserRefused and isBetweenPages(page.problem())) return error.BetweenPages;
        // The browser also holds commands back while the page is on its way to another one.
        if (err == error.Timeout) try page.setProblem("the page did not answer");
        return err;
    };
}

/// Whether the browser refused because the old page is gone and the next one is not
/// there yet.
fn isBetweenPages(problem: []const u8) bool {
    return isNoWorld(problem) or for ([_][]const u8{ "xecution context", "navigated or closed", "No frame", "isolated world", "Promise was collected" }) |part| {
        if (std.mem.find(u8, problem, part) != null) break true;
    } else false;
}

/// Whether the browser knows no such world, so that it did nothing there.
fn isNoWorld(problem: []const u8) bool {
    return std.mem.find(u8, problem, "context with specified id") != null or std.mem.find(u8, problem, "uniqueContextId not found") != null;
}

/// Hears what the guard in the page saw, also when that page is gone right after.
const Watch = struct {
    token: []const u8,
    outcome: ?Outcome = null,

    fn onEvent(context: *anyopaque, page: *Page, method: []const u8, params: ?Value) anyerror!void {
        const self: *Watch = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, method, "Runtime.bindingCalled")) return;
        if (!std.mem.eql(u8, string(member(params, "name")) orelse return, binding_name)) return;
        const Report = struct { token: []const u8, state: Outcome };
        const report = std.json.parseFromSlice(Report, page.gpa, string(member(params, "payload")) orelse return, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return,
        };
        defer report.deinit();
        if (!std.mem.eql(u8, report.value.token, self.token)) return;
        if (self.outcome == null or report.value.state == .cut) self.outcome = report.value.state;
    }
};

/// Input that the guard of `locator.js` watches, from when it is armed.
const Press = struct {
    page: *Page,
    wait: Wait,
    check: ?Check,
    /// For the mouse.
    at: ?Point = null,
    /// The one that arms the guard.
    request: Request,
    /// The script that guards the documents to come.
    script_id: ?[]const u8 = null,
    /// The command that adds it, until its reply is read.
    script_call: ?u32 = null,
    /// Whether some document may have a guard.
    is_armed: bool = false,
    is_down: bool = false,

    /// If the page goes on to another document now, the press must not reach that one.
    /// `awaitGuard` has to follow before it is sent.
    fn guardNextDocument(self: *Press) !void {
        const request = self.request;
        const page = self.page;
        const own = .{ .token = request.token, .is_mouse = request.is_mouse, .point = self.at, .expires_ms = request.expires_ms };
        const source = try std.fmt.allocPrint(page.gpa, "({s})({f})", .{ next_guard, std.json.fmt(own, .{}) });
        defer page.gpa.free(source);
        self.is_armed = true;
        self.script_call = try page.send("Page.addScriptToEvaluateOnNewDocument", .{ .source = source, .worldName = world_name });
    }

    fn awaitGuard(self: *Press, arena: Allocator) !void {
        const id = self.script_call orelse return;
        self.script_call = null;
        self.script_id = string(member(try self.page.receive(arena, id), "identifier")) orelse return error.UnexpectedReply;
    }

    /// Returns why nothing was pressed, or null if it was.
    fn send(self: *Press, arena: Allocator, action: Action) !?[]const u8 {
        switch (action) {
            .click, .check, .uncheck => {
                const move = try self.mouse("mouseMoved", 0);
                {
                    errdefer self.page.forget(move);
                    try self.awaitGuard(arena);
                }
                _ = receivePage(self.page, arena, move) catch |err| return if (err == error.BetweenPages) changed_before else err;
                if (try self.hold(arena)) |reason| return reason;
                self.is_down = true;
                const down = try self.mouse("mousePressed", 1);
                const up = self.mouse("mouseReleased", 0) catch |err| {
                    self.page.forget(down);
                    return err;
                };
                self.is_down = false;
                errdefer self.page.forget(up);
                try self.awaitInput(arena, down);
                try self.awaitInput(arena, up);
            },
            .fill => |value| {
                try self.awaitGuard(arena);
                // What the page does about the new focus and selection comes first.
                if (try self.hold(arena)) |reason| return reason;
                if (value.len > 0) {
                    try self.awaitInput(arena, try self.page.send("Input.insertText", .{ .text = value }));
                } else try self.chord(arena, Chord.parse("Delete").?);
            },
            .press => |own| {
                try self.awaitGuard(arena);
                if (self.check != null) if (try self.hold(arena)) |reason| return reason;
                try self.chord(arena, own);
            },
            .select => unreachable,
        }
        return null;
    }

    /// The last word of the page before the press, which is also told what the element has to
    /// be like. Null if the guard still stands and nothing is in the way. A single key does
    /// without it if there is no check: the guard stops one that comes to something else.
    fn hold(self: *Press, arena: Allocator) !?[]const u8 {
        var request = self.request;
        request.op = .hold;
        request.value = null;
        if (self.check) |own| request.meant = try own.look(own.context, arena);
        const reply = ask(self.page, arena, self.wait, request) catch |err| return if (err == error.BetweenPages) changed_before else err;
        return if (reply.status == .ready) null else reply.reason;
    }

    /// Returns the command, whose reply comes when the page has handled the event.
    fn mouse(self: *Press, kind: []const u8, buttons: u8) !u32 {
        const is_move = std.mem.eql(u8, kind, "mouseMoved");
        return self.page.send("Input.dispatchMouseEvent", .{
            .type = kind,
            .x = self.at.?.x,
            .y = self.at.?.y,
            .button = if (is_move) "none" else "left",
            .buttons = buttons,
            .clickCount = @as(u8, if (is_move) 0 else 1),
        });
    }

    /// When the page goes away because of the input, that is no error: what the guards saw
    /// tells whether it arrived.
    fn awaitInput(self: *Press, arena: Allocator, id: u32) !void {
        _ = receivePage(self.page, arena, id) catch |err| if (err != error.BetweenPages) return err;
    }

    /// All keys are sent at once. The browser gives them to the page one after another.
    fn chord(self: *Press, arena: Allocator, own: Chord) !void {
        var calls: [2 * Chord.modifiers.len + 2]u32 = undefined;
        var count: usize = 0;
        var read: usize = 0;
        errdefer for (calls[read..count]) |id| self.page.forget(id);
        var held: u4 = 0;
        for (Chord.modifiers) |modifier| if (own.held & modifier.bit != 0) {
            held |= modifier.bit;
            calls[count] = try self.key("rawKeyDown", modifier.key, held, null);
            count += 1;
        };
        calls[count] = try self.key(if (own.key.text == null) "rawKeyDown" else "keyDown", own.key, held, own.command());
        count += 1;
        calls[count] = try self.key("keyUp", own.key, held, null);
        count += 1;
        var index = Chord.modifiers.len;
        while (index > 0) {
            index -= 1;
            const modifier = Chord.modifiers[index];
            if (own.held & modifier.bit == 0) continue;
            held &= ~modifier.bit;
            calls[count] = try self.key("keyUp", modifier.key, held, null);
            count += 1;
        }
        while (read < count) {
            read += 1;
            try self.awaitInput(arena, calls[read - 1]);
        }
    }

    fn key(self: *Press, kind: []const u8, own: Key, held: u4, command: ?[]const u8) !u32 {
        const commands = [_][]const u8{command orelse ""};
        return self.page.send("Input.dispatchKeyEvent", .{
            .type = kind,
            .key = own.name,
            .code = own.code,
            .windowsVirtualKeyCode = own.number,
            .text = if (std.mem.eql(u8, kind, "keyDown")) own.text else null,
            .modifiers = held,
            .commands = commands[0..@intFromBool(command != null)],
        });
    }

    /// Takes the guard back, and tells what it saw.
    fn finish(self: *Press, arena: Allocator) !Reply {
        if (self.script_id) |id| try self.page.post("Page.removeScriptToEvaluateOnNewDocument", .{ .identifier = id });
        self.script_id = null;
        var request = self.request;
        request.op = .finish;
        for (0..FINISH_TRIES) |_| {
            return ask(self.page, arena, self.wait, request) catch |err| switch (err) {
                error.BetweenPages => {
                    try self.wait.pause();
                    continue;
                },
                else => |e| return e,
            };
        }
        // The guard leaves by itself.
        return .{ .state = .gone };
    }

    /// Takes everything back when nothing is to be pressed any more. The problem stays.
    fn abandon(self: *Press) void {
        if (!self.is_armed) return;
        const page = self.page;
        const problem = page.gpa.dupe(u8, page.problem()) catch null;
        defer if (problem) |text| {
            page.setProblem(text) catch {};
            page.gpa.free(text);
        };
        var arena_state: std.heap.ArenaAllocator = .init(page.gpa);
        defer arena_state.deinit();
        self.awaitGuard(arena_state.allocator()) catch {};
        if (self.is_down) page.post("Input.dispatchMouseEvent", .{ .type = "mouseReleased", .x = self.at.?.x, .y = self.at.?.y, .button = "left", .clickCount = 1 }) catch {};
        _ = self.finish(arena_state.allocator()) catch {};
    }
};

/// A key as `Input.dispatchKeyEvent` takes it.
const Key = struct {
    /// `KeyboardEvent.key`.
    name: []const u8,
    /// `KeyboardEvent.code`.
    code: []const u8,
    /// `KeyboardEvent.keyCode`.
    number: u16,
    text: ?[]const u8 = null,

    const named = [_]Key{
        .{ .name = "Backspace", .code = "Backspace", .number = 8 },
        .{ .name = "Tab", .code = "Tab", .number = 9 },
        .{ .name = "Enter", .code = "Enter", .number = 13, .text = "\r" },
        .{ .name = "Pause", .code = "Pause", .number = 19 },
        .{ .name = "CapsLock", .code = "CapsLock", .number = 20 },
        .{ .name = "Escape", .code = "Escape", .number = 27 },
        .{ .name = "PageUp", .code = "PageUp", .number = 33 },
        .{ .name = "PageDown", .code = "PageDown", .number = 34 },
        .{ .name = "End", .code = "End", .number = 35 },
        .{ .name = "Home", .code = "Home", .number = 36 },
        .{ .name = "ArrowLeft", .code = "ArrowLeft", .number = 37 },
        .{ .name = "ArrowUp", .code = "ArrowUp", .number = 38 },
        .{ .name = "ArrowRight", .code = "ArrowRight", .number = 39 },
        .{ .name = "ArrowDown", .code = "ArrowDown", .number = 40 },
        .{ .name = "PrintScreen", .code = "PrintScreen", .number = 44 },
        .{ .name = "Insert", .code = "Insert", .number = 45 },
        .{ .name = "Delete", .code = "Delete", .number = 46 },
        .{ .name = "ContextMenu", .code = "ContextMenu", .number = 93 },
        .{ .name = "Alt", .code = "AltLeft", .number = 18 },
        .{ .name = "Control", .code = "ControlLeft", .number = 17 },
        .{ .name = "Meta", .code = "MetaLeft", .number = 91 },
        .{ .name = "Shift", .code = "ShiftLeft", .number = 16 },
    };

    const letters = "abcdefghijklmnopqrstuvwxyz";
    const digits = "0123456789";
    /// Each with the one that Shift makes of it.
    const signs = [_]struct { *const [2]u8, []const u8, u16 }{
        .{ "`~", "Backquote", 192 },    .{ "-_", "Minus", 189 },      .{ "=+", "Equal", 187 },     .{ "[{", "BracketLeft", 219 },
        .{ "]}", "BracketRight", 221 }, .{ "\\|", "Backslash", 220 }, .{ ";:", "Semicolon", 186 }, .{ "'\"", "Quote", 222 },
        .{ ",<", "Comma", 188 },        .{ ".>", "Period", 190 },     .{ "/?", "Slash", 191 },     .{ "  ", "Space", 32 },
        .{ "0)", "Digit0", 48 },        .{ "1!", "Digit1", 49 },      .{ "2@", "Digit2", 50 },     .{ "3#", "Digit3", 51 },
        .{ "4$", "Digit4", 52 },        .{ "5%", "Digit5", 53 },      .{ "6^", "Digit6", 54 },     .{ "7&", "Digit7", 55 },
        .{ "8*", "Digit8", 56 },        .{ "9(", "Digit9", 57 },
    };
    const letter_codes = codes: {
        var out: [letters.len][4]u8 = undefined;
        for (&out, letters) |*code, letter| code.* = "Key".* ++ [1]u8{std.ascii.toUpper(letter)};
        break :codes out;
    };
    const upper = codes: {
        var out: [letters.len]u8 = undefined;
        for (&out, letters) |*own, letter| own.* = std.ascii.toUpper(letter);
        break :codes out;
    };
    const function_names = "F1 F2 F3 F4 F5 F6 F7 F8 F9 F10F11F12F13F14F15F16F17F18F19F20F21F22F23F24";

    /// The key called `name`, which lives as long as the key does. `is_shifted` and
    /// `is_command` tell what is held with it.
    fn find(name: []const u8, is_shifted: bool, is_command: bool) ?Key {
        for (named) |key| if (std.mem.eql(u8, key.name, name)) return key;
        if (std.mem.eql(u8, name, "Space")) return find(" ", is_shifted, is_command);
        if (name.len == 1) {
            const lower = std.ascii.toLower(name[0]);
            if (std.mem.findScalar(u8, letters, lower)) |at| {
                // `Control+A` is not `Control+Shift+A`.
                const is_upper = is_shifted or (std.ascii.isUpper(name[0]) and !is_command);
                const own = (if (is_upper) &upper else letters)[at..][0..1];
                return .{ .name = own, .code = &letter_codes[at], .number = upper[at], .text = own };
            }
            for (&signs) |*sign| if (std.mem.findScalar(u8, sign[0], name[0])) |at| {
                const own = sign[0][if (is_shifted) 1 else at..][0..1];
                return .{ .name = own, .code = sign[1], .number = sign[2], .text = own };
            };
            return null;
        }
        if (name.len <= 3 and name[0] == 'F') {
            const number = std.fmt.parseInt(u16, name[1..], 10) catch return null;
            if (number < 1 or number > 24 or name[1] == '0' or name[1] == '+') return null;
            const own = function_names[(number - 1) * 3 ..][0..name.len];
            return .{ .name = own, .code = own, .number = 111 + number };
        }
        // Any other single character is on no key, but can still be typed.
        const len = std.unicode.utf8ByteSequenceLength(name[0]) catch return null;
        if (len != name.len or !std.unicode.utf8ValidateSlice(name)) return null;
        return .{ .name = name, .code = "", .number = 0, .text = name };
    }
};

/// A key and the modifiers that are held with it.
const Chord = struct {
    held: u4,
    key: Key,

    const Modifier = struct { bit: u4, key: Key };
    /// With the bits of `Input.dispatchKeyEvent`.
    const modifiers = [_]Modifier{
        .{ .bit = 2, .key = .{ .name = "Control", .code = "ControlLeft", .number = 17 } },
        .{ .bit = 4, .key = .{ .name = "Meta", .code = "MetaLeft", .number = 91 } },
        .{ .bit = 1, .key = .{ .name = "Alt", .code = "AltLeft", .number = 18 } },
        .{ .bit = 8, .key = .{ .name = "Shift", .code = "ShiftLeft", .number = 16 } },
    };
    const shift: u4 = 8;

    fn parse(text: []const u8) ?Chord {
        if (text.len == 0) return null;
        var held: u4 = 0;
        var rest = text;
        // The last key may be a `+` itself.
        while (std.mem.findScalarPos(u8, rest, 1, '+')) |plus| {
            if (plus + 1 == rest.len) return null;
            for (modifiers) |modifier| {
                if (!std.mem.eql(u8, modifier.key.name, rest[0..plus])) continue;
                held |= modifier.bit;
                break;
            } else return null;
            rest = rest[plus + 1 ..];
        }
        const is_command = held & ~shift != 0;
        var key = Key.find(rest, held & shift != 0, is_command) orelse return null;
        // Held keys make a command of it, and it types nothing.
        if (is_command) key.text = null;
        return .{ .held = held, .key = key };
    }

    /// What macOS makes of a shortcut before the browser sees the key.
    fn command(self: Chord) ?[]const u8 {
        if (builtin.os.tag != .macos or self.held & ~shift != 4) return null;
        const known = [_]struct { []const u8, []const u8 }{ .{ "a", "selectAll" }, .{ "c", "copy" }, .{ "v", "paste" }, .{ "x", "cut" }, .{ "z", "undo" }, .{ "Z", "redo" } };
        return for (known) |own| {
            if (std.mem.eql(u8, own[0], self.key.name)) break own[1];
        } else null;
    }
};

const testing = std.testing;

test "chords are read as they are written" {
    for ([_]struct { []const u8, u4, []const u8, []const u8, u16, ?[]const u8 }{
        .{ "a", 0, "a", "KeyA", 65, "a" },
        .{ "A", 0, "A", "KeyA", 65, "A" },
        .{ "Shift+a", 8, "A", "KeyA", 65, "A" },
        .{ "Control+A", 2, "a", "KeyA", 65, null },
        .{ "Control+Shift+a", 10, "A", "KeyA", 65, null },
        .{ "Alt+Meta+7", 5, "7", "Digit7", 55, null },
        .{ "Shift+1", 8, "!", "Digit1", 49, "!" },
        .{ "?", 0, "?", "Slash", 191, "?" },
        .{ "+", 0, "+", "Equal", 187, "+" },
        .{ "Control++", 2, "+", "Equal", 187, null },
        .{ "Enter", 0, "Enter", "Enter", 13, "\r" },
        .{ "Control+Enter", 2, "Enter", "Enter", 13, null },
        .{ "Shift+Tab", 8, "Tab", "Tab", 9, null },
        .{ "Space", 0, " ", "Space", 32, " " },
        .{ " ", 0, " ", "Space", 32, " " },
        .{ "Shift", 0, "Shift", "ShiftLeft", 16, null },
        .{ "F1", 0, "F1", "F1", 112, null },
        .{ "F24", 0, "F24", "F24", 135, null },
        .{ "é", 0, "é", "", 0, "é" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const chord = Chord.parse(case[0]).?;
        try testing.expectEqual(case[1], chord.held);
        try testing.expectEqualStrings(case[2], chord.key.name);
        try testing.expectEqualStrings(case[3], chord.key.code);
        try testing.expectEqual(case[4], chord.key.number);
        try testing.expectEqualDeep(case[5], chord.key.text);
    }
    for ([_][]const u8{ "", "ab", "enter", "Ctrl+a", "Control+", "+a", "a+b", "F0", "F25", "F+1", "F01", "\n", "\xff", "Control+ab" }) |text| {
        errdefer std.debug.print("'{s}'\n", .{text});
        try testing.expectEqual(null, Chord.parse(text));
    }
}

test "all that is asked for one wait ends at the same time" {
    const io = testing.io;
    var page: Page = .{ .gpa = testing.allocator, .io = io, .session = undefined, .timeout_ms = 1, .error_arena = .init(testing.allocator) };
    defer page.error_arena.deinit();
    const wait: Wait = .init(&page, .{ .timeout_ms = 0 });
    try testing.expect(limitCalls(&page, wait) == .none);
    const end = page.cutoff;
    const left = end.toDurationFromNow(io).?.raw.toMilliseconds();
    try testing.expect(left > GRACE_MS / 2 and left <= GRACE_MS);
    // Neither a later call nor one inside of another one has more.
    try io.sleep(.fromMilliseconds(5), .awake);
    _ = limitCalls(&page, wait);
    try testing.expectEqual(end, page.cutoff);
    const sooner = milliseconds(io, 10);
    page.cutoff = sooner;
    _ = limitCalls(&page, wait);
    try testing.expectEqual(sooner, page.cutoff);
}

test "a locator is written as it was made" {
    var page: Page = undefined;
    for ([_]struct { Locator, []const u8 }{
        .{ page.locator("#a"), "locator(\"#a\")" },
        .{ page.getByRole("button", .{ .name = "Save" }).first(), "getByRole(\"button\", \"Save\").first()" },
        .{ page.getByRole("list", .{}).last(), "getByRole(\"list\").last()" },
        .{ page.getByText("b", .{}).nth(2), "getByText(\"b\").nth(2)" },
        .{ page.getByLabel("c", .{}), "getByLabel(\"c\")" },
        .{ page.getByTestId("d"), "getByTestId(\"d\")" },
        .{ page.locatorForNode(7), "locatorForNode(7)" },
    }) |case| {
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.mem.print(&buffer, "{f}", .{case[0]}));
    }
}

test "a request is JSON in JavaScript" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try toJson(arena_state.allocator(), .{ .op = .start, .selector = .of(.{ .text = .{ .text = "a\"\u{2028}" } }), .action = .{ .fill = "x" }, .value = "x" });
    try testing.expectEqualStrings("{\"op\":\"start\",\"selector\":{\"text\":{\"text\":\"a\\\"\u{2028}\",\"exact\":false}},\"is_part\":false,\"action\":\"fill\",\"attempt\":0,\"value\":\"x\",\"is_mouse\":false,\"expires_ms\":0}", text);
}

test "only some refusals say that the page is changing" {
    for ([_][]const u8{ "Cannot find context with specified id", "Execution context was destroyed.", "Inspected target navigated or closed", "No frame for given id found", "uniqueContextId not found" }) |text| try testing.expect(isBetweenPages(text));
    try testing.expect(!isBetweenPages("Invalid parameters"));
}
