# loupe

Headless browser automation, inspection and testing in pure Zig, over the Chrome DevTools Protocol. No Node, no Python,
no Playwright, and no dependencies: only Zig 0.17.1 and a Chromium or Chrome.

```zig
const std = @import("std");
const loupe = @import("loupe");

test "the page counts clicks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();

    const server = try loupe.serveDir(gpa, io, "zig-out/www", &loupe.cross_origin_isolation);
    defer server.deinit();
    var browser = try loupe.Browser.launch(gpa, io, &environ, .{});
    defer browser.deinit();
    var page = try browser.openPage();
    defer page.deinit();

    const url = try server.url(gpa, "/");
    defer gpa.free(url);
    try page.navigate(url);
    try page.waitForFunction("window.ready", 5_000);

    try page.clickSelector("#add");
    try page.dispatchKey("Enter", "Enter");
    const count = try page.eval(u32, "window.count");
    defer count.deinit();
    try std.testing.expectEqual(2, count.value);
    try std.testing.expectEqual(0, (try page.errors()).len);
}
```

[`examples/quickstart.zig`](examples/quickstart.zig) is the same test with its page included.

## Install

    zig fetch --save git+https://github.com/William-BnCRocks/loupe

```zig
const loupe = b.dependency("loupe", .{ .target = target, .optimize = optimize });
tests.root_module.addImport("loupe", loupe.module("loupe"));
```

## Browser

`Browser.launch` starts the Chromium that `CHROME` names, or else the first one in `PATH` or in the usual places.
`LaunchOptions` can name another one, add arguments, and set the time limit for each command.

Every tab has cookies and storage of its own. `Browser.deinit` kills Chromium, waits until its helpers are gone and
removes its profile, which is below `.zig-cache/loupe`. Pass `.has_no_sandbox = true` as root or in a container without
user namespaces, and only for pages that you trust.

## Page

| `Page` | Does |
|---|---|
| `navigate(url)`, `navigateUntil(url, ready)` | goes to a page and waits until it is loaded, or only parsed |
| `eval(T, expr)`, `evalJson(expr)` | the value of an expression, after its promise; `problem()` has the exception after `error.ScriptFailed` |
| `waitForFunction(expr, timeout_ms)` | waits until an expression or a function gives something true |
| `setViewport(width, height, dpr)` | sets the size in CSS pixels, and the device pixels for each |
| `clickSelector(selector)`, `clickPoint(x, y)` | clicks as a mouse does; `clickSelector` fails for an element that is hidden or covered |
| `dispatchKey(key, code)` | presses and releases a key |
| `errors()`, `clearErrors()` | console errors, uncaught exceptions, and files that failed to load |
| `screenshotPng()` | the bytes of a PNG file |
| `call(arena, method, params)` | any other command of the protocol |

Dialogs are accepted, because the page would stand still until someone answers.

`call` reaches what has no function of its own yet:

```zig
const png = try page.screenshotPng();
defer gpa.free(png);
try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "zig-out/page.png", .data = png });

var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
_ = try page.call(arena.allocator(), "Emulation.setEmulatedMedia", .{ .media = "print" });
```

## Server

`serveDir` and `serveFiles` serve a directory, or files from memory, on a free loopback port, with headers of your
choice. `Server.start` takes all options. This one answers 404 for `/` and `/docs/`, as plain file hosts do:

```zig
var dir = try std.Io.Dir.cwd().openDir(io, "zig-out/www", .{});
defer dir.close(io);
const server = try loupe.Server.start(gpa, io, .{
    .dir = dir,
    .headers = &.{.{ .name = "Content-Security-Policy", .value = "default-src 'self'" }},
    .has_no_directory_index = true,
});
defer server.deinit();
```

`requests`, `requestCount` and `clearRequests` tell what the browser asked for. A missing `favicon.ico` is a 204.

## Platform support

The unit tests run on Linux, macOS and Windows. The tests with a real browser run on Linux only.

## Roadmap

- Network interception: hold, change and answer requests of a page
- Emulation: devices, media features, locale, time zone and network speed
- WebDriver BiDi, for browsers other than Chromium

## Develop

- `zig build test` - unit tests, without a browser
- `zig build test-browser` - the tests with a real Chromium
- `zig build fmt` - check the formatting

loupe pairs nicely with `burin`: cut with `burin`, inspect with `loupe`.

## License

MIT, see [LICENSE](LICENSE).
