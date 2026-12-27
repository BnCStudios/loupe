//! The `loupe` program.

const std = @import("std");
const loupe = @import("loupe");

pub fn main() void {
    std.debug.print("loupe {s}\n", .{loupe.version});
}
