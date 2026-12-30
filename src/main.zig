//! The `loupe` program.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const Io = std.Io;

const usage =
    \\loupe --pipe      serve JSON-RPC on stdin and stdout, one message on each line
    \\loupe test ...    run tests that are written as JSON, several at once
    \\loupe probe ...   find out which parts of the protocol a browser has
    \\loupe bench ...   compare browsers on the same pages
    \\loupe --version
    \\
;

var is_told_to_stop: std.atomic.Value(bool) = .init(false);

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const command = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, command, "--pipe") and args.len == 2) {
        catchSignals();
        const in_buffer = try init.arena.allocator().alloc(u8, 64 * 1024);
        var stdin = Io.File.stdin().readerStreaming(io, in_buffer);
        try loupe.daemon.serve(init.gpa, io, init.environ_map, &stdin.interface, out, .{ .stop = &is_told_to_stop });
        return 0;
    }
    if (args.len == 3 and std.mem.eql(u8, args[2], "--help")) {
        const text: ?[]const u8 = if (std.mem.eql(u8, command, "probe")) loupe.probe.usage else if (std.mem.eql(u8, command, "bench")) loupe.bench.usage else if (std.mem.eql(u8, command, "test")) loupe.spec.usage else null;
        if (text) |t| {
            try out.writeAll(t);
            try out.flush();
            return 0;
        }
    }
    if (std.mem.eql(u8, command, "test")) {
        catchSignals();
        return loupe.spec.main(init.gpa, io, init.environ_map, args[2..], out, &stderr.interface, &is_told_to_stop);
    }
    if (std.mem.eql(u8, command, "probe")) return loupe.probe.main(init.gpa, io, init.environ_map, args[2..], out, &stderr.interface);
    if (std.mem.eql(u8, command, "bench")) return loupe.bench.main(init.gpa, io, init.environ_map, args[2..], out, &stderr.interface);
    if (std.mem.eql(u8, command, "--version") and args.len == 2) {
        try out.print("loupe {s}\n", .{loupe.version});
        try out.flush();
        return 0;
    }
    const is_help = std.mem.eql(u8, command, "--help");
    const writer = if (is_help) out else &stderr.interface;
    try writer.writeAll(usage);
    try writer.flush();
    return if (is_help) 0 else 2;
}

/// Whoever kills the program should not leave a browser behind.
fn catchSignals() void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const posix = std.posix;
    const action: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .TERM, .INT, .HUP }) |signal| posix.sigaction(signal, &action, null);
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    is_told_to_stop.store(true, .release);
}
