const std = @import("std");
const loupe = @import("loupe");

test "the page counts clicks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();

    const server = try loupe.serveFiles(gpa, io, &.{.{ .path = "index.html", .body =
        \\<!doctype html><title>counter</title><button id="add">+</button>
        \\<script>window.count = 0; add.onclick = () => count++; window.ready = true</script>
    }}, &.{});
    defer server.deinit();
    // Without a sandbox, because it runs in containers and serves its own page.
    var browser = try loupe.Browser.launch(gpa, io, &environ, .{ .has_no_sandbox = true });
    defer browser.deinit();
    var page = try browser.openPage();
    defer page.deinit();

    const url = try server.url(gpa, "/");
    defer gpa.free(url);
    try page.navigate(url);
    try page.waitForFunction("window.ready", 5_000);

    const add = page.getByRole("button", .{ .name = "+" });
    try add.click(.{});
    try add.press("Enter", .{});
    const count = try page.eval(u32, "window.count");
    defer count.deinit();
    try std.testing.expectEqual(2, count.value);
    try std.testing.expectEqual(0, (try page.errors()).len);
}
