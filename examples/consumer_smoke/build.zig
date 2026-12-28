const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const loupe = b.dependency("loupe", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "consumer_smoke", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "loupe", .module = loupe.module("loupe") }},
    }) });
    b.installArtifact(exe);
    b.step("run", "Use loupe as another package does, without a browser").dependOn(&b.addRunArtifact(exe).step);
}
