const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};

    const loupe = b.dependency("loupe", .{ .target = target, .optimize = optimize }).module("loupe");
    const turret = b.dependency("turret", .{ .target = target, .optimize = optimize }).module("turret");
    const imports = [_]std.Build.Module.Import{ .{ .name = "loupe", .module = loupe }, .{ .name = "turret", .module = turret } };

    const loupe_mcp = b.addModule("loupe_mcp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    });
    const exe = b.addExecutable(.{ .name = "loupe-mcp", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    }) });
    exe.root_module.addImport("loupe_mcp", loupe_mcp);
    b.installArtifact(exe);
    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    b.step("run", "Serve MCP on stdio, with the arguments after --").dependOn(&run_exe.step);

    const test_step = b.step("test", "Run the unit tests, which need no browser");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = loupe_mcp, .filters = filters })).step);

    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench/rival.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "loupe", .module = loupe }},
    });
    const bench = b.addExecutable(.{ .name = "bench-rival", .root_module = bench_module });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addArg("--loupe-mcp");
    run_bench.addArtifactArg(exe);
    run_bench.addPassthruArgs();
    b.step("bench-rival", "Compare the program with other MCP servers, with the arguments after --").dependOn(&run_bench.step);
    // It only runs when asked, but always has to compile.
    test_step.dependOn(&bench.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = bench_module, .filters = filters })).step);

    // Some of them start the program itself.
    const test_options = b.addOptions();
    test_options.addOptionPath("exe", exe.getEmittedBin());
    const browser_step = b.step("test-browser", "Run the tests that need a Chromium (CHROME names it)");
    for ([_][]const u8{ "tests/page_test.zig", "tests/plain_test.zig", "tests/stdio_test.zig" }) |path| {
        const tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }) });
        tests.root_module.addImport("loupe_mcp", loupe_mcp);
        tests.root_module.addOptions("options", test_options);
        const run = b.addRunArtifact(tests);
        run.setCwd(b.path("."));
        // The browser is not an input that the build system tracks.
        run.has_side_effects = true;
        browser_step.dependOn(&run.step);
        // `test` only compiles them.
        test_step.dependOn(&tests.step);
    }
}
