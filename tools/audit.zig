//! `zig build audit-boundaries` and `zig build audit-map`. Runs in the root of the repo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const forbidden = [_][]const u8{ "docs", ".ouroboros" };
const required = [_][]const u8{ "LICENSE", "SECURITY.md", ".gitattributes", ".githooks/pre-commit", ".githooks/pre-push" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const command = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, command, "boundaries") and args.len == 2) return checkBoundaries(init.io);
    if (std.mem.eql(u8, command, "map") and (args.len - 2) % 3 == 0) {
        try writeMap(arena, init.io, args[2..], &stdout.interface);
        try stdout.interface.flush();
        return 0;
    }
    std.debug.print("audit boundaries | audit map [(module|program|test|step) NAME TEXT ...]\n", .{});
    return 2;
}

fn checkBoundaries(io: Io) !u8 {
    var status: u8 = 0;
    for (forbidden) |path| if (try exists(io, path)) {
        std.debug.print("must not be in the repo: {s}\n", .{path});
        status = 1;
    };
    for (required) |path| if (!try exists(io, path)) {
        std.debug.print("missing from the repo: {s}\n", .{path});
        status = 1;
    };
    return status;
}

fn exists(io: Io, path: []const u8) !bool {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// `entries` are a kind, a name and a text each, in the order of their kinds.
fn writeMap(arena: Allocator, io: Io, entries: []const [:0]const u8, out: *Io.Writer) !void {
    var kind: []const u8 = "";
    var index: usize = 0;
    while (index < entries.len) : (index += 3) {
        const name = entries[index + 1];
        const text = entries[index + 2];
        if (!std.mem.eql(u8, kind, entries[index])) {
            if (kind.len > 0) try out.writeByte('\n');
            kind = entries[index];
            try out.print("{s}s\n", .{kind});
        }
        try out.print("  {s: <18} {s}\n", .{ name, text });
        if (std.mem.eql(u8, kind, "module")) try writePublicFiles(arena, io, text, out);
    }
}

/// The files that `root` makes public, each with the files that it imports itself.
fn writePublicFiles(arena: Allocator, io: Io, root: []const u8, out: *Io.Writer) !void {
    const dir = std.fs.path.dirname(root) orelse ".";
    var lines = std.mem.splitScalar(u8, try read(arena, io, root), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pub const ")) continue;
        const file = importedFile(line) orelse continue;
        const name = std.mem.sliceTo(line["pub const ".len..], ' ');
        try out.print("    .{s: <15} {s}", .{ name, file });
        var separator: []const u8 = " -> ";
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var inner = std.mem.splitScalar(u8, try read(arena, io, try std.fs.path.join(arena, &.{ dir, file })), '\n');
        while (inner.next()) |inner_line| {
            const import = importedFile(inner_line) orelse continue;
            if ((try seen.getOrPut(arena, import)).found_existing) continue;
            try out.print("{s}{s}", .{ separator, import });
            separator = ", ";
        }
        try out.writeByte('\n');
    }
}

fn read(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));
}

fn importedFile(line: []const u8) ?[]const u8 {
    const start = "@import(\"";
    const at = std.mem.indexOf(u8, line, start) orelse return null;
    const file = std.mem.sliceTo(line[at + start.len ..], '"');
    return if (std.mem.endsWith(u8, file, ".zig")) file else null;
}
