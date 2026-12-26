const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const loupe = b.addModule("loupe", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = loupe });

    const test_step = b.step("test", "Run the unit tests, which need no browser");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    b.getInstallStep().dependOn(&unit_tests.step);

    const browser_step = b.step("test-browser", "Run the tests that need a Chromium (CHROME names it)");
    for ([_][]const u8{ "src/smoke_test.zig", "examples/quickstart.zig" }) |path| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "loupe", .module = loupe }},
        }) });
        const run = b.addRunArtifact(tests);
        run.setCwd(b.path("."));
        // The browser is not an input that the build system tracks.
        run.has_side_effects = true;
        browser_step.dependOn(&run.step);
        // `test` and a plain build only compile them.
        test_step.dependOn(&tests.step);
        b.getInstallStep().dependOn(&tests.step);
    }

    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("examples") },
        .check = true,
    });
    b.step("fmt", "Check the formatting").dependOn(&fmt.step);
}
