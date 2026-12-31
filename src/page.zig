//! One tab of a browser, and what a test does with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const connections = @import("connection.zig");
const Connection = connections.Connection;
const Session = connections.Session;
const locators = @import("locator.zig");
const Locator = locators.Locator;
const member = connections.member;
const string = connections.string;
const websocket = @import("websocket.zig");
const milliseconds = websocket.milliseconds;
const isOver = websocket.isOver;

/// Most errors kept. Later ones are only counted.
pub const MAX_ERRORS: usize = 256;
const POLL_MS: i64 = 25;
/// Longest time to wait for the browser to close a tab.
const CLOSE_MS: u32 = 5_000;

pub const PageError = struct {
    kind: Kind,
    text: []const u8,
    /// Script or resource that it is about, or empty.
    url: []const u8,

    pub const Kind = enum {
        /// `console.error`, or a failed `console.assert`.
        console,
        /// An exception or a rejected promise that nothing caught.
        page_error,
        /// Written to the console by the browser, such as a file that failed to load.
        browser,
    };
};

pub const Ready = enum {
    /// The document is parsed.
    dom_content_loaded,
    /// Its images, styles and scripts are there as well.
    load,
};

/// The id of one document that a frame loaded. The next document has another one, also
/// when it has the same address.
pub const Loader = struct {
    /// Chromium has 32 characters.
    bytes: [64]u8 = undefined,
    len: usize = 0,

    pub fn of(text: []const u8) Loader {
        var self: Loader = .{ .len = @min(text.len, 64) };
        @memcpy(self.bytes[0..self.len], text[0..self.len]);
        return self;
    }

    pub fn eql(self: *const Loader, text: []const u8) bool {
        return std.mem.eql(u8, self.bytes[0..self.len], text[0..@min(text.len, 64)]);
    }
};

/// A world of `locator.js` in one document. The number of a context is given again by each
/// process of the browser, and only `name` is the name of no other one.
pub const World = struct {
    id: i64,
    name_buffer: [64]u8,
    name_len: usize,
    /// Whether `locator.js` is there already.
    has_library: bool = false,

    pub fn name(self: *const World) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    /// Null if the name is none that can be kept.
    fn of(id: i64, own_name: []const u8) ?World {
        var self: World = .{ .id = id, .name_buffer = undefined, .name_len = own_name.len };
        if (own_name.len == 0 or own_name.len > self.name_buffer.len) return null;
        @memcpy(self.name_buffer[0..own_name.len], own_name);
        return self;
    }
};

/// One use of `Page.startNavigation`.
pub const Navigation = struct { number: u32 };

/// Sees every event of a page, after the page itself.
pub const Observer = struct {
    context: *anyopaque,
    /// Called in the middle of whatever call of this page reads from the browser. It may `post`
    /// commands but not wait for their replies. `params` is gone after it returns.
    onEvent: *const fn (context: *anyopaque, page: *Page, method: []const u8, params: ?Value) anyerror!void,
};

/// Pages of one browser share its connection, so that they are for one task, which
/// may use them by turns. What happens in a page is only handled while that page is
/// used: requests, dialogs and events of the others wait. They are kept, up to a
/// limit, see `Session` in `connection.zig` and `eventsDropped`.
pub const Page = struct {
    gpa: Allocator,
    io: Io,
    session: *Session,
    /// Empty for the context that the browser starts with.
    context_id: []u8 = &.{},
    /// Whether the context is for this page alone, and ends with it.
    owns_context: bool = false,
    /// Limit for each command.
    timeout_ms: u32,
    /// When all commands have to be done, whatever `timeout_ms` leaves them. For several
    /// that share the time of one task.
    cutoff: Io.Timeout = .none,
    main_frame: []u8 = &.{},
    /// Of the document that the main frame shows, as far as that was read.
    loader: Loader = .{},
    /// The last world of `locator.js` in the main frame that was heard of. It may have gone.
    world: ?World = null,
    /// What `startNavigation` began last.
    started: Started = .{},
    /// Documents that the main frame showed since `navigate` began.
    documents: std.ArrayList(Document) = .empty,
    error_arena: std.heap.ArenaAllocator,
    error_list: std.ArrayList(PageError) = .empty,
    /// Errors that did not fit in the list.
    errors_dropped: usize = 0,
    is_crashed: bool = false,
    observers: std.ArrayList(Observer) = .empty,

    const Document = struct {
        loader: []u8,
        ready: ?Ready = null,
        /// Whether it came after `endRedirects`.
        is_foreign: bool = false,
    };

    const Started = struct {
        number: u32 = 0,
        state: union(enum) {
            /// The command that the browser has not answered yet.
            asked: u32,
            loading: Loader,
            /// Within the same document, which has nothing to load.
            moved,
            failed: anyerror,
        } = .moved,
        has_redirects: bool = true,
    };

    /// For `Browser`. Opens a tab in a context, or in that of the browser when
    /// `context_id` is empty, until `end` at the latest. When it fails, the tab is closed again.
    pub fn open(connection: *Connection, context_id: []const u8, timeout_ms: u32, end: Io.Timeout) !Page {
        const gpa = connection.gpa;
        const io = connection.io;
        const timeout = end.toDeadline(io);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const own_context: ?[]const u8 = if (context_id.len > 0) context_id else null;
        const made = try connection.callToMake(arena, .target, "Target.createTarget", .{ .url = "about:blank", .browserContextId = own_context }, timeout);
        const target = string(member(made, "targetId")) orelse return error.UnexpectedReply;
        errdefer connection.remove(.target, target, milliseconds(io, CLOSE_MS)) catch {};
        var self: Page = .{
            .gpa = gpa,
            .io = io,
            .session = try connection.attach(target, timeout),
            .timeout_ms = timeout_ms,
            .error_arena = .init(gpa),
        };
        errdefer self.destroy();
        errdefer connection.root.setProblem(self.problem()) catch {};
        self.context_id = try gpa.dupe(u8, context_id);

        const session = self.session;
        var ids: [6]u32 = undefined;
        for (ids[0..4], [_][]const u8{ "Page.enable", "Runtime.enable", "Log.enable", "Inspector.enable" }) |*id, method| id.* = try session.send(method, struct {}{}, timeout);
        ids[4] = try session.send("Page.setLifecycleEventsEnabled", .{ .enabled = true }, timeout);
        ids[5] = try session.send("Page.getFrameTree", struct {}{}, timeout);
        var tree: Value = .null;
        for (ids) |id| tree = try session.wait(arena, id, timeout, &self);
        const frame = member(member(tree, "frameTree"), "frame");
        self.main_frame = try gpa.dupe(u8, string(member(frame, "id")) orelse return error.UnexpectedReply);
        self.loader = .of(string(member(frame, "loaderId")) orelse "");
        return self;
    }

    /// Closes the tab, and removes its cookies and storage if they are for it alone.
    pub fn deinit(self: *Page) void {
        const connection = self.session.connection;
        const timeout = milliseconds(self.io, CLOSE_MS);
        if (self.owns_context) {
            _ = connection.dispose(self.context_id, timeout);
        } else {
            // It has gone already if the connection has, or the tab.
            connection.remove(.target, self.session.target, timeout) catch {};
        }
        self.destroy();
    }

    fn destroy(self: *Page) void {
        self.session.connection.detach(self.session);
        self.forgetDocuments();
        self.documents.deinit(self.gpa);
        self.observers.deinit(self.gpa);
        self.gpa.free(self.context_id);
        self.gpa.free(self.main_frame);
        self.error_arena.deinit();
        self.* = undefined;
    }

    fn assertInvariants(self: *const Page) void {
        std.debug.assert(self.error_list.items.len <= MAX_ERRORS);
        std.debug.assert(self.errors_dropped == 0 or self.error_list.items.len == MAX_ERRORS);
    }

    /// Whether it crashed or was closed, as far as that was read already.
    pub fn isGone(self: *const Page) bool {
        return self.is_crashed or self.session.state != .open;
    }

    /// What the page or the browser said about the last call that failed. Valid
    /// until the next one that fails.
    pub fn problem(self: *const Page) []const u8 {
        return self.session.problem;
    }

    /// How many events got lost because other pages were used for too long. If one of
    /// them was needed, such as a request that waits for a `Router`, the next call
    /// fails with `error.EventsLost`, once.
    pub fn eventsDropped(self: *const Page) usize {
        return self.session.events_dropped;
    }

    /// How many commands failed that nobody waited for, such as those of `post`.
    pub fn failedPosts(self: *const Page) usize {
        return self.session.failures_unheard;
    }

    /// What the browser said about the last of these. Valid until the next one.
    pub fn failedPostProblem(self: *const Page) []const u8 {
        return self.session.last_unheard;
    }

    /// Goes to `url` and waits until it is loaded, as are pages that it moves on
    /// to by itself before that.
    pub fn navigate(self: *Page, url: []const u8) !void {
        return self.navigateUntil(url, .load);
    }

    pub fn navigateUntil(self: *Page, url: []const u8, ready: Ready) !void {
        const end = try self.endOf(milliseconds(self.io, self.timeout_ms));
        return self.awaitNavigation(try self.beginNavigation(url, end), ready, end);
    }

    /// Goes to `url` as `navigate` does, but does not wait for it. That is for
    /// `waitForNavigation`.
    pub fn startNavigation(self: *Page, url: []const u8) !Navigation {
        return self.beginNavigation(url, try self.endOf(milliseconds(self.io, self.timeout_ms)));
    }

    /// Waits until the page of a navigation is loaded, or one that it moved on to by itself
    /// before that. After `error.Timeout` it can be waited for again. When the page shows
    /// another document by now, that is `error.NavigationSuperseded`, at once.
    pub fn waitForNavigation(self: *Page, navigation: Navigation, ready: Ready, timeout_ms: u32) !void {
        return self.awaitNavigation(navigation, ready, milliseconds(self.io, timeout_ms));
    }

    /// Says that somebody else is going to act in the page. A document that comes from now on
    /// is none that a navigation moved on to by itself, but takes its place.
    pub fn endRedirects(self: *Page) void {
        self.started.has_redirects = false;
    }

    fn beginNavigation(self: *Page, url: []const u8, end: Io.Timeout) !Navigation {
        if (self.is_crashed) return error.PageCrashed;
        self.forgetDocuments();
        if (self.started.state == .asked) self.session.connection.forget(self.started.state.asked);
        self.started = .{ .number = self.started.number +% 1, .state = .{ .failed = error.Timeout } };
        self.started.state = .{ .asked = try self.session.begin("Page.navigate", .{ .url = url }, end, self) };
        return .{ .number = self.started.number };
    }

    fn awaitNavigation(self: *Page, navigation: Navigation, ready: Ready, end: Io.Timeout) !void {
        if (self.is_crashed) return error.PageCrashed;
        const started = &self.started;
        if (navigation.number != started.number) return self.supersede();
        if (started.state == .asked) {
            const id = started.state.asked;
            started.state = self.readNavigation(id, end) catch |err| {
                if (err == error.Timeout) {
                    try self.session.setProblem("the server has not answered yet");
                    return err;
                }
                self.session.connection.forget(id);
                started.state = .{ .failed = err };
                return err;
            };
        }
        const loader = switch (started.state) {
            .asked => unreachable,
            .loading => |own| own,
            .moved => return for (self.documents.items) |document| {
                if (document.is_foreign) break self.supersede();
            },
            .failed => |err| return err,
        };
        var has_waited = false;
        while (true) : (has_waited = true) {
            switch (self.progressOf(&loader, ready)) {
                .done => return,
                .superseded => return self.supersede(),
                .loading => {},
            }
            // The page may have something to say all the time.
            const is_late = has_waited and isOver(self.io, end);
            if (if (is_late) error.Timeout else self.session.step(end, self)) {} else |err| {
                if (err == error.Timeout) try self.session.setProblem("the page is still loading");
                return err;
            }
        }
    }

    /// The answer to `Page.navigate`, which comes when the server has sent the head of the page.
    fn readNavigation(self: *Page, id: u32, end: Io.Timeout) !@FieldType(Started, "state") {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const result = try self.session.waitOnly(arena_state.allocator(), id, end, self);
        if (string(member(result, "errorText"))) |text| if (text.len > 0) {
            // What somebody else did in the page can have stopped it.
            if (!self.started.has_redirects and std.mem.eql(u8, text, "net::ERR_ABORTED")) return self.supersede();
            try self.session.setProblem(text);
            return error.PageUnreachable;
        };
        return if (string(member(result, "loaderId"))) |loader| .{ .loading = .of(loader) } else .moved;
    }

    fn supersede(self: *Page) error{ OutOfMemory, NavigationSuperseded } {
        self.session.setProblem("the page went to another address before this one was loaded") catch |err| return err;
        return error.NavigationSuperseded;
    }

    fn progressOf(self: *const Page, loader: *const Loader, ready: Ready) enum { loading, done, superseded } {
        const documents = self.documents.items;
        const own = for (documents, 0..) |document, index| {
            if (loader.eql(document.loader)) break index;
        } else return .loading;
        for (documents[own + 1 ..]) |document| if (document.is_foreign) return .superseded;
        const last = documents[documents.len - 1].ready orelse return .loading;
        return if (@backingInt(last) >= @backingInt(ready)) .done else .loading;
    }

    /// The deadline for a command that has until `timeout`, unless `cutoff` comes first.
    fn endOf(self: *const Page, timeout: Io.Timeout) error{Timeout}!Io.Timeout {
        if (isOver(self.io, self.cutoff)) return error.Timeout;
        return websocket.earlier(self.io, timeout, self.cutoff);
    }

    /// The value of a JavaScript expression as JSON, or `null` for one that JSON
    /// does not have, such as `undefined`. Waits for promises. The caller frees it.
    /// After `error.ScriptFailed`, `problem` has the exception. More than 256 values in
    /// each other are `error.ValueTooDeep`.
    pub fn evalJson(self: *Page, expression: []const u8) ![]u8 {
        return self.evalJsonUntil(expression, milliseconds(self.io, self.timeout_ms));
    }

    fn evalJsonUntil(self: *Page, expression: []const u8, timeout: Io.Timeout) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (self.is_crashed) return error.PageCrashed;
        const reply = try self.session.call(arena, "Runtime.evaluate", .{
            .expression = expression,
            .returnByValue = true,
            .awaitPromise = true,
            .userGesture = true,
        }, try self.endOf(timeout), self);
        if (member(reply, "exceptionDetails")) |details| {
            try self.session.setProblem(try describeException(arena, details));
            return error.ScriptFailed;
        }
        const object = member(reply, "result") orelse return error.UnexpectedReply;
        if (string(member(object, "unserializableValue"))) |text| {
            if (std.mem.eql(u8, text, "-0")) return self.gpa.dupe(u8, "0");
            if (!std.mem.endsWith(u8, text, "n")) return self.gpa.dupe(u8, "null"); // NaN and the infinities.
            try self.session.setProblem("JSON has no BigInt");
            return error.ScriptFailed;
        }
        const value = member(object, "value") orelse return self.gpa.dupe(u8, "null");
        return connections.stringify(self.gpa, value);
    }

    /// The value of a JavaScript expression as a `T`. Free it with `deinit`.
    pub fn eval(self: *Page, comptime T: type, expression: []const u8) !std.json.Parsed(T) {
        const text = try self.evalJson(expression);
        defer self.gpa.free(text);
        return std.json.parseFromSlice(T, self.gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// Waits until an expression is true, or until a function returns something
    /// true. Fails with `error.Timeout` when that takes longer, and at once when it
    /// throws. The page may move on to another one in the meantime.
    pub fn waitForFunction(self: *Page, expression: []const u8, timeout_ms: u32) !void {
        const script = try std.fmt.allocPrint(self.gpa, "(async () => {{ const value = ({s}\n); return Boolean(await (typeof value === 'function' ? value() : value)); }})()", .{expression});
        defer self.gpa.free(script);
        const timeout = milliseconds(self.io, timeout_ms);
        while (true) {
            if (self.evalJsonUntil(script, timeout)) |text| {
                defer self.gpa.free(text);
                if (std.mem.eql(u8, text, "true")) return;
            } else |err| if (err != error.BrowserRefused or !isBetweenPages(self.problem())) return err;
            if (timeout.toDurationFromNow(self.io).?.raw.nanoseconds <= 0) return error.Timeout;
            try self.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
    }

    /// Size of the page in CSS pixels, with `dpr` device pixels for each.
    pub fn setViewport(self: *Page, width: u32, height: u32, dpr: f64) !void {
        try self.command("Emulation.setDeviceMetricsOverride", .{ .width = width, .height = height, .deviceScaleFactor = dpr, .mobile = false });
    }

    /// Scrolls to the first element that matches, and clicks on its middle. Fails
    /// when there is none, or when a person could not click on it.
    pub fn clickSelector(self: *Page, selector: []const u8) !void {
        const quoted = try std.json.Stringify.valueAlloc(self.gpa, selector, .{});
        defer self.gpa.free(quoted);
        const script = try std.mem.concat(self.gpa, u8, &.{ find_script, "(", quoted, ")" });
        defer self.gpa.free(script);
        const found = try self.eval(Found, script);
        defer found.deinit();
        const x, const y = found.value.at orelse {
            const text = try std.fmt.allocPrint(self.gpa, "{s}: {s}", .{ selector, found.value.problem });
            defer self.gpa.free(text);
            try self.session.setProblem(text);
            return if (found.value.exists) error.ElementNotClickable else error.ElementNotFound;
        };
        try self.clickPoint(x, y);
    }

    /// Presses and releases the left button, in CSS pixels from the top left.
    pub fn clickPoint(self: *Page, x: f64, y: f64) !void {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidPoint;
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseMoved", .x = x, .y = y });
        try self.command("Input.dispatchMouseEvent", .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .buttons = 1, .clickCount = 1 });
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .buttons = 0, .clickCount = 1 });
    }

    /// Presses and releases a key, given as `KeyboardEvent.key` and `.code`, such
    /// as `("a", "KeyA")` or `("Enter", "Enter")`. A single character is typed too.
    pub fn dispatchKey(self: *Page, key: []const u8, code: []const u8) !void {
        const typed = typedText(key);
        const number = keyNumber(key, code);
        try self.command("Input.dispatchKeyEvent", .{
            .type = if (typed != null) "keyDown" else "rawKeyDown",
            .key = key,
            .code = code,
            .windowsVirtualKeyCode = number,
            .text = typed,
        });
        try self.command("Input.dispatchKeyEvent", .{ .type = "keyUp", .key = key, .code = code, .windowsVirtualKeyCode = number });
    }

    /// Everything that went wrong since the page was opened, or since
    /// `clearErrors`. Valid until the next call to the page.
    pub fn errors(self: *Page) ![]const PageError {
        // The reply comes after all events that the page caused before.
        const text = try self.evalJson("0");
        self.gpa.free(text);
        return self.error_list.items;
    }

    pub fn clearErrors(self: *Page) void {
        self.error_list = .empty;
        self.errors_dropped = 0;
        _ = self.error_arena.reset(.free_all);
    }

    /// What the page looks like, as the bytes of a PNG file. The caller frees them.
    pub fn screenshotPng(self: *Page) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), "Page.captureScreenshot", .{ .format = "png" });
        const data = string(member(reply, "data")) orelse return error.UnexpectedReply;
        const decoder = std.base64.standard.Decoder;
        const png = try self.gpa.alloc(u8, decoder.calcSizeForSlice(data) catch return error.UnexpectedReply);
        errdefer self.gpa.free(png);
        decoder.decode(png, data) catch return error.UnexpectedReply;
        return png;
    }

    /// Sends any command of the protocol. The result lives in `arena`.
    pub fn call(self: *Page, arena: Allocator, method: []const u8, params: anytype) !Value {
        if (self.is_crashed) return error.PageCrashed;
        return self.session.call(arena, method, params, try self.endOf(milliseconds(self.io, self.timeout_ms)), self);
    }

    /// The first half of `call`, so that the next command need not wait for this one. The
    /// browser takes them in their order. `receive` or `forget` has to follow.
    pub fn send(self: *Page, method: []const u8, params: anytype) !u32 {
        if (self.is_crashed) return error.PageCrashed;
        return self.session.begin(method, params, try self.endOf(milliseconds(self.io, self.timeout_ms)), self);
    }

    /// The second half of `call`.
    pub fn receive(self: *Page, arena: Allocator, id: u32) !Value {
        errdefer self.forget(id);
        if (self.is_crashed) return error.PageCrashed;
        return self.session.wait(arena, id, try self.endOf(milliseconds(self.io, self.timeout_ms)), self);
    }

    /// Lets go of a command whose reply does not matter any more.
    pub fn forget(self: *Page, id: u32) void {
        self.session.connection.forget(id);
    }

    /// Sends a command without waiting for its reply. `failedPosts` counts those that
    /// the browser refused.
    pub fn post(self: *Page, method: []const u8, params: anytype) !void {
        if (self.is_crashed) return error.PageCrashed;
        try self.session.post(method, params);
    }

    /// Handles all that the page sent. If there is nothing, waits at most `timeout_ms`
    /// for something. Returns whether there was anything.
    pub fn pump(self: *Page, timeout_ms: u32) !bool {
        if (self.is_crashed) return error.PageCrashed;
        return self.session.pump(milliseconds(self.io, timeout_ms), self);
    }

    pub fn addObserver(self: *Page, observer: Observer) Allocator.Error!void {
        try self.observers.append(self.gpa, observer);
    }

    /// Removes the observers that were added with this `context`. Not to be called
    /// by an observer.
    pub fn removeObserver(self: *Page, context: *anyopaque) void {
        var index = self.observers.items.len;
        while (index > 0) {
            index -= 1;
            if (self.observers.items[index].context == context) _ = self.observers.orderedRemove(index);
        }
    }

    /// Sends a command as `post` does. If the browser refuses it, another one is sent
    /// instead.
    pub fn postOr(self: *Page, method: []const u8, params: anytype, comptime other_method: []const u8, other_params: anytype) !void {
        if (self.is_crashed) return error.PageCrashed;
        try self.session.postOr(method, params, other_method, other_params);
    }

    /// Sets what `problem` returns, before returning an error.
    pub fn setProblem(self: *Page, text: []const u8) Allocator.Error!void {
        try self.session.setProblem(text);
    }

    /// Elements that match a CSS selector. The page must not move while a locator
    /// is in use.
    pub fn locator(self: *Page, css: []const u8) Locator {
        return .{ .page = self, .selector = .{ .css = css } };
    }

    /// Elements with an ARIA role, given or implied, and optionally with a name.
    pub fn getByRole(self: *Page, role: []const u8, options: locators.RoleOptions) Locator {
        return .{ .page = self, .selector = .{ .role = .{ .role = role, .options = options } } };
    }

    /// The innermost elements that show a text.
    pub fn getByText(self: *Page, text: []const u8, options: locators.TextOptions) Locator {
        return .{ .page = self, .selector = .{ .text = .{ .text = text, .options = options } } };
    }

    /// Form controls by the text of their label.
    pub fn getByLabel(self: *Page, text: []const u8, options: locators.TextOptions) Locator {
        return .{ .page = self, .selector = .{ .label = .{ .text = text, .options = options } } };
    }

    /// Elements by their `data-testid` attribute.
    pub fn getByTestId(self: *Page, id: []const u8) Locator {
        return .{ .page = self, .selector = .{ .test_id = id } };
    }

    /// The one element with this `backendNodeId`, as `Accessibility.getFullAXTree` and
    /// others of the protocol give it. Once it has left the page, or the page has gone on
    /// to another document, everything fails with `error.StaleNode` at once, but for
    /// waiting until it is hidden or detached. The id has to be one of the document that the
    /// page shows now, because the next one can have the same id for something else.
    pub fn locatorForNode(self: *Page, backend_node_id: i64) Locator {
        return .{ .page = self, .selector = .{ .node = .{ .id = backend_node_id, .loader = self.loader } } };
    }

    /// As `locatorForNode`, for a node of the document that has this `loaderId`.
    pub fn locatorForNodeOf(self: *Page, backend_node_id: i64, loader: []const u8) Locator {
        return .{ .page = self, .selector = .{ .node = .{ .id = backend_node_id, .loader = .of(loader) } } };
    }

    fn command(self: *Page, method: []const u8, params: anytype) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        _ = try self.call(arena_state.allocator(), method, params);
    }

    /// For `Session`.
    pub fn onEvent(self: *Page, method: []const u8, params: ?Value) anyerror!void {
        const handled = self.handleEvent(method, params);
        // An observer may add others, which see the next event.
        const count = self.observers.items.len;
        for (0..count) |index| {
            const observer = self.observers.items[index];
            try observer.onEvent(observer.context, self, method, params);
        }
        try handled;
    }

    fn handleEvent(self: *Page, method: []const u8, params: ?Value) !void {
        const Event = enum {
            @"Inspector.targetCrashed",
            @"Log.entryAdded",
            @"Page.frameNavigated",
            @"Page.javascriptDialogOpening",
            @"Page.lifecycleEvent",
            @"Runtime.consoleAPICalled",
            @"Runtime.exceptionThrown",
            @"Runtime.executionContextCreated",
            @"Runtime.executionContextDestroyed",
            @"Runtime.executionContextsCleared",
        };
        switch (std.meta.stringToEnum(Event, method) orelse return) {
            .@"Inspector.targetCrashed" => {
                self.is_crashed = true;
                return error.PageCrashed;
            },
            // The page stands still until someone answers.
            .@"Page.javascriptDialogOpening" => try self.session.post("Page.handleJavaScriptDialog", .{ .accept = true }),
            .@"Page.frameNavigated" => {
                const frame = member(params, "frame");
                if (!std.mem.eql(u8, string(member(frame, "id")) orelse return, self.main_frame)) return;
                try self.addDocument(string(member(frame, "loaderId")) orelse return);
            },
            .@"Page.lifecycleEvent" => {
                if (!std.mem.eql(u8, string(member(params, "frameId")) orelse return, self.main_frame)) return;
                const name = string(member(params, "name")) orelse return;
                const ready: Ready = if (std.mem.eql(u8, name, "load")) .load else if (std.mem.eql(u8, name, "DOMContentLoaded")) .dom_content_loaded else return;
                const loader = string(member(params, "loaderId")) orelse return;
                for (self.documents.items) |*document| {
                    if (std.mem.eql(u8, document.loader, loader) and document.ready != .load) document.ready = ready;
                }
            },
            .@"Runtime.consoleAPICalled" => {
                const kind = string(member(params, "type")) orelse return;
                if (!std.mem.eql(u8, kind, "error") and !std.mem.eql(u8, kind, "assert")) return;
                if (!self.hasRoomForError()) return;
                const arena = self.error_arena.allocator();
                const frames = member(member(params, "stackTrace"), "callFrames");
                const top = if (frames != null and frames.? == .array and frames.?.array.items.len > 0) frames.?.array.items[0] else null;
                try self.addError(.console, try describeArguments(arena, member(params, "args")), string(member(top, "url")) orelse "");
            },
            .@"Runtime.exceptionThrown" => {
                const details = member(params, "exceptionDetails") orelse return;
                if (!self.hasRoomForError()) return;
                try self.addError(.page_error, try describeException(self.error_arena.allocator(), details), string(member(details, "url")) orelse "");
            },
            .@"Runtime.executionContextCreated" => {
                const context = member(params, "context");
                if (!std.mem.eql(u8, string(member(context, "name")) orelse return, locators.world_name)) return;
                if (!std.mem.eql(u8, string(member(member(context, "auxData"), "frameId")) orelse return, self.main_frame)) return;
                self.world = .of(connections.integer(member(context, "id")) orelse return, string(member(context, "uniqueId")) orelse "");
            },
            .@"Runtime.executionContextDestroyed" => {
                const world = self.world orelse return;
                if (std.mem.eql(u8, string(member(params, "executionContextUniqueId")) orelse return, world.name())) self.world = null;
            },
            .@"Runtime.executionContextsCleared" => self.world = null,
            .@"Log.entryAdded" => {
                const entry = member(params, "entry");
                if (!std.mem.eql(u8, string(member(entry, "level")) orelse return, "error")) return;
                if (!self.hasRoomForError()) return;
                try self.addError(.browser, string(member(entry, "text")) orelse "", string(member(entry, "url")) orelse "");
            },
        }
    }

    fn addDocument(self: *Page, loader: []const u8) Allocator.Error!void {
        self.loader = .of(loader);
        const own = try self.gpa.dupe(u8, loader);
        errdefer self.gpa.free(own);
        try self.documents.append(self.gpa, .{ .loader = own, .is_foreign = !self.started.has_redirects });
    }

    fn forgetDocuments(self: *Page) void {
        for (self.documents.items) |document| self.gpa.free(document.loader);
        self.documents.clearRetainingCapacity();
    }

    /// Counts the error when there is not. Asked before its text is made, which would
    /// stay in the arena.
    fn hasRoomForError(self: *Page) bool {
        defer self.assertInvariants();
        if (self.error_list.items.len < MAX_ERRORS) return true;
        self.errors_dropped += 1;
        return false;
    }

    fn addError(self: *Page, kind: PageError.Kind, text: []const u8, url: []const u8) Allocator.Error!void {
        defer self.assertInvariants();
        const arena = self.error_arena.allocator();
        try self.error_list.append(arena, .{ .kind = kind, .text = try arena.dupe(u8, text), .url = try arena.dupe(u8, url) });
    }
};

const Found = struct {
    exists: bool,
    at: ?struct { f64, f64 } = null,
    problem: []const u8 = "",
};

const find_script =
    \\((selector) => {
    \\  const element = document.querySelector(selector);
    \\  if (!element) return { exists: false, problem: "nothing matches" };
    \\  element.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
    \\  const box = [...element.getClientRects()].find((one) => one.width > 0 && one.height > 0);
    \\  if (!box) return { exists: true, problem: "it takes no space on the page" };
    \\  const at = [box.left + box.width / 2, box.top + box.height / 2];
    \\  const top = document.elementFromPoint(...at);
    \\  if (!top) return { exists: true, problem: "it is outside of the page" };
    \\  if (top !== element && !element.contains(top)) return { exists: true, problem: `<${top.localName}> covers it` };
    \\  return { exists: true, at };
    \\})
;

/// Whether the browser refused because the old page is gone and the next one is
/// not there yet.
fn isBetweenPages(problem: []const u8) bool {
    return for ([_][]const u8{ "xecution context", "context with specified id", "navigated or closed" }) |part| {
        if (std.mem.find(u8, problem, part) != null) break true;
    } else false;
}

fn describeException(arena: Allocator, details: Value) Allocator.Error![]const u8 {
    const exception = member(details, "exception");
    if (string(member(exception, "description"))) |text| return text;
    const text = string(member(details, "text")) orelse "Uncaught";
    const object = exception orelse return text;
    return std.mem.concat(arena, u8, &.{ text, " ", try describe(arena, object) });
}

fn describeArguments(arena: Allocator, args: ?Value) Allocator.Error![]const u8 {
    const list = args orelse return "";
    if (list != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (list.array.items, 0..) |arg, index| {
        if (index > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, try describe(arena, arg));
    }
    return out.items;
}

/// A `RemoteObject` as the console would show it.
fn describe(arena: Allocator, object: Value) Allocator.Error![]const u8 {
    if (member(object, "value")) |value| return string(value) orelse connections.stringify(arena, value) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.ValueTooDeep => "(too deep)",
    };
    for ([_][]const u8{ "description", "unserializableValue", "type" }) |name| if (string(member(object, name))) |text| return text;
    return "";
}

/// What a key types, if it types anything.
fn typedText(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "Enter")) return "\r";
    if (key.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(key[0]) catch return null;
    return if (len == key.len) key else null;
}

/// The old `KeyboardEvent.keyCode`, which many pages still read, or 0.
fn keyNumber(key: []const u8, code: []const u8) u16 {
    const named = [_]struct { []const u8, u16 }{
        .{ "Backspace", 8 },    .{ "Tab", 9 },           .{ "Enter", 13 },      .{ "NumpadEnter", 13 },  .{ "ShiftLeft", 16 },  .{ "ShiftRight", 16 },
        .{ "ControlLeft", 17 }, .{ "ControlRight", 17 }, .{ "AltLeft", 18 },    .{ "AltRight", 18 },     .{ "Pause", 19 },      .{ "CapsLock", 20 },
        .{ "Escape", 27 },      .{ "Space", 32 },        .{ "PageUp", 33 },     .{ "PageDown", 34 },     .{ "End", 35 },        .{ "Home", 36 },
        .{ "ArrowLeft", 37 },   .{ "ArrowUp", 38 },      .{ "ArrowRight", 39 }, .{ "ArrowDown", 40 },    .{ "Insert", 45 },     .{ "Delete", 46 },
        .{ "MetaLeft", 91 },    .{ "MetaRight", 92 },    .{ "Semicolon", 186 }, .{ "Equal", 187 },       .{ "Comma", 188 },     .{ "Minus", 189 },
        .{ "Period", 190 },     .{ "Slash", 191 },       .{ "Backquote", 192 }, .{ "BracketLeft", 219 }, .{ "Backslash", 220 }, .{ "BracketRight", 221 },
        .{ "Quote", 222 },
    };
    for (named) |own| if (std.mem.eql(u8, own[0], code)) return own[1];
    if (std.mem.cutPrefix(u8, code, "Key")) |letter| if (letter.len == 1 and std.ascii.isUpper(letter[0])) return letter[0];
    if (std.mem.cutPrefix(u8, code, "Digit")) |digit| if (digit.len == 1 and std.ascii.isDigit(digit[0])) return digit[0];
    if (std.mem.cutPrefix(u8, code, "Numpad")) |digit| if (digit.len == 1 and std.ascii.isDigit(digit[0])) return 96 + @as(u16, digit[0] - '0');
    if (code.len >= 2 and code[0] == 'F') if (std.fmt.parseInt(u8, code[1..], 10)) |number| {
        if (number >= 1 and number <= 24) return 111 + @as(u16, number);
    } else |_| {};
    return if (key.len == 1 and std.ascii.isAlphanumeric(key[0])) std.ascii.toUpper(key[0]) else 0;
}

const testing = std.testing;

test "a key has the number that browsers give it" {
    for ([_]struct { []const u8, []const u8, u16 }{
        .{ "a", "KeyA", 65 },  .{ "7", "Digit7", 55 },   .{ "!", "Digit1", 49 },        .{ "F1", "F1", 112 }, .{ "F24", "F24", 135 },
        .{ " ", "Space", 32 }, .{ "5", "Numpad5", 101 }, .{ "ArrowUp", "ArrowUp", 38 }, .{ "x", "", 88 },
        .{ "é", "", 0 },
        .{ "Fn", "Fn", 0 },    .{ "F25", "F25", 0 },     .{ "?", "Slash", 191 },
    }) |case| try testing.expectEqual(case[2], keyNumber(case[0], case[1]));
}

test "only single characters and Enter type something" {
    try testing.expectEqualStrings("a", typedText("a").?);
    try testing.expectEqualStrings("é", typedText("é").?);
    try testing.expectEqualStrings("\r", typedText("Enter").?);
    for ([_][]const u8{ "", "Escape", "ab", "F1" }) |key| try testing.expectEqual(null, typedText(key));
}

test "errors that are only counted take no memory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var page: Page = .{ .gpa = testing.allocator, .io = testing.io, .session = undefined, .timeout_ms = 1, .error_arena = .init(testing.allocator) };
    defer page.error_arena.deinit();
    const events = [_]struct { []const u8, Value }{
        .{ "Runtime.consoleAPICalled", try std.json.parseFromSliceLeaky(Value, arena, "{\"type\":\"error\",\"args\":[{\"value\":\"some words\"},{\"value\":{\"a\":[1,2,3]}}]}", .{}) },
        .{ "Runtime.exceptionThrown", try std.json.parseFromSliceLeaky(Value, arena, "{\"exceptionDetails\":{\"text\":\"Uncaught\",\"exception\":{\"value\":\"some words\"}}}", .{}) },
        .{ "Log.entryAdded", try std.json.parseFromSliceLeaky(Value, arena, "{\"entry\":{\"level\":\"error\",\"text\":\"some words\"}}", .{}) },
    };
    while (page.error_list.items.len < MAX_ERRORS) try page.handleEvent(events[0][0], events[0][1]);
    const capacity = page.error_arena.queryCapacity();
    for (0..10_000) |index| try page.handleEvent(events[index % events.len][0], events[index % events.len][1]);
    try testing.expectEqual(capacity, page.error_arena.queryCapacity());
    try testing.expectEqual(10_000, page.errors_dropped);
}

test "a world is that of the document in the main frame, until it goes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var main_frame = "F".*;
    var page: Page = .{ .gpa = testing.allocator, .io = testing.io, .session = undefined, .timeout_ms = 1, .main_frame = &main_frame, .error_arena = .init(testing.allocator) };
    const created = "Runtime.executionContextCreated";
    const own = "{\"context\":{\"id\":3,\"uniqueId\":\"3.1\",\"name\":\"loupe\",\"auxData\":{\"frameId\":\"F\"}}}";
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ created, "{\"context\":{\"id\":1,\"uniqueId\":\"1.1\",\"name\":\"\",\"auxData\":{\"frameId\":\"F\"}}}", null },
        .{ created, "{\"context\":{\"id\":2,\"uniqueId\":\"2.1\",\"name\":\"loupe\",\"auxData\":{\"frameId\":\"G\"}}}", null },
        .{ created, own, "3.1" },
        .{ "Runtime.executionContextDestroyed", "{\"executionContextId\":3,\"executionContextUniqueId\":\"3.7\"}", "3.1" },
        .{ "Runtime.executionContextDestroyed", "{\"executionContextId\":3,\"executionContextUniqueId\":\"3.1\"}", null },
        .{ created, own, "3.1" },
        .{ "Runtime.executionContextsCleared", "{}", null },
        .{ created, own, "3.1" },
        .{ created, "{\"context\":{\"id\":3,\"uniqueId\":\"" ++ @as([65]u8, @splat('4')) ++ "\",\"name\":\"loupe\",\"auxData\":{\"frameId\":\"F\"}}}", null },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try page.handleEvent(case[0], try std.json.parseFromSliceLeaky(Value, arena, case[1], .{}));
        if (case[2]) |name| try testing.expectEqualStrings(name, page.world.?.name()) else try testing.expectEqual(null, page.world);
    }
}

test "console arguments and exceptions become text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"type":"string","value":"got"},{"type":"number","value":1.50},{"type":"object","value":{"a":null}},
        \\ {"type":"object","description":"Error: x\n    at y"},{"type":"number","unserializableValue":"NaN","description":"NaN"},{"type":"undefined"}]
    , .{ .parse_numbers = false });
    try testing.expectEqualStrings("got 1.50 {\"a\":null} Error: x\n    at y NaN undefined", try describeArguments(arena, args));
    try testing.expectEqualStrings("", try describeArguments(arena, null));
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"text\":\"Uncaught\",\"exception\":{\"description\":\"TypeError: no\"}}", "TypeError: no" },
        .{ "{\"text\":\"Uncaught\",\"exception\":{\"type\":\"string\",\"value\":\"plain\"}}", "Uncaught plain" },
        .{ "{\"text\":\"Uncaught SyntaxError: x\"}", "Uncaught SyntaxError: x" },
    }) |case| {
        const details = try std.json.parseFromSliceLeaky(Value, arena, case[0], .{});
        try testing.expectEqualStrings(case[1], try describeException(arena, details));
    }
}
