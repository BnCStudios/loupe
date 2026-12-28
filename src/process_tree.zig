//! Memory and CPU time of a process with all that it started.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// What `/proc` counts CPU time in. It is 100 on every Linux that Chromium has.
const TICKS_PER_SECOND: u64 = 100;
/// Most processes of one tree.
const MAX_PROCESSES: usize = 4096;

/// Null is what this system does not tell, or not for all processes of the tree.
pub const Usage = struct {
    processes: usize,
    /// Includes processes that have ended, as soon as their parent has noticed.
    cpu_ns: ?u64 = null,
    /// Counts a page of memory once for each process that has it, so it is more than
    /// the tree really takes. On Linux this is a little less exact for processes that do
    /// not let others see how their memory is shared, such as those in a sandbox.
    rss_bytes: ?u64 = null,
    /// Splits shared pages among the processes that have them. Linux only.
    pss_bytes: ?u64 = null,
};

/// Null when the process is gone, or on a system where nobody can be asked.
pub fn measure(gpa: Allocator, io: Io, root: i32) !?Usage {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    return switch (builtin.os.tag) {
        .linux => measureLinux(arena_state.allocator(), io, root),
        .macos => measureMacos(arena_state.allocator(), root),
        else => null,
    };
}

const Process = struct {
    id: i32,
    parent: i32,
    /// With that of its children that have ended.
    ticks: u64,
    /// Its parent has not noticed yet. It has used time, but has no memory any more.
    is_ended: bool = false,
    /// Pages of memory that it has.
    resident_pages: ?u64 = null,
};

fn measureLinux(arena: Allocator, io: Io, root: i32) !?Usage {
    var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var all: std.ArrayList(Process) = .empty;
    var entries = dir.iterate();
    var buffer: [4096]u8 = undefined;
    while (entries.next(io) catch return null) |entry| {
        const id = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        // A process may end at any time, and then it is not part of the tree.
        const text = readProc(io, dir, id, "stat", &buffer) orelse continue;
        try all.append(arena, parseStat(text) orelse continue);
    }
    const tree = try treeOf(arena, all.items, root);
    if (tree.len == 0 or tree[0].is_ended) return null;
    var usage: Usage = .{ .processes = 0, .cpu_ns = 0, .rss_bytes = 0, .pss_bytes = 0 };
    for (tree) |process| {
        usage.cpu_ns.? += process.ticks * (std.time.ns_per_s / TICKS_PER_SECOND);
        if (process.is_ended) continue;
        if (readProc(io, dir, process.id, "smaps_rollup", &buffer)) |text| {
            addMemory(&usage, text, process);
            continue;
        }
        // It may have ended since it was listed.
        const stat = readProc(io, dir, process.id, "stat", &buffer) orelse continue;
        const now = parseStat(stat) orelse process;
        if (!now.is_ended) addMemory(&usage, "", now);
    }
    return usage;
}

/// Adds a process that has not ended. `text` is its `smaps_rollup`, as far as it can be
/// read. A sum in which something is missing is not known, and is not a smaller one.
fn addMemory(usage: *Usage, text: []const u8, process: Process) void {
    usage.processes += 1;
    const pages: ?u64 = if (process.resident_pages) |count| count * std.heap.pageSize() else null;
    usage.rss_bytes = sumOf(usage.rss_bytes, parseKilobytes(text, "Rss") orelse pages);
    usage.pss_bytes = sumOf(usage.pss_bytes, parseKilobytes(text, "Pss"));
}

fn sumOf(a: ?u64, b: ?u64) ?u64 {
    return (a orelse return null) + (b orelse return null);
}

fn readProc(io: Io, dir: Io.Dir, id: i32, name: []const u8, buffer: *[4096]u8) ?[]const u8 {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{d}/{s}", .{ id, name }) catch return null;
    const text = dir.readFile(io, path, buffer) catch return null;
    return if (text.len > 0) text else null;
}

/// A line of `/proc/*/stat`. The name of the program comes second, in parentheses,
/// and may have anything in it.
fn parseStat(text: []const u8) ?Process {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    if (close < open) return null;
    var fields = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var ticks: u64 = 0;
    var parent: i32 = 0;
    var is_ended = false;
    // The state is the third field.
    var number: usize = 3;
    while (number <= 17) : (number += 1) {
        const field = fields.next() orelse return null;
        switch (number) {
            3 => is_ended = field[0] == 'Z' or field[0] == 'X',
            4 => parent = std.fmt.parseInt(i32, field, 10) catch return null,
            // Its own time as a user and in the system, and that of its children.
            14, 15, 16, 17 => ticks += std.fmt.parseInt(u64, field, 10) catch return null,
            else => {},
        }
    }
    // The next field is the 18th, and the pages are the 24th.
    for (18..24) |_| _ = fields.next();
    const pages: ?u64 = if (fields.next()) |field| std.fmt.parseInt(u64, field, 10) catch null else null;
    return .{
        .id = std.fmt.parseInt(i32, std.mem.trim(u8, text[0..open], " "), 10) catch return null,
        .parent = parent,
        .ticks = ticks,
        .is_ended = is_ended,
        .resident_pages = pages,
    };
}

/// The bytes in a line such as `Pss:   12 kB` of `/proc/*/smaps_rollup`.
fn parseKilobytes(text: []const u8, name: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const own, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (!std.mem.eql(u8, own, name)) continue;
        const number = std.mem.trim(u8, std.mem.cutSuffix(u8, value, "kB") orelse return null, " \t");
        return 1024 * (std.fmt.parseInt(u64, number, 10) catch return null);
    }
    return null;
}

/// `root` and everything below it, or nothing when it is not there.
fn treeOf(arena: Allocator, all: []const Process, root: i32) Allocator.Error![]const Process {
    var tree: std.ArrayList(Process) = .empty;
    for (all) |process| if (process.id == root) try tree.append(arena, process);
    var index: usize = 0;
    while (index < tree.items.len and tree.items.len < MAX_PROCESSES) : (index += 1) {
        const parent = tree.items[index].id;
        for (all) |process| if (process.parent == parent and process.id != root) try tree.append(arena, process);
    }
    return tree.items;
}

const mac = struct {
    /// `struct rusage_info_v1` of `sys/resource.h`.
    const RusageInfo = extern struct {
        uuid: [16]u8,
        user_time: u64,
        system_time: u64,
        idle_wakeups: u64,
        interrupt_wakeups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        footprint: u64,
        started_at: u64,
        ended_at: u64,
        child_user_time: u64,
        child_system_time: u64,
        child_idle_wakeups: u64,
        child_interrupt_wakeups: u64,
        child_pageins: u64,
        child_elapsed: u64,
    };
    const RUSAGE_INFO_V1 = 1;
    extern "c" fn proc_listchildpids(parent: std.c.pid_t, buffer: [*]std.c.pid_t, size: c_int) c_int;
    extern "c" fn proc_pid_rusage(id: c_int, flavor: c_int, info: *RusageInfo) c_int;
};

fn measureMacos(arena: Allocator, root: i32) !?Usage {
    var timebase: std.c.mach_timebase_info_data = undefined;
    if (std.c.mach_timebase_info(&timebase) != 0) return null;
    var ids: std.ArrayList(i32) = .empty;
    try ids.append(arena, root);
    var usage: Usage = .{ .processes = 0, .cpu_ns = 0, .rss_bytes = 0 };
    var index: usize = 0;
    while (index < ids.items.len and ids.items.len < MAX_PROCESSES) : (index += 1) {
        const id = ids.items[index];
        var info: mac.RusageInfo = undefined;
        if (mac.proc_pid_rusage(id, mac.RUSAGE_INFO_V1, &info) != 0) {
            if (id == root) return null;
            continue;
        }
        usage.processes += 1;
        const time: u128 = @as(u128, info.user_time) + info.system_time + info.child_user_time + info.child_system_time;
        usage.cpu_ns.? += @intCast(time * timebase.numer / timebase.denom);
        usage.rss_bytes.? += info.resident_size;
        var children: [1024]std.c.pid_t = undefined;
        const count = mac.proc_listchildpids(id, &children, @sizeOf(@TypeOf(children)));
        if (count > 0) try ids.appendSlice(arena, children[0..@min(@as(usize, @intCast(count)), children.len)]);
    }
    return usage;
}

const testing = std.testing;

test "a line of stat has the parent and all four times" {
    const line = "1234 (chrome (x) y) S 77 1234 1234 0 -1 4194560 100 200 3 4 11 22 33 44 20 0 5 0 100 1000 50 18446744073709551615 1 1\n";
    try testing.expectEqualDeep(Process{ .id = 1234, .parent = 77, .ticks = 110, .resident_pages = 50 }, parseStat(line).?);
    try testing.expect(parseStat("5 (chrome) Z 77 1 1 0 -1 1 1 1 1 1 1 1 1 1 20").?.is_ended);
    for ([_][]const u8{ "", "12", "12 (a", ")12(", "12 (a) S 1 2 3", "x (a) S 77 1 1 0 -1 1 1 1 1 1 1 1 1 1", "1 (a) S 77 1 1 0 -1 1 1 1 1 1 1 -1 1 1" }) |wrong| try testing.expectEqual(null, parseStat(wrong));
}

test "sizes are found by their whole name" {
    const text = "5581e000-7ffd [rollup]\nRss:                1500 kB\nPss:                 700 kB\nPss_Dirty:            12 kB\nSwap: 9\n";
    try testing.expectEqual(1500 * 1024, parseKilobytes(text, "Rss").?);
    try testing.expectEqual(700 * 1024, parseKilobytes(text, "Pss").?);
    for ([_][]const u8{ "Swap", "SwapPss", "ss" }) |name| try testing.expectEqual(null, parseKilobytes(text, name));
}

test "memory that is not known does not count as none" {
    const process: Process = .{ .id = 1, .parent = 0, .ticks = 0, .resident_pages = 3 };
    const page = std.heap.pageSize();
    const full = "Rss: 8 kB\nPss: 4 kB\n";
    for ([_]struct { []const u8, ?u64, ?u64 }{
        .{ full, 16 * 1024, 8 * 1024 },
        // One that keeps its memory to itself still says how many pages it has.
        .{ "", 8 * 1024 + 3 * page, null },
        .{ "Rss: 1 kB\n", 9 * 1024, null },
        .{ "Pss: 1 kB\n", 8 * 1024 + 3 * page, 5 * 1024 },
        .{ "Rss: many kB\nPss: 1\n", 8 * 1024 + 3 * page, null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var usage: Usage = .{ .processes = 0, .rss_bytes = 0, .pss_bytes = 0 };
        addMemory(&usage, full, process);
        addMemory(&usage, case[0], process);
        try testing.expectEqualDeep(Usage{ .processes = 2, .rss_bytes = case[1], .pss_bytes = case[2] }, usage);
    }
    var usage: Usage = .{ .processes = 0, .rss_bytes = 0, .pss_bytes = 0 };
    addMemory(&usage, "Swap: 1 kB\n", .{ .id = 1, .parent = 0, .ticks = 0 });
    addMemory(&usage, full, process);
    try testing.expectEqualDeep(Usage{ .processes = 2 }, usage);
}

test "the tree has the root and what is below it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = [_]Process{
        .{ .id = 1, .parent = 0, .ticks = 1 },
        .{ .id = 30, .parent = 20, .ticks = 1 },
        .{ .id = 10, .parent = 1, .ticks = 1 },
        .{ .id = 20, .parent = 10, .ticks = 1 },
        .{ .id = 11, .parent = 1, .ticks = 1 },
        .{ .id = 21, .parent = 10, .ticks = 1 },
    };
    const tree = try treeOf(arena, &all, 10);
    try testing.expectEqual(4, tree.len);
    for (tree, [_]i32{ 10, 20, 21, 30 }) |process, id| try testing.expectEqual(id, process.id);
    try testing.expectEqual(0, (try treeOf(arena, &all, 99)).len);
}

test "this process uses memory, where the system tells" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const id: i32 = if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
    const usage = (try measure(testing.allocator, testing.io, id)).?;
    try testing.expect(usage.processes >= 1);
    try testing.expect(usage.rss_bytes.? > 100 * 1024);
    if (usage.pss_bytes) |pss| try testing.expect(pss <= usage.rss_bytes.?);
    try testing.expectEqual(null, try measure(testing.allocator, testing.io, std.math.maxInt(i32)));
}

test "a process that has ended but was not waited for does not hide the memory of the others" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const id = std.os.linux.getpid();
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer _ = child.wait(io) catch {};
    var dir = try Io.Dir.cwd().openDir(io, "/proc", .{});
    defer dir.close(io);
    var buffer: [4096]u8 = undefined;
    for (0..1000) |_| {
        if (parseStat(readProc(io, dir, child.id.?, "stat", &buffer).?).?.is_ended) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.ChildGoesOn;
    const usage = (try measure(testing.allocator, io, id)).?;
    try testing.expect(usage.rss_bytes.? > 100 * 1024);
    try testing.expect(usage.pss_bytes != null);
    try testing.expectEqual(null, try measure(testing.allocator, io, child.id.?));
}
