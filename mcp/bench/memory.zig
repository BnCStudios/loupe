//! Most memory that a program and all that it started had at any one time.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const SAMPLE_MS: i64 = 50;

/// Null is what the system does not tell, or not for all processes.
pub const Usage = struct {
    processes: usize = 0,
    /// Counts memory that processes share once for each of them.
    rss: ?u64 = null,
    /// Splits it among them. Linux only.
    pss: ?u64 = null,
};

/// The highest of each, which need not have been at the same time.
fn highest(a: Usage, b: Usage) Usage {
    if (a.processes == 0) return b;
    if (b.processes == 0) return a;
    return .{ .processes = @max(a.processes, b.processes), .rss = highestOf(a.rss, b.rss), .pss = highestOf(a.pss, b.pss) };
}

/// One sample that is not known could have been the highest.
fn highestOf(a: ?u64, b: ?u64) ?u64 {
    return @max(a orelse return null, b orelse return null);
}

/// Looks at the processes again and again, in a task of its own.
pub const Sampler = struct {
    gpa: Allocator,
    io: Io,
    /// Started in a process group of its own.
    root: i32,
    task: Io.Future(anyerror!Usage) = undefined,
    is_over: Io.Event = .unset,
    /// When each process of the tree began. One that was in it stays in it, also when its
    /// parent ends and it gets another one.
    known: std.array_hash_map.Auto(i32, u64) = .empty,

    /// Must not move from now on.
    pub fn start(self: *Sampler) !void {
        self.task = try self.io.concurrent(run, .{self});
    }

    /// Takes a last sample. Can be called again.
    pub fn stop(self: *Sampler) !Usage {
        self.is_over.set(self.io);
        return self.task.await(self.io);
    }

    fn run(self: *Sampler) anyerror!Usage {
        defer self.known.deinit(self.gpa);
        var peak: Usage = .{};
        while (true) {
            const is_last = self.is_over.isSet();
            peak = highest(peak, try self.measure());
            if (is_last) return peak;
            self.is_over.waitTimeout(self.io, loupe.websocket.milliseconds(self.io, SAMPLE_MS)) catch |err| if (err != error.Timeout) return err;
        }
    }

    fn measure(self: *Sampler) !Usage {
        if (builtin.os.tag == .linux) return self.measureLinux();
        const own = try loupe.process_tree.measure(self.gpa, self.io, self.root) orelse return .{};
        return .{ .processes = own.processes, .rss = own.rss_bytes, .pss = own.pss_bytes };
    }

    fn measureLinux(self: *Sampler) !Usage {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var dir = try Io.Dir.cwd().openDir(self.io, "/proc", .{ .iterate = true });
        defer dir.close(self.io);
        var all: std.ArrayList(Process) = .empty;
        var entries = dir.iterate();
        var buffer: [4096]u8 = undefined;
        while (try entries.next(self.io)) |entry| {
            _ = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            // It may end at any time.
            const text = self.read(dir, entry.name, "stat", &buffer) orelse continue;
            try all.append(arena_state.allocator(), Process.parse(text) orelse continue);
        }
        try self.learn(all.items);
        var usage: Usage = .{ .rss = 0, .pss = 0 };
        for (all.items) |process| {
            if (process.is_ended or !self.isKnown(process)) continue;
            var name_buffer: [16]u8 = undefined;
            const name = try std.mem.print(&name_buffer, "{d}", .{process.id});
            const text = self.read(dir, name, "smaps_rollup", &buffer) orelse {
                // Either it is about to end and has given its memory back, or it does not
                // let others see it.
                const now = Process.parse(self.read(dir, name, "stat", &buffer) orelse continue) orelse continue;
                if (now.is_ended or now.resident_pages == 0) continue;
                usage.processes += 1;
                usage.pss = null;
                usage.rss.? += now.resident_pages * std.heap.pageSize();
                continue;
            };
            usage.processes += 1;
            usage.rss.? += parseKilobytes(text, "Rss") orelse return error.UnexpectedMemoryReport;
            const pss = parseKilobytes(text, "Pss") orelse return error.UnexpectedMemoryReport;
            if (usage.pss) |*sum| sum.* += pss;
        }
        return usage;
    }

    fn isKnown(self: *const Sampler, process: Process) bool {
        return if (self.known.get(process.id)) |began| began == process.began else false;
    }

    /// Adds those of the group, and all that were started by one that is known.
    fn learn(self: *Sampler, all: []const Process) !void {
        while (true) {
            const before = self.known.count();
            for (all) |process| {
                if (self.isKnown(process)) continue;
                const has_known_parent = for (all) |other| {
                    if (other.id == process.parent) break self.isKnown(other);
                } else false;
                if (process.group == self.root or has_known_parent) {
                    // The number may be that of one that has ended.
                    _ = self.known.swapRemove(process.id);
                    try self.known.put(self.gpa, process.id, process.began);
                }
            }
            if (self.known.count() == before) return;
        }
    }

    fn read(self: *Sampler, dir: Io.Dir, process: []const u8, name: []const u8, buffer: *[4096]u8) ?[]const u8 {
        var path_buffer: [64]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/{s}", .{ process, name }) catch return null;
        const text = dir.readFile(self.io, path, buffer) catch return null;
        return if (text.len > 0) text else null;
    }
};

const Process = struct {
    id: i32,
    parent: i32,
    group: i32,
    /// In ticks since the system started.
    began: u64,
    resident_pages: u64,
    /// It has no memory any more, and only waits to be noticed.
    is_ended: bool,

    /// A line of `/proc/*/stat`. The second field is the name of the program in
    /// parentheses, and may have anything in it.
    fn parse(text: []const u8) ?Process {
        const open = std.mem.findScalar(u8, text, '(') orelse return null;
        const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
        if (close < open) return null;
        // From the third field on.
        var fields: [22][]const u8 = undefined;
        var rest = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
        for (&fields) |*field| field.* = rest.next() orelse return null;
        return .{
            .id = std.fmt.parseInt(i32, std.mem.trim(u8, text[0..open], " "), 10) catch return null,
            .is_ended = fields[0][0] == 'Z' or fields[0][0] == 'X',
            .parent = std.fmt.parseInt(i32, fields[1], 10) catch return null,
            .group = std.fmt.parseInt(i32, fields[2], 10) catch return null,
            .began = std.fmt.parseInt(u64, fields[19], 10) catch return null,
            .resident_pages = std.fmt.parseInt(u64, fields[21], 10) catch return null,
        };
    }
};

/// The bytes in a line such as `Pss:   12 kB`.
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

const testing = std.testing;

test "a process that lost its parent still belongs to the tree" {
    var sampler: Sampler = .{ .gpa = testing.allocator, .io = testing.io, .root = 10 };
    defer sampler.known.deinit(testing.allocator);
    const line = "{d} (a (b) c) S {d} {d} 1 0 -1 0 0 0 0 0 1 2 3 4 20 0 5 0 {d} 1000 50 1\n";
    var all: [5]Process = undefined;
    // The process, its parent, its group and its begin. The last one is a stranger.
    for (&all, [_][4]i32{ .{ 30, 20, 30, 7 }, .{ 10, 1, 10, 5 }, .{ 20, 10, 20, 6 }, .{ 40, 1, 10, 8 }, .{ 50, 1, 50, 9 } }) |*process, own| {
        var buffer: [128]u8 = undefined;
        process.* = Process.parse(try std.mem.print(&buffer, line, .{ own[0], own[1], own[2], own[3] })).?;
    }
    try testing.expectEqual(50, all[0].resident_pages);
    try sampler.learn(&all);
    for (all, [_]bool{ true, true, true, true, false }) |process, is_known| try testing.expectEqual(is_known, sampler.isKnown(process));
    all[0].parent = 1;
    try sampler.learn(&all);
    try testing.expect(sampler.isKnown(all[0]));
    // Another one has got its number.
    all[0].began = 99;
    try sampler.learn(&all);
    try testing.expect(!sampler.isKnown(all[0]));
}

test "a peak that is not known in one sample is not known" {
    const some: Usage = .{ .processes = 2, .rss = 8, .pss = 4 };
    try testing.expectEqualDeep(some, highest(.{}, some));
    try testing.expectEqualDeep(some, highest(some, .{}));
    try testing.expectEqualDeep(Usage{ .processes = 3, .rss = 9, .pss = 4 }, highest(some, .{ .processes = 3, .rss = 9, .pss = 2 }));
    try testing.expectEqualDeep(Usage{ .processes = 2, .rss = 8 }, highest(some, .{ .processes = 1, .rss = 1 }));
}

test "the memory of a program and of what it started is seen" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 60 & sleep 60; true" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer child.kill(io);
    defer _ = std.posix.system.kill(-child.id.?, .KILL);
    var sampler: Sampler = .{ .gpa = testing.allocator, .io = io, .root = child.id.? };
    try sampler.start();
    try io.sleep(.fromMilliseconds(500), .awake);
    const usage = try sampler.stop();
    try testing.expectEqual(3, usage.processes);
    try testing.expect(usage.pss.? > 0 and usage.pss.? <= usage.rss.?);
}
