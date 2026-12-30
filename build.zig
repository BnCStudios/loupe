const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const loupe = b.addModule("loupe", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const unit_tests = b.addTest(.{ .root_module = loupe, .filters = filters });

    const exe = b.addExecutable(.{ .name = "loupe", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "loupe", .module = loupe }},
    }) });
    b.installArtifact(exe);
    b.step("program", "Build only the loupe program, without the tests").dependOn(&b.addInstallArtifact(exe, .{}).step);
    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    b.step("run", "Run the loupe program, with the arguments after --").dependOn(&run_exe.step);

    const test_step = b.step("test", "Run the unit tests, which need no browser");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    b.getInstallStep().dependOn(&unit_tests.step);

    // Some of them start the program itself.
    const test_options = b.addOptions();
    test_options.addOptionPath("loupe_exe", exe.getEmittedBin());
    const browser_step = b.step("test-browser", "Run the tests that need a Chromium (CHROME names it)");
    const browser_tests = [_][]const u8{ "src/smoke_test.zig", "src/lifecycle_test.zig", "src/actions_test.zig", "src/daemon_test.zig", "src/runner_test.zig", "examples/quickstart.zig" };
    for (browser_tests) |path| {
        const tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "loupe", .module = loupe }},
        }) });
        tests.root_module.addOptions("build_options", test_options);
        const run = b.addRunArtifact(tests);
        run.setCwd(b.path("."));
        // The browser is not an input that the build system tracks.
        run.has_side_effects = true;
        browser_step.dependOn(&run.step);
        // `test` and a plain build only compile them.
        test_step.dependOn(&tests.step);
        b.getInstallStep().dependOn(&tests.step);
    }

    // Not all of `mcp`, which can have the packages in it that it fetched.
    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "build.zig",     "build.zig.zon",     "src",     "tools",     "examples",  "examples/consumer_smoke",
            "mcp/build.zig", "mcp/build.zig.zon", "mcp/src", "mcp/tests", "mcp/bench",
        }),
        .check = true,
    });
    const fmt_step = b.step("fmt", "Check the formatting");
    fmt_step.dependOn(&fmt.step);

    const audit_exe = b.addExecutable(.{ .name = "audit", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/audit.zig"),
        .target = b.graph.host,
    }) });
    const boundaries = b.addRunArtifact(audit_exe);
    boundaries.addArg("boundaries");
    boundaries.setCwd(b.path("."));
    // The files that it looks for are not inputs that the build system tracks.
    boundaries.has_side_effects = true;
    const boundaries_step = b.step("audit-boundaries", "Check which files the repo must have and must not have");
    boundaries_step.dependOn(&boundaries.step);

    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "-j1", "--summary", "none" });
    consumer.setCwd(b.path("examples/consumer_smoke"));
    // The other build tracks its inputs itself.
    consumer.has_side_effects = true;
    const consumer_step = b.step("consumer-smoke", "Build and run a package that uses loupe, without a browser");
    consumer_step.dependOn(&consumer.step);

    const audit_step = b.step("audit", "Run all checks that need no browser");
    for ([_]*std.Build.Step{ fmt_step, boundaries_step, test_step, consumer_step }) |step| audit_step.dependOn(step);

    const map = b.addRunArtifact(audit_exe);
    map.setCwd(b.path("."));
    map.has_side_effects = true;
    b.step("audit-map", "Show the public modules, the entry points and the build steps").dependOn(&map.step);
    map.addArgs(&.{ "map", "module", "loupe", "src/root.zig", "program", "loupe", "src/main.zig" });
    for (browser_tests) |path| map.addArgs(&.{ "test", std.fs.path.stem(path), path });
    // After all steps are there.
    for (b.top_level_steps.keys(), b.top_level_steps.values()) |name, step| map.addArgs(&.{ "step", name, step.description });
}
