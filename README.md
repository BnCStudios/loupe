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

    const add = page.getByRole("button", .{ .name = "+" });
    try add.click(.{});
    try add.press("Enter", .{});
    const count = try page.eval(u32, "window.count");
    defer count.deinit();
    try std.testing.expectEqual(2, count.value);
    try std.testing.expectEqual(0, (try page.errors()).len);
}
```

[`examples/quickstart.zig`](examples/quickstart.zig) is the same test with its page included.

## Install

    zig fetch --save git+https://github.com/BnCStudios/loupe

```zig
const loupe = b.dependency("loupe", .{ .target = target, .optimize = optimize });
tests.root_module.addImport("loupe", loupe.module("loupe"));
```

## Browser

`Browser.launch` starts the Chromium that `CHROME` names, or else the first one in `PATH` or in the usual places.
`LaunchOptions` can name another one, add arguments, and set the time limit for each command.

`openPage` gives a tab with cookies and storage of its own, which are gone when it is closed. Tabs of the same
`newContext` share them. All tabs of a browser use one connection, from one task at a time: what happens in a tab is
handled when that tab is used, or by its `pump`.

`.transport = .pipe` talks to Chromium over pipes, so that no port is open. `Browser.connectOverCDP` uses a browser
that already runs, given as `http://127.0.0.1:9222` or as its `ws://` address, and leaves it running. Its
`defaultContext` has the cookies of its user.

`Browser.deinit` kills Chromium, waits until its helpers are gone and
removes its profile, which is below `.zig-cache/loupe`. Pass `.has_no_sandbox = true` as root or in a container without
user namespaces, and only for pages that you trust.

A program that is killed cannot do that. On Windows, Chromium ends with it all the same. On Linux it does with
`.is_tied = true`, for programs whose threads last as long as they do, and elsewhere with `.transport = .pipe`. The profile
stays behind then, and `loupe.removeStaleProfiles` removes those that nobody uses any more.

## Page

| `Page` | Does |
|---|---|
| `navigate(url)`, `navigateUntil(url, ready)` | goes to a page and waits until it is loaded, or only parsed |
| `eval(T, expr)`, `evalJson(expr)` | the value of an expression, after its promise; `problem()` has the exception after `error.ScriptFailed` |
| `waitForFunction(expr, timeout_ms)` | waits until an expression or a function gives something true |
| `setViewport(width, height, dpr)` | sets the size in CSS pixels, and the device pixels for each |
| `locator(css)`, `getByRole`, `getByText`, `getByLabel`, `getByTestId` | name elements, see below |
| `clickSelector(selector)`, `clickPoint(x, y)` | click at once, as a mouse does; `clickSelector` fails for an element that is hidden or covered |
| `dispatchKey(key, code)` | presses and releases a key |
| `errors()`, `clearErrors()` | console errors, uncaught exceptions, and files that failed to load |
| `screenshotPng()` | the bytes of a PNG file |
| `pump(timeout_ms)` | handles what happened in the page, and waits for something if nothing did |
| `call(arena, method, params)` | any other command of the protocol |

Dialogs are accepted, because the page would stand still until someone answers.

Pages are drawn without the graphics card, so that they look the same on any machine. WebGL works all the same, with
SwiftShader.

`call` reaches what has no function of its own yet:

```zig
const png = try page.screenshotPng();
defer gpa.free(png);
try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "zig-out/page.png", .data = png });

var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
_ = try page.call(arena.allocator(), "Emulation.setEmulatedMedia", .{ .media = "print" });
```

## Locators

A locator names an element and looks for it again each time it is used. Actions wait until the element is there,
visible, enabled and not covered, and scroll to it. The mouse also waits until it is at rest. Should the page change right
before the press, the press is stopped and tried again, so that it does not land on something else.

```zig
try page.getByLabel("Email", .{}).fill("ada@example.com", .{});
try page.getByRole("checkbox", .{ .name = "Remember me" }).check(.{});
try page.locator("#country").selectOption(&.{"Norway"}, .{});
try page.getByRole("button", .{ .name = "Sign in" }).click(.{ .timeout_ms = 5_000 });

try loupe.expect.expectText(page.getByTestId("greeting"), .{ .contains = "Ada" }, .{});
try loupe.expect.expectUrl(&page, "**/home", .{});
```

When several elements match, that is `error.AmbiguousLocator`, unless `first()`, `last()` or `nth(index)` picks one.
`problem()` names the locator and says what was in the way. The assertions try again until they hold or the time is up.

`page.locatorForNode(backendNodeId)` acts on exactly one node of the document that the page shows now, and fails with
`error.StaleNode` once it has gone. When a page takes an element away in the middle of a press, the rest of the press is
stopped, and that is `error.PressInterrupted`.

After a failure, `loupe.failure.screenshot` gives a PNG with a frame around the elements that were meant and the reason as
a label; the clients do it with `failureScreenshots: true` or `failure_screenshots=True`.

## Many tests at once

`loupe.runner.run` runs tests on up to 16 workers, each test with a fresh page in a context of its own, which is removed
after the test, also when it failed or took too long.

```zig
const tests = [_]loupe.runner.Test{ .of("adds a task", addsTask), .of("filters", filters) }; // fn (page: *loupe.Page) !void
var report = try loupe.runner.run(gpa, io, &environ, &tests, .{ .workers = 4, .share_browser = true, .timeout_ms = 10_000 });
defer report.deinit();
for (report.results) |result| if (result.err) |err| std.debug.print("{s}: {t}: {s}\n", .{ result.name, err, result.problem });
```

With `share_browser` all workers use one Chromium, over one pair of pipes, which takes less than half of the memory of four.
Otherwise each worker has its own. When a browser dies, the tests that ran in it fail, and the others get a new one, up
to three times. One that opens no page in time and answers nothing else either is killed, and replaced in the same way.
`gpa` has to be an allocator for several threads.

`timeout_ms` is for all of a test, with its context and its page, and one that passes later than that has failed.
`contexts_left` counts what the browsers did not remove although they were asked to, several times.

`loupe.SharedBrowser` is what is below it: `open` gives each task a `Browser` of its own in the same Chromium.

## Network and storage

```zig
const router = try loupe.Router.init(gpa, &page);
defer router.deinit();
try router.route("**/api/user", .{ .decision = .{ .fulfill = .{ .content_type = "application/json", .body = "{\"name\":\"Ada\"}" } } });
try router.route("**/*.png", .{ .decision = .{ .abort = .BlockedByClient } });
```

A route answers a request, lets it go on with changes, or stops it, or asks a function what to do. `requests` lists all
that there were. `loupe.storage` has `cookies`, `addCookies` and `clearCookies`, and `exportState` and `importState` carry
cookies and `localStorage` from one context to another.

## Tests without Zig

`loupe test` runs tests from JSON files. A step is a method of `loupe --pipe` that acts on a page, waits or expects, with
its params but for the page:

```json
{"tests":[{"name":"adds a task","steps":[
  {"method":"page.goto","params":{"url":"http://127.0.0.1:8080/"}},
  {"method":"locator.fill","params":{"locator":{"label":"New task"},"value":"Milk"}},
  {"method":"locator.click","params":{"locator":{"role":"button","name":"Add"}}},
  {"method":"expect.text","params":{"locator":{"testId":"summary"},"expected":{"exact":"0 of 1 done"}}}
]}]}
```

    $ loupe test --workers 4 --share-browser board.json
    1 passed, 0 failed (1 worker, shared browser) in 412 ms

All files are checked before anything runs. The exit code is 0 only if all tests passed and the browser removed all of their
contexts, 1 if not, and 2 if the arguments or a file are wrong. `--json FILE` writes a report, also when no browser starts. It
takes the place of an older one only when it is complete, and cannot be one of the files with tests. See `loupe test --help`.

## Other languages

`loupe --pipe` serves all this as JSON-RPC on its standard input and output, one message on each line. The answer to
`initialize` lists its methods and limits, and `loupe --help` the other commands: `loupe probe` tells which parts of the
protocol a browser has, see `loupe probe --help`, and `loupe bench` compares browsers on the same pages, see
`loupe bench --help`. `zig build program` puts the program into `zig-out/bin`.

There are two thin clients of it without dependencies, with the names and signatures of Playwright for the part of it that
most scripts use: [`clients/js`](clients/js/README.md) for JavaScript and TypeScript, and
[`clients/python`](clients/python/README.md), sync and async. What they do not support is an error, and is not ignored.

```js
import { chromium, expect } from "loupe-client";

const browser = await chromium.launch();
const page = await browser.newPage();
await page.goto("https://example.com/");
await expect(page.getByRole("heading")).toHaveText("Example Domain");
await browser.close();
```

```python
from loupe.sync_api import expect, sync_playwright

with sync_playwright() as p:
    page = p.chromium.launch().new_page()
    page.goto("https://example.com/")
    expect(page.get_by_role("heading")).to_have_text("Example Domain")
```

## Agents

[`mcp`](mcp/README.md) has `loupe-mcp`, an MCP server that gives agents a browser. They look at a page, act on elements by
refs that never come to mean another element, and then ask only for what changed. It is a package of its own, so that
loupe itself stays without dependencies.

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

All tests run on Linux, macOS and Windows, those with a real browser too. That nothing of Chromium stays behind is only
tested on Linux. On Windows, Ctrl+C ends `loupe` at once, with its browsers, but the profiles stay behind.

## Roadmap

- Frames of other origins, workers and popups
- Emulation: devices, media features, locale, time zone and network speed
- WebDriver BiDi, for browsers other than Chromium

## Develop

- `zig build test` - unit tests, without a browser
- `zig build test-browser` - the tests with a real Chromium
- `zig build fmt` - check the formatting
- `zig build audit` - all that needs no browser: formatting, repo boundaries, unit tests, and a package that uses loupe
- `zig build audit-map` - show the public modules, the entry points and the build steps
- `zig build program` - only the program, which the tests of the clients need, see their READMEs

`git config core.hooksPath .githooks` turns on the hooks, which check each commit and run the audit before a push.

loupe pairs nicely with `burin`: cut with `burin`, inspect with `loupe`.

## License

MIT, see [LICENSE](LICENSE).
