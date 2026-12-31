//! Starts a headless Chromium, and makes sure that nothing of it stays behind.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const bound = @import("bound.zig");
const connection = @import("connection.zig");
const endpoint = @import("endpoint.zig");
const hubs = @import("hub.zig");
const pipe = @import("pipe.zig");
const websocket = @import("websocket.zig");
const Page = @import("page.zig").Page;
const milliseconds = websocket.milliseconds;

/// Most bytes kept of what Chromium writes to stderr.
const MAX_LOG_BYTES: usize = 64 * 1024;
/// Longest time to wait for all processes of Chromium to leave.
const LEAVE_MS: u32 = 5_000;
/// Longest time to wait for the browser to remove a context.
const DISPOSE_MS: u32 = 5_000;
/// Longest time to wait for what a browser that went away still had to say.
const LAST_WORDS_MS: u32 = 1_000;
const WIPE_TRIES: usize = 40;
const WIPE_PAUSE_MS: i64 = 50;
/// In each profile, and locked for as long as somebody has it.
const LOCK_NAME = "loupe.lock";
const TOKEN_BYTES: usize = 8;

/// Names the executable instead of the usual places.
pub const env_name = "CHROME";

pub const Options = struct {
    /// Chromium to start, as a path or as a name in `PATH`. Null looks for one with
    /// `findExecutable`.
    executable: ?[]const u8 = null,
    /// Needed as root and in containers without user namespaces. Only for pages
    /// that you trust.
    has_no_sandbox: bool = false,
    /// Given to Chromium after the arguments of its own.
    extra_args: []const []const u8 = &.{},
    /// Directory for the profile, which is made there and removed in `deinit`.
    profile_parent: []const u8 = ".zig-cache/loupe",
    /// How to talk to Chromium.
    transport: enum {
        /// A port on the loopback interface, which any program of this machine can
        /// connect to.
        websocket,
        /// Two pipes that nobody else has. `error.PipeUnsupported` where the system
        /// does not give them.
        pipe,
    } = .websocket,
    /// Limit for the start, and for each command of a page.
    timeout_ms: u32 = 30_000,
    /// Whether Linux kills Chromium when the thread that starts it ends, however that ends. For
    /// programs whose threads last as long as they do, as those of `Io.Threaded` do. Windows
    /// always ends Chromium with the program. Elsewhere only one with pipes leaves by itself.
    is_tied: bool = false,
    /// Gets the last words of a Chromium that did not start.
    log: ?*Io.Writer = null,
};

pub const ConnectOptions = struct {
    /// Limit for the connection, and for each command of a page.
    timeout_ms: u32 = 30_000,
};

/// Cookies and storage that its pages share, and no other page sees.
pub const Context = struct {
    browser: *Browser,
    /// Empty for the context that the browser starts with.
    id: []u8,

    /// Opens an empty tab. Close it with `Page.deinit` before the context.
    pub fn newPage(self: *Context) !Page {
        return .open(self.browser.control, self.id, self.browser.timeout_ms, milliseconds(self.browser.io, self.browser.timeout_ms));
    }

    /// Removes the cookies and the storage, unless they are those that the browser
    /// starts with.
    pub fn deinit(self: *Context) void {
        self.browser.dispose(self.id);
        self.browser.gpa.free(self.id);
        self.* = undefined;
    }
};

/// Belongs to one task, as do all its contexts and pages. Pages do not mind when it
/// is moved, contexts do.
pub const Browser = struct {
    gpa: Allocator,
    io: Io,
    /// Without an id if this did not start the browser.
    process: std.process.Child,
    job: bound.Job = .{},
    /// Absolute path of the directory that belongs to this browser alone. Empty if
    /// this did not start the browser.
    profile: []u8,
    /// Says that the profile is in use, where files can be locked.
    lock: ?Io.File = null,
    /// Null if this did not start the browser.
    stderr: ?*Stderr,
    /// Shared by all pages.
    control: *connection.Connection,
    timeout_ms: u32,

    /// Starts Chromium, which gets the environment `environ_map` as well.
    /// When that is canceled, nothing stays behind.
    pub fn launch(gpa: Allocator, io: Io, environ_map: *const Environ.Map, options: Options) !Browser {
        // Only the wait for Chromium may take long. The rest is short, and cleaning up would
        // stop halfway.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const executable = if (options.executable) |named| try findNamed(gpa, io, environ_map, named) else try findExecutable(gpa, io, environ_map);
        defer gpa.free(executable);
        const profile = try makeProfile(gpa, io, options.profile_parent);
        errdefer gpa.free(profile);
        errdefer wipe(io, profile);
        // Some file systems have no locks. Then nobody finds out that it is stale.
        const lock = lockProfile(io, profile) catch null;
        errdefer if (lock) |own| own.close(io);

        const has_pipe = options.transport == .pipe;
        const pair: ?pipe.Pair = if (has_pipe and builtin.os.tag == .windows) try .init(io) else null;
        // Null as soon as others have the files.
        var unused = pair;
        var untaken = pair;
        defer if (untaken) |own| own.closeTheirs(io);
        errdefer if (unused) |own| own.closeOurs(io);
        const pipe_arg = if (pair) |own| try own.argument(gpa) else null;
        defer if (pipe_arg) |arg| gpa.free(arg);

        const profile_arg = try std.mem.concat(gpa, u8, &.{ "--user-data-dir=", profile });
        defer gpa.free(profile_arg);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        const is_dup = has_pipe and builtin.os.tag != .windows;
        if (is_dup) try argv.appendSlice(gpa, &pipe.shell_args);
        try argv.append(gpa, executable);
        try argv.append(gpa, if (has_pipe) "--remote-debugging-pipe" else "--remote-debugging-port=0");
        if (pipe_arg) |arg| try argv.append(gpa, arg);
        try argv.appendSlice(gpa, &fixed_args);
        try argv.append(gpa, profile_arg);
        if (options.has_no_sandbox) try argv.append(gpa, "--no-sandbox");
        try argv.appendSlice(gpa, options.extra_args);
        try argv.append(gpa, "about:blank");
        var started = try bound.spawn(gpa, io, .{
            .argv = argv.items,
            .environ_map = environ_map,
            .stdin = if (is_dup) .pipe else .ignore,
            .stdout = if (is_dup) .pipe else .ignore,
            .stderr = .pipe,
            .inherit_files = if (pair) |*own| &own.theirs else &.{},
        }, options.is_tied);
        errdefer started.job.close();
        const process = &started.child;
        errdefer end(io, process);
        if (pair) |own| {
            own.closeTheirs(io);
            untaken = null;
        }

        const stderr = try gpa.create(Stderr);
        errdefer gpa.destroy(stderr);
        stderr.* = .{ .file = process.stderr.? };
        stderr.task = try io.concurrent(Stderr.drain, .{ stderr, io });
        // The task has to be over before `end` closes the pipe.
        errdefer {
            // Nobody has asked it to leave, and it may be hung.
            kill(process);
            stop(io, process, stderr);
        }

        const timeout = milliseconds(io, options.timeout_ms);
        const ours: ?[2]Io.File = if (pair) |own| .{ own.from, own.to } else if (is_dup) .{ process.stdout.?, process.stdin.? } else null;
        unused = null;
        if (is_dup) {
            process.stdin = null;
            process.stdout = null;
        }
        _ = io.swapCancelProtection(protection);
        const reached = reach(gpa, io, ours, stderr, timeout);
        _ = io.swapCancelProtection(.blocked);
        const control = reached catch |err| {
            if (err != error.Canceled) if (options.log) |log| try log.print("chromium: {t}: {s}\n{s}\n", .{ err, executable, stderr.text() });
            return err;
        };
        return .{
            .gpa = gpa,
            .io = io,
            .process = process.*,
            .job = started.job,
            .profile = profile,
            .lock = lock,
            .stderr = stderr,
            .control = control,
            .timeout_ms = options.timeout_ms,
        };
    }

    /// Takes over the files, which are what Chromium writes to and reads from.
    fn reach(gpa: Allocator, io: Io, files: ?[2]Io.File, stderr: *Stderr, timeout: Io.Timeout) !*connection.Connection {
        var transport: connection.Transport = if (files) |own| .{ .pipe = .init(gpa, io, own[0], own[1]) } else socket: {
            const port, const path = try stderr.waitForAddress(io, timeout);
            break :socket .{ .websocket = try .connect(gpa, io, port, path, timeout) };
        };
        const control = connection.Connection.create(gpa, io, transport) catch |err| {
            transport.deinit();
            return err;
        };
        if (files == null) return control;
        errdefer control.destroy();
        // Only its first reply says that Chromium listens to the pipe.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        _ = control.call(arena_state.allocator(), "Browser.getVersion", struct {}{}, timeout, {}) catch |err| {
            if (err != error.ConnectionClosed) return err;
            // Its last words may still be on their way.
            stderr.left.waitTimeout(io, milliseconds(io, LAST_WORDS_MS)) catch {};
            return error.BrowserExited;
        };
        return control;
    }

    /// Uses a browser that already runs. `address` is `http://host:port` or the
    /// `ws://` address of the browser. `deinit` leaves that browser running.
    ///
    /// Encryption is `error.TlsUnsupported`, and any other address that makes no
    /// sense is `error.InvalidEndpoint`. A host that is given by its name, except for
    /// `localhost`, is `error.EndpointRefused` by Chromium itself.
    pub fn connectOverCDP(gpa: Allocator, io: Io, address: []const u8, options: ConnectOptions) !Browser {
        const timeout = milliseconds(io, options.timeout_ms);
        const parts = try endpoint.parse(address);
        const found = if (parts.path == null) try endpoint.findPath(gpa, io, parts, timeout) else null;
        defer if (found) |path| gpa.free(path);
        var transport: connection.Transport = .{ .websocket = try .connectTo(gpa, io, parts.host, parts.port, parts.path orelse found.?, timeout) };
        errdefer transport.deinit();
        return .ofOthers(try .create(gpa, io, transport), options.timeout_ms);
    }

    /// One that this did not start.
    fn ofOthers(control: *connection.Connection, timeout_ms: u32) Browser {
        return .{
            .gpa = control.gpa,
            .io = control.io,
            .process = .{ .id = null, .thread_handle = undefined, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false },
            .profile = &.{},
            .stderr = null,
            .control = control,
            .timeout_ms = timeout_ms,
        };
    }

    /// Closes Chromium with all its processes, and removes the profile. A browser
    /// that this did not start goes on, without the contexts that were made here.
    /// All pages and contexts must be closed.
    pub fn deinit(self: *Browser) void {
        if (self.stderr) |stderr| {
            // Leaving in good order takes Chromium seconds, and saves a profile that is
            // about to be removed. Only where it cannot be killed at once is it asked.
            if (builtin.os.tag == .windows) self.control.root.post("Browser.close", struct {}{}) catch {};
            stop(self.io, &self.process, stderr);
            end(self.io, &self.process);
            self.job.close();
            self.gpa.destroy(stderr);
            dropSocket(self.io, self.profile);
            if (self.lock) |lock| lock.close(self.io);
            wipe(self.io, self.profile);
        } else self.control.settle(milliseconds(self.io, DISPOSE_MS));
        self.control.destroy();
        self.gpa.free(self.profile);
        self.* = undefined;
    }

    /// Kills Chromium and waits for nothing, so that all that waits for an answer of it fails
    /// with `error.ConnectionClosed`. `deinit` still has to follow. Until that begins, any
    /// task may do this. Does nothing to a browser that this did not start.
    pub fn abort(self: *const Browser) void {
        kill(&self.process);
    }

    /// What the browser said about the last page or context that could not be opened.
    /// Valid until the next one.
    pub fn problem(self: *const Browser) []const u8 {
        return self.control.root.problem;
    }

    /// Opens an empty tab with cookies and storage of its own, which are gone after
    /// `Page.deinit`. Close it before the browser.
    pub fn openPage(self: *Browser) !Page {
        return self.openPageUntil(.none);
    }

    /// As `openPage`, and all of it has to be done at `end`, if that comes before the limit
    /// for a command.
    pub fn openPageUntil(self: *Browser, end_at: Io.Timeout) !Page {
        // One limit for the context and the page, so that they do not add up.
        const timeout = websocket.earlier(self.io, milliseconds(self.io, self.timeout_ms), end_at);
        const id = try self.makeContext(timeout);
        defer self.gpa.free(id);
        errdefer self.dispose(id);
        var page: Page = try .open(self.control, id, self.timeout_ms, timeout);
        page.owns_context = true;
        return page;
    }

    /// Makes a context for pages that share cookies and storage. The browser must
    /// not move while it is in use.
    pub fn newContext(self: *Browser) !Context {
        return .{ .browser = self, .id = try self.makeContext(milliseconds(self.io, self.timeout_ms)) };
    }

    /// The context that the browser starts with, which for a browser of a person has
    /// their cookies. The browser must not move while it is in use.
    pub fn defaultContext(self: *Browser) !Context {
        return .{ .browser = self, .id = &.{} };
    }

    fn makeContext(self: *Browser, timeout: Io.Timeout) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        // Such a context lives in memory. The databases of a new profile are written
        // through to the disk first, which held up the first request for seconds.
        // A browser with pipes ends with them. If it also has to dispose of a context then, the
        // Chrome of macOS never comes to an end.
        const outlives = self.control.transport == .websocket;
        const made = try self.control.callToMake(arena_state.allocator(), .context, "Target.createBrowserContext", .{ .disposeOnDetach = outlives }, timeout);
        const id = connection.string(connection.member(made, "browserContextId")) orelse return error.UnexpectedReply;
        errdefer self.dispose(id);
        return self.gpa.dupe(u8, id);
    }

    fn dispose(self: *Browser, context_id: []const u8) void {
        if (context_id.len == 0) return;
        _ = self.control.dispose(context_id, milliseconds(self.io, DISPOSE_MS));
    }
};

/// One Chromium for several tasks, over one pair of pipes. Each task has a `Browser` of its
/// own from `open`, with contexts, pages and all else as if nobody else used it, and only
/// the allocator has to be one for several threads.
pub const SharedBrowser = struct {
    /// The one that ends Chromium. For whoever has this `SharedBrowser`.
    browser: Browser,
    hub: *hubs.Hub,

    /// As `Browser.launch`, always with pipes.
    pub fn launch(gpa: Allocator, io: Io, environ_map: *const Environ.Map, options: Options) !SharedBrowser {
        var own = options;
        own.transport = .pipe;
        var browser: Browser = try .launch(gpa, io, environ_map, own);
        errdefer browser.deinit();
        const transport = &browser.control.transport;
        const port = try hubs.Hub.create(gpa, io, transport.pipe);
        transport.* = .{ .hub = port };
        return .{ .browser = browser, .hub = port.hub };
    }

    /// For one task, which may be another one than the caller. Its `deinit` leaves Chromium
    /// running, and removes the contexts that are left of it.
    pub fn open(self: *const SharedBrowser) !Browser {
        const port = try self.hub.connect();
        errdefer port.deinit();
        return .ofOthers(try .create(self.hub.gpa, self.hub.io, .{ .hub = port }), self.browser.timeout_ms);
    }

    /// Whether Chromium has gone, or does not take commands any more.
    pub fn isClosed(self: *const SharedBrowser) bool {
        return self.hub.isClosed();
    }

    /// As `Browser.deinit`. All that `open` gave must be over.
    pub fn deinit(self: *SharedBrowser) void {
        self.browser.deinit();
        self.hub.destroy();
        self.* = undefined;
    }
};

const fixed_args = [_][]const u8{
    "--headless",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-background-networking",
    "--disable-background-timer-throttling",
    "--disable-backgrounding-occluded-windows",
    "--disable-breakpad",
    "--disable-component-update",
    "--disable-default-apps",
    "--disable-extensions",
    "--disable-renderer-backgrounding",
    "--disable-sync",
    "--force-color-profile=srgb",
    "--password-store=basic",
    "--use-mock-keychain",
    "--mute-audio",
    "--autoplay-policy=no-user-gesture-required",
    // WebGL without a graphics card.
    "--use-angle=swiftshader",
    "--enable-unsafe-swiftshader",
    // But only for that. Without a card, the page itself is drawn much sooner without WebGL,
    // whose start also held the page up for as long as a second.
    "--disable-gpu-compositing",
};

/// Kills Chromium if it is still there, and ends the task that reads its stderr. On
/// Windows it must have been asked to leave, or killed, before.
fn stop(io: Io, process: *std.process.Child, stderr: *Stderr) void {
    if (!stderr.left.isSet()) {
        if (builtin.os.tag != .windows) kill(process);
        // The helpers leave when they notice that the browser has gone, or on
        // Windows when it has done what it was asked.
        stderr.left.waitTimeout(io, milliseconds(io, LEAVE_MS)) catch {};
    }
    stderr.task.cancel(io);
}

/// `Child.kill` only asks, and then waits as long as it takes.
fn kill(process: *const std.process.Child) void {
    const id = process.id orelse return;
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
    } else {
        _ = std.posix.system.kill(id, .KILL);
    }
}

fn end(io: Io, process: *std.process.Child) void {
    kill(process);
    process.kill(io);
}

/// Reads stderr to its end. All processes of Chromium share it, so the end says
/// that the last one has gone.
const Stderr = struct {
    file: Io.File,
    task: Io.Future(void) = undefined,
    /// Set for the address, and when there is not going to be one.
    told: Io.Event = .unset,
    left: Io.Event = .unset,
    /// Written before `told` is set, and not after.
    address: ?struct { u16, []const u8 } = null,
    len: std.atomic.Value(usize) = .init(0),
    buffer: [MAX_LOG_BYTES]u8 = undefined,

    fn text(self: *const Stderr) []const u8 {
        return self.buffer[0..self.len.load(.acquire)];
    }

    fn drain(self: *Stderr, io: Io) void {
        defer self.left.set(io);
        defer self.told.set(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = self.file.readerStreaming(io, &read_buffer);
        var rest: [1024]u8 = undefined;
        while (true) {
            const len = self.len.raw;
            const is_full = len == self.buffer.len;
            const count = reader.interface.readSliceShort(if (is_full) &rest else self.buffer[len..][0..1]) catch return;
            if (count == 0) return;
            if (is_full) continue;
            self.len.store(len + count, .release);
            if (self.address != null or self.buffer[len] != '\n') continue;
            self.address = parseAddress(self.buffer[0..len]) orelse continue;
            self.told.set(io);
        }
    }

    fn waitForAddress(self: *Stderr, io: Io, timeout: Io.Timeout) !struct { u16, []const u8 } {
        try self.told.waitTimeout(io, timeout);
        const port, const path = self.address orelse return error.BrowserExited;
        return .{ port, path };
    }
};

/// The port and the path in the last line of `text`, if that line has them.
fn parseAddress(text: []const u8) ?struct { u16, []const u8 } {
    const line = std.mem.trimEnd(u8, text[if (std.mem.findScalarLast(u8, text, '\n')) |at| at + 1 else 0..], "\r");
    _, const address = std.mem.cut(u8, line, "DevTools listening on ws://") orelse return null;
    const slash = std.mem.findScalar(u8, address, '/') orelse return null;
    _, const port = std.mem.cutScalarLast(u8, address[0..slash], ':') orelse return null;
    return .{ std.fmt.parseInt(u16, port, 10) catch return null, address[slash..] };
}

/// Only for the user. Windows has such permissions from the directory above.
const private_dir: Io.Dir.Permissions = if (Io.Dir.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;

fn makeProfile(gpa: Allocator, io: Io, parent: []const u8) ![]u8 {
    var token: [TOKEN_BYTES]u8 = undefined;
    io.random(&token);
    const path = try std.fmt.allocPrint(gpa, "{s}/{x}", .{ parent, &token });
    defer gpa.free(path);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, parent);
    // The parent may be for everybody, such as `/tmp`, and the profile has cookies. When
    // there is something of this name already, it is not ours.
    try cwd.createDir(io, path, private_dir);
    errdefer wipe(io, path);
    const real = try cwd.realPathFileAlloc(io, path, gpa);
    defer gpa.free(real);
    return gpa.dupe(u8, real);
}

fn lockProfile(io: Io, profile: []const u8) !Io.File {
    var dir = try Io.Dir.cwd().openDir(io, profile, .{});
    defer dir.close(io);
    // It has its name only once it is locked, so that nobody finds one that is not.
    const lock = try dir.createFile(io, LOCK_NAME ++ ".new", .{ .exclusive = true, .lock = .exclusive });
    errdefer lock.close(io);
    try dir.rename(LOCK_NAME ++ ".new", dir, LOCK_NAME, io);
    return lock;
}

/// Removes the profiles in `parent` that nobody uses any more, because the program that made
/// them was killed. Leaves everything there that is not a profile of loupe.
pub fn removeStaleProfiles(gpa: Allocator, io: Io, parent: []const u8) (Allocator.Error || Io.Cancelable)!void {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| return if (err == error.Canceled) error.Canceled else {};
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| return if (err == error.Canceled) error.Canceled else {}) |entry| {
        if (entry.kind != .directory or !isToken(entry.name)) continue;
        var own = dir.openDir(io, entry.name, .{ .follow_symlinks = false }) catch |err| if (err == error.Canceled) return error.Canceled else continue;
        defer own.close(io);
        const lock = own.openFile(io, LOCK_NAME, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| if (err == error.Canceled) return error.Canceled else continue;
        lock.close(io);
        const path = try std.fs.path.join(gpa, &.{ parent, entry.name });
        defer gpa.free(path);
        dropSocket(io, path);
        wipe(io, path);
        try io.checkCancel();
    }
}

fn isToken(name: []const u8) bool {
    if (name.len != 2 * TOKEN_BYTES) return false;
    return for (name) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) break false;
    } else true;
}

/// Some builds of Chromium keep the socket that finds a second start of the same
/// profile in a directory of its own elsewhere, and leave it there when killed.
fn dropSocket(io: Io, profile: []const u8) void {
    const name = "SingletonSocket";
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.mem.print(&path_buffer, "{s}/" ++ name, .{profile}) catch return;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = Io.Dir.cwd().readLink(io, link, &target_buffer) catch return;
    const target = target_buffer[0..len];
    if (!std.fs.path.isAbsolute(target) or !std.mem.eql(u8, std.fs.path.basename(target), name)) return;
    const parent = std.fs.path.dirname(target) orelse return;
    var dir = Io.Dir.cwd().openDir(io, parent, .{}) catch return;
    for ([_][]const u8{ name, "SingletonCookie" }) |own| dir.deleteFile(io, own) catch {};
    dir.close(io);
    // Stays if there is anything else in it.
    Io.Dir.cwd().deleteDir(io, parent) catch {};
}

fn wipe(io: Io, profile: []const u8) void {
    var tries: usize = 1;
    while (true) : (tries += 1) {
        Io.Dir.cwd().deleteTree(io, profile) catch |err| {
            // Some systems let go of a file only some time after its process ended.
            if (tries == WIPE_TRIES) return std.log.warn("the browser profile {s} stays behind: {t}", .{ profile, err });
            io.sleep(.fromMilliseconds(WIPE_PAUSE_MS), .awake) catch return;
            continue;
        };
        return;
    }
}

const path_names = switch (builtin.os.tag) {
    .windows => [_][]const u8{ "chrome.exe", "chromium.exe", "msedge.exe" },
    else => [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "chrome", "chrome-headless-shell", "microsoft-edge" },
};

/// A path below the directory that an environment variable names, or absolute.
const Place = struct { ?[]const u8, []const u8 };

const places = switch (builtin.os.tag) {
    .windows => [_]Place{
        .{ "ProgramFiles", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "ProgramFiles(x86)", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "LocalAppData", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "LocalAppData", "Chromium\\Application\\chrome.exe" },
        .{ "ProgramFiles(x86)", "Microsoft\\Edge\\Application\\msedge.exe" },
        .{ "ProgramFiles", "Microsoft\\Edge\\Application\\msedge.exe" },
    },
    .macos => [_]Place{
        .{ null, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" },
        .{ null, "/Applications/Chromium.app/Contents/MacOS/Chromium" },
        .{ "HOME", "Applications/Google Chrome.app/Contents/MacOS/Google Chrome" },
        .{ "HOME", "Applications/Chromium.app/Contents/MacOS/Chromium" },
        .{ null, "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" },
    },
    else => [_]Place{
        .{ null, "/opt/google/chrome/chrome" },
        .{ null, "/usr/bin/google-chrome" },
        .{ null, "/usr/bin/chromium" },
        .{ null, "/usr/bin/chromium-browser" },
        .{ null, "/usr/lib/chromium/chromium" },
        .{ null, "/snap/bin/chromium" },
    },
};

/// The Chromium that `CHROME` names, or else the first one in `PATH` or in the
/// usual places. The caller frees the path.
pub fn findExecutable(gpa: Allocator, io: Io, environ_map: *const Environ.Map) ![]u8 {
    if (environ_map.get(env_name)) |named| if (named.len > 0) return findNamed(gpa, io, environ_map, named);
    for (path_names) |name| if (try inPath(gpa, io, environ_map, name)) |found| return found;
    for (places) |place| {
        const base = if (place[0]) |name| environ_map.get(name) orelse continue else "";
        const path = if (base.len == 0) try gpa.dupe(u8, place[1]) else try std.fs.path.join(gpa, &.{ base, place[1] });
        if (isExecutable(io, path)) return path;
        gpa.free(path);
    }
    return error.BrowserNotFound;
}

/// Looks before anything is started, because on some systems a start that fails
/// leaves a dead process until this one ends.
fn findNamed(gpa: Allocator, io: Io, environ_map: *const Environ.Map, named: []const u8) ![]u8 {
    if (std.mem.findAny(u8, named, "/\\") != null) return if (isExecutable(io, named)) gpa.dupe(u8, named) else error.BrowserNotFound;
    return try inPath(gpa, io, environ_map, named) orelse error.BrowserNotFound;
}

fn inPath(gpa: Allocator, io: Io, environ_map: *const Environ.Map, name: []const u8) Allocator.Error!?[]u8 {
    var dirs = std.mem.tokenizeScalar(u8, environ_map.get("PATH") orelse return null, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(gpa, &.{ dir, name });
        if (isExecutable(io, path)) return path;
        gpa.free(path);
    }
    return null;
}

fn isExecutable(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

const testing = std.testing;

test "only a profile that nobody uses any more is stale" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(parent);
    var profiles: [2][]u8 = undefined;
    for (&profiles) |*profile| profile.* = try makeProfile(testing.allocator, io, parent);
    defer for (profiles) |profile| testing.allocator.free(profile);
    // These are not known to be stale: one is about to be locked, and the others are of somebody else.
    const others = [_][]const u8{ "0123456789abcdef", "0123456789abcdeg", "0123456789abcde", "notes" };
    for (others) |name| try tmp.dir.createDir(io, name, .default_dir);
    for (others[1..]) |name| {
        var dir = try tmp.dir.openDir(io, name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = LOCK_NAME, .data = "" });
    }

    const lock = try lockProfile(io, profiles[0]);
    {
        const stale = try lockProfile(io, profiles[1]);
        defer stale.close(io);
        try removeStaleProfiles(testing.allocator, io, parent);
        for (profiles) |profile| try Io.Dir.cwd().access(io, profile, .{});
    }
    try removeStaleProfiles(testing.allocator, io, parent);
    try Io.Dir.cwd().access(io, profiles[0], .{});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, profiles[1], .{}));
    lock.close(io);
    try removeStaleProfiles(testing.allocator, io, parent);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, profiles[0], .{}));
    for (others) |name| try tmp.dir.access(io, name, .{});
    try removeStaleProfiles(testing.allocator, io, "no/such/directory");
}

test "the address is found in the last line" {
    const port, const path = parseAddress("[1:2] some warning\nDevTools listening on ws://127.0.0.1:4321/devtools/browser/ab-c\r").?;
    try testing.expectEqual(4321, port);
    try testing.expectEqualStrings("/devtools/browser/ab-c", path);
    for ([_][]const u8{ "", "DevTools listening on ws://127.0.0.1", "DevTools listening on ws://127.0.0.1:x/a", "DevTools listening on ws://127.0.0.1:1/a\nlast" }) |text| {
        try testing.expectEqual(null, parseAddress(text));
    }
}

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    environ: Environ.Map,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator), .environ = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.environ.deinit();
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A program that is only a script.
    fn program(self: *Fixture, name: []const u8, script: []const u8) ![]u8 {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .executable_file } });
        return std.fs.path.join(testing.allocator, &.{ self.root, name });
    }
};

test "CHROME comes first, then PATH, and a wrong CHROME is an error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const chromium = try fixture.program("chromium", "");
    defer testing.allocator.free(chromium);
    const own = try fixture.program("my-browser", "");
    defer testing.allocator.free(own);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "google-chrome", .data = "not executable" });

    try fixture.environ.put("PATH", fixture.root);
    for ([_]struct { []const u8, []const u8 }{ .{ "", chromium }, .{ "my-browser", own }, .{ own, own } }) |case| {
        try fixture.environ.put(env_name, case[0]);
        const found = try findExecutable(testing.allocator, testing.io, &fixture.environ);
        defer testing.allocator.free(found);
        try testing.expectEqualStrings(case[1], found);
    }
    for ([_][]const u8{ "no-such-browser", "/no/such/browser", fixture.root }) |name| {
        try fixture.environ.put(env_name, name);
        try testing.expectError(error.BrowserNotFound, findExecutable(testing.allocator, testing.io, &fixture.environ));
        try testing.expectError(error.BrowserNotFound, Browser.launch(testing.allocator, testing.io, &fixture.environ, .{ .executable = name, .profile_parent = fixture.root }));
    }
}

test "nobody else can read a profile" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const parent = try std.fs.path.join(testing.allocator, &.{ fixture.root, "all", "profiles" });
    defer testing.allocator.free(parent);
    // The second one finds the parent there.
    for (0..2) |_| {
        const profile = try makeProfile(testing.allocator, testing.io, parent);
        defer testing.allocator.free(profile);
        const stat = try Io.Dir.cwd().statFile(testing.io, profile, .{});
        try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
    }
}

test "the socket directory of a killed browser is removed, unless it holds more" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const socket = try std.fs.path.join(testing.allocator, &.{ fixture.root, "elsewhere", "SingletonSocket" });
    defer testing.allocator.free(socket);
    const profile = try std.fs.path.join(testing.allocator, &.{ fixture.root, "profile" });
    defer testing.allocator.free(profile);
    try dir.createDirPath(testing.io, "profile");
    dropSocket(testing.io, profile);
    try dir.symLink(testing.io, socket, "profile/SingletonSocket", .{});
    for ([_]bool{ true, false }) |has_more| {
        try dir.createDirPath(testing.io, "elsewhere");
        for ([_][]const u8{ "elsewhere/SingletonSocket", "elsewhere/SingletonCookie" }) |path| try dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
        if (has_more) try dir.writeFile(testing.io, .{ .sub_path = "elsewhere/more", .data = "" });
        dropSocket(testing.io, profile);
        if (!has_more) break;
        try dir.access(testing.io, "elsewhere/more", .{});
        try testing.expectError(error.FileNotFound, dir.access(testing.io, "elsewhere/SingletonSocket", .{}));
        try dir.deleteFile(testing.io, "elsewhere/more");
    }
    try testing.expectError(error.FileNotFound, dir.access(testing.io, "elsewhere", .{}));
}

test "a browser that does not start says why and leaves nothing behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const parent = try std.fs.path.join(testing.allocator, &.{ fixture.root, "profiles" });
    defer testing.allocator.free(parent);
    for ([_]@FieldType(Options, "transport"){ .websocket, .pipe }) |transport| for ([_]struct { []const u8, u32, anyerror, []const u8 }{
        .{ "#!/bin/sh\necho no usable sandbox >&2\nexit 1\n", 10_000, error.BrowserExited, "no usable sandbox" },
        .{ "#!/bin/sh\necho thinking >&2\nexec sleep 60\n", 3_000, error.Timeout, "thinking" },
    }) |case| {
        const path = try fixture.program("broken", case[0]);
        defer testing.allocator.free(path);
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const result = Browser.launch(testing.allocator, testing.io, &fixture.environ, .{ .executable = path, .transport = transport, .timeout_ms = case[1], .profile_parent = parent, .log = &log.writer });
        try testing.expectError(case[2], result);
        try testing.expect(std.mem.find(u8, log.written(), case[3]) != null);
        var profiles = try Io.Dir.cwd().openDir(testing.io, parent, .{ .iterate = true });
        defer profiles.close(testing.io);
        var entries = profiles.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
    };
}

/// Starts a browser that is canceled before it begins, or while it waits.
fn launchLate(environ_map: *const Environ.Map, options: Options, is_early: bool) anyerror!void {
    const io = testing.io;
    if (is_early) {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try io.sleep(.fromMilliseconds(300), .awake);
    }
    var browser: Browser = try .launch(testing.allocator, io, environ_map, options);
    browser.deinit();
}

test "a start that is canceled ends soon and leaves nothing behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const parent = try std.fs.path.join(testing.allocator, &.{ fixture.root, "profiles" });
    defer testing.allocator.free(parent);
    const path = try fixture.program("hung", "#!/bin/sh\nexec sleep 60\n");
    defer testing.allocator.free(path);
    for ([_]@FieldType(Options, "transport"){ .websocket, .pipe }) |transport| for ([_]bool{ true, false }) |is_early| {
        const start: Io.Clock.Timestamp = .now(testing.io, .awake);
        var task = try testing.io.concurrent(launchLate, .{ &fixture.environ, Options{ .executable = path, .transport = transport, .profile_parent = parent }, is_early });
        if (!is_early) testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
        try testing.expectError(error.Canceled, task.cancel(testing.io));
        try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 5_000);
        var profiles = try Io.Dir.cwd().openDir(testing.io, parent, .{ .iterate = true });
        defer profiles.close(testing.io);
        var entries = profiles.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
    };
}

/// A browser that is only the other end of two pipes.
const FakeBrowser = struct {
    loop: pipe.Loop,
    browser: Browser,

    fn init() !FakeBrowser {
        const loop: pipe.Loop = try .init();
        return .{ .loop = loop, .browser = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .process = undefined,
            .profile = &.{},
            .stderr = null,
            .control = try .create(testing.allocator, testing.io, .{ .pipe = loop.client }),
            .timeout_ms = 10_000,
        } };
    }

    /// Answers one command after the other, each of which must have the method that
    /// comes first in its line.
    fn answer(self: *FakeBrowser, lines: []const [2][]const u8) anyerror!void {
        for (lines, 1..) |line, id| {
            const command = try self.loop.hear();
            errdefer std.debug.print("{s} is not {s}\n", .{ command, line[0] });
            try testing.expect(std.mem.find(u8, command, line[0]) != null);
            var buffer: [256]u8 = undefined;
            try self.loop.write(try std.mem.print(&buffer, "{{\"id\":{d},{s}}}\x00", .{ id, line[1] }));
        }
    }
};

/// Gives a context after a while, and never a page in it.
fn answerSlowly(fake: *FakeBrowser, pause_ms: i64) anyerror!void {
    try testing.expect(std.mem.find(u8, try fake.loop.hear(), "\"Target.createBrowserContext\",\"params\":{\"disposeOnDetach\":false}") != null);
    try testing.io.sleep(.fromMilliseconds(pause_ms), .awake);
    try fake.loop.write("{\"id\":1,\"result\":{\"browserContextId\":\"C\"}}\x00");
    try testing.expect(std.mem.find(u8, try fake.loop.hear(), "Target.createTarget") != null);
    try testing.expect(std.mem.find(u8, try fake.loop.hear(), "Target.disposeBrowserContext") != null);
    try fake.loop.write("{\"id\":3,\"result\":{}}\x00");
}

test "the context and the page have one limit together" {
    for ([_]bool{ true, false }) |is_of_command| {
        var fake: FakeBrowser = try .init();
        defer fake.browser.deinit();
        // First, so that nobody waits for the page that never comes.
        defer fake.loop.peer.deinit();
        if (is_of_command) fake.browser.timeout_ms = 1_500;
        var task = try testing.io.concurrent(answerSlowly, .{ &fake, 1_000 });
        defer _ = task.cancel(testing.io) catch {};
        const start: Io.Clock.Timestamp = .now(testing.io, .awake);
        try testing.expectError(error.Timeout, if (is_of_command) fake.browser.openPage() else fake.browser.openPageUntil(milliseconds(testing.io, 1_500)));
        const took = start.untilNow(testing.io).raw.toMilliseconds();
        errdefer std.debug.print("{d} ms\n", .{took});
        try testing.expect(took >= 1_490 and took < 2_300);
        try task.await(testing.io);
    }
}

test "a context that the browser refuses to remove is asked for again" {
    const dispose = "\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C\"}";
    const refused = "\"error\":{\"message\":\"not now\"}";
    for ([_]struct { []const [2][]const u8, bool }{
        .{ &.{ .{ dispose, refused }, .{ dispose, "\"result\":{}" } }, true },
        .{ &.{ .{ dispose, refused }, .{ dispose, "\"error\":{\"message\":\"Failed to find context with id C\"}" } }, true },
        .{ &.{ .{ dispose, refused }, .{ dispose, refused }, .{ dispose, refused } }, false },
    }) |case| {
        var fake: FakeBrowser = try .init();
        defer fake.loop.peer.deinit();
        defer fake.browser.deinit();
        var task = try testing.io.concurrent(FakeBrowser.answer, .{ &fake, case[0] });
        defer _ = task.cancel(testing.io) catch {};
        try testing.expectEqual(case[1], fake.browser.control.dispose("C", milliseconds(testing.io, 10_000)));
        try task.await(testing.io);
    }
}

test "a page that cannot be opened leaves neither a tab nor a context" {
    const context: [2][]const u8 = .{ "Target.createBrowserContext", "\"result\":{\"browserContextId\":\"C\"}" };
    const target: [2][]const u8 = .{ "Target.createTarget", "\"result\":{\"targetId\":\"T\"}" };
    const session: [2][]const u8 = .{ "Target.attachToTarget", "\"result\":{\"sessionId\":\"S\"}" };
    const close: [2][]const u8 = .{ "\"Target.closeTarget\",\"params\":{\"targetId\":\"T\"}", "\"result\":{}" };
    const dispose: [2][]const u8 = .{ "\"Target.disposeBrowserContext\",\"params\":{\"browserContextId\":\"C\"}", "\"result\":{}" };
    const refused = "\"error\":{\"message\":\"not now\"}";
    const enabled = "\"sessionId\":\"S\",\"result\":{}";
    for ([_][]const [2][]const u8{
        &.{ context, .{ "Target.createTarget", refused }, dispose },
        &.{ context, target, .{ "Target.attachToTarget", refused }, close, dispose },
        &.{ context, target, session, .{ "Page.enable", enabled }, .{ "Runtime.enable", "\"sessionId\":\"S\"," ++ refused }, .{ "Log.enable", enabled }, .{ "Inspector.enable", enabled }, .{ "Page.setLifecycleEventsEnabled", enabled }, .{ "Page.getFrameTree", enabled }, close, dispose },
    }) |lines| {
        var fake: FakeBrowser = try .init();
        defer fake.loop.peer.deinit();
        defer fake.browser.deinit();
        var task = try testing.io.concurrent(FakeBrowser.answer, .{ &fake, lines });
        defer _ = task.cancel(testing.io) catch {};
        try testing.expectError(error.BrowserRefused, fake.browser.openPage());
        try testing.expectEqualStrings("not now", fake.browser.problem());
        try task.await(testing.io);
    }
}
