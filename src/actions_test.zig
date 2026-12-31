//! Locators, assertions, routes and storage with a real Chromium, see `zig build test-browser`.

const std = @import("std");
const loupe = @import("loupe");
const expect = loupe.expect;
const network = loupe.network;
const storage = loupe.storage;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// For what must happen, and for what must not.
const long: loupe.locator.WaitOptions = .{ .timeout_ms = 15_000 };
const short: loupe.locator.WaitOptions = .{ .timeout_ms = 300 };

const files = [_]loupe.MemoryFile{
    // Counts trusted clicks by the id of what was hit.
    .{ .path = "index.html", .body = "<!doctype html><title>stage</title><style>body { margin: 0 }</style><body><script>window.log = [];" ++
        "addEventListener('click', (event) => log.push(event.composedPath()[0].id + (event.isTrusted ? '' : '?')))</script>" },
    .{ .path = "second.html", .body = "<!doctype html><title>second</title><style>body { margin: 0 } button { width: 200px; height: 100px }</style><button id=other>go</button>" ++
        "<script>for (const name of ['pointerdown', 'mousedown', 'mouseup', 'click', 'keydown', 'keyup', 'input']) addEventListener(name, (event) => { sessionStorage[name] = event.target.id }, true)</script>" },
    // Is loaded as soon as its image is there, which it has from the address after the `#`.
    .{ .path = "waits.html", .body = "<!doctype html><title>waits</title><script>const image = new Image(); image.src = location.hash.slice(1)</script>" },
    .{ .path = "api.json", .body = "{\"from\":\"server\"}" },
    .{ .path = "app.js", .body = "window.app = 'server';" },
    .{ .path = "uses.html", .body = "<!doctype html><title>uses</title><script src=app.js></script>" },
};

const Stand = struct {
    server: *loupe.Server,
    browser: loupe.Browser,
    page: loupe.Page,

    fn init(self: *Stand) !void {
        self.server = try loupe.serveFiles(testing.allocator, testing.io, &files, &.{});
        errdefer self.server.deinit();
        var environ = try testing.environ.createMap(testing.allocator);
        defer environ.deinit();
        var stderr = Io.File.stderr().writerStreaming(testing.io, &.{});
        self.browser = try .launch(testing.allocator, testing.io, &environ, .{
            // The only pages are the ones above.
            .has_no_sandbox = true,
            .profile_parent = ".zig-cache/loupe-actions",
            .log = &stderr.interface,
        });
        errdefer self.browser.deinit();
        self.page = try self.browser.openPage();
    }

    fn deinit(self: *Stand) void {
        self.page.deinit();
        self.browser.deinit();
        self.server.deinit();
    }

    fn goTo(self: *Stand, page: *loupe.Page, path: []const u8) !void {
        const url = try self.server.url(testing.allocator, path);
        defer testing.allocator.free(url);
        try page.navigate(url);
    }

    /// A fresh page with `html` in its body, after which `script` ran.
    fn show(self: *Stand, html: []const u8, script: []const u8) !void {
        try self.goTo(&self.page, "/");
        const text = try std.fmt.allocPrint(testing.allocator, "document.body.insertAdjacentHTML('beforeend', {f}); window.$ = (id) => document.getElementById(id); {s}; 0", .{ std.json.fmt(html, .{}), script });
        defer testing.allocator.free(text);
        try self.expectJson(text, "0");
    }

    /// The addresses that the server was asked for since `clearRequests`.
    fn expectAsked(self: *Stand, arena: Allocator, targets: []const []const u8) !void {
        var index: usize = 0;
        for (try self.server.requests(arena)) |request| {
            // Chrome wants the icon of a page some time after it was loaded.
            if (std.mem.eql(u8, request.target, "/favicon.ico")) continue;
            errdefer std.debug.print("asked for {s}\n", .{request.target});
            try testing.expect(index < targets.len);
            try testing.expectEqualStrings(targets[index], request.target);
            index += 1;
        }
        try testing.expectEqual(targets.len, index);
    }

    fn expectJson(self: *Stand, expression: []const u8, json: []const u8) !void {
        return expectPage(&self.page, expression, json);
    }

    fn expectProblem(self: *Stand, part: []const u8) !void {
        errdefer std.debug.print("problem: {s}\n", .{self.page.problem()});
        try testing.expect(std.mem.find(u8, self.page.problem(), part) != null);
    }
};

fn expectPage(page: *loupe.Page, expression: []const u8, json: []const u8) !void {
    errdefer std.debug.print("{s}: {s}\n", .{ expression, page.problem() });
    const text = try page.evalJson(expression);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(json, text);
}

/// Prints what the page said if the test ends with an error.
fn explain(page: *loupe.Page) void {
    std.debug.print("problem: {s}\n", .{page.problem()});
}

test "elements are found by what they are and what they say" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show(
        \\<button id=save>Save  all
        \\ now</button> <button id=icon aria-label="Close"><b>x</b></button> <button id=ghost style="display:none">Ghost</button>
        \\<a id=link href="#">Read <i>more</i></a> <a>no link</a> <input id=send type=submit value="Send it">
        \\<h2 id=head>Title</h2> <img id=pic alt="A cat" width=5 height=5> <img alt="">
        \\<span id=byid>Mail</span> <input id=mail aria-labelledby=byid> <label for=phone>Phone number</label> <input id=phone type=tel>
        \\<label id=wrap>Country <select id=country><option>Country one</option></select></label> <input id=quiet placeholder="Search here" type=search>
        \\<div aria-hidden=true><button>Save secretly</button></div> <div role=button id=fake tabindex=0>Fake</div>
        \\<p id=outer>say <em id=inner>hello</em></p> <div id=host data-testid=shade></div> <ul><li>1</li><li>2</li><li id=three>3</li></ul>
    , "$('host').attachShadow({ mode: 'open' }).innerHTML = '<button id=deep>Deep one</button><slot></slot>'");
    for ([_]struct { loupe.Locator, []const u8 }{
        .{ page.locator("#deep"), "deep" },
        .{ page.locator("li").last(), "three" },
        .{ page.locator("li").nth(2), "three" },
        .{ page.getByRole("button", .{ .name = "save all now" }), "save" },
        .{ page.getByRole("button", .{ .name = "Save all now", .exact = true }), "save" },
        .{ page.getByRole("button", .{ .name = "close" }), "icon" },
        .{ page.getByRole("button", .{ .name = "send" }), "send" },
        .{ page.getByRole("button", .{ .name = "fake" }), "fake" },
        .{ page.getByRole("button", .{ .name = "deep" }), "deep" },
        .{ page.getByRole("link", .{ .name = "read more" }), "link" },
        .{ page.getByRole("heading", .{}), "head" },
        .{ page.getByRole("image", .{ .name = "cat" }), "pic" },
        .{ page.getByRole("textbox", .{ .name = "mail" }), "mail" },
        .{ page.getByRole("searchbox", .{ .name = "search here" }), "quiet" },
        .{ page.getByRole("combobox", .{ .name = "Country", .exact = true }), "country" },
        .{ page.getByText("HELLO", .{}), "inner" },
        .{ page.getByText("say hello", .{ .exact = true }), "outer" },
        .{ page.getByText("Send it", .{ .exact = true }), "send" },
        .{ page.getByText("deep", .{}), "deep" },
        .{ page.getByLabel("phone", .{}), "phone" },
        .{ page.getByLabel("Country", .{ .exact = true }), "country" },
        .{ page.getByLabel("mail", .{}), "mail" },
        .{ page.getByLabel("close", .{}), "icon" },
        .{ page.getByTestId("shade"), "host" },
    }) |case| {
        errdefer std.debug.print("{f}\n", .{case[0]});
        try testing.expectEqual(1, try case[0].first().count() - if (case[0].pick == .only) @as(usize, 0) else 2);
        const id = page.locator(try std.mem.print(&id_buffer, "#{s}", .{case[1]}));
        // The same element has the same text.
        const own = try case[0].textContent(testing.allocator, short);
        defer testing.allocator.free(own);
        const wanted = try id.textContent(testing.allocator, short);
        defer testing.allocator.free(wanted);
        try testing.expectEqualStrings(wanted, own);
    }
    for ([_]loupe.Locator{
        page.getByRole("button", .{ .name = "ghost" }),
        page.getByRole("button", .{ .name = "secretly" }),
        page.getByRole("button", .{ .name = "save", .exact = true }),
        page.getByRole("link", .{ .name = "no link" }),
        page.getByText("Hello", .{ .exact = true }),
        page.getByLabel("number of", .{}),
        page.locator("#none"),
    }) |none| {
        errdefer std.debug.print("{f}\n", .{none});
        try testing.expectEqual(0, try none.count());
        try testing.expect(!try none.isVisible());
    }
    try testing.expect(!try page.locator("#ghost").isVisible());

    try testing.expectError(error.AmbiguousLocator, page.locator("li").click(long));
    try testing.expectEqualStrings("locator(\"li\") matches 3 elements: <li> \"1\", <li> \"2\", <li id=\"three\"> \"3\"", page.problem());
    try testing.expectError(error.AmbiguousLocator, page.locator("li").isVisible());
    try testing.expectError(error.AmbiguousLocator, expect.expectText(page.locator("li"), .{ .contains = "1" }, long));
    try testing.expectEqual(3, try page.locator("li").count());
    for ([_]loupe.Locator{ page.locator("li["), page.getByRole("buton", .{}), page.getByText(" ", .{}) }) |wrong| {
        try testing.expectError(error.InvalidSelector, wrong.click(long));
        try testing.expectError(error.InvalidSelector, wrong.count());
    }
    try stand.expectProblem("getByText(\" \"): the text is empty");
    try testing.expectError(error.ElementNotFound, page.locator("li").nth(3).click(short));
    try testing.expectEqualStrings("click locator(\"li\").nth(3): there are only 3 matches", page.problem());
    // A page that changed its built-ins does not get in the way.
    try stand.expectJson("Array.prototype.filter = Element.prototype.querySelectorAll = JSON.stringify = requestAnimationFrame = null, 0", "0");
    try page.locator("#deep").click(long);
}

var id_buffer: [32]u8 = undefined;

test "a click waits until a person could do it" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    const overlay = "<button id=go>go</button><div id=overlay style='position:fixed;inset:0'></div>";
    for ([_][2][]const u8{
        .{ "", "setTimeout(() => document.body.insertAdjacentHTML('beforeend', '<button id=go>go</button>'), 120)" },
        .{ "<button id=go disabled>go</button>", "setTimeout(() => $('go').disabled = false, 120)" },
        .{ "<button id=go hidden>go</button>", "setTimeout(() => $('go').hidden = false, 120)" },
        .{ "<fieldset disabled id=set><button id=go>go</button></fieldset>", "setTimeout(() => $('set').disabled = false, 120)" },
        .{ "<div aria-disabled=true id=set><button id=go>go</button></div>", "setTimeout(() => $('set').ariaDisabled = 'false', 120); $('go').onclick = () => { if ($('set').ariaDisabled === 'true') log.push('early') }" },
        .{ "<button id=go style='position:absolute;left:0;top:0'>go</button>", "const from = performance.now(); const step = () => { const t = Math.min((performance.now() - from) / 300, 1); $('go').style.left = t * 500 + 'px'; if (t < 1) requestAnimationFrame(step) }; step()" },
        .{ overlay, "setTimeout(() => $('overlay').remove(), 120)" },
        .{ "<div style='height:5000px'></div><button id=go>go</button><div style='height:5000px'></div>", "" },
        .{ "<div style='position:fixed;top:0;left:0;right:0;height:80%' id=bar></div><button id=go style='margin-top:3000px'>go</button><div style='height:5000px'></div>", "" },
        .{ "<div id=host></div>", "$('host').attachShadow({ mode: 'open' }).innerHTML = '<button id=go>go</button>'" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try stand.show(case[0], case[1]);
        try page.locator("#go").click(long);
        try stand.expectJson("log", "[\"go\"]");
    }
    for ([_]struct { []const u8, []const u8 }{
        .{ overlay, "covered by <div id=\"overlay\">" },
        .{ "<fieldset disabled><button id=go>go</button></fieldset>", "it is disabled" },
        .{ "<button id=go style='visibility:hidden'>go</button>", "it is not visible" },
        .{ "<div inert><button id=go>go</button></div>", "it is inert" },
        .{ "<style>@keyframes a { to { transform: translateX(400px) } } #go { animation: a 1s infinite alternate linear }</style><button id=go>go</button>", "it is moving" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try stand.show(case[0], "");
        try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
        try stand.expectProblem("click locator(\"#go\"): ");
        try stand.expectProblem(case[1]);
        try stand.expectJson("log", "[]");
    }
    // Its animation is always about to start.
    try stand.show("<button id=go>go</button>", "const a = $('go').animate({ translate: '400px' }, 1000); const hold = () => { a.pause(); a.currentTime = 0; a.play(); requestAnimationFrame(hold) }; hold()");
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    try stand.expectProblem("it is moving");
    try stand.expectJson("log", "[]");
    // One that a script moves in each frame never rests, however close to its place it stays.
    try stand.show("<button id=go style='position:absolute;width:200px;height:100px'>go</button>", "let turn = 0; const step = () => { $('go').style.left = turn++ % 2 + 'px'; requestAnimationFrame(step) }; step()");
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    try stand.expectProblem("it is moving");
    try stand.expectJson("log", "[]");
    // But the text of a field that moves goes into it all the same.
    try stand.show("<input id=go style='position:absolute'>", "let turn = 0; const step = () => { $('go').style.left = turn++ % 2 + 'px'; requestAnimationFrame(step) }; step()");
    try page.locator("#go").fill("text", long);
    try stand.expectJson("$('go').value", "\"text\"");
    // The mouse comes first, and what the page does about it.
    try stand.show("<button id=go style='position:absolute;left:0;top:0;width:200px;height:100px'>go</button>", "$('go').addEventListener('pointerenter', () => { $('go').disabled = true; setTimeout(() => $('go').disabled = false, 100) }, { once: true })");
    try page.locator("#go").click(long);
    try stand.expectJson("log", "[\"go\"]");
    // The label of a control stands for it, but not what else is in that label.
    try stand.show("<label id=label><input type=checkbox id=box style='position:absolute;width:80px;height:20px;left:0;top:0'><span id=face style='position:absolute;width:80px;height:20px;left:0;top:0'>on</span></label>", "");
    try page.locator("#box").click(long);
    try stand.expectJson("$('box').checked", "true");
    // Frames of an animation can stop.
    try stand.show("<button id=go>go</button>", "");
    try page.locator("#go").click(.{ .timeout_ms = 0 });
    try stand.expectJson("log", "[\"go\"]");
}

test "a press never lands on something else" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    // The mouse moves between the check and the press. Chrome also moves it by itself after a
    // new layout, but only while the guard is there it has a style of its own.
    const between = "window.between = (change) => { let isDone = false; addEventListener('pointermove', () => { if (isDone || document.adoptedStyleSheets.length === 0) return; isDone = true; change() }) };";
    const buttons = "<style>button, iframe, #trap { position: absolute; left: 0; top: 0; width: 200px; height: 100px; border: 0 }</style><button id=go>go</button><div id=shade></div>";
    const swap = between ++ "$('shade').attachShadow({ mode: 'open' }); window.seen = []; for (const name of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'focusin']) document.addEventListener(name, (event) => seen.push(name + ':' + event.target.id), true);" ++
        "between(() => { CHANGE })";
    const good = "[\"pointerdown:go\",\"mousedown:go\",\"focusin:go\",\"pointerup:go\",\"mouseup:go\"]";
    for ([_][]const u8{
        // Replaced by a new one, with something else in between.
        "$('go').outerHTML = '<button id=trap>no</button>'; setTimeout(() => { $('trap').remove(); document.body.insertAdjacentHTML('beforeend', '<button id=go>go</button>') }, 100)",
        // Replaced in place by one that looks the same.
        "$('go').outerHTML = '<button id=go>go</button>'",
        // Moved away from above another one.
        "$('go').insertAdjacentHTML('beforebegin', '<button id=trap>no</button>'); $('go').style.left = '300px'",
        // Covered for a while.
        "document.body.insertAdjacentHTML('beforeend', '<div id=trap></div>'); setTimeout(() => $('trap').remove(), 100)",
        "document.body.insertAdjacentHTML('beforeend', '<iframe id=trap></iframe>'); $('trap').contentWindow.onpointerdown = () => log.push('frame'); setTimeout(() => $('trap').remove(), 300)",
        "$('go').disabled = true; setTimeout(() => $('go').disabled = false, 100)",
        // A frame in a shadow root that had none.
        "$('shade').shadowRoot.innerHTML = '<iframe style=\"position:absolute;left:0;top:0;width:200px;height:100px;border:0\"></iframe>'; $('shade').shadowRoot.firstChild.contentWindow.onpointerdown = () => log.push('frame'); setTimeout(() => { $('shade').shadowRoot.innerHTML = '' }, 300)",
    }) |change| {
        errdefer std.debug.print("{s}\n", .{change});
        const script = try std.mem.replaceOwned(u8, testing.allocator, swap, "CHANGE", change);
        defer testing.allocator.free(script);
        try stand.show(buttons, script);
        try page.locator("#go").click(long);
        try stand.expectJson("log", "[\"go\"]");
        try stand.expectJson("seen", good);
        // Nothing stays behind that could stop the next one.
        try page.clickPoint(if (std.mem.find(u8, change, "300px") != null) 400 else 100, 50);
        try stand.expectJson("log", "[\"go\",\"go\"]");
        try stand.expectJson("document.adoptedStyleSheets.length", "0");
    }

    // Covered for good: nothing at all is clicked.
    try stand.show(buttons, between ++ "between(() => document.body.insertAdjacentHTML('beforeend', '<button id=trap>no</button>'))");
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    // The first time can have ended with the press that was stopped.
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    try stand.expectProblem("covered by <button id=\"trap\">");
    try stand.expectJson("[log, document.activeElement.localName]", "[[],\"body\"]");

    // A frame that insists on the mouse gets it, but nobody says that this was the button.
    try stand.show(buttons, between ++ "between(() => document.body.insertAdjacentHTML('beforeend', '<iframe id=trap style=\"pointer-events:auto!important\"></iframe>'))");
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    // The first time can have ended with the press that was stopped.
    try testing.expectError(error.ElementNotClickable, page.locator("#go").click(short));
    try stand.expectProblem("covered by <iframe id=\"trap\">");

    // Another document has the same place, and a button there. It gets a release alone, and
    // then the press.
    var slow: SlowReader = .{ .server = stand.server, .has_release = true };
    try stand.show(buttons, between ++ "between(() => { location.href = '/second.html'; console.log('moved'); const until = performance.now() + 50; while (performance.now() < until); })");
    try page.addObserver(.{ .context = &slow, .onEvent = SlowReader.onEvent });
    defer page.removeObserver(&slow);
    // It depends on the time that is left whether the new page is looked at as well.
    if (page.locator("#go").click(short)) return error.TestUnexpectedResult else |err| {
        if (err != error.ElementNotFound and err != error.ElementNotClickable) return err;
    }
    try testing.expect(slow.count <= 1);
    try expect.waitForUrl(page, "**/second.html", long);
    try stand.expectJson("[location.pathname, sessionStorage.length]", "[\"/second.html\",0]");
    try page.clickPoint(100, 50);
    try stand.expectJson("sessionStorage.click", "\"other\"");

    // The page's own clicks, and presses elsewhere, are not those of the guard.
    try stand.show(buttons ++ "<button id=far style='left:400px'>far</button>", between ++ "between(() => { $('far').click(); $('go').outerHTML = '<button id=go>go</button>' })");
    try page.locator("#go").click(long);
    try stand.expectJson("log", "[\"far?\",\"go\"]");
}

test "the end of a press does not land on the next page" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    var slow: SlowReader = .{ .server = stand.server };
    try stand.show("<button id=go>go</button>", "$('go').onkeydown = () => { location.href = '/second.html'; console.log('down'); const until = performance.now() + 50; while (performance.now() < until); }");
    try page.addObserver(.{ .context = &slow, .onEvent = SlowReader.onEvent });
    defer page.removeObserver(&slow);
    // The press was done, whatever happened to its end.
    try page.locator("#go").press("Enter", long);
    try testing.expect(slow.count <= 1);
    try stand.expectJson("[location.pathname, sessionStorage.length]", "[\"/second.html\",0]");
    // The focus takes the page away, and the key comes when the next one is there.
    for ([_]bool{ true, false }) |is_key| {
        try stand.show("<input id=go>", "$('go').onfocus = () => { location.href = '/second.html'; console.log('focus') }");
        try stand.expectJson("sessionStorage.clear()", "null");
        slow.count = 0;
        stand.server.clearRequests();
        const field = page.locator("#go");
        // It depends on the time that is left whether the new page is looked at as well.
        if (if (is_key) field.press("a", short) else field.fill("a", short)) return error.TestUnexpectedResult else |err| {
            if (err != error.ElementNotFound and err != error.ElementNotReady) return err;
        }
        try testing.expect(slow.count <= 1);
        try stand.expectJson("[location.pathname, sessionStorage.length]", "[\"/second.html\",0]");
    }
}

/// Does not go on after the page wrote to its console until it has had time to leave.
const SlowReader = struct {
    server: *loupe.Server,
    /// Can stay 0 on a busy machine: Chrome loses what a page writes to its console right
    /// before it goes.
    count: usize = 0,
    has_release: bool = false,

    fn onEvent(context: *anyopaque, page: *loupe.Page, method: []const u8, _: ?std.json.Value) anyerror!void {
        const self: *SlowReader = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, method, "Runtime.consoleAPICalled")) return;
        self.count += 1;
        for (0..200) |_| {
            if (self.server.requestCount("/second.html") > 0) break;
            try testing.io.sleep(.fromMilliseconds(25), .awake);
        }
        try testing.io.sleep(.fromMilliseconds(500), .awake);
        if (self.has_release) try page.post("Input.dispatchMouseEvent", .{ .type = "mouseReleased", .x = 100, .y = 50, .button = "left", .clickCount = 1 });
    }
};

/// The node that an expression gives, for `locatorForNode`.
fn nodeOf(page: *loupe.Page, expression: []const u8) !loupe.Locator {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const member = loupe.connection.member;
    const found = try page.call(arena, "Runtime.evaluate", .{ .expression = expression });
    const described = try page.call(arena, "DOM.describeNode", .{ .objectId = loupe.connection.string(member(member(found, "result"), "objectId")).? });
    return page.locatorForNode(loupe.connection.integer(member(member(described, "node"), "backendNodeId")).?);
}

test "a locator for a node means that one and no other" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show("<button>one</button><button id=two>two</button><input value=a><input id=b value=b><input type=checkbox><input type=checkbox id=c><select id=s><option>x<option>y</select><div id=host></div>text", "$('host').attachShadow({ mode: 'open' }).innerHTML = '<button id=deep>deep</button>'; window.before = document.documentElement.outerHTML");
    const two = try nodeOf(page, "$('two')");
    try two.click(long);
    try (try nodeOf(page, "$('host').shadowRoot.firstChild")).click(long);
    try stand.expectJson("log", "[\"two\",\"deep\"]");
    const field = try nodeOf(page, "$('b')");
    try field.fill("new", long);
    try field.press("End", long);
    try field.press("!", long);
    const value = try field.inputValue(testing.allocator, short);
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("new!", value);
    const box = try nodeOf(page, "$('c')");
    try box.check(long);
    try stand.expectJson("[...document.querySelectorAll('[type=checkbox]')].map((box) => box.checked)", "[false,true]");
    try box.uncheck(long);
    try (try nodeOf(page, "$('s')")).selectOption(&.{"y"}, long);
    try stand.expectJson("$('s').value", "\"y\"");
    const text = try two.textContent(testing.allocator, short);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("two", text);
    try testing.expect(try two.isVisible());
    try testing.expectEqual(1, try two.count());
    try two.waitFor(.visible, short);
    try expect.expectText(two, .{ .exact = "two" }, short);
    try testing.expectError(error.WrongElement, two.fill("x", long));
    try testing.expectError(error.WrongElement, (try nodeOf(page, "document.body.lastChild")).click(long));
    try stand.expectProblem("#text is not an element");
    // Looking at them leaves nothing in the page.
    try stand.expectJson("document.documentElement.outerHTML === before", "true");
    try testing.expectEqual(0, page.failedPosts());

    // Gone, with one in its place that looks the same.
    try stand.expectJson("$('two').outerHTML = '<button id=two>two</button>'; log.length = 0", "0");
    try expectStale(two);
    try stand.expectProblem("click locatorForNode(");
    try stand.expectProblem("): it was removed from the page");
    try stand.expectJson("log", "[]");
    // It never was there, or cannot be.
    for ([_]i64{ 0, -1, 2_000_000_000, std.math.maxInt(i64), std.math.minInt(i64) }) |id| try expectStale(page.locatorForNode(id));
    // Of a frame, and of an earlier document.
    try stand.show("<iframe id=frame srcdoc='<button>in</button>'></iframe><button id=two>two</button>", "");
    try expectStale(box);
    try page.waitForFunction("$('frame').contentDocument.querySelector('button')", 10_000);
    try expectStale(try nodeOf(page, "$('frame').contentDocument.querySelector('button')"));
    try stand.expectJson("log", "[]");

    // It leaves while something waits for it.
    try stand.show("<button id=go disabled>go</button>", "setTimeout(() => { $('go').outerHTML = '<button id=go>go</button>' }, 100)");
    const waiting = try nodeOf(page, "$('go')");
    try testing.expectError(error.StaleNode, waiting.click(long));
    try stand.show("<button id=go>go</button>", "setTimeout(() => $('go').remove(), 100)");
    try (try nodeOf(page, "$('go')")).waitFor(.detached, long);

    // It leaves between the check and the press, for one that looks the same, or with the
    // whole document. What is there then is not pressed.
    const between = "let isDone = false; addEventListener('pointermove', () => { if (isDone || document.adoptedStyleSheets.length === 0) return; isDone = true; CHANGE })";
    for ([_][]const u8{
        "$('go').outerHTML = '<button id=go>go</button>'",
        "location.href = '/second.html'; const until = performance.now() + 50; while (performance.now() < until);",
    }) |change| for ([_]loupe.locator.WaitOptions{ long, .{ .timeout_ms = 0 } }) |options| {
        errdefer std.debug.print("{s}\n", .{change});
        const script = try std.mem.replaceOwned(u8, testing.allocator, between, "CHANGE", change);
        defer testing.allocator.free(script);
        try stand.show("<style>button { width: 200px; height: 100px }</style><button id=go>go</button>", script);
        try testing.expectError(error.StaleNode, (try nodeOf(page, "$('go')")).click(options));
        try stand.expectJson("window.log ?? []", "[]");
    };
    // An action that takes the page away was done.
    try stand.show("<a id=go href=second.html>go</a>", "");
    try (try nodeOf(page, "$('go')")).click(long);
    try expect.waitForUrl(page, "**/second.html", long);
    try stand.show("<select id=go><option>x<option>y</select>", "$('go').onchange = () => { location.href = '/second.html' }");
    try (try nodeOf(page, "$('go')")).selectOption(&.{"y"}, long);
    try expect.waitForUrl(page, "**/second.html", long);
}

/// That everything fails, although there is a lot of time, but for waiting until it has gone.
fn expectStale(node: loupe.Locator) !void {
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.StaleNode, node.fill("x", long));
    try testing.expectError(error.StaleNode, node.press("a", long));
    try testing.expectError(error.StaleNode, node.check(long));
    try testing.expectError(error.StaleNode, node.selectOption(&.{"x"}, long));
    try testing.expectError(error.StaleNode, node.textContent(testing.allocator, long));
    try testing.expectError(error.StaleNode, node.inputValue(testing.allocator, long));
    try testing.expectError(error.StaleNode, node.isVisible());
    try testing.expectError(error.StaleNode, node.count());
    try testing.expectError(error.StaleNode, node.waitFor(.attached, long));
    try testing.expectError(error.StaleNode, expect.expectVisible(node, long));
    try testing.expectError(error.StaleNode, expect.expectText(node, .{ .exact = "two" }, long));
    try node.waitFor(.detached, long);
    try expect.expectHidden(node, long);
    try testing.expectError(error.StaleNode, node.click(long));
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < long.timeout_ms.? / 2);
}

/// Changes the page at the last look, and then says what the element should be like.
const LastLook = struct {
    page: *loupe.Page,
    script: []const u8,
    expected: loupe.locator.Expected,
    count: usize = 0,

    fn check(self: *LastLook) loupe.locator.Check {
        return .{ .context = self, .look = look };
    }

    fn look(context: *anyopaque, _: Allocator) anyerror!loupe.locator.Expected {
        const self: *LastLook = @ptrCast(@alignCast(context));
        self.count += 1;
        testing.allocator.free(try self.page.evalJson(self.script));
        return self.expected;
    }
};

test "the rest of a press is stopped when its element is replaced" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    const label = "<style>#box, #face { position: absolute; left: 0; top: 0; width: 80px; height: 20px } #label { display: block; width: 80px; height: 20px }</style><label id=label><input type=checkbox id=box><span id=face>on</span></label><input type=checkbox id=far>";
    const button = "<style>button { position: absolute; left: 0; top: 0; width: 200px; height: 100px }</style><button id=go>go</button>";
    const swap = "$('box').replaceWith($('box').cloneNode(true))";
    const Case = struct { html: []const u8, script: []const u8, node: []const u8 = "$('go')", key: ?[]const u8 = null };
    for ([_]Case{
        .{ .html = label, .script = "$('face').onpointerdown = () => { " ++ swap ++ " }", .node = "$('box')" },
        .{ .html = label, .script = "$('face').onmouseup = () => { " ++ swap ++ " }", .node = "$('box')" },
        // Between the click on the label and the one that this makes on its box.
        .{ .html = label, .script = "$('face').onclick = () => { " ++ swap ++ " }", .node = "$('box')" },
        .{ .html = label, .script = "$('face').onpointerdown = () => { $('label').htmlFor = 'far' }", .node = "$('box')" },
        .{ .html = label, .script = "$('face').onpointerdown = () => { $('label').htmlFor = 'far' }", .node = "$('label')" },
        .{ .html = button, .script = "$('go').onpointerdown = () => { $('go').outerHTML = '<button id=go>go</button>' }" },
        .{ .html = button, .script = "$('go').onmousedown = () => $('go').remove()" },
        .{ .html = button, .script = "$('go').onpointerdown = () => document.body.insertAdjacentHTML('beforeend', '<button id=trap>no</button>')" },
        .{ .html = button, .script = "$('go').onkeydown = () => { $('go').outerHTML = '<button id=go>go</button>'; $('go').focus() }", .key = "Enter" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.script});
        try stand.show(case.html, case.script);
        const node = try nodeOf(page, case.node);
        try testing.expectError(error.PressInterrupted, if (case.key) |key| node.press(key, long) else node.click(long));
        try stand.expectProblem("the rest of the press was stopped");
        try stand.expectJson("[log.filter((id) => id !== 'face'), [...document.querySelectorAll('input')].some((box) => box.checked)]", "[[],false]");
        // Nothing stays behind that could stop the next one.
        try stand.expectJson("document.body.insertAdjacentHTML('beforeend', '<button id=next style=\"left:300px;position:absolute\">x</button>'), log.length = 0", "0");
        try page.locator("#next").click(long);
        try stand.expectJson("log", "[\"next\"]");
    }

    // For a selector the new one is as good, and what a click itself does is not in its way.
    try stand.show(button, "$('go').onpointerdown = () => { $('go').outerHTML = '<button id=go>go</button>' }");
    try page.locator("#go").click(long);
    try stand.show(button, "$('go').onclick = () => $('go').remove()");
    try (try nodeOf(page, "$('go')")).click(long);
    try stand.expectJson("log", "[\"go\"]");
    try stand.show(label, "");
    try (try nodeOf(page, "$('box')")).check(long);
    try stand.expectJson("$('box').checked", "true");
    // Something without a meaning of its own may come under the mouse, and keys may go on.
    try stand.show(button, "$('go').onpointerdown = () => document.body.insertAdjacentHTML('beforeend', '<div style=\"position:fixed;inset:0\"></div>')");
    try (try nodeOf(page, "$('go')")).click(long);
    try stand.show("<input id=go><input id=b>", "$('go').onkeydown = (event) => { event.preventDefault(); $('go').remove(); $('b').focus() }");
    try (try nodeOf(page, "$('go')")).press("Enter", long);
}

test "a label stands for a control only while it is for that one" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    const Action = enum { check, uncheck, fill, press, select };
    const Case = struct { action: Action, controls: []const u8, on: []const u8, before: []const u8, after: []const u8 };
    // Before the press the mouse moves, but only a style of its own says that it is on its way.
    const moved = "let isDone = false; addEventListener('pointermove', () => { if (isDone || document.adoptedStyleSheets.length === 0) return; isDone = true; CHANGE })";
    const focused = "$('a').addEventListener('focus', () => { CHANGE }, { once: true })";
    const cases = [_]Case{
        .{ .action = .check, .controls = "<input type=checkbox id=a><input type=checkbox id=b>", .on = moved, .before = "[false,false]", .after = "[false,true]" },
        .{ .action = .uncheck, .controls = "<input type=checkbox id=a checked><input type=checkbox id=b checked>", .on = moved, .before = "[true,true]", .after = "[true,false]" },
        .{ .action = .fill, .controls = "<input id=a><input id=b>", .on = focused, .before = "[\"\",\"\"]", .after = "[\"\",\"y\"]" },
        .{ .action = .fill, .controls = "<input type=range max=9 value=1 id=a><input type=range max=9 value=1 id=b>", .on = focused, .before = "[\"1\",\"1\"]", .after = "[\"1\",\"7\"]" },
        .{ .action = .press, .controls = "<input id=a><input id=b>", .on = focused, .before = "[\"\",\"\"]", .after = "[\"\",\"y\"]" },
        .{ .action = .select, .controls = "<select id=a><option>x<option>y</select><select id=b><option>x<option>y</select>", .on = focused, .before = "[\"x\",\"x\"]", .after = "[\"x\",\"y\"]" },
    };
    const values = "[$('a'), $('b')].map((own) => own.type === 'checkbox' ? own.checked : own.value)";
    const act = struct {
        fn act(label: loupe.Locator, case: Case) !void {
            return switch (case.action) {
                .check => label.check(long),
                .uncheck => label.uncheck(long),
                .fill => label.fill(if (std.mem.find(u8, case.controls, "range") == null) "y" else "7", long),
                .press => label.press("y", long),
                .select => label.selectOption(&.{"y"}, long),
            };
        }
    }.act;
    for (cases) |case| for ([_]bool{ false, true }) |is_removed| {
        errdefer std.debug.print("{t}, removed: {}\n", .{ case.action, is_removed });
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<label id=label for=a>name</label>", case.controls });
        defer testing.allocator.free(html);
        const script = try std.mem.replaceOwned(u8, testing.allocator, case.on, "CHANGE", if (is_removed) "$('label').remove()" else "$('label').htmlFor = 'b'");
        defer testing.allocator.free(script);
        try stand.show(html, script);
        const label = try nodeOf(page, "$('label')");
        if (is_removed) {
            try testing.expectError(error.StaleNode, act(label, case));
            try stand.expectJson(values, case.before);
        } else {
            // It is for the other one now, which is tried next.
            try act(label, case);
            try stand.expectJson(values, case.after);
        }
    };

    // Once the press has begun, the rest of it is stopped.
    for ([_]struct { Case, []const u8 }{ .{ cases[0], "pointerdown" }, .{ cases[0], "mouseup" }, .{ cases[4], "keydown" } }) |own| for ([_][]const u8{ "htmlFor = 'b'", "remove()" }) |change| {
        const case, const event = own;
        errdefer std.debug.print("{t}, {s}, {s}\n", .{ case.action, event, change });
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<label id=label for=a>name</label>", case.controls });
        defer testing.allocator.free(html);
        const script = try std.fmt.allocPrint(testing.allocator, "$('a').on{s} = () => {{ $('label').{s} }}", .{ event, change });
        defer testing.allocator.free(script);
        try stand.show(html, script);
        try testing.expectError(error.PressInterrupted, act(try nodeOf(page, "$('label')"), case));
        try stand.expectJson(values, case.before);
    };
}

test "an element is pressed only as it was at the last look" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    const now: loupe.locator.WaitOptions = .{ .timeout_ms = 0 };
    const link = "<a id=go href='#one' aria-expanded=false>go</a>";
    const href: loupe.locator.Expected = .{ .attributes = &.{ .{ .name = "href", .value = "#one" }, .{ .name = "title", .value = null } }, .states = &.{.{ .name = "aria-expanded", .value = "false" }} };
    const box: loupe.locator.Expected = .{ .checked = false };
    const Case = struct { html: []const u8, script: []const u8 = "", look: []const u8 = "0", expected: loupe.locator.Expected, action: enum { click, press, fill, select } = .click, failure: ?anyerror = null };
    for ([_]Case{
        .{ .html = link, .expected = href },
        .{ .html = link, .look = "$('go').setAttribute('href', '#two')", .expected = href, .failure = error.ElementNotClickable },
        .{ .html = link, .look = "$('go').title = 'x'", .expected = href, .failure = error.ElementNotClickable },
        .{ .html = link, .look = "$('go').ariaExpanded = 'true'", .expected = href, .failure = error.ElementNotClickable },
        .{ .html = link, .script = "$('go').onpointerdown = () => $('go').setAttribute('href', '#two')", .expected = href, .failure = error.PressInterrupted },
        // That is what the press did.
        .{ .html = link, .script = "$('go').onpointerdown = () => { $('go').ariaExpanded = 'true' }", .expected = href },
        .{ .html = link, .look = "$('go').setAttribute('href', '#two')", .expected = href, .action = .press, .failure = error.ElementNotReady },
        .{ .html = link, .script = "$('go').onfocus = () => $('go').setAttribute('href', '#two')", .expected = href, .action = .press, .failure = error.ElementNotReady },
        .{ .html = link, .script = "$('go').onkeydown = () => $('go').setAttribute('href', '#two')", .expected = href, .action = .press, .failure = error.PressInterrupted },
        .{ .html = link, .expected = href, .action = .press },
        .{ .html = "<input type=checkbox id=go>", .expected = box },
        .{ .html = "<input type=checkbox id=go>", .look = "$('go').checked = true", .expected = box, .failure = error.ElementNotClickable },
        .{ .html = "<input type=checkbox id=go>", .script = "$('go').onmouseup = () => { $('go').checked = true }", .expected = box, .failure = error.PressInterrupted },
        .{ .html = "<input type=radio id=go>", .expected = box },
        .{ .html = "<input id=go type=text>", .look = "$('go').type = 'password'", .expected = .{ .attributes = &.{.{ .name = "type", .value = "text" }} }, .action = .fill, .failure = error.ElementNotReady },
        .{ .html = "<select id=go name=a><option>x<option>y</select>", .look = "$('go').name = 'b'", .expected = .{ .attributes = &.{.{ .name = "name", .value = "a" }} }, .action = .select, .failure = error.ElementNotReady },
        .{ .html = "<select id=go name=a><option>x<option>y</select>", .expected = .{ .attributes = &.{.{ .name = "name", .value = "a" }} }, .action = .select },
    }) |case| {
        errdefer std.debug.print("{t} {s} {s} {s}\n", .{ case.action, case.html, case.script, case.look });
        try stand.show(case.html, case.script);
        const before = try page.evalJson("[location.hash, $('go').checked, $('go').value]");
        defer testing.allocator.free(before);
        var last_look: LastLook = .{ .page = page, .script = case.look, .expected = case.expected };
        const options: loupe.locator.WaitOptions = .{ .timeout_ms = now.timeout_ms, .check = last_look.check() };
        const node = try nodeOf(page, "$('go')");
        const result = switch (case.action) {
            .click => node.click(options),
            .press => node.press("Enter", options),
            .fill => node.fill("x", options),
            .select => node.selectOption(&.{"y"}, options),
        };
        try testing.expect(last_look.count > 0);
        if (case.failure) |failure| {
            try testing.expectError(failure, result);
            const after = try page.evalJson("[location.hash, $('go').checked, $('go').value]");
            defer testing.allocator.free(after);
            if (case.look.len == 1 and std.mem.find(u8, case.html, "checkbox") == null) try testing.expectEqualStrings(before, after);
            try stand.expectJson("log", "[]");
        } else try result;
    }

    // What the last look says is what the action fails with.
    const Refusal = struct {
        fn look(_: *anyopaque, _: Allocator) anyerror!loupe.locator.Expected {
            return error.TestRefusal;
        }
    };
    try stand.show(link, "");
    for ([_]bool{ true, false }) |is_mouse| {
        const node = try nodeOf(page, "$('go')");
        const options: loupe.locator.WaitOptions = .{ .check = .{ .context = page, .look = Refusal.look } };
        try testing.expectError(error.TestRefusal, if (is_mouse) node.click(options) else node.press("Enter", options));
    }
    try page.clickPoint(5, 5);
    try stand.expectJson("[location.hash, log]", "[\"#one\",[\"go\"]]");
}

test "a node is not mistaken for one of another document that has its number" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show("<button id=go>go</button>", "");
    const own = try nodeOf(page, "$('go')");
    const id = own.selector.node.id;
    try testing.expectError(error.StaleNode, page.locatorForNodeOf(id, "0123456789ABCDEF0123456789ABCDEF").click(long));
    try stand.expectProblem("the page went on to another document");
    try stand.expectJson("log", "[]");

    // Another site has a process of its own, which counts from the start again.
    const url = try std.fmt.allocPrint(testing.allocator, "http://localhost:{d}/", .{stand.server.port});
    defer testing.allocator.free(url);
    try page.navigate(url);
    try stand.expectJson("for (let i = 0; i < 500; i++) document.body.append(document.createElement('button')); 0", "0");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try page.call(arena, "DOMSnapshot.captureSnapshot", .{ .computedStyles = &[0][]const u8{} });
    _ = try page.call(arena, "DOM.describeNode", .{ .backendNodeId = id });
    try expectStale(own);
    try stand.expectJson("log", "[]");
}

test "what finds the elements is put once into each document" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const evaluate = loupe.locator.evaluate;
    const sites = [_][]const u8{ "127.0.0.1", "127.0.0.1", "localhost", "127.0.0.1" };
    for (sites, 0..) |site, index| {
        errdefer std.debug.print("document {d}\n", .{index});
        // Another site can be in another process, which gives its worlds the same numbers.
        const url = try std.fmt.allocPrint(arena, "http://{s}:{d}/?{d}", .{ site, stand.server.port, index });
        const last = page.world;
        try page.navigate(url);
        try stand.expectJson("document.body.insertAdjacentHTML('beforeend', '<button id=go>go</button><input id=field>'); 0", "0");
        const button = page.locator("#go");
        const node = try nodeOf(page, "document.getElementById('go')");
        // As when nobody has heard yet that the last one has gone.
        const next = page.world;
        page.world = last;
        try testing.expectEqual(1, try if (index == 1) node.count() else button.count());
        if (page.world == null) page.world = next;
        if (index == 1) try node.click(long) else try button.click(long);
        const wait: loupe.locator.Wait = .init(page, .{});
        try testing.expectEqualStrings("undefined", (try evaluate(page, arena, wait, "typeof loupeAsk.mark")).string);
        _ = try evaluate(page, arena, wait, "loupeAsk.mark = 1");
        try button.click(long);
        try node.click(long);
        try page.locator("#field").fill("a", long);
        try page.locator("#field").press("b", long);
        try testing.expectEqual(1, loupe.connection.integer(try evaluate(page, arena, wait, "loupeAsk.mark")));
        try stand.expectJson("[log.length, document.getElementById('field').value, typeof loupeAsk]", "[3,\"ab\",\"undefined\"]");
    }
    // The world can be there without it.
    _ = try evaluate(page, arena, .init(page, .{}), "delete globalThis.loupeAsk");
    try page.locator("#go").click(long);
    _ = try evaluate(page, arena, .init(page, .{}), "delete globalThis.loupeAsk");
    try (try nodeOf(page, "document.getElementById('go')")).click(long);
}

test "text goes into its field and nowhere else" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show(
        \\<input id=a value=old> <textarea id=b>old</textarea> <div id=c contenteditable>old <b>text</b></div> <input id=d type=date> <input id=e type=range max=10>
        \\<input id=f type=number value=3> <input id=g readonly value=fixed> <input id=h type=checkbox> <label for=a>Name</label> <input id=i type=color> <input id=j type=email value=a@b>
    , "window.events = []; for (const name of ['input', 'change']) addEventListener(name, (event) => events.push(name + ':' + event.target.id), true)");
    for ([_][2][]const u8{ .{ "a", "new 'é\"" }, .{ "b", "two\nlines" }, .{ "d", "2026-02-28" }, .{ "e", "7" }, .{ "f", "-1.5" }, .{ "i", "#00ff00" }, .{ "j", "c@d.test" }, .{ "a", "" }, .{ "f", "" }, .{ "d", "" } }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const field = page.locator(try std.mem.print(&id_buffer, "#{s}", .{case[0]}));
        try field.fill(case[1], long);
        const value = try field.inputValue(testing.allocator, short);
        defer testing.allocator.free(value);
        try testing.expectEqualStrings(case[1], value);
        try stand.expectJson("events.at(-1).slice(-2)", try std.mem.print(&id_buffer, "\":{s}\"", .{case[0]}));
    }
    try stand.expectJson("events.filter((event) => event.endsWith(':a') || event.endsWith(':d'))", "[\"input:a\",\"change:a\",\"input:d\",\"change:d\",\"input:a\",\"change:a\",\"input:d\",\"change:d\"]");
    try page.locator("#c").fill("all new", long);
    try stand.expectJson("$('c').textContent", "\"all new\"");
    try page.getByText("Name", .{}).fill("by label", long);
    try expect.expectValue(page.getByLabel("name", .{}), "by label", long);

    try testing.expectError(error.ElementNotReady, page.locator("#g").fill("x", short));
    try testing.expectEqualStrings("fill locator(\"#g\"): it is read-only", page.problem());
    try testing.expectError(error.WrongElement, page.locator("#h").fill("x", long));
    try testing.expectError(error.WrongElement, page.locator("label").inputValue(testing.allocator, long));
    for ([_][2][]const u8{ .{ "#d", "2026-02-30" }, .{ "#e", "11" }, .{ "#f", "many" }, .{ "#i", "green" } }) |case| try testing.expectError(error.InvalidValue, page.locator(case[0]).fill(case[1], long));
    try stand.expectJson("['d', 'e', 'f', 'i'].map((id) => $(id).value)", "[\"\",\"7\",\"\",\"#00ff00\"]");

    // The focus is taken away right before the text comes, once.
    try stand.show("<input id=a> <input id=b>", "$('a').addEventListener('focus', () => queueMicrotask(() => $('b').focus()), { once: true })");
    try page.locator("#a").fill("mine", long);
    try stand.expectJson("[$('a').value, $('b').value]", "[\"mine\",\"\"]");
    // And always.
    try stand.show("<input id=a> <input id=b>", "$('a').addEventListener('focus', () => queueMicrotask(() => $('b').focus()))");
    try testing.expectError(error.ElementNotReady, page.locator("#a").fill("mine", short));
    try stand.expectJson("[$('a').value, $('b').value]", "[\"\",\"\"]");

    // A field that does not let itself be changed, one that has a form of its own, and
    // one that does the work itself.
    try stand.show("<input id=a value=old> <input id=b> <div id=c contenteditable>old</div>", "$('a').onbeforeinput = (event) => event.preventDefault();" ++
        "$('b').oninput = () => { $('b').value = $('b').value.toUpperCase() }; $('c').onbeforeinput = (event) => { event.preventDefault(); $('c').textContent = '<' + event.data + '>' }");
    try testing.expectError(error.ElementNotReady, page.locator("#a").fill("new", short));
    try stand.expectProblem("it did not take the text");
    try testing.expectError(error.ElementNotReady, page.locator("#a").fill("", short));
    try page.locator("#b").fill("new", long);
    try page.locator("#c").fill("new", long);
    try stand.expectJson("[$('a').value, $('b').value, $('c').textContent]", "[\"old\",\"NEW\",\"<new>\"]");

    // An element that is replaced or locked because it has the focus, once.
    for ([_][2][]const u8{ .{ "date", "2026-02-28" }, .{ "color", "#00ff00" }, .{ "range", "7" }, .{ "text", "mine" } }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        for ([_][]const u8{ "const next = $('a').cloneNode(); $('a').replaceWith(next)", "$('a').readOnly = true; setTimeout(() => { $('a').readOnly = false }, 100)" }) |script| {
            const html = try std.fmt.allocPrint(testing.allocator, "<input id=a type={s}>", .{case[0]});
            defer testing.allocator.free(html);
            const all = try std.fmt.allocPrint(testing.allocator, "window.seen = []; $('a').addEventListener('focus', () => {{ {s} }}, {{ once: true }}); addEventListener('input', (event) => seen.push(event.target.isConnected && !event.target.readOnly))", .{script});
            defer testing.allocator.free(all);
            try stand.show(html, all);
            try page.locator("#a").fill(case[1], long);
            try expect.expectValue(page.locator("#a"), case[1], short);
            try stand.expectJson("seen", "[true]");
        }
    }

    // A part of an editor takes its own text, wherever the page moves the selection. Here
    // it does so once, then always, and then even after the last look at it.
    const editor = "<div contenteditable><p id=a>one</p><p id=b>two</p></div>";
    try stand.show(editor, "");
    for (0..2) |_| try page.locator("#b").fill("new ", long);
    try stand.expectJson("[$('a').textContent, $('b').textContent.trim()]", "[\"one\",\"new\"]");
    const move = "window.move = () => getSelection().selectAllChildren($('b')); ";
    try stand.show(editor, move ++ "$('a').parentNode.addEventListener('focus', () => setTimeout(move), { once: true }); window.count = 0;" ++
        "document.addEventListener('selectionchange', () => { if (count++ === 0) move() })");
    try page.locator("#a").fill("new", long);
    try stand.expectJson("[$('a').textContent, $('b').textContent]", "[\"new\",\"two\"]");
    try stand.show(editor, move ++ "document.addEventListener('selectionchange', move)");
    try testing.expectError(error.ElementNotReady, page.locator("#a").fill("new", short));
    try stand.expectProblem("the page changed right before the press");
    try stand.expectJson("[$('a').textContent, $('b').textContent]", "[\"one\",\"two\"]");
    try stand.show(editor, move ++ "$('a').parentNode.addEventListener('beforeinput', move)");
    try testing.expectError(error.ElementNotReady, page.locator("#a").fill("new", short));
    try stand.expectProblem("it did not take the text");
    // An editor that changes the text to what it was before has taken it, and so has one
    // that makes the element anew.
    try stand.show(editor, "$('a').parentNode.addEventListener('input', () => { $('a').textContent = 'one' })");
    try page.locator("#a").fill("ONE", long);
    try stand.show(editor, "$('a').parentNode.addEventListener('input', () => { const next = document.createElement('p'); next.id = 'a'; next.textContent = $('a').textContent.toUpperCase(); $('a').replaceWith(next) })");
    try page.locator("#a").fill("new", long);
    try stand.expectJson("[$('a').textContent, $('b').textContent]", "[\"NEW\",\"two\"]");

    // The page takes the selection away, but the text is not added to the old one.
    const collapse = "document.addEventListener('selectionchange', () => { if (window.count++ < limit) getSelection().collapse($('c'), 1) }); window.count = 0; const limit = ";
    for ([_][]const u8{ "new", "" }) |text| {
        try stand.show("<div id=c contenteditable>old</div>", collapse ++ "1");
        try page.locator("#c").fill(text, long);
        const value = try page.locator("#c").textContent(testing.allocator, long);
        defer testing.allocator.free(value);
        try testing.expectEqualStrings(text, value);
        try stand.show("<div id=c contenteditable>old</div>", collapse ++ "Infinity");
        try testing.expectError(error.ElementNotReady, page.locator("#c").fill(text, short));
        try stand.expectJson("$('c').textContent", "\"old\"");
    }
    // Also after a key: Chrome holds the events of the page back then until the next frame, but
    // not what we ask.
    for (0..20) |_| {
        try stand.show("<div id=c contenteditable>old</div><p id=a></p>", collapse ++ "Infinity; $('c').addEventListener('keyup', () => { $('a').textContent = 'new';" ++
            "requestAnimationFrame(() => { const end = performance.now() + 60; while (performance.now() < end); }) })");
        try page.locator("#c").press("ArrowLeft", long);
        try testing.expectError(error.ElementNotReady, page.locator("#c").fill("new", .{ .timeout_ms = 1 }));
        try stand.expectJson("$('c').textContent", "\"old\"");
    }
    // Neither are spaces that are shown, but those between the blocks of an editor are not.
    for ([_][]const u8{ "<div id=c contenteditable style='white-space:pre'>  </div>", "<div id=c contenteditable>&nbsp;&nbsp;</div>" }) |html| {
        try stand.show(html, collapse ++ "Infinity");
        try stand.expectJson("window.text = $('c').textContent, 0", "0");
        try testing.expectError(error.ElementNotReady, page.locator("#c").fill("x", short));
        try stand.expectJson("$('c').textContent === text", "true");
        try stand.show(html, "");
        try page.locator("#c").fill("x", long);
        try stand.expectJson("$('c').textContent", "\"x\"");
    }
    try stand.show("<div id=c contenteditable>\n  <p>old</p>\n  </div>", "document.addEventListener('selectionchange', () => { if (window.count++ === 0) getSelection().selectAllChildren($('c').querySelector('p')) }); window.count = 0");
    try page.locator("#c").fill("new", long);
    try stand.expectJson("$('c').textContent.trim()", "\"new\"");
    // In an empty one it can only be like that.
    try stand.show("<div id=c contenteditable style='height: 20px'></div>", "");
    try page.locator("#c").fill("new", long);
    try stand.expectJson("$('c').textContent", "\"new\"");

    // The focus leaves between a key that is held and the one that counts.
    try stand.show("<input id=a> <input id=b>", "$('a').addEventListener('keydown', () => $('b').focus(), { once: true })");
    try page.locator("#a").press("Shift+E", long);
    try stand.expectJson("[$('a').value, $('b').value]", "[\"E\",\"\"]");
    try stand.show("<input id=a value=mine> <input id=b value=other>", "$('a').addEventListener('keydown', () => { $('b').focus(); $('b').select() }, { once: true })");
    try page.locator("#a").fill("", long);
    try stand.expectJson("[$('a').value, $('b').value]", "[\"\",\"other\"]");
}

test "only a fill that replaces something waits for the page, and no other field gets the text" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const evaluate = loupe.locator.evaluate;
    try stand.show("<input id=a> <textarea id=b></textarea> <input id=n type=number> <div id=c contenteditable style='height: 20px'></div>", "");
    // The last is a number field that has a text, but no value.
    try page.locator("#n").press("e", long);
    try stand.expectJson("[$('n').value, $('n').validity.badInput]", "[\"\",true]");
    _ = try evaluate(page, arena, .init(page, .{}), "globalThis.waits = 0; const postTask = scheduler.postTask.bind(scheduler); scheduler.postTask = (...all) => { waits++; return postTask(...all) }; 0");
    for ([_]struct { []const u8, []const u8, i64 }{ .{ "#a", "1", 0 }, .{ "#b", "2", 0 }, .{ "#a", "3", 1 }, .{ "#b", "4", 2 }, .{ "#c", "5", 3 }, .{ "#c", "6", 4 }, .{ "#n", "7", 5 }, .{ "#a", "", 6 }, .{ "#a", "8", 6 } }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try page.locator(case[0]).fill(case[1], long);
        try testing.expectEqual(case[2], loupe.connection.integer(try evaluate(page, arena, .init(page, .{}), "waits")));
    }
    try stand.expectJson("[$('a').value, $('b').value, $('c').textContent, $('n').value]", "[\"8\",\"4\",\"6\",\"7\"]");

    const html = "<input id=key> <input id=a> <textarea id=b></textarea> <input id=trap>";
    // The page moves the focus on when it hears of the new selection, `limit` times. After a
    // key, Chrome holds that event back until the next frame.
    const move = "window.count = 0; document.addEventListener('selectionchange', () => { if (['a', 'b'].includes(document.activeElement.id) && count++ < limit) $('trap').focus() }); const limit = ";
    for (0..10) |_| for ([_][]const u8{ "#a", "#b" }) |field| {
        errdefer std.debug.print("{s}\n", .{field});
        const read = try std.fmt.allocPrint(testing.allocator, "[document.querySelector('{s}').value, $('trap').value]", .{field});
        defer testing.allocator.free(read);
        try stand.show(html, move ++ "1");
        try page.locator("#key").press("x", long);
        try page.locator(field).fill("mine", long);
        try stand.expectJson(read, "[\"mine\",\"\"]");
        // Without an end it depends on what comes first, but the text is where it was meant to
        // be, or nowhere.
        try stand.show(html, move ++ "Infinity");
        try page.locator("#key").press("x", long);
        const is_filled = if (page.locator(field).fill("mine", .{ .timeout_ms = 1 })) true else |err| switch (err) {
            error.ElementNotReady => false,
            else => |e| return e,
        };
        try stand.expectJson(read, if (is_filled) "[\"mine\",\"\"]" else "[\"\",\"\"]");
    };
}

/// Whether a color is red like the frame, white like the letters, or that of the element.
fn nameOf(picture: *const loupe.png.Picture, x: usize, y: usize) enum { red, white, green, other } {
    const color = picture.at(x, y);
    if (std.mem.eql(u8, &color, &.{ 0xd0, 0, 0x3c })) return .red;
    if (std.mem.eql(u8, &color, &.{ 0xff, 0xff, 0xff })) return .white;
    // Browsers may round colors a little on the way.
    return if (color[0] < 8 and color[1] > 247 and color[2] < 8) .green else .other;
}

fn takeFailure(page: *loupe.Page, options: loupe.failure.Options) !loupe.png.Picture {
    const bytes = try loupe.failure.screenshot(page, options);
    defer testing.allocator.free(bytes);
    return (try loupe.png.Picture.read(testing.allocator, bytes)).?;
}

test "a picture of a failure shows what was meant, and leaves the page alone" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    // Larger than the ones in the library, for machines that are busy.
    const limit = 30_000;
    for ([_]f64{ 1, 2, 1.5 }) |ratio| {
        errdefer std.debug.print("{d} device pixels\n", .{ratio});
        try page.setViewport(400, 300, ratio);
        try stand.show("<style>i { position: fixed; background: #0f0; width: 80px; height: 40px }</style><i id=a class=x style='left: 100px; top: 120px'></i>" ++
            "<i class=x style='left: 360px; top: 280px'></i><i id=far style='left: 900px; top: 0'></i>", "window.changes = 0;" ++
            "new MutationObserver((list) => { changes += list.length }).observe(document, { subtree: true, childList: true, attributes: true, characterData: true })");
        const at = struct {
            fn at(own_ratio: f64, value: f64) usize {
                return @round(value * own_ratio);
            }
        }.at;
        const line: usize = @max(2, at(ratio, 2));

        try testing.expectError(error.ElementNotClickable, page.locator("#far").click(.{ .timeout_ms = 100 }));
        const problem = try testing.allocator.dupe(u8, page.problem());
        defer testing.allocator.free(problem);
        const limit_before = page.timeout_ms;
        for ([_]struct { loupe.locator.Locator, bool, bool }{
            .{ page.locator("#a"), true, false },
            .{ page.locator(".x"), true, true },
            .{ page.locator(".x").last(), false, true },
            .{ page.locator("#far"), false, false },
            .{ page.locator("#none"), false, false },
            .{ page.locator("a["), false, false },
        }) |case| {
            errdefer std.debug.print("{f}\n", .{case[0]});
            var picture = try takeFailure(page, .{ .locator = case[0], .timeout_ms = limit });
            defer picture.deinit(testing.allocator);
            try testing.expectEqual(at(ratio, 400), picture.width);
            try testing.expectEqual(at(ratio, 300), picture.height);
            // On all sides of the element, right next to it.
            const left, const top, const right, const bottom = .{ at(ratio, 100), at(ratio, 120), at(ratio, 180), at(ratio, 160) };
            for ([_][2]usize{ .{ left - 1, top + 5 }, .{ left - line, bottom + line - 1 }, .{ right, top + 5 }, .{ left + 5, bottom }, .{ right - 5, bottom + line - 1 } }) |place| {
                try testing.expectEqual(case[1], nameOf(&picture, place[0], place[1]) == .red);
            }
            for ([_][2]usize{ .{ left, top }, .{ right - 1, bottom - 1 } }) |place| try testing.expectEqual(.green, nameOf(&picture, place[0], place[1]));
            // The other one ends with the picture, and so does its frame.
            try testing.expectEqual(case[2], nameOf(&picture, at(ratio, 360) - 1, at(ratio, 290)) == .red);
            try testing.expectEqual(case[2], nameOf(&picture, picture.width - 1, picture.height - 5) == .red);
            // Without a frame, the label is in the corner.
            try testing.expectEqual(!case[1] and !case[2], nameOf(&picture, 0, 0) == .red);
            // The label has letters, and stands on the first frame.
            const foot = if (case[1]) top - line else if (case[2]) at(ratio, 280) - line else at(ratio, 20);
            var letters: usize = 0;
            for (foot - at(ratio, 18)..foot) |y| for (0..picture.width) |x| {
                if (nameOf(&picture, x, y) == .white and x > 0 and nameOf(&picture, x - 1, y) == .red) letters += 1;
            };
            try testing.expect(letters > 20);
            try testing.expectEqualStrings(problem, page.problem());
            try testing.expectEqual(limit_before, page.timeout_ms);
        }
        try stand.expectJson("changes", "0");
    }

    // The smallest view that there is, with a reason that has no room.
    try page.setViewport(1, 1, 1);
    var picture = try takeFailure(page, .{ .locator = page.locator("body"), .reason = &@as([9000]u8, @splat('x')), .timeout_ms = limit });
    try testing.expectEqual(.red, nameOf(&picture, 0, 0));
    picture.deinit(testing.allocator);
    try page.setViewport(400, 300, 1);

    // A reason that is the problem of the page, which the locator changes.
    try stand.show("", "");
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]bool{ false, true }) |*png, is_borrowed| {
        try page.setProblem("why this went wrong");
        png.* = try loupe.failure.screenshot(page, .{ .locator = page.locator("a["), .reason = if (is_borrowed) page.problem() else "why this went wrong", .timeout_ms = limit });
        errdefer testing.allocator.free(png.*);
        try testing.expectEqualStrings("why this went wrong", page.problem());
    }
    defer for (pictures) |png| testing.allocator.free(png);
    try testing.expectEqualSlices(u8, pictures[0], pictures[1]);

    // What the page has lost is told, and not taken for a missing frame.
    try page.setProblem("why");
    page.session.events_dropped += 1;
    page.session.has_lost = true;
    try testing.expectError(error.EventsLost, loupe.failure.screenshot(page, .{ .locator = page.locator("#a"), .timeout_ms = limit }));
    try stand.expectProblem("events were dropped");

    // A page that does not answer, and one that is not there any more.
    try stand.show("", "setTimeout(() => { const end = performance.now() + 4000; while (performance.now() < end); }, 0)");
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try page.setProblem("why");
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    if (loupe.failure.screenshot(page, .{ .locator = page.locator("#a"), .timeout_ms = 400 })) |bytes| testing.allocator.free(bytes) else |err| try testing.expectEqual(error.Timeout, err);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 3_000);
    try testing.expectEqualStrings("why", page.problem());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.PageCrashed, page.call(arena_state.allocator(), "Page.crash", struct {}{}));
    try page.setProblem("why");
    try testing.expectError(error.PageCrashed, loupe.failure.screenshot(page, .{ .locator = page.locator("#a") }));
    try testing.expectEqualStrings("why", page.problem());
}

test "a navigation is waited for later, and is not taken for another one" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    // Takes connections and never says anything.
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try address.listen(testing.io, .{});
    defer silent.deinit(testing.io);
    const silent_url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/", .{silent.socket.address.getPort()});
    defer testing.allocator.free(silent_url);
    const target = try std.mem.concat(testing.allocator, u8, &.{ "/waits.html#", silent_url });
    defer testing.allocator.free(target);
    const waits_url = try stand.server.url(testing.allocator, target);
    defer testing.allocator.free(waits_url);
    const leave = "location.href = '/second.html'; 0";

    // Loaded in the end.
    var navigation = try page.startNavigation(waits_url);
    try testing.expectError(error.Timeout, page.waitForNavigation(navigation, .load, 500));
    try stand.expectProblem("the page is still loading");
    page.endRedirects();
    for ([_]u32{ 15_000, 0 }) |limit_ms| try page.waitForNavigation(navigation, .dom_content_loaded, limit_ms);
    try stand.expectJson("image.removeAttribute('src'), 0", "0");
    try page.waitForNavigation(navigation, .load, 15_000);
    try page.waitForNavigation(navigation, .load, 0);

    // It moves on by itself, and somebody else moves it on.
    try stand.goTo(page, "/");
    navigation = try page.startNavigation(waits_url);
    try testing.expectError(error.Timeout, page.waitForNavigation(navigation, .load, 500));
    try stand.expectJson(leave, "0");
    try page.waitForNavigation(navigation, .load, 15_000);
    try stand.expectJson("location.pathname", "\"/second.html\"");
    navigation = try page.startNavigation(waits_url);
    try testing.expectError(error.Timeout, page.waitForNavigation(navigation, .load, 500));
    page.endRedirects();
    try stand.expectJson(leave, "0");
    try expect.waitForUrl(page, "**/second.html", long);
    try testing.expectError(error.NavigationSuperseded, page.waitForNavigation(navigation, .load, 15_000));

    // The same before the server has said anything, and with another navigation.
    navigation = try page.startNavigation(silent_url);
    try testing.expectError(error.Timeout, page.waitForNavigation(navigation, .load, 300));
    try stand.expectProblem("the server has not answered yet");
    page.endRedirects();
    const url = try stand.server.url(testing.allocator, "/");
    defer testing.allocator.free(url);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // Until then Chrome holds the scripts for the page back.
    _ = try page.call(arena_state.allocator(), "Page.navigate", .{ .url = url });
    try testing.expectError(error.NavigationSuperseded, page.waitForNavigation(navigation, .load, 15_000));
    const older = navigation;
    navigation = try page.startNavigation(silent_url);
    try page.navigate(url);
    for ([_]loupe.Navigation{ older, navigation }) |own| try testing.expectError(error.NavigationSuperseded, page.waitForNavigation(own, .load, 15_000));
    navigation = try page.startNavigation("http://127.0.0.1:1/");
    for (0..2) |_| try testing.expectError(error.PageUnreachable, page.waitForNavigation(navigation, .load, 15_000));
}

test "all commands for one thing share its time" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    page.cutoff = loupe.websocket.milliseconds(testing.io, 700);
    var count: usize = 0;
    const failure = while (count < 20) : (count += 1) {
        testing.allocator.free(page.evalJson("new Promise((done) => setTimeout(done, 300, 1))") catch |err| break err);
    } else error.TestUnexpectedResult;
    try testing.expectEqual(error.Timeout, failure);
    try testing.expect(count < 3);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 3_000);
    // Not even one more is asked.
    try testing.expectError(error.Timeout, page.locator("body").count());
    try testing.expectError(error.Timeout, page.navigate("about:blank"));
    page.cutoff = .none;
    try testing.expectEqual(1, try page.locator("body").count());
}

test "keys, checkboxes and options" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show("<input id=a value=abc><input id=b><div id=c>c</div>", "window.keys = []; addEventListener('keydown', (event) => keys.push([event.key, event.code, event.ctrlKey, event.shiftKey]), true)");
    const field = page.locator("#a");
    try field.press("End", long);
    try field.press("d", long);
    try field.press("Shift+E", long);
    try stand.expectJson("[$('a').value, keys]", "[\"abcdE\",[[\"End\",\"End\",false,false],[\"d\",\"KeyD\",false,false],[\"Shift\",\"ShiftLeft\",false,true],[\"E\",\"KeyE\",false,true]]]");
    if (@import("builtin").os.tag != .macos) {
        try field.press("Control+A", long);
        try stand.expectJson("[$('a').selectionStart, $('a').selectionEnd, keys.at(-1)]", "[0,5,[\"a\",\"KeyA\",true,false]]");
        try field.press("x", long);
        try expect.expectValue(field, "x", long);
    }
    try field.press("Tab", long);
    try stand.expectJson("document.activeElement.id", "\"b\"");
    try testing.expectError(error.InvalidKey, field.press("Return", long));
    try testing.expectError(error.ElementNotReady, page.locator("#c").press("a", short));
    try page.locator("body").press("Escape", long);

    try stand.show(
        \\<input type=checkbox id=a> <input type=radio name=r id=b> <input type=radio name=r id=c checked> <div role=switch id=d aria-checked=false>x</div>
        \\<input type=checkbox id=e> <label for=a id=l>label</label>
    , "$('d').onclick = () => setTimeout(() => $('d').ariaChecked = 'true', 60); $('e').onclick = (event) => event.preventDefault()");
    for ([_][]const u8{ "#a", "#a", "#b", "#d", "#l" }) |selector| try page.locator(selector).check(long);
    try stand.expectJson("[$('a').checked, $('b').checked, $('c').checked, $('d').ariaChecked, log]", "[true,true,false,\"true\",[\"a\",\"b\",\"d\"]]");
    try page.locator("#a").uncheck(long);
    try stand.expectJson("$('a').checked", "false");
    try testing.expectError(error.WrongElement, page.locator("#b").uncheck(long));
    try testing.expectError(error.WrongElement, page.locator("body").check(long));
    try testing.expectError(error.StateNotReached, page.locator("#e").check(short));
    try stand.expectJson("log.filter((id) => id === 'e').length", "1");

    // Boxes that are replaced, that leave once they are on, and that take their time.
    try stand.show("<input type=checkbox id=a> <input type=checkbox id=b> <input type=checkbox id=c> <label id=d for=c>later</label>", "$('a').onclick = () => { $('a').outerHTML = '<input type=checkbox id=a>' };" ++
        "$('b').onchange = () => $('b').remove(); $('c').onclick = (event) => { event.preventDefault(); setTimeout(() => { $('c').checked = true }, 100) }");
    try testing.expectError(error.StateNotReached, page.locator("#a").check(short));
    try page.locator("#b").check(long);
    try page.locator("#d").check(long);
    try stand.expectJson("[$('a').checked, $('b'), $('c').checked]", "[false,null,true]");

    try stand.show(
        \\<select id=a><option value=1>One<option value=2>Two  words<option value=3 disabled>Three</select>
        \\<select id=b multiple><option selected>x<option>y<option>z</select>
    , "window.events = []; for (const name of ['input', 'change']) addEventListener(name, (event) => events.push(name + event.target.id)); setTimeout(() => $('a').add(new Option('Late', '4')), 120)");
    try page.locator("#a").selectOption(&.{"Two words"}, long);
    try page.locator("#a").selectOption(&.{"2"}, long);
    try stand.expectJson("[$('a').value, events]", "[\"2\",[\"inputa\",\"changea\"]]");
    try page.locator("#a").selectOption(&.{"4"}, long);
    try page.locator("#b").selectOption(&.{ "y", "z" }, long);
    try stand.expectJson("[$('a').value, ...$('b').selectedOptions].map((one) => one.value ?? one)", "[\"4\",\"y\",\"z\"]");
    try page.locator("#b").selectOption(&.{}, long);
    try stand.expectJson("$('b').selectedOptions.length", "0");
    try stand.expectJson("$('b').focus(), $('a').addEventListener('focus', () => $('a').add(new Option('First', '0'), 0), { once: true }), 0", "0");
    try page.locator("#a").selectOption(&.{"1"}, long);
    try stand.expectJson("$('a').value", "\"1\"");
    try page.locator("#a").selectOption(&.{"4"}, long);
    try testing.expectError(error.OptionNotFound, page.locator("#a").selectOption(&.{"none"}, short));
    try stand.expectProblem("there is no option 'none' in <select id=\"a\">");
    try testing.expectError(error.ElementNotReady, page.locator("#a").selectOption(&.{"3"}, short));
    try stand.expectProblem("the option '3' is disabled");
    try testing.expectError(error.InvalidValue, page.locator("#a").selectOption(&.{ "1", "2" }, long));
    try testing.expectError(error.WrongElement, page.locator("body").selectOption(&.{"1"}, long));
    try stand.expectJson("$('a').value", "\"4\"");
}

test "actions that leave the page, and waits that outlast it" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    const leave = "location.href = '/second.html'";
    for ([_][2][]const u8{
        .{ "<a id=go href='/second.html'>go</a>", "" },
        .{ "<button id=go>go</button>", "$('go').onpointerdown = () => { " ++ leave ++ " }" },
        .{ "<button id=go>go</button>", "$('go').onclick = () => { " ++ leave ++ " }" },
        // Leaves by itself, and the next page has it.
        .{ "", "setTimeout(() => { " ++ leave ++ " }, 60)" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try stand.show(case[0], case[1]);
        try stand.expectJson("sessionStorage.clear()", "null");
        try page.locator("#go, #other").click(long);
        try expect.waitForUrl(page, "**/second.html", long);
        try expect.expectVisible(page.getByRole("button", .{ .name = "go" }), long);
        try stand.expectJson("sessionStorage.click ?? null", if (case[0].len == 0) "\"other\"" else "null");
    }
    try stand.show("<select id=a><option>x<option>y</select>", "$('a').onchange = () => { " ++ leave ++ " }");
    try page.locator("#a").selectOption(&.{"y"}, long);
    try expect.expectUrl(page, "**/second.html", long);
    try testing.expectError(error.ExpectationFailed, expect.expectUrl(page, "**/third.html", short));
    try stand.expectProblem("/third.html, but it is at http://127.0.0.1");
    try testing.expectError(error.Timeout, expect.waitForUrl(page, "**/third.html", short));
    // A page that stands still for a while is an error and not a wait.
    try stand.show("<button id=go>go</button>", "setTimeout(() => { const until = performance.now() + 4000; while (performance.now() < until); }, 0)");
    page.timeout_ms = 1_500;
    try testing.expectError(error.Timeout, page.locator("#go").click(.{ .timeout_ms = 20_000 }));
    try testing.expectEqualStrings("the page did not answer", page.problem());
    try testing.expectEqual(1_500, page.timeout_ms);
    // The rest of the time of a wait is less than what a command may take.
    page.timeout_ms = 30_000;
    try testing.expectError(error.ElementNotFound, page.locator("#none").click(.{ .timeout_ms = 0 }));
    try testing.expectEqual(30_000, page.timeout_ms);
}

test "assertions hold late, or say why not" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.show("<p id=a hidden>soon</p><p id=b>gone</p><p id=c>old</p><input id=d value=old>", "");
    const a = page.locator("#a");
    const c = page.locator("#c");
    const d = page.locator("#d");
    try testing.expectError(error.ExpectationFailed, expect.expectVisible(a, .{ .timeout_ms = 0 }));
    try testing.expectEqualStrings("expected locator(\"#a\") to be visible, but it is not visible", page.problem());
    try stand.expectJson("setTimeout(() => { $('a').hidden = false; $('b').remove(); $('c').innerHTML = ' new <b>text</b>\\n here '; $('d').value = ' new ' }, 120), 0", "0");
    try a.waitFor(.attached, long);
    try expect.expectVisible(a, long);
    try expect.expectHidden(page.locator("#b"), long);
    try expect.expectText(c, .{ .exact = "new text here" }, long);
    try expect.expectText(c, .{ .contains = "text  here" }, long);
    try expect.expectValue(d, " new ", long);
    try testing.expectError(error.ExpectationFailed, expect.expectText(c, .{ .exact = "new text" }, short));
    try testing.expectEqualStrings("expected locator(\"#c\") to have the text 'new text', but it is 'new text here'", page.problem());
    try testing.expectError(error.ExpectationFailed, expect.expectText(c, .{ .contains = "New" }, short));
    try testing.expectError(error.ExpectationFailed, expect.expectValue(d, "new", short));
    try testing.expectError(error.ExpectationFailed, expect.expectHidden(a, short));
    try testing.expectError(error.ExpectationFailed, expect.expectVisible(page.locator("#b"), short));
    try stand.expectProblem("but nothing matches");

    try stand.expectJson("setTimeout(() => { $('a').remove(); $('c').hidden = true }, 80), 0", "0");
    try a.waitFor(.detached, long);
    try a.waitFor(.hidden, long);
    try c.waitFor(.hidden, long);
    try testing.expectError(error.ElementNotFound, a.waitFor(.visible, short));
    try testing.expectError(error.Timeout, c.waitFor(.visible, short));
    try testing.expectError(error.Timeout, c.waitFor(.detached, short));
    try testing.expectError(error.ElementNotFound, a.textContent(testing.allocator, short));
}

const Seen = struct {
    post_data: [16]u8 = undefined,
    len: usize = 0,
    is_header_there: bool = false,
    calls: usize = 0,

    fn decide(context: *anyopaque, arena: Allocator, request: *const network.Request) anyerror!network.Decision {
        const self: *Seen = @ptrCast(@alignCast(context));
        self.calls += 1;
        // One that a wait must not take for its own.
        if (std.mem.endsWith(u8, request.url, "/fails")) return error.Timeout;
        for (request.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "x-mark") and std.mem.eql(u8, header.value, "7")) self.is_header_there = true;
        }
        const data = request.post_data orelse "";
        self.len = @min(data.len, self.post_data.len);
        @memcpy(self.post_data[0..self.len], data[0..self.len]);
        return .{ .fulfill = .{ .status = 201, .body = try std.mem.concat(arena, u8, &.{ "\x00\xff", data }) } };
    }
};

test "requests are answered, changed and stopped" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try stand.goTo(page, "/");
    stand.server.clearRequests();

    const router: *loupe.Router = try .init(testing.allocator, page);
    var is_open = true;
    defer if (is_open) router.deinit();
    var seen: Seen = .{};
    try router.route("**/api.json", .{ .decision = .{ .fulfill = .{ .content_type = "application/json", .body = "{\"from\":\"route\"}", .headers = &.{ .{ .name = "X-A", .value = "1" }, .{ .name = "X-A", .value = "2" }, .{ .name = "Set-Cookie", .value = "c1=a" }, .{ .name = "Set-Cookie", .value = "c2=b" } } } } });
    try router.route("**/stopped", .{ .decision = .{ .abort = .ConnectionRefused } });
    try router.route("**/{binary,fails}", .{ .callback = .{ .context = &seen, .decide = Seen.decide } });
    const changed = try stand.server.url(arena, "/changed?x=1");
    try router.route("**/change", .{ .decision = .{ .@"continue" = .{ .url = changed, .method = "PUT", .headers = &.{.{ .name = "X-B", .value = "3" }}, .post_data = "\x00\x01" } } });
    const second = try stand.server.url(arena, "/second.html");
    try router.route("**/moved", .{ .decision = .{ .fulfill = .{ .status = 302, .headers = &.{.{ .name = "Location", .value = second }} } } });

    try stand.expectJson("fetch('/api.json').then(async (r) => [r.status, r.headers.get('x-a'), r.headers.get('content-type'), await r.json(), document.cookie])", "[200,\"1, 2\",\"application/json\",{\"from\":\"route\"},\"c1=a; c2=b\"]");
    try stand.expectJson("fetch('/stopped').then(() => 'came', () => 'failed')", "\"failed\"");
    try stand.expectJson("fetch('/binary', { method: 'POST', headers: { 'x-mark': 7 }, body: new Uint8Array([0, 200, 10]) }).then(async (r) => [r.status, ...new Uint8Array(await r.arrayBuffer())])", "[201,0,255,0,200,10]");
    try testing.expect(seen.is_header_there);
    try testing.expectEqualStrings("\x00\xc8\x0a", seen.post_data[0..seen.len]);
    try stand.expectAsked(arena, &.{});
    // The server only takes GET, and says so.
    try stand.expectJson("fetch('/change').then((r) => [r.status, new URL(r.url).pathname])", "[405,\"/change\"]");
    try testing.expectEqual(1, stand.server.requestCount("/changed?x=1"));
    try stand.expectAsked(arena, &.{"/changed?x=1"});
    // The browser took all of these, and nothing was sent that it had to refuse.
    try testing.expectEqual(0, page.failedPosts());
    try stand.goTo(page, "/moved");
    try expect.expectUrl(page, "**/second.html", long);
    try testing.expectEqual(0, stand.server.requestCount("/moved"));

    // A script of a page, and the routes that are left.
    try router.route("**/app.js", .{ .decision = .{ .fulfill = .{ .content_type = "text/javascript", .body = "window.app = 'route'" } } });
    try stand.goTo(page, "/uses.html");
    try stand.expectJson("app", "\"route\"");
    try testing.expectEqual(1, router.unroute("**/app.js"));
    try stand.goTo(page, "/uses.html");
    try stand.expectJson("app", "\"server\"");

    // A callback that fails is heard of, and the page goes on.
    try testing.expectError(error.RouteFailed, page.evalJson("fetch('/fails').then(() => 'came', () => { window.has_failed = true })"));
    try stand.expectProblem("/fails failed: Timeout");
    try testing.expectEqual(error.Timeout, router.failure.?);
    try page.waitForFunction("window.has_failed", 10_000);
    try page.post("Runtime.evaluate", .{ .expression = "fetch('/fails').catch(() => {}); 0" });
    try testing.expectError(error.RouteFailed, page.locator("#none").click(long));
    try testing.expectEqual(0, stand.server.requestCount("/fails"));

    var entries: std.ArrayList(network.Entry) = .empty;
    for (try router.requests(arena)) |entry| {
        // Comes when Chrome likes.
        if (!std.mem.endsWith(u8, entry.url, "/favicon.ico")) try entries.append(arena, entry);
    }
    try testing.expectEqual(0, router.dropped);
    try testing.expectStringEndsWith(entries.items[0].url, "/api.json");
    try testing.expectEqual(network.Outcome.fulfilled, entries.items[0].outcome);
    try testing.expectEqualStrings("XHR", entries.items[0].resource_type);
    try testing.expectEqual(network.Outcome.aborted, entries.items[1].outcome);
    try testing.expectEqual(network.Outcome.continued, entries.items[3].outcome);

    // Those that wait when the router ends are answered, also after some that fail, and
    // so is what comes after.
    try page.post("Runtime.evaluate", .{ .expression = "for (let i = 0; i < 3; i++) fetch('/fails').catch(() => {}); 0" });
    stand.server.clearRequests();
    try page.post("Runtime.evaluate", .{ .expression = "window.states = []; for (const path of ['/api.json', '/stopped', '/second.html']) fetch(path).then((r) => states.push(r.status), () => states.push(0)); 0" });
    // Left in the middle of a request, which the browser then does not know anymore.
    try page.post("Runtime.evaluate", .{ .expression = "new Image().src = '/api.json?image'; 0" });
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    is_open = false;
    router.deinit();
    try page.waitForFunction("states.length === 3", 10_000);
    try stand.expectJson("states.sort()", "[0,200,200]");
    try testing.expectEqual(0, stand.server.requestCount("/fails"));
    try testing.expectEqual(5, seen.calls - 1);
    try testing.expectEqual(0, stand.server.requestCount("/stopped"));
    try testing.expectEqual(0, stand.server.requestCount("/api.json"));
    try stand.expectJson("fetch('/api.json').then((r) => r.json())", "{\"from\":\"server\"}");
}

test "requests of a page that left, and answers that the browser refuses" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    try stand.goTo(page, "/");
    const router: *loupe.Router = try .init(testing.allocator, page);
    defer router.deinit();
    try page.post("Runtime.evaluate", .{ .expression = "for (let i = 0; i < 50; i++) fetch('/api.json?' + i).catch(() => {}); 0" });
    try stand.goTo(page, "/second.html");
    try stand.goTo(page, "/");
    try page.post("Fetch.continueRequest", .{ .requestId = "gone" });
    try stand.expectJson("fetch('/api.json').then((r) => r.status)", "200");
    // These pass for well formed, but the browser cannot fetch them, or refuses to go on.
    for ([_]network.Decision{
        .{ .@"continue" = .{ .url = "weird://host/" } },
        .{ .@"continue" = .{ .url = "http://a b/" } },
        .{ .@"continue" = .{ .headers = &.{.{ .name = "Host", .value = "x" }} } },
    }, 0..) |decision, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try router.route("**/odd", .{ .decision = decision });
        try stand.expectJson("Promise.race([fetch('/odd').then((r) => r.status, () => 'failed'), new Promise((done) => setTimeout(done, 5000, 'waits'))])", "\"failed\"");
    }
}

test "cookies and storage move to another context" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const page = &stand.page;
    errdefer explain(page);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try stand.goTo(page, "/");
    try stand.expectJson("window.mark = 1; localStorage.a = 'é\\n\"'; localStorage.b = ''; document.cookie = 'plain=1; path=/'", "\"plain=1; path=/\"");
    const localhost = try std.fmt.allocPrint(arena, "http://localhost:{d}", .{stand.server.port});
    const url = try stand.server.url(arena, "");
    try storage.addCookies(page, &.{
        .{ .name = "session", .value = "s", .domain = "a.test", .path = "/", .httpOnly = true },
        .{ .name = "wide", .value = "w", .domain = ".a.test", .path = "/x", .secure = true, .sameSite = .None, .expires = 1_900_000_000 },
        .{ .name = "byurl", .value = "u", .url = url, .sameSite = .Strict },
    });
    try testing.expectError(error.InvalidCookie, storage.addCookies(page, &.{.{ .name = "bad", .value = "" }}));
    const first: storage.StorageState = .{ .origins = &.{
        .{ .origin = "https://a.test", .localStorage = &.{.{ .name = "k", .value = "v" }} },
        .{ .origin = localhost, .localStorage = &.{.{ .name = "l", .value = "\u{1f600}" }} },
    } };
    stand.server.clearRequests();
    try storage.importState(page, first);
    const state = try storage.exportState(page, arena, .{ .origins = &.{ "https://a.test/", localhost, "https://empty.test" } });
    try testing.expectError(error.InvalidOrigin, storage.exportState(page, arena, .{ .origins = &.{"a.test"} }));
    // No server was asked, and the page is as it was, with no tab beside it.
    try stand.expectAsked(arena, &.{});
    try stand.expectJson("[mark, location.pathname]", "[1,\"/\"]");
    try testing.expectEqual(1, try countTabs(page, arena));

    errdefer std.debug.print("{f}\n", .{std.json.fmt(state.cookies, .{})});
    try testing.expectEqual(4, state.cookies.len);
    try testing.expectEqual(3, state.origins.len);
    try testing.expectEqualStrings(url, state.origins[0].origin);
    try testing.expectEqualDeep(first.origins, state.origins[1..]);

    var other = try stand.browser.openPage();
    defer other.deinit();
    errdefer explain(&other);
    try stand.goTo(&other, "/");
    try expectPage(&other, "[localStorage.length, document.cookie]", "[0,\"\"]");
    try testing.expectEqual(0, (try storage.cookies(&other, arena)).len);
    // Through JSON, as in a file.
    const text = try std.json.Stringify.valueAlloc(arena, state, .{ .emit_null_optional_fields = false });
    try storage.importState(&other, try std.json.parseFromSliceLeaky(storage.StorageState, arena, text, .{}));
    try expectPage(&other, "[localStorage.a, localStorage.b, document.cookie]", "[\"é\\n\\\"\",\"\",\"plain=1; byurl=u\"]");
    const again = try storage.exportState(&other, arena, .{ .origins = &.{ "https://a.test", localhost } });
    try testing.expectEqualDeep(state.origins, again.origins);
    for (state.cookies) |cookie| {
        errdefer std.debug.print("{s}\n", .{cookie.name});
        const found = for (again.cookies) |one| {
            if (std.mem.eql(u8, one.name, cookie.name)) break one;
        } else return error.TestExpectedEqual;
        try testing.expectApproxEqAbs(cookie.expires, found.expires, 1);
        var same = found;
        same.expires = cookie.expires;
        try testing.expectEqualDeep(cookie, same);
    }
    try storage.clearCookies(&other);
    try testing.expectEqual(0, (try storage.cookies(&other, arena)).len);
    try testing.expectEqual(4, (try storage.cookies(page, arena)).len);

    // The page goes to another origin while the tab is at work, with items for both.
    try stand.goTo(&other, "/");
    const target = try std.fmt.allocPrint(arena, "setTimeout(() => {{ location.href = '{s}/second.html' }}, 0), 0", .{localhost});
    try expectPage(&other, target, "0");
    try storage.importState(&other, .{ .origins = &.{
        .{ .origin = "https://a.test", .localStorage = &.{.{ .name = "n", .value = "a" }} },
        .{ .origin = url, .localStorage = &.{.{ .name = "n", .value = "first" }} },
    } });
    try expect.waitForUrl(&other, "http://localhost:*/second.html", long);
    try expectPage(&other, "localStorage.n ?? null", "null");
    try stand.goTo(&other, "/");
    try expectPage(&other, "localStorage.n", "\"first\"");

    // Half way through something fails, and the tab is closed all the same.
    try stand.expectJson("localStorage.odd = '\\ud800', 0", "0");
    try testing.expectError(error.ScriptFailed, storage.exportState(page, arena, .{}));
    try stand.expectProblem("is not valid Unicode");
    const too_much = try arena.alloc(u8, 11 * 1024 * 1024);
    @memset(too_much, 'x');
    try testing.expectError(error.ScriptFailed, storage.importState(page, .{ .origins = &.{.{ .origin = "https://b.test", .localStorage = &.{.{ .name = "big", .value = too_much }} }} }));
    try stand.expectProblem("QuotaExceededError");
    try testing.expectEqual(1, try countTabs(page, arena));
}

/// Tabs in the context of the page.
fn countTabs(page: *loupe.Page, arena: Allocator) !usize {
    const own = try page.call(arena, "Target.getTargetInfo", struct {}{});
    const context = own.object.get("targetInfo").?.object.get("browserContextId").?.string;
    const all = try page.call(arena, "Target.getTargets", struct {}{});
    var count: usize = 0;
    for (all.object.get("targetInfos").?.array.items) |info| {
        count += @intFromBool(std.mem.eql(u8, info.object.get("type").?.string, "page") and std.mem.eql(u8, info.object.get("browserContextId").?.string, context));
    }
    return count;
}
