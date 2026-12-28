//! Uses loupe from a package of its own, and needs no browser.

const std = @import("std");
const loupe = @import("loupe");

pub fn main(init: std.process.Init) !void {
    // Never called here, but this makes the compiler look at them.
    _ = &loupe.Browser.launch;
    _ = &loupe.Page.navigate;

    if (!loupe.network.matches("**/api/user", "http://127.0.0.1/api/user")) return error.PatternDoesNotMatch;
    if (loupe.network.matches("**/*.png", "http://127.0.0.1/index.html")) return error.PatternMatchesTooMuch;

    const server = try loupe.serveFiles(init.gpa, init.io, &.{.{ .path = "index.html", .body = "home" }}, &.{});
    defer server.deinit();
    const url = try server.url(init.gpa, "/");
    defer init.gpa.free(url);
    if (!std.mem.startsWith(u8, url, "http://127.0.0.1:")) return error.UnexpectedAddress;
}
