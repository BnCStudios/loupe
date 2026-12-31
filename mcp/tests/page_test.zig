//! The tools against a real Chromium, called by scripts in this process.

const std = @import("std");
const loupe = @import("loupe");
const loupe_mcp = @import("loupe_mcp");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Io = std.Io;
const testing = std.testing;

const files = [_]loupe.MemoryFile{
    .{ .path = "index.html", .body = "<!doctype html><title>blank</title><body>" },
    .{ .path = "second.html", .body = "<!doctype html><title>second</title><button>Save</button>" },
    .{ .path = "mixed.html", .body = @embedFile("mixed.html") },
    .{ .path = "slow.html", .body = slow_page },
};

/// Never loaded, because its picture does not come. Can go on to another page by itself.
const slow_page =
    \\<!doctype html><title>slow</title><a href="/second.html">Next</a>
    \\<script>
    \\const given = new URLSearchParams(location.search);
    \\document.write(`<img src="${given.get("hang")}">`);
    \\if (given.has("next")) setTimeout(() => location.replace(given.get("next")), 900);
    \\</script>
;

/// What the scripts below have in common.
const prelude =
    \\fn show(html) {
    \\  page.goto({ page: p, url: site + "/" })
    \\  page.eval({ page: p, expression: "document.body.innerHTML = " + to_json(html) + "; window.log = []; document.body.onclick = (event) => log.push(event.target.textContent); 0" })
    \\  return page.snapshot({ page: p })
    \\}
    \\fn js(expression) { return page.eval({ page: p, expression }) }
    \\fn at(s, name) { return s.nodes.find(n => n.role != "text" && n.name == name).ref }
    \\fn click(s, ref) { page.act({ page: p, revision: s.revision, timeout_ms: 1000, actions: [{ action: "click", ref }] }) }
    \\fn why(f) { try { f(); return "ok" } catch e { return e.code + ": " + e.message } }
    \\// Once, while the mouse moves to what is to be pressed. Chromium also moves it by itself,
    \\// but only while a press is on its way there is a style of its own.
    \\fn between(change) { js("{ let isDone = false; addEventListener('pointermove', () => { if (isDone || document.adoptedStyleSheets.length === 0) return; isDone = true; " + change + " }) } 0") }
    \\
;

const Stand = struct {
    arena_state: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    server: *loupe.Server,
    host: loupe_mcp.Host,
    blobs: turret.blobs.Blobs,
    engine: turret.engine.Engine,
    /// Declares `p`, the first page, and `site`.
    names: []const u8 = "",

    /// In place, because the host must not move.
    fn init(self: *Stand) !void {
        try self.initHost();
        errdefer self.deinit();
        const site = try self.server.url(self.arena(), "");
        const page = try self.run("session.open().page");
        self.names = try std.fmt.allocPrint(self.arena(), "let p = \"{s}\"\nlet site = \"{s}\"\n{s}", .{ page.string, site, prelude });
    }

    /// Without a browser yet.
    fn initHost(self: *Stand) !void {
        self.names = "";
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.environ = try testing.environ.createMap(testing.allocator);
        errdefer self.environ.deinit();
        self.server = try loupe.serveFiles(testing.allocator, testing.io, &files, &.{});
        errdefer self.server.deinit();
        self.host = .init(testing.allocator, testing.io, &self.environ, .{
            .launch = .{
                // The only pages are the ones above.
                .has_no_sandbox = true,
                .profile_parent = ".zig-cache/loupe-mcp-page",
            },
        });
        self.blobs = .{ .gpa = testing.allocator };
        self.engine = .{ .gpa = testing.allocator, .registry = loupe_mcp.registry, .context = self.host.context(), .blobs = &self.blobs };
    }

    /// As the server does while there is nothing else to do.
    fn warm(self: *Stand) !void {
        self.host.warm();
        var tries: usize = 0;
        while (self.host.start != null) : (tries += 1) {
            try testing.expect(tries < 3000);
            try testing.io.sleep(.fromMilliseconds(10), .awake);
            self.host.pump();
        }
        try testing.expect(self.host.standby != null);
    }

    fn deinit(self: *Stand) void {
        self.blobs.deinit();
        self.host.deinit();
        self.server.deinit();
        self.environ.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Stand) Allocator {
        return self.arena_state.allocator();
    }

    fn run(self: *Stand, script: []const u8) !Data {
        const source = try std.mem.concat(self.arena(), u8, &.{ self.names, script });
        const report = try self.engine.exec(self.arena(), source, .{});
        switch (report.outcome) {
            .done => |json| return turret.data.parseJson(self.arena(), json),
            .failed => |text| std.debug.print("{s}\n{s}\n", .{ script, text }),
            .suspended => |own| std.debug.print("{s}\nsuspended with {s}\n", .{ script, own.wait_key }),
        }
        return error.ScriptDidNotEnd;
    }

    const Suspended = @FieldType(@FieldType(turret.engine.Report, "outcome"), "suspended");

    fn untilSuspended(self: *Stand, script: []const u8) !Suspended {
        const report = try self.engine.exec(self.arena(), try std.mem.concat(self.arena(), u8, &.{ self.names, script }), .{});
        if (report.outcome == .suspended) return report.outcome.suspended;
        std.debug.print("{s}\nwas not suspended\n", .{script});
        return error.ScriptWasNotSuspended;
    }

    /// Resumes the script until it ends, and returns what it gives, or why it failed.
    fn finish(self: *Stand, suspended: Suspended) ![]const u8 {
        const waiter = self.host.waiter();
        const start: Io.Clock.Timestamp = .now(testing.io, .awake);
        errdefer std.debug.print("{d} ms, {s}\n", .{ start.untilNow(testing.io).raw.toMilliseconds(), self.host.tabs.items[0].page.problem() });
        for (0..40) |_| {
            const answer = try waiter.poll(waiter.context, self.arena(), suspended.capability.name, suspended.wait_key) orelse continue;
            const report = try self.engine.@"resume"(self.arena(), suspended.snapshot, suspended.wait_key, answer);
            return switch (report.outcome) {
                .done, .failed => |text| text,
                .suspended => error.ScriptDidNotEnd,
            };
        }
        return error.WaitDidNotEnd;
    }

    fn expect(self: *Stand, script: []const u8, json: []const u8) !void {
        errdefer std.debug.print("{s}\n", .{script});
        try testing.expectEqualStrings(json, try toJson(self.arena(), try self.run(script)));
    }

    /// The script gives a text for each of `parts`, which has it in it.
    fn expectParts(self: *Stand, script: []const u8, parts: []const []const u8) !void {
        errdefer std.debug.print("{s}\n", .{script});
        const got = try self.run(script);
        try testing.expectEqual(parts.len, got.list.len);
        for (parts, got.list) |part, own| {
            errdefer std.debug.print("got '{s}', not '{s}'\n", .{ own.string, part });
            try testing.expect(std.mem.find(u8, own.string, part) != null);
        }
    }
};

fn toJson(arena: Allocator, data: Data) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try turret.data.writeJson(data, &out.writer);
    return out.written();
}

test "a snapshot has roles, names, states, values and structure, and no password" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    _ = try stand.run("page.goto({ page: p, url: site + \"/mixed.html\" })");
    try stand.expect(
        \\let s = page.snapshot({ page: p })
        \\fn one(name) { let n = s.nodes.find(n => n.role != "text" && n.name == name); return [n.role, n.value, n.states, n.attributes] }
        \\return ["Mail", "Password", "New password", "Agree", "Bold", "Menu", "Home", "Off", "Size"].map(one)
    ,
        \\[["textbox","ada@example.com",["required"],{"type":"email","id":"mail"}],["textbox",null,[],{"type":"password"}],["textbox",null,[],{"type":"text"}],["checkbox",null,["checked"],{"type":"checkbox"}],["button",null,["pressed=false"],{"type":"button"}],["button",null,["expanded=false"],{"type":"button","data-testid":"menu"}],["link",null,[],{"href":"/second.html"}],["button",null,["disabled"],{}],["combobox","M",["expanded=false"],{}]]
    );
    try stand.expect(
        \\let s = page.snapshot({ page: p })
        \\let list = s.nodes.find(n => n.role == "list")
        \\let entries = s.nodes.filter(n => n.parent == list.ref)
        \\return [s.title, s.nodes[0].role, s.nodes[0].parent, len(entries), entries[0].after, entries[1].after == entries[0].ref, s.cut, to_json(s).contains("hunter2")]
    , "[\"mixed\",\"document\",null,2,null,true,0,false]");
}

test "the same node keeps its ref, and another one never gets it" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expect(
        \\let one = show("<button>A</button><button id=b>B</button>")
        \\js("document.body.prepend(document.createElement('button')); document.body.firstChild.textContent = 'new'; b.textContent = 'C'; 0")
        \\let two = page.snapshot({ page: p })
        \\js("b.outerHTML = b.outerHTML; 0")
        \\let three = page.snapshot({ page: p })
        \\page.goto({ page: p, url: site + "/second.html" })
        \\let other = page.snapshot({ page: p })
        \\let all = one.nodes.map(n => n.ref) + two.nodes.map(n => n.ref) + three.nodes.map(n => n.ref)
        \\return [at(one, "A") == at(two, "A"), at(one, "B") == at(two, "C"), at(two, "C") == at(three, "C"), at(two, "A") == at(three, "A"),
        \\  other.nodes.any(n => all.contains(n.ref)), one.revision < two.revision, two.revision < three.revision, page.snapshot({ page: p }).revision == other.revision]
    , "[true,true,false,true,false,true,true,true]");
}

test "a ref is refused when its node is not what the caller saw" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expectParts(
        \\let out = []
        \\fn after(html, change) {
        \\  let s = show(html)
        \\  let ref = at(s, "Save")
        \\  js(change + "; 0")
        \\  push(out, why(() => click(s, ref)) + " " + to_json(js("window.log ?? []")))
        \\}
        \\after("<button id=a>Save</button>", "")
        \\after("<button id=a>Save</button>", "a.outerHTML = a.outerHTML")
        \\after("<button id=a>Save</button><button>Save</button>", "a.remove()")
        \\after("<button id=a>Save</button>", "a.textContent = 'Delete'")
        \\after("<button id=a>Save</button>", "a.disabled = true")
        \\after("<button id=a>Save</button>", "a.hidden = true")
        \\after("<button id=a>Save</button>", "a.setAttribute('role', 'link')")
        \\after("<a id=a href='#x'>Save</a>", "a.href = '#y'")
        \\after("<button id=a aria-expanded=false>Save</button>", "a.setAttribute('aria-expanded', true)")
        \\after("<button id=a>Save</button><p id=q>x</p>", "q.textContent = 'y'; a.className = 'other'")
        \\return out
    , &.{
        "ok [\"Save\"]",
        "StaleRef: `page.act`: p",
        "it is not on the page any more, or hidden",
        "its name was \"Save\" and is \"Delete\" now",
        "its state disabled was absent and is disabled now",
        "it is not on the page any more, or hidden",
        "its role was button and is link now",
        "its href was \"#x\" and is \"#y\" now",
        "its state expanded was expanded=false and is expanded now",
        "ok [\"Save\"]",
    });
    try stand.expectParts("let s = show(\"<p>words</p>\")\n[why(() => click(s, s.nodes.find(n => n.role == \"text\").ref)), why(() => click(s, s.nodes[0].ref)), to_json(js(\"log\"))]", &.{ "is a text, which is only there to be read", "WrongElement", "[]" });
    // Nothing else was pressed.
    try stand.expectParts(
        \\let s = show("<button id=a>Save</button><button>Save</button>")
        \\js("a.remove()")
        \\let first = why(() => click(s, at(s, "Save")))
        \\let pressed = to_json(js("log"))
        \\page.goto({ page: p, url: site + "/second.html" })
        \\let second = page.snapshot({ page: p })
        \\return [first, pressed, why(() => click(s, at(s, "Save"))), why(() => click(second, at(s, "Save"))), why(() => click({ revision: s.revision }, at(second, "Save"))),
        \\  why(() => click({ revision: second.revision + 1 }, at(second, "Save"))), why(() => click({ revision: 0 }, at(second, "Save"))), why(() => click(second, at(second, "Save")))]
    , &.{ "StaleRef", "[]", "the page shows another document", "it is from another document than the revision", "it is from another document than the revision", "there was no revision", "there was no revision 0", "ok" });
}

test "a ref means the same whichever way the page was read" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    const names = try std.mem.concat(arena, u8, &.{
        stand.names,
        \\let rows = "<h1>Services</h1><p id=extra></p><table><tbody><tr><th>one</th><td><button id=a>Save</button></td></tr><tr><th>two</th><td><button id=b>Next</button></td></tr></tbody></table>"
        \\fn button(s, name) { return s.nodes.find(n => n.role == "button" && n.name == name).ref }
        \\fn all(s) { return s.nodes.filter(n => n.role != "group" && n.role != "paragraph").map(n => [n.ref, n.role, n.name]) }
        \\
    });
    // Only the first way knows no `fieldset`.
    const special = "extra.outerHTML = '<fieldset id=extra></fieldset>'; 0";
    const usual = "extra.outerHTML = '<p id=extra></p>'; 0";
    const page = &stand.host.tabs.items[0].page;
    for ([_][]const u8{ usual, special }) |start| for ([_][]const u8{ usual, special }) |end| {
        errdefer std.debug.print("{s}\n{s}\n", .{ start, end });
        stand.names = try std.fmt.allocPrint(arena, "{s}let start = \"{s}\"\nlet end = \"{s}\"\n", .{ names, start, end });
        _ = try stand.run("show(rows)\njs(start)");
        try testing.expectEqual(start.ptr == usual.ptr, (try loupe_mcp.observe.all(page, arena)).is_plain);
        try stand.expectParts(
            \\let s = page.snapshot({ page: p })
            \\let out = []
            \\js("log.length = 0; " + end)
            \\let now = page.snapshot({ page: p })
            \\push(out, to_json(all(s) == all(now)))
            \\push(out, why(() => click(s, button(s, "Save"))) + why(() => click(now, button(s, "Save"))) + to_json(js("log")))
            \\js("a.outerHTML = a.outerHTML; b.textContent = 'Delete'; log.length = 0; 0")
            \\page.snapshot({ page: p })
            \\push(out, why(() => click(s, button(s, "Save"))))
            \\push(out, why(() => click(s, button(s, "Next"))))
            \\let last = page.snapshot({ page: p })
            \\js("b.closest('tr').remove(); a.disabled = true; 0")
            \\push(out, why(() => click(last, button(last, "Delete"))))
            \\push(out, why(() => click(last, button(last, "Save"))) + to_json(js("log")))
            \\return out
        , &.{
            "true",
            "okok[\"Save\",\"Save\"]",
            "it is not on the page any more, or hidden",
            "its name was \"Next\" and is \"Delete\" now",
            "it is not on the page any more, or hidden",
            "its state disabled was absent and is disabled now. Nothing was done to it. Call page.changes or page.snapshot, and choose again[]",
        });
        try testing.expectEqual(end.ptr == usual.ptr, (try loupe_mcp.observe.all(page, arena)).is_plain);
    };
}

test "a revision that is no longer kept is refused, and answered with a full view" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expectParts(
        \\let s = show("<button>Save</button><p id=q></p>")
        \\let c = null
        \\for i in 0..16 { js(`q.textContent = '${i}'; 0`); c = page.changes({ page: p, base: s.revision }) }
        \\let kept = page.changes({ page: p, base: s.revision + 1 })
        \\let future = page.changes({ page: p, base: c.revision + 1 })
        \\return [why(() => click(s, at(s, "Save"))), to_json([c.full, c.why, c.base, len(c.removed), len(c.upsert) == len(page.snapshot({ page: p }).nodes)]), to_json([kept.full, kept.why, kept.base == s.revision + 1]), to_json([future.full, future.why])]
    , &.{ "is too old", "is too old, only the last 16 are kept\",null,0,true]", "[false,null,true]", "[true,\"there was no revision" });
}

test "an element that turns into another one while it is waited for is not pressed" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expectParts(
        \\let s = show("<button id=a>Save</button><div id=over style='position:fixed;inset:0'></div>")
        \\js("setTimeout(() => { a.textContent = 'Delete'; over.remove() }, 700); 0")
        \\let first = why(() => page.act({ page: p, revision: s.revision, timeout_ms: 8000, actions: [{ action: "click", ref: at(s, "Save") }] }))
        \\s = show("<button id=a>Save</button><div id=over style='position:fixed;inset:0'></div>")
        \\js("setTimeout(() => over.remove(), 1200); 0")
        \\let second = why(() => page.act({ page: p, revision: s.revision, timeout_ms: 8000, actions: [{ action: "click", ref: at(s, "Save") }] }))
        \\js("document.body.insertAdjacentHTML('beforeend', '<div style=\"position:fixed;inset:0\"></div>'); 0")
        \\return [first, second + to_json(js("log")), why(() => click(s, at(s, "Save")))]
    , &.{ "StaleRef", "ok[\"Save\"]", "ElementNotClickable" });
}

test "an element is scrolled to another place when the first one is covered" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expect(
        \\let s = show("<div style='position:fixed;top:0;left:0;right:0;height:80%'></div><button style='margin-top:3000px'>Save</button><div style='height:5000px'></div>")
        \\click(s, at(s, "Save"))
        \\return js("log")
    , "[\"Save\"]");
}

test "a node that turns into another one right before the press is not pressed" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expectParts(
        \\let out = []
        \\fn during(html, change, action) {
        \\  let s = show(html)
        \\  if change != "" { between(change) }
        \\  let got = why(() => page.act({ page: p, revision: s.revision, timeout_ms: 2000, actions: [merge(action, { ref: at(s, "Save") })] }))
        \\  push(out, got + " " + to_json(js("[a.type === 'checkbox' ? a.checked : a.value ?? a.hash, location.hash, log]")))
        \\}
        \\let press = { action: "click" }
        \\during("<a id=a href='#one'>Save</a>", "a.href = '#two'", press)
        \\during("<button id=a>Save</button>", "a.textContent = 'Delete'", press)
        \\during("<button id=a aria-pressed=false>Save</button>", "a.setAttribute('aria-pressed', true)", press)
        \\during("<input type=checkbox id=a aria-label=Save>", "a.checked = true", press)
        \\during("<input type=checkbox id=a aria-label=Save>", "a.checked = true", { action: "check" })
        \\during("<input type=checkbox id=a aria-label=Save checked>", "a.checked = false", { action: "uncheck" })
        \\during("<input id=a aria-label=Save onfocus=\"this.type = 'password'\">", "", { action: "fill", value: "x" })
        \\during("<select id=a aria-label=Save onfocus=\"this.setAttribute('role', 'listbox')\"><option>S<option>M</select>", "", { action: "select", value: "M" })
        \\return out
    , &.{
        "its href was \"#one\" and is \"#two\" now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [\"#two\",\"\",[]]",
        "its name was \"Save\" and is \"Delete\" now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [\"\",\"\",[]]",
        "its state pressed was pressed=false and is pressed now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [\"\",\"\",[]]",
        "its state checked was checked=false and is checked now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [true,\"\",[]]",
        "ok [true,\"\",[]]",
        "ok [false,\"\",[]]",
        "its type was \"\" and is \"password\" now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [\"\",\"\",[]]",
        "its role was combobox and is listbox now. Nothing was done to it. Call page.changes or page.snapshot, and choose again [\"S\",\"\",[]]",
    });
    // The press itself may turn something around, but not change where it leads.
    try stand.expectParts(
        \\let out = []
        \\fn pressed(html) {
        \\  let s = show(html)
        \\  push(out, why(() => click(s, at(s, "Save"))) + " " + to_json(js("[location.hash, log]")))
        \\}
        \\pressed("<button aria-expanded=false onpointerdown=\"this.setAttribute('aria-expanded', true)\">Save</button>")
        \\pressed("<a href='#one' onpointerdown=\"this.href = '#two'\">Save</a>")
        \\return out
    , &.{ "ok [\"\",[\"Save\"]]", "It may have been pressed already. Look at the page before you try again [\"\",[]]" });
    try stand.expectParts("let s = show(\"<a href='#one' onpointerdown=\\\"this.href = '#two'\\\">Save</a>\")\n[why(() => click(s, at(s, \"Save\")))]", &.{"PressInterrupted: "});
}

/// Counts what is taken from another allocator.
const Meter = struct {
    child: Allocator,
    now: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Meter) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn count(self: *Meter, old: usize, new: usize) void {
        // What came before the meter is given back as well.
        self.now = (self.now + new) -| old;
        self.peak = @max(self.peak, self.now);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(context));
        const bytes = self.child.rawAlloc(len, alignment, address) orelse return null;
        self.count(0, len);
        return bytes;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) bool {
        const self: *Meter = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, len, address)) return false;
        self.count(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(context));
        const bytes = self.child.rawRemap(memory, alignment, len, address) orelse return null;
        self.count(memory.len, len);
        return bytes;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Meter = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, address);
        self.count(memory.len, 0);
    }
};

test "an action that is tried many times takes no more memory than one that is tried once" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    var meter: Meter = .{ .child = testing.allocator };
    stand.engine.gpa = meter.allocator();
    stand.host.gpa = meter.allocator();
    defer stand.host.gpa = testing.allocator;
    defer stand.engine.gpa = testing.allocator;
    var peaks: [2]usize = undefined;
    for (&peaks, [_]u32{ 0, 3000 }) |*peak, limit| {
        meter.peak = 0;
        try stand.expectParts(try std.fmt.allocPrint(stand.arena(),
            \\let s = show("<button id=a>Save</button><div style='position:fixed;inset:0'></div>")
            \\js("a.dataset.much = 'x'.repeat(1000000); 0")
            \\[why(() => page.act({{ page: p, revision: s.revision, timeout_ms: {d}, actions: [{{ action: "click", ref: at(s, "Save") }}] }}))]
        , .{limit}), &.{"ElementNotClickable"});
        peak.* = meter.peak;
    }
    errdefer std.debug.print("{d} bytes at once, and then {d}\n", .{ peaks[0], peaks[1] });
    try testing.expect(peaks[0] > 1_000_000);
    try testing.expect(peaks[1] < 2 * peaks[0]);
}

test "a batch stops at the first action that fails, and says which" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const form =
        \\let s = show("<label>Name <input id=name></label><label><input type=checkbox id=box>Box</label><label>Size <select id=size><option>S<option>M</select></label><button id=a>Save</button><button id=b>Next</button>")
        \\
    ;
    try stand.expect(form ++
        \\page.act({ page: p, revision: s.revision, actions: [
        \\  { action: "fill", ref: at(s, "Name"), value: "Ada" }, { action: "press", ref: at(s, "Name"), value: "End" }, { action: "press", label: "Name", value: "!" },
        \\  { action: "check", ref: at(s, "Box") }, { action: "select", ref: at(s, "Size"), value: "M" }, { action: "click", role: "button", name: "save" }, { action: "uncheck", css: "#box" }] })
        \\js("[document.getElementById('name').value, box.checked, size.value, log.filter((text) => text === 'Save').length]")
    , "[\"Ada!\",false,\"M\",1]");
    // The first one renames the second, removes the third and leaves the fourth as it is.
    try stand.expectParts(form ++
        \\let out = []
        \\fn both(change, name) {
        \\  js(`a.onclick = () => { ${change} }; log.length = 0; 0`)
        \\  let now = page.snapshot({ page: p })
        \\  push(out, why(() => page.act({ page: p, revision: now.revision, actions: [{ action: "click", ref: at(now, "Save") }, { action: "click", ref: at(now, name) }, { action: "click", css: "#name" }] })) + to_json(js("log")))
        \\}
        \\both("document.getElementById('name').value = 'x'", "Next")
        \\both("b.textContent = 'Buy'", "Next")
        \\both("b.outerHTML = b.outerHTML", "Buy")
        \\return out
    , &.{
        "ok[\"Save\",\"Next\",\"\"]",
        "StaleRef: `page.act`: actions[1] (click) failed: p",
        "it is not on the page any more, or hidden. Nothing was done to it. Call page.changes or page.snapshot, and choose again. Done before it: 1. Not tried after it: 1[\"Save\"]",
    });
    // What makes no sense is found before anything is done.
    try stand.expectParts(form ++
        \\fn second(action) { return why(() => page.act({ page: p, revision: s.revision, actions: [{ action: "click", css: "#a" }, action] })) }
        \\return [second({ action: "click" }), second({ action: "click", css: "a", text: "b" }), second({ action: "fill", css: "#name" }), second({ action: "click", css: "#a", value: "x" }), second({ action: "click", ref: "e12" }),
        \\  second({ action: "click", ref: "p9.1.1" }), second({ action: "click", name: "x", css: "a" }), why(() => page.act({ page: p, actions: [{ action: "click", ref: at(s, "Save") }] })), why(() => page.act({ page: p, actions: [] })), to_json(js("log"))]
    , &.{ "actions[1] needs one of", "needs one of", "needs a `value`", "takes no `value`", "not from a snapshot", "of another page", "goes with `role`", "needs the `revision`", "takes 1 to 64", "[]" });
}

/// Puts the nodes of a delta over others, and brings all in order, as a client does.
const Client = struct {
    arena: Allocator,
    nodes: std.StringArrayHashMapUnmanaged(Data) = .empty,

    fn take(self: *Client, changes: Data) !void {
        if (changes.get("full").?.bool) self.nodes.clearRetainingCapacity();
        for (changes.get("removed").?.list) |ref| try testing.expect(self.nodes.swapRemove(ref.string));
        for (changes.get("upsert").?.list) |node| try self.nodes.put(self.arena, node.get("ref").?.string, node);
    }

    fn list(self: *Client) ![]const Data {
        var out: std.ArrayList(Data) = .empty;
        try self.addChildren(&out, .null);
        return out.items;
    }

    fn addChildren(self: *Client, out: *std.ArrayList(Data), parent: Data) Allocator.Error!void {
        var after: Data = .null;
        next: while (true) {
            for (self.nodes.values()) |node| if (isSame(node.get("parent").?, parent) and isSame(node.get("after").?, after)) {
                try out.append(self.arena, node);
                after = node.get("ref").?;
                try self.addChildren(out, after);
                continue :next;
            };
            return;
        }
    }

    fn isSame(a: Data, b: Data) bool {
        return if (a == .string and b == .string) std.mem.eql(u8, a.string, b.string) else a == .null and b == .null;
    }
};

/// Changes a page at random, but the same each time.
const shaker =
    \\window.shake = (() => {
    \\  let state = 7;
    \\  const next = (count) => { state = (Math.imul(state, 1103515245) + 12345) >>> 0; return (state >>> 8) % count; };
    \\  const make = [() => `<button>b${next(9)}</button>`, () => `<p>t${next(9)}<b>x</b></p>`, () => `<ul><li>l${next(9)}<li><a href="#${next(3)}">k</a></ul>`, () => `<input value="${next(9)}">`, () => `<div>plain ${next(9)}</div>`];
    \\  return () => {
    \\    for (let times = next(5); times >= 0; times--) {
    \\      const all = [...document.body.querySelectorAll('*')], pick = all[next(all.length || 1)] ?? document.body, other = all[next(all.length || 1)] ?? document.body;
    \\      switch (next(7)) {
    \\        case 0: case 1: pick.insertAdjacentHTML(pick === document.body ? 'beforeend' : ['beforebegin', 'afterend'][next(2)], make[next(make.length)]()); break;
    \\        case 2: if (all.length > 20) pick.remove(); break;
    \\        case 3: if (!pick.contains(other)) other.after(pick); break;
    \\        case 4: pick.hidden = !pick.hidden; break;
    \\        case 5: if (pick.firstChild?.nodeType === 3) pick.firstChild.data = 'c' + next(9); break;
    \\        case 6: if (pick.localName === 'input') pick.value = next(9); else pick.toggleAttribute('disabled'); break;
    \\      }
    \\    }
    \\  };
    \\})(); 0
;

test "a delta on top of its base is the full snapshot, on a page that changes at random" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    stand.names = try std.fmt.allocPrint(arena, "{s}let shaker = {f}\n", .{ stand.names, std.json.fmt(@as([]const u8, shaker), .{}) });
    var random: std.Random.DefaultPrng = .init(1);
    var clients: [4]Client = @splat(.{ .arena = arena });
    var bases: [4]i64 = undefined;
    const first = try stand.run("show(\"\")\njs(shaker)\npage.changes({ page: p, base: 0 })");
    for (&clients, &bases) |*client, *base| {
        try client.take(first);
        base.* = first.get("revision").?.int;
    }
    var partial: usize = 0;
    for (0..60) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        // One follows each time, and others fall behind, the last one too far.
        const steps = [_]usize{ 1, 3, 7, 25 };
        for (&clients, &bases, steps) |*client, *base, step| {
            if (round % step != 0) continue;
            // Half of the time there is a limit, each time another one.
            const limit = if (random.random().boolean()) 4_000_000 else random.random().intRangeAtMost(u32, 700, 9_000);
            const script = try std.fmt.allocPrint(arena, "js(\"shake()\")\nlet c = page.changes({{ page: p, base: {d}, max_bytes: {d} }})\nlet s = page.snapshot({{ page: p, max_bytes: {d} }})\nreturn [c, s.revision, s.nodes]", .{ base.*, limit, limit });
            const got = try stand.run(script);
            const changes = got.list[0];
            try testing.expectEqual(got.list[1].int, changes.get("revision").?.int);
            try testing.expect(changes.get("revision").?.int >= base.*);
            if (!changes.get("full").?.bool) partial += 1;
            try client.take(changes);
            base.* = got.list[1].int;
            try testing.expectEqualStrings(try toJson(arena, got.list[2]), try toJson(arena, .{ .list = try client.list() }));
        }
    }
    try testing.expect(partial > 60);
}

test "each node of a page is found again as it was listed" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    _ = try stand.run("page.goto({ page: p, url: site + \"/mixed.html\" })");
    const page = &stand.host.tabs.items[0].page;
    const seen = try loupe_mcp.observe.all(page, stand.arena());
    try testing.expect(seen.nodes.len > 20);
    for (seen.nodes) |node| {
        errdefer std.debug.print("{s} '{s}'\n", .{ node.role, node.name.shown });
        var again = (try loupe_mcp.observe.one(page, stand.arena(), node.id)).?.node;
        try testing.expectEqual(null, try loupe_mcp.snapshot.difference(stand.arena(), node, again, true));
        again.parent = node.parent;
        again.after = node.after;
        try testing.expect(node.eql(again));
    }
}

test "a large page is cut and says so, and a far too large one is refused" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expect(
        \\show("")
        \\js("document.body.innerHTML = '<button>long name of a button</button>'.repeat(5000); 0")
        \\let s = page.snapshot({ page: p })
        \\js("document.body.firstChild.remove()")
        \\let c = page.changes({ page: p, base: s.revision })
        \\page.act({ page: p, revision: s.revision, actions: [{ action: "click", ref: s.nodes[1999].ref }] })
        \\return [len(s.nodes), s.cut, len(c.removed), len(c.upsert), c.cut]
    , "[2000,3001,1,2,3000]");
    try stand.expectParts(
        \\js("document.body.innerHTML = '<b>x</b>'.repeat(31000); 0")
        \\[why(() => page.snapshot({ page: p }))]
    , &.{"PageTooLarge: `page.snapshot`: the page has 310"});
}

/// Many controls and texts, of which a few are in the window once it is scrolled.
const long_page =
    \\fn long() {
    \\  show("")
    \\  js("document.body.innerHTML = Array.from({ length: 300 }, (_, i) => `<div style='height:40px'><p>\"text\" \u{e9} ${i}</p><button>go ${i}</button></div>`).join(''); scrollTo(0, 6000); 0")
    \\}
    \\
;

test "an answer is never longer than its limit" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    stand.names = try std.mem.concat(arena, u8, &.{ stand.names, long_page });
    for ([_]usize{ 700, 1_000, 3_001, 20_000, 60_000, 4_000_000 }) |max| {
        errdefer std.debug.print("{d} bytes\n", .{max});
        const whole = try stand.run("long()\npage.snapshot({ page: p })");
        try testing.expectEqual(.null, std.meta.activeTag(whole.get("truncated").?));
        const s = try stand.run(try std.fmt.allocPrint(arena, "page.snapshot({{ page: p, max_bytes: {d} }})", .{max}));
        const json = try toJson(arena, s);
        try testing.expect(json.len <= max);
        const kept = s.get("nodes").?.list.len;
        const all: usize = @intCast(whole.get("nodes").?.list.len);
        try testing.expectEqual(all, kept + @as(usize, @intCast(s.get("cut").?.int)));
        try testing.expectEqual(max == 4_000_000, kept == all);
        if (kept == all) {
            try testing.expectEqual(all, kept);
            try testing.expectEqual(.null, std.meta.activeTag(s.get("truncated").?));
            try testing.expectEqualStrings(try toJson(arena, whole.get("nodes").?), try toJson(arena, s.get("nodes").?));
        } else {
            const left = s.get("truncated").?;
            try testing.expectEqual(s.get("cut").?.int, left.get("nodes").?.int);
            try testing.expectEqual(@as(i64, @intCast(max)), left.get("max_bytes").?.int);
            // Not much of the room is wasted.
            if (max > 1_000) try testing.expect(json.len + 500 > max);
        }
        // The same page gives the same answer.
        try testing.expectEqualStrings(json, try toJson(arena, try stand.run(try std.fmt.allocPrint(arena, "page.snapshot({{ page: p, max_bytes: {d}, max_tokens: 4000000 }})", .{max}))));
        // Neither are changes, from whatever base, also when all is new.
        for ([_]i64{ whole.get("revision").?.int, s.get("revision").?.int, 999 }) |base| for ([_][]const u8{ "", "document.querySelectorAll('p').forEach((own) => own.append('!')); ", "document.body.innerHTML = document.body.innerHTML; " }) |change| {
            const c = try stand.run(try std.fmt.allocPrint(arena, "js(\"{s}0\")\npage.changes({{ page: p, base: {d}, max_bytes: {d} }})", .{ change, base, max }));
            try testing.expect((try toJson(arena, c)).len <= max);
        };
    }
    try stand.expectParts("[why(() => page.snapshot({ page: p, max_tokens: 10 })), why(() => page.snapshot({ page: p, max_bytes: 0 })), why(() => page.changes({ page: p, base: 1, max_bytes: 300 }))]", &.{ "InvalidArguments: `page.snapshot`: the limit of 20 bytes has no room for even an answer without nodes; the least here is `max_tokens` ", "InvalidArguments", "InvalidArguments" });
    // What the message says is enough, and one less is not.
    const problem = (try stand.run("why(() => page.snapshot({ page: p, max_bytes: 1 }))")).string;
    const least = try std.fmt.parseInt(u32, problem[std.mem.findLast(u8, problem, " ").? + 1 ..], 10);
    try stand.expectParts(try std.fmt.allocPrint(arena, "[why(() => page.snapshot({{ page: p, max_bytes: {d} }})), why(() => page.snapshot({{ page: p, max_bytes: {d} }}))]", .{ least, least - 1 }), &.{ "ok", "InvalidArguments" });
}

test "a long address does not take the room of the page" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    stand.names = try std.mem.concat(stand.arena(), u8, &.{ stand.names, long_page });
    const lengthen =
        \\fn lengthen(end) { js(`history.replaceState(0, '', '/?' + 'x'.repeat(5000) + '${end}'); document.title = 't'.repeat(5000); 0`) }
        \\
    ;
    stand.names = try std.mem.concat(stand.arena(), u8, &.{ stand.names, lengthen });
    // The program has the least that a client is told to use.
    stand.host.options.max_snapshot_tokens = 400;
    try stand.expect(
        \\page.goto({ page: p, url: site + "/" })
        \\long()
        \\lengthen("a")
        \\let s = page.snapshot({ page: p })
        \\let same = page.changes({ page: p, base: s.revision })
        \\lengthen("b")
        \\let other = page.changes({ page: p, base: s.revision })
        \\return [len(to_json(s)) <= 800, len(s.nodes) > 0, s.url.ends_with("x\u{2026}"), len(s.url) < 110, s.title.ends_with("t\u{2026}"), same.revision == s.revision, other.revision == s.revision + 1, len(other.upsert), other.url == s.url]
    , "[true,true,true,true,true,true,true,0,true]");
    stand.host.options.max_snapshot_tokens = null;
    try stand.expect("let s = page.snapshot({ page: p })\nreturn [len(s.url) > 1990, len(s.url) < 2010]", "[true,true]");
    // What cannot help is not advised.
    stand.host.options.max_snapshot_tokens = 50;
    const problem = (try stand.run("why(() => page.snapshot({ page: p, max_tokens: 4000 }))")).string;
    try testing.expect(std.mem.find(u8, problem, "--max-snapshot-tokens 50, which has no room") != null);
    try testing.expect(std.mem.find(u8, problem, "the least here is") == null);
}

test "a limit holds for changes also when its revision is not kept any more" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    stand.names = try std.mem.concat(stand.arena(), u8, &.{ stand.names, long_page });
    const c = try stand.run(
        \\long()
        \\let s = page.snapshot({ page: p, max_tokens: 1000 })
        \\for i in 0..20 { js(`document.querySelector('p').textContent = '${i}'; 0`); page.snapshot({ page: p, max_bytes: 100000 }) }
        \\return page.changes({ page: p, base: s.revision })
    );
    try testing.expect(c.get("full").?.bool);
    try testing.expect(std.mem.find(u8, c.get("why").?.string, "is too old") != null);
    try testing.expectEqual(1000, c.get("truncated").?.get("max_tokens").?.int);
    try testing.expect((try toJson(stand.arena(), c)).len <= 2000);
    // With a base that never was it is the last one.
    try stand.expect("page.changes({ page: p, base: 999 }).truncated.max_tokens", "1000");
}

test "what can be used in the window comes first" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    stand.names = try std.mem.concat(stand.arena(), u8, &.{ stand.names, long_page });
    // The controls in the window, then its texts, then the other controls.
    try stand.expect(
        \\long()
        \\let small = page.snapshot({ page: p, max_bytes: 2000 })
        \\let middle = page.snapshot({ page: p, max_bytes: 12000 })
        \\let inside = js("[...document.querySelectorAll('button')].filter((own) => { const box = own.getBoundingClientRect(); return box.bottom > 0 && box.top < innerHeight }).map((own) => own.textContent)")
        \\let buttons = s => s.nodes.filter(n => n.role == "button").map(n => n.name)
        \\return [small.nodes.all(n => n.role == "button" && inside.contains(n.name)), inside.all(name => buttons(middle).contains(name)), middle.nodes.any(n => n.role == "text"), buttons(middle)[0], small.nodes[0].parent, small.nodes[1].after == small.nodes[0].ref]
    , "[true,true,true,\"go 0\",null,true]");
    // The focused one is outside, and still there.
    try stand.expect(
        \\long()
        \\js("document.querySelectorAll('button')[280].focus({ preventScroll: true }); 0")
        \\let s = page.snapshot({ page: p, max_bytes: 1500 })
        \\return s.nodes[len(s.nodes) - 1].name
    , "\"go 280\"");
    try stand.expect(
        \\long()
        \\js("document.body.insertAdjacentHTML('beforeend', '<dialog id=d><p>Sure?</p><button>Yes</button></dialog>'); d.showModal(); 0")
        \\let s = page.snapshot({ page: p, max_bytes: 1200 })
        \\return s.nodes.map(n => [n.role, n.name]).filter(n => ["dialog", "button"].contains(n[0]))
    , "[[\"dialog\",\"\"],[\"button\",\"Yes\"]]");
}

test "a ref that was left out is refused, and a limit holds until another one is given" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    stand.names = try std.mem.concat(stand.arena(), u8, &.{ stand.names, long_page });
    try stand.expectParts(
        \\long()
        \\let whole = page.snapshot({ page: p })
        \\let small = page.snapshot({ page: p, max_tokens: 1500 })
        \\let same = page.changes({ page: p, base: small.revision })
        \\let more = page.changes({ page: p, base: small.revision, max_tokens: 100000 })
        \\let out = [why(() => click(small, at(whole, "go 0"))), why(() => click(small, small.nodes.filter(n => n.role == "button")[0].ref)), to_json([whole.revision < small.revision, same.revision == small.revision, len(same.upsert), same.truncated.max_tokens]), to_json([len(small.nodes) + len(more.upsert) >= len(whole.nodes), more.truncated])]
        \\return out
    , &.{ "it was not in revision", "ok", "[true,true,0,1500]", "[true,null]" });
    // That of the program holds for all.
    stand.host.options.max_snapshot_tokens = 1000;
    try stand.expect(
        \\let s = page.snapshot({ page: p })
        \\let more = page.snapshot({ page: p, max_tokens: 5000 })
        \\let less = page.snapshot({ page: p, max_tokens: 800 })
        \\return [s, more, less].map(own => own.truncated.max_tokens)
    , "[1000,1000,800]");
}

test "a page that hangs or crashes is an error in time, and others go on" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    try stand.expectParts(
        \\let other = session.open().page
        \\let first = why(() => page.eval({ page: p, expression: "while (true);", timeout_ms: 500 }))
        \\let second = why(() => page.snapshot({ page: p }))
        \\let count = page.eval({ page: other, expression: "1 + 1" })
        \\page.close({ page: p })
        \\return [first, second, to_json(count), why(() => page.snapshot({ page: p }))]
    , &.{ "Timeout", "Timeout", "2", "UnknownPage" });
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 40_000);
    stand.names = "";
    const name = (try stand.run("session.open().page")).string;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const tabs = stand.host.tabs.items;
    try testing.expectError(error.PageCrashed, tabs[tabs.len - 1].page.call(scratch.allocator(), "Page.crash", struct {}{}));
    stand.names = try std.fmt.allocPrint(stand.arena(), "let p = \"{s}\"\n{s}", .{ name, "fn why(f) { try { f(); return \"ok\" } catch e { return e.code + \": \" + e.message } }\n" });
    try stand.expectParts(
        \\let listed = session.list()
        \\[why(() => page.snapshot({ page: p })), why(() => page.eval({ page: listed[1].pages[0].page, expression: "1" })), to_json(len(listed))]
    , &.{ "PageCrashed: `page.snapshot`: the page crashed; close it", "ok", "3" });
}

test "sessions are kept apart, and there are only so many" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expect(
        \\let other = session.open()
        \\let second = page.open({ session: other.session })
        \\for own in [p, other.page, second.page] { page.goto({ page: own, url: site + "/second.html" }) }
        \\page.eval({ page: other.page, expression: "document.cookie = 'who=ada'; localStorage.mark = 'x'" })
        \\fn cookies(own) { return storage.read({ page: own }).cookies.map(c => c.value) }
        \\let state = storage.read({ page: other.page })
        \\storage.write({ page: p, cookies: state.cookies, origins: state.origins })
        \\let copied = [cookies(p), page.eval({ page: p, expression: "localStorage.mark" })]
        \\storage.clear_cookies({ page: other.page })
        \\let listed = session.list().map(s => s.pages.map(own => [own.url == site + "/second.html", own.title]))
        \\session.close({ session: other.session })
        \\return [cookies(p), copied, listed, len(session.list())]
    , "[[\"ada\"],[[\"ada\"],\"x\"],[[[true,\"second\"]],[[true,\"second\"],[true,\"second\"]]],1]");
    try stand.expectParts(
        \\let s = session.list()[0].session
        \\for i in 1..16 { page.open({ session: s }) }
        \\let pages = why(() => page.open({ session: s }))
        \\session.close({ session: s })
        \\for i in 0..8 { session.open() }
        \\return [pages, why(() => session.open()), why(() => session.close({ session: s }))]
    , &.{ "TooManyPages", "TooManySessions", "UnknownSession" });
}

test "a browser that has gone leaves no sessions behind" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    stand.names = "";
    _ = try stand.run("for i in 1..8 { session.open() }");
    for ([_][]const u8{ "let s = session.open()\nreturn len(session.list())", "len(session.list())" }, [_][]const u8{ "1", "0" }) |script, json| {
        const control = stand.host.browser.?.control;
        while (!control.is_closed) _ = control.call(stand.arena(), "Browser.close", struct {}{}, loupe.websocket.milliseconds(testing.io, 10_000), {}) catch {};
        try stand.expect(script, json);
    }
}

test "the session that was made ahead is as any other, and is given once" {
    var stand: Stand = undefined;
    try stand.initHost();
    defer stand.deinit();
    try stand.warm();
    stand.names = try std.fmt.allocPrint(stand.arena(), "let p = \"\"\nlet site = \"{s}\"\n{s}", .{ try stand.server.url(stand.arena(), ""), prelude });
    // It does not count before that.
    try stand.expect(
        \\let none = session.list()
        \\let all = [session.open(), session.open()]
        \\let seen = all.map(s => page.snapshot({ page: s.page }).nodes.map(n => n.role))
        \\let looks = all.map(s => {
        \\  page.goto({ page: s.page, url: site + "/" })
        \\  let own = page.eval({ page: s.page, expression: "[innerWidth, innerHeight, devicePixelRatio, document.cookie, localStorage.length, history.length]" })
        \\  page.eval({ page: s.page, expression: "document.cookie = 'who=me'; localStorage.who = 'me'; 0" })
        \\  return own
        \\})
        \\for i in 2..8 { session.open() }
        \\return [none, seen[0] == seen[1], looks, all[0].page != all[1].page, len(session.list()), why(() => session.open()).contains("TooManySessions")]
    , "[[],true,[[1280,720,1,\"\",0,2],[1280,720,1,\"\",0,2]],true,8,true]");
    try testing.expectEqual(null, stand.host.standby);
}

test "a tab or a browser that was made ahead and died is replaced" {
    for ([_][]const u8{ "Page.crash", "Page.close", "Browser.close" }) |method| {
        errdefer std.debug.print("after {s}\n", .{method});
        var stand: Stand = undefined;
        try stand.initHost();
        defer stand.deinit();
        try stand.warm();
        const page = &stand.host.standby.?.page;
        const control = stand.host.browser.?.control;
        const is_browser = std.mem.startsWith(u8, method, "Browser.");
        try (if (is_browser) &control.root else page.session).post(method, struct {}{});
        // Until it is so, and not until the host knows it. A browser closes its tabs before
        // it leaves.
        const limit = loupe.websocket.milliseconds(testing.io, 10_000).toDeadline(testing.io);
        while (is_browser or page.session.state == .open) {
            _ = control.call(stand.arena(), "Browser.getVersion", struct {}{}, limit, {}) catch |err| {
                if (is_browser and err == error.ConnectionClosed) break;
                return err;
            };
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
        try stand.expect("let p = session.open().page\nreturn [page.eval({ page: p, expression: \"1 + 1\" }), len(session.list())]", "[2,1]");
    }
}

test "files of this machine cannot be opened, and what fails to load says so" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.expectParts(
        \\fn go(url) { return why(() => page.goto({ page: p, url })) }
        \\return [go("file:///etc/passwd"), go("chrome://version"), go("javascript:1"), go("http://127.0.0.1:1/"), go("data:text/html,<title>fine</title>"), why(() => page.eval({ page: p, expression: "nothing.here" })), why(() => page.act({ page: p, timeout_ms: 100, actions: [{ action: "click", css: "#none" }] }))]
    , &.{ "UrlDenied", "UrlDenied", "UrlDenied", "PageUnreachable: `page.goto`: net::ERR_", "ok", "ScriptFailed: `page.eval`: ReferenceError", "ElementNotFound" });
    try stand.expect(
        \\page.goto({ page: p, url: site + "/second.html" })
        \\js("console.error('bad'); 0")
        \\let e = page.errors({ page: p, clear: true })
        \\return [e.errors.map(own => [own.kind, own.text]).filter(own => own[1] == "bad"), e.dropped, page.errors({ page: p })]
    , "[[[\"console\",\"bad\"]],0,{\"errors\":[],\"dropped\":0}]");
}

test "a long wait suspends the script, and the host finds out how it ends" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    _ = try stand.run("show(\"<p id=q>x</p>\")");
    // Only now, because to go to the page can take longer as well.
    stand.host.options.inline_ms = 100;
    stand.host.options.resume_ms = 300;
    const scripts = [_]struct { []const u8, []const u8 }{
        .{ "js(\"setTimeout(() => { q.textContent = 'ready' }, 1000); 0\")\npage.wait({ page: p, text: \"ready\" }).url.ends_with(\"/\")", "true" },
        .{ "js(\"setTimeout(() => { location.hash = 'done' }, 1000); 0\")\npage.wait({ page: p, url: \"**#done\" }).url.ends_with(\"/#done\")", "true" },
        .{ "js(\"setTimeout(() => { window.late = 1 }, 1000); 0\")\npage.wait({ page: p, expression: \"window.late\" })\njs(\"late\")", "1" },
        .{ "try { page.wait({ page: p, css: \"#none\", timeout_ms: 900 }) } catch e { return [e.code, e.message.contains(\"#none\")] }", "[\"Timeout\",true]" },
        .{ "try { page.wait({ page: p, expression: \"nothing.here || later()\" }) } catch e { return e.code }", "\"ScriptFailed\"" },
    };
    for (scripts) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const source = try std.mem.concat(arena, u8, &.{ stand.names, case[0] });
        var report = try stand.engine.exec(arena, source, .{});
        var polls: usize = 0;
        while (report.outcome == .suspended) : (polls += 1) {
            const own = report.outcome.suspended;
            const waiter = stand.host.waiter();
            const answer = while (true) {
                if (try waiter.poll(waiter.context, arena, own.capability.name, own.wait_key)) |answer| break answer;
                polls += 1;
                try testing.expect(polls < 20);
            };
            // It is remembered, for another script in the same state.
            try testing.expect(try waiter.poll(waiter.context, arena, own.capability.name, own.wait_key) != null);
            report = try stand.engine.@"resume"(arena, own.snapshot, own.wait_key, answer);
        }
        try testing.expectEqualStrings(case[1], switch (report.outcome) {
            .done, .failed => |got| got,
            .suspended => unreachable,
        });
        // The one that throws does so at once.
        if (!std.mem.eql(u8, case[1], "\"ScriptFailed\"")) try testing.expect(polls >= 2);
    }
    const waiter = stand.host.waiter();
    const unknown = (try waiter.poll(waiter.context, arena, "page.wait", "w1older")).?;
    try testing.expectEqualStrings("WaitForgotten", unknown.raised.code);
}

test "a script that waits for a page gets that one and no other" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    // Takes connections, and never says anything.
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try address.listen(testing.io, .{});
    defer silent.deinit(testing.io);
    const hang = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{silent.socket.address.getPort()});
    stand.names = try std.fmt.allocPrint(arena, "{s}let hang = \"{s}\"\nlet slow = site + \"/slow.html?hang=\" + hang\n", .{ stand.names, hang });
    stand.host.options.resume_ms = 300;
    const go = "try { return page.goto({ page: p, url: URL }).url } catch e { return e.code + \": \" + e.message }";
    const superseded = "NavigationSuperseded: the page went to another address";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "slow", "js(\"location.href = '/second.html'; 0\")", superseded },
        .{ "slow", "page.act({ page: p, actions: [{ action: \"click\", css: \"a\" }] })", superseded },
        .{ "slow", "page.goto({ page: p, url: site + \"/second.html\" })", superseded },
        // Chromium has not even answered.
        .{ "hang", "page.goto({ page: p, url: site + \"/second.html\" })", superseded },
        // The page itself goes on, which is still what was asked for.
        .{ "slow + \"&next=/second.html\"", "", "/second.html\"" },
    }) |case| {
        const url, const other, const end = case;
        errdefer std.debug.print("{s}, and then {s}\n", .{ url, other });
        _ = try stand.run("page.goto({ page: p, url: site + \"/\" })");
        stand.host.options.inline_ms = 400;
        const suspended = try stand.untilSuspended(try std.mem.replaceOwned(u8, arena, go, "URL", url));
        stand.host.options.inline_ms = 5000;
        if (other.len > 0) {
            _ = try stand.run(other);
            _ = try stand.run("page.wait({ page: p, expression: \"document.title === 'second' && document.readyState === 'complete'\" })");
        }
        const got = try stand.finish(suspended);
        errdefer std.debug.print("got {s}\n", .{got});
        try testing.expect(std.mem.find(u8, got, end) != null);
        try testing.expect(other.len == 0 or std.mem.find(u8, got, "/second.html") == null);
    }
    // Nobody else came, but the time is up.
    stand.host.options.inline_ms = 200;
    for ([_][]const u8{ "slow", "hang" }, [_][]const u8{ "Timeout: the page is still loading", "Timeout: the server has not answered yet" }) |url, end| {
        const script = try std.mem.replaceOwned(u8, arena, go, "URL", try std.mem.concat(arena, u8, &.{ url, ", timeout_ms: 900" }));
        const got = try stand.finish(try stand.untilSuspended(script));
        errdefer std.debug.print("got {s}\n", .{got});
        try testing.expect(std.mem.find(u8, got, end) != null);
    }
}

test "who only reads a page does not take it from a script that waits for it" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    const arena = stand.arena();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try address.listen(testing.io, .{});
    defer silent.deinit(testing.io);
    const go = try std.fmt.allocPrint(arena, "try {{ return page.goto({{ page: p, url: site + \"/slow.html?next=/second.html&hang=http://127.0.0.1:{d}/\" }}).url }} catch e {{ return e.code }}", .{silent.socket.address.getPort()});
    for ([_][]const u8{
        "js(\"document.title\")",
        "page.wait({ page: p, expression: \"document.title === 'slow'\" })",
    }) |reading| {
        errdefer std.debug.print("{s}\n", .{reading});
        _ = try stand.run("page.goto({ page: p, url: site + \"/\" })");
        stand.host.options.inline_ms = 400;
        const suspended = try stand.untilSuspended(go);
        stand.host.options.inline_ms = 5000;
        // The page goes on by itself after this.
        _ = try stand.run(reading);
        const got = try stand.finish(suspended);
        errdefer std.debug.print("got {s}\n", .{got});
        try testing.expect(std.mem.find(u8, got, "/second.html") != null);
    }
}

test "what comes after the time of a wait does not count" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    _ = try stand.run("show(\"<p>x</p>\")");
    stand.host.options.inline_ms = 100;
    const start: Io.Clock.Timestamp = .now(testing.io, .awake);
    const suspended = try stand.untilSuspended("try { return page.wait({ page: p, css: \"#late\", timeout_ms: 600 }) } catch e { return e.code + \": \" + e.message }");
    const rest = 700 - start.untilNow(testing.io).raw.toMilliseconds();
    if (rest > 0) try testing.io.sleep(.fromMilliseconds(rest), .awake);
    _ = try stand.run("js(\"document.body.innerHTML = '<p id=late>y</p>'; 0\")");
    const got = try stand.finish(suspended);
    errdefer std.debug.print("got {s}\n", .{got});
    try testing.expect(std.mem.find(u8, got, "Timeout: ") != null);
    // It says still what was missing.
    try testing.expect(std.mem.find(u8, got, "#late") != null);

    // Without being suspended too: it is true at once, but the page says only later where it is.
    stand.host.options.inline_ms = 5000;
    const wait = "why(() => page.wait({ page: p, timeout_ms: TIME, expression: \"setTimeout(() => { const end = performance.now() + 900; while (performance.now() < end); }), true\" }))";
    try stand.expect(try std.mem.replaceOwned(u8, stand.arena(), wait, "TIME", "400"), "\"Timeout: `page.wait`: it took longer than `timeout_ms`\"");
    try stand.expect(try std.mem.replaceOwned(u8, stand.arena(), wait, "TIME", "5000"), "\"ok\"");
    // Who gives no time asks what is so now.
    try stand.expect("why(() => page.wait({ page: p, timeout_ms: 0, css: \"#late\" }))", "\"ok\"");
}
