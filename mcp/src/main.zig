//! The `loupe-mcp` program.

const std = @import("std");
const builtin = @import("builtin");
const loupe = @import("loupe");
const turret = @import("turret");
const loupe_mcp = @import("loupe_mcp");
const Io = std.Io;

const usage =
    \\loupe-mcp: an MCP server on stdin and stdout that gives agents a headless Chromium.
    \\
    \\  --chrome PATH       the Chromium to start; else CHROME, or the first one found
    \\  --no-sandbox        needed as root and in containers; only for pages that you trust
    \\  --profile-dir DIR   where profiles are made, and removed again; else the temporary directory
    \\  --pipe              does nothing: Chromium is always talked to over pipes
    \\  --warm              start Chromium at once, so that the first session.open is fast
    \\  --max-snapshot-tokens N
    \\                      most tokens of each snapshot, where 2 bytes of JSON count as one
    \\  --version           print the version
    \\
;

var is_told_to_stop: std.atomic.Value(bool) = .init(false);

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const errors = &stderr.interface;

    var launch: loupe.LaunchOptions = .{
        .profile_parent = try std.fs.path.join(arena, &.{ temporary(init.environ_map), "loupe-mcp" }),
        .log = errors,
        // One with an open port would go on when the server is killed.
        .transport = .pipe,
        .is_tied = true,
    };
    var is_warm = false;
    var max_snapshot_tokens: ?u32 = null;
    const args = try init.minimal.args.toSlice(arena);
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const Flag = enum { @"--chrome", @"--no-sandbox", @"--profile-dir", @"--pipe", @"--warm", @"--max-snapshot-tokens", @"--version", @"--help" };
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse {
            try errors.print("unknown option `{s}`\n\n{s}", .{ args[index], usage });
            return 2;
        };
        switch (flag) {
            .@"--chrome", .@"--profile-dir" => {
                index += 1;
                if (index == args.len) {
                    try errors.print("{t} needs a value\n", .{flag});
                    return 2;
                }
                if (flag == .@"--chrome") launch.executable = args[index] else launch.profile_parent = args[index];
            },
            .@"--max-snapshot-tokens" => {
                index += 1;
                const count = if (index < args.len) std.fmt.parseInt(u32, args[index], 10) catch 0 else 0;
                if (count == 0) {
                    try errors.print("{t} needs a number from 1\n", .{flag});
                    return 2;
                }
                max_snapshot_tokens = count;
            },
            .@"--no-sandbox" => launch.has_no_sandbox = true,
            .@"--pipe" => {},
            .@"--warm" => is_warm = true,
            .@"--version", .@"--help" => {
                if (flag == .@"--help") try out.writeAll(usage) else try out.print("loupe-mcp {s}\n", .{loupe_mcp.version});
                try out.flush();
                return 0;
            },
        }
    }

    catchSignals();
    // Those of servers that were killed. Nobody has to wait for that.
    var cleaning = try io.concurrent(loupe.removeStaleProfiles, .{ init.gpa, io, launch.profile_parent });
    defer cleaning.cancel(io) catch {};
    var host: loupe_mcp.Host = .init(init.gpa, io, init.environ_map, .{ .launch = launch, .stop = &is_told_to_stop, .max_snapshot_tokens = max_snapshot_tokens });
    defer host.deinit();
    if (is_warm) host.warm();
    var blobs: turret.blobs.Blobs = .{ .gpa = init.gpa };
    defer blobs.deinit();
    var server: turret.mcp.Server = .{
        .engine = .{ .gpa = init.gpa, .registry = loupe_mcp.registry, .context = host.context(), .blobs = &blobs },
        .store = .{ .gpa = init.gpa },
        .name = "loupe-mcp",
        .version = loupe_mcp.version,
        .instructions = loupe_mcp.instructions,
        .example = loupe_mcp.example,
        .waiter = host.waiter(),
    };
    defer server.store.deinit();
    const in_buffer = try init.gpa.alloc(u8, turret.mcp.MAX_LINE);
    defer init.gpa.free(in_buffer);
    var stdin = Io.File.stdin().readerStreaming(io, in_buffer);
    const is_whole = try loupe_mcp.serve.serve(init.gpa, io, &server, &host, &stdin.interface, out, .{ .stop = &is_told_to_stop });
    return if (is_whole) 0 else 1;
}

/// A server is started in any directory, also in one that cannot be written to.
fn temporary(environ_map: *const std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| if (environ_map.get(name)) |path| if (path.len > 0) return path;
    return if (builtin.os.tag == .windows) "." else "/tmp";
}

/// A client that ends the server should not leave a browser behind.
fn catchSignals() void {
    if (builtin.os.tag == .windows) return;
    const posix = std.posix;
    const action: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .TERM, .INT, .HUP }) |signal| posix.sigaction(signal, &action, null);
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    is_told_to_stop.store(true, .release);
}
