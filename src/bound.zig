//! Starts a program that does not outlive this one, however this one ends.
//!
//! A program that is killed cleans nothing up. Windows has jobs for that: this one alone has a
//! handle of the job, and when that is closed, by whatever, all processes in the job end. Linux
//! can send a signal to a process when the thread that started it has gone. Other systems have
//! neither, and there only a browser with pipes ends by itself, because it reads their end.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Child = std.process.Child;
const SpawnOptions = std.process.SpawnOptions;
const linux = std.os.linux;
const windows = std.os.windows;

/// What holds the processes of a program together. Only Windows has anything in it.
pub const Job = if (builtin.os.tag == .windows) struct {
    /// Null if the system did not give one, and then the program is as any other.
    handle: ?windows.HANDLE = null,

    const EXTENDED_LIMITS = 9;
    const KILL_ON_CLOSE: u32 = 0x2000;

    const Limits = extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32 = KILL_ON_CLOSE,
        least_working_set: usize = 0,
        most_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
        /// Six counters and four sizes, none of which is asked for.
        counters: [6]u64 = @splat(0),
        sizes: [4]usize = @splat(0),
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, limits: *const Limits, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) c_int;

    /// Takes in a process that has not begun yet, with all that it is going to start.
    fn of(process: windows.HANDLE) Job {
        const handle = CreateJobObjectW(null, null) orelse return .{};
        if (SetInformationJobObject(handle, EXTENDED_LIMITS, &.{}, @sizeOf(Limits)) != 0 and AssignProcessToJobObject(handle, process) != 0) return .{ .handle = handle };
        _ = CloseHandle(handle);
        return .{};
    }

    /// Ends what is still in it.
    pub fn close(self: *Job) void {
        if (self.handle) |handle| _ = CloseHandle(handle);
        self.handle = null;
    }
} else struct {
    pub fn close(_: *Job) void {}
};

pub const Started = struct { child: Child, job: Job };

/// As `std.process.spawn`, for a program that is given by its path. On Windows it always ends
/// with this one. On Linux it does with `is_tied`, as soon as the thread that calls this ends:
/// that is for programs whose threads last as long as they do, as those of `Io.Threaded` do.
pub fn spawn(gpa: Allocator, io: Io, options: SpawnOptions, is_tied: bool) !Started {
    if (builtin.os.tag == .windows) {
        var own = options;
        // Else it could start something before it is in the job.
        own.start_suspended = true;
        var child = try std.process.spawn(io, own);
        errdefer child.kill(io);
        var job: Job = .of(child.id.?);
        errdefer job.close();
        if (windows.ntdll.NtResumeThread(child.thread_handle, null) != .SUCCESS) return error.Unexpected;
        return .{ .child = child, .job = job };
    }
    return .{ .child = if (builtin.os.tag == .linux and is_tied) try spawnTied(gpa, io, options) else try std.process.spawn(io, options), .job = .{} };
}

/// `std.process.spawn` runs nothing of ours between the start of the process and that of the
/// program, which is the only time to ask for the signal.
fn spawnTied(gpa: Allocator, io: Io, options: SpawnOptions) !Child {
    // All memory is taken before, because others may have it locked at that moment.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (argv, options.argv) |*to, arg| to.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const environ = try options.environ_map.?.createPosixBlock(arena, .{ .zig_progress_fd = -1 });

    const nothing = try Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .read_write });
    defer nothing.close(io);
    // Of each pair, the first is for this program.
    var pipes: [3]?[2]i32 = @splat(null);
    errdefer for (pipes) |own| if (own) |pair| shut(pair[0]);
    defer for (pipes) |own| if (own) |pair| shut(pair[1]);
    for (&pipes, [_]SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr }, 0..) |*own, kind, number| switch (kind) {
        .ignore => {},
        .pipe => {
            const pair = try makePipe();
            own.* = if (number == 0) .{ pair[1], pair[0] } else pair;
        },
        else => unreachable,
    };
    // Says why the program did not start, and is closed when it does.
    const report = try makePipe();
    defer shut(report[0]);

    const parent = linux.getpid();
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        shut(report[1]);
        return error.SystemResources;
    }
    if (forked == 0) {
        const err = become(argv, environ.slice.ptr, .{ if (pipes[0]) |own| own[1] else nothing.handle, if (pipes[1]) |own| own[1] else nothing.handle, if (pipes[2]) |own| own[1] else nothing.handle }, parent);
        const byte = [1]u8{@truncate(@backingInt(err))};
        _ = linux.write(report[1], &byte, 1);
        linux.exit_group(127);
    }
    const id: std.posix.pid_t = @intCast(forked);
    shut(report[1]);
    var byte: [1]u8 = undefined;
    const count = while (true) {
        const result = linux.read(report[0], &byte, 1);
        if (linux.errno(result) != .INTR) break result;
    };
    if (count == 1) {
        var status: i32 = undefined;
        while (linux.errno(linux.wait4(id, &status, 0, null)) == .INTR) {}
        return switch (@as(linux.E, @fromBackingInt(@as(u16, byte[0])))) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOEXEC => error.InvalidExe,
            .AGAIN, .NOMEM, .MFILE, .NFILE, .@"2BIG" => error.SystemResources,
            else => error.Unexpected,
        };
    }
    return .{
        .id = id,
        .thread_handle = {},
        .stdin = fileOf(pipes[0]),
        .stdout = fileOf(pipes[1]),
        .stderr = fileOf(pipes[2]),
        .request_resource_usage_statistics = false,
    };
}

fn fileOf(pair: ?[2]i32) ?Io.File {
    return .{ .handle = (pair orelse return null)[0], .flags = .{ .nonblocking = false } };
}

fn makePipe() error{SystemResources}![2]i32 {
    var pair: [2]i32 = undefined;
    // Not for programs that others start at the same time.
    return if (linux.errno(linux.pipe2(&pair, .{ .CLOEXEC = true })) == .SUCCESS) pair else error.SystemResources;
}

fn shut(file: i32) void {
    _ = linux.close(file);
}

/// In the new process, where only system calls are allowed. Returns if it cannot be the program.
fn become(argv: [:null]const ?[*:0]const u8, environ: [*:null]const ?[*:0]const u8, files: [3]i32, parent: linux.pid_t) linux.E {
    const asked = linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
    if (asked != .SUCCESS) return asked;
    // It may have gone just before that.
    if (linux.getppid() != parent) linux.exit_group(127);
    for (files, 0..) |file, number| {
        const own: i32 = @intCast(number);
        const err = linux.errno(if (file == own) linux.fcntl(file, linux.F.SETFD, 0) else linux.dup2(file, own));
        if (err != .SUCCESS) return err;
    }
    return linux.errno(linux.execve(argv[0].?, argv.ptr, environ));
}

const testing = std.testing;

test "a program starts, gets its input and environment, and is waited for" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("WORD", "there");
    for ([_]bool{ true, false }) |is_tied| {
        var started = try spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "read a; echo $a $WORD $1; echo no >&2; exit 3", "sh", "friend" }, .environ_map = &environ, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe }, is_tied);
        defer started.job.close();
        const child = &started.child;
        defer child.kill(testing.io);
        try child.stdin.?.writeStreamingAll(testing.io, "hello\n");
        var buffer: [64]u8 = undefined;
        for ([_]Io.File{ child.stdout.?, child.stderr.? }, [_][]const u8{ "hello there friend\n", "no\n" }) |file, expected| {
            var reader = file.readerStreaming(testing.io, &buffer);
            const text = try reader.interface.allocRemaining(testing.allocator, .limited(1024));
            defer testing.allocator.free(text);
            try testing.expectEqualStrings(expected, text);
        }
        try testing.expectEqual(Child.Term{ .exited = 3 }, try child.wait(testing.io));
    }
}

test "a program that is not there is an error, and no process is left" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectError(error.FileNotFound, spawn(testing.allocator, testing.io, .{ .argv = &.{"/no/such/program"}, .environ_map = &environ, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe }, true));
    try testing.expectError(error.AccessDenied, spawn(testing.allocator, testing.io, .{ .argv = &.{"/dev/null"}, .environ_map = &environ, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe }, true));
}

/// Starts a program from a thread that ends right after it.
fn startAndLeave(out: *anyerror!Started, environ: *const std.process.Environ.Map) void {
    out.* = spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 60" }, .environ_map = environ, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe }, true);
}

test "a tied program is killed with the thread that started it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    var result: anyerror!Started = error.Unexpected;
    const thread = try std.Thread.spawn(.{}, startAndLeave, .{ &result, &environ });
    thread.join();
    var started = try result;
    try testing.expectEqual(Child.Term{ .signal = .KILL }, try started.child.wait(testing.io));
}
